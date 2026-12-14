-- tests/test_shop_commit.lua -- shop 购买次数与资源一起完整提交专项（shop-commit 批
-- 2026-11-22；SHOP-COMMIT-HANDOFF.md）。真实装配 shop + 资源族 wallet/inventory/transact
-- 实体；提交段缺陷经桩注入（test_resources_atomic.lua:140-260 先例）。不接 run_tests.lua
-- 单文件定向运行亦兼容公共入口（接线归集成者）；文件尾输出 TESTS-SHOP-COMMIT 汇总行。
--
-- 缺陷背景（修复前）：shop.buy 在 transact:run（含通知段）返回后才递增
-- purchases——通知段监听器抛错时资源已提交而次数未记，重买即绕过限购。
-- 修复合同（本批 ask）：购买次数与资源一起完整提交后才通知；内部失败次数/资源都不变；
-- 通知异常全部提交保留且可存读继续；不凭异常类型猜已提交（只读明确提交回执）。
--
-- 用例组：
--   ① 静态守卫：shop.lua require 白名单恰 {kernel.util, kernel.multi.session_state,
--      kernel.multi.resources.txn_gate}（本批新不变量——test_shop_chest.lua ① 旧
--      scan 的精确更新项，归集成者）；legacy 十键 nil；装配 smoke。
--   ② 旧正常行为保持：buy 成功（applied 透传/事件序=提交序/计数=quantity）；余额不足
--      blocked result（非异常）零改动零计数零事件；商店侧 blocked（purchase_limit/
--      currency_not_offered/price_overflow）计数零改动。
--   ③ 首通知见新次数（缺陷回归核心）：首个通知回调内 offers 读到已递增 purchased
--      （修复前此处读到旧值 0）与完整交易新态。
--   ④ 首/中通知异常全部提交保留：首回调抛（表哨兵）/中段抛（字符串）→ 异常原值恒等
--      冒泡、资源完整已提交、计数保留、receipt committed=true/notified=false、窗口
--      复位；两类异常值判定一致（回执判定，非异常类型）。
--   ⑤ 限购不可绕过 + 存读继续：限购品 buy ×2 通知异常 → 计数 2 保留 → save（存档
--      含计数）→ restore → remaining=0 → 再买 blocked（不绕限购）→ 无限购品续买正常。
--   ⑥ 内部失败（提交段桩注入）次数/资源都不变：spend→blocked（expect_committed
--      invalid_argument）/ add→抛错（快照回滚扣款、缓冲事件丢弃零送达）→ 计数还原、
--      资源还原、receipt committed=false、窗口复位；解除缺陷后可继续正常购买。
--   ⑦ 重入：外层 buy 通知回调内同会话再 buy → transact_reentry 冒泡、内层不递增
--      （计数=外层 quantity）、外层计数保留、外层回执未被 shop 清除。
--   ⑧ 跨会话隔离：A 会话通知回调内买 B 会话 → B 独立窗口成功完成；B 通知异常只保留
--      B 计数，A 的计数与回执分毫不动（回执/窗口按会话弱键隔离）。
--   ⑨ 价格数量上限：price_overflow blocked 计数零改动；无声明限购计数以整数上限兜底
--      ——buy 至 MAX_SAFE 成功（purchased=MAX_SAFE）后再买 1 → purchase_limit blocked
--      计数保持。

local H = require("tests.helpers")
local util = require("kernel.util")

------------------------------------------------------------------
-- 静态守卫工具（test_shop_chest.lua:31-82 同口径）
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

local function clear_list(list)
    for i = 1, #list do list[i] = nil end
end

clear_cache()
local multi = require("kernel.multi.game")
local session_state = require("kernel.multi.session_state")
local inventory_cap = require("kernel.multi.resources.inventory")
local wallet_cap = require("kernel.multi.resources.wallet")
local transact_cap = require("kernel.multi.resources.transact")
local txn_gate = require("kernel.multi.resources.txn_gate")
local shop_cap = require("kernel.multi.resources.shop")

------------------------------------------------------------------
-- 内容与装配助手（注册序 §2：inventory、wallet → transact → shop）
------------------------------------------------------------------

local CONTENT = {
    wallet = { currencies = { coin = 1000, gem = 50 } },
    inventory = { items = {
        potion = { name = "药水", stack_limit = 10 },
        sword = { name = "剑" },
    } },
    shop = {
        shops = {
            general = { products = {
                { item = "potion", price = { coin = 30 } },
                { item = "sword", price = { coin = 200 }, purchase_limit = 2 },
            } },
        },
    },
}

local function new_session(game_id, content, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = {
            inventory_cap.def(),
            wallet_cap.def(),
            transact_cap.def(),
            shop_cap.def(),
        },
        content = content or CONTENT,
        listeners = listeners,
    }
end

------------------------------------------------------------------
-- 提交段缺陷桩（test_resources_atomic.lua:140-260 先例；状态存 wallet/inventory
-- 私有节、先落账后通知；defect 在调用时读取，构造后可改）
------------------------------------------------------------------

local function make_wallet_stub(opts)
    return {
        name = "wallet", version = 1, requires = {},
        setup = function(ctx)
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
                if opts.defect and opts.defect.add_error then
                    error(opts.defect.add_error, 0) -- 提交段中途抛错（原值冒泡专测）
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

local function new_stub_session(game_id, opts, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = {
            make_inventory_stub(opts), make_wallet_stub(opts),
            transact_cap.def(), shop_cap.def(),
        },
        content = opts.content,
        listeners = listeners,
    }
end

local STUB_CONTENT = {
    wallet = { currencies = { coin = 100 } },
    inventory = { items = { gear = { name = "Gear" } } },
    shop = { shops = { forge = { products = {
        { item = "gear", price = { coin = 5 } },
    } } } },
}

------------------------------------------------------------------
-- ① 静态守卫
------------------------------------------------------------------

H.test("① 静态守卫：shop require 白名单恰 util/session_state/txn_gate；legacy 十键 nil", function()
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        H.falsy(package.loaded[name] ~= nil,
            "加载 shop/资源族/game 后被禁 legacy 模块 " .. name .. " 不得出现")
    end
    -- shop-commit 批新不变量：txn_gate 只读共件（active/receipt）——旧
    -- test_shop_chest.lua ① scan（恰 {kernel.util, kernel.multi.session_state}）的
    -- 精确更新项，归集成者（SHOP-COMMIT-HANDOFF.md §2）。
    scan_requires(read_source("kernel/multi/resources/shop.lua"),
        { "kernel.util", "kernel.multi.session_state",
          "kernel.multi.resources.txn_gate" }, "shop.lua")
    local game = new_session("smoke")
    H.truthy(type(game:capability("shop"):offers("general")) == "table", "shop handle 在场")
end)

------------------------------------------------------------------
-- ② 旧正常行为保持
------------------------------------------------------------------

H.test("② 旧正常行为：buy 成功/applied/事件序；余额不足 blocked result 零改动；商店侧 blocked 计数零改动", function()
    local events = {}
    local game = new_session("normal", nil, { function(ev) events[#events + 1] = ev end })
    local shop = game:capability("shop")
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    local res = shop:buy("general", 1, 2)
    H.truthy(res.success == true, "buy 成功返回 result（非异常）")
    H.eq(940, wallet:balance("coin"), "扣款 1000→940")
    H.eq(2, inv:count("potion"), "入包 potion 2")
    H.truthy(res.applied ~= nil and res.applied.charged.coin == 60
        and res.applied.granted_items.potion == 2, "applied 透传")
    H.eq("wallet_changed,inventory_changed,item_acquired",
        table.concat(events, ","), "事件缓冲序=提交序（charge→grant_items）")
    H.eq(2, shop:offers("general").products[1].purchased, "purchased=2")
    -- 余额不足：transact 预检 blocked result（非异常）→ 计数还原、资源零改动、零事件。
    local before = #events
    local res_poor = shop:buy("general", 1, 100)
    H.falsy(res_poor.success, "余额不足应 blocked")
    H.eq("insufficient_wallet", res_poor.code, "insufficient_wallet")
    H.eq(940, wallet:balance("coin"), "余额零改动")
    H.eq(2, inv:count("potion"), "库存零改动")
    H.eq(2, shop:offers("general").products[1].purchased, "计数还原（零改动）")
    H.eq(before, #events, "业务失败零事件")
    -- 商店侧 blocked（先于递增）：purchase_limit / currency_not_offered / price_overflow。
    local res_over = shop:buy("general", 2, 3)
    H.eq("purchase_limit", res_over.code, "quantity 超限购")
    H.eq(0, shop:offers("general").products[2].purchased, "超限计数零改动")
    local res_cur = shop:buy("general", 1, 1, "gem")
    H.eq("currency_not_offered", res_cur.code, "potion 未以 gem 标价")
    H.eq(2, shop:offers("general").products[1].purchased, "币种不符计数零改动")
    local res_of = shop:buy("general", 1, 9007199254740992)
    H.eq("price_overflow", res_of.code, "unit*qty 越整数安全上限")
    H.eq(2, shop:offers("general").products[1].purchased, "价格越界计数零改动")
    H.eq(before, #events, "商店侧 blocked 全程零事件")
end)

------------------------------------------------------------------
-- ③ 首通知见新次数（缺陷回归核心）
------------------------------------------------------------------

H.test("③ 首通知见新次数：首个通知回调内 offers 已读得递增 purchased 与完整新态", function()
    local seen_first = nil
    local game
    game = new_session("observe", nil, { function(ev)
        if seen_first == nil then
            -- 首个通知回调（wallet_changed=charge 的缓冲事件，提交段之后才送达）：
            -- 此刻购买次数与资源必须已一起完整落账。
            seen_first = {
                event = ev,
                purchased = game:capability("shop"):offers("general").products[1].purchased,
                coin = game:capability("wallet"):balance("coin"),
                potion = game:capability("inventory"):count("potion"),
            }
        end
    end })
    local shop = game:capability("shop")
    H.truthy(shop:buy("general", 1, 3).success == true, "buy 成功")
    H.truthy(seen_first ~= nil, "通知回调已执行")
    H.eq("wallet_changed", seen_first.event, "首个通知回调=charge 缓冲事件")
    H.eq(3, seen_first.purchased, "首通知见新次数（修复前此处=0——缺陷回归核心断言）")
    H.eq(910, seen_first.coin, "首通知见完整新态：余额已扣")
    H.eq(3, seen_first.potion, "首通知见完整新态：物品已入")
end)

------------------------------------------------------------------
-- ④ 首/中通知异常全部提交保留
------------------------------------------------------------------

H.test("④ 通知异常全部提交保留：首回调表哨兵抛/中段字符串抛——原值恒等、计数保留、receipt=false notified", function()
    -- (a) 首个通知回调抛（表哨兵）：资源与计数一起保持完整已提交。
    local boom = { tag = "shop-commit-first" }
    local game = new_session("notify-first", nil, { function()
        error(boom, 0) -- 首事件即抛
    end })
    local shop = game:capability("shop")
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    local ok, err = pcall(shop.buy, shop, "general", 1, 1)
    H.falsy(ok, "通知段异常使 buy 冒泡失败")
    H.truthy(err == boom, "异常原值恒等冒泡（不凭类型判定——回执判定）")
    H.eq(970, wallet:balance("coin"), "扣款已提交")
    H.eq(1, inv:count("potion"), "入包已提交")
    H.eq(1, shop:offers("general").products[1].purchased,
        "计数与资源一起保留（修复前=0：绕限购窗口）")
    local receipt = txn_gate.receipt(game._state)
    H.truthy(type(receipt) == "table" and receipt.committed == true
        and receipt.notified == false, "回执 committed=true,notified=false")
    H.falsy(txn_gate.active(game._state), "窗口已复位")
    -- (b) 中段抛（第二事件 inventory_changed 抛字符串）：判定一致（同回执路径）。
    local armed = true
    local game2 = new_session("notify-mid", nil, { function(ev)
        if ev == "inventory_changed" and armed then
            armed = false
            error("shop-commit-mid-boom", 0)
        end
    end })
    local shop2 = game2:capability("shop")
    local wallet2 = game2:capability("wallet")
    local inv2 = game2:capability("inventory")
    local ok2, err2 = pcall(shop2.buy, shop2, "general", 1, 2)
    H.falsy(ok2, "中段通知异常使 buy 冒泡失败")
    H.truthy(err2 == "shop-commit-mid-boom", "中段异常原值恒等冒泡")
    H.eq(940, wallet2:balance("coin"), "中段异常扣款已提交")
    H.eq(2, inv2:count("potion"), "中段异常入包已提交")
    H.eq(2, shop2:offers("general").products[1].purchased, "中段异常计数保留")
    local receipt2 = txn_gate.receipt(game2._state)
    H.truthy(type(receipt2) == "table" and receipt2.committed == true
        and receipt2.notified == false, "中段异常回执 committed=true,notified=false")
    H.falsy(txn_gate.active(game2._state), "中段异常窗口复位")
end)

------------------------------------------------------------------
-- ⑤ 限购不可绕过 + 存读继续
------------------------------------------------------------------

H.test("⑤ 存读继续且限购不可绕过：通知异常后 save/restore，计数保留、限购仍拦、续买正常", function()
    local boom = { tag = "shop-commit-save" }
    local game = new_session("save-loop", nil, { function() error(boom, 0) end })
    local shop = game:capability("shop")
    local ok, err = pcall(shop.buy, shop, "general", 2, 2) -- sword 恰限购 2
    H.falsy(ok, "buy sword ×2 通知段异常")
    H.truthy(err == boom, "异常原值冒泡")
    H.eq(2, shop:offers("general").products[2].purchased, "计数保留（限购已用满）")
    local record = game:save() -- 通知异常后可存档（窗口已复位）
    H.eq(2, record.sections.shop.data.purchases["general|2|sword"],
        "存档 purchases 含保留计数")
    local restore_opts = { capabilities = {
        inventory_cap.def(), wallet_cap.def(), transact_cap.def(), shop_cap.def(),
    }, content = CONTENT }
    local game2 = multi.restore(record, restore_opts)
    local shop2 = game2:capability("shop")
    local wallet2 = game2:capability("wallet")
    H.eq(2, shop2:offers("general").products[2].purchased, "恢复 purchased=2")
    H.eq(0, shop2:offers("general").products[2].remaining_limit, "恢复 remaining=0")
    H.eq(600, wallet2:balance("coin"), "恢复扣款后余额 1000-400")
    local res_again = shop2:buy("general", 2, 1)
    H.eq("purchase_limit", res_again.code, "恢复后限购仍有效（不可绕过）")
    H.eq(2, shop2:offers("general").products[2].purchased, "被拦再买计数不变")
    local res_more = shop2:buy("general", 1, 1) -- 无限购品续买正常
    H.truthy(res_more.success == true, "恢复后可继续购买")
    H.eq(1, shop2:offers("general").products[1].purchased, "续买计数续增（potion 0→1）")
    H.eq(570, wallet2:balance("coin"), "续买扣款 600-30")
end)

------------------------------------------------------------------
-- ⑥ 内部失败（提交段桩注入）：次数/资源都不变
------------------------------------------------------------------

H.test("⑥ 提交段内部错误（桩注入）：spend→blocked / add→抛错——计数与资源都不变、receipt=false、零事件", function()
    -- (a) 提交段首调 wallet:spend 返回 blocked（底座缺陷）→ expect_committed
    --     invalid_argument → 快照回滚 → receipt committed=false → 计数还原。
    local opts_a = { content = STUB_CONTENT, balances = { coin = 100 },
        declared = { gear = { name = "Gear" } }, defect = { spend = "stub-spend" } }
    local events_a = {}
    local game_a = new_stub_session("stub-spend", opts_a,
        { function(ev) events_a[#events_a + 1] = ev end })
    local shop_a = game_a:capability("shop")
    local wallet_a = game_a:capability("wallet")
    local inv_a = game_a:capability("inventory")
    local ok_a, err_a = pcall(shop_a.buy, shop_a, "forge", 1, 1)
    H.falsy(ok_a, "提交段缺陷使 buy 冒泡失败")
    H.truthy(type(err_a) == "table" and err_a.code == "invalid_argument",
        "被调 blocked 视为底座缺陷 invalid_argument，实际 " .. tostring(err_a))
    H.eq(100, wallet_a:balance("coin"), "资源零改动（快照回滚）")
    H.eq(0, inv_a:count("gear"), "库存零改动")
    H.eq(0, shop_a:offers("forge").products[1].purchased, "计数还原（零改动）")
    local receipt_a = txn_gate.receipt(game_a._state)
    H.truthy(type(receipt_a) == "table" and receipt_a.committed == false,
        "回执 committed=false（内部错误回滚=未提交）")
    H.falsy(txn_gate.active(game_a._state), "窗口复位")
    H.eq(0, #events_a, "缓冲事件随回滚丢弃：零事件送达")
    -- 解除缺陷后同一会话可继续正常购买（无卡死窗口、无残留）。
    opts_a.defect.spend = nil
    local res_go = shop_a:buy("forge", 1, 2)
    H.truthy(res_go.success == true, "解除缺陷后购买正常")
    H.eq(90, wallet_a:balance("coin"), "扣款 100-10")
    H.eq(2, shop_a:offers("forge").products[1].purchased, "计数=2")
    -- (b) 提交段次调 inventory:add 抛错（字符串）→ spend 已扣后快照回滚 → 原值恒等、
    --     计数还原、缓冲 wallet_changed 丢弃零送达。
    local opts_b = { content = STUB_CONTENT, balances = { coin = 100 },
        declared = { gear = { name = "Gear" } },
        defect = { add_error = "stub-add-boom" } }
    local events_b = {}
    local game_b = new_stub_session("stub-add", opts_b,
        { function(ev) events_b[#events_b + 1] = ev end })
    local shop_b = game_b:capability("shop")
    local wallet_b = game_b:capability("wallet")
    local inv_b = game_b:capability("inventory")
    local ok_b, err_b = pcall(shop_b.buy, shop_b, "forge", 1, 1)
    H.falsy(ok_b, "提交段抛错使 buy 冒泡失败")
    H.truthy(err_b == "stub-add-boom", "内部错误原值恒等冒泡")
    H.eq(100, wallet_b:balance("coin"), "已扣款被快照回滚（100）")
    H.eq(0, inv_b:count("gear"), "库存零改动")
    H.eq(0, shop_b:offers("forge").products[1].purchased, "计数还原（零改动）")
    local receipt_b = txn_gate.receipt(game_b._state)
    H.truthy(type(receipt_b) == "table" and receipt_b.committed == false,
        "回执 committed=false")
    H.eq(0, #events_b, "缓冲 wallet_changed 随回滚丢弃：零事件送达")
    H.falsy(txn_gate.active(game_b._state), "窗口复位")
end)

------------------------------------------------------------------
-- ⑦ 重入：外层 buy 通知回调内同会话再 buy
------------------------------------------------------------------

H.test("⑦ 重入：外层通知回调内同会话 buy → transact_reentry、内层不递增、外层计数保留、回执未被清", function()
    local game
    game = new_session("reentry", nil, { function()
        -- 外层 buy 的首个通知回调内（窗口在途，mode=notify）直接再买——不捕获。
        game:capability("shop"):buy("general", 1, 1)
    end })
    local shop = game:capability("shop")
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    local ok, err = pcall(shop.buy, shop, "general", 1, 1)
    H.falsy(ok, "重入使外层 buy 冒泡失败")
    H.truthy(type(err) == "table" and err.code == "transact_reentry",
        "transact_reentry，实际 " .. tostring(err))
    H.eq(970, wallet:balance("coin"), "外层扣款已提交（970）")
    H.eq(1, inv:count("potion"), "内层 plan 未执行（库存仅外层 1）")
    H.eq(1, shop:offers("general").products[1].purchased,
        "内层不递增（=外层 quantity；若守卫缺席此处=2）")
    local receipt = txn_gate.receipt(game._state)
    H.truthy(type(receipt) == "table" and receipt.committed == true
        and receipt.notified == false,
        "外层回执保持 committed=true,notified=false（shop 未清外层回执）")
    H.falsy(txn_gate.active(game._state), "窗口复位")
end)

------------------------------------------------------------------
-- ⑧ 跨会话隔离
------------------------------------------------------------------

H.test("⑧ 跨会话：A 通知回调内买 B 成功完成；B 通知异常只保留 B 计数，A 分毫不动", function()
    local game_b = new_session("cross-b")
    local shop_b = game_b:capability("shop")
    local wallet_b = game_b:capability("wallet")
    local fired = false
    local game_a
    game_a = new_session("cross-a", nil, { function()
        if fired then return end -- 仅首个通知回调触发一次（缓冲事件共 3 个）
        fired = true
        -- A 会话通知回调栈内（A 窗口在途）买 B 会话：门闩按会话隔离，B 独立窗口成功。
        game_a.cross_res = shop_b:buy("general", 1, 1)
    end })
    local shop_a = game_a:capability("shop")
    local wallet_a = game_a:capability("wallet")
    H.truthy(shop_a:buy("general", 1, 1).success == true, "A 会话 buy 成功")
    H.truthy(game_a.cross_res ~= nil and game_a.cross_res.success == true,
        "A 通知回调内 B 会话 buy 成功（跨会话不误拦）")
    H.eq(1, shop_a:offers("general").products[1].purchased, "A 计数=1")
    H.eq(1, shop_b:offers("general").products[1].purchased, "B 计数=1")
    local receipt_a = txn_gate.receipt(game_a._state)
    H.truthy(type(receipt_a) == "table" and receipt_a.committed == true
        and receipt_a.notified == true, "A 回执完整完成 notified=true")
    local receipt_b = txn_gate.receipt(game_b._state)
    H.truthy(type(receipt_b) == "table" and receipt_b.committed == true
        and receipt_b.notified == true, "B 回执完整完成 notified=true")
    -- B 会话通知异常：只保留 B 的计数，A 的计数与回执分毫不动。
    local boom = { tag = "cross-b-boom" }
    game_b:on_event(function() error(boom, 0) end)
    local ok_b, err_b = pcall(shop_b.buy, shop_b, "general", 1, 1)
    H.falsy(ok_b, "B 会话通知异常冒泡")
    H.truthy(err_b == boom, "B 异常原值冒泡")
    H.eq(2, shop_b:offers("general").products[1].purchased, "B 计数保留（1+1）")
    H.eq(940, wallet_b:balance("coin"), "B 资源已提交")
    H.eq(1, shop_a:offers("general").products[1].purchased, "A 计数分毫不动")
    local receipt_a2 = txn_gate.receipt(game_a._state)
    H.truthy(type(receipt_a2) == "table" and receipt_a2.notified == true,
        "A 回执分毫不动（B 的运行不覆写 A 回执）")
    H.eq(970, wallet_a:balance("coin"), "A 资源分毫不动")
end)

------------------------------------------------------------------
-- ⑨ 价格数量上限
------------------------------------------------------------------

local MAX_SAFE = 2^53 - 1

H.test("⑨ 价格数量上限：price_overflow 计数零改动；无声明限购计数兜底 MAX_SAFE", function()
    local cap_content = {
        wallet = { currencies = { hoard = MAX_SAFE } },
        inventory = { items = { spec = { name = "Spec" } } },
        shop = { shops = { cap = { products = {
            { item = "spec", price = { hoard = 1 } },  -- 无声明限购
            { item = "spec", price = { hoard = 2 } },  -- 供越界用例
        } } } },
    }
    local game = new_session("cap", cap_content)
    local shop = game:capability("shop")
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    -- price_overflow（商店侧 blocked，先于递增）：2 × MAX_SAFE = 2^53 > 2^53-1。
    local res_of = shop:buy("cap", 2, MAX_SAFE)
    H.eq("price_overflow", res_of.code, "unit*qty 越整数安全上限")
    H.eq(0, shop:offers("cap").products[2].purchased, "越界计数零改动")
    -- 无声明限购：计数以整数上限兜底——buy qty=MAX_SAFE（总价恰 MAX_SAFE）成功。
    local res_max = shop:buy("cap", 1, MAX_SAFE)
    H.truthy(res_max.success == true, "buy MAX_SAFE 件成功（单价 1，总价=上限内）")
    H.eq(0, wallet:balance("hoard"), "扣款 MAX_SAFE→0")
    H.eq(MAX_SAFE, inv:count("spec"), "入包 MAX_SAFE")
    H.eq(MAX_SAFE, shop:offers("cap").products[1].purchased, "计数=MAX_SAFE")
    -- 再买 1：purchased+1 > MAX_SAFE → purchase_limit blocked（计数兜底口径），计数不变。
    local res_cap = shop:buy("cap", 1, 1)
    H.eq("purchase_limit", res_cap.code, "计数超整数上限 → purchase_limit")
    H.eq(MAX_SAFE, shop:offers("cap").products[1].purchased, "计数保持 MAX_SAFE")
    H.eq(0, wallet:balance("hoard"), "被拦购买零扣款")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-SHOP-COMMIT PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
