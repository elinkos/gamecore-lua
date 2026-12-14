-- tests/test_resource_consumption_integration.lua -- 资源消耗批集成端到端（2026-11-22 新增批）。
-- 合同：.zcode/resources-contract.md §3.5（remove_items 扩展批修订见
-- tests/test_resource_consumption.lua 头注 F1-F7）+ .zcode/resource-rules-contract.md
-- （not_have_items 负向条件批扩展见 rules.lua 头注）；本批为"接线与集成验收"批：
-- 前两批专项（tests/test_resource_consumption.lua、tests/test_resource_negative_conditions.lua）
-- 与本文件在本批接入 tests/run_tests.lua，本文件为无RPG宿主消耗闭环集成端到端
-- （验收编排 .zcode/verify_resource_consumption.py 的专项分段之一）。
-- 约定（沿 tests/test_resource_rules_integration.lua 先例）：驱动真实公共 multi API——
-- 真实 wallet/inventory/transact/rules def 经 multi.new_game / multi.restore 装配、
-- 真实 content 切片、真实事件（on_event）、真实 game:save/restore；提交调用序观测与
-- 提交段缺陷注入用本文件内自建桩 def（状态存 "wallet"/"inventory" 私有节、先落账后
-- 通知、blocked/result 形状对齐合同，对齐 test_resource_consumption.lua 先例）；
-- 不 require 其他测试文件；package.path 前置与 run_tests.lua:12 同法，独立可运行自验；
-- 纯内存驱动；词表零专名零 RPG 语义（coin/gem/ore/part/seal/bolt 为宿主 content 声明名）。
-- 覆盖映射（本批 ask）：
--   无RPG宿主消耗原料→得到产物和货币→存读继续（负向门关→售出→门开→再产→再存读）… 用例①
--   库存不足/未知/容量/溢出全计划失败零状态零事件 + 门闩复位（经 rules 层四组 plan）… 用例②
--   同物品扣加顺序明确（桩提交调用序+事件序列双证；真实中间容量放行/拒绝；
--   净额检查不可绕过不足）……………………………………………………………… 用例③
--   提交段内部异常回滚（经 rules.apply，桩注入抛错/blocked 两形态：快照回滚无半态、
--   零通知、原值冒泡、门闩复位）………………………………………………………… 用例④
--   通知首回调见完整交易新态（charge/grant_currencies/remove_items/grant_items 四组
--   全部在首个回调可见）…………………………………………………………………… 用例⑤
--   通知异常完整提交（四组全部保留、存读=已提交态、门闩复位、恢复后继续）…… 用例⑥
--   重入与会话隔离（通知回调内本会话 run/直接变更 transact_reentry、只读可见全态；
--   跨会话事务不误拦、互不串扰）………………………………………………………… 用例⑦
--   负向条件四象限（已声明缺少通过 / 有物品拒绝零副作用 / 未知 fail unknown_item
--   不误放 / 复合条件失败零副作用含条件门先于 effects 形状、矛盾组合恒 false）… 用例⑧
--   全程 legacy 十模块零加载（无RPG宿主收尾断言）…………………………………… 用例⑨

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
local rules_mod = require("kernel.multi.resources.rules")

H.current_file = "tests/test_resource_consumption_integration.lua"

-- 本文件分段计数基线（helpers 结果跨文件共享：run_tests.lua 全套与独立运行均按差值打印）。
local PASSED0, FAILED0 = H.results.passed, H.results.failed

local MAX_SAFE = 9007199254740991 -- 2^53-1（resources-contract.md §2.3 整数安全上限）

-- legacy 十模块确切键名（package.loaded 键 = require 名，对齐 test_resource_rules.lua:25-29）。
local LEGACY_KEYS = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

------------------------------------------------------------------
-- 本地辅助（测试私有；helpers.lua 无深比较）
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
    H.eq(code, res.code, msg or "blocked result code 应为 " .. code)
    H.truthy(type(res.message) == "string", msg or "blocked result message 应为字符串")
end

local function recorder()
    local rec = { events = {} }
    rec.fn = function(event, payload)
        rec.events[#rec.events + 1] = { event = event, payload = util.deepcopy(payload) }
    end
    return rec
end

------------------------------------------------------------------
-- 真实模块会话装配（wallet+inventory+transact+rules；initial 入仓在监听器挂接前，
-- 准备阶段事件不入本次观测；词表零专名）
------------------------------------------------------------------

local function make_content(balances, items)
    return {
        wallet = { currencies = balances },
        inventory = { items = items },
    }
end

local function all_caps()
    return {
        wallet_mod.def(),
        inventory_mod.def(),
        transact_mod.def(),
        rules_mod.def(),
    }
end

local function new_session(game_id, balances, items, initial, listeners)
    local game = multi.new_game({
        game_id = game_id,
        capabilities = all_caps(),
        content = make_content(balances, items),
    })
    local ids = {}
    for id, _ in pairs(initial or {}) do
        ids[#ids + 1] = id
    end
    table.sort(ids)
    local inv = game:capability("inventory")
    for _, id in ipairs(ids) do
        local res = inv:add(id, initial[id])
        H.truthy(res.success, "准备阶段 add " .. id .. " 应成功")
    end
    for _, fn in ipairs(listeners or {}) do
        game:on_event(fn)
    end
    return game
end

local function restore_session(record, balances, items)
    return multi.restore(record, {
        capabilities = all_caps(),
        content = make_content(balances, items),
    })
end

------------------------------------------------------------------
-- 桩 def（提交调用序观测 / 提交段缺陷注入；对齐 test_resource_consumption.lua 先例：
-- 状态存 "wallet"/"inventory" 私有节〔txn_gate.SNAP_SECTIONS 快照面〕、先落账后通知、
-- blocked/result 形状对齐合同；transact/rules 用真实 def——即经 rules 层端到端驱动）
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
                session_state.publish(ctx.state, "wallet_changed",
                    { currency = name, delta = amount, balance = b[name] })
                return { success = true, outcome = "granted",
                    message = "已入账。", lines = { "已入账。" } }
            end
            function handle:spend(name, amount)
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
                session_state.publish(ctx.state, "wallet_changed",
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
                    error("consume-integ-boom-add", 0) -- 提交段中途抛错（非 result 形状）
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
    return multi.new_game({
        game_id = game_id,
        capabilities = {
            make_wallet_stub(opts),
            make_inventory_stub(opts),
            transact_mod.def(), -- transact 排依赖之后（§3.1/B）
            rules_mod.def(), -- 经 rules 层端到端驱动
        },
        listeners = listeners or {},
    })
end

------------------------------------------------------------------
-- ① 无RPG宿主消耗闭环：消耗原料 → 得到产物和货币 → 存读 → 继续（负向门关→售出→
--    门开→再产→再存读；以档为准、规则/交易跨存读可用）
------------------------------------------------------------------

local LOOP_ITEMS = {
    ore = { name = "Ore" },
    part = { name = "Part", stack_limit = 3 },
}

H.test("无RPG宿主消耗闭环：消耗原料→产物+货币→存读→负向门关→售出→门开→再产→再存读", function()
    local rec1 = recorder()
    local g1 = new_session("consump-loop-g1", { coin = 0 }, LOOP_ITEMS, { ore = 4 }, { rec1.fn })
    local r1 = g1:capability("rules")
    local craft = {
        conditions = { min_items = { ore = 2 }, not_have_items = { part = true } },
        effects = { remove_items = { ore = 2 }, grant_items = { part = 1 },
            grant_currencies = { coin = 3 } },
    }
    -- 预检（只读）：remove_items 扩展后四组消息冻结；负向/正向条件门均过
    local pv = r1:preview(craft)
    H.truthy(type(pv) == "table" and pv.success == true, "闭环·预检应可行")
    H.truthy(string.find(pv.message, "扣物品 1 项", 1, true) ~= nil,
        "预检消息含扣物品组（remove_items 扩展批冻结格式）")
    H.eq(0, #rec1.events, "预检零事件")
    -- 交易：消耗原料 → 得到产物和货币
    local made = r1:apply(craft)
    H.truthy(type(made) == "table" and made.success == true, "闭环·apply 应 executed")
    assert_eq_table(
        { removed_items = { ore = 2 }, granted_items = { part = 1 },
            granted_currencies = { coin = 3 } },
        made.applied, "applied 三组条件字段（无 charged 键）")
    H.eq(2, g1:capability("inventory"):count("ore"), "消耗后原料 4-2")
    H.eq(1, g1:capability("inventory"):count("part"), "产物 1")
    H.eq(3, g1:capability("wallet"):balance("coin"), "货币 0+3")
    -- 事件序列 = 提交序：grant_currencies → remove_items → grant_items
    assert_eq_table({
        { event = "wallet_changed", payload = { currency = "coin", delta = 3, balance = 3 } },
        { event = "inventory_changed", payload = {} },
        { event = "inventory_changed", payload = {} },
        { event = "item_acquired", payload = { item_id = "part", name = "Part", count = 1 } },
    }, rec1.events, "消耗交易事件序列与 payload 冻结")
    -- 存读①：以档为准（content 初始故意给 999）；transact/rules 节最小化
    local rec_save1 = g1:save()
    assert_eq_table({ version = 1, data = {} }, rec_save1.sections.transact,
        "transact 节最小化（不保存交易临时状态）")
    assert_eq_table({ version = 1, data = {} }, rec_save1.sections.rules,
        "rules 节最小化")
    assert_eq_table({ { id = "ore", count = 2 }, { id = "part", count = 1 } },
        rec_save1.sections.inventory.data.entries, "inventory 节按 id 字节序")
    local g2 = restore_session(rec_save1, { coin = 999 }, LOOP_ITEMS)
    local r2 = g2:capability("rules")
    H.eq(3, g2:capability("wallet"):balance("coin"), "存读①：余额以档为准（非 999）")
    H.eq(2, g2:capability("inventory"):count("ore"), "存读①：原料以档为准")
    H.eq(1, g2:capability("inventory"):count("part"), "存读①：产物以档为准")
    -- 负向门关：已持有产物 → condition_failed 零状态零事件
    local rec2 = recorder()
    g2:on_event(rec2.fn)
    assert_blocked(r2:apply(craft), "condition_failed", "负向门关：已持有 part → 拒绝")
    H.eq(2, g2:capability("inventory"):count("ore"), "门关零状态（原料不变）")
    H.eq(3, g2:capability("wallet"):balance("coin"), "门关零状态（余额不变）")
    H.eq(0, #rec2.events, "门关零事件")
    -- 售出产物（remove_items 归零删条目）→ 门开 → 再产（存读后继续）
    H.truthy(r2:apply({ effects = { remove_items = { part = 1 } } }).success,
        "售出产物 executed（remove_items 跨存读可用）")
    assert_eq_table({ { id = "ore", count = 2 } }, g2:capability("inventory"):items_view(),
        "归零删条目（§3.4）")
    H.truthy(r2:apply(craft).success, "门开后再产 executed")
    H.eq(0, g2:capability("inventory"):count("ore"), "原料 2-2")
    H.eq(1, g2:capability("inventory"):count("part"), "产物 1")
    H.eq(6, g2:capability("wallet"):balance("coin"), "货币 3+3（单调一致）")
    H.eq(5, #rec2.events, "门关 0 + 售出 1 + 再产 4 = 5 事件")
    -- 存读②：继续消耗（货币换原料 → 再产），规则与交易在第三会话仍可用
    local rec_save2 = g2:save()
    local g3 = restore_session(rec_save2, { coin = 0 }, LOOP_ITEMS)
    local r3 = g3:capability("rules")
    H.eq(6, g3:capability("wallet"):balance("coin"), "存读②：余额以档为准")
    H.eq(0, g3:capability("inventory"):count("ore"), "存读②：原料以档为准")
    H.eq(1, g3:capability("inventory"):count("part"), "存读②：产物以档为准")
    H.truthy(r3:apply({
        conditions = { min_items = { part = 1 }, not_have_items = { ore = true } },
        effects = { remove_items = { part = 1 }, grant_items = { ore = 4 },
            grant_currencies = { coin = 0 } },
    }).success, "闭环继续：逆向消耗（产物→原料）executed")
    H.eq(4, g3:capability("inventory"):count("ore"), "逆向消耗后原料 4")
    H.eq(6, g3:capability("wallet"):balance("coin"), "delta 0 亦发（余额不变）")
    H.truthy(r3:apply(craft).success, "闭环继续：再产 executed")
    H.eq(2, g3:capability("inventory"):count("ore"), "原料 4-2")
    H.eq(1, g3:capability("inventory"):count("part"), "产物 1")
    H.eq(9, g3:capability("wallet"):balance("coin"), "货币 6+3")
end)

------------------------------------------------------------------
-- ② 失败零态零事件：库存不足/未知/容量/溢出全计划失败（经 rules 层四组 plan，
--    任一段失败则整计划不提交）+ 门闩复位 + 中间余额放行正对照
------------------------------------------------------------------

H.test("失败零态零事件：库存不足/未知/容量/溢出全计划失败；门闩复位；中间余额放行正对照",
function()
    local rec = recorder()
    local game = new_session("consump-fail-zero", { coin = 10 },
        { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 2 },
            free = { name = "Free" } },
        { ore = 1, part = 2, free = 2 }, { rec.fn })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")

    -- 库存不足（remove_items 段失败 → 整计划不提交，charge/grant 段一并取消）
    assert_blocked(r:apply({
        effects = { charge = { coin = 1 }, grant_currencies = { coin = 1 },
            remove_items = { ore = 5 }, grant_items = { part = 1 } },
    }), "insufficient_stock", "库存不足 → 全计划失败")
    -- 未知（remove_items 组同码 inventory:remove：unknown_item）
    assert_blocked(r:apply({
        effects = { charge = { coin = 1 }, remove_items = { ghost = 1 } },
    }), "unknown_item", "扣未声明物品")
    assert_blocked(r:apply({ effects = { charge = { ghost = 1 } } }),
        "unknown_currency", "扣未声明币种")
    -- 容量（grant_items 段对中间数量判定失败 → 全计划失败）
    assert_blocked(r:apply({
        effects = { charge = { coin = 1 }, remove_items = { ore = 1 },
            grant_items = { part = 3 } },
    }), "stack_limit", "超堆叠上限（part 恰满 2）")
    -- 溢出（库存：中间数量 1 + 2^53-1 > 2^53-1）
    assert_blocked(r:apply({
        effects = { remove_items = { free = 1 }, grant_items = { free = MAX_SAFE } },
    }), "inventory_overflow", "库存溢出（中间数量判定）")
    -- 溢出（钱包：中间余额 10-4=6 + 2^53-1 > 2^53-1）
    assert_blocked(r:apply({
        effects = { charge = { coin = 4 }, grant_currencies = { coin = MAX_SAFE } },
    }), "wallet_overflow", "钱包溢出（中间余额判定）")
    -- 形状违规（抛错通道 invalid_argument；含本批修订后仍真正未知的键 consume_items）
    H.expect_error_code("invalid_argument", function() r:apply({ effects = {} }) end)
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { consume_items = { ore = 1 } } })
    end)

    -- 全部失败后：状态零变化、零事件（全计划失败零副作用）
    H.eq(10, wallet:balance("coin"), "失败后余额零变化")
    H.eq(1, inventory:count("ore"), "失败后原料零变化")
    H.eq(2, inventory:count("part"), "失败后产物零变化")
    H.eq(2, inventory:count("free"), "失败后 free 零变化")
    H.eq(0, #rec.events, "全部失败零事件")
    -- 门闩复位：失败后直接变更与 apply 即时可用
    H.truthy(wallet:grant("coin", 1).success, "失败后直接变更即时可用（门闩复位）")
    H.truthy(inventory:add("ore", 1).success, "失败后直接入库即时可用")
    H.truthy(r:apply({ effects = { remove_items = { ore = 1 } } }).success,
        "失败后 apply 即时可用")
    H.eq(1, inventory:count("ore"), "ore 1+1-1")
    -- 中间余额放行正对照（本批改齐：旧版按原始余额判定会保守误拒）
    local res = r:apply({
        effects = { charge = { coin = 4 }, grant_currencies = { coin = MAX_SAFE - 7 } },
    })
    H.truthy(type(res) == "table" and res.success == true,
        "同币先扣后加按中间余额 11-4=7 判定放行（11-7+MAX_SAFE=MAX_SAFE 恰达）")
    H.eq(MAX_SAFE, wallet:balance("coin"), "提交后余额恰安全上限")
    assert_blocked(r:apply({ effects = { grant_currencies = { coin = 1 } } }),
        "wallet_overflow", "恰上限后再发 1 → 溢出拒绝")
    H.eq(6, #rec.events, "直接变更 1+2 + remove 1 + 中间余额放行 2 = 6 事件（失败零事件）")
end)

------------------------------------------------------------------
-- ③ 同物品扣加顺序明确：桩提交调用序 + 事件序列双证（F2 冻结）；真实模块中间
--    容量放行/拒绝；净额检查不可绕过不足
------------------------------------------------------------------

H.test("同物品扣加顺序明确：桩提交调用序+事件序列双证；中间容量放行/拒绝；净额不绕过不足",
function()
    -- A. 桩提交调用序：charge → grant_currencies → remove_items → grant_items，组内字节序
    local log = {}
    local rec = recorder()
    local stubbed = stub_session("consump-order", {
        balances = { a = 10, b = 5, x = 0, y = 0 },
        declared = { w = { name = "W" }, z = { name = "Z" },
            c = { name = "C" }, d = { name = "D" } },
        initial = { w = 2, z = 1 },
        log = log,
    }, { rec.fn })
    local made = stubbed:capability("rules"):apply({
        effects = { charge = { b = 1, a = 2 }, grant_currencies = { y = 1, x = 3 },
            remove_items = { z = 1, w = 2 }, grant_items = { d = 1, c = 4 } },
    })
    H.truthy(type(made) == "table" and made.success == true, "桩会话四组 plan 应 executed")
    assert_eq_table({
        "wallet.spend a=2", "wallet.spend b=1", -- charge 组内字节序
        "wallet.grant x=3", "wallet.grant y=1", -- grant_currencies 组内字节序
        "inventory.remove w=2", "inventory.remove z=1", -- remove_items 组内字节序
        "inventory.add c=4", "inventory.add d=1", -- grant_items 组内字节序
    }, log, "提交调用序冻结：charge→grant_currencies→remove_items→grant_items（组内字节序）")
    local names = {}
    for _, item in ipairs(rec.events) do
        names[#names + 1] = item.event
    end
    assert_eq_table({
        "wallet_changed", "wallet_changed", "wallet_changed", "wallet_changed",
        "inventory_changed", "inventory_changed",
        "inventory_changed", "item_acquired",
        "inventory_changed", "item_acquired",
    }, names, "事件序列 = 提交调用顺序（txn_gate 缓冲后统一送达）")
    assert_eq_table({ currency = "a", delta = -2, balance = 8 }, rec.events[1].payload,
        "wallet_changed payload 冻结（spend）")
    assert_eq_table({ item_id = "c", name = "C", count = 4 }, rec.events[8].payload,
        "item_acquired payload 冻结（add）")
    H.eq(8, stubbed:capability("wallet"):balance("a"), "桩状态与调用序一致（a 10-2）")

    -- B. 真实模块同物品先扣后加：中间容量准确放行（上限 5 持有 5，扣 5 加 5）
    local recB = recorder()
    local game = new_session("consump-intermediate", { coin = 0 },
        { part = { name = "Part", stack_limit = 5 }, herb = { name = "Herb" } },
        { part = 5, herb = 2 }, { recB.fn })
    local r = game:capability("rules")
    local inventory = game:capability("inventory")
    H.truthy(r:apply({
        effects = { remove_items = { part = 5 }, grant_items = { part = 5 } },
    }).success, "同物品扣 5 加 5 按中间容量放行（旧版按原始判定保守误拒）")
    H.eq(5, inventory:count("part"), "提交后 part 恢复 5")
    H.eq(3, #recB.events, "remove 1 + add 2 = 3 事件")
    assert_blocked(r:apply({
        effects = { remove_items = { part = 1 }, grant_items = { part = 5 } },
    }), "stack_limit", "中间数量 4+5=9 > 上限 5 → 拒绝（预检与提交同态无漏判）")
    H.eq(5, inventory:count("part"), "拒绝零改动")
    H.eq(3, #recB.events, "拒绝零事件")
    -- C. 净额检查不可绕过不足：持有 2 扣 5 加 3（净额 0"可通过"）→ insufficient_stock
    assert_blocked(r:apply({
        effects = { remove_items = { herb = 5 }, grant_items = { herb = 3 } },
    }), "insufficient_stock", "净额为正不可绕过扣减不足")
    H.eq(2, inventory:count("herb"), "净额反例零改动")
    H.eq(3, #recB.events, "净额反例零事件")
end)

------------------------------------------------------------------
-- ④ 提交段内部异常回滚（经 rules.apply，桩注入两形态）：快照回滚无半态、零通知、
--    原始错误值冒泡、门闩复位
------------------------------------------------------------------

H.test("提交段内部异常回滚（经 rules 层）：桩注入抛错/blocked 两形态均快照回滚无半态、零通知、门闩复位",
function()
    -- A. 提交段被调抛错（remove 已扣、charge 已扣后 add 抛错）→ 原值冒泡 + 快照回滚
    local recA = recorder()
    local boom = stub_session("consump-rollback-error", {
        balances = { coin = 20 },
        declared = { ore = { name = "Ore" }, part = { name = "Part" } },
        initial = { ore = 3 },
        defect = { add_error = true },
    }, { recA.fn })
    local boom_rules = boom:capability("rules")
    local ok, err = pcall(boom_rules.apply, boom_rules, {
        effects = { charge = { coin = 5 }, remove_items = { ore = 2 },
            grant_items = { part = 1 } },
    })
    H.falsy(ok, "提交段被调抛错使 rules:apply 中止")
    H.eq("string", type(err), "异常原值应为原始字符串（rules 不吞不转译）")
    H.truthy(string.find(err, "consume-integ-boom-add", 1, true) ~= nil, "异常原值保留桩消息")
    H.eq(20, boom:capability("wallet"):balance("coin"), "快照回滚：已扣款项还原")
    H.eq(3, boom:capability("inventory"):count("ore"), "快照回滚：已扣物品还原")
    H.eq(0, boom:capability("inventory"):count("part"), "回滚后产物为零")
    H.eq(0, #recA.events, "缓冲事件丢弃零通知")
    -- 门闩复位：直接变更与再次 apply 即时可用
    H.truthy(boom:capability("wallet"):grant("coin", 1).success, "异常后直接变更即时可用")
    H.truthy(boom:capability("rules"):apply({ effects = { remove_items = { ore = 1 } } }).success,
        "异常后再次 apply 即时可用")
    H.eq(2, boom:capability("inventory"):count("ore"), "ore 3-1")
    H.eq(2, #recA.events, "复位后事件恢复送达（直接 grant 1 + remove 1）")

    -- B. 提交段被调返回 blocked（底座缺陷）→ invalid_argument + 快照回滚
    local recB = recorder()
    local stuck = stub_session("consump-rollback-blocked", {
        balances = { coin = 20 },
        declared = { ore = { name = "Ore" }, part = { name = "Part" } },
        initial = { ore = 3 },
        defect = { add = "stack_limit" },
    }, { recB.fn })
    H.expect_error_code("invalid_argument", function()
        stuck:capability("rules"):apply({
            effects = { charge = { coin = 5 }, remove_items = { ore = 2 },
                grant_items = { part = 1 } },
        })
    end)
    H.eq(20, stuck:capability("wallet"):balance("coin"), "快照回滚：余额还原")
    H.eq(3, stuck:capability("inventory"):count("ore"), "快照回滚：库存还原")
    H.eq(0, #recB.events, "缓冲事件丢弃零通知")
    H.truthy(stuck:capability("rules"):apply({ effects = { remove_items = { ore = 1 } } }).success,
        "异常后再次 apply 即时可用（门闩复位）")
    H.eq(2, stuck:capability("inventory"):count("ore"), "ore 3-1")
end)

------------------------------------------------------------------
-- ⑤ 通知首回调见完整交易新态：charge/grant_currencies/remove_items/grant_items
--    四组全部在首个通知回调可见（提交段先全部完成、通知段才统一送达）
------------------------------------------------------------------

H.test("通知首回调见完整交易新态：首个回调内四组效果（余额/发币/扣物/产物）全部可见", function()
    local game = new_session("consump-first-notify", { coin = 10, gem = 2 },
        { ore = { name = "Ore" }, part = { name = "Part" } },
        { ore = 4 }, {})
    local seen = {}
    game:on_event(function()
        if seen.snapshot == nil then
            seen.snapshot = {
                coin = game:capability("wallet"):balance("coin"),
                gem = game:capability("wallet"):balance("gem"),
                ore = game:capability("inventory"):count("ore"),
                part = game:capability("inventory"):count("part"),
            }
        end
    end)
    local made = game:capability("rules"):apply({
        effects = { charge = { coin = 2 }, grant_currencies = { gem = 5 },
            remove_items = { ore = 2 }, grant_items = { part = 1 } },
    })
    H.truthy(type(made) == "table" and made.success == true, "四组交易应 executed")
    assert_eq_table({ coin = 8, gem = 7, ore = 2, part = 1 }, seen.snapshot,
        "首个通知回调已见完整交易新态（全部余额与库存均已提交）")
end)

------------------------------------------------------------------
-- ⑥ 通知异常完整提交：四组全部保留（不回滚已提交状态）、存读=已提交态、门闩复位、
--    恢复后继续消耗
------------------------------------------------------------------

H.test("通知异常完整提交：四组全部保留、原值冒泡、通知流中止、存读=已提交态、恢复后继续",
function()
    local rec = recorder()
    local game = new_session("consump-notify-err", { coin = 10 },
        { ore = { name = "Ore" }, part = { name = "Part" } },
        { ore = 4 }, {})
    local thrown = false
    game:on_event(function()
        if not thrown then
            thrown = true
            error("consume-integ-notify-boom") -- 原始字符串异常
        end
    end)
    game:on_event(rec.fn)
    local rules = game:capability("rules")
    local ok, err = pcall(rules.apply, rules, {
        effects = { charge = { coin = 3 }, grant_currencies = { coin = 4 },
            remove_items = { ore = 2 }, grant_items = { part = 1 } },
    })
    H.falsy(ok, "通知监听器异常使 rules:apply 中止")
    H.eq("string", type(err), "异常原值应为原始字符串（非任何 result 形状）")
    H.truthy(string.find(err, "consume-integ-notify-boom", 1, true) ~= nil, "异常原值保留")
    -- 通知异常不回滚：四组全部完整已提交
    H.eq(11, game:capability("wallet"):balance("coin"), "扣款+发币已完整提交（10-3+4）")
    H.eq(2, game:capability("inventory"):count("ore"), "扣物已完整提交")
    H.eq(1, game:capability("inventory"):count("part"), "产物已完整提交")
    H.eq(0, #rec.events, "通知流首异常中止：缓冲事件不再送达")
    -- 门闩复位：直接变更即时可用、事件恢复送达
    H.truthy(game:capability("wallet"):grant("coin", 1).success, "异常后门闩复位")
    H.eq(12, game:capability("wallet"):balance("coin"), "直接变更生效 11+1")
    H.eq(1, #rec.events, "异常后事件恢复送达")
    -- 异常后存档 = 已提交态；restore 后继续消耗（remove_items 跨存读可用）
    local record = game:save()
    local g2 = restore_session(record, { coin = 999 },
        { ore = { name = "Ore" }, part = { name = "Part" } })
    H.eq(12, g2:capability("wallet"):balance("coin"), "存读=已提交态（余额，以档为准）")
    H.eq(2, g2:capability("inventory"):count("ore"), "存读=已提交态（原料）")
    H.eq(1, g2:capability("inventory"):count("part"), "存读=已提交态（产物）")
    H.truthy(g2:capability("rules"):apply({
        effects = { remove_items = { part = 1 }, grant_currencies = { coin = 1 } },
    }).success, "恢复会话内继续 apply 正常（异常不遗留跨会话卡死）")
    H.eq(13, g2:capability("wallet"):balance("coin"), "恢复后继续 12+1")
    H.eq(0, g2:capability("inventory"):count("part"), "恢复后产物售出归零")
end)

------------------------------------------------------------------
-- ⑦ 重入与会话隔离：通知回调内本会话 run/直接变更 → transact_reentry；只读查询与
--    preview 不受限且见完整新态；跨会话 B 事务（含 remove_items）不误拦、互不串扰
------------------------------------------------------------------

H.test("重入与会话隔离：通知回调内本会话变更/嵌套 run 拒绝、只读可见全态；跨会话事务不误拦",
function()
    -- 会话 B（先建）：独立状态与监听器
    local recB = recorder()
    local gameB = new_session("consump-iso-b", { coin = 0 },
        { bolt = { name = "Bolt" } }, { bolt = 2 }, { recB.fn })
    -- 会话 A：通知回调内做重入观测
    local gameA = new_session("consump-iso-a", { coin = 10 },
        { ore = { name = "Ore" }, part = { name = "Part" } },
        { ore = 4 }, {})
    local rA = gameA:capability("rules")
    local walletA = gameA:capability("wallet")
    local inventoryA = gameA:capability("inventory")
    local seen = { reentry = {}, read = nil, check_ok = nil, pv_ok = nil,
        b_ok = nil, b_coin = nil, b_bolt = nil }
    gameA:on_event(function()
        if seen.done then
            return
        end
        seen.done = true
        -- 本会话嵌套 run（经 rules 层）
        local ok1, e1 = pcall(rA.apply, rA, { effects = { charge = { coin = 1 } } })
        seen.reentry[#seen.reentry + 1] = (not ok1) and type(e1) == "table"
            and e1.code or tostring(e1)
        -- 本会话直接变更（grant/spend/add/remove 全入口）
        local ok2, e2 = pcall(walletA.grant, walletA, "coin", 1)
        seen.reentry[#seen.reentry + 1] = (not ok2) and type(e2) == "table"
            and e2.code or tostring(e2)
        local ok3, e3 = pcall(inventoryA.add, inventoryA, "part", 1)
        seen.reentry[#seen.reentry + 1] = (not ok3) and type(e3) == "table"
            and e3.code or tostring(e3)
        local ok4, e4 = pcall(inventoryA.remove, inventoryA, "ore", 1)
        seen.reentry[#seen.reentry + 1] = (not ok4) and type(e4) == "table"
            and e4.code or tostring(e4)
        -- 只读查询与 preview 不受限且见完整新态
        seen.read = {
            coin = walletA:balance("coin"),
            ore = inventoryA:count("ore"),
            part = inventoryA:count("part"),
        }
        seen.check_ok = rA:check({ min_items = { ore = 1 } })
        local pv = rA:preview({ effects = { charge = { coin = 1 } } })
        seen.pv_ok = type(pv) == "table" and pv.success == true and pv.outcome == "feasible"
        -- 跨会话 B：A 通知段内 B 事务（含 remove_items）不误拦、B 事件即时送达
        local resB = gameB:capability("rules"):apply({
            effects = { remove_items = { bolt = 2 }, grant_currencies = { coin = 5 } },
        })
        seen.b_ok = type(resB) == "table" and resB.success == true
        seen.b_coin = gameB:capability("wallet"):balance("coin")
        seen.b_bolt = gameB:capability("inventory"):count("bolt")
    end)
    local made = rA:apply({
        effects = { charge = { coin = 2 }, remove_items = { ore = 1 },
            grant_items = { part = 1 } },
    })
    H.truthy(type(made) == "table" and made.success == true, "外层事务应正常完成")
    assert_eq_table({ "transact_reentry", "transact_reentry", "transact_reentry",
        "transact_reentry" }, seen.reentry,
        "通知回调内 run/直接变更四入口一律 transact_reentry（非 blocked）")
    assert_eq_table({ coin = 8, ore = 3, part = 1 }, seen.read,
        "通知回调内只读查询见完整交易新态")
    H.truthy(seen.check_ok, "通知回调内 check 不受限")
    H.truthy(seen.pv_ok, "通知回调内 preview 不受限")
    H.truthy(seen.b_ok, "A 通知段内 B 事务（含 remove_items）不误拦")
    H.eq(5, seen.b_coin, "B 状态独立变化（币）")
    H.eq(0, seen.b_bolt, "B 状态独立变化（物）")
    H.eq(2, #recB.events, "B 事件在 A 通知段内即时送达（B 无窗口）")
    -- 外层事务收尾：A 状态已提交、与 B 互不串扰；门闩复位后直接变更可用
    assert_eq_table({ charged = { coin = 2 }, removed_items = { ore = 1 },
        granted_items = { part = 1 } }, made.applied, "A applied 条件字段")
    H.eq(8, walletA:balance("coin"), "A 提交后余额（与 B 的 5 互不串扰）")
    H.truthy(walletA:grant("coin", 1).success, "A 通知结束后直接变更即时可用（门闩复位）")
    H.eq(9, walletA:balance("coin"), "A 直接变更生效")
end)

------------------------------------------------------------------
-- ⑧ 负向条件四象限（经 rules 层集成）：已声明缺少通过 / 有物品拒绝零副作用 /
--    未知 fail unknown_item 不误放 / 复合条件失败零副作用（条件门先于 effects 形状、
--    矛盾组合恒 false）
------------------------------------------------------------------

H.test("负向条件四象限：已声明缺少通过、有物品拒绝零副作用、未知不误放、复合条件失败零副作用",
function()
    local rec = recorder()
    local game = new_session("consump-negcond", { coin = 10 },
        { ore = { name = "Ore" }, seal = { name = "Seal" }, part = { name = "Part" } },
        { ore = 1 }, { rec.fn })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")

    -- 象限一：已声明且缺少（seal 已声明、持有 0）→ 通过，规则执行
    local v1 = r:check({ not_have_items = { seal = true } })
    H.eq("boolean", type(v1), "负向条件返回严格 boolean")
    H.truthy(v1, "已声明且持有 0 → true（0 个为不持有）")
    local made = r:apply({
        conditions = { not_have_items = { seal = true } },
        effects = { remove_items = { ore = 1 }, grant_items = { part = 1 },
            grant_currencies = { coin = 2 } },
    })
    H.truthy(type(made) == "table" and made.success == true, "负向门通过 → executed")
    assert_eq_table({ removed_items = { ore = 1 }, granted_items = { part = 1 },
        granted_currencies = { coin = 2 } }, made.applied, "applied 条件字段")

    -- 象限二：有物品（part 已持有）→ 拒绝，零状态零事件、效果不执行
    local v2 = r:check({ not_have_items = { part = true } })
    H.eq("boolean", type(v2), "有物品查询类型严格 boolean")
    H.falsy(v2, "已持有 part → false")
    local refused = r:apply({
        conditions = { not_have_items = { part = true } },
        effects = { grant_currencies = { coin = 1 } },
    })
    assert_blocked(refused, "condition_failed", "有物品拒绝")
    H.truthy(string.find(refused.message, "part", 1, true) ~= nil,
        "拒绝消息含首个未满足条件键 part")
    H.eq(12, wallet:balance("coin"), "拒绝零状态（余额不变）")
    H.eq(1, inventory:count("part"), "拒绝零状态（产物不变）")
    H.eq(4, #rec.events, "拒绝零事件（仅象限一 4 事件）")

    -- 象限三：未知定义不误放（绝不静默满足负向门、绝不误当缺少）→ fail unknown_item
    H.expect_error_code("unknown_item", function()
        return r:check({ not_have_items = { ghost = true } })
    end)
    H.expect_error_code("unknown_item", function()
        return r:preview({
            conditions = { not_have_items = { ghost = true } },
            effects = { grant_currencies = { coin = 1 } },
        })
    end)
    H.expect_error_code("unknown_item", function()
        return r:apply({
            conditions = { not_have_items = { ghost = true } },
            effects = { grant_currencies = { coin = 1 } },
        })
    end)
    H.eq(12, wallet:balance("coin"), "未知不误放：零状态")
    H.eq(4, #rec.events, "未知不误放：零事件")

    -- 象限四：复合条件失败零副作用（前两组过、第三组失败 → 整规则不执行）；
    -- 条件门先于 effects 形状校验（failing 条件 + 空 effects → condition_failed 而非
    -- invalid_argument）；矛盾组合恒 false
    local composite = {
        min_items = { part = 1 },
        not_have_items = { seal = true },
        min_balances = { coin = 999 },
    }
    local refused2 = r:apply({ conditions = composite,
        effects = { grant_currencies = { coin = 1 } } })
    assert_blocked(refused2, "condition_failed", "复合条件第三组失败 → 整规则拒绝")
    H.truthy(string.find(refused2.message, "coin", 1, true) ~= nil,
        "消息含首个未满足条件键 coin")
    assert_blocked(r:apply({ conditions = composite, effects = {} }),
        "condition_failed", "条件门先于 effects 形状校验（非 invalid_argument）")
    H.falsy(r:check({ min_items = { part = 1 }, not_have_items = { part = true } }),
        "矛盾组合（同 id min_items+not_have_items）恒 false")
    H.eq(12, wallet:balance("coin"), "复合失败零状态")
    H.eq(1, inventory:count("part"), "复合失败零状态（物）")
    H.eq(4, #rec.events, "复合失败零事件")
end)

------------------------------------------------------------------
-- ⑨ 全程 legacy 十模块零加载（无RPG宿主收尾断言，覆盖本文件全部用例生命周期）
------------------------------------------------------------------

H.test("全程 legacy 十模块零加载：本文件全部用例后 package.loaded 无任何 legacy 模块", function()
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil,
            "package.loaded 不应含 legacy 模块 " .. name)
    end
    H.truthy(package.loaded["kernel.multi.game"] ~= nil, "multi 底座应已加载")
    H.truthy(package.loaded["kernel.multi.resources.transact"] ~= nil, "transact 模块应已加载")
    H.truthy(package.loaded["kernel.multi.resources.rules"] ~= nil, "rules 模块应已加载")
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；此处按文件差值打印分段计数）
------------------------------------------------------------------

io.write(string.format("TESTS-CONSUMPTION-INTEGRATION PASS %d FAIL %d\n",
    H.results.passed - PASSED0, H.results.failed - FAILED0))
