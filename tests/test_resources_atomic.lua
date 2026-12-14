-- tests/test_resources_atomic.lua -- 资源批原子提交专项验收（R3 修订 2026-11-22，本批新增）。
-- 依据：合同 .zcode/resources-contract.md（R3 修订）§3.5 原子提交/通知语义 + §2.3 数值
-- 范围。专项覆盖（本批 ask 清单）：
--   ① 首/中途监听器抛错时所有资源均已提交（无跨资源半提交窗口）；
--   ② 首个通知回调可见完整交易新态（余额+库存同步在观测点全部为新值）；
--   ③ 预检失败全分支零改动零成功事件；
--   ④ 提交段内部错误（桩注入 blocked / 抛错两类）快照回滚无半态、零通知、原值冒泡；
--   ⑤ 通知段重入守卫：直接 wallet/inventory 变更（grant/spend/add/remove）与嵌套
--      transact:run 一律 fail("transact_reentry")（不能只防 transact:run 而可从直接
--      API 破坏提交）；只读查询与 preview 不受限；
--   ⑥ 门闩按会话隔离：跨会话事务互不误拦；全部异常路径门闩复位（黑盒行为证明）；
--   ⑦ wallet 初始余额/恢复余额数值上限 [0, 2^53-1]（content_invalid / save_invalid）；
--   ⑧ 单独使用 wallet/inventory（无窗口）零行为变化（事件即时送达对照）。
-- 约定：遵守 tests/helpers.lua（H.test/H.eq/H.expect_error_code）；真实模块驱动为主，
-- 仅提交段缺陷注入用本文件内自建桩 def（符合合同 §3.3/§3.4 冻结签名，状态存
-- "wallet"/"inventory" 私有节、先落账后通知，对齐 test_resources_transact.lua 桩先例）；
-- 不 require 其他资源单测文件；package.path 前置与 run_tests.lua:12 同法，可独立运行。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local multi = require("kernel.multi.game")
local wallet_mod = require("kernel.multi.resources.wallet")
local inventory_mod = require("kernel.multi.resources.inventory")
local transact_mod = require("kernel.multi.resources.transact")

H.current_file = "tests/test_resources_atomic.lua"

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

-- 武装抛错监听器：armed 指定下次遇到该事件名时抛 throw_value（原值冒泡专测），
-- 触发一次即解除武装；正常事件记录进 events。
local function make_thrower()
    local events = {}
    local probe = { armed = nil, throw_value = nil }
    local function listener(event, payload)
        if probe.armed == event then
            probe.armed = nil
            error(probe.throw_value or "boom", 0)
        end
        events[#events + 1] = { event = event, payload = payload }
    end
    return events, listener, probe
end

-- 完整态观测器：首个指定事件回调内读全部资源状态（证明"首个通知回调就能见完整
-- 交易新态"——若事件在提交段中途送达，此处将读到半态）。
local function make_observer(event_name, game_ref)
    local seen = nil
    local function listener(event, _payload)
        if event == event_name and seen == nil then
            local g = game_ref.ref
            seen = {
                wallet = g:capability("wallet"):balances_view(),
                items = g:capability("inventory"):items_view(),
            }
        end
    end
    return listener, function() return seen end
end

------------------------------------------------------------------
-- 真实模块组合会话（wallet+inventory+transact，content 零专名通用词）
------------------------------------------------------------------

local COMBINED_CONTENT = {
    wallet = { currencies = { copper = 100, beads = 0 } },
    inventory = {
        items = {
            gear = { name = "Gear", stack_limit = 5 },
            herb = { name = "Herb" }, -- 缺省无上限
        },
    },
}

local function combined(game_id, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        content = COMBINED_CONTENT,
        listeners = listeners or {},
    }
end

------------------------------------------------------------------
-- 桩 def（仅提交段缺陷注入用；状态存 "wallet"/"inventory" 私有节、先落账后通知，
-- 对齐 test_resources_transact.lua 桩先例；经 session_state.publish 发事件——
-- 事务窗口内由 txn_gate 缓冲）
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
                b[name] = (b[name] or 0) + amount
                session_state.publish(ctx.state, "wallet_changed",
                    { currency = name, delta = amount, balance = b[name] })
                return { success = true, outcome = "granted" }
            end
            function handle:spend(name, amount)
                if opts.defect and opts.defect.spend then
                    return { success = false, outcome = "blocked", code = opts.defect.spend,
                        message = "注入缺陷（spend）", lines = { "注入缺陷（spend）" } }
                end
                local b = balances()
                b[name] = (b[name] or 0) - amount
                session_state.publish(ctx.state, "wallet_changed",
                    { currency = name, delta = 0 - amount, balance = b[name] })
                return { success = true, outcome = "spent" }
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
            for id, cnt in pairs(opts.initial or {}) do
                section.entries[#section.entries + 1] = { id = id, count = cnt }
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
                    util.fail("unknown_item", "物品「" .. id .. "」未声明（桩）。")
                end
                return item.stack_limit
            end
            function handle:add(id, cnt)
                if opts.defect and opts.defect.add_error then
                    error("桩注入异常-add-boom", 0) -- 提交段中途抛错（非 blocked result）
                end
                if opts.defect and opts.defect.add then
                    return { success = false, outcome = "blocked", code = opts.defect.add,
                        message = "注入缺陷（add）", lines = { "注入缺陷（add）" } }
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
                    { item_id = id, name = sec.declared[id].name, count = cnt })
                return { success = true, outcome = "added" }
            end
            return handle
        end,
    }
end

local function stub_game(game_id, opts, listeners)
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
-- ① 原子成功：提交全部完成后通知；首个通知回调可见完整交易新态
------------------------------------------------------------------

H.test("原子成功：首通知回调见完整交易新态、事件序列=提交序、applied、门闩复位", function()
    local events, collector = nil, nil
    events, collector = {}, function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end
    local game_ref = { ref = nil }
    local observer, seen = make_observer("wallet_changed", game_ref)
    local game = combined("atomic-ok", { observer, collector })
    game_ref.ref = game
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    local res = tx:run{
        charge = { copper = 10 },
        grant_currencies = { beads = 3 },
        grant_items = { gear = 1 },
    }
    H.truthy(res.success == true, "run 应成功")
    assert_eq_table(
        { charged = { copper = 10 }, granted_currencies = { beads = 3 }, granted_items = { gear = 1 } },
        res.applied, "applied 形状冻结")
    -- 首个通知回调观测点：余额与库存全部已是交易后新值（事件不在提交段中途送达）
    assert_eq_table({ copper = 90, beads = 3 }, seen().wallet,
        "首通知回调见完整钱包新态（charge+grant_currencies 均已落账）")
    assert_eq_table({ { id = "gear", count = 1 } }, seen().items,
        "首通知回调见完整库存新态（grant_items 亦已落账）")
    -- 事件序列 = 提交调用顺序（缓冲统一送达不改序）
    assert_eq_table({
        { event = "wallet_changed", payload = { currency = "copper", delta = -10, balance = 90 } },
        { event = "wallet_changed", payload = { currency = "beads", delta = 3, balance = 3 } },
        { event = "inventory_changed", payload = {} },
        { event = "item_acquired", payload = { item_id = "gear", name = "Gear", count = 1 } },
    }, events, "事件序列与 payload 冻结（=提交序）")
    -- 门闩复位：随后直接变更正常（无 transact_reentry 误报）
    H.truthy(w:grant("beads", 2).success == true, "run 后门闩复位：直接 grant 正常")
    H.eq(5, w:balance("beads"))
    game:shutdown()
end)

------------------------------------------------------------------
-- ② 首监听器抛错：全部资源已提交、原值冒泡、其后缓冲事件不再送达、门闩复位
------------------------------------------------------------------

H.test("首监听器抛错：全部资源已提交保留、原值冒泡、其后缓冲事件不再送达、门闩复位", function()
    local events, listener, probe = make_thrower()
    local game = combined("atomic-first-throw", { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    probe.armed = "wallet_changed"
    probe.throw_value = "atomic-first-boom"
    local ok, err = pcall(tx.run, tx, {
        charge = { copper = 10 },
        grant_currencies = { beads = 3 },
        grant_items = { gear = 1 },
    })
    H.truthy(not ok, "通知段首监听器抛错应使 run 抛出")
    H.truthy(type(err) == "string" and err == "atomic-first-boom",
        "异常携带原始值原样冒泡（非 blocked/invalid_argument 形状），实际: " .. dump(err))
    -- 所有资源均已提交且保持完整（不回滚；宿主外部副作用不承诺回滚）
    H.eq(90, w:balance("copper"), "charge 已提交保留")
    H.eq(3, w:balance("beads"), "grant_currencies 已提交保留")
    H.eq(1, inv:count("gear"), "grant_items 已提交保留（无扣款未发货窗口）")
    H.eq(0, #events, "首事件即异常（未及记录）：其后缓冲事件不再送达")
    -- 门闩复位（黑盒行为证明）：直接变更与再次 run 均正常
    H.truthy(inv:add("herb", 1).success == true, "异常路径门闩复位：直接 add 正常")
    H.truthy(tx:run{ charge = { copper = 1 } }.success == true, "异常路径门闩复位：run 正常")
    H.eq(89, w:balance("copper"))
    game:shutdown()
end)

------------------------------------------------------------------
-- ③ 通知流中段监听器抛错：全部提交保留、表错误原值冒泡非 blocked 形状
------------------------------------------------------------------

H.test("通知流中段监听器抛错：全部提交保留、表错误原值冒泡（禁止误报 blocked）", function()
    local events, listener, probe = make_thrower()
    local game = combined("atomic-mid-throw", { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    probe.armed = "item_acquired" -- 通知流中段（第 4 个缓冲事件）
    probe.throw_value = { code = "atomic-mid-boom", message = "宿主监听器违约" }
    local ok, err = pcall(tx.run, tx, {
        charge = { copper = 10 },
        grant_currencies = { beads = 3 },
        grant_items = { gear = 2 },
    })
    H.truthy(not ok, "中段监听器抛错应使 run 抛出")
    H.truthy(type(err) == "table" and err.code == "atomic-mid-boom",
        "表错误原值冒泡，实际: " .. dump(err))
    H.falsy(type(err) == "table" and err.outcome == "blocked",
        "不得转译为 blocked result 形状（禁止误报 blocked）")
    -- 所有资源均已提交（中段异常不回滚任何已提交状态）
    H.eq(90, w:balance("copper"), "charge 已提交保留")
    H.eq(3, w:balance("beads"), "grant_currencies 已提交保留")
    H.eq(2, inv:count("gear"), "grant_items 已提交保留")
    H.eq(3, #events, "异常事件之前的缓冲事件已送达（wallet_changed×2+inventory_changed）")
    game:shutdown()
end)

------------------------------------------------------------------
-- ④ 通知段直接 API 重入守卫：变更/嵌套 run 一律拒绝；只读与 preview 不受限
------------------------------------------------------------------

H.test("通知段重入守卫：直接 grant/spend/add/remove/run 一律 transact_reentry、只读与 preview 可用", function()
    local probe = { results = {} }
    local tx_ref, w_ref, inv_ref = nil, nil, nil
    local function reentrant(_event, _payload)
        if probe.done then
            return
        end
        probe.done = true
        -- 直接变更（监听器违约场景）：门闩在入口拒绝（非 blocked result、编程错误）
        local function attempt(key, fn)
            local ok, err = pcall(fn)
            probe.results[key] = { ok = ok, err = err }
        end
        attempt("grant", function() return w_ref:grant("beads", 1) end)
        attempt("spend", function() return w_ref:spend("copper", 1) end)
        attempt("add", function() return inv_ref:add("gear", 1) end)
        attempt("remove", function() return inv_ref:remove("herb", 1) end)
        attempt("run", function() return tx_ref:run{ charge = { copper = 1 } } end)
        -- 只读查询与 preview 不受限（通知回调内可见完整新态）
        probe.results.balance = w_ref:balance("copper")
        probe.results.count = inv_ref:count("gear")
        probe.results.view_ok = type(w_ref:balances_view()) == "table"
            and type(inv_ref:items_view()) == "table"
        local pok, pres = pcall(tx_ref.preview, tx_ref, { charge = { copper = 1 } })
        probe.results.preview_ok = pok and type(pres) == "table" and pres.success == true
    end
    local game = combined("atomic-reentry", { reentrant })
    local tx = game:capability("transact")
    tx_ref = tx
    local w, inv = game:capability("wallet"), game:capability("inventory")
    w_ref, inv_ref = w, inv

    local res = tx:run{ charge = { copper = 10 }, grant_items = { gear = 1 } }
    H.truthy(res.success == true, "外层事务应正常完成（重入被拦不破坏外层）")
    for _, key in ipairs({ "grant", "spend", "add", "remove", "run" }) do
        local attempt = probe.results[key]
        H.truthy(attempt and not attempt.ok,
            "通知段直接重入 " .. key .. " 应被拒绝（不能从直接 API 破坏提交）")
        H.truthy(type(attempt.err) == "table" and attempt.err.code == "transact_reentry",
            "重入错误码冻结 transact_reentry（" .. key .. "），实际: " .. dump(attempt.err))
        H.falsy(type(attempt.err) == "table" and attempt.err.outcome == "blocked",
            "重入拒绝是编程错误 fail（" .. key .. "），不得误报 blocked result")
    end
    H.eq(90, probe.results.balance, "通知回调内查询见完整新态（charge 已落账）")
    H.eq(1, probe.results.count, "通知回调内查询见完整新态（grant_items 已落账）")
    H.truthy(probe.results.view_ok == true, "视图查询不受限")
    H.truthy(probe.results.preview_ok == true, "preview 重入不受限（§3.5）")
    -- 无重复提交：内层尝试零提交，状态只反映外层事务
    H.eq(90, w:balance("copper"), "直接重入零提交")
    H.eq(1, inv:count("gear"), "外层 grant_items 只执行一次")
    game:shutdown()
end)

H.test("通知段重入（不 pcall）：transact_reentry 原样冒泡使外层中止、状态完整提交、门闩复位", function()
    local probe = { thrown = false }
    local w_ref = nil
    local game = combined("atomic-reentry-raw", { function(_event, _payload)
        if not probe.thrown then
            probe.thrown = true
            w_ref:grant("beads", 1) -- 不 pcall：门闩错误原样穿透监听器
        end
    end })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")
    w_ref = w

    local ok, err = pcall(tx.run, tx, { charge = { copper = 10 }, grant_items = { gear = 1 } })
    H.truthy(not ok, "直接变更重入错误应使外层 run 异常冒泡")
    H.truthy(type(err) == "table" and err.code == "transact_reentry",
        "外层冒泡错误为 transact_reentry（非转译码），实际: " .. dump(err))
    -- 状态完整已提交（通知段重入中断不产生半态）
    H.eq(90, w:balance("copper"), "charge 已提交保留")
    H.eq(1, inv:count("gear"), "grant_items 已提交保留")
    -- 门闩复位：直接变更与再次 run 正常
    H.truthy(w:grant("beads", 1).success == true, "异常路径门闩复位：直接 grant 正常")
    H.truthy(tx:run{ grant_currencies = { beads = 1 } }.success == true,
        "异常路径门闩复位：run 正常")
    game:shutdown()
end)

------------------------------------------------------------------
-- ⑤ 门闩按会话隔离：跨会话事务互不误拦；事件按各自会话即时送达
------------------------------------------------------------------

H.test("跨会话隔离：A 通知段内跑 B 事务不误拦、B 状态与事件正常、两会话互不串扰", function()
    local ev_b = {}
    local game_b = combined("atomic-x-b", { function(event, payload)
        ev_b[#ev_b + 1] = { event = event, payload = payload }
    end })
    local probe = { b_result = nil, fired = false }
    local tx_b = game_b:capability("transact")
    local game_a = combined("atomic-x-a", { function(event, _payload)
        if event == "wallet_changed" and not probe.fired then
            probe.fired = true
            probe.b_result = tx_b:run{ charge = { copper = 5 }, grant_items = { gear = 1 } }
        end
    end })
    local tx_a = game_a:capability("transact")
    local w_a, inv_a = game_a:capability("wallet"), game_a:capability("inventory")
    local w_b, inv_b = game_b:capability("wallet"), game_b:capability("inventory")

    local res_a = tx_a:run{ charge = { copper = 10 }, grant_items = { gear = 1 } }
    H.truthy(res_a.success == true, "A 事务正常完成")
    H.truthy(type(probe.b_result) == "table" and probe.b_result.success == true,
        "A 通知段内嵌 B 事务不被误拦（门闩按会话隔离）")
    -- B 状态独立变化、B 事件即时送达（B 无窗口，不经缓冲等待）
    H.eq(95, w_b:balance("copper"), "B charge 正常落账")
    H.eq(1, inv_b:count("gear"), "B grant_items 正常落账")
    H.truthy(#ev_b >= 3, "B 事件在 A 窗口在途期间即时送达（per-session 缓冲）")
    H.eq("wallet_changed", ev_b[1].event, "B 首事件类型")
    -- A 状态只反映 A 事务（两会话互不串扰）
    H.eq(90, w_a:balance("copper"), "A charge 正常落账")
    H.eq(1, inv_a:count("gear"), "A grant_items 正常落账")
    game_a:shutdown()
    game_b:shutdown()
end)

------------------------------------------------------------------
-- ⑥ 预检失败全分支：零改动零成功事件；门闩未卡死（随后直接变更可用）
------------------------------------------------------------------

H.test("预检失败全分支：零改动零事件、门闩未卡死（随后直接变更与 run 可用）", function()
    local events = {}
    local listener = function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end
    local game = combined("atomic-precheck", { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    assert_blocked(tx:run{ charge = { copper = 101 } }, "insufficient_wallet", "余额不足")
    assert_blocked(tx:run{ charge = { ghost = 1 } }, "unknown_currency", "未声明币种")
    assert_blocked(tx:run{ grant_currencies = { copper = MAX_SAFE } }, "wallet_overflow",
        "发币溢出（100+MAX_SAFE>上限）")
    assert_blocked(tx:run{ grant_items = { ghost = 1 } }, "unknown_item", "未声明物品")
    assert_blocked(tx:run{ charge = { copper = 10 }, grant_items = { gear = 6 } }, "stack_limit",
        "合并堆叠超上限（0+6>5，先 charge 后组复核）")
    H.eq(100, w:balance("copper"), "各分支拒绝后余额零变化")
    H.eq(0, inv:count("gear"), "各分支拒绝后库存零变化")
    H.eq(0, #events, "预检失败零成功事件")
    -- 门闩未卡死：随后直接变更即时可用（即时送达=无窗口残留）
    H.truthy(w:grant("beads", 1).success == true, "预检失败后门闩复位：直接 grant 正常")
    H.eq(1, #events, "直接 grant 事件即时送达（无窗口残留的缓冲态）")
    H.truthy(tx:run{ charge = { copper = 1 } }.success == true, "预检失败后 run 正常")
    game:shutdown()
end)

H.test("plan 形状非法：invalid_argument、零改动零事件（窗口在 begin 后中止不残留）", function()
    local events = {}
    local listener = function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end
    local game = combined("atomic-shape", { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    H.expect_error_code("invalid_argument", function()
        return tx:run{} -- 全空 plan
    end, "run 全空 plan 应 fail invalid_argument")
    H.expect_error_code("invalid_argument", function()
        return tx:run{ charge = { copper = 1 }, unknown_key = { x = 1 } }
    end, "run 未知键应 fail invalid_argument")
    H.eq(100, w:balance("copper"), "形状失败后余额零变化")
    H.eq(0, inv:count("gear"), "形状失败后库存零变化")
    H.eq(0, #events, "形状失败零事件")
    H.truthy(w:grant("beads", 1).success == true, "形状失败后门闩复位：直接 grant 正常")
    game:shutdown()
end)

------------------------------------------------------------------
-- ⑦ 提交段内部错误（桩注入）：快照回滚无半态、零通知、原值冒泡、门闩复位
------------------------------------------------------------------

H.test("提交段被调 blocked（桩注入）：快照回滚无半态、零通知、invalid_argument、门闩复位", function()
    local events = {}
    local listener = function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end
    local opts = {
        balances = { alpha = 100, beta = 20 },
        declared = { gear = { name = "Gear", stack_limit = 5 } },
        initial = { gear = 2 },
        defect = { grant = "wallet_overflow" }, -- 提交段第二组被调返回 blocked
    }
    local game = stub_game("atomic-commit-blocked", opts, { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    H.expect_error_code("invalid_argument", function()
        return tx:run{ charge = { alpha = 10 }, grant_currencies = { beta = 5 } }
    end, "提交段被调 blocked 应视为底座缺陷 fail invalid_argument")
    -- 快照回滚：钱包与库存均为事务前原状，无部分状态残留（§3.5 R3 修订）
    H.eq(100, w:balance("alpha"), "charge 已按快照撤销（无半态）")
    H.eq(20, w:balance("beta"), "grant_currencies 未发生（原状）")
    H.eq(2, inv:count("gear"), "库存原状")
    H.eq(0, #events, "缓冲事件随回滚丢弃：零通知（无宿主外部副作用需回滚）")
    -- 门闩复位：解除注入后下一 run 自原状正常
    opts.defect = nil
    local res = tx:run{ charge = { alpha = 5 } }
    H.truthy(res.success == true, "异常路径门闩复位，下一 run 正常")
    H.eq(95, w:balance("alpha"), "复位后 run 自回滚原状正常落账")
    H.eq(1, #events, "复位后 run 通知正常送达")
    game:shutdown()
end)

H.test("提交段被调抛错（桩注入）：原值冒泡、快照回滚无半态、零通知、门闩复位", function()
    local events = {}
    local listener = function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end
    local opts = {
        balances = { alpha = 100 },
        declared = { gear = { name = "Gear" } },
        initial = { gear = 2 },
        defect = { add_error = true }, -- 提交段末组被调抛原始 Lua 错误
    }
    local game = stub_game("atomic-commit-throw", opts, { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    local ok, err = pcall(tx.run, tx, { charge = { alpha = 10 }, grant_items = { gear = 1 } })
    H.truthy(not ok, "提交段被调抛错应使 run 抛出")
    H.truthy(err == "桩注入异常-add-boom",
        "原始错误值原样冒泡（不转译），实际: " .. dump(err))
    -- 快照回滚：无部分状态残留
    H.eq(100, w:balance("alpha"), "charge 已按快照撤销（无半态）")
    H.eq(2, inv:count("gear"), "库存原状（add 未生效）")
    H.eq(0, #events, "缓冲事件随回滚丢弃：零通知")
    -- 门闩复位：解除注入后下一 run 正常
    opts.defect = nil
    local res = tx:run{ charge = { alpha = 5 }, grant_items = { gear = 1 } }
    H.truthy(res.success == true, "异常路径门闩复位，下一 run 正常")
    H.eq(95, w:balance("alpha"))
    H.eq(3, inv:count("gear"))
    game:shutdown()
end)

------------------------------------------------------------------
-- ⑧ wallet 数值范围（§2.3 R3 修订明确）：初始/恢复余额均须 [0, 2^53-1]
------------------------------------------------------------------

H.test("wallet 初始余额上限：恰 MAX_SAFE 接受；越上限/超大值 → content_invalid（消息含范围）", function()
    -- 边界好值：恰达上限
    local game = multi.new_game{
        game_id = "atomic-cap-ok",
        capabilities = { wallet_mod.def() },
        content = { wallet = { currencies = { fat = MAX_SAFE } } },
    }
    H.eq(MAX_SAFE, game:capability("wallet"):balance("fat"), "恰 MAX_SAFE 初始余额接受")
    game:shutdown()
    -- 越上限：MAX_SAFE+1 与 2^60 均 content_invalid，消息含字段名、币名与范围
    for _, initial in ipairs({ MAX_SAFE + 1, 2^60 }) do
        local err = H.expect_error_code("content_invalid", function()
            return multi.new_game{
                game_id = "atomic-cap-bad",
                capabilities = { wallet_mod.def() },
                content = { wallet = { currencies = { fat = initial } } },
            }
        end, "初始余额 " .. tostring(initial) .. " 应 content_invalid")
        H.truthy(string.find(err.message, "currencies", 1, true) ~= nil
                and string.find(err.message, "fat", 1, true) ~= nil,
            "消息应含字段名与币名：" .. err.message)
        H.truthy(string.find(err.message, "初始余额", 1, true) ~= nil,
            "消息应含数值范围描述（初始余额上限）：" .. err.message)
    end
end)

H.test("wallet 恢复余额上限：坏档 > MAX_SAFE → save_invalid（消息含范围）；恰 MAX_SAFE 好档恢复接受", function()
    local function rec(balances)
        return {
            format = "multi-game",
            version = 1,
            game_id = "atomic-cap-save",
            sections = { wallet = { version = 1, data = { balances = balances } } },
        }
    end
    -- 越上限坏档：底座逐条 save_invalid，消息含字段名、币名与范围
    for _, value in ipairs({ MAX_SAFE + 1, 2^60 }) do
        local err = H.expect_error_code("save_invalid", function()
            return multi.restore(rec({ copper = value }),
                { capabilities = { wallet_mod.def() }, game_id = "atomic-cap-save" })
        end, "恢复余额 " .. tostring(value) .. " 应 save_invalid")
        H.truthy(string.find(err.message, "balances", 1, true) ~= nil
                and string.find(err.message, "copper", 1, true) ~= nil,
            "消息应含字段名与币名：" .. err.message)
        H.truthy(string.find(err.message, "整数余额", 1, true) ~= nil,
            "消息应含数值范围描述（余额上限）：" .. err.message)
    end
    -- 边界好档：恰 MAX_SAFE 恢复接受，余额可查、可继续交易（花 1）
    local game = multi.restore(rec({ copper = MAX_SAFE }),
        { capabilities = { wallet_mod.def() }, game_id = "atomic-cap-save" })
    local w = game:capability("wallet")
    H.eq(MAX_SAFE, w:balance("copper"), "恰 MAX_SAFE 恢复余额接受")
    H.truthy(w:spend("copper", 1).success == true, "恢复态可继续交易")
    H.eq(MAX_SAFE - 1, w:balance("copper"))
    game:shutdown()
end)

------------------------------------------------------------------
-- ⑨ 单独使用零行为变化（对照）：无窗口时变更事件即时送达
------------------------------------------------------------------

H.test("单独使用零行为变化：wallet/inventory 直接变更事件即时送达（无窗口缓冲）", function()
    local events = {}
    local listener = function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end
    local game = combined("atomic-standalone", { listener })
    local w, inv = game:capability("wallet"), game:capability("inventory")
    H.truthy(w:grant("beads", 1).success == true, "wallet 单独 grant 可用")
    H.eq(1, #events, "无窗口时事件即时送达（不经缓冲）")
    H.eq("wallet_changed", events[1].event)
    H.truthy(inv:add("gear", 1).success == true, "inventory 单独 add 可用")
    H.eq(3, #events, "add 双事件即时送达")
    H.eq("inventory_changed", events[2].event)
    H.eq("item_acquired", events[3].event)
    game:shutdown()
end)

------------------------------------------------------------------
-- 收尾（独立运行时非零退出；接入 run_tests.lua 后由 runner 统一汇总）
------------------------------------------------------------------

io.write(string.format("TESTS-RES-ATOMIC PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
