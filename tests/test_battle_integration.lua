-- tests/test_battle_integration.lua -- battle 可选能力端到端集成验收（任务 D，串行最后）。
-- 依据：合同 .zcode/battle-contract.md §3.4/§3.5/§3.7/§3.8 + §4 集成顺序 + §5 验收清单
-- （2 确定性重放/存读随机往返、3 胜负恰一次、4 结算恰一次与回执三态、5 分节存档坏档、
-- 6 资源桥可选、7 预算；本文件为任务 D 交付，run_tests.lua 接线归集成者——只追加不删）。
-- 范围声明：本文件验证「fixture 能力装配 × 冻结接口」端到端语义；C# 未迁能力
-- （个体系/位置系终局条件、伤害曲线乘数、技能 buff 网格 AI，§6 非目标）不在断言面内，
-- 不假称全部 C# 战斗已迁移。
-- 可独立运行自验（package.path 前置与 run_tests.lua:12 同法，先例
-- tests/test_resources_transact.lua）；任务 A/B/C 源文件（kernel/multi/battle_machine.lua /
-- battle_random.lua / battle_settlement.lua）落盘前本文件加载即报错（响亮失败，不静默跳过）。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local session_state = require("kernel.multi.session_state")
local battle_machine = require("kernel.multi.battle_machine")
local battle_settlement = require("kernel.multi.battle_settlement")
local battle_def = require("tests.fixtures.multi_battle")
local wallet_def = require("kernel.multi.resources.wallet")
local inventory_def = require("kernel.multi.resources.inventory")
local transact_def = require("kernel.multi.resources.transact")
local txn_gate = require("kernel.multi.resources.txn_gate")

H.current_file = "tests/test_battle_integration.lua"

------------------------------------------------------------------
-- 本地断言辅助（tests/helpers.lua 无深比较；先例 test_resources_transact.lua）
------------------------------------------------------------------

local function deep_eq(a, b)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    local count = 0
    for k, v in pairs(a) do
        count = count + 1
        if not deep_eq(v, b[k]) then
            return false
        end
    end
    for _ in pairs(b) do
        count = count - 1
    end
    return count == 0
end

local function result_blocked_code(res, expected_code, where)
    H.truthy(type(res) == "table", where .. "：应返回 result 表，实际 " .. tostring(res))
    H.truthy(res.success == false, where .. "：应返回拒绝 result（success=false）")
    if expected_code ~= nil then
        H.eq(res.code, expected_code, where .. "：拒绝 code")
    end
end

------------------------------------------------------------------
-- 会话装配助手
------------------------------------------------------------------

-- 合同 §3.4 硬约束的被禁模块确切键名（package.loaded 键 = require 名）。
local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

-- fixture 允许的 require 目标全集合（§2 硬约束：fixture 恰 kernel/multi/* 与 kernel/util.lua；
-- battle_random 仅经 pcall(require, ...) 特性探测用于存档随机源重建，同为 kernel/multi/*）。
-- 2026-11-22 生产化批：装配已迁至生产入口 kernel/multi/battle.lua，fixture 降薄为
-- 委托适配（恰 require kernel.multi.battle，其自身 require 集恰 kernel/util.lua +
-- kernel/multi/*，见生产入口文件头）——白名单同步加其委托目标（必要最小伴随调整，
-- 装配单源不变；kernel.multi.battle 的白名单性由 .zcode/verify_battle_public.py 独立复查）。
local FIXTURE_ALLOWED_REQUIRES = {
    ["kernel.util"] = true,
    ["kernel.multi.session_state"] = true,
    ["kernel.multi.battle_machine"] = true,
    ["kernel.multi.battle_settlement"] = true,
    ["kernel.multi.resources.txn_gate"] = true,
    ["kernel.multi.battle_random"] = true,
    ["kernel.multi.battle"] = true,
}

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

-- 1v1 标准阵：hero（速 3 力 7）对 minion（速 2 血 12）；缺省伤害策略=零随机直伤 power
-- （§3.2 修订显式缺省策略），hero 两击（7+7>12）击杀 minion → all_enemies_defeated → win。
local function std_units()
    return {
        { id = "hero", team = 1, hp = 30, max_hp = 30, action_speed = 3, power = 7 },
        { id = "minion", team = 2, hp = 12, max_hp = 12, action_speed = 2, power = 3 },
    }
end

local function std_completion()
    return {
        win_conditions = { { kind = "all_enemies_defeated" } },
        lose_conditions = { { kind = "player_team_defeated" } },
    }
end

-- build_game(opts)：opts = { seed, units, completion, max_ticks, calculate, reward_sink,
--   resources=bool, game_id, extra_listeners={fn...} } -> game, events, handle, content
local function build_game(opts)
    opts = opts or {}
    local events = {}
    local battle_content = {
        units = opts.units or std_units(),
        completion = opts.completion or std_completion(),
        seed = opts.seed or 20261122,
    }
    if opts.max_ticks ~= nil then
        battle_content.max_ticks = opts.max_ticks
    end
    if opts.calculate ~= nil then
        battle_content.calculate = opts.calculate
    end
    if opts.reward_sink ~= nil then
        battle_content.reward_sink = opts.reward_sink
    end
    local content = { battle = battle_content }
    if opts.resources then
        content.wallet = { currencies = { alpha = 0, beta = 0 } }
        content.inventory = { items = { trophy = { name = "战利品", stack_limit = 5 } } }
    end
    local capabilities = { battle_def }
    if opts.resources then
        -- transact 排依赖之后（resources-contract §3.1/B：依赖先行 setup）
        capabilities = { battle_def, wallet_def.def(), inventory_def.def(), transact_def.def() }
    end
    local listeners = { function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end }
    for _, fn in ipairs(opts.extra_listeners or {}) do
        listeners[#listeners + 1] = fn
    end
    local game = multi.new_game{
        game_id = opts.game_id or "battle-integration",
        capabilities = capabilities,
        content = content,
        listeners = listeners,
    }
    return game, events, game:capability("battle"), content
end

-- 驱动战斗直至终局（有界循环，预算面不挂死）：行动中先命令当前行动者（攻击者=attack，
-- 其余=wait——wait 不提交主行动结束回合，§3.2）；等待态 advance。覆盖恢复入口可能处于
-- action 相位的存读场景（advance 对 action 相位 fail invalid_argument，battle_machine.lua:701-703）。
local function drive_until_ended(handle, attacker, target, max_steps)
    local steps = 0
    while true do
        local view = handle.view()
        if view ~= nil and view.phase == "ended" then
            return steps
        end
        steps = steps + 1
        if steps > (max_steps or 200) then
            H.fail("drive_until_ended 超界：" .. tostring(steps) .. " 步未终局（有界防护）。")
        end
        if view.phase == "action" then
            local acting = view.acting_unit_id
            if acting == attacker then
                handle.act("attack", { unit_id = attacker, target_id = target })
            else
                handle.act("wait", { unit_id = acting })
            end
        else
            local adv = handle.advance()
            if adv.success == false then
                H.fail("advance 拒绝：" .. tostring(adv.message))
            end
        end
    end
end

-- 从账本容器定位 entry（镜像 fixture 的扫描判据：run_id+battle_id 非空串）。
local function find_entry(ledger)
    local found = {}
    local function visit(t, depth)
        if type(t) ~= "table" or depth > 4 then
            return
        end
        if type(t.run_id) == "string" and t.run_id ~= ""
            and type(t.battle_id) == "string" and t.battle_id ~= "" then
            found[#found + 1] = t
            return
        end
        for _, v in pairs(t) do
            visit(v, depth + 1)
        end
    end
    visit(ledger, 0)
    return found[1]
end

local function battle_section(game)
    return session_state.section_data(game._state, "battle")
end

------------------------------------------------------------------
-- 1) def 形状 / require 白名单静态扫描 / package.loaded 隔离（§5.1 fixture 面）
------------------------------------------------------------------

H.test("def 形状 requires={} 与 fixture require 白名单静态扫描、legacy 隔离", function()
    H.eq(battle_def.name, "battle", "def.name")
    H.eq(battle_def.version, 1, "def.version")
    H.truthy(type(battle_def.requires) == "table" and #battle_def.requires == 0,
        "def.requires 应为空数组（独立可装，不强制 MUD/story/clock/resources）")
    H.truthy(type(battle_def.setup) == "function", "def.setup 应为函数")

    -- 静态扫描 fixture 源码内全部 kernel.* 字符串字面量，逐一落在白名单内。
    local file = assert(io.open(ROOT .. "/tests/fixtures/multi_battle.lua", "r"))
    local text = file:read("*a")
    file:close()
    for name in text:gmatch("[%w_.]*kernel%.[%w_.]+") do
        if name:sub(1, 7) == "kernel." then
            H.truthy(FIXTURE_ALLOWED_REQUIRES[name],
                "fixture 出现白名单外的 kernel 模块引用：" .. name)
        end
    end
    for _, legacy in ipairs(FORBIDDEN_LEGACY) do
        if text:find(legacy, 1, true) then
            H.fail("fixture 源码出现被禁 legacy 模块名：" .. legacy)
        end
    end

    -- 隔离断言：清缓存重载 fixture 后，被禁 legacy 键全程为 nil（只可能因 fixture 自身
    -- require 链拉起 legacy 而失败；先例 test_multi_game_integration.lua 口径）。
    package.loaded["tests.fixtures.multi_battle"] = nil
    local ok, _ = pcall(require, "tests.fixtures.multi_battle")
    H.truthy(ok, "fixture 重载应成功")
    assert_forbidden_absent("require fixture 后")
end)

------------------------------------------------------------------
-- 2) content.battle 键冻结：未知键 / gold_drop_chance 撤销键响亮拒绝
------------------------------------------------------------------

H.test("content.battle 未知键与已撤销 gold_drop_chance 键拒绝（invalid_argument）", function()
    local ok, err = pcall(multi.new_game, {
        game_id = "battle-bad-key",
        capabilities = { battle_def },
        content = { battle = { units = std_units(), seed = 1, gold_drop_chance = 0.5 } },
    })
    H.falsy(ok, "含已撤销键 gold_drop_chance 的装配应失败")
    H.truthy(type(err) == "table" and err.code == "invalid_argument",
        "应抛 invalid_argument，实际 " .. tostring(err))

    local ok2, err2 = pcall(multi.new_game, {
        game_id = "battle-unknown-key",
        capabilities = { battle_def },
        content = { battle = { units = std_units(), seed = 1, magic_power = 9 } },
    })
    H.falsy(ok2, "未知键 magic_power 的装配应失败")
    H.truthy(type(err2) == "table" and err2.code == "invalid_argument",
        "应抛 invalid_argument，实际 " .. tostring(err2))
end)

------------------------------------------------------------------
-- 3) begin / battle_started 恰一次 / 重复 begin 拒绝 / view 快照
------------------------------------------------------------------

H.test("begin 成功发布 battle_started 恰一次，重复 begin 拒绝，view 只读快照", function()
    local game, events, handle = build_game{}
    H.truthy(handle.view() == nil, "begin 前 view 应为 nil（未开始）")
    local res = handle:begin()
    H.truthy(res.success == true, "begin 应成功：" .. tostring(res.message))
    local started = 0
    for _, item in ipairs(events) do
        if item.event == "battle_started" then
            started = started + 1
        end
    end
    H.eq(started, 1, "battle_started 恰一次")
    result_blocked_code(handle:begin(), "already_begun", "重复 begin")

    local view = handle.view()
    H.truthy(view ~= nil, "begin 后 view 应为快照")
    H.eq(view.phase, "waiting", "初始 phase")
    H.eq(#view.units, 2, "单位数")
    H.eq(view.outcome, nil, "初始 outcome")
    H.truthy(view.random ~= nil and view.random.seed == 20261122,
        "快照随机源为纯表状态（含 seed）")
    for k, v in pairs(view.random) do
        if type(v) == "function" then
            H.fail("view().random 应为纯表状态（无函数键），发现 " .. tostring(k))
        end
    end
    -- 快照只读：改快照不影响会话
    view.units[1].hp = 999999
    H.eq(handle.view().units[1].hp, 30, "view 为只读快照（深拷贝）")
end)

------------------------------------------------------------------
-- 4) 时间轴选择序 + 预算耗尽 battle_budget_exhausted 有界（§5.7）
------------------------------------------------------------------

H.test("时间轴高速度先动；max_ticks 耗尽 fail(battle_budget_exhausted) 有界", function()
    local _, _, handle = build_game{}
    handle:begin()
    local adv = handle:advance()
    H.truthy(adv.success == true, "首次 advance 应成功")
    H.eq(adv.acting_unit_id, "hero", "速度 3 的 hero 先就绪（gauge↓→speed↓→id↑）")

    -- 预算面：全员速度 1 + max_ticks=2 → 无人能到 100 → fail，且循环有界不挂死。
    local units_slow = {
        { id = "a", team = 1, hp = 10, max_hp = 10, action_speed = 1, power = 1 },
        { id = "b", team = 2, hp = 10, max_hp = 10, action_speed = 1, power = 1 },
    }
    local _, _, handle2 = build_game{ units = units_slow, max_ticks = 2 }
    handle2:begin()
    local ok, err = pcall(function() handle2:advance() end)
    H.falsy(ok, "预算耗尽应 fail")
    H.truthy(type(err) == "table" and err.code == "battle_budget_exhausted",
        "应抛 battle_budget_exhausted，实际 " .. tostring(err))
end)

------------------------------------------------------------------
-- 5) 行动拒绝族（机器校验直通：非行动者/友方目标/未知单位/主行动已提交/未开始/未知 kind）
------------------------------------------------------------------

H.test("行动拒绝：非行动者、友方目标、未知单位、重复主行动、未开始、未知 kind", function()
    local _, _, handle = build_game{}
    -- 未开始：act/advance 均 blocked（游戏内拒绝不抛错，§3.6）
    result_blocked_code(handle:act("attack", { unit_id = "hero", target_id = "minion" }),
        "battle_not_begun", "未开始 act")
    result_blocked_code(handle:advance(), "battle_not_begun", "未开始 advance")

    handle:begin()
    handle:advance() -- hero 行动
    -- 未知 unit：参数形状错 → fail(invalid_argument)（机器层）
    H.expect_error_code("invalid_argument", function()
        handle:act("attack", { unit_id = "ghost", target_id = "minion" })
    end)
    -- 未知 kind：fixture 层 fail(invalid_argument)
    H.expect_error_code("invalid_argument", function()
        handle:act("cast_skill", { unit_id = "hero" })
    end)
    -- 非当前行动者：result 拒绝（游戏内拒绝不抛错）
    result_blocked_code(handle:act("attack", { unit_id = "minion", target_id = "hero" }),
        nil, "非行动者") -- code 形状由机器定（reason），只断 success=false
    -- 友方目标（敌方校验）：result 拒绝
    result_blocked_code(handle:act("attack", { unit_id = "hero", target_id = "hero" }),
        nil, "友方目标")
    -- 合法攻击 + 主行动已提交面：guard 提交主行动并结束（Actions.cs:432-447）；
    -- 行动面外再次行动拒绝（no_unit_acting）。
    local res = handle:act("attack", { unit_id = "hero", target_id = "minion" })
    H.truthy(res.success == true, "合法攻击应成功：" .. tostring(res and res.message))
    result_blocked_code(handle:act("attack", { unit_id = "hero", target_id = "minion" }),
        nil, "行动面外再次行动")
    -- 推进直至 hero 再次就绪（minion gauge 先满——gauge↓→speed↓→id↑ 选择序）
    for _ = 1, 50 do
        local v = handle.view()
        if v.phase == "action" and v.acting_unit_id == "hero" then
            break
        end
        if v.phase == "action" then
            handle:act("wait", { unit_id = v.acting_unit_id })
        else
            handle:advance()
        end
    end
    H.eq(handle.view().acting_unit_id, "hero", "hero 行动中（guard 前置）")
    local guard_res = handle:act("guard", { unit_id = "hero" })
    H.truthy(guard_res.success == true, "guard 应成功并提交主行动")
    result_blocked_code(handle:act("wait", { unit_id = "hero" }), nil, "guard 结束后行动面外")
    -- 伤害面：缺省策略直伤 power=7，minion 12 → 5
    local view = handle.view()
    local minion_hp
    for _, u in ipairs(view.units) do
        if u.id == "minion" then
            minion_hp = u.hp
        end
    end
    H.eq(minion_hp, 5, "缺省伤害=直伤 attacker.power（零随机零修正，§3.2 修订）")
end)

------------------------------------------------------------------
-- 6) 胜负恰一次：battle_ended 恰一次、终局后行动拒绝、surrender lose（§5.3）
------------------------------------------------------------------

H.test("终局恰一次：击杀 win 与 surrender lose 的 battle_ended 各恰一次，终局后行动拒绝", function()
    -- win 路径：hero 两击杀 minion → all_enemies_defeated
    local game, events, handle = build_game{}
    handle:begin()
    drive_until_ended(handle, "hero", "minion")
    local view = handle.view()
    H.eq(view.phase, "ended", "win 后 phase")
    H.eq(view.outcome, "win", "win outcome")
    local ended_events = 0
    for _, item in ipairs(events) do
        if item.event == "battle_ended" then
            ended_events = ended_events + 1
            H.eq(item.payload.outcome, "win", "battle_ended payload.outcome")
        end
    end
    H.eq(ended_events, 1, "battle_ended 恰一次（跃迁观察一次发布）")
    -- 终局后：act → result 拒绝；advance → fail(invalid_argument)（battle_machine.lua:698-700
    -- 「已终局推进 fail」，与行动 API 的 result 拒绝分属两形，§3.2）；不再发布 battle_ended
    result_blocked_code(handle:act("attack", { unit_id = "hero", target_id = "minion" }),
        nil, "终局后 attack")
    H.expect_error_code("invalid_argument", function() handle:advance() end)
    H.eq(ended_events, 1, "终局后行动不重复发布 battle_ended")

    -- lose 路径：surrender 任意时刻 → lose；battle_ended{lose} 恰一次
    local game2, events2, handle2 = build_game{ game_id = "battle-surrender" }
    handle2:begin()
    local res = handle2:act("surrender", { unit_id = "hero" })
    H.truthy(res.success == true, "surrender 应成功（任意时刻，不必在行动中）")
    H.eq(handle2.view().outcome, "lose", "surrender → lose")
    local lose_events = 0
    for _, item in ipairs(events2) do
        if item.event == "battle_ended" and item.payload.outcome == "lose" then
            lose_events = lose_events + 1
        end
    end
    H.eq(lose_events, 1, "surrender 路径 battle_ended 恰一次")
end)

------------------------------------------------------------------
-- 7) 确定性（§5.2）：同 seed+同命令序列两次运行 trace 逐项一致
------------------------------------------------------------------

H.test("确定性：同 seed 同命令序列两次运行 trace 逐项一致", function()
    local function run_once(game_id)
        local _, _, handle = build_game{ game_id = game_id, seed = 777 }
        handle:begin()
        drive_until_ended(handle, "hero", "minion")
        return handle.view()
    end
    local view1 = run_once("battle-det-1")
    local view2 = run_once("battle-det-2")
    H.truthy(deep_eq(view1.trace, view2.trace), "同 seed 同命令 trace 逐项一致")
    H.eq(view1.outcome, view2.outcome, "终局一致")
    H.truthy(#view1.trace >= 2, "trace 含全部命令（可重放前提）")
end)

------------------------------------------------------------------
-- 8) 重放（§5.2）：新 bctx 重放终局一致；篡改任一条命令 → 失败给 failed_index
------------------------------------------------------------------

H.test("replay：新 bctx 重放 trace 一致；篡改命令失败并给出 failed_index", function()
    local _, _, handle = build_game{ game_id = "battle-replay-src", seed = 4242 }
    handle:begin()
    drive_until_ended(handle, "hero", "minion")
    local src_view = handle.view()
    -- 重放命令形状（battle_machine.lua:964-1021 冻结校验）：恰为 trace 条目全字段
    -- （index/tick/action_serial/kind/unit_id/target_unit_id/event_start_index/event_count），
    -- 直接以 trace 深拷贝作为命令序列。
    local commands = util.deepcopy(src_view.trace)
    H.truthy(#commands >= 1, "至少一条命令可重放")
    local fresh = battle_machine.new_battle{
        units = std_units(),
        completion = std_completion(),
        seed = 4242,
    }
    -- random 实参：另起一个同 seed 一次性 bctx 取其注入源（冻结签名 replay(bctx,commands,random)）
    local random_donor = battle_machine.new_battle{
        units = std_units(), completion = std_completion(), seed = 4242 }
    local rep = battle_machine.replay(fresh, commands, random_donor.random)
    H.truthy(rep.success == true, "重放应成功：" .. tostring(rep.error))
    H.truthy(deep_eq(fresh.trace, src_view.trace), "重放 trace 与原局逐项一致")
    H.eq(fresh.outcome, src_view.outcome, "重放终局一致")

    -- 篡改任一条命令 → replay 失败并给 failed_index（trace 逐字段一致性校验）
    local tampered = util.deepcopy(commands)
    tampered[1].kind = (tampered[1].kind == "attack") and "guard" or "attack"
    local fresh2 = battle_machine.new_battle{
        units = std_units(), completion = std_completion(), seed = 4242 }
    local rep2 = battle_machine.replay(fresh2, tampered, random_donor.random)
    H.truthy(rep2.success == false, "篡改后重放应失败")
    H.truthy(rep2.failed_index ~= nil, "失败应给出 failed_index")
end)

------------------------------------------------------------------
-- 9) 无桥结算恰一次（§5.4/§5.6）：缺省零奖励、run_id 幂等、settled 恰一次、不伪造 applied
------------------------------------------------------------------

H.test("无桥结算：缺省显式零奖励 settlement，run_id 幂等重试，battle_settled 恰一次", function()
    local game, events, handle = build_game{ game_id = "battle-settle-plain" }
    handle:begin()
    drive_until_ended(handle, "hero", "minion")

    local res = handle:settle()
    H.truthy(res.success == true, "settle 应成功：" .. tostring(res.message))
    H.truthy(util.is_nonempty_string(res.run_id), "run_id 非空（create_run_id 注入源驱动）")
    H.eq(res.outcome_field, "win", "结算 outcome")
    H.truthy(deep_eq(res.rewards, {}), "缺省 calculate → 显式零奖励空映射（非 nil，§3.3 修订）")
    H.eq(res.status, "completed", "结算完成 status")

    -- 账本阶段位：奖励仅入账本、不伪造 applied（无桥，§3.4）
    local hist = handle:history_view()
    H.eq(hist.run_id, res.run_id, "history_view run_id")
    local entry = hist.entry
    H.truthy(entry ~= nil, "history_view 应含 entry")
    H.truthy(entry.rewards_finalized == true, "finalized")
    H.truthy(entry.rewards_applied == false, "无桥 win 不伪造 rewards_applied")
    H.truthy(entry.history_recorded == true, "history_recorded")
    H.eq(entry.status, "completed", "status=completed")
    H.truthy(deep_eq(entry.rewards, {}), "账本奖励快照=空映射")

    -- battle_settled 恰一次（含 run_id/outcome/settlement）
    local settled_events = {}
    for _, item in ipairs(events) do
        if item.event == "battle_settled" then
            settled_events[#settled_events + 1] = item.payload
        end
    end
    H.eq(#settled_events, 1, "battle_settled 恰一次")
    H.eq(settled_events[1].run_id, res.run_id, "settled payload.run_id")
    H.eq(settled_events[1].outcome, "win", "settled payload.outcome")
    H.truthy(deep_eq(settled_events[1].settlement.rewards, {}), "settled payload.settlement.rewards")

    -- 重试 settle：幂等，不再发布、快照不变（重试不重掷）
    local res2 = handle:settle()
    H.truthy(res2.success == true, "重试 settle 应幂等成功")
    H.eq(res2.run_id, res.run_id, "重试 run_id 不变（首次结果固定）")
    H.truthy(deep_eq(res2.rewards, {}), "重试奖励快照不变不重掷")
    local settled_again = 0
    for _, item in ipairs(events) do
        if item.event == "battle_settled" then
            settled_again = settled_again + 1
        end
    end
    H.eq(settled_again, 1, "重试不再发布 battle_settled（status 守卫）")
end)

------------------------------------------------------------------
-- 10) 结算错误族（§5.4）：异 outcome conflict / 缺账本 resume missing / nil 奖励伪造拒绝
------------------------------------------------------------------

H.test("结算错误族：异 outcome conflict、缺账本 missing、nil 奖励门禁 rewards_missing", function()
    -- 异 outcome：篡改账本 entry.outcome（模拟坏状态）→ begin_run conflict
    local game, _, handle = build_game{ game_id = "battle-conflict" }
    handle:begin()
    handle:act("surrender", { unit_id = "hero" }) -- lose 终局
    local res = handle:settle()
    H.truthy(res.success == true, "lose 结算应成功")
    -- 经会话状态探针面直取账本（先例 test_multi_map_bridges 的 _state 探针）
    local ledger = battle_section(game).ledger
    H.truthy(util.is_table(ledger), "账本容器应存在")
    local entry = find_entry(ledger)
    H.truthy(entry ~= nil, "entry 应存在")
    entry.outcome = "win" -- 坏状态：与 battle 实际 outcome（lose）冲突
    H.expect_error_code("battle_settlement_conflict", function() handle:settle() end)

    -- 缺账本 resume → battle_settlement_missing（直接经冻结 API）
    H.expect_error_code("battle_settlement_missing", function()
        battle_settlement.resume({}, "ghost-run")
    end)

    -- win + calculate 返回 nil 奖励（缺决策）→ 门禁 battle_rewards_missing（§3.3 修订）：
    -- 空映射 {} 放行、nil 拒绝伪造——经 fixture 透传为结构化错误。
    local _, _, handle2 = build_game{
        game_id = "battle-nil-rewards",
        calculate = function() return { rewards = nil } end,
    }
    handle2:begin()
    drive_until_ended(handle2, "hero", "minion")
    H.expect_error_code("battle_rewards_missing", function() handle2:settle() end)
    local hist2 = handle2:history_view()
    H.truthy(hist2.entry ~= nil and hist2.entry.rewards_finalized == true,
        "固化已发生（finalized）")
    H.truthy(hist2.entry.status ~= "completed", "未 completed（门禁拒绝伪造）")
end)

------------------------------------------------------------------
-- 11) 回执三态（§5.4 修订）：完整提交 / 通知中断不重发 / 未提交可重试 / 非事务 sink 回执 nil
------------------------------------------------------------------

H.test("回执态①：transact 背书 sink 完整提交——恰一次发放、重试不重发", function()
    local sink_calls = 0
    -- 前置声明（Lua 作用域纪律）：sink/监听器闭包在 build_game 参数表内创建，当时
    -- `local game = build_game{...}` 的局部尚不在作用域内——闭包内的 game 会落为全局
    -- nil。先声明后赋值，闭包捕获的是本局部 upvalue。
    local game, events, handle
    game, events, handle = build_game{
        game_id = "battle-bridge-ok",
        resources = true,
        calculate = function() return { rewards = { alpha = 40 } } end,
        reward_sink = function(settlement)
            sink_calls = sink_calls + 1
            return game:capability("transact"):run{
                grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
        end,
    }
    handle:begin()
    drive_until_ended(handle, "hero", "minion")
    local res = handle:settle()
    H.truthy(res.success == true, "有桥 settle 应成功：" .. tostring(res.message))
    H.truthy(res.rewards ~= nil and res.rewards.alpha == 40, "奖励快照经账本")
    H.eq(sink_calls, 1, "sink 恰调用一次")
    H.eq(game:capability("wallet"):balance("alpha"), 40, "外部发放恰一次（余额 40）")
    local hist = handle:history_view()
    H.truthy(hist.entry.rewards_applied == true, "回执 committed=true → rewards_applied")
    H.eq(hist.entry.status, "completed", "completed")
    local settled_events = 0
    for _, item in ipairs(events) do
        if item.event == "battle_settled" then
            settled_events = settled_events + 1
        end
    end
    H.eq(settled_events, 1, "battle_settled 恰一次")
    -- 重试：不重发
    local res2 = handle:settle()
    H.truthy(res2.success == true, "重试幂等成功")
    H.eq(sink_calls, 1, "重试跳过 sink（rewards_applied 守卫）禁止重发")
    H.eq(game:capability("wallet"):balance("alpha"), 40, "余额不变（零重发）")
end)

H.test("回执态②：已提交但通知中断（committed=true,notified=false）——置 applied 不重发", function()
    local sink_calls = 0
    local throw_armed = true
    local game, events, handle -- 前置声明（同回执态①，sink 闭包捕获局部 upvalue）
    game, events, handle = build_game{
        game_id = "battle-bridge-notify-interrupt",
        resources = true,
        calculate = function() return { rewards = { alpha = 25 } } end,
        reward_sink = function(settlement)
            sink_calls = sink_calls + 1
            -- transact:run 通知段首个监听器异常 → 回执保持 committed=true/notified=false
            return game:capability("transact"):run{
                grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
        end,
        -- 武装监听器：仅首个 wallet_changed 抛错（通知中断形态）；其余事件放行。
        extra_listeners = { function(event, payload)
            if throw_armed and event == "wallet_changed" then
                throw_armed = false
                error({ code = "host_listener_boom", message = "宿主通知监听器中断" }, 0)
            end
        end },
    }
    handle:begin()
    drive_until_ended(handle, "hero", "minion")
    local res = handle:settle()
    H.truthy(res.success == true, "通知中断不改变结算成功面（pcall+回执判定）")
    H.eq(sink_calls, 1, "sink 恰一次")
    H.eq(game:capability("wallet"):balance("alpha"), 25, "外部奖励已提交（中断不回滚提交段）")
    local hist = handle:history_view()
    H.truthy(hist.entry.rewards_applied == true, "committed=true（含 notified=false）→ applied")
    H.eq(hist.entry.status, "completed", "completed")
    -- 重试：applied 已置 → 跳过 sink，禁止重发
    local res2 = handle:settle()
    H.truthy(res2.success == true, "重试幂等成功")
    H.eq(sink_calls, 1, "通知中断形态重试不重发（恰一次核心，§3.4 修订）")
    H.eq(game:capability("wallet"):balance("alpha"), 25, "余额不变")
end)

H.test("回执态③：sink 未获提交（blocked/回执 nil）——不置位不丢奖，重试可重调", function()
    local sink_calls = 0
    local sink_mode = "uncommitted" -- uncommitted（transact blocked）/ error（非事务异常）/ ok
    local game, events, handle -- 前置声明（同回执态①，sink 闭包捕获局部 upvalue）
    game, events, handle = build_game{
        game_id = "battle-bridge-uncommitted",
        resources = true,
        calculate = function() return { rewards = { alpha = 9 } } end,
        reward_sink = function(settlement)
            sink_calls = sink_calls + 1
            if sink_mode == "uncommitted" then
                -- 业务 blocked：未知币种 → transact:run 返回 blocked result（零改动零事件）
                return game:capability("transact"):run{ grant_currencies = { ghost_coin = 1 } }
            elseif sink_mode == "error" then
                error("sink 外部故障（非事务路径，回执应保持 nil）")
            end
            return game:capability("transact"):run{
                grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
        end,
    }
    handle:begin()
    drive_until_ended(handle, "hero", "minion")

    -- ③a：transact blocked → 回执 committed=false → 不置位，settle blocked 可重试
    local res = handle:settle()
    result_blocked_code(res, "rewards_not_committed", "未提交回执 → settle 拒绝")
    H.eq(sink_calls, 1, "sink 已调用一次")
    local hist = handle:history_view()
    H.truthy(hist.entry.rewards_finalized == true, "快照已固化")
    H.truthy(hist.entry.rewards_applied == false, "未提交不置位")
    H.truthy(hist.entry.status ~= "completed", "未 completed（先置 completed 丢奖励不可达）")
    H.truthy(deep_eq(hist.entry.rewards, { alpha = 9 }), "奖励快照未丢（不丢奖）")
    H.eq(game:capability("wallet"):balance("alpha"), 0, "外部零副作用")

    -- ③b：sink 非事务异常 → 回执 nil（未提交兜底语义）→ 同样不置位
    sink_mode = "error"
    local res_err = handle:settle()
    result_blocked_code(res_err, "rewards_not_committed", "回执 nil → settle 拒绝")
    H.eq(game:capability("wallet"):balance("alpha"), 0, "外部零副作用")

    -- 重试可重调 sink（换好 sink 模式）→ 完成，恰一次发放
    sink_mode = "ok"
    local res_ok = handle:settle()
    H.truthy(res_ok.success == true, "换提交路径后重试应成功")
    H.eq(sink_calls, 3, "重试重调 sink（committed=false/nil 允许重调，§3.4 修订）")
    H.eq(game:capability("wallet"):balance("alpha"), 9, "最终恰一次发放")
    local hist2 = handle:history_view()
    H.truthy(hist2.entry.rewards_applied == true, "applied")
    H.eq(hist2.entry.status, "completed", "completed")
    local settled_count = 0
    for _, item in ipairs(events) do
        if item.event == "battle_settled" then
            settled_count = settled_count + 1
        end
    end
    H.eq(settled_count, 1, "battle_settled 恰一次")
end)

------------------------------------------------------------------
-- 12) 恢复按账本阶段续（§3.8）：applied=true 未 completed 存档 → sink 跳过 → 续完恰一次
------------------------------------------------------------------

H.test("恢复按阶段续：applied=true 未 completed 的存档，重试跳过 sink 不重发并续完", function()
    local sink_calls = 0
    local game, _, handle -- 前置声明（sink 闭包捕获局部 upvalue；restored 同理）
    local restored
    game, _, handle = build_game{
        game_id = "battle-resume-stage",
        resources = true,
        calculate = function() return { rewards = { alpha = 33 } } end,
        reward_sink = function(settlement)
            sink_calls = sink_calls + 1
            return game:capability("transact"):run{
                grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
        end,
    }
    handle:begin()
    drive_until_ended(handle, "hero", "minion")
    -- 先在本会话完整结算一次（apply 提交发放 + completed），随后存档并篡改账本阶段位为
    -- 「已 apply 未 commit」中间态（模拟 apply 后、commit 前中断的账本形态）：
    -- entry.rewards_applied=true、history_recorded=false、status=finalized。
    local res = handle:settle()
    H.truthy(res.success == true, "本会话结算应成功")
    H.eq(game:capability("wallet"):balance("alpha"), 33, "本会话发放 33")
    local record = game:save()
    local data = record.sections.battle.data
    local entry = find_entry(data.ledger)
    H.truthy(entry ~= nil, "存档账本应含 entry（已结算）")
    H.truthy(entry.rewards_applied == true, "存档中间态前置：applied 已置（提交回执为证）")
    entry.history_recorded = false
    entry.status = "finalized"

    local sink_calls_before = sink_calls
    restored = multi.restore(record, {
        capabilities = { battle_def, wallet_def.def(), inventory_def.def(), transact_def.def() },
        content = {
            battle = {
                units = std_units(), completion = std_completion(), seed = 20261122,
                calculate = function() return { rewards = { alpha = 33 } } end,
                reward_sink = function(settlement)
                    sink_calls = sink_calls + 1
                    return restored:capability("transact"):run{
                        grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
                end,
            },
            wallet = { currencies = { alpha = 0, beta = 0 } },
            inventory = { items = { trophy = { name = "战利品", stack_limit = 5 } } },
        },
    })
    local rhandle = restored:capability("battle")
    local res2 = rhandle:settle()
    H.truthy(res2.success == true, "按账本阶段续结算应成功：" .. tostring(res2.message))
    H.eq(sink_calls - sink_calls_before, 0, "恢复侧 sink 零调用（applied 位守卫，零重发）")
    H.eq(res2.run_id, res.run_id, "幂等键=run_id（跨中断不变）")
    H.eq(restored:capability("wallet"):balance("alpha"), 33,
        "恢复会话钱包按档=33（存读连续；不因续结算重复发放成 66）")
    local hist = rhandle:history_view()
    H.truthy(hist.entry.history_recorded == true, "续 claim_history")
    H.eq(hist.entry.status, "completed", "续 completed")
end)

------------------------------------------------------------------
-- 13) 随机序列存读往返（§5.2 修订）：save→restore 后续走与不中断运行逐值一致
------------------------------------------------------------------

H.test("随机序列存读往返：中断续走与不中断运行 run_id/奖励/随机投影逐值一致", function()
    -- calculate 消耗随机（宿主结算器掷签，§3.3 修订：随机消耗归宿主注入），
    -- create_run_id 亦经注入源——两处消耗共同构成可观测的序列位置。
    local function calculate_port(bctx)
        local d = bctx.random.next_double(bctx.random)
        return { rewards = { alpha = math.floor(d * 1000) } }
    end

    -- 不中断参照：终局 → settle（消耗随机）→ 记录 run_id/rewards/随机投影
    local game_t, _, handle_t = build_game{ game_id = "battle-rand-ref", seed = 314159,
        calculate = calculate_port }
    handle_t:begin()
    drive_until_ended(handle_t, "hero", "minion")
    local res_t = handle_t:settle()
    H.truthy(res_t.success == true, "参照结算应成功")
    local proj_t = handle_t:view().random

    -- 中断组：终局 → save（settle 前）→ restore → settle
    local game_i, _, handle_i = build_game{ game_id = "battle-rand-int", seed = 314159,
        calculate = calculate_port }
    handle_i:begin()
    drive_until_ended(handle_i, "hero", "minion")
    local pre_proj = handle_i:view().random
    local record = game_i:save()
    local restored = multi.restore(record, {
        capabilities = { battle_def },
        content = { battle = { units = std_units(), completion = std_completion(),
            seed = 314159, calculate = calculate_port } },
    })
    local rhandle = restored:capability("battle")
    H.truthy(deep_eq(rhandle:view().random, pre_proj), "restore 后随机纯状态投影与存档一致")
    local res_i = rhandle:settle()
    H.truthy(res_i.success == true, "恢复后结算应成功：" .. tostring(res_i.message))
    H.eq(res_i.run_id, res_t.run_id, "create_run_id 序列位置逐值一致（同 seed 同位置→同 run_id）")
    H.truthy(deep_eq(res_i.rewards, res_t.rewards), "calculate 掷签序列位置一致（奖励逐值一致）")
    H.truthy(deep_eq(rhandle:view().random, proj_t), "结算后随机投影与不中断参照逐值一致")
end)

------------------------------------------------------------------
-- 14) 分节存档往返（§3.5/§5.5）：推进→save→restore→view/trace/账本逐项一致→续局
------------------------------------------------------------------

H.test("存读往返：view（含 trace 与随机投影）逐项一致，恢复后可续局结算", function()
    local game, _, handle = build_game{ game_id = "battle-save-1", seed = 8888 }
    handle:begin()
    handle:advance()
    handle:act("attack", { unit_id = "hero", target_id = "minion" })
    handle:advance()
    local view_before = handle.view()
    local record = game:save()
    H.eq(record.format, "multi-game", "record.format")
    H.eq(record.sections.battle.version, 1, "battle 节 version=1")
    H.truthy(util.is_array(record.sections.battle.data.battle.trace)
        and #record.sections.battle.data.battle.trace >= 1,
        "trace 全量入档（可重放前提）")
    for k, v in pairs(record.sections.battle.data.battle.random or {}) do
        if type(v) == "function" then
            H.fail("存档 bctx.random 应为纯表状态（无函数）")
        end
    end

    local restored = multi.restore(record, {
        capabilities = { battle_def },
        content = { battle = { units = std_units(), completion = std_completion(), seed = 8888 } },
    })
    local rhandle = restored:capability("battle")
    H.truthy(deep_eq(rhandle:view(), view_before), "restore 后 view 与存档前逐项一致")
    -- 续局：继续推进至终局并结算
    drive_until_ended(rhandle, "hero", "minion")
    H.eq(rhandle:view().outcome, "win", "续局终局")
    local res = rhandle:settle()
    H.truthy(res.success == true, "续局结算成功：" .. tostring(res.message))
    H.eq(rhandle:history_view().entry.status, "completed", "续局结算 completed")
end)

------------------------------------------------------------------
-- 15) 坏档拒绝族（§3.5/§5.5）：逐条 save_invalid
------------------------------------------------------------------

H.test("坏档族：非表/缺节/未知键/版本不符/函数值/循环引用/未知节 → save_invalid", function()
    local function make_record()
        local game, _, handle = build_game{ game_id = "battle-save-bad", seed = 12345 }
        handle:begin()
        handle:advance()
        return game:save()
    end
    local function expect_bad_save(record, where)
        local ok, err = pcall(multi.restore, record,
            { capabilities = { battle_def },
              content = { battle = { units = std_units(), completion = std_completion(),
                  seed = 12345 } } })
        H.falsy(ok, where .. "：坏档 restore 应失败")
        H.truthy(type(err) == "table" and err.code == "save_invalid",
            where .. "：应 save_invalid，实际 " .. tostring(err))
    end

    -- data 非表
    local r1 = make_record()
    r1.sections.battle.data = false
    expect_bad_save(r1, "data 非表")

    -- 缺 battle 键
    local r2 = make_record()
    r2.sections.battle.data = { ledger = {} }
    expect_bad_save(r2, "缺 battle 键")

    -- 未知顶层键
    local r3 = make_record()
    r3.sections.battle.data.extra = 1
    expect_bad_save(r3, "未知顶层键")

    -- 节 version 不符
    local r4 = make_record()
    r4.sections.battle.version = 2
    expect_bad_save(r4, "节 version 不符")

    -- 函数值（非纯可序列化）
    local r5 = make_record()
    r5.sections.battle.data.battle.random = { seed = 1, seq = 0, next_int = function() end }
    expect_bad_save(r5, "random 含函数值")

    -- 循环引用（validate 在深拷贝前拦截）
    local r6 = make_record()
    local cyclic = { phase = "waiting" }
    cyclic.self = cyclic
    r6.sections.battle.data.battle = cyclic
    expect_bad_save(r6, "循环引用")

    -- 注册能力节缺失
    local r7 = make_record()
    r7.sections.battle = nil
    expect_bad_save(r7, "battle 节缺失")

    -- 未知节
    local r8 = make_record()
    r8.sections.ghost = { version = 1, data = {} }
    expect_bad_save(r8, "未知节")

    -- 账本 entry.rewards 负数（通用映射非负整数，§3.3 修订）
    local r9 = make_record()
    r9.sections.battle.data.ledger = {
        ["run-bad"] = { run_id = "run-bad", battle_id = "battle", outcome = "win",
            rewards = { alpha = -1 }, rewards_finalized = true, rewards_applied = false,
            history_recorded = false, status = "finalized" } }
    expect_bad_save(r9, "奖励负数")
end)

------------------------------------------------------------------
-- 16) 双会话隔离 + battle_settled 监听器重入 settle（§5.4 恰一次/重入面）
------------------------------------------------------------------

H.test("双会话隔离与会话内重入：A 完成不影响 B；settled 监听器内重入 settle 幂等", function()
    -- 双会话：A 桥提交发放；B 桥未提交（其 sink 未跑）→ B 独立拒绝，互不污染
    local sink_a_calls, sink_b_calls = 0, 0
    local game_a, _, handle_a -- 前置声明（sink 闭包捕获局部 upvalue）
    local game_b, _, handle_b
    game_a, _, handle_a = build_game{
        game_id = "battle-iso-a", resources = true,
        calculate = function() return { rewards = { alpha = 11 } } end,
        reward_sink = function(settlement)
            sink_a_calls = sink_a_calls + 1
            return game_a:capability("transact"):run{
                grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
        end,
    }
    game_b, _, handle_b = build_game{
        game_id = "battle-iso-b", resources = true,
        calculate = function() return { rewards = { alpha = 22 } } end,
        reward_sink = function(settlement)
            sink_b_calls = sink_b_calls + 1
            return game_b:capability("transact"):run{ grant_currencies = { ghost = 1 } }
        end,
    }
    handle_a:begin()
    drive_until_ended(handle_a, "hero", "minion")
    handle_b:begin()
    drive_until_ended(handle_b, "hero", "minion")
    local res_a = handle_a:settle()
    H.truthy(res_a.success == true, "A 结算成功")
    H.eq(game_a:capability("wallet"):balance("alpha"), 11, "A 发放")
    result_blocked_code(handle_b:settle(), "rewards_not_committed", "B 独立未提交拒绝")
    H.eq(sink_b_calls, 1, "B sink 独立调用")
    H.eq(game_b:capability("wallet"):balance("alpha"), 0, "B 余额零污染")
    H.eq(sink_a_calls, 1, "A sink 恰一次（回执按会话隔离）")

    -- 会话内重入：battle_settled 监听器内重入 settle → 幂等 no-op（completed 守卫），
    -- 不重复发布、不栈溢出。
    local settled_count = 0
    local reentry_handle = nil
    local game_c, _, handle_c = build_game{
        game_id = "battle-reentry",
        extra_listeners = { function(event, payload)
            if event == "battle_settled" then
                settled_count = settled_count + 1
                -- 重入点：通知栈内再次 settle（账本已 completed → 幂等成功不发布）
                local inner = reentry_handle:settle()
                H.truthy(inner.success == true, "监听器内重入 settle 应幂等成功")
                H.truthy(inner.run_id == payload.run_id, "重入返回同 run_id")
            end
        end },
    }
    reentry_handle = handle_c
    handle_c:begin()
    drive_until_ended(handle_c, "hero", "minion")
    local res_c = handle_c:settle()
    H.truthy(res_c.success == true, "C 结算成功")
    H.eq(settled_count, 1, "重入不重复发布 battle_settled（恰一次）")
end)

------------------------------------------------------------------
-- 说明：账本直取经由 game._state（会话状态探针面，battle_section 助手，
-- 先例 test_multi_map_bridges 的 _state 探针口径）。
------------------------------------------------------------------

return nil
