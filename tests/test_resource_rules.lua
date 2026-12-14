-- tests/test_resource_rules.lua -- 资源规则能力独占单测（条件/效果声明层，2026-11-22 新增）。
-- 合同：.zcode/resource-rules-contract.md（2026-11-22）§3/§4。
-- 约定（合同 §4）：遵守 tests/helpers.lua（H.test/H.eq/H.expect_error_code）；驱动真实公共
-- multi API——真实 wallet/inventory/transact/rules def 经 multi.new_game 装配、真实 content
-- 切片、真实事件（on_event）、真实 game:save/multi.restore，不用桩 def；不 require 其他资源
-- 单测文件；package.path 前置与 run_tests.lua:12 同法，独立可运行自验；不接入 run_tests.lua
-- （接线归集成者，本文件不改 run_tests.lua）；纯内存驱动，不落盘、不与并行任务共享写文件。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local wallet_mod = require("kernel.multi.resources.wallet")
local inventory_mod = require("kernel.multi.resources.inventory")
local transact_mod = require("kernel.multi.resources.transact")

H.current_file = "tests/test_resource_rules.lua"

-- 合同 §4 的 legacy 十模块确切键名（package.loaded 键 = require 名，
-- 对齐 test_resources_transact.lua:26-30 名单）。
local LEGACY_KEYS = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

------------------------------------------------------------------
-- 本地断言辅助（测试私有；helpers.lua 无深比较）
------------------------------------------------------------------

local function dump(value)
    if type(value) == "table" then
        local parts = {}
        for k, v in pairs(value) do
            parts[#parts + 1] = tostring(k) .. "=" .. dump(v)
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return tostring(value)
end

local function deep_eq(a, b)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    local count = 0
    for k, v in pairs(a) do
        if not deep_eq(v, b[k]) then
            return false
        end
        count = count + 1
    end
    for _ in pairs(b) do
        count = count - 1
    end
    return count == 0
end

local function assert_eq_table(expected, actual, msg)
    if not deep_eq(expected, actual) then
        H.fail(string.format("%s\n    期望: %s\n    实际: %s",
            msg or "表不相等", dump(expected), dump(actual)))
    end
end

local function assert_blocked(res, code, msg)
    H.truthy(type(res) == "table", msg or "应返回 blocked result 表")
    H.eq(false, res.success, msg or "blocked result success 应为 false")
    H.eq("blocked", res.outcome, msg or "blocked result outcome 应为 blocked")
    H.eq(code, res.code, msg or "blocked result code 应为 " .. code)
    H.truthy(type(res.message) == "string", msg or "blocked result message 应为字符串")
    H.truthy(util.is_array(res.lines), msg or "blocked result lines 应为数组")
end

------------------------------------------------------------------
-- 会话装配（真实公共 multi API；词表零专名：coin/gem/herb/gear 为宿主声明名）
------------------------------------------------------------------

local rules_mod -- 首个用例内清缓存后 require（§4 加载隔离），供其余用例使用

local function make_content(balances, items)
    return {
        wallet = { currencies = balances },
        inventory = { items = items },
    }
end

local function new_session(game_id, balances, items, listeners)
    return multi.new_game({
        game_id = game_id,
        capabilities = {
            wallet_mod.def(),
            inventory_mod.def(),
            transact_mod.def(),
            rules_mod.def(),
        },
        content = make_content(balances, items),
        listeners = listeners,
    })
end

local function recorder()
    local rec = { events = {} }
    rec.fn = function(event, payload)
        rec.events[#rec.events + 1] = { event = event, payload = util.deepcopy(payload) }
    end
    return rec
end

------------------------------------------------------------------
-- 加载隔离 + def 形状（合同 §3.1/§4）
------------------------------------------------------------------

H.test("加载隔离与 def 形状：require rules 后 package.loaded 无 legacy 十模块", function()
    for _, name in ipairs(LEGACY_KEYS) do
        package.loaded[name] = nil
    end
    package.loaded["kernel.multi.resources.rules"] = nil
    rules_mod = require("kernel.multi.resources.rules")
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil,
            "require rules 后 package.loaded 不应含 legacy 模块 " .. name)
    end
    H.truthy(package.loaded["kernel.util"] ~= nil, "白名单 kernel.util 应已加载")
    H.truthy(package.loaded["kernel.multi.session_state"] ~= nil,
        "白名单 kernel.multi.session_state 应已加载")
    local def = rules_mod.def()
    H.eq("rules", def.name, "def.name 冻结（合同 §3.1）")
    H.eq(1, def.version, "def.version 冻结（合同 §3.1）")
    assert_eq_table({ "inventory", "wallet", "transact" }, def.requires,
        "def.requires 冻结（合同 §3.1：显式注册三依赖）")
    H.eq("function", type(def.setup), "def.setup 应为函数（setup(ctx)->handle）")
end)

------------------------------------------------------------------
-- 注册时序与缺能力显式失败（合同 §0/§3.1：capability.lua:93-96 注册期兜底）
------------------------------------------------------------------

H.test("注册期显式失败：仅 rules 缺全部依赖 → unknown_capability", function()
    H.expect_error_code("unknown_capability", function()
        multi.new_game({ game_id = "rules-g1", capabilities = { rules_mod.def() }, content = {} })
    end)
end)

H.test("注册期显式失败：有 wallet/inventory 缺 transact → unknown_capability", function()
    H.expect_error_code("unknown_capability", function()
        multi.new_game({
            game_id = "rules-g2",
            capabilities = { wallet_mod.def(), inventory_mod.def(), rules_mod.def() },
            content = {},
        })
    end)
end)

H.test("注册期显式失败：rules 先于依赖注册 → unknown_capability", function()
    H.expect_error_code("unknown_capability", function()
        multi.new_game({
            game_id = "rules-g3",
            capabilities = {
               rules_mod.def(), wallet_mod.def(), inventory_mod.def(), transact_mod.def(),
            },
            content = {},
        })
    end)
end)

H.test("通用入口默认零加载：未注册 rules 时 capability(\"rules\") 即 unknown_capability",
function()
    local game = multi.new_game({
        game_id = "plain-no-rules",
        capabilities = { wallet_mod.def(), inventory_mod.def() },
        content = make_content({ coin = 5 }, { herb = { name = "Herb" } }),
    })
    H.expect_error_code("unknown_capability", function()
        game:capability("rules")
    end)
end)

------------------------------------------------------------------
-- check：严格 boolean 判定（合同 §3.3）
------------------------------------------------------------------

H.test("check 严格 boolean：满足/不满足/未声明/空条件（type 断言）", function()
    local game = new_session("rules-check", { coin = 50, gem = 0 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")

    H.eq("boolean", type(r:check({ min_balances = { coin = 50 } })), "check 返回严格 boolean")
    H.eq(true, r:check({ min_balances = { coin = 50 } }), "余额恰达阈值 → true")
    H.eq(false, r:check({ min_balances = { coin = 51 } }), "余额不足 → false")
    H.eq(true, r:check({ min_balances = { gem = 0 } }), "已声明 0 余额 + 阈值 0 → true")
    H.eq(false, r:check({ min_balances = { ghost = 0 } }),
        "未声明币种 → false（§2.10：未知 → false 字面量）")
    H.eq(false, r:check({ min_items = { herb = 1 } }), "持有 0 < 阈值 1 → false")
    H.eq(false, r:check({ min_items = { gear = 1 } }),
        "未声明物品 → false（未知 → false 字面量，非 blocked 表）")
    H.eq(true, r:check({}), "空条件 → true（恒真）")
    H.eq(true, r:check({ min_items = {}, min_balances = {} }), "空组 → true")

    inventory:add("herb", 3)
    H.eq(true, r:check({ min_items = { herb = 3 } }), "持有恰达阈值 → true")
    H.eq(false, r:check({ min_items = { herb = 4 } }), "持有不足 → false")
    H.eq(true, r:check({ min_items = { herb = 1 }, min_balances = { coin = 1 } }),
        "两组合取满足 → true")
    H.eq(false, r:check({ min_items = { herb = 1 }, min_balances = { coin = 999 } }),
        "组合一假即 false")

    -- 类型严格性再断言：绝不返回 blocked result 表（真值表陷阱）
    local v = r:check({ min_balances = { ghost = 1 } })
    H.eq("boolean", type(v), "未声明币种查询返回类型应为 boolean")
    H.eq(false, v, "未声明币种查询返回严格 false")
    H.eq(50, wallet:balance("coin"), "check 零状态：余额不变")
    H.eq(3, inventory:count("herb"), "check 零状态：库存不变")
end)

H.test("check 形状全分支：nil/非表/未知键/非法键值 → invalid_argument", function()
    local game = new_session("rules-check-shape", { coin = 1 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    H.expect_error_code("invalid_argument", function() r:check(nil) end)
    H.expect_error_code("invalid_argument", function() r:check(42) end)
    H.expect_error_code("invalid_argument", function() r:check({ has_gold = 1 }) end)
    H.expect_error_code("invalid_argument", function() r:check({ min_items = "x" }) end)
    H.expect_error_code("invalid_argument", function() r:check({ min_balances = 7 }) end)
    H.expect_error_code("invalid_argument", function() r:check({ min_items = { [""] = 1 } }) end)
    H.expect_error_code("invalid_argument", function() r:check({ min_items = { herb = 0 } }) end)
    H.expect_error_code("invalid_argument", function() r:check({ min_items = { herb = 1.5 } }) end)
    H.expect_error_code("invalid_argument", function() r:check({ min_items = { herb = -1 } }) end)
    H.expect_error_code("invalid_argument", function()
        r:check({ min_balances = { [""] = 0 } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:check({ min_balances = { coin = -1 } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:check({ min_balances = { coin = 1.5 } })
    end)
end)

H.test("check 零事件零状态：纯只读，监听器零调用", function()
    local rec = recorder()
    local game = new_session("rules-check-readonly", { coin = 10 },
        { herb = { name = "Herb" } }, { rec.fn })
    local r = game:capability("rules")
    r:check({ min_balances = { coin = 10 } })
    r:check({ min_items = { herb = 1 } })
    r:check({})
    H.eq(0, #rec.events, "check 零事件")
    assert_eq_table({ coin = 10 }, game:capability("wallet"):balances_view(),
        "check 零状态（余额视图不变）")
    assert_eq_table({}, game:capability("inventory"):items_view(),
        "check 零状态（库存视图不变）")
end)

------------------------------------------------------------------
-- preview：rule 形状 / 判定次序 / 业务透传（合同 §2.2/§3.3）
------------------------------------------------------------------

H.test("preview rule 形状全分支：nil/未知规则键/effects 缺失或非表/conditions 非表",
function()
    local game = new_session("rules-preview-shape", { coin = 100 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    H.expect_error_code("invalid_argument", function() r:preview(nil) end)
    H.expect_error_code("invalid_argument", function()
        r:preview({ effects = { charge = { coin = 1 } }, extra = 1 })
    end)
    H.expect_error_code("invalid_argument", function()
        r:preview({ conditions = { min_balances = { coin = 1 } } })
    end)
    H.expect_error_code("invalid_argument", function() r:preview({ effects = "x" }) end)
    H.expect_error_code("invalid_argument", function()
        r:preview({ effects = { charge = { coin = 1 } }, conditions = "x" })
    end)
end)

H.test("preview/apply 判定次序：conditions 失败先于 effects 形状校验 → condition_failed",
function()
    local game = new_session("rules-gate-order", { coin = 100 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)
    -- effects={} 若被 transact 校验将 fail invalid_argument（plan 不得全空）；
    -- conditions 门先行 → blocked condition_failed（合同 §2.2 冻结次序）。
    local rule = { conditions = { min_balances = { coin = 999999 } }, effects = {} }
    assert_blocked(r:preview(rule), "condition_failed", "preview 条件门先于 effects 形状")
    assert_blocked(r:apply(rule), "condition_failed", "apply 条件门先于 effects 形状")
    H.eq(0, #rec.events, "条件失败零事件")
    H.eq(100, game:capability("wallet"):balance("coin"), "条件失败零状态")
    H.truthy(string.find(r:preview(rule).message, "coin", 1, true) ~= nil,
        "condition_failed 消息含首个未满足条件的键")
end)

H.test("preview 业务 blocked 透传（同码）+ 零改动零事件", function()
    local game = new_session("rules-preview-blocked", { coin = 100 },
        { herb = { name = "Herb", stack_limit = 5 } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)

    assert_blocked(r:preview({ effects = { charge = { coin = 999 } } }),
        "insufficient_wallet", "preview 透传 insufficient_wallet")
    assert_blocked(r:preview({ effects = { charge = { nope = 1 } } }),
        "unknown_currency", "preview 透传 unknown_currency")
    assert_blocked(r:preview({ effects = { grant_items = { ghost = 1 } } }),
        "unknown_item", "preview 透传 unknown_item")
    assert_blocked(r:preview({ effects = { grant_items = { herb = 10 } } }),
        "stack_limit", "preview 透传 stack_limit")
    assert_blocked(r:preview({ effects = { grant_currencies = { coin = 2^53 - 1 } } }),
        "wallet_overflow", "preview 透传 wallet_overflow")

    H.eq(0, #rec.events, "preview 业务失败零事件")
    H.eq(100, game:capability("wallet"):balance("coin"), "preview 业务失败零状态")
    assert_eq_table({}, game:capability("inventory"):items_view(), "preview 零库存变化")
end)

H.test("preview feasible 透传 + 状态不变零事件", function()
    local game = new_session("rules-preview-ok", { coin = 100 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)
    local res = r:preview({
        conditions = { min_balances = { coin = 50 } },
        effects = { charge = { coin = 10 }, grant_items = { herb = 2 } },
    })
    H.truthy(type(res) == "table" and res.success == true, "preview 可行应 success=true")
    H.eq("feasible", res.outcome, "preview 可行 outcome=feasible（transact 冻结形状）")
    H.eq(0, #rec.events, "preview 零事件")
    H.eq(100, game:capability("wallet"):balance("coin"), "preview 零状态")
end)

H.test("effects 形状违规经 transact 显式失败：未知键/全空/非法数量 → invalid_argument",
function()
    local game = new_session("rules-effects-shape", { coin = 100 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    -- 真正未知效果键 consume_items：transact 冻结键仅 charge/grant_currencies/
    -- remove_items/grant_items（transact.lua:95-97）——形状→未知判定次序冻结的负证。
    -- （2026-11-22 集成批修订记录：原例以 remove_items 充当未知键，断言"无物品移除组"
    -- （合同 §5.1 缺口）；remove_items 扩展批已将其冻结为第四键（物品扣减，形状同
    -- grant_items，预检/提交走业务判定不再抛 invalid_argument），故本负证精确改用
    -- 仍不在冻结键表内的 consume_items，"未知效果键 invalid_argument 显式拒绝"意图
    -- 不变。行为变化与依据详见 RESOURCE-CONSUMPTION-HANDOFF.md §2。）
    local err = H.expect_error_code("invalid_argument", function()
        r:preview({ effects = { consume_items = { herb = 1 } } })
    end)
    H.truthy(string.find(err.message, "consume_items", 1, true) ~= nil,
        "消息应点名未知键 consume_items")
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { consume_items = { herb = 1 } } })
    end)
    local err2 = H.expect_error_code("invalid_argument", function()
        r:apply({ effects = {} })
    end)
    H.truthy(string.find(err2.message, "全空", 1, true) ~= nil, "空 effects 显式失败")
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { grant_items = { herb = 0 } } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { charge = { coin = -5 } } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:preview({ effects = { charge = { coin = 1.5 } } })
    end)
end)

------------------------------------------------------------------
-- apply：成功路径（applied 形状/事件序列/首通知完整态）与失败路径（合同 §3.3）
------------------------------------------------------------------

H.test("apply 成功：executed、applied 形状冻结、状态与事件序列符合 transact 提交序",
function()
    local game = new_session("rules-apply-ok", { coin = 100 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)

    local res = r:apply({
        conditions = { min_balances = { coin = 50 } },
        effects = { charge = { coin = 10 }, grant_items = { herb = 2 } },
    })
    H.truthy(type(res) == "table" and res.success == true, "apply 应成功")
    H.eq("executed", res.outcome, "apply 成功 outcome=executed（transact 冻结形状）")
    -- applied 仅含 plan 实际提供的键组（transact §3.5 形状冻结）
    assert_eq_table({ charged = { coin = 10 }, granted_items = { herb = 2 } }, res.applied,
        "applied 形状冻结（无 granted_currencies 键）")
    H.eq(90, game:capability("wallet"):balance("coin"), "扣款后余额")
    H.eq(2, game:capability("inventory"):count("herb"), "发物后数量")

    H.eq(3, #rec.events, "事件数 = wallet_changed + inventory_changed + item_acquired")
    H.eq("wallet_changed", rec.events[1].event, "事件序列 1：charge 先提交")
    assert_eq_table({ currency = "coin", delta = -10, balance = 90 },
        rec.events[1].payload, "wallet_changed payload 冻结")
    H.eq("inventory_changed", rec.events[2].event, "事件序列 2")
    assert_eq_table({}, rec.events[2].payload, "inventory_changed payload 为空表")
    H.eq("item_acquired", rec.events[3].event, "事件序列 3")
    assert_eq_table({ item_id = "herb", name = "Herb", count = 2 },
        rec.events[3].payload, "item_acquired payload 冻结")
end)

H.test("apply grant_currencies-only 成功：单 wallet_changed 事件", function()
    local game = new_session("rules-apply-grant", { coin = 100 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)
    local res = r:apply({ effects = { grant_currencies = { coin = 25 } } })
    H.truthy(res.success, "apply 应成功")
    assert_eq_table({ granted_currencies = { coin = 25 } }, res.applied,
        "applied 仅含 granted_currencies")
    H.eq(125, game:capability("wallet"):balance("coin"), "增发后余额")
    H.eq(1, #rec.events, "单事件")
    H.eq("wallet_changed", rec.events[1].event, "事件名")
    assert_eq_table({ currency = "coin", delta = 25, balance = 125 },
        rec.events[1].payload, "wallet_changed payload")
end)

H.test("apply 条件失败：blocked condition_failed、零状态零事件、transact 未被触达",
function()
    local game = new_session("rules-apply-cond-fail", { coin = 30 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)
    local rule = {
        conditions = { min_items = { herb = 1 }, min_balances = { coin = 20 } },
        effects = { charge = { coin = 10 }, grant_items = { herb = 1 } },
    }
    assert_blocked(r:apply(rule), "condition_failed", "min_items 未满足 → condition_failed")
    assert_blocked(r:apply({
        conditions = { min_balances = { coin = 31 } },
        effects = { charge = { coin = 1 } },
    }), "condition_failed", "min_balances 未满足 → condition_failed")
    H.eq(0, #rec.events, "条件失败零事件")
    H.eq(30, game:capability("wallet"):balance("coin"), "条件失败零状态")
    assert_eq_table({}, game:capability("inventory"):items_view(), "条件失败零库存变化")
end)

H.test("apply 业务失败：transact blocked 透传、零改动零事件、门闩复位", function()
    local game = new_session("rules-apply-blocked", { coin = 30 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local rec = recorder()
    game:on_event(rec.fn)

    assert_blocked(r:apply({ effects = { charge = { coin = 100 } } }),
        "insufficient_wallet", "apply 透传 insufficient_wallet")
    H.eq(30, wallet:balance("coin"), "业务失败零状态")
    H.eq(0, #rec.events, "业务失败零事件")

    -- 门闩未卡死：预检失败后直接变更即时可用（零状态零事件路径复位）
    local g = wallet:grant("coin", 5)
    H.truthy(g.success, "业务失败后直接 grant 即时可用")
    H.eq(1, #rec.events, "直接 grant 事件即时送达（窗口已清）")

    assert_blocked(r:apply({ effects = { grant_items = { ghost = 1 } } }),
        "unknown_item", "apply 透传 unknown_item")
    H.truthy(wallet:spend("coin", 1).success, "再次失败后门闩仍复位")
end)

H.test("同币多步不绕过预检：净额可满足而扣款超原始余额 → insufficient_wallet 零改动",
function()
    local game = new_session("rules-same-currency", { coin = 30 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)
    -- 净额 -50 "可满足"，但 charge 100 > 原始余额 30 → 必 blocked（transact 对原始
    -- 状态判定且 charge 最先提交，transact.lua:22-25；合同 §2.5 无绕过路径）。
    assert_blocked(r:apply({
        effects = { charge = { coin = 100 }, grant_currencies = { coin = 50 } },
    }), "insufficient_wallet", "同币 charge+grant_currencies 不绕过预检")
    H.eq(30, game:capability("wallet"):balance("coin"), "零状态")
    H.eq(0, #rec.events, "零事件")

    -- 可行对照：原始余额 150 ≥ 扣款 100 → 提交 charge 后再 grant → 最终 100。
    local game2 = new_session("rules-same-currency-ok", { coin = 150 },
        { herb = { name = "Herb" } })
    local r2 = game2:capability("rules")
    local res = r2:apply({
        effects = { charge = { coin = 100 }, grant_currencies = { coin = 50 } },
    })
    H.truthy(res.success, "余额充足时同币组合可行")
    assert_eq_table({ charged = { coin = 100 }, granted_currencies = { coin = 50 } },
        res.applied, "applied 两组齐备")
    H.eq(100, game2:capability("wallet"):balance("coin"), "最终余额 150-100+50")
end)

H.test("首通知观察完整态：首个通知回调内余额与库存均为交易后新值", function()
    local game = new_session("rules-first-notify", { coin = 100 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")
    local seen = {}
    game:on_event(function(event)
        if event == "wallet_changed" then
            seen.balance = wallet:balance("coin")
            seen.herb = inventory:count("herb")
        end
    end)
    r:apply({ effects = { charge = { coin = 10 }, grant_items = { herb = 2 } } })
    H.eq(90, seen.balance, "首通知回调内余额已完整提交")
    H.eq(2, seen.herb, "首通知回调内库存已完整提交")
end)

H.test("监听器异常不吞不转译：原值冒泡、状态完整已提交、通知流中止、门闩复位", function()
    local game = new_session("rules-listener-err", { coin = 100 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")
    local rec = { events = {} }
    local throws = true
    game:on_event(function(event)
        if throws then
            throws = false
            error("boom") -- 原始字符串异常
        end
        rec.events[#rec.events + 1] = event
    end)

    local ok, err = pcall(r.apply, r, {
        effects = { charge = { coin = 10 }, grant_items = { herb = 1 } },
    })
    H.falsy(ok, "通知监听器异常应使 apply 中止")
    H.eq("string", type(err), "异常原值应为原始字符串（非 blocked/invalid_argument 形状）")
    -- Lua error(level=1) 对字符串自带位置前缀；此处断言原值未被转译为任何 result 形状
    -- （非 table 即非 blocked/invalid_argument），且仍含宿主原始消息 "boom"。
    H.truthy(string.find(err, "boom", 1, true) ~= nil, "异常原值不转译")
    -- 状态完整已提交（R3 原子提交语义：通知异常不回滚状态）
    H.eq(90, wallet:balance("coin"), "已扣款保持")
    H.eq(1, inventory:count("herb"), "已发物保持")
    -- 通知流首异常即中止：其后缓冲事件不再送达
    H.eq(0, #rec.events, "首异常后缓冲事件不再送达")
    -- 门闩复位：直接变更与再次 apply 均正常
    H.truthy(wallet:grant("coin", 5).success, "直接 grant 即时可用")
    H.eq(1, #rec.events, "直接 grant 事件送达")
    local res = r:apply({ effects = { charge = { coin = 1 } } })
    H.truthy(res.success, "门闩复位后再次 apply 正常")
    H.eq(2, #rec.events, "再次 apply 事件送达")
    H.eq(94, wallet:balance("coin"), "累计余额 90+5-1")
end)

H.test("通知回调内 check/preview 不受限且见完整新态；apply 重入 fail(transact_reentry)",
function()
    local game = new_session("rules-notify-reentry", { coin = 100 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")
    local probe = {}
    local reentry_err
    local counted = 0
    game:on_event(function(event)
        if event == "wallet_changed" and counted == 0 then
            counted = counted + 1
            -- 只读不受限（合同 §3.3：check/preview 可重入，通知回调内可见完整新态）
            local ok1, v1 = pcall(r.check, r, { min_balances = { coin = 90 } })
            probe.check_ok = ok1
            probe.check_val = v1
            local ok2, v2 = pcall(r.preview, r, { effects = { charge = { coin = 0 } } })
            probe.preview_ok = ok2
            probe.preview_res = v2
            -- 重入违约：apply → transact:run → fail("transact_reentry")（编程错误非 blocked）
            local ok3, err3 = pcall(r.apply, r, { effects = { charge = { coin = 1 } } })
            reentry_err = ok3 and nil or err3
        end
    end)
    local res = r:apply({
        effects = { charge = { coin = 10 }, grant_items = { herb = 1 } },
    })
    H.truthy(res.success, "外层事务完整提交（监听器已自行 pcall）")
    H.truthy(probe.check_ok and probe.check_val == true,
        "通知回调内 check 可用且见交易后新态")
    H.truthy(probe.preview_ok and probe.preview_res.success == true,
        "通知回调内 preview 可用且不被门闩拦截")
    H.truthy(type(reentry_err) == "table" and reentry_err.code == "transact_reentry",
        "通知回调内 apply 重入 → transact_reentry（原值冒泡）")
    H.eq(90, wallet:balance("coin"), "嵌套重入零状态变化（重入方不产生部分状态）")
    H.eq(1, inventory:count("herb"), "外层事务库存提交完整")
end)

------------------------------------------------------------------
-- 返回视图无别名（合同 §2.6）
------------------------------------------------------------------

H.test("返回视图无别名：改写 applied 不影响会话状态", function()
    local game = new_session("rules-alias", { coin = 100 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")
    local res = r:apply({ effects = { charge = { coin = 5 }, grant_items = { herb = 2 } } })
    H.truthy(res.success, "apply 应成功")
    res.applied.charged.coin = 999
    res.applied.granted_items.herb = 999
    H.eq(95, wallet:balance("coin"), "改写 applied 不影响余额")
    H.eq(2, inventory:count("herb"), "改写 applied 不影响库存")
end)

------------------------------------------------------------------
-- 存档节最小化与往返（合同 §3.4）
------------------------------------------------------------------

H.test("存档节最小化：record.sections.rules = {version=1, data={}}；回调直测", function()
    local game = new_session("rules-save", { coin = 100 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local record = game:save()
    assert_eq_table({ version = 1, data = {} }, record.sections.rules,
        "rules 节最小化：version=1、data 空表")
    assert_eq_table({}, r.save_data(), "save_data 恒空表（点号调用）")
    assert_eq_table({}, r:save_data(), "save_data 恒空表（冒号调用）")
    H.eq(nil, r.validate({}), "validate 空表通过")
    H.truthy(r.validate({ stale = 1 }) ~= nil, "validate 拒非空表")
    H.truthy(r:validate({ stale = 1 }) ~= nil, "validate 拒非空表（冒号调用）")
    H.truthy(r.validate("x") ~= nil, "validate 拒非表")
    H.truthy(r.load_data ~= nil, "load_data 回调在场")
end)

H.test("存档往返：restore 后 rules 可用，check/apply/状态一致", function()
    local game = new_session("rules-roundtrip", { coin = 100 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    r:apply({ effects = { charge = { coin = 20 }, grant_items = { herb = 1 } } })
    local record = game:save()

    local game2 = multi.restore(record, {
        capabilities = {
            wallet_mod.def(),
            inventory_mod.def(),
            transact_mod.def(),
           rules_mod.def(),
        },
        content = make_content({ coin = 100 }, { herb = { name = "Herb" } }),
    })
    local r2 = game2:capability("rules")
    local wallet2 = game2:capability("wallet")
    local inventory2 = game2:capability("inventory")
    H.eq(80, wallet2:balance("coin"), "恢复余额以档为准")
    H.eq(1, inventory2:count("herb"), "恢复库存以档为准")
    H.eq(true, r2:check({ min_balances = { coin = 80 } }), "恢复后条件查询（恰达）")
    H.eq(false, r2:check({ min_balances = { coin = 81 } }), "恢复后条件查询（不足）")
    H.eq(true, r2:check({ min_items = { herb = 1 } }), "恢复后物品条件查询")
    local res = r2:apply({ effects = { charge = { coin = 10 }, grant_items = { herb = 1 } } })
    H.truthy(res.success, "恢复会话内继续 apply 可用")
    H.eq(70, wallet2:balance("coin"), "恢复后扣款")
    H.eq(2, inventory2:count("herb"), "恢复后发物")
end)

H.test("坏档：rules 节 data 非空 → 底座 save_invalid", function()
    local game = new_session("rules-bad-save", { coin = 100 }, { herb = { name = "Herb" } })
    local record = game:save()
    record.sections.rules.data = { stale = 1 }
    H.expect_error_code("save_invalid", function()
        multi.restore(record, {
            capabilities = {
                wallet_mod.def(),
                inventory_mod.def(),
                transact_mod.def(),
               rules_mod.def(),
            },
            content = make_content({ coin = 100 }, { herb = { name = "Herb" } }),
        })
    end)
end)

------------------------------------------------------------------
-- 非 RPG 最小经营宿主组合（合同 §4：零剧情/MUD/GUI 语义）+ 全程 legacy 零加载
------------------------------------------------------------------

H.test("非 RPG 最小经营宿主组合：check 门 + apply 生产循环，单调一致", function()
    local game = new_session("rules-min-host", { coin = 30 }, { gear = { name = "Gear" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")
    local produced = 0
    while r:check({ min_balances = { coin = 10 } }) do
        local res = r:apply({
            effects = { charge = { coin = 10 }, grant_items = { gear = 1 } },
        })
        if not res.success then
            H.fail("循环内 apply 不应失败: " .. dump(res))
        end
        produced = produced + 1
        if produced > 10 then
            H.fail("死循环防护：产出数超预期")
        end
    end
    H.eq(3, produced, "30 币 → 恰 3 轮生产")
    H.eq(0, wallet:balance("coin"), "余额归零")
    H.eq(3, inventory:count("gear"), "产出单调一致")
    assert_eq_table({ { id = "gear", count = 3 } }, inventory:items_view(),
        "库存视图确定性")
    assert_eq_table({ coin = 0 }, wallet:balances_view(), "余额视图确定性")
    H.eq(false, r:check({ min_balances = { coin = 10 } }), "门关：余额不足")
    H.eq(true, r:check({ min_balances = { coin = 0 } }), "阈值 0 恒可（已声明）")
    -- 全程 legacy 十模块零加载（最终合并断言，合同 §4 真独立）
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil, "package.loaded 不应含 legacy 模块 " .. name)
    end
end)

H.test("冒号/点号调用归一：check/preview/apply 双写法一致", function()
    local game = new_session("rules-call-conv", { coin = 100 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    H.eq(true, r.check({ min_balances = { coin = 1 } }), "check 点号调用")
    H.eq(true, r:check({ min_balances = { coin = 1 } }), "check 冒号调用")
    local p1 = r.preview({ effects = { charge = { coin = 1 } } })
    local p2 = r:preview({ effects = { charge = { coin = 1 } } })
    H.truthy(p1.success and p2.success, "preview 双写法一致")
    local a1 = r.apply({ effects = { grant_items = { herb = 1 } } })
    H.truthy(a1.success, "apply 点号调用")
    H.eq(1, game:capability("inventory"):count("herb"), "点号 apply 生效")
end)
