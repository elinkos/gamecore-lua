-- tests/test_battle_public.lua -- battle 生产入口公共面专项（2026-11-22 生产化批）。
-- 生产入口 kernel/multi/battle.lua（通用装配自 tests/fixtures/multi_battle.lua 迁入，
-- fixture 降薄为单行委托适配，装配单源=生产入口）。本文件验证「非测试宿主直接使用」面：
--   ① 生产入口 def 形状 / require 白名单 / 零 tests.* 字面（静态）；
--   ② fixture 薄化保真：恰单行委托，不复制两套装配（静态）；
--   ③ 禁用 tests.* require 命名空间后，经生产入口完成 创建/运行/存读/结算 闭环
--      （零强制 MUD/story/clock/resources；缺省显式零奖励；真实源 run_id 生成与重放一致）；
--   ④ 资源奖励桥显式注入：提交回执恰一次 / 重试不重发 / 未提交可重调不丢奖；
--   ⑤ 恢复恰一次：applied=true 未 completed 中间态存档 → restore → 续结算零重发。
-- 验收编排 .zcode/verify_battle_public.py（BATTLE-PUBLIC-PASS，公共入口恰一次）。
-- 可独立运行自验（package.path 前置与 run_tests.lua:12 同法）。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local battle_public = require("kernel.multi.battle")
local wallet_def = require("kernel.multi.resources.wallet")
local inventory_def = require("kernel.multi.resources.inventory")
local transact_def = require("kernel.multi.resources.transact")

H.current_file = "tests/test_battle_public.lua"

------------------------------------------------------------------
-- 本地断言辅助（先例 test_battle_integration.lua）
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

local function read_text(rel)
    local file = assert(io.open(ROOT .. "/" .. rel, "r"))
    local text = file:read("*a")
    file:close()
    return text
end

-- 有界驱动至终局（先例 test_battle_integration.lua drive_until_ended：行动中当前
-- 行动者 attack、其余 wait 让位；等待态 advance；200 步预算防挂死）。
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
            H.truthy(adv.success == true, "advance 应成功：" .. tostring(adv.message))
        end
    end
end

-- 1v1 标准阵：hero 两击（7+7>12）杀 minion → win（缺省伤害=零随机直伤 power）。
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

local function std_content(opts)
    opts = opts or {}
    local battle = {
        units = std_units(),
        completion = std_completion(),
        seed = opts.seed or 20261122,
    }
    if opts.calculate ~= nil then
        battle.calculate = opts.calculate
    end
    if opts.reward_sink ~= nil then
        battle.reward_sink = opts.reward_sink
    end
    return { battle = battle }
end

-- 从账本容器定位 entry（镜像集成测试判据：run_id+battle_id 非空串，深度有界）。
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

------------------------------------------------------------------
-- ① 生产入口静态面：def 形状 / require 白名单 / 零 tests.* 字面
------------------------------------------------------------------

H.test("生产入口 def 形状、require 白名单静态扫描、零 tests.* 字面", function()
    H.eq(battle_public.name, "battle", "def.name")
    H.eq(battle_public.version, 1, "def.version")
    H.truthy(type(battle_public.requires) == "table" and #battle_public.requires == 0,
        "def.requires 应为空数组（独立可装，零强制 MUD/story/clock/resources）")
    H.truthy(type(battle_public.setup) == "function", "def.setup 应为函数")

    -- require 白名单（生产入口恰 kernel/util.lua + kernel/multi/* 五件，见其文件头）。
    -- kernel.multi.battle = 生产入口模块自身（文件头 require 样例自引用，允许）。
    local ALLOWED = {
        ["kernel.util"] = true,
        ["kernel.multi.session_state"] = true,
        ["kernel.multi.battle_machine"] = true,
        ["kernel.multi.battle_settlement"] = true,
        ["kernel.multi.resources.txn_gate"] = true,
        ["kernel.multi.battle"] = true,
    }
    local text = read_text("kernel/multi/battle.lua")
    for name in text:gmatch("[%w_.]*kernel%.[%w_.]+") do
        if name:sub(1, 7) == "kernel." then
            H.truthy(ALLOWED[name], "生产入口出现白名单外的 kernel 模块字面：" .. name)
        end
    end
    -- legacy 十模块零字面。
    for _, legacy in ipairs({
        "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
        "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
        "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
    }) do
        H.falsy(text:find(legacy, 1, true), "生产入口源码出现被禁 legacy 模块名：" .. legacy)
    end
    -- 测试命名空间零字面：无 require("tests....")，全文无 tests.<标识符> 形态。
    H.falsy(text:find("require%s*[%(%s]*[\"']tests%.", 1, false),
        "生产入口不得 require 任何 tests.* 命名空间")
    H.falsy(text:find("tests%.%a", 1, false),
        "生产入口全文不得出现 tests.<标识符> 字面（防反向依赖测试宿主）")
end)

------------------------------------------------------------------
-- ② fixture 薄化保真：恰单行委托生产入口，不复制两套装配
------------------------------------------------------------------

H.test("fixture 薄化：恰 require 生产入口单源委托、无装配代码残留", function()
    local text = read_text("tests/fixtures/multi_battle.lua")
    -- kernel.* 字面唯一性：全文（含注释）出现的 kernel.* 模块名恰为委托目标。
    for name in text:gmatch("[%w_.]*kernel%.[%w_.]+") do
        if name:sub(1, 7) == "kernel." then
            H.eq(name, "kernel.multi.battle", "fixture 的 kernel.* 字面应恰为委托目标")
        end
    end
    -- 剥注释后 require 集恰 = {kernel.multi.battle}（单行委托，零装配逻辑残留）。
    local body = text:gsub("%-%-%[%[%b[]%]%]", "")
        :gsub("%-%-[^\n]*", "")
    local reqs = {}
    for target in body:gmatch("require%s*[%(%s]+[\"']([^\"']+)[\"']") do
        reqs[#reqs + 1] = target
    end
    H.eq(#reqs, 1, "fixture 剥注释后应恰一条 require（单行委托）")
    H.eq(reqs[1], "kernel.multi.battle", "fixture 应恰委托生产入口")
    -- 薄化有界：行数远小于迁移前的 706 行装配本体（降薄而非搬运）。
    local lines = 0
    for _ in text:gmatch("[^\n]+") do
        lines = lines + 1
    end
    H.truthy(lines <= 60, "fixture 应为薄适配（≤60 行），实际 " .. tostring(lines) .. " 行")
end)

------------------------------------------------------------------
-- ③ 禁用 tests 命名空间：生产入口 创建/运行/存读/结算 闭环
------------------------------------------------------------------

H.test("禁用 tests 命名空间：生产入口创建→运行→存读→结算闭环（缺省显式零奖励）", function()
    -- 记录既有 tests.* 缓存键（本文件自身 require 的 helpers 等），闭环后比对无新增。
    local tests_keys_before = {}
    for k in pairs(package.loaded) do
        if type(k) == "string" and k:find("^tests%.") then
            tests_keys_before[k] = true
        end
    end
    local attempted = {}
    local old_require = require
    local function guarded_require(name)
        if type(name) == "string" and name:find("^tests%.") then
            attempted[#attempted + 1] = name
            error("tests 命名空间已禁用（生产入口不得依赖测试宿主）: " .. tostring(name), 0)
        end
        return old_require(name)
    end

    package.loaded["kernel.multi.battle"] = nil -- 强制真实重入生产入口模块体
    _G.require = guarded_require
    local ok, err = pcall(function()
        local def = require("kernel.multi.battle")
        local events = {}
        local content = std_content{}
        local game = multi.new_game{
            game_id = "battle-public-loop",
            capabilities = { def },
            content = content,
            listeners = { function(ev, payload)
                events[#events + 1] = { event = ev, payload = payload }
            end },
        }
        local handle = game:capability("battle")
        local begun = handle.begin() -- 点号形态（调用约定归一：首参非 handle 则按实参取）
        H.truthy(begun.success == true, "begin（点号形态）应成功：" .. tostring(begun.message))
        local again = handle:begin() -- 冒号形态重复 begin → 游戏内拒绝
        H.falsy(again.success == true, "重复 begin 应拒绝（已开始）")
        H.eq(again.code, "already_begun", "重复 begin code")
        -- 战斗已开始：推进 + 一次攻击后中途中断存档。
        handle:advance()
        handle:act("attack", { unit_id = "hero", target_id = "minion" })
        local record = game:save()
        H.eq(record.sections.battle.version, 1, "battle 节 version=1")
        local restored = multi.restore(record, {
            game_id = "battle-public-loop",
            capabilities = { def },
            content = content,
            listeners = { function(ev)
                events[#events + 1] = { event = ev, restored = true }
            end },
        })
        local rhandle = restored:capability("battle")
        drive_until_ended(rhandle, "hero", "minion")
        local settled = rhandle:settle()
        H.truthy(settled.success == true, "恢复会话结算应成功：" .. tostring(settled.message))
        H.truthy(type(settled.run_id) == "string"
                and settled.run_id:find("^battle%-run%-[0-9a-f]+%-[0-9a-f]+%-"
                    .. "[0-9a-f]+%-[0-9a-f]+$") ~= nil,
            "run_id 应为注入源真实生成（battle-run-XXXXXXXX-… 4 块），实际 "
                .. tostring(settled.run_id))
        H.eq(settled.status, "completed", "结算 completed")
        H.truthy(deep_eq(settled.rewards, {}),
            "缺省 calculate=显式零奖励空映射（非 nil，§3.3 修订）")
        -- battle_settled 恰一次（恢复会话发布；含 run_id/outcome/settlement）。
        local settled_events = 0
        for _, item in ipairs(events) do
            if item.event == "battle_settled" then
                settled_events = settled_events + 1
            end
        end
        H.eq(settled_events, 1, "battle_settled 恰一次（闭环全程）")
        -- 重试幂等：run_id 固定、不再发布。
        local res2 = rhandle:settle()
        H.truthy(res2.success == true, "重试 settle 幂等成功")
        H.eq(res2.run_id, settled.run_id, "重试 run_id 不变（首次结果固定）")
        settled_events = 0 -- 从头重扫（重试不得新增）
        for _, item in ipairs(events) do
            if item.event == "battle_settled" then
                settled_events = settled_events + 1
            end
        end
        H.eq(settled_events, 1, "重试不再发布 battle_settled")
        return settled.run_id
    end)
    _G.require = old_require -- 全路径复位（含失败路径）
    H.truthy(ok, "禁用 tests 命名空间的闭环应成功：" .. tostring(err))
    H.eq(#attempted, 0, "闭环零 tests.* require 尝试，实际尝试: "
        .. table.concat(attempted, ","))
    for k in pairs(package.loaded) do
        if type(k) == "string" and k:find("^tests%.") and not tests_keys_before[k] then
            H.fail("闭环期间 package.loaded 新增 tests.* 键: " .. k)
        end
    end
end)

H.test("真实源 run_id 重放一致：同 seed 同命令两次独立装配 run_id 逐值一致", function()
    local old_require = require
    _G.require = function(name)
        if type(name) == "string" and name:find("^tests%.") then
            error("tests 命名空间已禁用: " .. tostring(name), 0)
        end
        return old_require(name)
    end
    local ok, run_a, run_b = pcall(function()
        local def = require("kernel.multi.battle")
        local function run_once(game_id)
            local game = multi.new_game{
                game_id = game_id,
                capabilities = { def },
                content = std_content{ seed = 917431 },
                listeners = {},
            }
            local handle = game:capability("battle")
            handle:begin()
            drive_until_ended(handle, "hero", "minion")
            local res = handle:settle()
            H.truthy(res.success == true, "结算应成功：" .. tostring(res.message))
            return res.run_id
        end
        return run_once("battle-public-rid-a"), run_once("battle-public-rid-b")
    end)
    _G.require = old_require
    H.truthy(ok, "双会话 run_id 对照应成功: " .. tostring(run_a))
    H.truthy(type(run_a) == "string" and type(run_b) == "string"
            and run_a:find("^battle%-run%-") ~= nil,
        "run_id 应为注入源真实生成的 battle-run-… 形态")
    H.eq(run_a, run_b, "同 seed 同序列位置 → create_run_id 逐值一致（禁时钟/全局计数器）")
end)

------------------------------------------------------------------
-- ④ 资源奖励桥显式注入：回执恰一次 / 重试不重发 / 未提交可重调不丢奖
------------------------------------------------------------------

H.test("资源桥显式注入：transact 背书 sink 提交恰一次，重试不重发", function()
    local transact_handle
    local sink_calls = 0
    local game = multi.new_game{
        game_id = "battle-public-bridge-ok",
        capabilities = { battle_public, wallet_def.def(), inventory_def.def(),
            transact_def.def() },
        content = {
            battle = {
                units = std_units(), completion = std_completion(), seed = 20261122,
                calculate = function() return { rewards = { alpha = 40 } } end,
                reward_sink = function(settlement)
                    sink_calls = sink_calls + 1
                    return transact_handle:run{
                        grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
                end,
            },
            wallet = { currencies = { alpha = 0 } },
            inventory = { items = { trophy = { name = "战利品", stack_limit = 5 } } },
        },
        listeners = {},
    }
    transact_handle = game:capability("transact")
    local handle = game:capability("battle")
    handle:begin()
    drive_until_ended(handle, "hero", "minion")
    local res = handle:settle()
    H.truthy(res.success == true, "有桥结算应成功：" .. tostring(res.message))
    H.eq(sink_calls, 1, "sink 恰调用一次")
    H.eq(game:capability("wallet"):balance("alpha"), 40, "外部发放恰一次")
    H.truthy(handle:history_view().entry.rewards_applied == true,
        "提交回执 committed=true → rewards_applied 置位")
    H.eq(handle:history_view().entry.status, "completed", "completed")
    local res2 = handle:settle()
    H.truthy(res2.success == true, "重试幂等成功")
    H.eq(sink_calls, 1, "重试跳过 sink（applied 位守卫）禁止重发")
    H.eq(game:capability("wallet"):balance("alpha"), 40, "余额不变（零重发）")
end)

H.test("资源桥未提交回执（blocked）：settle blocked 不置位不丢奖，重试可重调至恰一次", function()
    local transact_handle
    local sink_mode = "ghost" -- ghost=未知币种 transact blocked / ok=正常提交
    local sink_calls = 0
    local game = multi.new_game{
        game_id = "battle-public-bridge-blocked",
        capabilities = { battle_public, wallet_def.def(), inventory_def.def(),
            transact_def.def() },
        content = {
            battle = {
                units = std_units(), completion = std_completion(), seed = 20261122,
                calculate = function() return { rewards = { alpha = 9 } } end,
                reward_sink = function(settlement)
                    sink_calls = sink_calls + 1
                    if sink_mode == "ghost" then
                        return transact_handle:run{ grant_currencies = { ghost_coin = 1 } }
                    end
                    return transact_handle:run{
                        grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
                end,
            },
            wallet = { currencies = { alpha = 0 } },
            inventory = { items = {} },
        },
        listeners = {},
    }
    transact_handle = game:capability("transact")
    local handle = game:capability("battle")
    handle:begin()
    drive_until_ended(handle, "hero", "minion")
    local res = handle:settle()
    H.truthy(res.success == false and res.code == "rewards_not_committed",
        "未获提交回执应 settle blocked(rewards_not_committed)")
    local hist = handle:history_view()
    H.truthy(hist.entry ~= nil and hist.entry.rewards_finalized == true, "快照已固化")
    H.truthy(hist.entry.rewards_applied == false, "未提交不置位")
    H.truthy(hist.entry.status ~= "completed", "未 completed（先置 completed 丢奖励不可达）")
    H.truthy(deep_eq(hist.entry.rewards, { alpha = 9 }), "奖励快照未丢")
    H.eq(game:capability("wallet"):balance("alpha"), 0, "外部零副作用")
    sink_mode = "ok"
    local res2 = handle:settle()
    H.truthy(res2.success == true, "重试（可重调 sink）应成功：" .. tostring(res2.message))
    H.eq(sink_calls, 2, "committed=false 允许重调 sink（2 次）")
    H.eq(game:capability("wallet"):balance("alpha"), 9, "最终恰一次发放")
    H.eq(handle:history_view().entry.status, "completed", "completed")
end)

------------------------------------------------------------------
-- ⑤ 恢复恰一次：applied=true 未 completed 中间态存档 → restore → 续结算零重发
------------------------------------------------------------------

H.test("恢复恰一次：applied 未 completed 中间态存档，restore 后续结算零 sink 调用", function()
    local transact_handle
    local sink_calls = 0
    local game = multi.new_game{
        game_id = "battle-public-recover",
        capabilities = { battle_public, wallet_def.def(), inventory_def.def(),
            transact_def.def() },
        content = {
            battle = {
                units = std_units(), completion = std_completion(), seed = 20261122,
                calculate = function() return { rewards = { alpha = 33 } } end,
                reward_sink = function(settlement)
                    sink_calls = sink_calls + 1
                    return transact_handle:run{
                        grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
                end,
            },
            wallet = { currencies = { alpha = 0 } },
            inventory = { items = {} },
        },
        listeners = {},
    }
    transact_handle = game:capability("transact")
    local handle = game:capability("battle")
    handle:begin()
    drive_until_ended(handle, "hero", "minion")
    local res = handle:settle()
    H.truthy(res.success == true, "首次结算应成功")
    H.eq(game:capability("wallet"):balance("alpha"), 33, "首次发放 33")
    local record = game:save()
    -- 构造「apply 已提交、commit 未完成」中间态（模拟 apply 后 commit 前中断）：
    local entry = find_entry(record.sections.battle.data.ledger)
    H.truthy(entry ~= nil and entry.rewards_applied == true, "存档中间态前置：applied 已置")
    entry.history_recorded = false
    entry.status = "finalized"

    local sink_before = sink_calls
    local restored = multi.restore(record, {
        game_id = "battle-public-recover",
        capabilities = { battle_public, wallet_def.def(), inventory_def.def(),
            transact_def.def() },
        content = {
            battle = {
                units = std_units(), completion = std_completion(), seed = 20261122,
                calculate = function() return { rewards = { alpha = 33 } } end,
                reward_sink = function(settlement)
                    sink_calls = sink_calls + 1
                    return transact_handle:run{
                        grant_currencies = { alpha = (settlement.rewards or {}).alpha or 0 } }
                end,
            },
            wallet = { currencies = { alpha = 0 } },
            inventory = { items = {} },
        },
        listeners = {},
    })
    local rhandle = restored:capability("battle")
    local res2 = rhandle:settle()
    H.truthy(res2.success == true, "按账本阶段续结算应成功：" .. tostring(res2.message))
    H.eq(sink_calls - sink_before, 0, "恢复侧 sink 零调用（applied 位守卫，零重发）")
    H.eq(res2.run_id, res.run_id, "幂等键=run_id（跨中断不变）")
    H.eq(restored:capability("wallet"):balance("alpha"), 33,
        "恢复会话钱包按档=33（存读连续，不重复发放）")
    H.eq(rhandle:history_view().entry.status, "completed", "续 completed")
end)
