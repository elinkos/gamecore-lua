-- tests/test_trade_load_guard.lua -- shop/chest 状态重载与 set_capacity 写入口事务窗口守卫专项
-- （trade-load-guard 批 2026-11-22；TRADE-LOAD-GUARD-HANDOFF.md）。真实装配 shop+chest+
-- 资源族 wallet/inventory/transact 实体（非桩，除 ⑧ 提交段缺陷注入外）；不接
-- run_tests.lua 单文件定向运行亦兼容公共入口（接线归集成者）；文件尾输出
-- TESTS-TRADE-LOAD-GUARD 汇总行（收尾协议同 test_shop_commit.lua）。
--
-- 缺陷背景（修复前，真实 API 实证）：txn_gate 重入门闩只覆盖 transact:run、
-- wallet/inventory 变更（grant/spend/add/remove 经 check_mutation）与 chest
-- deposit/withdraw（begin 重入）——shop:load_data、chest:load_data、chest:set_capacity
-- 三个直接写私节的入口无守卫。通知段栈内调用 shop:load_data 清-重填 purchases
-- → 购买限购计数整体清零，重买绕过 purchase_limit（本批缺陷核心）；chest:load_data
-- 同法清空箱内存量与容量；chest:set_capacity 直改容量破坏已提交转移的一致性。
--
-- 修复合同（本批 ask）：给 shop/chest 的状态重载及 set_capacity 等写入口加事务窗口
-- 守卫，复用 txn_gate.active 公开查询（不改底座或 txn_gate）；恢复期无窗口正常 load、
-- 单独调用保持合法；通知期危险写明确拒绝（transact_reentry）且不能清外层回执；
-- 跨会话正常（弱键窗口表按会话隔离）；异常门闩复位后守卫随之放行。
--
-- 用例组：
--   ① 静态守卫：shop.lua/chest.lua require 白名单恰 {kernel.util,
--      kernel.multi.session_state, kernel.multi.resources.txn_gate}（守卫零新增
--      require）；legacy 十键 nil；写入口真实调用 txn_gate.active；装配 smoke。
--   ② 缺陷回归核心（shop）：外层 buy 通知段内 shop:load_data → transact_reentry、
--      计数保留、外层完成后限购仍拦（重买 blocked）；合法存档载荷同刻同样拒绝；
--      守卫先于形状校验（坏 data 也 transact_reentry 而非 invalid_argument）。
--   ③ chest 写入口在外层事务通知段拒绝 + 不清外层回执：set_capacity/load_data
--      transact_reentry、箱态不动；(a) 监听器吞错外层完整完成回执 notified=true；
--      (b) 监听器原值重抛外层中止回执保持 committed=true/notified=false、窗口复位。
--   ④ chest 自身窗口（deposit 通知段）：set_capacity/load_data/嵌套 deposit 全部
--      transact_reentry、deposit 已提交态完整（stored/capacity 不变）、坏形状参数同样
--      被守卫拦（先于形状）、deposit 后回执 nil（begin 进入即清的已披露边界不变）。
--   ⑤ 恢复期无窗口正常 load + 单独调用合法：save→multi.restore 走真实 load_data 回填
--      purchased/capacity/entries 成功；无窗口 dot/colon 单独调用合法；直接误用
--      （缺 data）仍 invalid_argument（误用面不变）。
--   ⑥ 跨会话：A 通知段内调 B 会话 load_data/set_capacity 成功（不误拦）；反向
--      shopB:load_data(stateA) → transact_reentry（守卫跟随被写会话而非 handle 归属）；
--      A 态分毫不动。
--   ⑦ 异常门闩复位：通知段守卫拒绝被监听器原值重抛 → 外层中止 → active=false 后
--      shop:load_data/chest:set_capacity/chest:load_data 全部恢复可用、后续 buy 正常
--      （无卡死窗口）。
--   ⑧ 提交段拒绝（桩注入，test_shop_commit.lua ⑥ 先例）：stub wallet:spend/
--      inventory:add 钩子在提交段栈内调用守卫写入口 → transact_reentry 冒泡、计数
--      还原、资源按快照回滚、receipt committed=false、窗口复位——钉住「提交段也拒绝」
--      （txn_gate.active 覆盖提交段+通知段；check_mutation 只覆盖通知段，本批写入口
--      无任何合法提交段调用方，论证见 shop.lua/chest.lua load_data 处注释）。
--
-- 集成扩展（reentry-load-guard 批 2026-11-22，REENTRY-LOAD-GUARD-HANDOFF.md §3；
-- ask 授权"全部危险写入口守卫需专项覆盖"+本文件最小修复）：wallet/inventory
-- load_data 写入口按 TRADE-LOAD-GUARD-HANDOFF.md §3 处方补齐同款守卫后，并入本
-- 专项文件（run_tests.lua 只追加两专项，第三文件不可接线；①-⑧ 组零改动）：
--   ⑨ wallet:load_data 通知段守卫（缺陷回归核心：清空载荷/2^60 注入/坏形状全拒，
--      守卫先于上限镜像）+ 无窗口上限镜像直接误用面（越上限/负值/空键/缺 balances
--      → invalid_argument 且节零改动）+ 恢复期 save→restore 正常回填。
--   ⑩ inventory:load_data 通知段守卫（缺陷回归核心：potion=100 整箱注入绕
--      stack_limit=5 被拒）+ 无窗口 stack_limit 交叉核验直接误用面（超限 →
--      invalid_argument 且节零改动、恰上限/无上限物品合法、形状非法仍走既有面）。
--   ⑪ wallet/inventory load_data 跨会话（不误拦/守卫跟随被写会话）+ 提交段拒绝
--      （桩注入真实 wallet/inventory load_data）+ 异常复位后入口恢复可用。

local H = require("tests.helpers")
local util = require("kernel.util")

------------------------------------------------------------------
-- 静态守卫工具（test_shop_commit.lua:49-86 同口径）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs({
        "kernel.multi.capability", "kernel.multi.game",
        "kernel.multi.save_sections", "kernel.multi.session_state",
        "kernel.multi.resources.wallet", "kernel.multi.resources.inventory",
        "kernel.multi.resources.transact", "kernel.multi.resources.txn_gate",
        "kernel.multi.resources.shop", "kernel.multi.resources.chest",
    }) do package.loaded[name] = nil end
end

local function read_source(rel_path)
    if type(READER) == "table" and type(READER.read) == "function" then
        return READER.read(rel_path)
    end
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    local root = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    local file = io.open(root .. "/" .. rel_path, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. root .. "/" .. rel_path)
    end
    local text = file:read("*a")
    file:close()
    return text
end

local function scan_requires(src, whitelist, where)
    for mod in src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then ok = true break end
        end
        if not ok then
            H.fail(where .. "：require 越界 " .. mod)
        end
    end
end

clear_cache()
local multi = require("kernel.multi.game")
local session_state = require("kernel.multi.session_state")
local inventory_cap = require("kernel.multi.resources.inventory")
local wallet_cap = require("kernel.multi.resources.wallet")
local transact_cap = require("kernel.multi.resources.transact")
local txn_gate = require("kernel.multi.resources.txn_gate")
local shop_cap = require("kernel.multi.resources.shop")
local chest_cap = require("kernel.multi.resources.chest")

------------------------------------------------------------------
-- 内容与装配助手（注册序：inventory、wallet → transact → shop/chest）
------------------------------------------------------------------

local CONTENT = {
    wallet = { currencies = { coin = 1000 } },
    inventory = { items = {
        potion = { name = "Potion", stack_limit = 5 },
        sword = { name = "Sword" },
    } },
    shop = { shops = { general = { products = {
        { item = "potion", price = { coin = 30 } },
        { item = "sword", price = { coin = 10 }, purchase_limit = 2 },
    } } } },
    chest = { capacity = 10 },
}

local SESSION_SEQ = 0
local function new_session(listeners, game_id)
    if game_id == nil then
        SESSION_SEQ = SESSION_SEQ + 1
        game_id = "tlg-" .. tostring(SESSION_SEQ)
    end
    return multi.new_game{
        game_id = game_id,
        capabilities = {
            inventory_cap.def(), wallet_cap.def(), transact_cap.def(),
            shop_cap.def(), chest_cap.def(),
        },
        content = CONTENT,
        listeners = listeners,
    }
end

------------------------------------------------------------------
-- 提交段缺陷桩（test_shop_commit.lua:140-236 先例；守卫钩子在提交段栈内调用
-- shop/chest 守卫写入口并原值重抛——不吞守卫拒绝；ctx.state 经 opts.state_box 捕获）
------------------------------------------------------------------

local function make_wallet_stub(opts)
    return {
        name = "wallet", version = 1, requires = {},
        setup = function(ctx)
            opts.state_box.state = ctx.state
            local section = session_state.section_data(ctx.state, "wallet")
            for key in pairs(section) do section[key] = nil end
            section.balances = {}
            for name, amount in pairs(opts.balances or {}) do
                section.balances[name] = amount
            end
            local function balances()
                return session_state.section_data(ctx.state, "wallet").balances
            end
            local handle = {}
            function handle:balance(name) return balances()[name] or 0 end
            function handle:balances_view() return util.deepcopy(balances()) end
            function handle:grant(name, amount)
                local b = balances()
                b[name] = (b[name] or 0) + amount
                session_state.publish(ctx.state, "wallet_changed",
                    { currency = name, delta = amount, balance = b[name] })
                return { success = true, outcome = "granted" }
            end
            function handle:spend(name, amount)
                if opts.defect and opts.defect.spend_hook then
                    opts.defect.spend_hook(ctx.state) -- 提交段栈内调守卫写入口
                end
                local b = balances()
                b[name] = b[name] - amount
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
            opts.state_box.state = ctx.state
            local section = session_state.section_data(ctx.state, "inventory")
            for key in pairs(section) do section[key] = nil end
            section.declared = {}
            for id, item in pairs(opts.declared or {}) do
                section.declared[id] = { name = item.name, stack_limit = item.stack_limit }
            end
            section.entries = {}
            local function find(id)
                local entries = session_state.section_data(ctx.state, "inventory").entries
                for _, entry in ipairs(entries) do
                    if entry.id == id then return entry end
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
                if opts.defect and opts.defect.add_hook then
                    opts.defect.add_hook(ctx.state) -- 提交段栈内调守卫写入口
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

local STUB_CONTENT = {
    wallet = { currencies = { coin = 100 } },
    inventory = { items = { gear = { name = "Gear" } } },
    shop = { shops = { forge = { products = {
        { item = "gear", price = { coin = 5 } },
    } } } },
    chest = { capacity = 10 },
}

-- expect_reentry(try, entry_name)：断言 {pcall 结果} 为守卫拒绝（transact_reentry 且
-- 消息指名入口），返回错误表。
local function expect_reentry(try, entry_name)
    H.falsy(try[1], entry_name .. " 应在事务窗口内被守卫拒绝")
    local err = try[2]
    H.truthy(type(err) == "table" and err.code == "transact_reentry",
        entry_name .. " → transact_reentry，实际 " .. tostring(err))
    H.truthy(type(err.message) == "string" and err.message:find(entry_name, 1, true) ~= nil,
        "错误消息应指名 " .. entry_name .. " 入口，实际 " .. tostring(err.message))
    return err
end

------------------------------------------------------------------
-- ① 静态守卫
------------------------------------------------------------------

H.test("① 静态守卫：shop/chest require 白名单恰三模块（守卫零新增 require）；legacy 十键 nil；写入口调用 txn_gate.active；装配 smoke", function()
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        H.falsy(package.loaded[name] ~= nil,
            "加载 shop/chest/资源族/game 后被禁 legacy 模块 " .. name .. " 不得出现")
    end
    local whitelist = { "kernel.util", "kernel.multi.session_state",
        "kernel.multi.resources.txn_gate" }
    scan_requires(read_source("kernel/multi/resources/shop.lua"), whitelist, "shop.lua")
    scan_requires(read_source("kernel/multi/resources/chest.lua"), whitelist, "chest.lua")
    -- 守卫面真实接线（非仅 require 在场）：两文件均在写入口调用 txn_gate.active。
    H.truthy(read_source("kernel/multi/resources/shop.lua"):find("txn_gate.active", 1, true)
        ~= nil, "shop.lua 写入口应调用 txn_gate.active")
    H.truthy(read_source("kernel/multi/resources/chest.lua"):find("txn_gate.active", 1, true)
        ~= nil, "chest.lua 写入口应调用 txn_gate.active")
    local game = new_session(nil)
    H.truthy(type(game:capability("shop"):offers("general")) == "table", "shop handle 在场")
    H.eq(10, game:capability("chest"):capacity(), "chest handle 在场")
end)

------------------------------------------------------------------
-- ② 缺陷回归核心：通知段 shop:load_data 明确拒绝、限购不可绕过
------------------------------------------------------------------

H.test("② 通知段 shop:load_data → transact_reentry、计数保留、外层完成后限购仍拦；合法存档载荷同拒；守卫先于形状", function()
    local game
    game = new_session({ function()
        if game.done_a or not txn_gate.active(game._state) then return end
        game.done_a = true
        -- 外层 buy 的首个通知回调（窗口在途，mode=notify）：先存一份合法存档载荷，
        -- 再逐一尝试三种重载（清空载荷/合法存档载荷/坏形状参数）——全部应被守卫拒绝。
        game.saved = game:save().sections.shop.data
        local sh = game:capability("shop")
        game.try_empty = { pcall(sh.load_data, sh, game._state, { purchases = {} }) }
        game.try_saved = { pcall(sh.load_data, sh, game._state, game.saved) }
        game.try_bad_shape = { pcall(sh.load_data, sh, game._state, "not-a-table") }
    end })
    local shop = game:capability("shop")
    local res = shop:buy("general", 2, 1) -- sword：限购 2
    H.truthy(res.success == true, "外层 buy 成功（监听器吞错不中止通知流）")
    -- 三种重载全部 transact_reentry（修复前 try_empty/try_saved 成功——缺陷实证）。
    expect_reentry(game.try_empty, "shop load_data")
    expect_reentry(game.try_saved, "shop load_data")
    expect_reentry(game.try_bad_shape, "shop load_data")
    -- 计数保留：外层提交的 purchased=1 未被清（修复前=0，重买即绕限购）。
    H.eq(1, shop:offers("general").products[2].purchased, "通知段守卫拦截后计数保留")
    local receipt = txn_gate.receipt(game._state)
    H.truthy(receipt ~= nil and receipt.committed == true and receipt.notified == true,
        "外层回执完整完成（守卫不清外层回执）")
    H.falsy(txn_gate.active(game._state), "外层窗口正常复位")
    -- 限购仍拦：重买 quantity=2（若计数被清则可过）→ purchase_limit blocked。
    local res_again = shop:buy("general", 2, 2)
    H.eq("purchase_limit", res_again.code, "守卫后重买仍被限购拦（绕过面闭合）")
    H.eq(1, shop:offers("general").products[2].purchased, "被拦重买计数不变")
end)

------------------------------------------------------------------
-- ③ chest 写入口在外层事务通知段拒绝 + 不清外层回执
------------------------------------------------------------------

H.test("③ 外层事务通知段内 chest:set_capacity/load_data → transact_reentry、箱态不动；(a) 吞错外层完成 (b) 重抛外层中止回执保持", function()
    -- (a) 监听器吞错：外层完整完成，守卫拒绝且箱态/回执不受影响。
    local game
    game = new_session({ function()
        if game.done_a or not txn_gate.active(game._state) then return end
        game.done_a = true
        local ch = game:capability("chest")
        game.cap_try = { pcall(ch.set_capacity, ch, 999) }
        game.load_try = { pcall(ch.load_data, ch, game._state,
            { capacity = 0, entries = {} }) }
    end })
    local chest = game:capability("chest")
    game:capability("inventory"):add("potion", 2)
    H.truthy(chest:deposit("potion", 2).success == true, "预置箱内存量 2")
    local res = game:capability("shop"):buy("general", 1, 1) -- 外层事务窗口
    H.truthy(res.success == true, "外层 buy 成功")
    expect_reentry(game.cap_try, "chest set_capacity")
    expect_reentry(game.load_try, "chest load_data")
    H.eq(10, chest:capacity(), "容量零改动（999 未写入；0 载荷未覆盖）")
    H.eq(2, chest:stored_count(), "箱内存量零改动（清箱载荷未生效）")
    local receipt = txn_gate.receipt(game._state)
    H.truthy(receipt ~= nil and receipt.committed == true and receipt.notified == true,
        "外层回执完整完成（危险写未清外层回执）")
    -- (b) 监听器捕获守卫拒绝后原值重抛：外层通知段中止 → 回执保持 committed/notified=false。
    local game2
    game2 = new_session({ function()
        if game2.done_a or not txn_gate.active(game2._state) then return end
        game2.done_a = true
        local ch = game2:capability("chest")
        game2.guard_ok, game2.guard_err =
            pcall(ch.set_capacity, ch, 0)
        error(game2.guard_err, 0) -- 原值重抛：守卫拒绝中止外层通知流
    end })
    local ok2, err2 = pcall(game2:capability("shop").buy, game2:capability("shop"),
        "general", 1, 1)
    H.falsy(ok2, "守卫拒绝重抛使外层 buy 冒泡失败")
    H.truthy(err2 == game2.guard_err, "冒泡异常=守卫拒绝原值（恒等）")
    expect_reentry({ false, game2.guard_err }, "chest set_capacity")
    H.falsy(txn_gate.active(game2._state), "窗口复位（异常路径由 txn_gate.notify 承担）")
    local receipt2 = txn_gate.receipt(game2._state)
    H.truthy(receipt2 ~= nil and receipt2.committed == true and receipt2.notified == false,
        "中止路径外层回执保持 committed=true/notified=false（守卫未清）")
    H.eq(970, game2:capability("wallet"):balance("coin"), "外层资源完整已提交")
    H.eq(10, game2:capability("chest"):capacity(), "容量零改动（0 未写入）")
end)

------------------------------------------------------------------
-- ④ chest 自身窗口（deposit 通知段）：三写入口全拒、已提交态完整
------------------------------------------------------------------

H.test("④ deposit 自身通知段内 set_capacity/load_data/嵌套 deposit 全部 transact_reentry、箱态完整、回执边界不变", function()
    local game
    game = new_session({ function()
        if game.done_a or not txn_gate.active(game._state) then return end
        game.done_a = true
        local ch = game:capability("chest")
        game.cap_try = { pcall(ch.set_capacity, ch, 999) }
        game.cap_bad = { pcall(ch.set_capacity, ch, -1) } -- 坏形状：守卫先于形状校验
        game.load_try = { pcall(ch.load_data, ch, game._state,
            { capacity = 0, entries = {} }) }
        game.dep_try = { pcall(ch.deposit, ch, "sword", 1) } -- 嵌套转移：begin 重入
    end })
    local chest = game:capability("chest")
    game:capability("inventory"):add("potion", 2)
    game:capability("inventory"):add("sword", 1) -- 嵌套 deposit 预检过 insufficient_stock、抵达 begin 重入
    local res = chest:deposit("potion", 2)
    H.truthy(res.success == true, "deposit 成功（监听器吞错不中止）")
    expect_reentry(game.cap_try, "chest set_capacity")
    expect_reentry(game.cap_bad, "chest set_capacity")
    expect_reentry(game.load_try, "chest load_data")
    -- 嵌套 deposit：txn_gate.begin 重入检查先于清回执（txn_gate.lua:114-126），
    -- 错误码同族 transact_reentry（消息为门闩通用文案，不指名入口——单独断言）。
    H.falsy(game.dep_try[1], "嵌套 deposit 应被 begin 重入拒绝")
    H.truthy(type(game.dep_try[2]) == "table"
        and game.dep_try[2].code == "transact_reentry",
        "嵌套 deposit → transact_reentry，实际 " .. tostring(game.dep_try[2]))
    H.eq(10, chest:capacity(), "容量零改动")
    H.eq(2, chest:stored_count(), "已提交存量完整")
    H.eq(0, game:capability("inventory"):count("potion"), "玩家侧已扣完整")
    H.truthy(txn_gate.receipt(game._state) == nil,
        "deposit 后回执 nil（begin 进入即清的已披露边界不变；守卫写入面零触碰）")
end)

------------------------------------------------------------------
-- ⑤ 恢复期无窗口正常 load + 单独调用合法
------------------------------------------------------------------

H.test("⑤ 恢复期无窗口正常 load（save→restore 真实回填）+ 无窗口单独调用合法 + 直接误用面不变", function()
    local game = new_session(nil)
    local shop = game:capability("shop")
    local chest = game:capability("chest")
    shop:buy("general", 2, 1) -- sword purchased=1
    game:capability("inventory"):add("potion", 2)
    chest:deposit("potion", 2)
    chest:set_capacity(12) -- 无窗口 set_capacity 合法
    H.eq(12, chest:capacity(), "无窗口 set_capacity 生效")
    local record = game:save()
    -- 真实恢复流程：save_sections.restore 经 load_data 回填（无窗口）——修复零影响。
    local restored = multi.restore(record, { capabilities = {
        inventory_cap.def(), wallet_cap.def(), transact_cap.def(),
        shop_cap.def(), chest_cap.def(),
    }, content = CONTENT })
    H.eq(1, restored:capability("shop"):offers("general").products[2].purchased,
        "restore 后 purchased 回填（恢复期 load_data 正常）")
    H.eq(12, restored:capability("chest"):capacity(), "restore 后容量回填")
    H.eq(2, restored:capability("chest"):stored_count(), "restore 后存量回填")
    -- 无窗口单独调用（dot/colon 两约定）保持合法。
    local solo = new_session(nil)
    local solo_shop = solo:capability("shop")
    local solo_chest = solo:capability("chest")
    solo_shop.load_data(solo._state, { purchases = { ["general|1|potion"] = 3 } })
    H.eq(3, solo_shop:offers("general").products[1].purchased, "dot 单独 load_data 合法")
    solo_shop:load_data(solo._state, { purchases = {} })
    H.eq(0, solo_shop:offers("general").products[1].purchased,
        "colon 单独 load_data 合法（清-重填语义）")
    solo_chest.load_data(solo._state, { capacity = 7, entries = {} })
    H.eq(7, solo_chest:capacity(), "chest dot 单独 load_data 合法")
    solo_chest:set_capacity(9)
    H.eq(9, solo_chest:capacity(), "chest colon 单独 set_capacity 合法")
    -- 直接误用面不变：缺 data 仍 invalid_argument（守卫只拦窗口冲突）。
    H.expect_error_code("invalid_argument", function()
        solo_shop.load_data(solo._state)
    end, "shop load_data 缺 data → invalid_argument（误用面不变）")
    H.expect_error_code("invalid_argument", function()
        solo_chest.load_data(solo._state)
    end, "chest load_data 缺 data → invalid_argument（误用面不变）")
end)

------------------------------------------------------------------
-- ⑥ 跨会话：不误拦无窗口会话；守卫跟随被写会话
------------------------------------------------------------------

H.test("⑥ 跨会话：A 通知段内调 B 会话 load_data/set_capacity 成功；shopB:load_data(stateA) 被拒（守卫跟随被写会话）；A 态分毫不动", function()
    local game_b = new_session(nil)
    local shop_b = game_b:capability("shop")
    local chest_b = game_b:capability("chest")
    local game_a
    game_a = new_session({ function()
        if game_a.done_a or not txn_gate.active(game_a._state) then return end
        game_a.done_a = true
        -- A 通知段内：B 无窗口 → 写 B 合法（弱键窗口表按会话隔离）。
        game_a.b_load_ok, game_a.b_load_err =
            pcall(shop_b.load_data, shop_b, game_b._state,
                { purchases = { ["general|1|potion"] = 4 } })
        game_a.b_cap_ok, game_a.b_cap_err = pcall(chest_b.set_capacity, chest_b, 6)
        -- 反向：B 的 handle 写 A 的会话（A 窗口在途）→ 守卫跟随被写会话拒绝。
        game_a.a_via_b_ok, game_a.a_via_b_err =
            pcall(shop_b.load_data, shop_b, game_a._state, { purchases = {} })
    end })
    local shop_a = game_a:capability("shop")
    local res = shop_a:buy("general", 1, 1)
    H.truthy(res.success == true, "A 会话 buy 成功")
    H.truthy(game_a.b_load_ok == true, "A 通知段内 B 会话 shop load_data 成功（不误拦），实际 "
        .. tostring(game_a.b_load_err))
    H.truthy(game_a.b_cap_ok == true, "A 通知段内 B 会话 chest set_capacity 成功（不误拦），实际 "
        .. tostring(game_a.b_cap_err))
    H.eq(4, shop_b:offers("general").products[1].purchased, "B 计数被合法写入 4")
    H.eq(6, chest_b:capacity(), "B 容量被合法写入 6")
    H.falsy(game_a.a_via_b_ok, "B handle 写 A 会话（窗口在途）被拒绝")
    expect_reentry({ false, game_a.a_via_b_err }, "shop load_data")
    H.eq(1, shop_a:offers("general").products[1].purchased, "A 计数分毫不动")
    local receipt_a = txn_gate.receipt(game_a._state)
    H.truthy(receipt_a ~= nil and receipt_a.notified == true, "A 回执分毫不动")
end)

------------------------------------------------------------------
-- ⑦ 异常门闩复位：中止后守卫随之放行、无卡死窗口
------------------------------------------------------------------

H.test("⑦ 异常门闩复位：守卫拒绝重抛中止外层后 active=false，三写入口全部恢复可用、后续 buy 正常", function()
    local game
    game = new_session({ function()
        if game.done_a or not txn_gate.active(game._state) then return end
        game.done_a = true
        local sh = game:capability("shop")
        game.guard_ok, game.guard_err =
            pcall(sh.load_data, sh, game._state, { purchases = {} })
        error(game.guard_err, 0) -- 守卫拒绝原值重抛：通知段中止
    end })
    local shop = game:capability("shop")
    local chest = game:capability("chest")
    local ok, err = pcall(shop.buy, shop, "general", 1, 1)
    H.falsy(ok, "通知段中止使 buy 冒泡失败")
    H.truthy(err == game.guard_err, "异常原值恒等冒泡")
    expect_reentry({ false, game.guard_err }, "shop load_data")
    H.falsy(txn_gate.active(game._state), "门闩已复位（txn_gate.notify 异常路径承担）")
    -- 复位后三写入口全部恢复可用（无卡死窗口）。
    shop:load_data(game._state, { purchases = { ["general|1|potion"] = 1 } })
    H.eq(1, shop:offers("general").products[1].purchased, "复位后 shop load_data 可用")
    chest:set_capacity(20)
    H.eq(20, chest:capacity(), "复位后 chest set_capacity 可用")
    chest:load_data(game._state, { capacity = 10, entries = {} })
    H.eq(10, chest:capacity(), "复位后 chest load_data 可用")
    -- 后续事务正常：新窗口可再开、buy 成功、计数续增。
    local res = shop:buy("general", 1, 1)
    H.truthy(res.success == true, "复位后后续 buy 正常")
    H.eq(2, shop:offers("general").products[1].purchased, "计数续增（1+1）")
end)

------------------------------------------------------------------
-- ⑧ 提交段拒绝（桩注入）：active 覆盖提交段，危险写无任何合法提交段调用方
------------------------------------------------------------------

H.test("⑧ 提交段栈内守卫写入口（桩注入钩子）→ transact_reentry：计数还原/资源回滚/receipt committed=false/窗口复位", function()
    -- (a) stub wallet:spend 钩子在提交段调 shop:load_data（清空载荷）并原值重抛。
    local opts_a = { state_box = {}, balances = { coin = 100 },
        declared = { gear = { name = "Gear" } } }
    local game_a -- 钩子经 upvalue 取 game 与守卫写入口（执行时已赋值）
    opts_a.defect = { spend_hook = function(state)
        local sh = game_a:capability("shop")
        game_a.guard_ok, game_a.guard_err =
            pcall(sh.load_data, sh, state, { purchases = {} })
        error(game_a.guard_err, 0) -- 不吞守卫拒绝
    end }
    local game_a_raw = multi.new_game{
        game_id = "commit-shop-load",
        capabilities = {
            make_inventory_stub(opts_a), make_wallet_stub(opts_a),
            transact_cap.def(), shop_cap.def(), chest_cap.def(),
        },
        content = STUB_CONTENT,
    }
    game_a = game_a_raw
    local shop_a = game_a:capability("shop")
    local ok_a, err_a = pcall(shop_a.buy, shop_a, "forge", 1, 1)
    H.falsy(ok_a, "提交段守卫拒绝使 buy 冒泡失败")
    H.falsy(game_a.guard_ok, "提交段内 shop load_data 被守卫拒绝")
    H.truthy(err_a == game_a.guard_err, "冒泡异常=守卫拒绝原值（恒等）")
    expect_reentry({ false, err_a }, "shop load_data")
    H.eq(100, game_a:capability("wallet"):balance("coin"), "扣款按快照回滚")
    H.eq(0, game_a:capability("inventory"):count("gear"), "库存零改动")
    H.eq(0, shop_a:offers("forge").products[1].purchased, "计数还原（零改动）")
    local receipt_a = txn_gate.receipt(game_a._state)
    H.truthy(receipt_a ~= nil and receipt_a.committed == false, "回执 committed=false")
    H.falsy(txn_gate.active(game_a._state), "窗口复位")
    -- (b) stub inventory:add 钩子在提交段调 chest:set_capacity 并原值重抛。
    local opts_b = { state_box = {}, balances = { coin = 100 },
        declared = { gear = { name = "Gear" } } }
    local game_b
    opts_b.defect = { add_hook = function(state)
        local ch = game_b:capability("chest")
        game_b.guard_ok, game_b.guard_err =
            pcall(ch.set_capacity, ch, 0)
        error(game_b.guard_err, 0) -- 不吞守卫拒绝
    end }
    local game_b_raw = multi.new_game{
        game_id = "commit-chest-cap",
        capabilities = {
            make_inventory_stub(opts_b), make_wallet_stub(opts_b),
            transact_cap.def(), shop_cap.def(), chest_cap.def(),
        },
        content = STUB_CONTENT,
    }
    game_b = game_b_raw
    local shop_b = game_b:capability("shop")
    local ok_b, err_b = pcall(shop_b.buy, shop_b, "forge", 1, 1)
    H.falsy(ok_b, "提交段守卫拒绝使 buy 冒泡失败")
    H.falsy(game_b.guard_ok, "提交段内 chest set_capacity 被守卫拒绝")
    H.truthy(err_b == game_b.guard_err, "冒泡异常=守卫拒绝原值（恒等）")
    expect_reentry({ false, err_b }, "chest set_capacity")
    H.eq(100, game_b:capability("wallet"):balance("coin"), "扣款按快照回滚")
    H.eq(10, game_b:capability("chest"):capacity(), "容量零改动（提交段写入被拒）")
    H.eq(0, shop_b:offers("forge").products[1].purchased, "计数还原（零改动）")
    local receipt_b = txn_gate.receipt(game_b._state)
    H.truthy(receipt_b ~= nil and receipt_b.committed == false, "回执 committed=false")
    H.falsy(txn_gate.active(game_b._state), "窗口复位")
end)

------------------------------------------------------------------
-- ⑨ wallet:load_data 通知段守卫（集成扩展）+ 上限镜像直接误用面 + 恢复期
------------------------------------------------------------------

H.test("⑨ 通知段 wallet:load_data（清空/2^60 注入/坏形状）→ transact_reentry、余额保留、守卫先于上限镜像；无窗口越上限 invalid_argument 节零改动；恢复期正常回填", function()
    -- 静态接线：wallet.lua 写入口真实调用 txn_gate.active（守卫面在场，非仅 require）。
    H.truthy(read_source("kernel/multi/resources/wallet.lua"):find("txn_gate.active", 1, true)
        ~= nil, "wallet.lua 写入口应调用 txn_gate.active")
    -- (a) 外层 buy 通知段：三种重载全部被守卫拒绝（修复前清空/注入成功——缺陷回归）。
    local game
    game = new_session({ function()
        if game.done_a or not txn_gate.active(game._state) then return end
        game.done_a = true
        local w = game:capability("wallet")
        game.try_empty = { pcall(w.load_data, w, game._state, { balances = {} }) }
        game.try_inject = { pcall(w.load_data, w, game._state,
            { balances = { coin = 2^60 } }) } -- 越上限载荷也 transact_reentry（守卫先于镜像）
        game.try_bad_shape = { pcall(w.load_data, w, game._state, "not-a-table") }
    end })
    local wallet = game:capability("wallet")
    local res = game:capability("shop"):buy("general", 1, 1) -- potion：coin 1000→970
    H.truthy(res.success == true, "外层 buy 成功（监听器吞错不中止通知流）")
    expect_reentry(game.try_empty, "wallet load_data")
    expect_reentry(game.try_inject, "wallet load_data")
    expect_reentry(game.try_bad_shape, "wallet load_data")
    H.eq(970, wallet:balance("coin"), "余额保留（清空/注入均未生效）")
    local receipt = txn_gate.receipt(game._state)
    H.truthy(receipt ~= nil and receipt.committed == true and receipt.notified == true,
        "外层回执完整完成（守卫不清外层回执）")
    H.falsy(txn_gate.active(game._state), "外层窗口正常复位")
    -- (b) 无窗口直接误用：上限镜像逐面 invalid_argument，且节零改动（写入前预检）。
    local err_over = H.expect_error_code("invalid_argument", wallet.load_data, wallet,
        game._state, { balances = { coin = 2^60 } })
    H.truthy(string.find(err_over.message, "9007199254740991", 1, true) ~= nil
        and string.find(err_over.message, "coin", 1, true) ~= nil,
        "消息含范围与字段名：" .. err_over.message)
    H.eq(970, wallet:balance("coin"), "越上限拒绝后节零改动（2^60 未写入）")
    H.expect_error_code("invalid_argument", function()
        wallet:load_data(game._state, { balances = { coin = -1 } })
    end, "负值拒绝")
    H.expect_error_code("invalid_argument", function()
        wallet:load_data(game._state, { balances = { coin = 1.5 } })
    end, "非整数拒绝")
    H.expect_error_code("invalid_argument", function()
        wallet:load_data(game._state, { balances = { [""] = 1 } })
    end, "空币名键拒绝")
    H.expect_error_code("invalid_argument", function()
        wallet:load_data(game._state, { balances = "x" })
    end, "balances 非表拒绝")
    H.expect_error_code("invalid_argument", function()
        wallet:load_data(game._state, {})
    end, "缺 balances 拒绝（镜像 validate：balances 字段应为表）")
    H.eq(970, wallet:balance("coin"), "全部误用拒绝后节零改动")
    H.expect_error_code("invalid_argument", function()
        wallet:load_data(game._state, nil)
    end, "缺 data 仍 invalid_argument（既有误用面不变）")
    -- (c) 无窗口合法清-重填（dot/colon 两约定）+ 恢复期 save→restore 正常回填。
    wallet.load_data(game._state, { balances = { coin = 7 } })
    H.eq(7, wallet:balance("coin"), "dot 单独 load_data 合法（清-重填语义）")
    wallet:load_data(game._state, { balances = { coin = 970, gem = 0 } })
    H.eq(970, wallet:balance("coin"), "colon 单独 load_data 合法")
    H.eq(0, wallet:balance("gem"), "gem 键在节内（值 0 合法）")
    local record = game:save()
    local restored = multi.restore(record, { capabilities = {
        inventory_cap.def(), wallet_cap.def(), transact_cap.def(),
        shop_cap.def(), chest_cap.def(),
    }, content = CONTENT })
    H.eq(970, restored:capability("wallet"):balance("coin"),
        "restore 后余额回填（恢复期 load_data 无窗口正常，镜像放行 validate 同面数据）")
end)

------------------------------------------------------------------
-- ⑩ inventory:load_data 通知段守卫（集成扩展）+ stack_limit 交叉核验直接误用面
------------------------------------------------------------------

H.test("⑩ 通知段 inventory:load_data（potion=100 注入绕 stack_limit/清空/坏形状）→ transact_reentry、库存不动；无窗口超限 invalid_argument 节零改动、恰上限与无上限合法", function()
    -- 静态接线：inventory.lua 写入口真实调用 txn_gate.active（守卫面在场，非仅 require）。
    H.truthy(read_source("kernel/multi/resources/inventory.lua"):find("txn_gate.active", 1, true)
        ~= nil, "inventory.lua 写入口应调用 txn_gate.active")
    -- (a) 外层 buy 通知段：整箱替换注入（修复前成功——TRADE-LOAD-GUARD-HANDOFF §1 实证
    -- potion=100 绕 stack_limit=5）与清空载荷全部被守卫拒绝。
    local game
    game = new_session({ function()
        if game.done_a or not txn_gate.active(game._state) then return end
        game.done_a = true
        local inv = game:capability("inventory")
        game.try_inject = { pcall(inv.load_data, inv, game._state,
            { entries = { { id = "potion", count = 100 } } }) }
        game.try_empty = { pcall(inv.load_data, inv, game._state, { entries = {} }) }
        game.try_bad_shape = { pcall(inv.load_data, inv, game._state, "not-a-table") }
    end })
    local inventory = game:capability("inventory")
    inventory:add("potion", 2)
    local res = game:capability("shop"):buy("general", 1, 1)
    H.truthy(res.success == true, "外层 buy 成功（监听器吞错不中止通知流）")
    expect_reentry(game.try_inject, "inventory load_data")
    expect_reentry(game.try_empty, "inventory load_data")
    expect_reentry(game.try_bad_shape, "inventory load_data")
    H.eq(3, inventory:count("potion"),
        "库存保留（预置 2 + 外层购入 1；注入 100/清空均未生效）")
    local receipt = txn_gate.receipt(game._state)
    H.truthy(receipt ~= nil and receipt.committed == true and receipt.notified == true,
        "外层回执完整完成（守卫不清外层回执）")
    H.falsy(txn_gate.active(game._state), "外层窗口正常复位")
    -- (b) 无窗口直接误用：已知定义 stack_limit 交叉核验（写入前预检 → 节零改动）。
    local err_over = H.expect_error_code("invalid_argument", inventory.load_data,
        inventory, game._state, { entries = { { id = "potion", count = 100 } } })
    H.truthy(string.find(err_over.message, "stack_limit", 1, true) ~= nil
        and string.find(err_over.message, "potion", 1, true) ~= nil,
        "消息含 stack_limit 与物品 id：" .. err_over.message)
    H.eq(3, inventory:count("potion"), "超限拒绝后节零改动（100 未写入）")
    -- 恰上限合法、无上限物品任意合法（§2.8 不对称边界同 validate）。
    inventory.load_data(game._state, { entries = { { id = "potion", count = 5 } } })
    H.eq(5, inventory:count("potion"), "恰 stack_limit=5 load_data 合法")
    inventory.load_data(game._state,
        { entries = { { id = "sword", count = 9007199254740991 } } })
    H.eq(9007199254740991, inventory:count("sword"), "无上限物品恰 MAX_SAFE 合法")
    -- 形状非法条目不进交叉核验面，仍走既有逐条 expect（消息面/响亮失败不变）。
    H.expect_error_code("invalid_argument", function()
        inventory:load_data(game._state, { entries = { { id = "potion", count = 0 } } })
    end, "零 count 仍 invalid_argument")
    H.expect_error_code("invalid_argument", function()
        inventory:load_data(game._state, { entries = "x" })
    end, "entries 非数组仍 invalid_argument")
    H.expect_error_code("invalid_argument", function()
        inventory:load_data(game._state, nil)
    end, "缺 data 仍 invalid_argument（既有误用面不变）")
end)

------------------------------------------------------------------
-- ⑪ wallet/inventory load_data 跨会话 + 提交段拒绝（桩注入）+ 异常复位
------------------------------------------------------------------

H.test("⑪ 跨会话：A 通知段内写 B 会话 wallet/inventory load_data 成功、B handle 写 A 会话被拒；提交段桩注入真实 load_data → transact_reentry/快照回滚/receipt committed=false；复位后可用", function()
    -- (a) 跨会话：守卫跟随被写会话（弱键窗口表按会话隔离）。
    local game_b = new_session(nil)
    local wallet_b = game_b:capability("wallet")
    local inventory_b = game_b:capability("inventory")
    local game_a
    game_a = new_session({ function()
        if game_a.done_a or not txn_gate.active(game_a._state) then return end
        game_a.done_a = true
        -- A 通知段内：B 无窗口 → 写 B 合法。
        game_a.b_wallet_ok, game_a.b_wallet_err =
            pcall(wallet_b.load_data, wallet_b, game_b._state,
                { balances = { coin = 55 } })
        game_a.b_inv_ok, game_a.b_inv_err =
            pcall(inventory_b.load_data, inventory_b, game_b._state,
                { entries = { { id = "potion", count = 1 } } })
        -- 反向：B 的 handle 写 A 的会话（A 窗口在途）→ 守卫跟随被写会话拒绝。
        game_a.a_via_b_ok, game_a.a_via_b_err =
            pcall(wallet_b.load_data, wallet_b, game_a._state, { balances = {} })
    end })
    local wallet_a = game_a:capability("wallet")
    local inventory_a = game_a:capability("inventory")
    inventory_a:add("potion", 3)
    local res = game_a:capability("shop"):buy("general", 1, 1)
    H.truthy(res.success == true, "A 会话 buy 成功")
    H.truthy(game_a.b_wallet_ok == true, "A 通知段内 B 会话 wallet load_data 成功（不误拦），实际 "
        .. tostring(game_a.b_wallet_err))
    H.truthy(game_a.b_inv_ok == true, "A 通知段内 B 会话 inventory load_data 成功（不误拦），实际 "
        .. tostring(game_a.b_inv_err))
    H.eq(55, wallet_b:balance("coin"), "B 余额被合法写入 55")
    H.eq(1, inventory_b:count("potion"), "B 库存被合法写入")
    H.falsy(game_a.a_via_b_ok, "B handle 写 A 会话（窗口在途）被拒绝")
    expect_reentry({ false, game_a.a_via_b_err }, "wallet load_data")
    H.eq(970, wallet_a:balance("coin"), "A 余额分毫不动")
    H.eq(4, inventory_a:count("potion"),
        "A 库存分毫不动（预置 3 + 外层购入 1）")
    local receipt_a = txn_gate.receipt(game_a._state)
    H.truthy(receipt_a ~= nil and receipt_a.notified == true, "A 回执分毫不动")
    -- (b) 提交段拒绝：stub inventory:add 钩子在提交段栈内调真实 wallet:load_data。
    local opts_a = { state_box = {}, balances = { coin = 100 },
        declared = { gear = { name = "Gear" } } }
    local game_c
    opts_a.defect = { add_hook = function(state)
        local w = game_c:capability("wallet")
        game_c.guard_ok, game_c.guard_err =
            pcall(w.load_data, w, state, { balances = { coin = 0 } })
        error(game_c.guard_err, 0) -- 不吞守卫拒绝
    end }
    local game_c_raw = multi.new_game{
        game_id = "commit-wallet-load",
        capabilities = {
            make_inventory_stub(opts_a), wallet_cap.def(),
            transact_cap.def(), shop_cap.def(), chest_cap.def(),
        },
        content = STUB_CONTENT,
    }
    game_c = game_c_raw
    local shop_c = game_c:capability("shop")
    local ok_c, err_c = pcall(shop_c.buy, shop_c, "forge", 1, 1)
    H.falsy(ok_c, "提交段守卫拒绝使 buy 冒泡失败")
    H.falsy(game_c.guard_ok, "提交段内真实 wallet load_data 被守卫拒绝")
    H.truthy(err_c == game_c.guard_err, "冒泡异常=守卫拒绝原值（恒等）")
    expect_reentry({ false, err_c }, "wallet load_data")
    H.eq(100, game_c:capability("wallet"):balance("coin"), "扣款按快照回滚")
    local receipt_c = txn_gate.receipt(game_c._state)
    H.truthy(receipt_c ~= nil and receipt_c.committed == false, "回执 committed=false")
    H.falsy(txn_gate.active(game_c._state), "窗口复位（异常路径由 txn_gate.cancel 承担）")
    -- 复位后入口恢复可用（无卡死窗口）。
    game_c:capability("wallet"):load_data(game_c._state, { balances = { coin = 42 } })
    H.eq(42, game_c:capability("wallet"):balance("coin"), "复位后 wallet load_data 可用")
    -- (c) 提交段拒绝：stub wallet:spend 钩子在提交段栈内调真实 inventory:load_data。
    local opts_b = { state_box = {}, balances = { coin = 100 },
        declared = { gear = { name = "Gear" } } }
    local game_d
    opts_b.defect = { spend_hook = function(state)
        local inv = game_d:capability("inventory")
        game_d.guard_ok, game_d.guard_err =
            pcall(inv.load_data, inv, state, { entries = {} })
        error(game_d.guard_err, 0) -- 不吞守卫拒绝
    end }
    local game_d_raw = multi.new_game{
        game_id = "commit-inventory-load",
        capabilities = {
            make_wallet_stub(opts_b), inventory_cap.def(),
            transact_cap.def(), shop_cap.def(), chest_cap.def(),
        },
        content = STUB_CONTENT,
    }
    game_d = game_d_raw
    local shop_d = game_d:capability("shop")
    local ok_d, err_d = pcall(shop_d.buy, shop_d, "forge", 1, 1)
    H.falsy(ok_d, "提交段守卫拒绝使 buy 冒泡失败")
    H.falsy(game_d.guard_ok, "提交段内真实 inventory load_data 被守卫拒绝")
    H.truthy(err_d == game_d.guard_err, "冒泡异常=守卫拒绝原值（恒等）")
    expect_reentry({ false, err_d }, "inventory load_data")
    H.eq(0, game_d:capability("inventory"):count("gear"), "库存按快照回滚（零改动）")
    local receipt_d = txn_gate.receipt(game_d._state)
    H.truthy(receipt_d ~= nil and receipt_d.committed == false, "回执 committed=false")
    H.falsy(txn_gate.active(game_d._state), "窗口复位")
    game_d:capability("inventory"):load_data(game_d._state, { entries = {} })
    H.eq(0, game_d:capability("inventory"):count("gear"),
        "复位后 inventory load_data 可用（空 entries 合法）")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-TRADE-LOAD-GUARD PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
