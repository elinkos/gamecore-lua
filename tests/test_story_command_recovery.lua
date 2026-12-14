-- tests/test_story_command_recovery.lua -- 剧情命令提交握手与恢复专项（2026-11-22）。
-- 合同：.zcode/story-resources-contract.md §A 修订（提交握手批）+ STORY-RESOURCES-HANDOFF.md §3。
--
-- 设计（最小提交握手，禁止凭异常类型猜测）：
--   明确提交回执  txn_gate 按会话记录最近一次事务运行回执（blocked/内部错误=
--     committed=false；提交段成功=committed=true,notified=false；通知完整送达=
--     notified=true），transact:run 按段写入、begin 与桥命令入口各清一次。
--   恢复标记      story 适配层（exec_command 端口）在命令异常后经桥 receipt 钩子显式
--     查询回执；"已提交但通知未完成" → runtime.applied_command=true（可持久化恢复点，
--     随游标入档/校验/恢复）；未提交不置标记——恢复时重执行，不悄悄跳过。
--   机器消费      story_machine exec_step 命令步消费标记跳过重执行（恰一次）；legacy
--     适配器 runtime 恒无此键 → 分支不可达，legacy 行为零变化。
--   resume        story:resume() 从游标重驱机器（恢复入口）；start/reply/resume 会话级
--     推进重入门闩（同步命令/事务通知回调栈内再入 → story_reentry；跨会话互不误拦；
--     只读查询不受限）。
--   危险栈 save   事务窗口在途（提交/通知段）时桥 save_data 明确拒绝导出
--     （save_in_transaction）——不导出无恢复标记的"已提交未越步"必坏档。
-- 能力边界（如实记录）：事务通知已送达的外部副作用不回滚；不承诺崩溃时磁盘原子性；
--   无桥纯资源会话的窗口内 save 不拒绝（无 story runtime，无必坏档面）。

local H = require("tests.helpers")
local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local multi = require("kernel.multi.game")
local story_cap = require("kernel.multi.story")
local story_machine = require("kernel.multi.story_machine")
local wallet_cap = require("kernel.multi.resources.wallet")
local inventory_cap = require("kernel.multi.resources.inventory")
local transact_cap = require("kernel.multi.resources.transact")
local rules_cap = require("kernel.multi.resources.rules")
local bridge = require("kernel.multi.story_resources")
local txn_gate = require("kernel.multi.resources.txn_gate")

------------------------------------------------------------------
-- 装配工具
------------------------------------------------------------------

-- 命令直驱文档：d1 → transact（扣 50 发宝石）→ d2（完成）。
local DOC_CMD = { version = 1, segments = { {
    name = "b",
    steps = {
        { kind = "dialogue", speaker = "x", text = "d1" },
        { kind = "command", name = "transact",
          args = { { effects = { charge = { coin = 50 }, grant_items = { gem = 1 } } } } },
        { kind = "dialogue", speaker = "x", text = "d2" },
    },
} } }

-- 纯对白文档（无命令步；坏档基档与跨会话隔离用）。
local DOC_TALK = { version = 1, segments = { {
    name = "t",
    steps = {
        { kind = "dialogue", speaker = "t", text = "t1" },
        { kind = "dialogue", speaker = "t", text = "t2" },
        { kind = "dialogue", speaker = "t", text = "t3" },
    },
} } }

local DOC_LOOP = {
    version = 1,
    segments = {
        { name = "loop_a", steps = { { kind = "jump", target = "loop_b" } } },
        { name = "loop_b", steps = { { kind = "jump", target = "loop_a" } } },
    },
}

local function content(doc, balances, items)
    return {
        story_segments = doc,
        wallet = { currencies = balances or { coin = 100 } },
        inventory = { items = items or { gem = { name = "宝石" }, potion = { name = "药水" } } },
    }
end

-- 组合会话（合同 §2 装配序：story 最先、桥最后）。
local function compose(session_id, kit, doc, opts)
    opts = opts or {}
    return multi.new_game{
        game_id = session_id,
        capabilities = {
            story_cap.def{
                predicates = kit.predicates, commands = kit.commands,
                variables = kit.variables,
                step_budget = opts.step_budget,
            },
            wallet_cap.def(), inventory_cap.def(), transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = kit, effects = true },
        },
        content = content(doc, opts.balances, opts.items),
        listeners = opts.listeners,
    }
end

-- restore 组装（kit 耗材语义：恢复必须新 kit）。
local function restore_with(record, doc, opts)
    opts = opts or {}
    local kit = bridge.wire{ effects = true }
    return multi.restore(record, {
        game_id = opts.game_id,
        capabilities = {
            story_cap.def{ predicates = kit.predicates, commands = kit.commands,
                variables = kit.variables },
            wallet_cap.def(), inventory_cap.def(), transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = kit, effects = true },
        },
        content = content(doc, opts.balances, opts.items),
    })
end

local function restore_pure(record, doc)
    return multi.restore(record, {
        capabilities = { story_cap.def{} },
        content = { story_segments = doc },
    })
end

local function deepcopy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = deepcopy(v) end
    return out
end

------------------------------------------------------------------
-- ① 正常提交握手：回执三段生命周期 + 游标推进 + 无恢复标记 + def 校验 receipt 形状
------------------------------------------------------------------

H.test("① 正常提交握手：回执 committed/notified 完整生命周期、事件序=提交序、游标推进、无恢复标记、def 校验 receipt 形状", function()
    -- def 校验：receipt 必须为函数或 nil（可选面形状校验）
    H.expect_error_code("invalid_argument", story_cap.def, {
        commands = { x = { arity = { 1, 1 }, fn = function() end, receipt = "nope" } } })
    local d_ok = story_cap.def{
        commands = { x = { arity = { 1, 1 }, fn = function() end,
            receipt = function() return nil end } } }
    H.eq("story", d_ok.name, "receipt=函数通过 def 校验")

    local kit = bridge.wire{ effects = true }
    local events = {}
    local game = compose("rec-ok", kit, DOC_CMD,
        { listeners = { function(ev) events[#events + 1] = ev end } })
    local state = game._state
    -- 命令未执行：无回执
    H.falsy(txn_gate.receipt(state) ~= nil, "运行前无回执")
    local s = game:capability("story")
    s:start("b")
    H.falsy(txn_gate.receipt(state) ~= nil, "提示挂起仍无回执（命令未触达）")
    local r = s:reply("b#1")
    H.eq("prompt", r.status, "命令提交后推进至 d2")
    H.eq("b#3", r.prompt.prompt_id, "d2 挂起 prompt_id（游标越过命令步）")
    H.eq(50, game:capability("wallet"):balance("coin"), "扣款恰一次")
    H.eq(1, game:capability("inventory"):count("gem"), "发物恰一次")
    H.eq("wallet_changed,inventory_changed,item_acquired", table.concat(events, ","),
        "事件序=提交序（charge→grant_items）")
    -- 明确回执：完整完成（committed=true, notified=true）
    local receipt = txn_gate.receipt(state)
    H.truthy(type(receipt) == "table" and receipt.committed == true and receipt.notified == true,
        "回执=完整提交且通知完整送达")
    -- 无恢复标记：正常路径 runtime 无 applied_command
    local rt = state.sections.story.runtime
    H.truthy(rt ~= nil and rt.applied_command == nil and rt.pending ~= nil
        and rt.pending.prompt_id == "b#3", "正常路径无恢复标记、d2 挂起")
end)

------------------------------------------------------------------
-- ② blocked 恢复/明确取消路径
------------------------------------------------------------------

H.test("② blocked 恢复/明确取消路径：回执=未提交、零态零事件、充值后 resume 重执行恰一次、快照回卷=明确取消不静默跳过", function()
    local kit = bridge.wire{ effects = true }
    local events = {}
    local game = compose("rec-blk", kit, DOC_CMD,
        { balances = { coin = 10 }, listeners = { function(ev) events[#events + 1] = ev end } })
    local state = game._state
    local s = game:capability("story")
    s:start("b")
    local err = H.expect_error_code("story_command_blocked", s.reply, s, "b#1")
    H.eq("insufficient_wallet", err.result.code, "原 blocked result 携带")
    H.eq(10, game:capability("wallet"):balance("coin"), "零扣款")
    H.eq(0, #events, "零事件")
    H.eq(false, txn_gate.receipt(state).committed, "明确回执=未提交（业务 blocked）")
    local rt = state.sections.story.runtime
    H.truthy(rt ~= nil and rt.pending == nil and rt.applied_command == nil,
        "游标停留命令步且无恢复标记（恢复=重执行）")
    -- 明确恢复路径（会话内）：充值 → resume 重执行 → 恰一次
    game:capability("wallet"):grant("coin", 100) -- 110
    local r = s:resume()
    H.eq("prompt", r.status, "resume 重执行命令成功")
    H.eq(60, game:capability("wallet"):balance("coin"), "110-50 恰扣一次")
    H.eq(1, game:capability("inventory"):count("gem"), "恰发一次")
    -- 明确取消路径：新会话 blocked 后回卷 pre-start 快照（显式放弃=整会话回卷，
    -- 不存在"跳过命令继续"的静默取消面）
    local kit2 = bridge.wire{ effects = true }
    local game2 = compose("rec-blk2", kit2, DOC_CMD, { balances = { coin = 10 } })
    local pre_start = game2:save() -- start 前快照（story 节无 runtime）
    local s2 = game2:capability("story")
    s2:start("b")
    H.expect_error_code("story_command_blocked", s2.reply, s2, "b#1")
    local game3 = restore_with(pre_start, DOC_CMD, { balances = { coin = 10 } })
    H.falsy(game3:capability("story"):is_busy(), "取消后剧情不忙")
    H.eq(10, game3:capability("wallet"):balance("coin"), "取消后余额=快照原值")
    H.eq(0, game3:capability("inventory"):count("gem"), "取消后零发放")
end)

------------------------------------------------------------------
-- ③ 内部错误回滚（可治愈桩）：原值冒泡、快照回滚、回执=未提交、恢复重执行恰一次
------------------------------------------------------------------

H.test("③ 内部错误回滚：提交段桩抛错原值冒泡、快照回滚无半态、回执=未提交无标记、restore+治愈桩后 resume 重执行恰一次", function()
    -- 桩 inventory（对齐 test_story_resources ⑤c 先例；defect 表为跨会话共享 upvalue：
    -- restore 会话与原会话共用同一 def 闭包，heal 后两态一致）。
    local defect = { raise = true }
    local function make_inventory_stub()
        return {
            name = "inventory", version = 1, requires = {},
            setup = function(ctx)
                local section = session_state.section_data(ctx.state, "inventory")
                for key in pairs(section) do
                    section[key] = nil
                end
                section.declared = { potion = { name = "药水", stack_limit = nil } }
                section.entries = {}
                local function find(id)
                    for _, e in ipairs(session_state.section_data(ctx.state, "inventory").entries) do
                        if e.id == id then return e end
                    end
                    return nil
                end
                local handle = {}
                function handle:count(id)
                    local e = find(id)
                    return e and e.count or 0
                end
                function handle:has(id, n)
                    return handle:count(id) >= n
                end
                function handle:stack_limit(id)
                    local item = session_state.section_data(ctx.state, "inventory").declared[id]
                    if item == nil then
                        util.fail("unknown_item", "物品「" .. tostring(id) .. "」未声明（桩）。")
                    end
                    return item.stack_limit
                end
                function handle:add(id, cnt)
                    if defect.raise then
                        error("stub-boom-add", 0) -- 提交段中途抛错（内部错误形态）
                    end
                    local sec = session_state.section_data(ctx.state, "inventory")
                    local entry = find(id)
                    if entry ~= nil then
                        entry.count = entry.count + cnt
                    else
                        sec.entries[#sec.entries + 1] = { id = id, count = cnt }
                    end
                    session_state.publish(ctx.state, "inventory_changed", {})
                    session_state.publish(ctx.state, "item_acquired",
                        { item_id = id, name = "药水", count = cnt })
                    return { success = true, outcome = "added", message = "已入库。",
                        lines = { "已入库。" } }
                end
                function handle:remove(id, cnt)
                    error("stub-remove-unused", 0)
                end
                function handle:items_view()
                    local out = {}
                    for _, e in ipairs(session_state.section_data(ctx.state, "inventory").entries) do
                        out[#out + 1] = { id = e.id, count = e.count }
                    end
                    return out
                end
                return handle
            end,
        }
    end

    local rule = { effects = { charge = { coin = 10 }, grant_items = { potion = 1 } } }
    local doc = { version = 1, segments = { { name = "b", steps = {
        { kind = "dialogue", speaker = "x", text = "d1" },
        { kind = "command", name = "transact", args = { rule } },
        { kind = "dialogue", speaker = "x", text = "d2" } } } } }
    local function caps_with_stub(kit, stub)
        return {
            story_cap.def{ predicates = kit.predicates, commands = kit.commands,
                variables = kit.variables },
            wallet_cap.def(), stub, transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = kit, effects = true },
        }
    end

    local kit = bridge.wire{ effects = true }
    local game = multi.new_game{ game_id = "rec-internal",
        capabilities = caps_with_stub(kit, make_inventory_stub()),
        content = content(doc, { coin = 100 }) }
    local state = game._state
    local s = game:capability("story")
    s:start("b")
    local ok, raw = pcall(function() return s:reply("b#1") end)
    H.falsy(ok, "内部错误使 reply 中止")
    H.eq("stub-boom-add", raw, "原值冒泡（非 result 形状、非桥包装）")
    H.eq(100, game:capability("wallet"):balance("coin"), "快照回滚：已扣款项还原")
    H.eq(0, game:capability("inventory"):count("potion"), "快照回滚：零发放")
    H.eq(false, txn_gate.receipt(state).committed, "明确回执=未提交（内部错误回滚）")
    H.truthy(state.sections.story.runtime ~= nil
        and state.sections.story.runtime.applied_command == nil,
        "无恢复标记（未提交不置标记）")
    -- 未提交态可入档；restore 后 resume 重执行（桩仍坏 → 原错误再现、零半态）
    local record = game:save()
    H.truthy(record.sections.story.data.runtime.pending == nil
        and record.sections.story.data.runtime.applied_command == nil,
        "未提交态随档（无标记）")
    local game2 = multi.restore(record, {
        game_id = "rec-internal",
        capabilities = caps_with_stub(bridge.wire{ effects = true }, make_inventory_stub()),
        content = content(doc, { coin = 100 }) })
    local s2 = game2:capability("story")
    local ok2, raw2 = pcall(function() return s2:resume() end)
    H.falsy(ok2, "恢复重执行仍遇内部错误（桩未治愈）")
    H.eq("stub-boom-add", raw2, "原值再现")
    H.eq(100, game2:capability("wallet"):balance("coin"), "重执行零半态（回滚一致）")
    -- 治愈桩 → resume 重执行 → 恰一次
    defect.raise = false
    local r = s2:resume()
    H.eq("prompt", r.status, "治愈后 resume 重执行成功")
    H.eq(90, game2:capability("wallet"):balance("coin"), "100-10 恰扣一次")
    H.eq(1, game2:capability("inventory"):count("potion"), "恰发一次")
end)

------------------------------------------------------------------
-- ④ 提交后首/中通知抛错：原值恒等传播、状态完整、首回调见全态、外部副作用不回滚
------------------------------------------------------------------

H.test("④ 提交后首/中通知抛错：原值恒等传播、状态完整、首回调见全态、已送达外部副作用不回滚、resume 恰一次", function()
    -- A. 首通知回调抛错（原始字符串值）
    local kit = bridge.wire{ effects = true }
    local game = compose("rec-ntf-first", kit, DOC_CMD, { listeners = { function(ev)
        if ev == "wallet_changed" then
            error("boom-first", 0)
        end
    end } })
    local s = game:capability("story")
    s:start("b")
    local ok, err = pcall(function() return s:reply("b#1") end)
    H.falsy(ok, "首通知异常使 reply 中止")
    H.eq("boom-first", err, "原始字符串异常恒等传播（零包装零转译）")
    H.eq(50, game:capability("wallet"):balance("coin"), "状态完整：已扣")
    H.eq(1, game:capability("inventory"):count("gem"), "状态完整：已发")
    H.truthy(game._state.sections.story.runtime.applied_command == true, "恢复标记在位")
    H.eq(false, txn_gate.receipt(game._state).notified, "回执=已提交未通知完成")
    local r = s:resume()
    H.eq("prompt", r.status, "resume 跳过已提交命令")
    H.eq(50, game:capability("wallet"):balance("coin"), "恰一次（不重复扣）")
    H.eq(1, game:capability("inventory"):count("gem"), "恰一次（不重复发）")

    -- B. 中途通知异常：首回调已送达（外部副作用计数）→ 次回调抛错 → 中止通知流
    local kit2 = bridge.wire{ effects = true }
    local external_effects = 0 -- 已送达通知的外部副作用（不回滚，能力边界）
    local game2 = compose("rec-ntf-mid", kit2, DOC_CMD, { listeners = {
        function(ev)
            if ev == "wallet_changed" then
                external_effects = external_effects + 1 -- 首回调：外部副作用已发生
            end
        end,
        function(ev)
            if ev == "inventory_changed" then
                error({ code = "boom-mid", message = "次回调异常注入。" }, 0)
            end
        end,
    } })
    local s2 = game2:capability("story")
    s2:start("b")
    local ok2, err2 = pcall(function() return s2:reply("b#1") end)
    H.falsy(ok2, "中途通知异常使 reply 中止")
    H.truthy(type(err2) == "table" and err2.code == "boom-mid", "原值（表）恒等传播")
    H.eq(1, external_effects, "已送达通知的外部副作用不回滚（计数保持 1）")
    H.eq(50, game2:capability("wallet"):balance("coin"), "状态完整（中途异常同已提交）")
    H.eq(1, game2:capability("inventory"):count("gem"), "状态完整（中途异常同已提交）")
    H.truthy(game2._state.sections.story.runtime.applied_command == true, "恢复标记在位（中途）")
    local r2 = s2:resume()
    H.eq("prompt", r2.status, "resume 恢复（中途形态）")
    H.eq(50, game2:capability("wallet"):balance("coin"), "恰一次（中途形态）")
    H.eq(1, game2:capability("inventory"):count("gem"), "恰一次（中途形态）")
end)

------------------------------------------------------------------
-- ⑤ save→restore→继续剧情：恢复标记随档、跳过已提交命令、资源恰一次、完成态干净
------------------------------------------------------------------

H.test("⑤ save→restore→继续剧情：恢复标记随档（pending=nil+applied_command）、restore+resume 资源恰一次、双恢复幂等、完成态干净", function()
    local kit = bridge.wire{ effects = true }
    local game = compose("rec-save", kit, DOC_CMD, { listeners = { function(ev)
        if ev == "wallet_changed" then error("boom-save", 0) end
    end } })
    local s = game:capability("story")
    s:start("b")
    local ok, err = pcall(function() return s:reply("b#1") end)
    H.falsy(ok, "通知异常中止")
    H.eq("boom-save", err, "原值恒等")
    -- 已提交但游标未越过命令：save 产可恢复一致档（恢复标记随档、桥节恒空）
    local record = game:save()
    local st = record.sections.story.data
    H.truthy(st.runtime ~= nil and st.runtime.pending == nil
        and st.runtime.applied_command == true, "恢复标记随档（可持久化恢复点）")
    H.eq(50, record.sections.wallet.data.balances.coin, "档内余额=已扣态")
    H.eq(1, #record.sections.inventory.data.entries, "档内库存=已发态")
    H.truthy(next(record.sections.story_resources.data) == nil, "桥节恒空（标记在 story 节）")
    -- restore（新 kit）→ resume → 跳过已提交命令 → 继续剧情 → 完成：资源恰一次
    local game2 = restore_with(record, DOC_CMD)
    local s2 = game2:capability("story")
    H.truthy(s2:is_busy(), "恢复后 busy")
    H.falsy(s2:pending_prompt() ~= nil, "恢复后无挂起（mid-advance 恢复态）")
    local r = s2:resume()
    H.eq("prompt", r.status, "resume 跳过已提交命令推进至 d2")
    H.eq(50, game2:capability("wallet"):balance("coin"), "不重复扣款")
    H.eq(1, game2:capability("inventory"):count("gem"), "不重复发放")
    local done = s2:reply(r.prompt.prompt_id)
    H.eq("completed", done.status, "剧情完成")
    H.falsy(game2:capability("story"):is_busy(), "完成态不忙")
    -- 双恢复幂等：同一 record 再次 restore+resume → 资源仍恰一次
    local game3 = restore_with(record, DOC_CMD)
    local s3 = game3:capability("story")
    s3:resume()
    H.eq(50, game3:capability("wallet"):balance("coin"), "二次恢复不重复扣款")
    H.eq(1, game3:capability("inventory"):count("gem"), "二次恢复不重复发放")
end)

------------------------------------------------------------------
-- ⑥ 回调栈内 reply/start/resume 重入拒绝（story_reentry）
------------------------------------------------------------------

H.test("⑥ 回调栈内重入拒绝：事务通知回调与命令桥栈内 reply/start/resume 均 story_reentry、原值经通知/命令路径冒泡、只读查询允许", function()
    -- A. 事务通知回调栈内：reply/start/resume 全拒，只读允许；重入错误本身成为
    --    通知异常 → 回执=已提交 → 恢复标记在位 → resume 恰一次。
    local kit = bridge.wire{ effects = true }
    local probes = {}
    local game
    game = compose("rec-reentry", kit, DOC_CMD, { listeners = { function(ev)
        if ev == "wallet_changed" then
            local sa = game:capability("story")
            local function probe(name, fn)
                local ok, err = pcall(fn)
                probes[name] = ok and "(no error)"
                    or (type(err) == "table" and err.code or tostring(err))
            end
            probe("reply", function() return sa:reply("b#1") end)
            probe("start", function() return sa:start("b") end)
            probe("resume", function() return sa:resume() end)
            probe("pending_prompt", function() return sa:pending_prompt() end)
            probe("is_busy", function() return sa:is_busy() end)
            probe("flags_view", function() return sa:flags_view() end)
            error({ code = "boom-reentry", message = "重入探针后抛错。" }, 0)
        end
    end } })
    local s = game:capability("story")
    s:start("b")
    H.expect_error_code("boom-reentry", s.reply, s, "b#1")
    H.eq("story_reentry", probes.reply, "通知栈内 reply 拒绝")
    H.eq("story_reentry", probes.start, "通知栈内 start 拒绝")
    H.eq("story_reentry", probes.resume, "通知栈内 resume 拒绝")
    H.eq("(no error)", probes.pending_prompt, "只读 pending_prompt 允许")
    H.eq("(no error)", probes.is_busy, "只读 is_busy 允许")
    H.eq("(no error)", probes.flags_view, "只读 flags_view 允许")
    H.truthy(game._state.sections.story.runtime.applied_command == true,
        "重入异常=通知异常 → 回执=已提交 → 恢复标记在位")
    local r = s:resume()
    H.eq("prompt", r.status, "resume 恰一次（不重复扣）")
    H.eq(50, game:capability("wallet"):balance("coin"), "恰一次")

    -- B. 命令桥栈内重入（无事务）：story_reentry 经命令路径原值冒泡、无回执钩子
    --    → 无恢复标记 → resume 重执行命令（不悄悄跳过）。
    local reentry_seen = nil
    local entered = false
    local game_c
    local doc_c = { version = 1, segments = { { name = "c", steps = {
        { kind = "dialogue", speaker = "x", text = "c1" },
        { kind = "command", name = "custom", args = { "go" } },
        { kind = "dialogue", speaker = "x", text = "c2" } } } } }
    local custom_def = story_cap.def{
        commands = { custom = { arity = { 1, 1 }, fn = function()
            if not entered then
                entered = true
                local ok, e = pcall(function()
                    return game_c:capability("story"):reply("c#1")
                end)
                reentry_seen = ok and nil or e
                error(e, 0) -- 重入错误原值沿命令路径冒泡
            end
            -- 第二次（恢复重执行）：正常完成
        end } },
    }
    game_c = multi.new_game{ game_id = "rec-reentry-cmd",
        capabilities = { custom_def, wallet_cap.def(), inventory_cap.def() },
        content = { story_segments = doc_c, wallet = { currencies = { coin = 0 } },
            inventory = { items = {} } } }
    local sc = game_c:capability("story")
    sc:start("c")
    local ok_c, err_c = pcall(function() return sc:reply("c#1") end)
    H.falsy(ok_c, "命令桥栈内重入使 reply 中止")
    H.truthy(type(err_c) == "table" and err_c.code == "story_reentry", "story_reentry 原值冒泡")
    H.truthy(reentry_seen ~= nil and reentry_seen.code == "story_reentry", "栈内探针同码")
    H.truthy(game_c._state.sections.story.runtime.applied_command == nil,
        "无回执钩子 → 无恢复标记（恢复=重执行而非跳过）")
    local rc = sc:resume()
    H.eq("prompt", rc.status, "resume 重执行自定义命令后推进至 c2")
    H.eq(3, game_c._state.sections.story.runtime.frames[1].index, "游标已越过命令步")
end)

------------------------------------------------------------------
-- ⑦ 跨会话不误拦
------------------------------------------------------------------

H.test("⑦ 跨会话不误拦：A 推进栈内 B 的 reply 全可用、回执按会话隔离（B 无 A 回执）、A 正常完成后自身可用", function()
    local kit_a = bridge.wire{ effects = true }
    local game_a, game_b
    local b_reply_ok = nil
    game_b = multi.new_game{ game_id = "rec-iso-b",
        capabilities = { story_cap.def{}, wallet_cap.def(), inventory_cap.def() },
        content = { story_segments = DOC_TALK, wallet = { currencies = { coin = 0 } },
            inventory = { items = {} } } }
    local sb = game_b:capability("story")
    sb:start("t") -- B 挂起于 t1
    game_a = compose("rec-iso-a", kit_a, DOC_CMD, { listeners = { function(ev)
        if ev == "wallet_changed" then
            -- A 推进栈内：B 的 reply 正常（跨会话不误拦）
            local ok, r = pcall(function() return sb:reply("t#1") end)
            b_reply_ok = ok and r.success or nil
            -- B 无 A 的回执（按会话隔离）
            H.truthy(txn_gate.receipt(game_b._state) == nil, "B 会话无 A 的回执")
        end
    end } })
    local sa = game_a:capability("story")
    sa:start("b")
    local r = sa:reply("b#1") -- A 正常提交（监听器内驱动 B）
    H.eq("prompt", r.status, "A 正常提交")
    H.truthy(b_reply_ok == true, "A 栈内 B reply 成功（跨会话不误拦）")
    H.eq("t2", sb:pending_prompt().text, "B 已推进至 t2")
    H.truthy(txn_gate.receipt(game_b._state) == nil, "B 全程无回执（未跑事务）")
    H.truthy(txn_gate.receipt(game_a._state).notified == true, "A 回执完整")
    -- A 完成后自身可用（门闩不残留）
    H.eq(50, game_a:capability("wallet"):balance("coin"), "A 已扣态")
    game_a:capability("wallet"):grant("coin", 1)
    H.eq(51, game_a:capability("wallet"):balance("coin"), "A grant 正常")
    local r2 = sa:reply("b#3")
    H.eq("completed", r2.status, "A 剧情完成（自身不再被拦）")
end)

------------------------------------------------------------------
-- ⑧ 门闩异常复位
------------------------------------------------------------------

H.test("⑧ 门闩异常复位：blocked/通知异常/重入/预算各错误路径后 grant 与 reply/resume 均可用、事务窗口与推进门闩不残留", function()
    -- A. blocked：窗口已 cancel、推进门闩已清
    local kit = bridge.wire{ effects = true }
    local game = compose("rec-reset-blk", kit, DOC_CMD, { balances = { coin = 10 } })
    local s = game:capability("story")
    s:start("b")
    H.expect_error_code("story_command_blocked", s.reply, s, "b#1")
    H.falsy(txn_gate.active(game._state), "blocked 后事务窗口已清")
    game:capability("wallet"):grant("coin", 1) -- 窗口复位证
    H.eq(11, game:capability("wallet"):balance("coin"), "grant 可用")
    game:capability("wallet"):grant("coin", 99) -- 110
    local r = s:resume() -- 推进门闩复位证
    H.eq("prompt", r.status, "resume 可用（重执行成功）")

    -- B. 通知异常：窗口与门闩复位
    local kit2 = bridge.wire{ effects = true }
    local ntf_fired = false
    local game2 = compose("rec-reset-ntf", kit2, DOC_CMD, { listeners = { function(ev)
        if ev == "wallet_changed" and not ntf_fired then
            ntf_fired = true
            error("boom-reset", 0)
        end
    end } })
    local s2 = game2:capability("story")
    s2:start("b")
    local ok, err = pcall(function() return s2:reply("b#1") end)
    H.falsy(ok, "通知异常路径")
    H.eq("boom-reset", err, "原值")
    H.falsy(txn_gate.active(game2._state), "通知异常后窗口已清")
    game2:capability("wallet"):grant("coin", 1)
    H.eq(51, game2:capability("wallet"):balance("coin"), "grant 可用")
    H.eq("prompt", s2:resume().status, "resume 可用（标记消费跳过）")

    -- C. story_reentry（通知栈内）：外层推进门闩复位
    local kit3 = bridge.wire{ effects = true }
    local re_fired = false
    local game3
    game3 = compose("rec-reset-re", kit3, DOC_CMD, { listeners = { function(ev)
        if ev == "wallet_changed" and not re_fired then
            re_fired = true
            pcall(function() return game3:capability("story"):reply("b#1") end)
            error("boom-re", 0)
        end
    end } })
    local s3 = game3:capability("story")
    s3:start("b")
    local ok_re, err_re = pcall(function() return s3:reply("b#1") end)
    H.falsy(ok_re, "重入异常路径中止")
    H.eq("boom-re", err_re, "原值（字符串恒等）")
    game3:capability("wallet"):grant("coin", 1)
    H.eq(51, game3:capability("wallet"):balance("coin"), "grant 可用（重入异常后）")
    H.eq("prompt", s3:resume().status, "resume 可用（重入异常后）")

    -- D. 预算截断：门闩复位、循环保护仍在（resume 再遇预算错误，资源零变化）
    local kit4 = bridge.wire{ effects = true }
    local game4 = compose("rec-reset-budget", kit4, DOC_LOOP, { step_budget = 3 })
    local s4 = game4:capability("story")
    H.expect_error_code("story_budget_exceeded", s4.start, s4, "loop_a")
    game4:capability("wallet"):grant("coin", 1)
    H.eq(101, game4:capability("wallet"):balance("coin"), "grant 可用（预算异常后）")
    H.expect_error_code("story_budget_exceeded", s4.resume, s4)
    H.eq(101, game4:capability("wallet"):balance("coin"), "预算保护仍在、零资源变化")
end)

------------------------------------------------------------------
-- ⑨ 原 prompt/游标版本坏档检查保留 + 恢复标记坏档逐条 + pending=nil 无标记合法
------------------------------------------------------------------

H.test("⑨ 坏档检查：原 prompt_id 重算/类型一致/游标各分支坏形逐条保留、恢复标记坏形（非true/共存/末端非命令步）逐条拒绝、pending=nil 无标记恢复合法", function()
    -- 基档：纯对白文档 d1 已回应、d2 挂起（cursor={index=2}）
    local game = multi.new_game{ game_id = "rec-badsave",
        capabilities = { story_cap.def{} }, content = { story_segments = DOC_TALK } }
    local s = game:capability("story")
    s:start("t")
    s:reply("t#1")
    local record = game:save()
    H.truthy(record.sections.story.data.runtime.pending ~= nil
        and record.sections.story.data.runtime.pending.prompt_id == "t#2", "基档 t2 挂起")

    local function expect_invalid(mutate, hint)
        local bad = deepcopy(record)
        mutate(bad)
        local err = H.expect_error_code("save_invalid", restore_pure, bad, DOC_TALK)
        H.contains({ err.message }, hint, "坏档消息含字段名/线索")
        return err
    end

    -- 原 prompt/游标版本坏档检查（原断言保留，不削弱）：
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.pending.prompt_id = "t#999"
    end, "与游标重算结果")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.pending.kind = "choice"
    end, "pending.kind=choice 与游标指向的步骤类型不一致")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.cursor = "junk"
    end, "必须是非空数组")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.cursor = {}
    end, "必须是非空数组")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[1].index = "x"
    end, "必须是 {index, via} 表")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[1].index = 99
    end, "越界")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[1] = 3
    end, "必须是 {index, via} 表")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.segment_id = "ghost_seg"
    end, "不存在")

    -- 恢复标记坏形逐条拒绝（新不变量，坏档检查不削弱）：
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.applied_command = "yes"
    end, "applied_command 必须为 true 或 null")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.applied_command = true -- 与 pending 共存
    end, "不得共存")
    expect_invalid(function(bad)
        bad.sections.story.data.runtime.pending = nil
        bad.sections.story.data.runtime.cursor[1].index = 1 -- 末端=dialogue 步（非命令步）
        bad.sections.story.data.runtime.applied_command = true
    end, "恢复标记只指向命令步")

    -- pending=nil 无标记 = 合法 mid-advance 恢复态（不变量修订的正向面）：restore 后
    -- resume 重驱机器重发当前提示（dialogue 步重放语义、prompt_id 重算一致）。
    local legal = deepcopy(record)
    legal.sections.story.data.runtime.pending = nil
    local game2 = restore_pure(legal, DOC_TALK)
    local s2 = game2:capability("story")
    H.truthy(s2:is_busy(), "pending=nil 恢复态 busy")
    H.falsy(s2:pending_prompt() ~= nil, "pending_prompt 视图与档一致（无 pending）")
    local r = s2:resume()
    H.eq("prompt", r.status, "resume 重驱至当前步")
    H.eq("t#2", r.prompt.prompt_id, "原 prompt_id 重发一致")
end)

------------------------------------------------------------------
-- ⑩ 危险栈内 save 明确拒绝
------------------------------------------------------------------

H.test("⑩ 危险栈内 save 明确拒绝：窗口内 save_in_transaction、窗口关闭后可存且记录形状正确（标记随档/桥节恒空）、无桥纯资源会话不受影响", function()
    -- A. 通知回调栈内 save 拒绝；拒绝异常本身成为通知异常 → 恢复标记路径照常闭合
    local kit = bridge.wire{ effects = true }
    local game
    game = compose("rec-save-refuse", kit, DOC_CMD, { listeners = { function(ev)
        if ev == "wallet_changed" then
            game:save() -- 危险栈内：明确拒绝（异常即通知异常）
        end
    end } })
    local s = game:capability("story")
    s:start("b")
    local err = H.expect_error_code("save_in_transaction", s.reply, s, "b#1")
    H.truthy(type(err.message) == "string" and #err.message > 0, "拒绝消息含处置指引")
    H.eq(50, game:capability("wallet"):balance("coin"), "拒绝不改变已提交状态")
    -- 窗口关闭后可存：记录形状 = story.runtime{pending=nil, applied_command=true} + 桥节恒空
    local record = game:save()
    local st = record.sections.story.data
    H.truthy(st.runtime ~= nil and st.runtime.pending == nil
        and st.runtime.applied_command == true, "恢复标记随档（可持久化恢复点）")
    H.truthy(next(record.sections.story_resources.data) == nil, "桥节恒空（标记在 story 节）")
    -- restore + resume：恰一次收尾
    local game2 = restore_with(record, DOC_CMD)
    local s2 = game2:capability("story")
    H.eq("prompt", s2:resume().status, "restore+resume 跳过已提交命令")
    H.eq(50, game2:capability("wallet"):balance("coin"), "恰一次")

    -- B. 无桥纯资源会话（无 story runtime，无必坏档面）：窗口内 save 不拒绝
    local refused = false
    local game3
    game3 = multi.new_game{ game_id = "rec-save-nobridge",
        capabilities = { wallet_cap.def(), inventory_cap.def(), transact_cap.def(),
            rules_cap.def() },
        content = content(DOC_TALK, { coin = 100 }),
        listeners = { function()
            local ok = pcall(function() return game3:save() end)
            refused = not ok
            error("boom-nobridge", 0)
        end } }
    local ok3, err3 = pcall(function()
        return game3:capability("rules"):apply{ effects = { charge = { coin = 5 } } }
    end)
    H.falsy(ok3, "通知异常中止")
    H.eq("boom-nobridge", err3, "原值")
    H.falsy(refused, "无桥会话窗口内 save 不拒绝（能力边界：拒绝面在 story 桥）")
end)

------------------------------------------------------------------
-- ⑪ 机器标记消费单元（legacy 形状不受影响）
------------------------------------------------------------------

H.test("⑪ 机器标记消费单元：legacy 形状 runtime（无 applied_command 键）命令照常执行、有标记跳过且端口零调用、游标越过命令步、标记消费清空", function()
    local doc = { version = 1, segments = { { name = "m", steps = {
        { kind = "dialogue", speaker = "m", text = "m1" },
        { kind = "command", name = "custom", args = { "x" } },
        { kind = "dialogue", speaker = "m", text = "m2" } } } } }
    local segment = doc.segments[1]
    local calls = 0
    local function make_ectx(index, applied)
        return {
            runtime = {
                segment_id = "m",
                frames = { { steps = segment.steps, index = index, via = nil } },
                pending = nil,
                applied_command = applied,
            },
            content = { story_segments = doc },
            placeholders = nil,
            senv = { variables = {}, completed = {} },
            step_budget = nil,
            ports = {
                evaluate_when = function() return false end,
                eval_expr = function() return nil end,
                exec_command = function() calls = calls + 1 end,
                mark_completed = function() end,
                on_log = function() end,
            },
        }
    end
    -- legacy 形状（无键）：命令照常执行（端口被调）
    local e1 = make_ectx(2, nil)
    local out1 = story_machine.advance(e1)
    H.eq("prompt", out1.status, "legacy 形状推进至 m2")
    H.eq(1, calls, "无标记 → 命令端口执行恰一次")
    H.eq(3, e1.runtime.frames[1].index, "游标越过命令步")
    H.eq("m#3", out1.prompt.prompt_id, "m2 挂起 prompt_id")
    -- 恢复形状（applied_command=true）：跳过重执行（端口零调用）、游标越过、标记消费
    local e2 = make_ectx(2, true)
    local out2 = story_machine.advance(e2)
    H.eq("prompt", out2.status, "标记消费后推进至 m2")
    H.eq(1, calls, "有标记 → 命令端口零调用（跳过重执行）")
    H.eq(3, e2.runtime.frames[1].index, "游标越过命令步")
    H.eq(nil, e2.runtime.applied_command, "标记消费后清空")
    H.eq("m#3", out2.prompt.prompt_id, "m2 挂起 prompt_id（标记路径）")
end)

io.write("-- tests/test_story_command_recovery.lua 用例执行完毕\n")
