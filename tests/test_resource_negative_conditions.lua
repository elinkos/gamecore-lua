-- tests/test_resource_negative_conditions.lua -- 负向资源条件专项单测（not_have_items，
-- 2026-11-22 新增批）。
-- 范围（ask 限定）：仅本文件与 kernel/multi/resources/rules.lua 词表扩展；不改 run_tests.lua
-- （不接线，独立定向运行）、不改 transact/wallet/inventory/txn_gate/底座；remove_items 组由
-- transact 扩展批提供，本文件零引用零断言（不越界替并行执行者验其行为）。
-- 语义（rules.lua 头注"负向条件"段冻结）：conditions.not_have_items = { [item_id]=true }
-- 集合语义，列出物品须持有 0——"0 个为不持有"；先经冻结声明性探针 inventory:stack_limit
-- （inventory.lua:273-276 未声明 fail("unknown_item")）确认已声明性，未知定义绝不静默满足
-- 负向门、绝不误当缺少（显式偏离 C# NotHaveItem 对未知返回 true，InventoryCurrencyPredicates.cs
-- :28,33）；判定序冻结 min_items → not_have_items → min_balances（组内 id 字节序）。
-- 约定（沿 tests/test_resource_rules.lua 同款）：遵守 tests/helpers.lua；驱动真实公共 multi
-- API（真实 def/content/on_event/save/restore，不用桩 def）；package.path 前置独立可运行；
-- 不 require 其他测试文件；词表零专名（coin/gem/herb/gear/ore 为宿主声明名）；纯内存驱动。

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

H.current_file = "tests/test_resource_negative_conditions.lua"

-- legacy 十模块确切键名（对齐 test_resource_rules.lua:26-30 名单）。
local LEGACY_KEYS = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

------------------------------------------------------------------
-- 本地断言辅助（测试私有；沿 test_resource_rules.lua 先例）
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
-- 会话装配（真实公共 multi API；词表零专名）
------------------------------------------------------------------

local rules_mod -- 首个用例内清缓存后 require（加载隔离），供其余用例使用

local function make_content(balances, items)
    return {
        wallet = { currencies = balances },
        inventory = { items = items },
    }
end

local CAPS = function()
    return {
        wallet_mod.def(),
        inventory_mod.def(),
        transact_mod.def(),
        rules_mod.def(),
    }
end

local function new_session(game_id, balances, items, listeners)
    return multi.new_game({
        game_id = game_id,
        capabilities = CAPS(),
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
-- 加载隔离 + def 形状不变（负向条件批零改 def/依赖面）
------------------------------------------------------------------

H.test("加载隔离与 def 形状不变：require rules 后 package.loaded 无 legacy 十模块", function()
    for _, name in ipairs(LEGACY_KEYS) do
        package.loaded[name] = nil
    end
    package.loaded["kernel.multi.resources.rules"] = nil
    rules_mod = require("kernel.multi.resources.rules")
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil,
            "require rules 后 package.loaded 不应含 legacy 模块 " .. name)
    end
    local def = rules_mod.def()
    H.eq("rules", def.name, "def.name 冻结不变")
    H.eq(1, def.version, "def.version 冻结不变")
    assert_eq_table({ "inventory", "wallet", "transact" }, def.requires,
        "def.requires 冻结不变（负向条件批零改依赖面：无新 require）")
    H.eq("function", type(def.setup), "def.setup 应为函数")
end)

------------------------------------------------------------------
-- check 严格 boolean：0 个为不持有
------------------------------------------------------------------

H.test("check 严格 boolean：声明且持有 0 → true 字面量；持有 >0 → false 字面量；归零删条目后再满足", function()
    local game = new_session("neg-bool", { coin = 10 },
        { herb = { name = "Herb" }, gear = { name = "Gear" } })
    local r = game:capability("rules")
    local inventory = game:capability("inventory")

    -- 满足路径：已声明、从未持有（count 0）→ 严格 true 字面量（非 blocked 表非 nil）
    local v = r:check({ not_have_items = { herb = true } })
    H.eq("boolean", type(v), "满足路径返回类型应为 boolean 字面量")
    H.eq(true, v, "已声明且持有 0 → 不持有成立")

    -- 空组恒真项
    H.eq(true, r:check({ not_have_items = {} }), "空组 → true")

    -- 违反路径：持有 >0 → 严格 false 字面量
    inventory:add("herb", 2)
    local v2 = r:check({ not_have_items = { herb = true } })
    H.eq("boolean", type(v2), "违反路径返回类型应为 boolean 字面量")
    H.eq(false, v2, "持有 2 > 0 → 不持有不成立")
    H.eq(true, r:check({ not_have_items = { gear = true } }),
        "未持有物品不受其他物品持有影响")

    -- 归零删条目（inventory.lua remove 提交段）后回到"持有 0 = 不持有"
    inventory:remove("herb", 2)
    H.eq(0, inventory:count("herb"), "归零后 count 0")
    H.eq(true, r:check({ not_have_items = { herb = true } }),
        "归零删条目后不持有重新成立（0 个为不持有）")
end)

------------------------------------------------------------------
-- 未知定义不静默满足负向门（ask 核心）：声明性探针 fail unknown_item
------------------------------------------------------------------

H.test("未知定义不静默满足负向门：check/preview/apply fail unknown_item；对照 min_items 同 id → false", function()
    local game = new_session("neg-unknown", { coin = 10 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)

    -- 未声明 id "ore"：负向门必须先确认已声明性（声明性探针 stack_limit 冻结语义），
    -- 响亮失败而非静默 true（C# NotHaveItem 对未知返回 true 的缺陷不复刻）、
    -- 也非 false 字面量（不把未知误当缺少）。
    local err = H.expect_error_code("unknown_item", function()
        r:check({ not_have_items = { ore = true } })
    end)
    H.truthy(string.find(err.message, "ore", 1, true) ~= nil,
        "unknown_item 消息应含未声明 id：" .. err.message)
    H.truthy(string.find(err.message, "未声明", 1, true) ~= nil,
        "unknown_item 消息应含未声明字样")

    -- 同一未声明 id 在 min_items 下保持原语义：false 字面量（未声明 → false，零变化）。
    -- 两键行为分叉即"API 可区分已声明性且负向门确实消费该区分"的直接证据。
    local v = r:check({ min_items = { ore = 1 } })
    H.eq("boolean", type(v), "min_items 未声明仍返回 boolean（原语义零变化）")
    H.eq(false, v, "min_items 未声明 → false（原语义保持）")

    -- preview/apply 同面：unknown_item 原样冒泡（非 blocked condition_failed、非静默）。
    H.expect_error_code("unknown_item", function()
        r:preview({ conditions = { not_have_items = { ore = true } },
                    effects = { charge = { coin = 1 } } })
    end)
    H.expect_error_code("unknown_item", function()
        r:apply({ conditions = { not_have_items = { ore = true } },
                  effects = { charge = { coin = 1 } } })
    end)

    -- 探针纯只读：零状态零事件；门闩未设（其后 apply 正常可用）。
    H.eq(0, #rec.events, "探针失败零事件")
    H.eq(10, game:capability("wallet"):balance("coin"), "探针失败零状态")
    local res = r:apply({ effects = { charge = { coin = 1 } } })
    H.truthy(res.success, "其后 apply 正常可用（门闩复位）")
end)

------------------------------------------------------------------
-- 声明性不可证（无声明集）：restore 缺省 content / content 缺 inventory 切片
------------------------------------------------------------------

H.test("无声明集不误当缺少：restore 缺省 content 与缺 inventory 切片 → 负向门响亮 unknown_item", function()
    -- 变体一：restore 不带 content（inventory.lua §2.8 不对称边界：纯结构校验）。
    local game = new_session("neg-nocontent-a", { coin = 10 },
        { herb = { name = "Herb" } })
    local record = game:save()
    local game2 = multi.restore(record, { capabilities = CAPS() }) -- 无 content
    local r2 = game2:capability("rules")
    -- min_items 未声明 → false（原语义零变化）
    H.eq(false, r2:check({ min_items = { herb = 1 } }), "无声明集 min_items → false（原语义）")
    -- 负向门：声明性不可证 ≠ 缺少 → 响亮 unknown_item，不静默满足
    local err = H.expect_error_code("unknown_item", function()
        r2:check({ not_have_items = { herb = true } })
    end)
    H.truthy(string.find(err.message, "未声明", 1, true) ~= nil,
        "无声明集消息应含未声明字样：" .. err.message)

    -- 变体二：content 有 wallet 缺 inventory 切片（声明集为空物品集，§3.2）。
    local game3 = multi.new_game({
        game_id = "neg-noslice",
        capabilities = CAPS(),
        content = { wallet = { currencies = { coin = 5 } } },
    })
    local r3 = game3:capability("rules")
    H.eq(false, r3:check({ min_items = { herb = 1 } }), "缺切片 min_items → false（原语义）")
    H.expect_error_code("unknown_item", function()
        r3:check({ not_have_items = { herb = true } })
    end)
end)

------------------------------------------------------------------
-- 形状拒绝全分支（与既有形状风格一致，消息含字段名与实际值）
------------------------------------------------------------------

H.test("not_have_items 形状全分支：非表/非法键/值非 true → invalid_argument；未知条件键仍拒绝", function()
    local game = new_session("neg-shape", { coin = 10 }, { herb = { name = "Herb" } })
    local r = game:capability("rules")
    H.expect_error_code("invalid_argument", function() r:check({ not_have_items = "x" }) end)
    H.expect_error_code("invalid_argument", function() r:check({ not_have_items = 7 }) end)
    H.expect_error_code("invalid_argument", function()
        r:check({ not_have_items = { [""] = true } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:check({ not_have_items = { [42] = true } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:check({ not_have_items = { herb = false } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:check({ not_have_items = { herb = 1 } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:check({ not_have_items = { herb = "true" } })
    end)
    -- 未知条件键消息更新后仍拒绝（冻结键现含 not_have_items）
    local err = H.expect_error_code("invalid_argument", function()
        r:check({ max_items = { herb = 1 } })
    end)
    H.truthy(string.find(err.message, "max_items", 1, true) ~= nil,
        "未知键消息应点名 max_items")
    -- 形状先于判定：持有违反与形状违规并存 → invalid_argument（非 false 非 blocked）
    local inventory = game:capability("inventory")
    inventory:add("herb", 1)
    H.expect_error_code("invalid_argument", function()
        r:check({ not_have_items = { herb = 0 } })
    end)
    -- rule 级：conditions 形状违规 → invalid_argument raise（非 blocked）
    H.expect_error_code("invalid_argument", function()
        r:preview({ conditions = { not_have_items = "x" }, effects = {} })
    end)
    H.expect_error_code("invalid_argument", function()
        r:apply({ conditions = { not_have_items = { herb = 1 } }, effects = {} })
    end)
end)

------------------------------------------------------------------
-- 组合与判定次序冻结（min_items → not_have_items → min_balances；组内字节序）
------------------------------------------------------------------

H.test("组合与判定次序冻结：三组组合、矛盾组合恒 false、组序与组内字节序可复现", function()
    local game = new_session("neg-order", { coin = 100 },
        { herb = { name = "Herb" }, gear = { name = "Gear" }, ore = { name = "Ore" } })
    local r = game:capability("rules")
    local inventory = game:capability("inventory")

    -- 全满足（三组齐备，库存空）
    H.eq(true, r:check({
        min_items = {},
        not_have_items = { herb = true, gear = true, ore = true },
        min_balances = { coin = 1 },
    }), "三组组合全满足 → true")

    -- 矛盾组合（同 id 既 min_items 又 not_have_items）：结构合法，恒 false，非错误
    H.eq(false, r:check({ min_items = { herb = 1 }, not_have_items = { herb = true } }),
        "持有 0：min_items 失败")
    inventory:add("herb", 1)
    H.eq(false, r:check({ min_items = { herb = 1 }, not_have_items = { herb = true } }),
        "持有 1：not_have_items 失败（矛盾组合恒 false）")

    -- 组序冻结：min_items 先于 not_have_items（gear 未持有 → min_items 失败；
    -- herb 持有 1 → not_have_items 也失败；首失败必须是 min_items）
    inventory:add("gear", 1) -- 造违反：gear 持有使 not_have_items{gear} 失败
    inventory:remove("gear", 1) -- gear 回到 0；herb 仍持有 1
    local p = r:preview({
        conditions = { min_items = { gear = 1 }, not_have_items = { herb = true } },
        effects = {},
    })
    assert_blocked(p, "condition_failed", "min_items+not_have_items 双失败 → condition_failed")
    H.truthy(string.find(p.message, "（min_items）", 1, true) ~= nil,
        "首失败应为 min_items（组序冻结）：" .. p.message)

    -- not_have_items 先于 min_balances（herb 持有 1 + coin 余额不足 → 首失败 not_have_items）
    local p2 = r:preview({
        conditions = { not_have_items = { herb = true }, min_balances = { coin = 999 } },
        effects = {},
    })
    assert_blocked(p2, "condition_failed", "not_have_items+min_balances 双失败 → condition_failed")
    H.truthy(string.find(p2.message, "not_have_items", 1, true) ~= nil,
        "首失败应为 not_have_items（物品组先于币组）：" .. p2.message)
    H.truthy(string.find(p2.message, "herb", 1, true) ~= nil,
        "消息含首个未满足物品 id")
    H.truthy(string.find(p2.message, "实际持有 1", 1, true) ~= nil,
        "消息含实际持有值")

    -- 组内 id 字节序：ore/herb/gear 全持有 → 首失败 id 为字节序最小的 gear
    inventory:add("herb", 1)
    inventory:add("gear", 1)
    inventory:add("ore", 1)
    local p3 = r:preview({
        conditions = { not_have_items = { ore = true, herb = true, gear = true } },
        effects = {},
    })
    assert_blocked(p3, "condition_failed", "多 id 全违反 → condition_failed")
    H.truthy(string.find(p3.message, "gear", 1, true) ~= nil,
        "组内按 id 字节序首失败（gear < herb < ore）：" .. p3.message)
end)

------------------------------------------------------------------
-- preview/apply 条件失败零变更零事件、transact 未被触达、门闩复位
------------------------------------------------------------------

H.test("apply 条件失败（not_have_items）：blocked condition_failed、零状态零事件、transact 未被触达", function()
    local game = new_session("neg-gate", { coin = 100 },
        { herb = { name = "Herb" }, gear = { name = "Gear" } })
    local r = game:capability("rules")
    local inventory = game:capability("inventory")
    inventory:add("herb", 2) -- 造违反（先于监听注册，其 add 事件不计入断言）
    local rec = recorder()
    game:on_event(rec.fn)

    -- effects={} 若被 transact 检视将 fail invalid_argument（plan 不得全空）；
    -- conditions 门先行 → blocked condition_failed，证 transact 未被触达。
    local rule = { conditions = { not_have_items = { herb = true } }, effects = {} }
    assert_blocked(r:preview(rule), "condition_failed", "preview 负向门先于 effects 形状")
    assert_blocked(r:apply(rule), "condition_failed", "apply 负向门先于 effects 形状")
    H.eq(0, #rec.events, "条件失败零事件")
    assert_eq_table({ { id = "herb", count = 2 } }, inventory:items_view(),
        "条件失败零状态（库存视图不变）")
    H.eq(100, game:capability("wallet"):balance("coin"), "条件失败零状态（余额不变）")
    H.truthy(string.find(r:apply(rule).message, "not_have_items", 1, true) ~= nil,
        "condition_failed 消息含 not_have_items")
    H.truthy(string.find(r:apply(rule).message, "herb", 1, true) ~= nil,
        "condition_failed 消息含物品 id")

    -- 门闩复位：条件失败后立即修正条件 → apply 正常执行
    local res = r:apply({
        conditions = { not_have_items = { gear = true } },
        effects = { charge = { coin = 5 } },
    })
    H.truthy(res.success, "条件失败后门闩复位，修正条件即执行")
end)

------------------------------------------------------------------
-- apply 成功路径：条件满足 → executed，效果全权委托 transact（applied 形状冻结）
------------------------------------------------------------------

H.test("apply 成功：not_have_items 满足 → executed、applied 形状冻结、事件序列为 transact 提交序", function()
    local game = new_session("neg-apply-ok", { coin = 100 },
        { herb = { name = "Herb" }, gear = { name = "Gear" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)

    local res = r:apply({
        conditions = { not_have_items = { herb = true, gear = true },
                       min_balances = { coin = 50 } },
        effects = { charge = { coin = 10 }, grant_items = { herb = 2 } },
    })
    H.truthy(type(res) == "table" and res.success == true, "apply 应成功")
    H.eq("executed", res.outcome, "outcome=executed（transact 冻结形状透传）")
    assert_eq_table({ charged = { coin = 10 }, granted_items = { herb = 2 } }, res.applied,
        "applied 形状冻结（仅含 plan 实际提供的键组）")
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

    -- 交易后负向门随之翻转：herb 持有 2 → 不持有不再成立
    H.eq(false, r:check({ not_have_items = { herb = true } }), "交易后负向门翻转")
    H.eq(true, r:check({ not_have_items = { gear = true } }), "未涉及物品门不变")
end)

------------------------------------------------------------------
-- check 纯只读 + 通知回调内可重入（负向条件见交易后完整新态）
------------------------------------------------------------------

H.test("check 零事件零状态；通知回调内 check/preview 可重入且负向条件读到交易后新值", function()
    local inventory_seen = {}
    local game = new_session("neg-reentrant", { coin = 100 },
        { herb = { name = "Herb" }, gear = { name = "Gear" } })
    local r = game:capability("rules")
    local rec = recorder()
    game:on_event(rec.fn)
    game:on_event(function(event)
        if event == "inventory_changed" then
            local inv = game:capability("inventory")
            -- 首个通知回调可见完整交易新态（transact 统一送达）：herb 已持有 1
            inventory_seen.not_have_herb =
                r:check({ not_have_items = { herb = true } })
            inventory_seen.not_have_gear =
                r:check({ not_have_items = { gear = true } })
            local gate = r:preview({
                conditions = { not_have_items = { herb = true } },
                effects = {},
            })
            inventory_seen.gate_blocked =
                (type(gate) == "table" and gate.outcome == "blocked") or false
        end
    end)

    -- check 满足/违反两路径均零事件零状态
    r:check({ not_have_items = { herb = true } })
    H.eq(0, #rec.events, "check 零事件")

    local res = r:apply({ effects = { grant_items = { herb = 1 } } })
    H.truthy(res.success, "回调内只读查询不干扰交易")
    H.eq(false, inventory_seen.not_have_herb,
        "通知回调内负向条件见交易后新值：herb 已持有 → false")
    H.eq(true, inventory_seen.not_have_gear, "回调内未涉及物品 → true")
    H.truthy(inventory_seen.gate_blocked, "回调内 preview 负向门 blocked（可重入不受限）")
    H.eq(1, game:capability("inventory"):count("herb"), "交易已提交")
    assert_eq_table({ { id = "herb", count = 1 } },
        game:capability("inventory"):items_view(), "回调查询零状态副作用")
end)

------------------------------------------------------------------
-- 冒号/点号调用归一（新条件路径双写法一致）
------------------------------------------------------------------

H.test("冒号/点号调用归一：not_have_items 经 check/preview/apply 双写法一致", function()
    local game = new_session("neg-call-conv", { coin = 100 },
        { herb = { name = "Herb" } })
    local r = game:capability("rules")
    H.eq(true, r.check({ not_have_items = { herb = true } }), "check 点号调用")
    H.eq(true, r:check({ not_have_items = { herb = true } }), "check 冒号调用")
    local p1 = r.preview({
        conditions = { not_have_items = { herb = true } },
        effects = { charge = { coin = 1 } },
    })
    local p2 = r:preview({
        conditions = { not_have_items = { herb = true } },
        effects = { charge = { coin = 1 } },
    })
    H.truthy(p1.success and p2.success, "preview 双写法一致")
    local a1 = r.apply({
        conditions = { not_have_items = { herb = true } },
        effects = { grant_items = { herb = 1 } },
    })
    H.truthy(a1.success, "apply 点号调用（条件满足）")
    H.eq(1, game:capability("inventory"):count("herb"), "点号 apply 生效")
    H.eq(false, r.check({ not_have_items = { herb = true } }), "点号 check 见新态")
end)

------------------------------------------------------------------
-- 存档节最小化与往返（负向条件不引入任何 rules 状态）
------------------------------------------------------------------

H.test("存档节最小化与往返：rules 节恒空；restore（带 content）后负向条件正确", function()
    local game = new_session("neg-save", { coin = 100 },
        { herb = { name = "Herb" }, gear = { name = "Gear" } })
    local r = game:capability("rules")
    r:check({ not_have_items = { herb = true } }) -- 查询不落状态
    local record = game:save()
    assert_eq_table({ version = 1, data = {} }, record.sections.rules,
        "rules 节最小化不变：version=1、data 空表")

    local game2 = multi.restore(record, {
        capabilities = CAPS(),
        content = make_content({ coin = 100 },
            { herb = { name = "Herb" }, gear = { name = "Gear" } }),
    })
    local r2 = game2:capability("rules")
    local inventory2 = game2:capability("inventory")
    H.eq(true, r2:check({ not_have_items = { herb = true, gear = true } }),
        "恢复后未持有 → true")
    inventory2:add("herb", 3)
    H.eq(false, r2:check({ not_have_items = { herb = true } }), "恢复会话内 add 后 → false")
    H.eq(true, r2:check({ not_have_items = { gear = true } }), "恢复会话内其余物品 → true")
end)

------------------------------------------------------------------
-- 收尾：全程 legacy 十模块零加载（覆盖全部用例生命周期）
------------------------------------------------------------------

H.test("收尾：全程 package.loaded 无 legacy 十模块", function()
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil,
            "package.loaded 不应含 legacy 模块 " .. name)
    end
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-NEG-COND PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
