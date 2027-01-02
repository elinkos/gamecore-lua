-- kernel/multi/resources/expression.lua -- 可选资源表达式桥接（独占新文件，2026-11-22）。
-- 定位：把 kernel/expr 纯表达式库（冻结合同 .zcode/expression-contract.md）接到资源能力族
-- wallet/inventory 上，对外提供 check/preview/apply 式规则接口：条件文本用 expr 解析与求值，
-- 效果委托已有 rules/transact 冻结实现。本模块零自有资源存储、零自有事务、不读被调私有节、
-- 不重复 wallet/inventory/rules/transact 的任何形状/预检/提交/通知逻辑。
--
-- 硬约束（对齐资源族 §4 与本批 ask）：
--   1) 显式注册：通用入口 new_game/restore 不默认注册本能力（同 rules 先例）；桥接只有
--      出现在 capabilities 数组才生效。
--   2) 依赖注入：只经 ctx.capability 取依赖 handle；本文件不 require wallet/inventory/
--      rules/transact 源文件，只依赖资源族合同冻结签名（resources-contract.md §3.3/§3.4/
--      §3.5、resource-rules-contract.md §3.3）。require 白名单（冻结）：kernel.util +
--      kernel.multi.session_state + kernel.common.expr（ask 明示"条件文本使用 expr 解析与求值"，
--      这是唯一的跨族链接，经 expr facade 纯库三签名，零 legacy 十模块 require）。
--   3) 只读上下文：传给 expr 的 env 只含只读变量与谓词（见词表）；不暴露 wallet/inventory/
--      rules handle、不暴露 grant/spend/add/remove 等写 API——表达式面不可达任何变更通道
--      （写路径只存在于 effects 委托链，且只由宿主代码显式触发）。
--   4) 类型通道冻结：数量/余额走"变量"通道（严格 number）；持有/余额充足/不持有走"谓词"
--      通道（严格 boolean，恒由冻结查询返回 boolean；expr 求值器另行兜底拒非 boolean 返回）。
--      不把数字当谓词返回、不用谓词冒充数量。
--   5) 声明性探针（本桥统一语义，显式偏离 wallet/inventory 冻结查询的宽松面——偏离只在
--      桥接层，原语零改动）：桥词表对未声明 id 一律响亮拒绝（unknown_item/unknown_currency
--      原值冒泡），绝不静默当 0/false。理由：条件文本是"门"，负向查询 not has(...)/
--      not can_spend(...) 对未知定义若静默为 true 即静默放行——对齐 rules.lua not_have_items
--      负向门的冻结哲学（未知不静默满足负向门、不误当缺少，声明性探针 inventory:stack_limit
--      / 币种声明集 wallet:balances_view 键集同 transact.lua:238/:201 预检先例）。已知 id 的
--      数量/余额查询仍走冻结原语（count/balance/has/can_spend），零语义复制。
--   6) 预算透传：check/preview/apply 的 opts 原样转发 expr.parse/evaluate（五项
--      max_source_length/max_depth/max_nodes/max_eval_steps/max_scan_steps）；缺省即 expr
--      冻结保守默认（4096/64/256/1024/4096），本桥不放宽不覆写。source 缺省置
--      "expression"（错误 location 可归属到桥接条件文本；宿主显式传 source 则原样透传）。
--      校验归 parser/evaluator（合同 §5 冻结分工），本桥不预校验不吞错：expr 结构化错误
--      {code,message,location} 与被调资源错误（invalid_argument/unknown_item/...）原样
--      冒泡，不 pcall 不转译（对齐 rules.lua 委托边界）。
--   7) 禁动态 Lua 执行：本文件无 loadstring/load/dofile（守卫见
--      tests/test_resource_expression.lua 静态扫描组）；表达式只吃 expr 冻结文法
--      （无算术、比较不结合），条件文本不是代码注入面。
--   8) 无状态无缓存：模块级零可变状态；条件文本每次调用现解析（无 AST 缓存）、env 每次
--      调用现建（无跨调用/跨会话共享表）；宿主回调结果不缓存（expr 求值器冻结语义）。
--      同条件文本跨会话/跨调用重复求值无污染。
--   9) 通用性：词表零专名零游戏语义——币种/物品集合由宿主 content 声明（任意非空串名），
--      本桥不绑定任何固定币种/物品/游戏；不写 state.output（§2.7）。
--
-- 判定次序（冻结，对齐资源族 §2.10"形状 → 未知 → 量词"与 rules §2.2）：
--   rule 形状（未知键/condition 非空串）→ 条件求值（expr：解析/求值错误原样冒泡；false →
--   blocked condition_failed，此刻 effects 未被触达——零状态零事件，效果形状也不校验）→
--   true 才委托 rules:preview/:apply({effects=...})（其冻结校验/三段事务原样生效）。
--
-- 词表（冻结；变量经 env.variables 函数按名解析，谓词经 env.predicates + env.arity）：
--   变量（number）：count_<item_id>   → 探针 inventory:stack_limit(item_id)（未声明
--                     fail unknown_item）后 inventory:count（严格 number，0=已声明无库存）
--                 balance_<currency> → 探针 wallet:balances_view() 键集（未声明 fail
--                     unknown_currency）后 wallet:balance（严格 number）
--                 其余名字一律返回 nil → expr EXPRT_VAR_UNKNOWN（未知变量显式拒绝）
--   谓词（boolean）：has(item_id, count≥1)          → 探针后 inventory:has（冻结语义）
--                 not_have(item_id)               → 探针后 inventory:count==0
--                   （"0 个为不持有"，同 rules not_have_items 单项语义）
--                 can_spend(currency, amount≥0)   → 探针后 wallet:can_spend（冻结语义）
--                 arity 冻结：has=2 / not_have=1 / can_spend=2（不符 → EXPRT_ARITY）
--   形状（本桥面，先于探针，对齐家族判定次序）：item_id/currency 须非空字符串、count 须
--   整数≥1（has）——与 inventory:has 形状一致；amount 须整数≥0——与 wallet:can_spend
--   一致；违规 fail invalid_argument（形状属调用方错误，非 blocked）。
--   命名限制：变量名即 Lua 标识符（expr 词法 [A-Za-z_][A-Za-z0-9_]*），故 count_/balance_
--   后缀 id 只能引用标识符安全字符；含其它字符的 id 请用谓词字符串实参通道
--   has("id")/can_spend("cur",n)（缺口登记见 RESOURCE-EXPRESSION-HANDOFF.md §4）。
--
-- 工厂与依赖（ask："接口必须简单且依赖明确"、"不要为纯查询强迫加载全部能力"）：
--   M.def()                     → { name="expression", version=1,
--                                   requires={"inventory","wallet"}, setup } 纯查询桥
--   M.def{ effects = true }     → requires={"inventory","wallet","rules"}（效果通道开启，
--                                  注册期 requires 先行校验兜底：rules 未先注册即
--                                  unknown_capability，capability.lua:93-96）
--   M.def 其它键/非表           → invalid_argument（工厂形状严格）
--   纯查询会话（wallet+inventory+expression）不注册 rules/transact 亦可独立工作；
--   effects=false（缺省）时 preview/apply 响亮 fail unknown_capability（效果通道未配置），
--   不隐式解析 rules。
--
-- 效果委托边界（ask："效果委托已有rules/transact，不重复资源存储或事务"）：条件门通过后
--   preview → rules:preview({effects=plan})（纯只读预检，feasible/blocked 同码透传）；
--   apply → rules:apply({effects=plan})（其内部 transact:run 三段：预检→提交→通知）。
--   本桥在委托链上加零 pcall：通知监听器异常/提交段错误/transact_reentry 原始值经本桥
--   原样冒泡；通知异常不回滚已提交状态（先落账后通知冻结语义）——状态原子与门闩复位由
--   transact/txn_gate 承担。
--
-- 存档（§3.6 先例）：桥无状态 → save_data 恒空表 / validate 拒非空表（坏节 save_invalid
--   由底座转译）/ load_data 清-重填。节名 "expression" 最小化。
--
-- 调用约定归一（对齐 wallet.lua:137-149 先例）：首参为 handle 本身（冒号约定）则左移取
-- 业务参数；点号写法兼容。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local expr = require("kernel.common.expr")

local CAP_NAME = "expression"
local DEFAULT_SOURCE = "expression" -- 错误 location.source 缺省（宿主可经 opts.source 覆写）

local M = {}

------------------------------------------------------------------
-- 结果构造（对齐家族 blocked/result 先例：wallet.lua:39-52）
------------------------------------------------------------------

local function result(success, outcome, message)
    return { success = success, outcome = outcome, message = message, lines = { message } }
end

local function blocked(code, message)
    local res = result(false, "blocked", message)
    res.code = code
    return res
end

-- 实际值文本（消息契约：含字段名与实际值；对齐 inventory.lua:76-84 先例）。
local function show(value)
    if type(value) == "string" then
        return string.format("「%s」", value)
    end
    if type(value) == "number" and math.floor(value) == value then
        return string.format("%.0f", value)
    end
    return tostring(value)
end

------------------------------------------------------------------
-- opts 处理：浅拷贝透传 + source 缺省（预算项不做任何改写，校验归 parser/evaluator）
------------------------------------------------------------------

local function bridge_opts(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "expression opts 必须为表或 nil，实际 " .. type(opts) .. "。")
    end
    local merged = {}
    if opts ~= nil then
        for key, value in pairs(opts) do
            merged[key] = value
        end
    end
    if merged.source == nil then
        merged.source = DEFAULT_SOURCE
    end
    return merged
end

------------------------------------------------------------------
-- 工厂形状（冻结键 effects；非表/未知键 invalid_argument）
------------------------------------------------------------------

local DEF_OPT_KEYS = { effects = true }

local function check_def_opts(opts)
    if opts == nil then
        return false
    end
    if type(opts) ~= "table" then
        util.fail("invalid_argument",
            "expression.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    for key in pairs(opts) do
        if not DEF_OPT_KEYS[key] then
            util.fail("invalid_argument", string.format(
                "expression.def options 含未知键 %s（冻结键仅 effects）。", show(key)))
        end
    end
    if opts.effects ~= nil and type(opts.effects) ~= "boolean" then
        util.fail("invalid_argument", string.format(
            "expression.def options.effects 必须为 boolean 或 nil，实际 %s。",
            show(opts.effects)))
    end
    return opts.effects == true
end

------------------------------------------------------------------
-- setup(ctx) -> handle（§3.1）：无状态协调者，私有节恒空
------------------------------------------------------------------

local function setup(ctx, effects_enabled)
    util.expect(util.is_table(ctx), "expression setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "expression setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function", "expression setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- 依赖注入（只取合同冻结 handle；effects_enabled=true 时 rules 必已注册——
    -- 注册期 requires 先行校验兜底，capability.lua:93-96）。
    local inventory_handle = ctx.capability("inventory")
    local wallet_handle = ctx.capability("wallet")
    local rules_handle = nil
    if effects_enabled then
        rules_handle = ctx.capability("rules")
    end

    -- 协调者无状态：setup 清节即幂等，存档节最小化为空表（对齐 rules.lua:251-267 先例）。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    local handle = {}

    -- 调用约定归一（wallet.lua:137-149 先例）：冒号/点号调用均支持。
    local function arg2(first, second, third)
        if first == handle then
            return second, third
        end
        return first, second
    end

    ------------------------------------------------------------------
    -- env 构造（每次调用现建，无共享表）：只读变量与谓词，零写 API 面
    ------------------------------------------------------------------

    -- 形状（家族判定次序第一环：形状先于探针）。消息点名桥词表通道。
    local function expect_item_id(item_id, what)
        if not util.is_nonempty_string(item_id) then
            util.fail("invalid_argument", string.format(
                "expression %s 需要 item_id（非空字符串），实际 %s。", what, show(item_id)))
        end
    end

    local function expect_currency(currency, what)
        if not util.is_nonempty_string(currency) then
            util.fail("invalid_argument", string.format(
                "expression %s 需要 currency（非空字符串），实际 %s。", what, show(currency)))
        end
    end

    local function expect_need(need, what)
        if not util.is_integer(need) or need < 1 then
            util.fail("invalid_argument", string.format(
                "expression %s 需要 count（整数≥1，零个请用 not_have），实际 %s。",
                what, show(need)))
        end
    end

    local function expect_amount(amount, what)
        if not util.is_integer(amount) or amount < 0 then
            util.fail("invalid_argument", string.format(
                "expression %s 需要 amount（整数≥0），实际 %s。", what, show(amount)))
        end
    end

    -- 声明性探针（词表统一语义）：未声明 id 响亮拒绝，绝不静默 0/false。
    local function probe_item(item_id)
        -- inventory:stack_limit 冻结语义：未声明 fail("unknown_item")；已声明返回
        -- 上限或 nil（nil=已声明且无上限）——探针只取其声明性，丢弃上限值。
        inventory_handle:stack_limit(item_id)
    end

    local function probe_currency(currency)
        -- 币种声明集见证（同 transact.lua:181-188 预检先例）：balances_view 键集。
        local view = wallet_handle:balances_view()
        if view[currency] == nil then
            util.fail("unknown_currency",
                "expression 条件引用的币种未声明：" .. show(currency) .. "。")
        end
    end

    -- 变量通道（严格 number）：count_<item_id> / balance_<currency>；其余名 nil。
    --（前缀内 id 由切分必为非空字符串，形状自足；声明性归探针。）
    local function variable_value(name)
        if type(name) == "string" then
            if name:sub(1, 6) == "count_" then
                local item_id = name:sub(7)
                if item_id ~= "" then
                    probe_item(item_id)
                    return inventory_handle:count(item_id) -- 严格 number
                end
            elseif name:sub(1, 8) == "balance_" then
                local currency = name:sub(9)
                if currency ~= "" then
                    probe_currency(currency)
                    return wallet_handle:balance(currency) -- 严格 number
                end
            end
        end
        return nil -- 未知变量 → evaluator EXPRT_VAR_UNKNOWN（显式拒绝）
    end

    -- 谓词通道（严格 boolean；返回值恒来自冻结查询/纯比较）。
    local function pred_has(args)
        local item_id, need = args[1], args[2]
        expect_item_id(item_id, "谓词 has")
        expect_need(need, "谓词 has")
        probe_item(item_id)
        return inventory_handle:has(item_id, need) -- 冻结语义：严格 boolean
    end

    local function pred_not_have(args)
        local item_id = args[1]
        expect_item_id(item_id, "谓词 not_have")
        probe_item(item_id)
        return inventory_handle:count(item_id) == 0 -- "0 个为不持有"
    end

    local function pred_can_spend(args)
        local currency, amount = args[1], args[2]
        expect_currency(currency, "谓词 can_spend")
        expect_amount(amount, "谓词 can_spend")
        probe_currency(currency)
        return wallet_handle:can_spend(currency, amount) -- 冻结语义：严格 boolean
    end

    -- env（expr §5 冻结形状）：variables=函数 / predicates=表 / arity=表。
    local function build_env()
        return {
            variables = variable_value,
            predicates = {
                has = pred_has,
                not_have = pred_not_have,
                can_spend = pred_can_spend,
            },
            arity = { has = 2, not_have = 1, can_spend = 2 },
        }
    end

    -- 条件求值：解析 + 求值一步（expr.eval 同一 opts 两边共用）；错误原样冒泡。
    local function evaluate_condition(cond_text, opts)
        return expr.eval(cond_text, build_env(), bridge_opts(opts))
    end

    ------------------------------------------------------------------
    -- 纯只读查询：check（严格 boolean；零状态零事件、不设门闩、可重入、不触达效果通道）
    ------------------------------------------------------------------

    function handle.check(first, second, third)
        local cond_text, opts = arg2(first, second, third)
        if not util.is_nonempty_string(cond_text) then
            util.fail("invalid_argument", string.format(
                "expression check 需要条件文本（非空字符串），实际 %s。", show(cond_text)))
        end
        return evaluate_condition(cond_text, opts)
    end

    ------------------------------------------------------------------
    -- 判定次序共用前置：rule 形状 → 条件求值（false → blocked condition_failed，
    -- effects 未被触达——含其形状校验；true → nil）。
    ------------------------------------------------------------------

    local RULE_KEYS = { condition = true, effects = true }

    local function check_rule_shape(rule)
        if not util.is_table(rule) then
            util.fail("invalid_argument",
                "expression 规则必须为表，实际 " .. show(rule) .. "。")
        end
        for key in pairs(rule) do
            if not RULE_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "expression 规则含未知键 %s（冻结键仅 condition/effects）。", show(key)))
            end
        end
        if not util.is_nonempty_string(rule.condition) then
            util.fail("invalid_argument", string.format(
                "expression 规则的 condition 必须为非空字符串（表达式条件文本），实际 %s。",
                show(rule.condition)))
        end
        -- effects 不在此校验：条件门通过后整组原样委托 rules/transact 冻结校验（零重复）。
    end

    local function rule_gate(rule, opts)
        check_rule_shape(rule)
        local ok = evaluate_condition(rule.condition, opts)
        if not ok then
            -- 条件 false：blocked condition_failed；此刻未触达效果通道（transact 未被
            -- 调用，effects 形状亦未校验），零状态零事件（消息回带条件文本可归属）。
            return blocked("condition_failed",
                "表达式条件未满足，规则未执行：" .. rule.condition)
        end
        return nil
    end

    -- 效果通道（effects_enabled 才可用；未配置响亮 unknown_capability，不隐式解析）。
    local function expect_effects_enabled()
        if rules_handle == nil then
            util.fail("unknown_capability",
                "expression 效果通道未启用：需以 expression.def{ effects=true } 注册"
                    .. "并先注册 rules 能力。")
        end
        return rules_handle
    end

    ------------------------------------------------------------------
    -- 规则接口：preview（只读）/ apply（委托 rules → transact 三段事务）
    ------------------------------------------------------------------

    -- preview：条件门通过 → 原样透传 rules:preview({effects=plan})（feasible/blocked
    -- 同码；effects 形状违规由 rules/transact fail invalid_argument）。不设门闩、可重入、
    -- 零状态零事件（纯只读链）。
    function handle.preview(first, second, third)
        local rule, opts = arg2(first, second, third)
        local gate_failure = rule_gate(rule, opts)
        if gate_failure ~= nil then
            return gate_failure
        end
        return expect_effects_enabled():preview({ effects = rule.effects })
    end

    -- apply：与 preview 同判定次序；条件门通过 → 原样透传 rules:apply({effects=plan})
    -- ——预检→提交→通知三段冻结由 rules/transact/txn_gate 承担。本函数无 pcall：
    -- 通知监听器异常、提交段错误、通知回调栈内重入 fail("transact_reentry")均携带
    -- 原始值原样冒泡，不吞不转译（通知异常不回滚已提交状态，冻结语义）。
    function handle.apply(first, second, third)
        local rule, opts = arg2(first, second, third)
        local gate_failure = rule_gate(rule, opts)
        if gate_failure ~= nil then
            return gate_failure
        end
        return expect_effects_enabled():apply({ effects = rule.effects })
    end

    ------------------------------------------------------------------
    -- 存档回调（§3.6 先例；dot 调用 save_sections.lua:126-131 / 冒号点号归一）：
    -- 桥无状态 → save_data 恒空表 / validate 拒非空表 / load_data 清-重填。
    ------------------------------------------------------------------

    function handle.save_data()
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("expression 存档 data 必须是表，实际 %s。", show(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "expression 存档 data 必须为空表（桥无状态、零缓存），实际 data 含 %d 个键。",
                count)
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "expression load_data 需要 state 表。")
        util.expect(util.is_table(data), "expression load_data 需要 data 表。")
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

-- def 工厂（§3.1）：M.def([opts]) -> 全新 def 表（每次调用新 setup 闭包，模块级零共享）。
-- opts.effects=true 开启效果通道（requires 增补 "rules"，注册期先行校验兜底）。
function M.def(opts)
    local effects_enabled = check_def_opts(opts)
    return {
        name = CAP_NAME,
        version = 1,
        requires = effects_enabled
            and { "inventory", "wallet", "rules" }
            or { "inventory", "wallet" },
        setup = function(ctx)
            return setup(ctx, effects_enabled)
        end,
    }
end

return M
