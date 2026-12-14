-- kernel/multi/resources/rules.lua -- 多游戏通用资源规则能力：条件/效果声明层（可选新增，独占文件）。
-- 合同：.zcode/resource-rules-contract.md（2026-11-22）：
--   §3.1 def 工厂与注册时序（capabilities 数组中 rules 排 inventory/wallet/transact 之后；
--         注册期 requires 引用未注册名 fail("unknown_capability") 兜底，capability.lua:93-96；
--         setup_order 保证依赖先行 setup，capability.lua:128-175）；
--   §3.3 handle 冻结 API（check 严格 boolean / preview / apply，判定次序冻结）；
--   §3.4 存档节最小化（协调者无状态：save_data->{} / validate 拒非空表 / load_data 清-重填）。
-- 硬约束：只 require kernel/multi/* 与 kernel/util.lua，禁 require legacy 十模块；不 require
--   wallet/inventory/transact 源文件——运行期经 ctx.capability 取依赖 handle，只依赖资源族
--   合同冻结签名（resources-contract.md §3.3/§3.4/§3.5）；代码与消息零游戏专名。
-- 委托边界（合同 §2.4）：effects 形状/业务预检/提交/通知全权委托 transact 冻结实现
--   （transact.lua:78 PLAN_KEYS、:151-230 形状与预检、:359-377 run 三段）；本模块零自有
--   存储、不读被调私有节、不 pcall 不转译——通知监听器异常/提交段错误/transact_reentry
--   原始值经 apply 原样冒泡（状态原子与门闩复位由 transact/txn_gate 承担）。
-- 判定次序冻结（合同 §2.2）：rule 形状 → conditions 形状 → conditions 判定（false →
--   blocked condition_failed；此刻 transact 未被触达，零状态零事件）→ effects 委托
--   transact（其冻结次序"形状→未知→量词→业务"不变）。条件与效果同栈同步判定，
--   之间无宿主代码插入点。
-- 条件查询严格性（合同 §2.3，同族 resources-contract.md §2.10）：check 只返回 true/false
--   字面量；未声明 item/currency → false（经 inventory:has / wallet:can_spend 冻结语义，
--   未知定义绝不返回 blocked 表冒充真值）；形状非法 fail("invalid_argument")。
-- 负向条件（2026-11-22 ask 补齐批，合同 §5.2 缺口项落地）：conditions 新增
--   not_have_items（映射 [item_id]=true 集合语义：列出物品须持有 0——"0 个为不持有"）。
--   C# 参考 not_have_item（InventoryCurrencyPredicates.cs:32-33）；显式偏离：C# HaveItem
--   对未声明物品返回 false（:28 TryGetItem 门）致 NotHaveItem 对未知静默 true（:33），
--   本层负向门先经冻结声明性探针 inventory:stack_limit（inventory.lua:273-276：未声明
--   fail("unknown_item")，已声明返回上限或 nil）确认已声明性——未知定义绝不静默满足
--   负向门、绝不误当缺少，unknown_item 原值经 check/preview/apply 冒泡（本模块无 pcall
--   不吞不转译）；无声明集时（restore 缺省 content，inventory.lua §2.8 不对称边界）
--   负向门响亮失败：声明性不可证 ≠ 缺少。min_items/min_balances 未声明 → false 的
--   原语义零变化。
-- 同币多步不绕过预检（合同 §2.5）：effects 恒映射形状，重复键结构不可表达；同币
--   charge+grant_currencies 合法——transact 预检对原始状态判定且 charge 最先提交
--   （transact.lua:22-25），净额通过而扣款超原始余额必 blocked insufficient_wallet。
-- 通用性：词表零专名零 RPG 语义（min_items/not_have_items/min_balances/charge/
--   grant_currencies/grant_items），与非 RPG 最小经营宿主可组合；通用入口 new_game/
--   restore 不默认注册本能力（显式注册才生效）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "rules"

local M = {}

------------------------------------------------------------------
-- 冻结词表（合同 §3.3 + 负向条件批 2026-11-22 扩展）：未知键 → invalid_argument
-- （合同 §2.2 判定次序第一环）。conditions 仅 min_items/not_have_items/min_balances；
-- rule 仅 conditions/effects（effects 组词表归 transact 冻结校验，本模块不枚举——
-- remove_items 组由 transact 扩展批提供，此处零复制零重复）。
------------------------------------------------------------------

local CONDITION_KEYS = { min_items = true, not_have_items = true, min_balances = true }
local RULE_KEYS = { conditions = true, effects = true }

------------------------------------------------------------------
-- 结果构造（对齐 fixture blocked 先例：result{success,outcome,message,lines[,code]}，
-- 同族 wallet.lua:39-52 / transact.lua:63-71 先例）
------------------------------------------------------------------

local function result(success, outcome, message)
    return { success = success, outcome = outcome, message = message, lines = { message } }
end

local function blocked(code, message)
    local res = result(false, "blocked", message)
    res.code = code
    return res
end

-- 实际值文本（消息含字段名与实际值；风格对齐 inventory.lua:63-71 先例）。
local function show(value)
    if type(value) == "string" then
        return string.format("「%s」", value)
    end
    if type(value) == "number" and math.floor(value) == value then
        return string.format("%.0f", value)
    end
    return tostring(value)
end

-- 键名字节序数组（table.sort 即字节序，对齐 transact.lua:82-89 先例），保证
-- "首个失败"条件与消息跨宿主可复现。
local function sorted_keys(map)
    local keys = {}
    for key in pairs(map) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    return keys
end

------------------------------------------------------------------
-- conditions 形状校验（合同 §3.3 + 负向条件批扩展）：min_items 值整数≥1、
-- not_have_items 值恰为 true（集合语义）、min_balances 值整数≥0、键非空串、未知键
-- 拒绝。形状先于判定。
------------------------------------------------------------------

local function check_conditions_shape(conditions)
    if not util.is_table(conditions) then
        util.fail("invalid_argument",
            "rules 条件必须为表，实际 " .. show(conditions) .. "。")
    end
    for key in pairs(conditions) do
        if not CONDITION_KEYS[key] then
            util.fail("invalid_argument", string.format(
                "conditions 含未知条件键 %s（冻结键仅 min_items/not_have_items/min_balances）。",
                show(key)))
        end
    end
    local items = conditions.min_items
    if items ~= nil then
        if not util.is_table(items) then
            util.fail("invalid_argument", string.format(
                "conditions.min_items 必须为表，实际 %s。", show(items)))
        end
        for item_id, need in pairs(items) do
            if not util.is_nonempty_string(item_id) then
                util.fail("invalid_argument", string.format(
                    "conditions.min_items 的键（item_id）必须是非空字符串，实际 %s。",
                    show(item_id)))
            end
            if not util.is_integer(need) or need < 1 then
                util.fail("invalid_argument", string.format(
                    "conditions.min_items[%s] 必须为整数≥1 的数量阈值，实际 %s。",
                    show(item_id), show(need)))
            end
        end
    end
    local not_have = conditions.not_have_items
    if not_have ~= nil then
        if not util.is_table(not_have) then
            util.fail("invalid_argument", string.format(
                "conditions.not_have_items 必须为表，实际 %s。", show(not_have)))
        end
        for item_id, flag in pairs(not_have) do
            if not util.is_nonempty_string(item_id) then
                util.fail("invalid_argument", string.format(
                    "conditions.not_have_items 的键（item_id）必须是非空字符串，实际 %s。",
                    show(item_id)))
            end
            if flag ~= true then
                util.fail("invalid_argument", string.format(
                    "conditions.not_have_items[%s] 必须为 true（集合语义：列出物品须不持有），"
                        .. "实际 %s。", show(item_id), show(flag)))
            end
        end
    end
    local balances = conditions.min_balances
    if balances ~= nil then
        if not util.is_table(balances) then
            util.fail("invalid_argument", string.format(
                "conditions.min_balances 必须为表，实际 %s。", show(balances)))
        end
        for currency, need in pairs(balances) do
            if not util.is_nonempty_string(currency) then
                util.fail("invalid_argument", string.format(
                    "conditions.min_balances 的键（币名）必须是非空字符串，实际 %s。",
                    show(currency)))
            end
            if not util.is_integer(need) or need < 0 then
                util.fail("invalid_argument", string.format(
                    "conditions.min_balances[%s] 必须为整数≥0 的余额阈值，实际 %s。",
                    show(currency), show(need)))
            end
        end
    end
end

------------------------------------------------------------------
-- conditions 判定（纯只读；只经冻结查询原语 inventory:has / inventory:count /
-- inventory:stack_limit（声明性探针）/ wallet:can_spend）。min_items/min_balances
-- 未声明 item/currency → false，不抛业务异常；唯一例外 not_have_items 未声明 →
-- fail("unknown_item") 原样冒泡（声明性探针冻结语义：未知不静默满足负向门、不误当
-- 缺少）。返回首个未满足条件的消息文本，全部满足返回 nil。判定序冻结：min_items
-- 按 id 字节序 → not_have_items 按 id 字节序 → min_balances 按币名字节序，短路于
-- 首个未满足项。
------------------------------------------------------------------

local function evaluate_conditions(inventory_handle, wallet_handle, conditions)
    local items = conditions.min_items
    if util.is_table(items) then
        for _, item_id in ipairs(sorted_keys(items)) do
            local need = items[item_id]
            if not inventory_handle:has(item_id, need) then
                return string.format(
                    "条件未满足（min_items）：物品 %s 需持有 ≥%s，实际持有 %s。",
                    show(item_id), show(need), show(inventory_handle:count(item_id)))
            end
        end
    end
    local not_have = conditions.not_have_items
    if util.is_table(not_have) then
        for _, item_id in ipairs(sorted_keys(not_have)) do
            -- 先确认已声明性（冻结探针 inventory:stack_limit：未声明 fail("unknown_item")
            -- 原样冒泡——未知定义不静默满足负向门、不被误当缺少；显式偏离 C# NotHaveItem
            -- 对未知返回 true，InventoryCurrencyPredicates.cs:28,33）。
            inventory_handle:stack_limit(item_id)
            local held = inventory_handle:count(item_id)
            if held > 0 then
                return string.format(
                    "条件未满足（not_have_items）：物品 %s 应不持有，实际持有 %s。",
                    show(item_id), show(held))
            end
        end
    end
    local balances = conditions.min_balances
    if util.is_table(balances) then
        for _, currency in ipairs(sorted_keys(balances)) do
            local need = balances[currency]
            if not wallet_handle:can_spend(currency, need) then
                return string.format(
                    "条件未满足（min_balances）：币种 %s 需余额 ≥%s，实际余额 %s。",
                    show(currency), show(need), show(wallet_handle:balance(currency)))
            end
        end
    end
    return nil
end

------------------------------------------------------------------
-- rule 形状校验（合同 §3.3）：rule 表、未知规则键拒绝、effects 必填表、
-- conditions 表或 nil。effects 内部形状（未知键/全空/数量范围）不在此重复校验，
-- 全权由 transact 冻结校验承担（合同 §2.4 不重复实现）。
------------------------------------------------------------------

local function check_rule_shape(rule)
    if not util.is_table(rule) then
        util.fail("invalid_argument", "rules 规则必须为表，实际 " .. show(rule) .. "。")
    end
    for key in pairs(rule) do
        if not RULE_KEYS[key] then
            util.fail("invalid_argument", string.format(
                "rule 含未知规则键 %s（冻结键仅 conditions/effects）。", show(key)))
        end
    end
    if not util.is_table(rule.effects) then
        util.fail("invalid_argument", string.format(
            "rule.effects 必须为表（transact plan 形状），实际 %s。", show(rule.effects)))
    end
    if rule.conditions ~= nil and not util.is_table(rule.conditions) then
        util.fail("invalid_argument", string.format(
            "rule.conditions 必须为表或 nil，实际 %s。", show(rule.conditions)))
    end
end

------------------------------------------------------------------
-- setup(ctx) -> handle（§3.1）：无状态协调者，私有节恒空。
------------------------------------------------------------------

local function setup(ctx)
    util.expect(util.is_table(ctx), "rules setup 需要 ctx 表。")
    util.expect(type(ctx.capability) == "function", "rules setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- 依赖 handle（合同 §0：setup_order 保证 inventory/wallet/transact 先行 setup，
    -- 此处必已就绪；capabilities 数组缺任一依赖时注册期已 fail("unknown_capability")，
    -- 不会进入 setup）。
    local inventory_handle = ctx.capability("inventory")
    local wallet_handle = ctx.capability("wallet")
    local transact_handle = ctx.capability("transact")

    -- 协调者无状态（合同 §3.4）：setup 清节即幂等，存档节最小化为空表。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    local handle = {}

    -- 调用约定归一（对齐 wallet.lua:137-142 先例）：首参为 handle 本身（冒号约定）
    -- 则左移取业务参数；点号写法兼容。
    local function arg1(first, second)
        if first == handle then
            return second
        end
        return first
    end

    ------------------------------------------------------------------
    -- 纯只读条件查询（合同 §3.3）：严格 boolean 字面量；零状态零事件、不设门闩、
    -- 可重入（含事务通知回调栈内）。nil/非表 → fail invalid_argument（调用方错误）；
    -- not_have_items 未声明 → fail unknown_item（声明性探针冻结语义，负向门唯一
    -- 不返回 boolean 的路径：未知不静默满足、不误当缺少）。
    ------------------------------------------------------------------

    function handle.check(first, second)
        local conditions = arg1(first, second)
        check_conditions_shape(conditions)
        local failure = evaluate_conditions(inventory_handle, wallet_handle, conditions)
        if failure ~= nil then
            return false
        end
        return true
    end

    ------------------------------------------------------------------
    -- 判定次序共用前置（合同 §2.2）：rule 形状 → conditions 形状 → conditions 判定。
    -- conditions 失败返回 blocked condition_failed（零状态零事件，transact 未被触达）；
    -- 通过返回 nil。detail 消息含首个未满足条件的键、阈值与实际值（字节序可复现）。
    ------------------------------------------------------------------

    local function rule_gate(rule)
        check_rule_shape(rule)
        if rule.conditions ~= nil then
            check_conditions_shape(rule.conditions)
            local failure = evaluate_conditions(inventory_handle, wallet_handle, rule.conditions)
            if failure ~= nil then
                return blocked("condition_failed",
                    "规则条件未满足，规则未执行：" .. failure)
            end
        end
        return nil
    end

    -- preview：只读预检。conditions 门通过 → 原样透传 transact:preview(effects)
    -- （feasible/blocked 同码；effects 形状违规由 transact fail invalid_argument）。
    -- 不设门闩、可重入、零状态零事件（transact:preview 纯只读，transact.lua:338-351）。
    function handle.preview(first, second)
        local rule = arg1(first, second)
        local gate_failure = rule_gate(rule)
        if gate_failure ~= nil then
            return gate_failure
        end
        return transact_handle:preview(rule.effects)
    end

    -- apply：与 preview 同判定次序；conditions 门通过 → 原样透传 transact:run(effects)
    -- ——预检→提交→通知三段冻结由 transact/txn_gate 承担（状态原子、事件按提交序
    -- 统一送达、通知首回调可见完整新态）。本函数无 pcall：transact 段内异常（通知
    -- 监听器异常原值、提交段错误原值、通知回调栈内重入 fail("transact_reentry")）
    -- 携带原始值原样冒泡，不吞不转译（合同 §3.3 异常界定）。
    function handle.apply(first, second)
        local rule = arg1(first, second)
        local gate_failure = rule_gate(rule)
        if gate_failure ~= nil then
            return gate_failure
        end
        return transact_handle:run(rule.effects)
    end

    ------------------------------------------------------------------
    -- 存档回调（合同 §3.4；调用约定归一对齐 transact.lua:384-425 先例）：
    -- 协调者无状态 → save_data 恒空表 / validate 拒非空表 / load_data 清-重填。
    ------------------------------------------------------------------

    -- save_data：恒空表（save_sections.export 以 dot 调 handle.save_data(state)，
    -- save_sections.lua:126-131）。
    function handle.save_data()
        return {}
    end

    -- validate：非表 / 非空表 → 坏档消息（含实际键数）；空表通过（返回 nil）。
    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("rules 存档 data 必须是表，实际 %s。", show(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "rules 存档 data 必须为空表（协调者无状态），实际 data 含 %d 个键。", count)
        end
        return nil
    end

    -- load_data：清-重填私有节（深拷贝逐键，对齐 fixture load_data 先例）；
    -- rules 节应经 validate 保证为空表，此处不做重复坏档拦截（合同 §3.4）。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "rules load_data 需要 state 表。")
        util.expect(util.is_table(data), "rules load_data 需要 data 表。")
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

-- def 工厂（合同 §3.1）：每次调用返回新 def 表；requires 冻结为三依赖（显式注册），
-- capabilities 数组中 rules 必须排在其依赖之后（注册期 unknown_capability 兜底）。
function M.def()
    return {
        name = CAP_NAME,
        version = 1,
        requires = { "inventory", "wallet", "transact" },
        setup = setup,
    }
end

return M
