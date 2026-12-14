-- tests/test_resources_transact.lua -- 资源批 R3 独占单测（transact）。
-- 合同：.zcode/resources-contract.md（R2 评审修订 2026-11-22）§3.5/§3.6/§2.10/§4。
-- 约定（§4②③④）：遵守 tests/helpers.lua（H.test/H.eq/H.expect_error_code）；只测本任务
-- 模块；不 require 其他资源模块源码或其单测——wallet/inventory 以下方自建桩 def 提供
-- （符合合同 §3.3/§3.4 冻结签名：私有节存状态、先落账后通知、blocked/result 形状对齐
-- fixture 先例），经底座 multi.new_game 注册驱动（transact 排依赖之后，§3.1/B）；
-- package.path 前置与 run_tests.lua:12 同法，可独立运行自验；不接入 run_tests.lua
-- （run_tests.lua 接线与 tests/test_resources.lua 集成归集成者串行最后）。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local session_state = require("kernel.multi.session_state")

H.current_file = "tests/test_resources_transact.lua"

local MAX_AMOUNT = 2^53 - 1

-- 合同 §4① 的 legacy 十模块确切键名（package.loaded 键 = require 名，
-- 对齐 test_multi_game_integration.lua 的 FORBIDDEN_LEGACY 名单）。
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

------------------------------------------------------------------
-- 加载隔离 + def 形状（§4④/§3.1）
-- 暖态隔离法（对齐 test_multi_game_integration.lua:95-99）：集成运行时更早的测试
-- 文件可能已载入 legacy 模块，故先清缓存再 require 本模块，断言 legacy 键仍为 nil。
------------------------------------------------------------------

local transact -- 下方首个用例内清缓存后重新 require，供其余用例使用

H.test("加载隔离与 def 形状：require transact 后 package.loaded 无 legacy 十模块", function()
    for _, name in ipairs(LEGACY_KEYS) do
        package.loaded[name] = nil
    end
    package.loaded["kernel.multi.resources.transact"] = nil
    transact = require("kernel.multi.resources.transact")
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil,
            "require transact 后 package.loaded 不应含 legacy 模块 " .. name)
    end
    H.truthy(package.loaded["kernel.util"] ~= nil, "白名单 kernel.util 应已加载")
    H.truthy(package.loaded["kernel.multi.session_state"] ~= nil,
        "白名单 kernel.multi.session_state 应已加载")
    local def = transact.def()
    H.eq("transact", def.name, "def.name 冻结（§3.1）")
    H.eq(1, def.version, "def.version 冻结（§3.1）")
    assert_eq_table({ "inventory", "wallet" }, def.requires, "def.requires 冻结（§3.1）")
    H.eq("function", type(def.setup), "def.setup 应为函数（setup(ctx)->handle）")
end)

------------------------------------------------------------------
-- 桩 def（符合合同 §3.3/§3.4 冻结签名；不 require R1/R2 源码）
-- 状态存能力私有节（每次经 section_data 取节，restore 整节替换后仍读活数据，
-- 对齐 fixture current_section 先例）；先落账后通知（§3.5）；仅变更操作记调用序。
------------------------------------------------------------------

local function make_wallet_stub(opts)
    return {
        name = "wallet",
        version = 1,
        requires = {},
        setup = function(ctx)
            local section = session_state.section_data(ctx.state, "wallet")
            for key in pairs(section) do
                section[key] = nil
            end
            section.balances = {}
            for name, amount in pairs(opts.balances or {}) do
                section.balances[name] = amount
            end

            local handle = {}
            local function balances()
                return session_state.section_data(ctx.state, "wallet").balances
            end
            local function record(line)
                if opts.log then
                    opts.log[#opts.log + 1] = line
                end
            end

            function handle:balance(name)
                if not util.is_nonempty_string(name) then
                    util.fail("invalid_argument", "balance 需要非空字符串币名。")
                end
                local have = balances()[name]
                if have == nil then
                    return 0 -- §2.10：未声明 → 0，严格 number
                end
                return have
            end

            function handle:can_spend(name, amount)
                if not util.is_nonempty_string(name) or not util.is_integer(amount)
                    or amount < 0 or amount > MAX_AMOUNT then
                    util.fail("invalid_argument",
                        "can_spend 需要（非空字符串币名, [0,2^53-1] 整数金额）。")
                end
                local have = balances()[name]
                if have == nil then
                    return false -- §2.10：未声明 → false，严格 boolean
                end
                return have >= amount
            end

            function handle:grant(name, amount)
                if not util.is_nonempty_string(name) or not util.is_integer(amount)
                    or amount < 0 or amount > MAX_AMOUNT then
                    util.fail("invalid_argument",
                        "grant 需要（非空字符串币名, [0,2^53-1] 整数金额）。")
                end
                if opts.defect_on and opts.defect_on.grant then
                    return { success = false, outcome = "blocked",
                        code = opts.defect_on.grant,
                        message = "注入的提交段缺陷（grant）", lines = { "注入的提交段缺陷（grant）" } }
                end
                local have = balances()[name]
                if have == nil then
                    return { success = false, outcome = "blocked", code = "unknown_currency",
                        message = "grant：币种「" .. name .. "」未声明。",
                        lines = { "grant：币种「" .. name .. "」未声明。" } }
                end
                if have + amount > MAX_AMOUNT then
                    return { success = false, outcome = "blocked", code = "wallet_overflow",
                        message = "grant：币种「" .. name .. "」将超整数上限。",
                        lines = { "grant：币种「" .. name .. "」将超整数上限。" } }
                end
                balances()[name] = have + amount -- 先落账（经 section_data 取活节，restore 整节替换后仍正确）
                record(string.format("wallet.grant %s=%s", name, tostring(amount)))
                -- 后通知（§3.3：delta 0 亦发，语义=操作成功可观察）
                session_state.publish(ctx.state, "wallet_changed",
                    { currency = name, delta = amount, balance = have + amount })
                return { success = true, outcome = "granted",
                    message = "已入账。", lines = { "已入账。" } }
            end

            function handle:spend(name, amount)
                if not util.is_nonempty_string(name) or not util.is_integer(amount)
                    or amount < 0 or amount > MAX_AMOUNT then
                    util.fail("invalid_argument",
                        "spend 需要（非空字符串币名, [0,2^53-1] 整数金额）。")
                end
                if opts.defect_on and opts.defect_on.spend then
                    return { success = false, outcome = "blocked",
                        code = opts.defect_on.spend,
                        message = "注入的提交段缺陷（spend）", lines = { "注入的提交段缺陷（spend）" } }
                end
                local have = balances()[name]
                if have == nil then
                    return { success = false, outcome = "blocked", code = "unknown_currency",
                        message = "spend：币种「" .. name .. "」未声明。",
                        lines = { "spend：币种「" .. name .. "」未声明。" } }
                end
                if have < amount then
                    return { success = false, outcome = "blocked", code = "insufficient_wallet",
                        message = "spend：币种「" .. name .. "」余额不足。",
                        lines = { "spend：币种「" .. name .. "」余额不足。" } }
                end
                balances()[name] = have - amount -- 先落账（经 section_data 取活节，restore 整节替换后仍正确）
                record(string.format("wallet.spend %s=%s", name, tostring(amount)))
                session_state.publish(ctx.state, "wallet_changed",
                    { currency = name, delta = -amount, balance = have - amount })
                return { success = true, outcome = "spent",
                    message = "已扣款。", lines = { "已扣款。" } }
            end

            function handle:balances_view()
                return util.deepcopy(balances())
            end

            return handle
        end,
    }
end

local function make_inventory_stub(opts)
    return {
        name = "inventory",
        version = 1,
        requires = {},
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

            local handle = {}
            local function entries()
                return session_state.section_data(ctx.state, "inventory").entries
            end
            local function declared()
                return session_state.section_data(ctx.state, "inventory").declared
            end
            local function find(id)
                for _, entry in ipairs(entries()) do
                    if entry.id == id then
                        return entry
                    end
                end
                return nil
            end
            local function record(line)
                if opts.log then
                    opts.log[#opts.log + 1] = line
                end
            end
            local function blocked_result(code, message)
                return { success = false, outcome = "blocked", code = code,
                    message = message, lines = { message } }
            end

            function handle:count(id)
                if not util.is_nonempty_string(id) then
                    util.fail("invalid_argument", "count 需要非空字符串物品 id。")
                end
                local entry = find(id)
                if entry == nil then
                    return 0 -- §2.10：数量类未知 → 0，严格 number
                end
                return entry.count
            end

            function handle:has(id, cnt)
                if not util.is_nonempty_string(id) or not util.is_integer(cnt) or cnt < 1 then
                    util.fail("invalid_argument",
                        "has 需要（非空字符串物品 id, 整数≥1 数量）。")
                end
                return handle:count(id) >= cnt -- 严格 boolean（§2.10）
            end

            function handle:stack_limit(id)
                if not util.is_nonempty_string(id) then
                    util.fail("invalid_argument", "stack_limit 需要非空字符串物品 id。")
                end
                local item = declared()[id]
                if item == nil then
                    util.fail("unknown_item",
                        string.format("物品「%s」未声明（§2.10）。", id))
                end
                return item.stack_limit -- nil 仅表示已声明且无上限
            end

            function handle:add(id, cnt)
                if not util.is_nonempty_string(id) or not util.is_integer(cnt) or cnt < 1 then
                    util.fail("invalid_argument",
                        "add 需要（非空字符串物品 id, 整数≥1 数量）。")
                end
                if opts.defect_on and opts.defect_on.add then
                    return blocked_result(opts.defect_on.add, "注入的提交段缺陷（add）")
                end
                local item = declared()[id]
                if item == nil then
                    return blocked_result("unknown_item",
                        string.format("add：物品「%s」未声明。", id))
                end
                local entry = find(id)
                local existing = entry and entry.count or 0
                local merged = existing + cnt
                if merged > MAX_AMOUNT then
                    return blocked_result("inventory_overflow",
                        string.format("add：物品「%s」合并后超整数上限。", id))
                end
                if item.stack_limit ~= nil and merged > item.stack_limit then
                    return blocked_result("stack_limit",
                        string.format("add：物品「%s」超堆叠上限。", id))
                end
                if entry ~= nil then
                    entry.count = merged
                else
                    entries()[#entries() + 1] = { id = id, count = cnt }
                end
                record(string.format("inventory.add %s=%s", id, tostring(cnt)))
                -- 后通知（§3.4：先 inventory_changed 再 item_acquired）
                session_state.publish(ctx.state, "inventory_changed", {})
                session_state.publish(ctx.state, "item_acquired",
                    { item_id = id, name = item.name, count = cnt })
                return { success = true, outcome = "added",
                    message = "已入库。", lines = { "已入库。" } }
            end

            function handle:remove(id, cnt)
                if not util.is_nonempty_string(id) or not util.is_integer(cnt) or cnt < 1 then
                    util.fail("invalid_argument",
                        "remove 需要（非空字符串物品 id, 整数≥1 数量）。")
                end
                if opts.defect_on and opts.defect_on.remove then
                    return blocked_result(opts.defect_on.remove, "注入的提交段缺陷（remove）")
                end
                local item = declared()[id]
                if item == nil then
                    return blocked_result("unknown_item",
                        string.format("remove：物品「%s」未声明。", id))
                end
                local entry = find(id)
                local existing = entry and entry.count or 0
                if existing < cnt then
                    return blocked_result("insufficient_stock",
                        string.format("remove：物品「%s」持有不足。", id))
                end
                entry.count = existing - cnt
                if entry.count == 0 then -- 归零删条目（对齐 Inventory.cs:36-71）
                    local list = entries()
                    for i, item_entry in ipairs(list) do
                        if item_entry == entry then
                            table.remove(list, i)
                            break
                        end
                    end
                end
                record(string.format("inventory.remove %s=%s", id, tostring(cnt)))
                session_state.publish(ctx.state, "inventory_changed", {})
                return { success = true, outcome = "removed",
                    message = "已扣减。", lines = { "已扣减。" } }
            end

            function handle:items_view()
                local out = {}
                for _, entry in ipairs(entries()) do
                    out[#out + 1] = { id = entry.id, count = entry.count }
                end
                table.sort(out, function(a, b)
                    return a.id < b.id
                end)
                return out
            end

            return handle
        end,
    }
end

------------------------------------------------------------------
-- 会话装配：transact 排依赖之后（§3.1/B）；默认内容零专名（任意非空串名）。
------------------------------------------------------------------

local DEFAULT_BALANCES = { alpha = 100, beta = 20, gamma = 0, delta = 0 }
local DEFAULT_DECLARED = {
    gear = { name = "Gear", stack_limit = 5 },
    ore = { name = "Ore" }, -- 缺省无上限（§3.2）
    apple = { name = "Apple", stack_limit = 10 },
    sword = { name = "Sword", stack_limit = 5 },
}
local DEFAULT_INITIAL = { gear = 2, ore = 1 }

-- build_session(opts) -> game, calls, events, wallet_opts, inventory_opts
-- opts: balances/declared/initial/game_id/listeners/wallet_defect/inv_defect
local function build_session(opts)
    opts = opts or {}
    local calls = {}
    local events = {}
    local listeners = {
        function(event, payload) -- 事件采集器恒为第一个监听器
            events[#events + 1] = { event = event, payload = util.deepcopy(payload) }
        end,
    }
    for _, fn in ipairs(opts.listeners or {}) do
        listeners[#listeners + 1] = fn
    end
    local wallet_opts = {
        balances = opts.balances or DEFAULT_BALANCES,
        defect_on = opts.wallet_defect,
        log = calls,
    }
    local inv_opts = {
        declared = opts.declared or DEFAULT_DECLARED,
        initial = opts.initial or DEFAULT_INITIAL,
        defect_on = opts.inv_defect,
        log = calls,
    }
    local game = multi.new_game{
        game_id = opts.game_id or "r3-transact",
        -- transact 排依赖之后（§3.1/B：底座 setup_order 保证依赖先行 setup）
        capabilities = {
            make_wallet_stub(wallet_opts),
            make_inventory_stub(inv_opts),
            transact.def(),
        },
        listeners = listeners,
    }
    return game, calls, events, wallet_opts, inv_opts
end

local function snapshot_state(game)
    return {
        balances = game:capability("wallet"):balances_view(),
        items = game:capability("inventory"):items_view(),
    }
end

------------------------------------------------------------------
-- §3.5 run 成功：调用次序、事件序列、applied 形状、状态变化
------------------------------------------------------------------

H.test("run 成功：提交调用次序与事件序列冻结、applied 形状、状态同步变化", function()
    local game, calls, events = build_session{}
    local tx = game:capability("transact")
    local plan = {
        charge = { alpha = 30 },
        grant_currencies = { beta = 5 },
        grant_items = { gear = 2 },
    }
    local res = tx:run(plan)
    H.eq(true, res.success, "run 应成功")
    H.eq("executed", res.outcome, "run 成功 outcome")
    assert_eq_table(
        { charged = { alpha = 30 }, granted_currencies = { beta = 5 }, granted_items = { gear = 2 } },
        res.applied, "applied 形状冻结（§3.5）")
    -- 提交段调用次序：charge → grant_currencies → grant_items（§3.5 冻结）
    assert_eq_table(
        { "wallet.spend alpha=30", "wallet.grant beta=5", "inventory.add gear=2" },
        calls, "提交段被调次序冻结")
    -- 事件序列 = 提交调用顺序；被调先落账后通知（§3.5/§3.3/§3.4）
    assert_eq_table({
        { event = "wallet_changed", payload = { currency = "alpha", delta = -30, balance = 70 } },
        { event = "wallet_changed", payload = { currency = "beta", delta = 5, balance = 25 } },
        { event = "inventory_changed", payload = {} },
        { event = "item_acquired", payload = { item_id = "gear", name = "Gear", count = 2 } },
    }, events, "事件序列与 payload 冻结")
    assert_eq_table({ alpha = 70, beta = 25, gamma = 0, delta = 0 },
        game:capability("wallet"):balances_view(), "余额同步变化")
    assert_eq_table({ { id = "gear", count = 4 }, { id = "ore", count = 1 } },
        game:capability("inventory"):items_view(), "库存同步合并堆叠")
end)

H.test("run 成功：组内字节序冻结（多币/多物品的提交与事件顺序可复现）", function()
    local game, calls, events = build_session{}
    local tx = game:capability("transact")
    local res = tx:run{
        charge = { beta = 3, alpha = 2 },          -- 键序故意乱序，断言按字节序提交
        grant_currencies = { gamma = 4, delta = 3 },
        grant_items = { sword = 1, apple = 1 },
    }
    H.eq(true, res.success, "run 应成功")
    assert_eq_table({
        "wallet.spend alpha=2", "wallet.spend beta=3",
        "wallet.grant delta=3", "wallet.grant gamma=4",
        "inventory.add apple=1", "inventory.add sword=1",
    }, calls, "组内按名字节序提交（§3.5）")
    assert_eq_table({
        { event = "wallet_changed", payload = { currency = "alpha", delta = -2, balance = 98 } },
        { event = "wallet_changed", payload = { currency = "beta", delta = -3, balance = 17 } },
        { event = "wallet_changed", payload = { currency = "delta", delta = 3, balance = 3 } },
        { event = "wallet_changed", payload = { currency = "gamma", delta = 4, balance = 4 } },
        { event = "inventory_changed", payload = {} },
        { event = "item_acquired", payload = { item_id = "apple", name = "Apple", count = 1 } },
        { event = "inventory_changed", payload = {} },
        { event = "item_acquired", payload = { item_id = "sword", name = "Sword", count = 1 } },
    }, events, "事件序列 = 提交调用顺序（§3.5）")
end)

H.test("applied 仅含 plan 实际提供的键组（形状冻结 §3.5）", function()
    local game, calls = build_session{}
    local tx = game:capability("transact")
    local res1 = tx:run{ charge = { alpha = 10 }, grant_items = { ore = 1 } }
    H.eq(true, res1.success, "run1 应成功")
    assert_eq_table({ charged = { alpha = 10 }, granted_items = { ore = 1 } },
        res1.applied, "applied 无 grant_currencies 键")
    H.truthy(res1.applied.granted_currencies == nil, "applied.granted_currencies 应缺席")
    local res2 = tx:run{ grant_currencies = { gamma = 1 } }
    H.eq(true, res2.success, "run2 应成功")
    assert_eq_table({ granted_currencies = { gamma = 1 } }, res2.applied,
        "applied 仅含 granted_currencies")
    H.truthy(res2.applied.charged == nil, "applied.charged 应缺席")
    H.truthy(res2.applied.granted_items == nil, "applied.granted_items 应缺席")
    H.eq("table", type(res2.applied), "applied 严格 table")
end)

------------------------------------------------------------------
-- preview：只读；各 blocked 分支 code 同源且零改动（§3.5/§2.10）
------------------------------------------------------------------

H.test("preview 成功：只读（视图/状态/事件零变化）", function()
    local game, calls, events = build_session{}
    local tx = game:capability("transact")
    local before = snapshot_state(game)
    local res = tx:preview{
        charge = { alpha = 30 },
        grant_currencies = { beta = 5 },
        grant_items = { gear = 2 },
    }
    H.eq(true, res.success, "preview 应通过")
    H.eq("feasible", res.outcome, "preview 成功 outcome")
    assert_eq_table(before.balances, game:capability("wallet"):balances_view(),
        "preview 后余额视图不变")
    assert_eq_table(before.items, game:capability("inventory"):items_view(),
        "preview 后库存视图不变")
    H.eq(0, #calls, "preview 不产生任何变更调用")
    H.eq(0, #events, "preview 不产生任何事件")
end)

H.test("preview 各 blocked 分支：code 同源、消息含首失败键、状态零改动", function()
    local game, calls, events = build_session{}
    local tx = game:capability("transact")
    local before = snapshot_state(game)

    local cases = {
        { plan = { charge = { ghost = 1 } }, code = "unknown_currency" },
        { plan = { charge = { alpha = 1000 } }, code = "insufficient_wallet" },
        { plan = { grant_currencies = { ghost = 1 } }, code = "unknown_currency" },
        { plan = { grant_currencies = { alpha = MAX_AMOUNT } }, code = "wallet_overflow" },
        { plan = { grant_items = { ghost = 1 } }, code = "unknown_item" },
        { plan = { grant_items = { gear = 4 } }, code = "stack_limit" }, -- 2+4 > 5
        { plan = { grant_items = { ore = MAX_AMOUNT } }, code = "inventory_overflow" }, -- 1+MAX
    }
    for idx, case in ipairs(cases) do
        local res = tx:preview(case.plan)
        H.eq(false, res.success, "用例 " .. idx .. " preview 应拒绝")
        H.eq("blocked", res.outcome, "用例 " .. idx .. " outcome 应为 blocked")
        H.eq(case.code, res.code, "用例 " .. idx .. " blocked code 应与被调预检同源")
        H.truthy(type(res.message) == "string" and #res.message > 0,
            "用例 " .. idx .. " 应有消息")
    end

    -- 首个失败即 blocked（逐项按提交段次序：charge 组先于 grant_items 组；
    -- charge 组内按字节序，消息含首失败键）
    local res_order = tx:preview{ charge = { alpha = 1000 }, grant_items = { ghost = 1 } }
    H.eq("insufficient_wallet", res_order.code,
        "charge 组量词失败先于 grant_items 组未知（逐项提交序）")
    local res_byte = tx:preview{ charge = { zghost = 1, aghost = 1 } }
    H.eq("unknown_currency", res_byte.code, "charge 组内首个失败")
    H.truthy(string.find(res_byte.message, "aghost", 1, true) ~= nil,
        "首个失败应为字节序最前的 aghost，消息含键名：" .. tostring(res_byte.message))

    -- 全分支零改动（§2.10/§3.5：预检只读，失败零变化不半写）
    assert_eq_table(before.balances, game:capability("wallet"):balances_view(),
        "各 blocked 分支后余额视图不变")
    assert_eq_table(before.items, game:capability("inventory"):items_view(),
        "各 blocked 分支后库存视图不变")
    H.eq(0, #calls, "各 blocked 分支不产生任何变更调用")
    H.eq(0, #events, "各 blocked 分支不产生任何事件")
end)

------------------------------------------------------------------
-- plan 形状严格性（§2.10：形状 → invalid_argument，先于未知/量词；全空拒绝）
------------------------------------------------------------------

H.test("plan 形状非法一律 fail invalid_argument（preview 与 run 同源）", function()
    local game, calls, events = build_session{}
    local tx = game:capability("transact")
    local before = snapshot_state(game)

    local bad_calls = {
        function() return tx:preview(nil) end,                        -- 非表
        function() return tx:preview("plan") end,                     -- 非表
        function() return tx:preview({}) end,                         -- 三键全空
        function() return tx:preview{ charge = {} } end,              -- 全空（键组存在但空）
        function() return tx:preview{ charge = {}, grant_currencies = {} } end, -- 全空
        function() return tx:preview{ unknown_key = { a = 1 } } end,  -- 未知键
        function() return tx:preview{ charge = "x" } end,             -- 键组非表
        function() return tx:preview{ grant_items = 3 } end,          -- 键组非表
        function() return tx:preview{ charge = { [1] = 5 } } end,     -- 键非非空串
        function() return tx:preview{ charge = { [""] = 5 } } end,    -- 空串键
        function() return tx:preview{ charge = { alpha = 1.5 } } end, -- 非整数
        function() return tx:preview{ charge = { alpha = -1 } } end,  -- 负数
        function() return tx:preview{ charge = { alpha = "5" } } end, -- 非 number
        function() return tx:preview{ charge = { alpha = MAX_AMOUNT + 1 } } end, -- 越上限
        function() return tx:preview{ grant_items = { gear = 0 } } end,   -- count < 1
        function() return tx:preview{ grant_items = { gear = 2.5 } } end, -- count 非整数
        function() return tx:preview{ charge = { alpha = true } } end,    -- 非 number
        -- 混合类型键：排序前先拦截形状违规（结构化 invalid_argument 而非裸错误）
        function() return tx:preview{ charge = { [1] = 5, alpha = 1 } } end,
        -- 形状先于未知/量词（§2.10 判定次序冻结）：已知组有未声明币种，但另一组形状非法
        function() return tx:preview{ charge = { ghost = 1 }, grant_currencies = "bad" } end,
    }
    for idx, bad_call in ipairs(bad_calls) do
        H.expect_error_code("invalid_argument", bad_call,
            "用例 " .. idx .. " preview 应 fail invalid_argument")
    end
    H.expect_error_code("invalid_argument", function()
        return tx:run{}
    end, "run 全空 plan 应 fail invalid_argument")

    assert_eq_table(before.balances, game:capability("wallet"):balances_view(),
        "形状失败后余额视图不变")
    assert_eq_table(before.items, game:capability("inventory"):items_view(),
        "形状失败后库存视图不变")
    H.eq(0, #calls, "形状失败不产生任何变更调用")
    H.eq(0, #events, "形状失败不产生任何事件")
end)

------------------------------------------------------------------
-- run 第一阶段预检：blocked 零变化（§3.5：任何失败 blocked 返回，状态零变化）
------------------------------------------------------------------

H.test("run 预检失败：blocked 零改动、无变更调用、无事件", function()
    local game, calls, events = build_session{}
    local tx = game:capability("transact")
    local before = snapshot_state(game)

    local res1 = tx:run{ charge = { alpha = 1000 } }
    H.eq(false, res1.success, "run 余额不足应 blocked")
    H.eq("insufficient_wallet", res1.code, "run blocked code 同源")
    local res2 = tx:run{ charge = { alpha = 10 }, grant_items = { ghost = 1 } }
    H.eq("unknown_item", res2.code, "run 全量复核：后组未知同样拦截（未执行任何提交）")

    assert_eq_table(before.balances, game:capability("wallet"):balances_view(),
        "预检失败后余额视图不变")
    assert_eq_table(before.items, game:capability("inventory"):items_view(),
        "预检失败后库存视图不变")
    H.eq(0, #calls, "预检失败零变更调用（不半写）")
    H.eq(0, #events, "预检失败零事件")
end)

------------------------------------------------------------------
-- 提交段被调 blocked → 底座缺陷 fail invalid_argument（§3.5/§2.5）。
-- R3 原子提交修订（2026-11-22，针对性更新旧边界断言并记录）：提交段内部错误不再
-- "已执行步骤不回滚"，改为按提交前快照回滚——无部分状态残留（§3.5 R3）；缓冲事件
-- 丢弃（零通知）；异常路径门闩复位（后续 run 正常）。旧断言"charge 已落账保留/
-- 首步通知已发出"随半提交窗口一并废除（旧语义=跨资源半提交，本批修复目标）。
------------------------------------------------------------------

H.test("提交段被调 blocked：fail invalid_argument、快照回滚无半态、零通知、门闩复位", function()
    local game, calls, events, wallet_opts = build_session{
        wallet_defect = { grant = "wallet_overflow" }, -- 注入：grant 返回 blocked
    }
    local tx = game:capability("transact")

    H.expect_error_code("invalid_argument", function()
        return tx:run{ charge = { alpha = 10 }, grant_currencies = { beta = 5 } }
    end, "提交段被调返回 blocked 应视为底座缺陷 fail invalid_argument")

    -- 提交段内部错误：按提交前快照回滚，无部分状态残留（§3.5 R3 修订）
    assert_eq_table({ alpha = 100, beta = 20, gamma = 0, delta = 0 },
        game:capability("wallet"):balances_view(), "快照回滚：charge 已撤销，无半态")
    H.eq(2, game:capability("inventory"):count("gear"), "未执行键组零变化（快照还原）")
    assert_eq_table({ "wallet.spend alpha=10" }, calls,
        "提交调用已发生（调用记录保留，状态已回滚）")
    H.eq(0, #events, "缓冲事件随回滚丢弃：零通知（无宿主外部副作用）")

    -- 异常路径门闩复位：解除注入后下一 run 自回滚后状态正常起算
    wallet_opts.defect_on = nil
    local res = tx:run{ charge = { alpha = 5 } }
    H.eq(true, res.success, "异常路径后门闩已复位，下一 run 正常")
    H.eq(95, game:capability("wallet"):balance("alpha"), "复位后 run 自原状正常落账")
end)

------------------------------------------------------------------
-- 监听器异常界定（§3.5 R3 原子提交修订）：原样冒泡不转译；通知段异常时全部资源
-- 已提交且状态保持完整（不回滚）；通知流首个异常即中止（其后缓冲事件不再送达）；
-- 异常路径门闩复位（异常后再次 run 正常）。
-- （R3 针对性更新记录：旧断言"后续提交步骤不再执行/grant_items 未执行"描述的是
-- 修复前的跨资源半提交边界——监听器在提交段中途抛错致扣款成功而发物品未执行；
-- 原子提交后提交段先于通知全部完成，该窗口不复存在。）
------------------------------------------------------------------

H.test("监听器抛错：原始异常原样冒泡（非 result 形状）、全部提交保留、门闩复位", function()
    local thrower_fired = false
    local function thrower(_event, _payload)
        if not thrower_fired then
            thrower_fired = true
            error("监听器注入异常-boom", 0) -- level 0：不带位置前缀，冒泡值可全等断言
        end
    end
    local game, calls, events = build_session{ listeners = { thrower } }
    local tx = game:capability("transact")

    local ok, err = pcall(tx.run, tx, {
        charge = { alpha = 10 },
        grant_currencies = { beta = 5 },
        grant_items = { gear = 1 },
    })
    H.truthy(not ok, "监听器异常应使 run 抛出")
    H.truthy(type(err) == "string" and err == "监听器注入异常-boom",
        "异常应携带原始值原样冒泡（非 blocked/invalid_argument result 形状），实际: "
            .. dump(err))

    -- 原子提交：提交段先于通知全部完成——通知段异常不回滚任何已提交状态
    assert_eq_table({ alpha = 90, beta = 25, gamma = 0, delta = 0 },
        game:capability("wallet"):balances_view(), "全部提交保留（charge+grant_currencies）")
    H.eq(3, game:capability("inventory"):count("gear"), "grant_items 亦已提交保留")
    assert_eq_table(
        { "wallet.spend alpha=10", "wallet.grant beta=5", "inventory.add gear=1" },
        calls, "提交段全部完成（次序冻结）")
    H.eq(1, #events, "通知流首事件异常即中止：其后缓冲事件不再送达")
    H.eq("wallet_changed", events[1].event, "首事件类型")

    -- 门闩已复位：再次 run 正常（thrower 只抛一次，不再拦截）
    local res = tx:run{ charge = { alpha = 5 } }
    H.eq(true, res.success, "异常后门闩复位，下次 run 正常（§5.3）")
    H.eq(85, game:capability("wallet"):balance("alpha"), "复位后 run 正常落账")
end)

------------------------------------------------------------------
-- 重入防护（§3.5）：持锁重入 run → fail transact_reentry；preview 重入不受限；
-- 门闩正常路径复位。
------------------------------------------------------------------

H.test("重入防护：监听器回调栈内重入 run → transact_reentry，preview 重入不受限", function()
    local tx_ref = nil -- 监听器经 upvalue 取 transact handle（new_game 后回填）
    local probe = {}
    local function reentrant_listener(_event, _payload)
        if probe.done then
            return
        end
        probe.done = true
        -- preview 重入不受限（§3.5：preview 纯只读、不设门闩）
        local pok, pres = pcall(tx_ref.preview, tx_ref, { charge = { beta = 1 } })
        probe.preview_ok = pok and type(pres) == "table" and pres.success == true
        -- 持锁重入 run → fail("transact_reentry")（编程错误，非 blocked）
        local rok, rerr = pcall(tx_ref.run, tx_ref, { charge = { alpha = 999 } })
        probe.reentry_ok = not rok
        probe.reentry_code = type(rerr) == "table" and rerr.code or tostring(rerr)
    end
    local game, calls, events = build_session{ listeners = { reentrant_listener } }
    local tx = game:capability("transact")
    tx_ref = tx

    local res = tx:run{ charge = { alpha = 10 }, grant_items = { gear = 1 } }
    H.eq(true, res.success, "外层 run 应正常完成（重入被门闩拦截而非破坏外层事务）")
    H.truthy(probe.preview_ok == true, "run 执行中 preview 重入应不受限且成功")
    H.truthy(probe.reentry_ok == true, "run 执行中重入 run 应失败")
    H.eq("transact_reentry", probe.reentry_code, "重入错误码冻结（§3.5）")

    -- 重入 run 未执行任何变更（门闩在入口即拦截）：状态只反映外层事务
    assert_eq_table({ alpha = 90, beta = 20, gamma = 0, delta = 0 },
        game:capability("wallet"):balances_view(), "重入 run 零变更")
    H.eq(3, game:capability("inventory"):count("gear"), "外层 grant_items 正常执行")
    assert_eq_table(
        { "wallet.spend alpha=10", "inventory.add gear=1" },
        calls, "调用序仅含外层事务提交段")
    H.eq(3, #events, "事件仅含外层事务提交段通知")

    -- 正常路径门闩复位：后续 run 正常
    local res2 = tx:run{ grant_currencies = { beta = 1 } }
    H.eq(true, res2.success, "外层正常完成后门闩已复位")
end)

------------------------------------------------------------------
-- 存档（§3.6）：save_data={}、validate 拒非空表、load_data 清-重填；
-- 经底座 game:save/multi.restore 全记录往返一致；坏 transact 节 save_invalid。
------------------------------------------------------------------

H.test("存档：transact 节为空表、validate 拒非空、save→restore→save 全记录一致", function()
    local game = build_session{}
    local tx = game:capability("transact")
    H.eq(true, tx:run{ charge = { alpha = 30 }, grant_currencies = { beta = 5 },
        grant_items = { gear = 2 } }.success, "先执行一笔事务使状态非平凡")

    -- 直接回调（§3.6）：save_data 恒空表；validate 通过/拒绝
    assert_eq_table({}, tx.save_data(), "save_data -> {}（dot 调用）")
    assert_eq_table({}, tx:save_data(), "save_data -> {}（冒号调用）")
    H.truthy(tx:validate({}) == nil, "validate 空表应通过")
    H.truthy(tx.validate({}) == nil, "validate 空表（dot 调用）应通过")
    local bad_message = tx:validate({ stray = 1 })
    H.truthy(type(bad_message) == "string" and string.find(bad_message, "data", 1, true) ~= nil,
        "validate 非空表应返回含字段名的坏档消息：" .. tostring(bad_message))
    local non_table_message = tx:validate(42)
    H.truthy(type(non_table_message) == "string",
        "validate 非表应返回坏档消息（防御性）")

    -- 全记录往返（game:save → multi.restore → game:save）
    local record = game:save()
    assert_eq_table({ version = 1, data = {} }, record.sections.transact,
        "transact 节形状冻结（version=1, data={}）")
    H.eq("multi-game", record.format, "record.format 由底座组包")
    local game2 = multi.restore(record, {
        capabilities = {
            make_wallet_stub{ balances = DEFAULT_BALANCES, log = {} },
            make_inventory_stub{ declared = DEFAULT_DECLARED, initial = DEFAULT_INITIAL, log = {} },
            transact.def(),
        },
        game_id = "r3-transact",
    })
    local record2 = game2:save()
    assert_eq_table(record, record2, "存档往返一致（三节全记录）")
    -- 恢复后的会话可用：transact handle 正常驱动
    local tx2 = game2:capability("transact")
    H.eq(true, tx2:run{ charge = { alpha = 1 } }.success, "恢复后 run 正常")
    H.eq(69, game2:capability("wallet"):balance("alpha"), "恢复后状态可继续变化")

    -- 坏 transact 节：非空 data → 底座逐条 save_invalid（§3.6 validate 拒非空表）
    local bad_record = util.deepcopy(record)
    bad_record.sections.transact.data = { stray = 1 }
    H.expect_error_code("save_invalid", function()
        return multi.restore(bad_record, {
            capabilities = {
                make_wallet_stub{ balances = DEFAULT_BALANCES, log = {} },
                make_inventory_stub{ declared = DEFAULT_DECLARED, initial = DEFAULT_INITIAL, log = {} },
                transact.def(),
            },
            game_id = "r3-transact",
        })
    end, "transact 节非空 data 应 save_invalid")
end)

------------------------------------------------------------------
-- 依赖注册时序（§3.1/B）：transact 先于依赖或缺依赖 → 底座注册期 unknown_capability。
------------------------------------------------------------------

H.test("注册时序守卫：transact 先于依赖或缺任一依赖 → 注册期 unknown_capability", function()
    H.expect_error_code("unknown_capability", function()
        return multi.new_game{
            game_id = "r3-order-1",
            capabilities = { transact.def(), make_wallet_stub{}, make_inventory_stub{} },
        }
    end, "transact 排在依赖之前应注册期拒绝")
    H.expect_error_code("unknown_capability", function()
        return multi.new_game{
            game_id = "r3-order-2",
            capabilities = { make_wallet_stub{}, transact.def() },
        }
    end, "缺 inventory 依赖应注册期拒绝")
end)

------------------------------------------------------------------
-- 独立运行汇总（run_tests.lua 集成时该行仅为额外输出，不影响其结果解析）
------------------------------------------------------------------

io.write(string.format("R3-STANDALONE PASS=%d FAIL=%d\n",
    H.results.passed, H.results.failed))
if #H.results.failures > 0 then
    for _, failure in ipairs(H.results.failures) do
        io.write("  - " .. failure .. "\n")
    end
end
