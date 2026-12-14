-- kernel/multi/resources/shop.lua -- 可选商店能力（shop-chest 批 S1，独占新文件）。
-- 合同：lua-rpg/.zcode/shop-chest-contract.md（GLM 并行批 2026-11-22）。本文件实现其
--   §2（def 工厂、requires 与注册时序）/ §3（content 切片自校验与私有状态）/
--   §4（shop handle 冻结 API）/ §6（存档回调），并遵守 §0/§1 共同硬约束。
-- §2 def 冻结形状：shop.def() -> { name="shop", version=1,
--   requires={"inventory","wallet","transact"}, setup(ctx)->handle }。
--   注册序样例：inventory、wallet → transact → shop（requires 引用未注册名注册期
--   fail("unknown_capability") 兜底，capability.lua:93-96；setup_order 依赖先行，
--   capability.lua:128-175）。setup(ctx) 经 ctx.capability 取依赖 handle：shop 运行期
--   唯一直接依赖为 transact handle——buy/sell 全部原样委托 transact:run，扣款/入包/
--   扣物/发币由 transact 三段经被调能力完成（inventory/wallet 由 transact 自取，shop
--   不重复持有其 handle，§4）；setup 清节即幂等（inventory.lua:170-174 先例）。
-- §3 content.shop 切片：shops = { [shop_id] = { products = { { item=非空串,
--   price={ [币名]=正整数 }（≥1 个币种，多币种并存），purchase_limit=正整数或 nil
--   （nil=不限购） }... } } } + sell = { [item_id]={ currency=非空串,
--   unit_price=整数∈[0,2^53-1] } } 或 nil（0=不可售）；切片或 content.shop 缺失 →
--   空商店集+空可售集（运行期 unknown_shop / unknown_item，对齐 inventory.lua:97-99
--   缺失面）；形状错 fail("content_invalid"，消息含字段名与实际值，风格
--   inventory.lua:90-143；冻结键（shops/sell、products、item/price/purchase_limit、
--   currency/unit_price）之外的未知键一并拒绝，§9 负例"未知键"）；setup 即白名单
--   深拷贝快照（§2.8），宿主事后改 content 不影响已 setup 会话；跨切片不校验
--   （sell.currency 是否已声明、product.item 是否 inventory 已声明均不 setup 校验，
--   运行期 transact 预检 unknown_currency/unknown_item blocked 兜底）。
-- §3 私有节（session_state.section_data 懒建）："shop"={ purchases={ [purchase_key]=
--   整数≥0 } }，purchase_key = shop_id .. "|" .. product_index .. "|" .. item_id
--   （C# ShopService.cs:181-182 对齐）。
-- §4 handle 冻结 API（冒号/点号归一，inventory.lua:189-201 先例；只读查询零门闩、
--   可重入含事务窗口在途；判定次序冻结 = 形状 → 未知 → 量词（§1/§2.10）；未知定义
--   响亮 fail（unknown_shop/unknown_product/unknown_item），绝不以 blocked 真值表
--   冒充查询 false）：
--   offers（声明序视图、purchased、remaining_limit=max(0,limit-purchased) 或 nil
--   （C# :134-137 对齐）、unknown_shop fail）；
--   quote（invalid_argument → unknown_shop → unknown_product → currency_not_offered
--   blocked → price_overflow blocked（unit*qty>2^53-1，C# checked :69 对齐）→
--   purchase_limit blocked（C# :64-67 对齐）；currency 缺省=price 键集字节序首个
--   （通用化 C# DefaultCurrencyKind :208-209）；不查钱包余额；纯只读零改动）；
--   buy（判定次序同 quote，全过后组 plan={charge,grant_items} 原样委托 transact:run
--   三段冻结——预检段全量复核（余额不足 insufficient_wallet / 未知物品 unknown_item /
--   堆叠 stack_limit）→ 提交段 charge→grant_items 先扣后加 → 通知段缓冲事件统一送达
--   （resources-contract.md §3.5，transact.lua:446-470）。
--   shop-commit 批（2026-11-22，SHOP-COMMIT-HANDOFF.md）：购买次数与资源一起完整
--   提交后才通知——计数先于 run 递增（首个通知回调即可见新次数，杜绝旧「run 返回后
--   才递增」在通知段抛错时资源已提交而次数未记的绕限购窗口）；run 未提交则计数还原：
--   run 返回 blocked（预检业务失败零改动零事件）→ 按返回值还原；run 抛错 → 只读查询
--   明确提交回执 txn_gate.receipt（committed=true=提交段已完成，计数与资源一起保持
--   完整已提交、可存读继续；committed=false=提交段内部错误已按快照回滚/业务失败，
--   计数还原；无回执=run 未起跑，计数还原）——提交与否只看回执，不凭异常类型猜测，
--   异常值原样重抛（error(res,0) 不改形）；窗口在途（外层事务通知段栈内）→ 不递增
--   不清外层回执，保持旧 transact_reentry 冒泡行为。还原=递增前原值回写（纯整数，
--   不可失败）；成功透传 res.applied；禁向 plan 添加任何新键（PLAN_KEYS 冻结四键，
--   transact.lua:99-101/159-163）、禁不经 transact:run 手工扣款/入包）；
--   sell_price（未声明 fail("unknown_item")，严格性镜像 inventory:stack_limit
--   inventory.lua:264-278；unit_price=0 → 0=不可售，C# GetSellPrice :124-128 口径）；
--   sell（形状 → unknown_item → not_sellable blocked（unit_price=0，C# :88-91「不能
--   出售」对齐）→ price_overflow blocked（总价越 2^53-1）→ 组 plan={remove_items,
--   grant_currencies} 原样委托 transact:run——扣物+加币同事务原子，修复 C# Sell
--   「先删后加银」非原子序（ShopService.cs:101-118）；成功透传 res.applied）。
-- shop 自身零事件（§4：charge/grant 的 wallet_changed/inventory_changed/item_acquired
--   均由 transact 提交段经被调能力发出）；事务仍全部经 transact handle，shop 不调用
--   txn_gate 写入面（begin/mark_*/cancel/notify 专属 transact:run 与 chest 转移，
--   shop-chest-contract.md §5 回执边界同款）——本批新增只读依赖 txn_gate 模块级共件
--   （active/receipt 两查询，story_resources.lua:402/259 与 mud_resources.lua:34-40
--   先例），用于 buy 异常路径按明确提交回执判定提交与否（shop-chest-contract.md §1
--   「shop 不需要 txn_gate」 whitelist 行由此批失效，精确更新归集成者，
--   SHOP-COMMIT-HANDOFF.md §2）。
-- trade-load-guard 批（2026-11-22，TRADE-LOAD-GUARD-HANDOFF.md）：状态重载写入口
--   load_data 加事务窗口守卫——只读复用 txn_gate.active 公开查询（txn_gate.lua:64-66，
--   写入面 begin/mark_*/cancel/notify 仍专属 transact:run 与 chest 转移，shop 零触碰）：
--   目标会话窗口在途（提交段/通知段）→ fail("transact_reentry")。动机=缺陷实证：通知
--   段栈内 load_data 清-重填会把购买限购计数整体清零（重买绕过 purchase_limit）；
--   守卫先于形状校验（wallet grant/spend 的 check_mutation 入口纪律同款，
--   wallet.lua:209-210/243-244），无窗口零行为变化——恢复期正常 load、单独调用合法、
--   跨会话目标无窗口不受限（弱键窗口表按会话隔离，txn_gate.lua:44）；提交段拒绝论证
--   见 load_data 处注释（事务提交段不回调 shop）。buy 的 active 窗口守卫
--   （shop-commit 批）不变。
-- §6 存档回调（签名对齐 save_sections.lua:127/221/253，冒号/点号归一）：
--   save_data -> { purchases=按键字节序组包 }（每次新建表，无别名泄漏）；
--   validate(data, content) -> nil 或坏档消息（data 非表 / purchases 非表 / 键非非空串 /
--   值非整数∈[0,2^53-1]，消息含字段名与实际值；键先逐键拦截再字节序迭代，保证首个
--   失败跨宿主可复现——transact.lua:123-138 同法）；load_data(state, data) 清-重填
--   （transact.lua:502-518 先例；trade-load-guard 批：目标会话窗口在途明确拒绝
--   transact_reentry，见上文批注）。
-- 通用性（§1 零专名 §2.1）：商店/商品/币种集合全部由宿主 content 声明，代码与消息零
--   游戏专名；不写 state.output（§2.7）；模块级零可变共享状态（def() 每次新表，
--   setup 每次新闭包）。
-- 数值边界（§1 §2.3）：全部金额/数量 ∈ [0, 2^53-1] 整数；quote/sell 总价越界
--   blocked("price_overflow")；无声明限购时购买计数以整数上限兜底（purchase_limit
--   量词环节内同码同序，不引入新判定码、不改变冻结次序；有声明限购时 purchased ≤
--   limit ≤ 2^53-1 由 purchase_limit 量词天然保证）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
-- 事务原子性门闩（资源族模块级共件，chest.lua:70-73/story_resources.lua:60 先例；
-- shop-commit 批 2026-11-22：只读使用 active/receipt 两查询——buy 异常路径按明确
-- 提交回执判定提交与否，不凭异常类型猜测；写入面仍专属 transact:run，shop 不触碰）。
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "shop"
local MAX_SAFE = 2^53 - 1 -- 整数安全上限（§2.3；Defold Lua 数值为 double，2^53-1 内精确）

------------------------------------------------------------------
-- 结果构造（对齐 transact.lua:84-92 的 result/blocked 形状，§1 result 形状不变更）
------------------------------------------------------------------

local function result(success, outcome, message)
    return { success = success, outcome = outcome, message = message, lines = { message } }
end

local function blocked(code, message)
    local res = result(false, "blocked", message)
    res.code = code
    return res
end

-- 实际值文本（消息契约：含字段名与实际值；整数用 %.0f，避免 tostring 的 %.14g 把
-- 大整数转成科学计数法；风格对齐 inventory.lua:76-84）。
local function show(value)
    if type(value) == "string" then
        return string.format("「%s」", value)
    end
    if type(value) == "number" and math.floor(value) == value then
        return string.format("%.0f", value)
    end
    return tostring(value)
end

-- 键名字节序数组（table.sort 即字节序，对齐 transact.lua:105-112 先例）。
-- 前提：map 的键已全部校验为字符串（混合类型键 table.sort 会抛裸错误，调用方须先行
-- 逐键拦截，同 transact.lua:123-138）。
local function sorted_keys(map)
    local keys = {}
    for key in pairs(map) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    return keys
end

------------------------------------------------------------------
-- content.shop 切片自校验与白名单快照（§3 / §2.8）
------------------------------------------------------------------

local function content_invalid(message)
    util.fail("content_invalid", message)
end

-- 冻结键外的未知键一律 content_invalid（§3 形状冻结 + §9 负例"未知键"）。
-- allowed 为键名数组（table.concat 只遍历数组部分，故用数组承载键名清单）。
local function expect_known_keys(map, where, allowed)
    local frozen = {}
    for _, name in ipairs(allowed) do
        frozen[name] = true
    end
    for key in pairs(map) do
        if not frozen[key] then
            content_invalid(string.format(
                "%s 含未知键 %s（冻结键仅 %s）。", where, show(key), table.concat(allowed, "/")))
        end
    end
end

-- 校验并构建 [币名]=正整数单价 白名单快照（≥1 个币种，多币种并存；§3）。
local function load_price(shop_id, index, def_price)
    if not util.is_table(def_price) then
        content_invalid(string.format(
            "content.shop.shops[%s].products[%d].price 应为表（币名=单价），实际 %s。",
            shop_id, index, show(def_price)))
    end
    local price = {}
    local count = 0
    for currency, unit in pairs(def_price) do
        if not util.is_nonempty_string(currency) then
            content_invalid(string.format(
                "content.shop.shops[%s].products[%d].price 的键（币名）应为非空字符串，实际 %s。",
                shop_id, index, show(currency)))
        end
        if not util.is_integer(unit) or unit < 1 or unit > MAX_SAFE then
            content_invalid(string.format(
                "content.shop.shops[%s].products[%d].price[\"%s\"] 应为 [1, %.0f] 内的正整数单价，实际 %s。",
                shop_id, index, currency, MAX_SAFE, show(unit)))
        end
        price[currency] = unit
        count = count + 1
    end
    if count < 1 then
        content_invalid(string.format(
            "content.shop.shops[%s].products[%d].price 应至少声明 1 个币种单价（空 price 表拒绝）。",
            shop_id, index))
    end
    return price
end

-- 返回 { shops={ [shop_id]={ products={ {item=,price=,purchase_limit=}...} } },
--        sell={ [item_id]={currency=,unit_price=} } } 白名单快照；content 或 content.shop
-- 缺失 → 空商店集+空可售集（§3）。前提：content 为表或 nil（setup 内先行归一）。
local function load_shop_slice(content)
    if content == nil then
        return { shops = {}, sell = {} }
    end
    local slice = content.shop
    if slice == nil then
        return { shops = {}, sell = {} }
    end
    if not util.is_table(slice) then
        content_invalid(string.format("content.shop 应为表，实际 %s。", show(slice)))
    end
    expect_known_keys(slice, "content.shop", { "shops", "sell" })

    -- shops：切片在场即必须为表（可为空表；缺失属形状错，对齐 inventory items 必填面）
    local shops = {}
    if not util.is_table(slice.shops) then
        content_invalid(string.format(
            "content.shop.shops 应为表（可为空表），实际 %s。", show(slice.shops)))
    end
    for shop_id, def_shop in pairs(slice.shops) do
        if not util.is_nonempty_string(shop_id) then
            content_invalid(string.format(
                "content.shop.shops 的键（商店 id）应为非空字符串，实际 %s。", show(shop_id)))
        end
        if not util.is_table(def_shop) then
            content_invalid(string.format(
                "content.shop.shops[%s] 应为表，实际 %s。", shop_id, show(def_shop)))
        end
        expect_known_keys(def_shop, string.format("content.shop.shops[%s]", shop_id),
            { "products" })
        if not util.is_array(def_shop.products) then
            local shown = type(def_shop.products) == "table" and "表（非数组）"
                or show(def_shop.products)
            content_invalid(string.format(
                "content.shop.shops[%s].products 应为数组（可为空数组，声明序即 offers 序），实际 %s。",
                shop_id, shown))
        end
        local products = {}
        for index, def_product in ipairs(def_shop.products) do
            if not util.is_table(def_product) then
                content_invalid(string.format(
                    "content.shop.shops[%s].products[%d] 应为表，实际 %s。",
                    shop_id, index, show(def_product)))
            end
            expect_known_keys(def_product,
                string.format("content.shop.shops[%s].products[%d]", shop_id, index),
                { "item", "price", "purchase_limit" })
            if not util.is_nonempty_string(def_product.item) then
                content_invalid(string.format(
                    "content.shop.shops[%s].products[%d].item 应为非空字符串，实际 %s。",
                    shop_id, index, show(def_product.item)))
            end
            if def_product.purchase_limit ~= nil
                    and not (util.is_integer(def_product.purchase_limit)
                        and def_product.purchase_limit >= 1
                        and def_product.purchase_limit <= MAX_SAFE) then
                content_invalid(string.format(
                    "content.shop.shops[%s].products[%d].purchase_limit 应为 [1, %.0f] 内"
                            .. "正整数或 nil（缺省不限购，越上限拒绝），实际 %s。",
                    shop_id, index, MAX_SAFE, show(def_product.purchase_limit)))
            end
            -- 白名单快照：只携带 item/price/purchase_limit（§2.8）
            products[index] = {
                item = def_product.item,
                price = load_price(shop_id, index, def_product.price),
                purchase_limit = def_product.purchase_limit,
            }
        end
        shops[shop_id] = { products = products }
    end

    -- sell：nil 允许（缺省空可售集）；在场则必须为表（可为空表）
    local sell = {}
    if slice.sell ~= nil then
        if not util.is_table(slice.sell) then
            content_invalid(string.format(
                "content.shop.sell 应为表或 nil，实际 %s。", show(slice.sell)))
        end
        for item_id, def_sell in pairs(slice.sell) do
            if not util.is_nonempty_string(item_id) then
                content_invalid(string.format(
                    "content.shop.sell 的键（物品 id）应为非空字符串，实际 %s。", show(item_id)))
            end
            if not util.is_table(def_sell) then
                content_invalid(string.format(
                    "content.shop.sell[%s] 应为表，实际 %s。", item_id, show(def_sell)))
            end
            expect_known_keys(def_sell, string.format("content.shop.sell[%s]", item_id),
                { "currency", "unit_price" })
            if not util.is_nonempty_string(def_sell.currency) then
                content_invalid(string.format(
                    "content.shop.sell[%s].currency 应为非空字符串，实际 %s。",
                    item_id, show(def_sell.currency)))
            end
            if not util.is_integer(def_sell.unit_price)
                    or def_sell.unit_price < 0 or def_sell.unit_price > MAX_SAFE then
                content_invalid(string.format(
                    "content.shop.sell[%s].unit_price 应为 [0, %.0f] 内整数（0=不可售），实际 %s。",
                    item_id, MAX_SAFE, show(def_sell.unit_price)))
            end
            -- 白名单快照：只携带 currency/unit_price（§2.8）
            sell[item_id] = { currency = def_sell.currency, unit_price = def_sell.unit_price }
        end
    end
    return { shops = shops, sell = sell }
end

------------------------------------------------------------------
-- def 工厂（§2；每次 def() 返回全新表，setup 每次调用构建全新快照与闭包，
-- 模块级无可变共享状态）
------------------------------------------------------------------

local M = {}

local function setup(ctx)
    util.expect(util.is_table(ctx), "shop setup 需要 ctx 表。")
    util.expect(type(ctx.capability) == "function", "shop setup 需要 ctx.capability 门面。")
    local session = ctx.state
    util.expect(util.is_table(session), "shop setup：ctx.state 应为会话状态表。")

    -- 依赖 handle（§2：setup_order 保证 inventory/wallet/transact 先行 setup，
    -- capability.lua:128-175；capabilities 数组缺任一依赖时注册期已
    -- fail("unknown_capability")，不会进入 setup。shop 运行期唯一经面 = transact
    -- handle：buy/sell 原样委托 transact:run 三段，扣款/入包/扣物/发币由被调能力完成）。
    local transact_handle = ctx.capability("transact")

    -- content 形如 { shop = {...} }：切片或 content.shop 缺失 → 空商店集+空可售集（§3）；
    -- restore 流程无 content 同样空集，purchases 由 load_data 回填（§6）。
    local content = ctx.content
    if content ~= nil then
        util.expect(util.is_table(content), "shop setup：ctx.content 应为表或 nil。")
    end
    local snapshot = load_shop_slice(content)
    local shops = snapshot.shops
    local sell = snapshot.sell

    -- 私有节（§3 懒建）：setup 清节即幂等（inventory.lua:170-174 先例）。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end
    section.purchases = {}

    local handle = {}

    -- 每次经 section_data 取节：不闭包持有节表，节被外部替换后仍读到新表
    -- （对齐 inventory.lua:180-186 先例）；并保证 purchases 映射在场。
    local function current_purchases()
        local sec = session_state.section_data(session, CAP_NAME)
        if not util.is_table(sec.purchases) then
            sec.purchases = {}
        end
        return sec.purchases
    end

    -- 调用约定归一（inventory.lua:189-201 先例：冒号/点号均可）。
    local function arg1(first, second)
        if first == handle then
            return second
        end
        return first
    end

    local function arg2(first, second, third)
        if first == handle then
            return second, third
        end
        return first, second
    end

    local function arg4(first, second, third, fourth, fifth)
        if first == handle then
            return second, third, fourth, fifth
        end
        return first, second, third, fourth
    end

    -- purchase_key（§3 冻结拼接序，C# ShopService.cs:181-182 对齐；product_index 为
    -- 1 基序号，合法值恒 ≤ 商品声明数，tostring 逐字节确定）。
    local function purchase_key(shop_id, product_index, item_id)
        return shop_id .. "|" .. product_index .. "|" .. item_id
    end

    -- remaining_limit = purchase_limit ~= nil and max(0, limit - purchased) or nil
    -- （§4 冻结公式，C# :134-137 对齐）。
    local function remaining_limit_of(product, purchased)
        if product.purchase_limit == nil then
            return nil
        end
        local remaining = product.purchase_limit - purchased
        if remaining < 0 then
            return 0
        end
        return remaining
    end

    local function get_shop(shop_id)
        local shop = shops[shop_id]
        if shop == nil then
            util.fail("unknown_shop", "商店未声明：" .. show(shop_id) .. "。")
        end
        return shop
    end

    local function get_sell_entry(item_id)
        local entry = sell[item_id]
        if entry == nil then
            util.fail("unknown_item", "物品未声明可售：" .. show(item_id) .. "。")
        end
        return entry
    end

    ------------------------------------------------------------------
    -- 判定次序公共段（§4 冻结：quote/buy 同序同码）
    -- 形状（invalid_argument）→ 未知（unknown_shop → unknown_product，响亮 fail）→
    -- 量词（currency_not_offered → price_overflow → purchase_limit，blocked）。
    ------------------------------------------------------------------

    -- 形状段（quote/buy 同参面：shop_id 非空串、product_index 整数≥1、quantity 整数≥1、
    -- currency 可选非空串，nil=缺省）。
    local function expect_purchase_shape(shop_id, product_index, quantity, currency)
        if not util.is_nonempty_string(shop_id) then
            util.fail("invalid_argument",
                "quote/buy 需要 shop_id（非空字符串），实际 " .. show(shop_id) .. "。")
        end
        if not util.is_integer(product_index) or product_index < 1 then
            util.fail("invalid_argument",
                "quote/buy 需要 product_index（整数≥1），实际 " .. show(product_index) .. "。")
        end
        if not util.is_integer(quantity) or quantity < 1 then
            util.fail("invalid_argument",
                "quote/buy 需要 quantity（整数≥1），实际 " .. show(quantity) .. "。")
        end
        if currency ~= nil and not util.is_nonempty_string(currency) then
            util.fail("invalid_argument",
                "quote/buy 需要 currency（非空字符串或 nil 缺省），实际 " .. show(currency) .. "。")
        end
    end

    -- 未知段 + 量词段：返回 quote 表（currency/unit_price/total/remaining_limit）或
    -- blocked result；第二返回值为商品表（供 buy 组 plan）。
    local function evaluate_purchase(shop_id, product_index, quantity, currency)
        -- 未知（先于量词，响亮 fail）
        local shop = get_shop(shop_id)
        local product = shop.products[product_index]
        if product == nil then
            util.fail("unknown_product", string.format(
                "商店%s无序号 %s 的商品（声明序共 %d 项）。", show(shop_id),
                show(product_index), #shop.products))
        end
        -- currency 缺省 = product.price 键集字节序首个（§4，通用化 C# DefaultCurrencyKind）
        local chosen = currency
        if chosen == nil then
            chosen = sorted_keys(product.price)[1]
        end
        local unit = product.price[chosen]
        if unit == nil then
            return blocked("currency_not_offered", string.format(
                "商品%s未以币种%s标价（可购币种：%s）。",
                show(product.item), show(chosen), table.concat(sorted_keys(product.price), "、")))
        end
        -- 总价越界（C# checked :69 对齐；乘数双方 ≤2^53-1 时 double 乘积的最近舍入
        -- 结果 ≥2^53 当且仅当真值 >2^53-1，判定不漏不误）
        local total = unit * quantity
        if total > MAX_SAFE then
            return blocked("price_overflow", string.format(
                "购买总价将超整数安全上限 %s：单价 %s × 数量 %s = %s。",
                show(MAX_SAFE), show(unit), show(quantity), show(total)))
        end
        -- 限购量词（C# :64-67 对齐）；无声明限购时购买计数以整数上限兜底（§1 不变量，
        -- 同码同序不引入新判定码）
        local purchased =
            current_purchases()[purchase_key(shop_id, product_index, product.item)] or 0
        local remaining = remaining_limit_of(product, purchased)
        if product.purchase_limit ~= nil then
            if quantity > remaining then
                return blocked("purchase_limit", string.format(
                    "商品%s超出限购：限购 %s，已购 %s，剩余可购 %s，请求 %s。",
                    show(product.item), show(product.purchase_limit), show(purchased),
                    show(remaining), show(quantity)))
            end
        elseif purchased + quantity > MAX_SAFE then
            return blocked("purchase_limit", string.format(
                "商品%s购买计数将超整数安全上限 %s：已购 %s，请求 %s。",
                show(product.item), show(MAX_SAFE), show(purchased), show(quantity)))
        end
        return {
            currency = chosen,
            unit_price = unit,
            total = total,
            remaining_limit = remaining,
        }, product
    end

    ------------------------------------------------------------------
    -- 只读查询（§4：零门闩、可重入含事务窗口在途）
    ------------------------------------------------------------------

    -- offers(shop_id)：声明序视图（C# ShopService.cs:25-29 序保留）；逐项/逐 price 新建
    -- 表，改视图不触状态（§2.6）；unknown_shop → fail。
    function handle.offers(first, second)
        local shop_id = arg1(first, second)
        if not util.is_nonempty_string(shop_id) then
            util.fail("invalid_argument",
                "offers 需要 shop_id（非空字符串），实际 " .. show(shop_id) .. "。")
        end
        local shop = get_shop(shop_id)
        local purchases = current_purchases()
        local view = { shop_id = shop_id, products = {} }
        for index, product in ipairs(shop.products) do
            local purchased =
                purchases[purchase_key(shop_id, index, product.item)] or 0
            view.products[index] = {
                index = index,
                item = product.item,
                price = util.deepcopy(product.price),
                purchase_limit = product.purchase_limit,
                purchased = purchased,
                remaining_limit = remaining_limit_of(product, purchased),
            }
        end
        return view
    end

    -- quote(shop_id, product_index, quantity, currency?)：纯只读计价，不查钱包余额
    -- （C# Open 同口径）；成功 res.quote = { currency=非空串, unit_price=正整数,
    -- total=正整数, remaining_limit=整数≥0|nil }。
    function handle.quote(first, second, third, fourth, fifth)
        local shop_id, product_index, quantity, currency =
            arg4(first, second, third, fourth, fifth)
        expect_purchase_shape(shop_id, product_index, quantity, currency)
        local q, product = evaluate_purchase(shop_id, product_index, quantity, currency)
        if q.success == false then
            return q -- blocked（currency_not_offered / price_overflow / purchase_limit）原样
        end
        local message = string.format(
            "报价：商店%s 商品%s ×%s，单价 %s（%s），总价 %s。",
            show(shop_id), show(product.item), show(quantity), show(q.unit_price),
            q.currency, show(q.total))
        if q.remaining_limit ~= nil then
            message = message .. string.format("限购剩余 %s。", show(q.remaining_limit))
        end
        local res = result(true, "quoted", message)
        res.quote = q
        return res
    end

    ------------------------------------------------------------------
    -- 事务委托（§4：buy/sell 全部变更经 transact:run 三段冻结；shop 自身零事件）
    ------------------------------------------------------------------

    -- buy(shop_id, product_index, quantity, currency?)：商店侧判定次序同 quote，全部
    -- 通过后组冻结 plan（恰 charge/grant_items 两键，无新键）原样委托 transact:run；
    -- 购买次数与资源一起完整提交后才通知（shop-commit 批 2026-11-22）：计数先于 run
    -- 递增（首个通知回调即可见新次数），run 未提交则按明确提交回执/返回值还原；
    -- 成功透传 res.applied（charged/granted_items）。
    function handle.buy(first, second, third, fourth, fifth)
        local shop_id, product_index, quantity, currency =
            arg4(first, second, third, fourth, fifth)
        expect_purchase_shape(shop_id, product_index, quantity, currency)
        local q, product = evaluate_purchase(shop_id, product_index, quantity, currency)
        if q.success == false then
            return q -- 商店侧 blocked：零改动零事件（未触 transact、未递增计数）
        end
        -- plan 只含冻结键（transact.lua:99-101/159-163），禁添加任何新键；先扣后加
        -- 由 transact 提交段冻结次序（charge → grant_items）保证。
        local plan = {
            charge = { [q.currency] = q.total },
            grant_items = { [product.item] = quantity },
        }
        -- 窗口在途（外层事务通知段栈内调用）：transact:run 必拒 transact_reentry——
        -- 保持旧行为：不递增计数、不清外层回执（begin 重入检查先于清回执，
        -- txn_gate.lua:114-126），错误原样冒泡，次数/资源零改动。
        if txn_gate.active(session) then
            return transact_handle:run(plan)
        end
        -- 计数先递增（纯整数回写；saved 原值供未提交路径完全还原——本节只此一键，
        -- 原值回写即还原，nil 回写=删键=未购原状）。
        local purchases = current_purchases()
        local key = purchase_key(shop_id, product_index, product.item)
        local saved_count = purchases[key]
        purchases[key] = (saved_count or 0) + quantity
        local ok, res = pcall(transact_handle.run, transact_handle, plan)
        if not ok then
            -- run 异常：提交与否只看明确提交回执（txn_gate.lua:100-104；通知异常路径
            -- 窗口已清而回执保留——正是本读取时刻）：committed=true → 提交段已完成，
            -- 计数与资源一起保持完整已提交（可存读继续）；committed=false → 提交段
            -- 内部错误已按快照回滚/业务失败，还原计数；无回执 → run 未起跑，还原计数。
            -- 不凭异常类型猜测；异常值原样重抛（error(res,0) 不改形）。
            local receipt = txn_gate.receipt(session)
            if not (util.is_table(receipt) and receipt.committed == true) then
                purchases[key] = saved_count
            end
            error(res, 0)
        end
        if util.is_table(res) and res.success == true then
            -- 提交段+通知段完整完成：计数保持递增（先于 run 已落账），透传 applied。
            return res
        end
        -- 业务 blocked（预检段失败：零改动零事件，transact.lua:457-461）：还原计数，
        -- 次数与资源同步零改动。
        purchases[key] = saved_count
        return res
    end

    -- sell_price(item_id)：可售声明缺失 fail("unknown_item")；unit_price=0 → 0
    -- （0=不可售）。只读。
    function handle.sell_price(first, second)
        local item_id = arg1(first, second)
        if not util.is_nonempty_string(item_id) then
            util.fail("invalid_argument",
                "sell_price 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
        end
        return get_sell_entry(item_id).unit_price
    end

    -- sell(item_id, quantity)：判定次序（§4）：形状 → unknown_item（fail）→
    -- not_sellable（blocked）→ price_overflow（blocked）→ plan={remove_items,
    -- grant_currencies} 原样委托 transact:run（同事务原子）。
    function handle.sell(first, second, third)
        local item_id, quantity = arg2(first, second, third)
        if not util.is_nonempty_string(item_id) then
            util.fail("invalid_argument",
                "sell 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
        end
        if not util.is_integer(quantity) or quantity < 1 then
            util.fail("invalid_argument",
                "sell 需要 quantity（整数≥1），实际 " .. show(quantity) .. "。")
        end
        local entry = get_sell_entry(item_id) -- 未声明 fail("unknown_item")
        if entry.unit_price == 0 then
            return blocked("not_sellable", string.format(
                "物品%s未声明正单价（unit_price=0），不可出售。", show(item_id)))
        end
        local total = entry.unit_price * quantity
        if total > MAX_SAFE then
            return blocked("price_overflow", string.format(
                "出售总价将超整数安全上限 %s：%s 单价 %s × 数量 %s = %s。",
                show(MAX_SAFE), show(item_id), show(entry.unit_price), show(quantity),
                show(total)))
        end
        -- plan 只含冻结键；扣物+加币同事务原子（transact 预检 insufficient_stock /
        -- unknown_item / unknown_currency blocked 兜底，零改动零事件）。
        local plan = {
            remove_items = { [item_id] = quantity },
            grant_currencies = { [entry.currency] = total },
        }
        return transact_handle:run(plan) -- 成功透传 res.applied（removed_items/granted_currencies）
    end

    ------------------------------------------------------------------
    -- 存档回调（§6；签名对齐 save_sections.lua:127/221/253，冒号/点号归一）
    ------------------------------------------------------------------

    -- save_data(state) -> { purchases=按键字节序组包 }（逐键新建表，无别名泄漏；
    -- save_sections.export 侧还会整体 deepcopy 组包）。
    function handle.save_data(first, second)
        local st = arg1(first, second)
        local sec = session_state.section_data(st or session, CAP_NAME)
        local purchases = util.is_table(sec.purchases) and sec.purchases or {}
        local data = { purchases = {} }
        for _, key in ipairs(sorted_keys(purchases)) do
            data.purchases[key] = purchases[key]
        end
        return data
    end

    -- validate(data, content) -> nil 或坏档消息（消息含字段名与实际值；不带尾句号，
    -- 底座包装「未通过能力校验：%s。」时补齐，save_sections.lua:223）。content 形参为
    -- 底座冻结签名（save_sections.lua:221 传入）；purchases 为纯计数映射，恢复不做
    -- content 交叉核验（§6 枚举分支即全部）。键先逐键拦截再字节序迭代（混合类型键
    -- table.sort 会抛裸错误，同 transact.lua:123-138），保证首个失败可复现。
    function handle.validate(first, second, third)
        local data = arg2(first, second, third)
        if not util.is_table(data) then
            return "shop 存档 data 应为表，实际 " .. show(data)
        end
        if not util.is_table(data.purchases) then
            local shown = type(data.purchases) == "table" and "表（非数组）"
                or show(data.purchases)
            return "shop 存档 purchases 应为表，实际 " .. shown
        end
        for key in pairs(data.purchases) do
            if not util.is_nonempty_string(key) then
                return "shop 存档 purchases 的键应为非空字符串（shop_id|product_index|item_id），"
                    .. "实际 " .. show(key)
            end
        end
        for _, key in ipairs(sorted_keys(data.purchases)) do
            local value = data.purchases[key]
            if not util.is_integer(value) or value < 0 or value > MAX_SAFE then
                return string.format(
                    "shop 存档 purchases[\"%s\"] 应为 [0, %.0f] 内整数，实际 %s",
                    key, MAX_SAFE, show(value))
            end
        end
        return nil
    end

    -- load_data(state, data)：清-重填私有节（深拷贝逐键，transact.lua:502-518 先例）。
    -- 坏档拦截归 validate 与底座 save_invalid（§6），此处只对直接误用保持响亮失败；
    -- 直接注入的非表 purchases 由 current_purchases 自愈为空集（不产生脏读取）。
    -- trade-load-guard 批（2026-11-22）：状态重载写入口加事务窗口守卫——目标会话窗口
    -- 在途（txn_gate.active，提交段/通知段一并覆盖）→ fail("transact_reentry")：
    -- 通知段栈内清-重填会把购买限购计数整体清零（绕过 purchase_limit 的危险写，
    -- 本批缺陷实证）；恢复流程无窗口照常回填、无窗口单独调用保持合法（守卫 no-op），
    -- 跨会话目标无窗口不受限（守卫只看被写入的会话，弱键窗口表按会话隔离）。
    -- 提交段拒绝论证：transact/chest 提交段只调用 wallet/inventory handle
    -- （transact.lua:321-350、chest.lua:308-338），从不回调 shop——栈内到达本入口者
    -- 必非事务自身提交调用，故不像 check_mutation 那样放行提交段。守卫先于形状校验
    -- （wallet grant/spend 的 check_mutation 入口纪律同款，wallet.lua:209-210）。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        -- 守卫目标=实际被写入的会话 st；st 非表则跳过（由下方 expect 兜
        -- invalid_argument，直接误用面不变）。
        if util.is_table(st) and txn_gate.active(st) then
            util.fail("transact_reentry", "shop load_data：目标会话事务窗口在途"
                .. "（txn_gate.active）——通知段栈内状态重载会清空购买限购计数，"
                .. "明确拒绝；可能抛错的监听器宿主须自行 pcall。")
        end
        util.expect(util.is_table(st), "shop load_data 需要 state 表。")
        util.expect(util.is_table(data), "shop load_data 需要 data 表。")
        local current = session_state.section_data(st, CAP_NAME)
        for key in pairs(current) do
            current[key] = nil
        end
        for key, value in pairs(data) do
            current[key] = util.deepcopy(value)
        end
    end

    return handle
end

function M.def()
    return {
        name = CAP_NAME,
        version = 1,
        requires = { "inventory", "wallet", "transact" },
        setup = setup,
    }
end

return M
