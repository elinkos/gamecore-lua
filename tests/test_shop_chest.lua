-- tests/test_shop_chest.lua -- 商铺与储物箱能力专项（合同 .zcode/shop-chest-contract.md
-- §9 验收用例面，S3；真实装配 S1 kernel/multi/resources/shop.lua + S2 chest.lua +
-- 资源族 wallet/inventory/transact 实体）。不接 run_tests.lua 单文件定向运行亦兼容
-- 公共入口（接线归集成者）；文件尾输出 TESTS-SHOP-CHEST 汇总行（收尾协议同
-- test_multi_clock.lua 先例）。
--
-- 用例组（§9 清单全覆盖）：
--   ① 静态守卫与加载隔离（清缓存加载实体后十键全 nil；恰 require 白名单扫描——shop
--      另加 txn_gate（shop-commit 批 2026-11-22 集成更新，与合同 §1 修订同批），
--      chest 同加 txn_gate）
--   ② content 自校验负例（价格≤0/空 price 表/limit≤0/未知键/形状错 → content_invalid）
--      与切片缺失 → 空集/容量 0（shop unknown_shop/unknown_item；chest_full）
--   ③ shop：offers 只读与声明序 / quote 判定次序（形状→unknown→量词三类 blocked）/
--      quote 不查余额 / buy 成功（余额扣+物品入+计数增、applied 透传、事件缓冲序=
--      提交序）/ buy 余额不足零改动零计数零事件 / buy 超限 purchase_limit /
--      sell 同事务原子与事件序 / 通知段监听器抛错→状态完整已提交+异常原值冒泡+
--      回执 committed=true,notified=false / sell not_sellable / sell 不足
--   ④ chest：set_capacity 严格性 / deposit 成功（事件序 inventory_changed→
--      chest_changed）/ deposit 各 blocked（unknown_item/not_storable/insufficient_
--      stock/stack_limit/chest_full，双端零改动零事件）/ withdraw 成功与 blocked /
--      原子性专项（notify 段监听器抛错→双端完整已提交+窗口复位+receipt=nil+无重放；
--      窗口双向重入 transact_reentry）
--   ⑤ 存档回环与坏档（chest 回环含 stack_limit 交叉核验；shop purchases 续用）

local H = require("tests.helpers")
local util = require("kernel.util")

------------------------------------------------------------------
-- 静态守卫工具（test_multi_clock.lua:50-106 同口径）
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

local function count_ev(list, name)
    local n = 0
    for _, v in ipairs(list) do
        if v == name then n = n + 1 end
    end
    return n
end

local function clear_list(list)
    for i = 1, #list do list[i] = nil end
end


clear_cache()
local multi = require("kernel.multi.game")
local inventory_cap = require("kernel.multi.resources.inventory")
local wallet_cap = require("kernel.multi.resources.wallet")
local transact_cap = require("kernel.multi.resources.transact")
local txn_gate = require("kernel.multi.resources.txn_gate")
local shop_cap = require("kernel.multi.resources.shop")
local chest_cap = require("kernel.multi.resources.chest")

------------------------------------------------------------------
-- 内容与装配助手（注册序 §2：inventory、wallet → transact → shop；inventory → chest）
------------------------------------------------------------------

local CONTENT = {
    wallet = { currencies = { coin = 1000, gem = 50 } },
    inventory = { items = {
        potion = { name = "药水", stack_limit = 10 },
        sword = { name = "剑" },
        relic = { name = "遗物", stack_limit = 1 },
    } },
    shop = {
        shops = {
            general = { products = {
                { item = "potion", price = { coin = 30, gem = 2 } },
                { item = "sword", price = { coin = 200 }, purchase_limit = 2 },
                { item = "relic", price = { gem = 10 } },
            } },
        },
        sell = {
            potion = { currency = "coin", unit_price = 15 },
            sword = { currency = "coin", unit_price = 90 },
            relic = { currency = "gem", unit_price = 0 }, -- 0=不可售
        },
    },
    chest = { capacity = 5, excluded = { relic = true } },
}

local function new_session(game_id, content, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = {
            inventory_cap.def(),
            wallet_cap.def(),
            transact_cap.def(),
            shop_cap.def(),
            chest_cap.def(),
        },
        content = content or CONTENT,
        listeners = listeners,
    }
end


H.test("① 静态守卫与加载隔离：十键全 nil；恰 require 白名单", function()
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        H.falsy(package.loaded[name] ~= nil,
            "加载 shop/chest/资源族/game 后被禁 legacy 模块 " .. name .. " 不得出现")
    end
    -- shop-commit 批 2026-11-22 集成更新（SHOP-COMMIT-HANDOFF.md §2.1）：shop 只读
    -- 复用 txn_gate 公开查询 active/receipt（buy 抛错路径按明确提交回执判定提交与否，
    -- 写入面仍专属 transact:run 与 chest 转移）——白名单由恰二模块扩为恰三模块，
    -- 镜像下行 chest 行；新白名单另由 tests/test_shop_commit.lua ① 冻结守卫。
    scan_requires(read_source("kernel/multi/resources/shop.lua"),
        { "kernel.util", "kernel.multi.session_state",
          "kernel.multi.resources.txn_gate" }, "shop.lua")
    scan_requires(read_source("kernel/multi/resources/chest.lua"),
        { "kernel.util", "kernel.multi.session_state",
          "kernel.multi.resources.txn_gate" }, "chest.lua")
    -- 实体可装配（注册序 §2 样例）。
    local game = new_session("smoke")
    H.truthy(type(game:capability("shop"):offers("general")) == "table", "shop handle 在场")
    H.eq(5, game:capability("chest"):capacity(), "chest handle 在场（容量 5）")
end)

H.test("② content 自校验负例 → content_invalid；切片缺失 → 空集/容量 0", function()
    local function bad(mutate, where, expect)
        local content = util.deepcopy(CONTENT)
        mutate(content)
        local ok, err = pcall(new_session, "bad-" .. where, content)
        H.falsy(ok, where .. "：坏 content 必须装配失败")
        H.truthy(type(err) == "table" and err.code == "content_invalid",
            where .. "：应 content_invalid，实际 " .. tostring(err))
        H.truthy(type(err) == "table" and type(err.message) == "string"
            and string.find(err.message, expect, 1, true) ~= nil,
            where .. "：消息应含「" .. expect .. "」，实际 "
                .. tostring(type(err) == "table" and err.message or err))
    end
    -- shop 负例（§9：价格≤0/空 price 表/limit≤0/未知键）。
    bad(function(c) c.shop.shops.general.products[1].price.coin = 0 end,
        "shop价格0", "price")
    bad(function(c) c.shop.shops.general.products[1].price.coin = -5 end,
        "shop价格负", "price")
    bad(function(c) c.shop.shops.general.products[1].price = {} end,
        "shop空price表", "price")
    bad(function(c) c.shop.shops.general.products[2].purchase_limit = 0 end,
        "shop limit 0", "purchase_limit")
    bad(function(c) c.shop.shops.general.products[1].type = "consumable" end,
        "shop商品未知键", "未知键")
    bad(function(c) c.shop.mystery = 1 end, "shop切片未知键", "未知键")
    bad(function(c) c.shop.sell.potion.currency = "" end,
        "shop sell 币种空", "currency")
    bad(function(c) c.shop.sell.sword.unit_price = -1 end,
        "shop sell 单价负", "unit_price")
    bad(function(c) c.shop.shops.general.products = "x" end,
        "shop products 非数组", "products")
    -- chest 负例（§3 形状：容量越界/禁存清单形状）。
    bad(function(c) c.chest.capacity = -1 end, "chest容量负", "capacity")
    bad(function(c) c.chest.capacity = 1.5 end, "chest容量非整数", "capacity")
    bad(function(c) c.chest.excluded = { relic = 1 } end,
        "chest excluded 标记非 true", "true")
    -- 切片缺失：shop 空集（运行期 unknown_shop/unknown_item fail）。
    local game = new_session("no-slice", {
        wallet = CONTENT.wallet, inventory = CONTENT.inventory, chest = CONTENT.chest,
    })
    H.expect_error_code("unknown_shop", game:capability("shop").offers,
        game:capability("shop"), "general")
    H.expect_error_code("unknown_item", game:capability("shop").sell_price,
        game:capability("shop"), "potion")
    -- chest 切片缺失 → 容量 0 → 存入全 blocked（chest_full）。
    local game2 = new_session("no-chest", {
        wallet = CONTENT.wallet, inventory = CONTENT.inventory, shop = CONTENT.shop,
    })
    local chest2 = game2:capability("chest")
    H.eq(0, chest2:capacity(), "切片缺失容量 0")
    game2:capability("inventory"):add("sword", 1)
    local res = chest2:deposit("sword", 1)
    H.falsy(res.success, "容量 0 存入应 blocked")
    H.eq("chest_full", res.code, "容量 0 → chest_full")
end)


H.test("③ shop：offers 声明序/quote 判定次序与不查余额/buy 全链/通知异常完整提交/sell", function()
    local events = {}
    local game = new_session("shop-main", nil, { function(ev) events[#events + 1] = ev end })
    local shop = game:capability("shop")
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    -- offers：声明序 + purchased/remaining_limit 冻结公式；只读零事件。
    local view = shop:offers("general")
    H.eq("potion,sword,relic", view.products[1].item .. "," .. view.products[2].item
        .. "," .. view.products[3].item, "offers 声明序")
    H.eq(2, view.products[2].purchase_limit, "限购声明透出")
    H.eq(2, view.products[2].remaining_limit, "未购时 remaining=limit-purchased=2")
    H.truthy(view.products[1].remaining_limit == nil, "不限购 remaining=nil")
    H.eq(0, #events, "offers 纯只读零事件")
    -- quote 判定次序：形状 → unknown_shop → unknown_product → currency_not_offered
    -- → price_overflow → purchase_limit。
    H.expect_error_code("invalid_argument", shop.quote, shop, "general", 0, 1)
    H.expect_error_code("invalid_argument", shop.quote, shop, "general", 1, 0)
    H.expect_error_code("unknown_shop", shop.quote, shop, "nope", 1, 1)
    H.expect_error_code("unknown_product", shop.quote, shop, "general", 99, 1)
    local res_nc = shop:quote("general", 3, 1, "coin")
    H.eq("currency_not_offered", res_nc.code, "relic 未以 coin 标价")
    local res_of = shop:quote("general", 2, 9007199254740992)
    H.eq("price_overflow", res_of.code, "unit*qty 越整数安全上限")
    local res_pl = shop:quote("general", 2, 3)
    H.eq("purchase_limit", res_pl.code, "quantity 超限购")
    -- quote 不查钱包余额（C# Open 同口径）：余额 1000 coin，报价 100×30=3000 仍成功。
    local res_q = shop:quote("general", 1, 100)
    H.truthy(res_q.success == true and res_q.quote.total == 3000,
        "quote 不查余额（total=3000 > 余额 1000）")
    H.eq(0, #events, "quote 纯只读零事件")
    -- buy 成功：扣 gem 4、入 potion 2、计数增、applied 透传、事件缓冲序=提交序。
    local res_b = shop:buy("general", 1, 2, "gem")
    H.truthy(res_b.success == true, "buy 成功")
    H.eq(46, wallet:balance("gem"), "扣款 gem 50→46")
    H.eq(2, inv:count("potion"), "入包 potion 2")
    H.truthy(res_b.applied ~= nil and res_b.applied.charged.gem == 4
        and res_b.applied.granted_items.potion == 2, "applied 透传")
    H.eq("wallet_changed,inventory_changed,item_acquired",
        table.concat(events, ","), "buy 事件缓冲序=提交序（charge→grant_items）")
    H.eq(2, shop:offers("general").products[1].purchased, "purchased 计数=2")
    -- buy 余额不足：零改动零计数零事件（sword 有限购，purchase_limit 属商店侧
    -- 量词先于 transact 预检——余额不足须用不限购商品直达事务预检）。
    local before_events = #events
    local res_poor = shop:buy("general", 1, 100)
    H.falsy(res_poor.success, "余额不足应 blocked")
    H.eq("insufficient_wallet", res_poor.code, "insufficient_wallet")
    H.eq(1000, wallet:balance("coin"), "余额零改动")
    H.eq(0, inv:count("sword"), "库存零改动")
    H.eq(0, shop:offers("general").products[2].purchased, "计数零改动")
    H.eq(before_events, #events, "业务失败零事件")
    -- buy 超限：limit 2。
    H.truthy(shop:buy("general", 2, 2).success == true, "buy sword ×2 恰限")
    clear_list(events)
    local res_over = shop:buy("general", 2, 1)
    H.eq("purchase_limit", res_over.code, "剩余 0 再买 → purchase_limit")
    H.eq(0, #events, "超限 blocked 零事件")
    H.eq(0, shop:offers("general").products[2].remaining_limit, "remaining_limit=0")
    -- sell：扣物+加币同事务原子；事件序 wallet_changed→inventory_changed
    -- （transact 提交序 charge→grant_currencies→remove_items→grant_items）。
    clear_list(events)
    local res_s = shop:sell("potion", 2)
    H.truthy(res_s.success == true, "sell 成功")
    H.eq(630, wallet:balance("coin"), "加币（1000 - sword×2 扣 400 + 30）")
    H.eq(0, inv:count("potion"), "扣物 potion 0（2 买-2 卖）")
    H.truthy(res_s.applied.granted_currencies.coin == 30
        and res_s.applied.removed_items.potion == 2, "sell applied 透传")
    H.eq("wallet_changed,inventory_changed", table.concat(events, ","),
        "sell 事件序（grant_currencies 先于 remove_items 提交）")
    -- sell 通知段监听器抛错：状态完整已提交、异常原值冒泡、回执 committed=true。
    local boom = { tag = "sentinel" }
    game:on_event(function(ev)
        if ev == "wallet_changed" then error(boom, 0) end
    end)
    inv:add("potion", 3)
    local before_coin = wallet:balance("coin")
    local ok_s, err_s = pcall(shop.sell, shop, "potion", 2)
    H.falsy(ok_s, "通知段异常使 sell 冒泡失败")
    H.truthy(err_s == boom, "通知段异常原值冒泡（恒等）")
    H.eq(before_coin + 30, wallet:balance("coin"), "异常后加币已提交")
    H.eq(1, inv:count("potion"), "异常后扣物已提交（3-2）")
    local receipt_s = txn_gate.receipt(game._state)
    H.truthy(type(receipt_s) == "table" and receipt_s.committed == true
        and receipt_s.notified == false,
        "回执 committed=true,notified=false（通知未完成，恢复语义输入）")
    H.falsy(txn_gate.active(game._state), "窗口已复位")
    -- sell not_sellable / unknown_item / insufficient_stock。
    H.eq(0, shop:sell_price("relic"), "unit_price=0 → sell_price 0")
    local res_ns = shop:sell("relic", 1)
    H.eq("not_sellable", res_ns.code, "0 单价 → not_sellable")
    H.expect_error_code("unknown_item", shop.sell_price, shop, "ghost")
    local res_is = shop:sell("sword", 5)
    H.eq("insufficient_stock", res_is.code, "未持有足够 sword → 事务预检 blocked")
end)

H.test("④ chest：set_capacity 严格性/deposit 全链与各 blocked/withdraw/原子性/双向重入", function()
    local events = {}
    local game = new_session("chest-main", nil, { function(ev) events[#events + 1] = ev end })
    local chest = game:capability("chest")
    local inv = game:capability("inventory")
    -- set_capacity 严格性（[0,2^53-1] 整数）。
    H.expect_error_code("invalid_argument", chest.set_capacity, chest, -1)
    H.expect_error_code("invalid_argument", chest.set_capacity, chest, 1.5)
    H.expect_error_code("invalid_argument", chest.set_capacity, chest, "3")
    H.expect_error_code("invalid_argument", chest.set_capacity, chest, 2^53)
    chest:set_capacity(3)
    H.eq(3, chest:capacity(), "set_capacity 生效")
    -- deposit 成功：玩家扣+箱入+事件序 inventory_changed→chest_changed。
    inv:add("potion", 5)
    clear_list(events)
    local res_d = chest:deposit("potion", 3)
    H.truthy(res_d.success == true, "deposit 成功")
    H.eq(2, inv:count("potion"), "玩家扣减 5→2")
    H.eq("potion", chest:stored_view()[1].id, "箱内条目 id")
    H.eq(3, chest:stored_view()[1].count, "箱内条目 count")
    H.eq(3, chest:stored_count(), "stored_count 按件计")
    H.eq("inventory_changed,chest_changed", table.concat(events, ","),
        "deposit 通知序 inventory_changed→chest_changed")
    -- deposit 各 blocked：双端零改动零事件（判定次序冻结）。
    local function snapshot_state()
        return inv:count("potion") .. "/" .. chest:stored_count()
    end
    local function expect_blocked(fn, code, where)
        local before_e, before_s = #events, snapshot_state()
        local res = fn()
        H.falsy(res.success, where .. " 应 blocked")
        H.eq(code, res.code, where .. " → " .. code)
        H.eq(before_e, #events, where .. "：零事件")
        H.eq(before_s, snapshot_state(), where .. "：双端零改动")
    end
    expect_blocked(function() return chest:deposit("ghost", 1) end,
        "unknown_item", "未声明物品 deposit")
    expect_blocked(function() return chest:deposit("relic", 1) end,
        "not_storable", "禁存清单 deposit")
    expect_blocked(function() return chest:deposit("potion", 99) end,
        "insufficient_stock", "库存不足 deposit")
    inv:add("potion", 6) -- 玩家 2→8：越过 insufficient_stock 才能直达 stack_limit
    expect_blocked(function() return chest:deposit("potion", 8) end,
        "stack_limit", "箱内 3+8>10（stack_limit 先于 chest_full）")
    inv:add("sword", 10)
    expect_blocked(function() return chest:deposit("sword", 3) end,
        "chest_full", "存 3+3>容量 3")
    -- withdraw 成功：箱扣+玩家加+事件序 inventory_changed→item_acquired→chest_changed。
    clear_list(events)
    local res_w = chest:withdraw("potion", 2)
    H.truthy(res_w.success == true, "withdraw 成功")
    H.eq(10, inv:count("potion"), "玩家 8+2=10")
    H.eq(1, chest:stored_count(), "箱 3-2=1")
    H.eq("inventory_changed,item_acquired,chest_changed", table.concat(events, ","),
        "withdraw 通知序 inventory_changed→item_acquired→chest_changed")
    -- withdraw blocked。
    expect_blocked(function() return chest:withdraw("ghost", 1) end,
        "unknown_item", "未声明物品 withdraw")
    expect_blocked(function() return chest:withdraw("relic", 1) end,
        "insufficient_stock", "箱内无 relic")
    expect_blocked(function() return chest:withdraw("potion", 1) end,
        "stack_limit", "玩家满堆 10+1>10（insufficient_stock 先于 stack_limit）")
    -- 原子性专项：notify 段监听器抛错 → 双端完整已提交 + 窗口复位 + receipt=nil。
    local boom = { tag = "chest-boom" }
    game:on_event(function(ev)
        if ev == "inventory_changed" then error(boom, 0) end
    end)
    local ok_d, err_d = pcall(chest.deposit, chest, "sword", 1)
    H.falsy(ok_d, "通知段异常使 deposit 冒泡失败")
    H.truthy(err_d == boom, "异常原值冒泡（恒等）")
    H.eq(9, inv:count("sword"), "玩家扣减已提交（10-1）")
    H.eq(2, chest:stored_count(), "箱入已提交（1+1）")
    H.falsy(txn_gate.active(game._state), "窗口复位")
    H.falsy(txn_gate.receipt(game._state) ~= nil,
        "chest 转移不写回执：receipt 为 nil（begin 清回执为已披露副作用）")
    -- 无重放：deposit 未送达的 chest_changed 不在下一次转移补送。
    local game5 = new_session("chest-continue")
    local chest5 = game5:capability("chest")
    local inv5 = game5:capability("inventory")
    local seen5 = {}
    local disarm = false
    inv5:add("sword", 2) -- 先备库存（add 自身会发 inventory_changed，先于监听器注册）
    game5:on_event(function(ev)
        if ev == "inventory_changed" and disarm == false then
            disarm = true -- 仅首次抛错（模拟通知段首回调异常）
            error({ tag = "once" }, 0)
        end
        seen5[#seen5 + 1] = ev
    end)
    local ok_x = pcall(chest5.deposit, chest5, "sword", 1) -- 通知段首回调抛错
    H.falsy(ok_x, "首次转移通知段异常")
    H.eq(0, count_ev(seen5, "chest_changed"),
        "异常中止通知流：deposit 的 chest_changed 未送达")
    clear_list(seen5)
    H.truthy(chest5:withdraw("sword", 1).success == true, "下一次转移正常")
    H.eq(1, count_ev(seen5, "chest_changed"),
        "无重放：仅本次转移的事件（deposit 未送达缓冲不补送）")
    -- 窗口双向重入（transact_reentry）。
    local game6 = new_session("chest-reentry-a")
    local chest6 = game6:capability("chest")
    local transact6 = game6:capability("transact")
    game6:capability("inventory"):add("sword", 5)
    game6:on_event(function(ev)
        if ev == "wallet_changed" then chest6:deposit("sword", 1) end -- 不捕获
    end)
    local ok_a, err_a = pcall(transact6.run, transact6,
        { charge = { coin = 10 }, grant_items = { potion = 1 } })
    H.falsy(ok_a, "(a) transact 通知回调内 chest 转移应失败")
    H.truthy(type(err_a) == "table" and err_a.code == "transact_reentry",
        "(a) transact_reentry，实际 " .. tostring(err_a))
    -- (b) chest 转移通知回调内 transact:run → transact_reentry。
    local game7 = new_session("chest-reentry-b")
    local chest7 = game7:capability("chest")
    local transact7 = game7:capability("transact")
    game7:capability("inventory"):add("sword", 3)
    game7:on_event(function(ev)
        if ev == "chest_changed" then
            transact7:run({ charge = { coin = 1 } }) -- 不捕获
        end
    end)
    local ok_b, err_b = pcall(chest7.deposit, chest7, "sword", 1)
    H.falsy(ok_b, "(b) chest 通知回调内 transact:run 应失败")
    H.truthy(type(err_b) == "table" and err_b.code == "transact_reentry",
        "(b) transact_reentry，实际 " .. tostring(err_b))
    H.eq(1, chest7:stored_count(), "(b) chest 状态保持完整已提交")
    -- (c) chest 转移通知回调内直接变更 inventory → check_mutation 拦截。
    local game8 = new_session("chest-reentry-c")
    local chest8 = game8:capability("chest")
    local inv8 = game8:capability("inventory")
    inv8:add("sword", 3)
    game8:on_event(function(ev)
        if ev == "chest_changed" then inv8:add("potion", 1) end -- 不捕获
    end)
    local ok_c, err_c = pcall(chest8.deposit, chest8, "sword", 1)
    H.falsy(ok_c, "(c) chest 通知回调内直接变更应失败")
    H.truthy(type(err_c) == "table" and err_c.code == "transact_reentry",
        "(c) transact_reentry，实际 " .. tostring(err_c))
end)

H.test("⑤ 存档回环与坏档：chest 回环（含 stack_limit 交叉核验）+ shop purchases 续用", function()
    local game = new_session("loop-main")
    local chest = game:capability("chest")
    game:capability("inventory"):add("potion", 6)
    chest:deposit("potion", 4)
    local record = game:save()
    -- 坏档逐条（multi.restore 层 save_invalid）。
    local function broken(mutate)
        local r = game:save()
        mutate(r.sections.chest.data)
        return r
    end
    local restore_opts = { capabilities = {
        inventory_cap.def(), wallet_cap.def(), transact_cap.def(),
        shop_cap.def(), chest_cap.def(),
    }, content = CONTENT }
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.capacity = -2 end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.entries = "x" end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.entries = { { id = "potion", count = 0 } } end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.entries = { { id = "potion", count = 11 } } end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.entries = { { id = "potion", count = 1 }, { id = "potion", count = 1 } } end),
        restore_opts)
    -- 回环：restore 新会话 capacity/entries 续用。
    local game2 = multi.restore(record, restore_opts)
    local chest2 = game2:capability("chest")
    H.eq(5, chest2:capacity(), "恢复 capacity")
    H.eq(4, chest2:stored_count(), "恢复 entries")
    H.eq("potion", chest2:stored_view()[1].id, "恢复条目 id")
    chest2:withdraw("potion", 1)
    H.eq(3, chest2:stored_count(), "恢复后可继续转移")
    -- shop purchases 回环：buy → save → restore → 计数续用（限购仍有效）。
    local game3 = new_session("loop-shop")
    local shop3 = game3:capability("shop")
    shop3:buy("general", 2, 2) -- sword 恰限购 2
    local record3 = game3:save()
    local game4 = multi.restore(record3, restore_opts)
    local shop4 = game4:capability("shop")
    H.eq(2, shop4:offers("general").products[2].purchased, "恢复 purchased=2")
    H.eq(0, shop4:offers("general").products[2].remaining_limit, "恢复 remaining=0")
    local res_again = shop4:buy("general", 2, 1)
    H.eq("purchase_limit", res_again.code, "恢复后限购仍有效")
    -- shop 坏档（purchases 形状/值域）。
    local function broken_shop(mutate)
        local r = game3:save()
        mutate(r.sections.shop.data)
        return r
    end
    H.expect_error_code("save_invalid", multi.restore, broken_shop(function(d)
        d.purchases = "x" end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken_shop(function(d)
        d.purchases["general|2|sword"] = -1 end), restore_opts)
end)

H.test("⑥ 通知时新次数契约（shop-commit 批 2026-11-22 集成增强并记录，"
    .. "SHOP-COMMIT-HANDOFF.md §1/§2.3）：buy 首个通知回调即见递增后计数与完整一致资源；"
    .. "通知异常计数与资源一起完整保留", function()
    -- 旧时序缺陷（修复前）：purchases 在 transact:run（含通知段）返回后才递增——通知
    -- 段回调内读得旧值，首回调抛错则资源已提交而计数未记。新契约：计数先于 run 递增
    -- （shop.lua:561-566），首个通知回调即见「计数+资源」一致新态；run 抛错只读
    -- txn_gate.receipt 明确回执判定保持/还原（shop.lua:567-578），不凭异常类型猜测。
    -- (a) 首个通知回调内同步读：purchased 已递增（旧时序此处=0），余额/库存同刻完整。
    local seen_first
    local game
    game = new_session("notify-count", nil, { function(ev)
        if seen_first == nil then
            seen_first = {
                event = ev,
                purchased = game:capability("shop"):offers("general").products[1].purchased,
                coin = game:capability("wallet"):balance("coin"),
                potion = game:capability("inventory"):count("potion"),
            }
        end
    end })
    local shop = game:capability("shop")
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    H.truthy(shop:buy("general", 1, 3, "coin").success == true, "buy potion ×3 成功")
    H.truthy(seen_first ~= nil, "通知回调已执行")
    H.eq("wallet_changed", seen_first.event, "首个通知回调=charge 缓冲事件")
    H.eq(3, seen_first.purchased, "首通知即见新次数 3（旧时序此处=0——缺陷回归核心断言）")
    H.eq(910, seen_first.coin, "首通知余额已扣（1000-3×30）——资源同刻完整一致")
    H.eq(3, seen_first.potion, "首通知物品已入")
    -- (b) 通知段异常：异常原值恒等冒泡，计数与资源一起完整保留（可存读继续）、
    --     回执 committed=true/notified=false、窗口复位（判定=回执，非异常类型）。
    local boom = { tag = "shop-chest-notify-count" }
    game:on_event(function() error(boom, 0) end)
    local ok_b, err_b = pcall(shop.buy, shop, "general", 1, 2)
    H.falsy(ok_b, "通知段异常使 buy 冒泡失败")
    H.truthy(err_b == boom, "异常原值恒等冒泡")
    H.eq(5, shop:offers("general").products[1].purchased, "异常后计数保留（3+2=5）")
    H.eq(850, wallet:balance("coin"), "异常后扣款已提交（910-60）")
    H.eq(5, inv:count("potion"), "异常后入包已提交（3+2=5）——次数与资源完整一致")
    local receipt_b = txn_gate.receipt(game._state)
    H.truthy(type(receipt_b) == "table" and receipt_b.committed == true
        and receipt_b.notified == false, "回执 committed=true,notified=false")
    H.falsy(txn_gate.active(game._state), "窗口已复位")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-SHOP-CHEST PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
