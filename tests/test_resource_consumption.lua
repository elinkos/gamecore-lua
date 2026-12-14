-- tests/test_resource_consumption.lua -- transact remove_items 扩展批专项单测（2026-11-22）。
-- 范围：kernel/multi/resources/transact.lua 新增 remove_items 组 + 本文件独占；txn_gate/
-- wallet/inventory/rules/公共入口（multi.new_game/restore、run_tests.lua）零改动；本文件
-- 不改任何既有测试文件。
--
-- ── 冻结合同（本批冻结；transact.lua 头注同源，后续批次按此回归）──────────────────
-- F1 plan 冻结键四组：charge / grant_currencies / remove_items / grant_items。
--    remove_items 形状同 grant_items：{ [item_id] = count }，count 为 [1, 2^53-1] 整数
--    （<1、非整数、越 2^53-1 → fail invalid_argument）；键须非空字符串；四键皆可选但
--    不得全空（全空 → invalid_argument）。判定次序冻结（§2.10）：形状 → 未知 → 量词。
-- F2 提交段次序冻结（各资源"先扣后加"，组内按名字节序）：
--    charge（币名字节序）wallet:spend → grant_currencies（币名字节序）wallet:grant →
--    remove_items（id 字节序）inventory:remove → grant_items（id 字节序）inventory:add。
--    事件序列 = 提交调用顺序（txn_gate 窗口缓冲、通知段统一送达）。
-- F3 预检与提交同序、逐组判定，判定基准 = 提交段次序下的中间状态——同物品/同币
--    "先扣后加"采用中间状态容量与余额，不采用净额检查：净额（终态=原始-扣+加）会
--    绕过扣减不足（反例：持有 2 扣 5 加 3，净额 -2"可通过"，而扣减提交时持有不足）。
--    逐组冻结如下（对提交时状态完全一致，既不漏判也不保守多拒）：
--      charge 不足          → 对原始余额判定（charge 最先提交，提交时余额=原始）
--                             → blocked insufficient_wallet；
--      grant_currencies 溢出 → 对中间余额（原始-charge）判定（提交时=同一中间余额；
--                             旧版按原始判定属保守多拒，本批改齐）→ blocked wallet_overflow；
--      remove_items 不足    → 对原始持有判定（remove 为首个库存变更，提交时=原始持有）
--                             → blocked unknown_item / insufficient_stock（码同
--                             inventory:remove；声明集经 inventory:stack_limit，未知先于量词）；
--      grant_items 容量/溢出 → 对中间数量（原始-remove_items 同 id 扣减）判定（提交时=
--                             同一中间数量；同物品先扣后加如上限 5 持有 5"扣 5 加 5"按
--                             中间容量准确放行，旧版按原始判定保守多拒）→ blocked
--                             stack_limit / inventory_overflow。
-- F4 三段语义完全复用 txn_gate 既有窗口/快照/缓冲（txn_gate 零改动）：预检失败零改动
--    零事件零提交调用（预检全部通过才提交）；提交段内部错误按提交前快照回滚（含
--    remove 已扣物品与 charge 已扣款项，无部分残留）、缓冲事件丢弃零通知、原始错误值
--    原样冒泡、门闩复位；首个通知回调可见完整交易新态（全部余额/库存已更新）；通知段
--    首个监听器异常即中止通知流（其后缓冲事件不再送达），已提交状态保持完整（不回滚）、
--    原值冒泡、门闩复位。
-- F5 applied 形状：removed_items 仅在 plan 实际提供 remove_items 时出现（与 charged/
--    granted_currencies/granted_items 同规则）；不含 remove_items 的旧调用返回形状与
--    preview 成功消息逐字节不变。
-- F6 不保存交易临时状态：预检中间量表（charged/removed 累积）为预检局部变量；save_data
--    恒 {}，record.sections.transact = { version=1, data={} }；交易后存档往返一致。
-- F7 集成边界：旧 tests/test_resource_rules.lua:345-354 的"remove_items 未知键"断言随本批
--    失效（remove_items 已是冻结键，经 transact 预检走业务判定），由集成者最后精确更新，
--    本批不改该文件；run_tests.lua 接线归集成者（本文件不接入，可单文件定向运行自验）。
-- 约定（对齐 test_resources_atomic.lua 先例）：遵守 tests/helpers.lua（H.test/H.eq/
-- H.expect_error_code）；真实 wallet/inventory/transact def 经 multi.new_game/restore
-- 驱动为主，提交调用序观测与提交段缺陷注入用本文件内自建桩 def（状态存 "wallet"/
-- "inventory" 私有节、先落账后通知、blocked/result 形状对齐合同）；不 require 其他资源
-- 模块源码或其单测；package.path 前置与 run_tests.lua:12 同法；content 词汇零专名（§2.1）；
-- 不扩商店/战斗/RPG 映射。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local session_state = require("kernel.multi.session_state")
local wallet_mod = require("kernel.multi.resources.wallet")
local inventory_mod = require("kernel.multi.resources.inventory")
local transact_mod = require("kernel.multi.resources.transact")

H.current_file = "tests/test_resource_consumption.lua"

local MAX_SAFE = 2^53 - 1 -- 整数安全上限（§2.3）

------------------------------------------------------------------
-- 局部断言辅助（测试私有；helpers.lua 无深比较）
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
    H.falsy(res.success, msg or "blocked result success 应为 false")
    H.eq("blocked", res.outcome, msg or "blocked result outcome 应为 blocked")
    H.eq(code, res.code, msg or "blocked result code 应同源")
end

local function collector_into(events)
    return function(event, payload)
        events[#events + 1] = { event = event, payload = util.deepcopy(payload) }
    end
end

------------------------------------------------------------------
-- 加载隔离（§4④ 对齐：require 本批模块后 package.loaded 无 legacy 十模块键）
------------------------------------------------------------------

local LEGACY_KEYS = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

H.test("加载隔离：require transact 后 package.loaded 无 legacy 十模块、白名单在位", function()
    for _, name in ipairs(LEGACY_KEYS) do
        package.loaded[name] = nil
    end
    package.loaded["kernel.multi.resources.transact"] = nil
    local t = require("kernel.multi.resources.transact")
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil,
            "require transact 后 package.loaded 不应含 legacy 模块 " .. name)
    end
    H.truthy(package.loaded["kernel.util"] ~= nil, "白名单 kernel.util 应已加载")
    H.truthy(package.loaded["kernel.multi.session_state"] ~= nil,
        "白名单 kernel.multi.session_state 应已加载")
    local def = t.def()
    H.eq("transact", def.name, "def.name 冻结（§3.1）")
    H.eq(1, def.version, "def.version 冻结（§3.1）")
    H.eq("function", type(def.setup), "def.setup 应为函数（setup(ctx)->handle）")
end)

------------------------------------------------------------------
-- 真实模块组合会话（wallet+inventory+transact；content 零专名通用词；入仓经公开
-- inventory:add 直加，监听器在入仓后挂接——准备阶段事件不入本次事务观测）
------------------------------------------------------------------

local CONTENT = {
    wallet = { currencies = { copper = 100, beads = 0 } },
    inventory = {
        items = {
            gear = { name = "Gear", stack_limit = 5 },
            herb = { name = "Herb" }, -- 缺省无上限（§3.2）
            leaf = { name = "Leaf", stack_limit = 10 },
        },
    },
}

local function new_session(game_id, initial_items, listeners)
    local game = multi.new_game{
        game_id = game_id,
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        content = CONTENT,
    }
    local ids = {}
    for id, _ in pairs(initial_items or {}) do
        ids[#ids + 1] = id
    end
    table.sort(ids)
    local inv = game:capability("inventory")
    for _, id in ipairs(ids) do
        local res = inv:add(id, initial_items[id])
        H.truthy(res.success, "准备阶段 add " .. id .. " 应成功")
    end
    for _, fn in ipairs(listeners or {}) do
        game:on_event(fn)
    end
    return game
end

local function snapshot_state(game)
    return {
        balances = game:capability("wallet"):balances_view(),
        items = game:capability("inventory"):items_view(),
    }
end

------------------------------------------------------------------
-- F2 提交次序冻结（桩记录提交调用序；桩先例对齐 test_resources_transact.lua：
-- 状态存私有节、先落账后通知、blocked/result 形状对齐合同）
------------------------------------------------------------------

local function make_wallet_stub(opts)
    return {
        name = "wallet", version = 1, requires = {},
        setup = function(ctx)
            local section = session_state.section_data(ctx.state, "wallet")
            for key in pairs(section) do
                section[key] = nil
            end
            section.balances = {}
            for name, amount in pairs(opts.balances or {}) do
                section.balances[name] = amount
            end
            local function balances()
                return session_state.section_data(ctx.state, "wallet").balances
            end
            local handle = {}
            function handle:balance(name)
                return balances()[name] or 0
            end
            function handle:balances_view()
                return util.deepcopy(balances())
            end
            function handle:grant(name, amount)
                if opts.defect and opts.defect.grant then
                    return { success = false, outcome = "blocked", code = opts.defect.grant,
                        message = "注入缺陷（grant）", lines = { "注入缺陷（grant）" } }
                end
                local b = balances()
                if b[name] == nil then
                    return { success = false, outcome = "blocked", code = "unknown_currency",
                        message = "grant：币种未声明。", lines = { "grant：币种未声明。" } }
                end
                if b[name] + amount > MAX_SAFE then
                    return { success = false, outcome = "blocked", code = "wallet_overflow",
                        message = "grant：将超整数上限。", lines = { "grant：将超整数上限。" } }
                end
                b[name] = b[name] + amount -- 先落账
                if opts.log then
                    opts.log[#opts.log + 1] =
                        string.format("wallet.grant %s=%s", name, tostring(amount))
                end
                session_state.publish(ctx.state, "wallet_changed", -- 后通知
                    { currency = name, delta = amount, balance = b[name] })
                return { success = true, outcome = "granted",
                    message = "已入账。", lines = { "已入账。" } }
            end
            function handle:spend(name, amount)
                if opts.defect and opts.defect.spend then
                    return { success = false, outcome = "blocked", code = opts.defect.spend,
                        message = "注入缺陷（spend）", lines = { "注入缺陷（spend）" } }
                end
                local b = balances()
                if b[name] == nil then
                    return { success = false, outcome = "blocked", code = "unknown_currency",
                        message = "spend：币种未声明。", lines = { "spend：币种未声明。" } }
                end
                if b[name] < amount then
                    return { success = false, outcome = "blocked", code = "insufficient_wallet",
                        message = "spend：余额不足。", lines = { "spend：余额不足。" } }
                end
                b[name] = b[name] - amount -- 先落账
                if opts.log then
                    opts.log[#opts.log + 1] =
                        string.format("wallet.spend %s=%s", name, tostring(amount))
                end
                session_state.publish(ctx.state, "wallet_changed", -- 后通知
                    { currency = name, delta = 0 - amount, balance = b[name] })
                return { success = true, outcome = "spent",
                    message = "已扣款。", lines = { "已扣款。" } }
            end
            return handle
        end,
    }
end

local function make_inventory_stub(opts)
    return {
        name = "inventory", version = 1, requires = {},
        setup = function(ctx)
            local section = session_state.section_data(ctx.state, "inventory")
            for key in pairs(section) do
                section[key] = nil
            end
            section.declared = {}
            for id, item in pairs(opts.declared or {}) do
                section.declared[id] = { name = item.name, stack_limit = item.stack_limit }
            end
            section.entries = {}
            local ids = {}
            for id in pairs(opts.initial or {}) do
                ids[#ids + 1] = id
            end
            table.sort(ids)
            for _, id in ipairs(ids) do
                section.entries[#section.entries + 1] = { id = id, count = opts.initial[id] }
            end
            local function find(id)
                local entries = session_state.section_data(ctx.state, "inventory").entries
                for _, entry in ipairs(entries) do
                    if entry.id == id then
                        return entry
                    end
                end
                return nil
            end
            local handle = {}
            function handle:count(id)
                local entry = find(id)
                return entry and entry.count or 0
            end
            function handle:stack_limit(id)
                local item = session_state.section_data(ctx.state, "inventory").declared[id]
                if item == nil then
                    util.fail("unknown_item",
                        string.format("物品「%s」未声明（桩）。", tostring(id)))
                end
                return item.stack_limit -- nil 仅表示已声明且无上限
            end
            function handle:items_view()
                local out = {}
                for _, entry in ipairs(session_state.section_data(ctx.state, "inventory").entries) do
                    out[#out + 1] = { id = entry.id, count = entry.count }
                end
                table.sort(out, function(a, b)
                    return a.id < b.id
                end)
                return out
            end
            function handle:add(id, cnt)
                if opts.defect and opts.defect.add_error then
                    error("桩注入异常-add-boom", 0) -- 提交段中途抛错（非 result 形状）
                end
                if opts.defect and opts.defect.add then
                    return { success = false, outcome = "blocked", code = opts.defect.add,
                        message = "注入缺陷（add）", lines = { "注入缺陷（add）" } }
                end
                local sec = session_state.section_data(ctx.state, "inventory")
                local item = sec.declared[id]
                if item == nil then
                    return { success = false, outcome = "blocked", code = "unknown_item",
                        message = "add：物品未声明。", lines = { "add：物品未声明。" } }
                end
                local entry = find(id)
                if entry ~= nil then
                    entry.count = entry.count + cnt
                else
                    sec.entries[#sec.entries + 1] = { id = id, count = cnt }
                end
                if opts.log then
                    opts.log[#opts.log + 1] =
                        string.format("inventory.add %s=%s", id, tostring(cnt))
                end
                session_state.publish(ctx.state, "inventory_changed", {}) -- 先落账后通知（§3.4）
                session_state.publish(ctx.state, "item_acquired",
                    { item_id = id, name = item.name, count = cnt })
                return { success = true, outcome = "added",
                    message = "已入库。", lines = { "已入库。" } }
            end
            function handle:remove(id, cnt)
                if opts.defect and opts.defect.remove_error then
                    error("桩注入异常-remove-boom", 0)
                end
                if opts.defect and opts.defect.remove then
                    return { success = false, outcome = "blocked", code = opts.defect.remove,
                        message = "注入缺陷（remove）", lines = { "注入缺陷（remove）" } }
                end
                local sec = session_state.section_data(ctx.state, "inventory")
                if sec.declared[id] == nil then
                    return { success = false, outcome = "blocked", code = "unknown_item",
                        message = "remove：物品未声明。", lines = { "remove：物品未声明。" } }
                end
                local entry = find(id)
                local held = entry and entry.count or 0
                if held < cnt then
                    return { success = false, outcome = "blocked", code = "insufficient_stock",
                        message = "remove：持有不足。", lines = { "remove：持有不足。" } }
                end
                entry.count = held - cnt -- 先落账；归零删条目（§3.4）
                if entry.count == 0 then
                    local list = sec.entries
                    for i, e in ipairs(list) do
                        if e == entry then
                            table.remove(list, i)
                            break
                        end
                    end
                end
                if opts.log then
                    opts.log[#opts.log + 1] =
                        string.format("inventory.remove %s=%s", id, tostring(cnt))
                end
                session_state.publish(ctx.state, "inventory_changed", {}) -- 后通知（仅此一件）
                return { success = true, outcome = "removed",
                    message = "已扣减。", lines = { "已扣减。" } }
            end
            return handle
        end,
    }
end

local function stub_session(game_id, opts, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = {
            make_wallet_stub(opts),
            make_inventory_stub(opts),
            transact_mod.def(), -- transact 排依赖之后（§3.1/B）
        },
        listeners = listeners or {},
    }
end

------------------------------------------------------------------
-- F2 仅 remove_items 计划：run 成功、applied 条件字段、扣减/归零、事件形状
------------------------------------------------------------------

H.test("仅 remove_items 计划 run 成功：applied 仅 removed_items、其余键缺席、单事件", function()
    local events = {}
    local game = new_session("consumption-remove-only", { herb = 3 },
        { collector_into(events) })
    local tx = game:capability("transact")
    local res = tx:run{ remove_items = { herb = 2 } }
    H.eq(true, res.success, "run 应成功")
    H.eq("executed", res.outcome, "run 成功 outcome")
    assert_eq_table({ removed_items = { herb = 2 } }, res.applied,
        "applied 仅含 removed_items（F5 条件字段）")
    H.truthy(res.applied.charged == nil, "applied.charged 应缺席")
    H.truthy(res.applied.granted_currencies == nil, "applied.granted_currencies 应缺席")
    H.truthy(res.applied.granted_items == nil, "applied.granted_items 应缺席")
    H.eq(1, game:capability("inventory"):count("herb"), "扣减后剩余 1")
    H.eq(100, game:capability("wallet"):balance("copper"), "钱包零变化")
    -- remove 成功只发 inventory_changed={}（§3.4，无 item_acquired）
    assert_eq_table({ { event = "inventory_changed", payload = {} } }, events,
        "单事件且 payload 冻结（§3.4）")
end)

H.test("仅 remove_items 扣减归零：条目删除（§3.4 归零删条目）", function()
    local game = new_session("consumption-remove-zero", { herb = 2 }, {})
    local res = game:capability("transact"):run{ remove_items = { herb = 2 } }
    H.eq(true, res.success, "恰量扣减应成功")
    assert_eq_table({ removed_items = { herb = 2 } }, res.applied, "applied 形状")
    assert_eq_table({}, game:capability("inventory"):items_view(), "归零删条目")
end)

------------------------------------------------------------------
-- F2 提交段次序冻结：组间先扣后加、组内名字节序（提交调用序 + 事件序列双证）
------------------------------------------------------------------

H.test("提交段次序冻结：charge→grant_currencies→remove_items→grant_items，组内字节序", function()
    local calls = {}
    local events = {}
    local game = stub_session("consumption-order", {
        balances = { ab = 50, beta = 50, alpha = 0, zeta = 0 },
        declared = {
            zac = { name = "Zac", stack_limit = 9 }, zed = { name = "Zed" },
            x1 = { name = "X1", stack_limit = 9 }, y1 = { name = "Y1", stack_limit = 9 },
        },
        initial = { zac = 2, zed = 3 },
        log = calls,
    }, { collector_into(events) })
    local tx = game:capability("transact")
    local res = tx:run{
        charge = { beta = 5, ab = 6 },          -- 键序故意乱序，断言按字节序提交
        grant_currencies = { zeta = 1, alpha = 2 },
        remove_items = { zed = 2, zac = 1 },
        grant_items = { y1 = 1, x1 = 4 },
    }
    H.eq(true, res.success, "四组组合 run 应成功")
    assert_eq_table({
        "wallet.spend ab=6", "wallet.spend beta=5",
        "wallet.grant alpha=2", "wallet.grant zeta=1",
        "inventory.remove zac=1", "inventory.remove zed=2",
        "inventory.add x1=4", "inventory.add y1=1",
    }, calls, "提交调用次序冻结（F2：组间先扣后加、组内名字节序）")
    assert_eq_table({
        charged = { ab = 6, beta = 5 },
        granted_currencies = { alpha = 2, zeta = 1 },
        removed_items = { zac = 1, zed = 2 },
        granted_items = { x1 = 4, y1 = 1 },
    }, res.applied, "applied 四组齐备（F5）")
    assert_eq_table({
        { event = "wallet_changed", payload = { currency = "ab", delta = -6, balance = 44 } },
        { event = "wallet_changed", payload = { currency = "beta", delta = -5, balance = 45 } },
        { event = "wallet_changed", payload = { currency = "alpha", delta = 2, balance = 2 } },
        { event = "wallet_changed", payload = { currency = "zeta", delta = 1, balance = 1 } },
        { event = "inventory_changed", payload = {} },
        { event = "inventory_changed", payload = {} },
        { event = "inventory_changed", payload = {} },
        { event = "item_acquired", payload = { item_id = "x1", name = "X1", count = 4 } },
        { event = "inventory_changed", payload = {} },
        { event = "item_acquired", payload = { item_id = "y1", name = "Y1", count = 1 } },
    }, events, "事件序列 = 提交调用顺序（F2，缓冲统一送达不改序）")
end)

------------------------------------------------------------------
-- F3 中间状态容量与余额（先扣后加），非净额检查
------------------------------------------------------------------

H.test("同物品先扣后加：中间容量准确放行（上限 5 持有 5，扣 5 加 5）", function()
    local events = {}
    local game = new_session("consumption-swap-ok", { gear = 5 }, { collector_into(events) })
    local tx = game:capability("transact")
    local res = tx:run{ remove_items = { gear = 5 }, grant_items = { gear = 5 } }
    H.eq(true, res.success, "按中间容量（5-5+5=5≤5）应放行（旧原始判定 5+5 保守误拒）")
    H.eq(5, game:capability("inventory"):count("gear"), "最终数量 = 扣净后加回")
    assert_eq_table({ removed_items = { gear = 5 }, granted_items = { gear = 5 } },
        res.applied, "applied 双组齐备")
    assert_eq_table({
        { event = "inventory_changed", payload = {} }, -- remove
        { event = "inventory_changed", payload = {} }, -- add
        { event = "item_acquired", payload = { item_id = "gear", name = "Gear", count = 5 } },
    }, events, "事件序列 = 提交序（先扣后加，F2）")
end)

H.test("同物品先扣后加：中间数量仍超容量 → stack_limit 零改动（预检与提交同态无漏判）", function()
    local events = {}
    local game = new_session("consumption-swap-over", { gear = 5 }, { collector_into(events) })
    local tx = game:capability("transact")
    local before = snapshot_state(game)
    local res = tx:run{ remove_items = { gear = 1 }, grant_items = { gear = 5 } }
    assert_blocked(res, "stack_limit", "中间数量 4+5=9>5 应拒（提交时同态）")
    assert_eq_table(before.balances, game:capability("wallet"):balances_view(), "余额零变化")
    assert_eq_table(before.items, game:capability("inventory"):items_view(), "库存零变化")
    H.eq(0, #events, "blocked 零事件")
end)

H.test("净额检查不可绕过不足：持有 2 扣 5 加 3（净额 -2）→ insufficient_stock 零改动", function()
    local events = {}
    local game = new_session("consumption-net-bypass", { gear = 2 }, { collector_into(events) })
    local tx = game:capability("transact")
    local before = snapshot_state(game)
    local res = tx:run{ remove_items = { gear = 5 }, grant_items = { gear = 3 } }
    assert_blocked(res, "insufficient_stock",
        "净额'可通过'而扣减不足必拒（F3 冻结：不采用净额检查）")
    assert_eq_table(before.balances, game:capability("wallet"):balances_view(), "余额零变化")
    assert_eq_table(before.items, game:capability("inventory"):items_view(), "库存零变化")
    H.eq(0, #events, "blocked 零事件")
end)

H.test("同物品先扣后加：无上限物品扣净后可加至安全上限（中间判定无保守多拒）", function()
    local game = new_session("consumption-swap-max", { herb = 3 }, {})
    local res = game:capability("transact"):run{
        remove_items = { herb = 3 }, grant_items = { herb = MAX_SAFE },
    }
    H.eq(true, res.success, "中间数量 0+MAX≤MAX 应放行（旧原始判定 3+MAX 保守误拒）")
    H.eq(MAX_SAFE, game:capability("inventory"):count("herb"), "最终数量恰安全上限")
end)

H.test("同币先扣后加：中间余额判定（旧原始判定保守误拒的溢出边界按中间余额放行）", function()
    local game = multi.new_game{
        game_id = "consumption-balance-mid",
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        content = { wallet = { currencies = { coin = MAX_SAFE } }, inventory = { items = {} } },
    }
    local res = game:capability("transact"):run{
        charge = { coin = 100 }, grant_currencies = { coin = 50 },
    }
    H.eq(true, res.success, "中间余额（MAX-100）+50≤MAX 应放行（旧原始判定 MAX+50 保守误拒）")
    H.eq(MAX_SAFE - 50, game:capability("wallet"):balance("coin"), "最终余额 = 原始-100+50")
end)

------------------------------------------------------------------
-- F3/F1 preview：只读、可行消息、blocked 各分支同码零改动
------------------------------------------------------------------

H.test("preview：remove_items 可行消息冻结、blocked 分支同码、零改动零事件", function()
    local events = {}
    local game = new_session("consumption-preview", { herb = 3, gear = 2 },
        { collector_into(events) })
    local tx = game:capability("transact")
    local before = snapshot_state(game)

    local ok_res = tx:preview{ remove_items = { herb = 2 } }
    H.eq(true, ok_res.success, "可行 plan preview 应通过")
    H.eq("feasible", ok_res.outcome, "preview 成功 outcome")
    H.eq("事务预检通过：扣款 0 项、发币 0 项、扣物品 1 项、发物品 0 项。", ok_res.message,
        "preview 成功消息冻结（扣物品计数=键数，F5）")

    local cases = {
        { plan = { remove_items = { ghost = 1 } }, code = "unknown_item" },
        { plan = { remove_items = { gear = 3 } }, code = "insufficient_stock" }, -- 持有 2
        { plan = { remove_items = { herb = MAX_SAFE } }, code = "insufficient_stock" },
        { plan = { charge = { copper = 1000 } }, code = "insufficient_wallet" },
        { plan = { charge = { ghostc = 1 } }, code = "unknown_currency" },
    }
    for idx, case in ipairs(cases) do
        local res = tx:preview(case.plan)
        assert_blocked(res, case.code, "用例 " .. idx .. " preview 应拒绝且 code 同源")
        H.truthy(type(res.message) == "string" and #res.message > 0,
            "用例 " .. idx .. " 应有消息")
    end

    -- 首个失败即 blocked（逐项按提交段次序）：remove_items 量词失败先于 grant_items 未知
    local res_order = tx:preview{ remove_items = { gear = 9 }, grant_items = { ghost = 1 } }
    H.eq("insufficient_stock", res_order.code,
        "remove_items 组先于 grant_items 组判定（F2/F3 提交序镜像）")

    -- 全分支零改动零事件（F4：预检只读）
    assert_eq_table(before.balances, game:capability("wallet"):balances_view(),
        "preview 后余额视图不变")
    assert_eq_table(before.items, game:capability("inventory"):items_view(),
        "preview 后库存视图不变")
    H.eq(0, #events, "preview 与 blocked 分支零事件")
end)

------------------------------------------------------------------
-- F1 形状严格性：非法数量/安全上限/未知键/全空 → invalid_argument 零改动
------------------------------------------------------------------

H.test("remove_items 形状非法一律 fail invalid_argument（preview 与 run 同源、零改动）", function()
    local events = {}
    local game = new_session("consumption-shape", { herb = 3 }, { collector_into(events) })
    local tx = game:capability("transact")
    local before = snapshot_state(game)

    local bad_calls = {
        function() return tx:preview{ remove_items = "x" } end,                    -- 键组非表
        function() return tx:preview{ remove_items = {} } end,                     -- 全空
        function() return tx:preview{ remove_items = { herb = 0 } } end,           -- <1
        function() return tx:preview{ remove_items = { herb = -1 } } end,          -- 负数
        function() return tx:preview{ remove_items = { herb = 1.5 } } end,         -- 非整数
        function() return tx:preview{ remove_items = { herb = "2" } } end,         -- 非 number
        function() return tx:preview{ remove_items = { herb = MAX_SAFE + 1 } } end, -- 安全上限
        function() return tx:preview{ remove_items = { [1] = 5 } } end,            -- 键非字符串
        function() return tx:preview{ remove_items = { [""] = 5 } } end,           -- 空串键
        function() return tx:preview{ remove_items = { [1] = 5, herb = 1 } } end,  -- 混合类型键
        function() return tx:preview{ remove_items = { herb = 1 }, bogus = { a = 1 } } end, -- 未知键仍在
        function() return tx:preview{ remove_items = { herb = 1 }, grant_currencies = "bad" } end, -- 形状先于未知
        function() return tx:run{ remove_items = { herb = 0 } } end,               -- run 同源
        function() return tx:run{ remove_items = { herb = MAX_SAFE + 1 } } end,    -- run 同源上限
        function() return tx:run{} end,                                            -- run 全空
    }
    for idx, bad_call in ipairs(bad_calls) do
        H.expect_error_code("invalid_argument", bad_call,
            "用例 " .. idx .. " 应 fail invalid_argument")
    end

    assert_eq_table(before.balances, game:capability("wallet"):balances_view(),
        "形状失败后余额视图不变")
    assert_eq_table(before.items, game:capability("inventory"):items_view(),
        "形状失败后库存视图不变")
    H.eq(0, #events, "形状失败零事件")
end)

------------------------------------------------------------------
-- F4 预检全部通过才提交：组合 plan 中任一组失败 → 整体 blocked 零改动零提交
------------------------------------------------------------------

H.test("run 业务失败分支同码零改动：组合 plan 中 remove_items 不足拦截全部提交", function()
    local events = {}
    local game = new_session("consumption-blocked", { herb = 3, gear = 5 },
        { collector_into(events) })
    local tx = game:capability("transact")
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    local before = snapshot_state(game)

    local cases = {
        { plan = { remove_items = { ghost = 1 } }, code = "unknown_item" },
        { plan = { remove_items = { herb = 4 } }, code = "insufficient_stock" },        -- 持有 3
        { plan = { remove_items = { herb = 1 }, grant_items = { herb = MAX_SAFE } },
          code = "inventory_overflow" },                                                -- 中间 2+MAX
        { plan = { charge = { copper = 10 }, remove_items = { gear = 6 } },
          code = "insufficient_stock" },                                                -- 持有 5
    }
    for idx, case in ipairs(cases) do
        assert_blocked(tx:run(case.plan), case.code,
            "用例 " .. idx .. " run 应 blocked 且 code 同源")
    end

    -- 预检全部通过才提交：上一用例 charge 合法但 remove_items 不足 → charge 不得提交
    H.eq(100, wallet:balance("copper"), "组合 plan 预检失败时 charge 零提交（F4）")
    assert_eq_table(before.balances, wallet:balances_view(), "各 blocked 分支余额零变化")
    assert_eq_table(before.items, inv:items_view(), "各 blocked 分支库存零变化")
    H.eq(0, #events, "各 blocked 分支零事件")
end)

------------------------------------------------------------------
-- F5 旧调用返回形状不变（无 remove_items 的 plan）
------------------------------------------------------------------

H.test("旧调用返回形状不变：applied 键集与 preview 成功消息逐字节不变", function()
    local game = new_session("consumption-old-shape", { gear = 2 }, {})
    local tx = game:capability("transact")
    local pv = tx:preview{ charge = { copper = 10 }, grant_items = { gear = 1 } }
    H.eq("事务预检通过：扣款 1 项、发币 0 项、发物品 1 项。", pv.message,
        "无 remove_items 的 preview 成功消息逐字节不变（F5）")
    local res = tx:run{ charge = { copper = 10 }, grant_items = { gear = 1 } }
    H.eq(true, res.success, "run 应成功")
    assert_eq_table({ charged = { copper = 10 }, granted_items = { gear = 1 } }, res.applied,
        "applied 无 removed_items 键（F5 条件字段）")
    H.truthy(res.applied.removed_items == nil, "applied.removed_items 应缺席")
end)

------------------------------------------------------------------
-- F4 首通知完整状态（首个通知回调即见全部资源新值）
------------------------------------------------------------------

H.test("首通知回调见完整交易新态：charge/remove_items/grant_items 均已落账", function()
    local game = new_session("consumption-first-notify", { herb = 3 }, {})
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    local seen = nil
    game:on_event(function(_event, _payload) -- 挂接在全部事件之前的首个观测点
        if seen == nil then
            seen = {
                copper = wallet:balance("copper"),
                herb = inv:count("herb"),
                gear = inv:count("gear"),
            }
        end
    end)
    local res = game:capability("transact"):run{
        charge = { copper = 10 },
        remove_items = { herb = 2 },
        grant_items = { gear = 1 },
    }
    H.eq(true, res.success, "run 应成功")
    H.truthy(seen ~= nil, "首事件观测点应已触发")
    H.eq(90, seen.copper, "首通知见 charge 新余额")
    H.eq(1, seen.herb, "首通知见 remove_items 新数量")
    H.eq(1, seen.gear, "首通知见 grant_items 新数量（提交段全部完成后才通知，F4）")
end)

------------------------------------------------------------------
-- F4 提交段内部错误：快照回滚（含已扣物品/款项）、零通知、原值冒泡、门闩复位
------------------------------------------------------------------

H.test("提交段被调 blocked：fail invalid_argument、快照回滚无半态、零通知、门闩复位", function()
    local calls = {}
    local events = {}
    local opts = {
        balances = { copper = 100 },
        declared = { herb = { name = "Herb" }, gear = { name = "Gear", stack_limit = 9 } },
        initial = { herb = 3 },
        defect = { add = "stack_limit" }, -- 注入：提交段第三组之后的 add 返回 blocked
        log = calls,
    }
    local game = stub_session("consumption-rollback-1", opts, { collector_into(events) })
    local tx = game:capability("transact")

    H.expect_error_code("invalid_argument", function()
        return tx:run{ charge = { copper = 10 }, remove_items = { herb = 2 },
            grant_items = { gear = 1 } }
    end, "提交段被调返回 blocked 应视为底座缺陷 fail invalid_argument")

    assert_eq_table({ copper = 100 }, game:capability("wallet"):balances_view(),
        "快照回滚：charge 已撤销")
    assert_eq_table({ { id = "herb", count = 3 } }, game:capability("inventory"):items_view(),
        "快照回滚：remove_items 已扣物品还原，无部分残留")
    assert_eq_table({ "wallet.spend copper=10", "inventory.remove herb=2" }, calls,
        "提交调用已发生（调用记录保留，状态已回滚）")
    H.eq(0, #events, "缓冲事件随回滚丢弃：零通知（F4）")

    opts.defect = nil -- 门闩复位证明：解除注入后下一 run 自原状正常落账
    local res = tx:run{ remove_items = { herb = 1 } }
    H.eq(true, res.success, "异常路径后门闩已复位，下一 run 正常")
    H.eq(2, game:capability("inventory"):count("herb"), "复位后 run 自原状正常扣减")
end)

H.test("提交段被调抛错：原始错误值冒泡、快照回滚无半态、零通知", function()
    local events = {}
    local game = stub_session("consumption-rollback-2", {
        balances = { copper = 100 },
        declared = { herb = { name = "Herb" }, gear = { name = "Gear", stack_limit = 9 } },
        initial = { herb = 3 },
        defect = { add_error = true }, -- 注入：add 抛错（非 result 形状）
    }, { collector_into(events) })
    local tx = game:capability("transact")
    local ok, err = pcall(tx.run, tx,
        { charge = { copper = 10 }, remove_items = { herb = 2 }, grant_items = { gear = 1 } })
    H.truthy(not ok, "提交段内部抛错应使 run 抛出")
    H.truthy(err == "桩注入异常-add-boom",
        "原始错误值应原样冒泡（非 blocked/invalid_argument 形状），实际: " .. dump(err))
    assert_eq_table({ copper = 100 }, game:capability("wallet"):balances_view(),
        "charge 已回滚")
    assert_eq_table({ { id = "herb", count = 3 } }, game:capability("inventory"):items_view(),
        "remove_items 已扣物品还原")
    H.eq(0, #events, "缓冲事件丢弃：零通知")
end)

------------------------------------------------------------------
-- F4 通知段监听器异常：原值冒泡、全部提交保留（remove 不回滚）、通知流中止、门闩复位
------------------------------------------------------------------

H.test("通知段监听器抛错：原值冒泡、全部提交保留、首事件后中止、门闩复位", function()
    local thrower_fired = false
    local function thrower(_event, _payload)
        if not thrower_fired then
            thrower_fired = true
            error("监听器注入异常-boom", 0) -- level 0：冒泡值可全等断言
        end
    end
    local events = {}
    local game = new_session("consumption-notify-err", { herb = 3 },
        { collector_into(events), thrower }) -- 采集器在前：记首事件后 thrower 抛
    local tx = game:capability("transact")
    local ok, err = pcall(tx.run, tx,
        { remove_items = { herb = 2 }, grant_items = { gear = 1 } })
    H.truthy(not ok, "监听器异常应使 run 抛出")
    H.truthy(err == "监听器注入异常-boom",
        "异常应携带原始值原样冒泡（非 blocked/invalid_argument result 形状），实际: "
            .. dump(err))
    H.eq(1, game:capability("inventory"):count("herb"), "remove_items 已提交保留（不回滚）")
    H.eq(1, game:capability("inventory"):count("gear"), "grant_items 亦已提交保留")
    H.eq(100, game:capability("wallet"):balance("copper"), "钱包零变化")
    H.eq(1, #events, "通知流首事件异常即中止：其后缓冲事件不再送达（F4）")
    local res2 = tx:run{ remove_items = { herb = 1 } } -- thrower 只抛一次，门闩已复位
    H.eq(true, res2.success, "异常后门闩复位，下次 run 正常")
    H.eq(0, game:capability("inventory"):count("herb"), "复位后 run 正常扣减")
end)

------------------------------------------------------------------
-- F6 存档：不保存交易临时状态（save_data 恒空、节形状冻结、往返一致、恢复后可用）
------------------------------------------------------------------

H.test("不保存交易临时状态：save_data 恒空、transact 节 {version=1,data={}}、往返一致", function()
    local game = new_session("consumption-save", { herb = 3 }, {})
    local tx = game:capability("transact")
    H.eq(true, tx:run{
        charge = { copper = 10 },
        remove_items = { herb = 2 },
        grant_items = { gear = 1 },
    }.success, "先执行含 remove_items 的事务使状态非平凡")

    assert_eq_table({}, tx.save_data(), "save_data -> {}（dot 调用，F6）")
    assert_eq_table({}, tx:save_data(), "save_data -> {}（冒号调用，F6）")
    H.truthy(tx:validate({}) == nil, "validate 空表应通过")
    local bad_message = tx:validate({ stray = 1 })
    H.truthy(type(bad_message) == "string" and string.find(bad_message, "data", 1, true) ~= nil,
        "validate 非空表应返回坏档消息")

    local record = game:save()
    assert_eq_table({ version = 1, data = {} }, record.sections.transact,
        "transact 节形状冻结：无任何交易临时状态（F6）")
    local game2 = multi.restore(record, {
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        content = CONTENT,
        game_id = "consumption-save",
    })
    local record2 = game2:save()
    assert_eq_table(record, record2, "存档往返一致（三节全记录，F6）")
    local res = game2:capability("transact"):run{ remove_items = { herb = 1 } }
    H.eq(true, res.success, "恢复后 remove_items 正常")
    H.eq(0, game2:capability("inventory"):count("herb"), "恢复后状态延续（1→0）")
end)

------------------------------------------------------------------
-- 独立运行汇总（run_tests.lua 集成时该行仅为额外输出，不影响其结果解析）
------------------------------------------------------------------

io.write(string.format("RES-CONSUMPTION STANDALONE PASS=%d FAIL=%d\n",
    H.results.passed, H.results.failed))
if #H.results.failures > 0 then
    for _, failure in ipairs(H.results.failures) do
        io.write("  - " .. failure .. "\n")
    end
end
