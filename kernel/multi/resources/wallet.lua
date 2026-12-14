-- kernel/multi/resources/wallet.lua -- 多游戏通用资源能力：多币种钱包（任务 R1）。
-- 合同：.zcode/resources-contract.md §3.1（def 工厂）/ §3.2（content.wallet 切片自校验）/
-- §3.3（handle 冻结 API）/ §3.6（存档回调）/ §2.10（查询返回值严格性）。
-- 硬约束（§4 共同）：只 require kernel/multi/* 与 kernel/util.lua；禁 require legacy 十模块；
-- 代码与消息零游戏专名（§2.1，币种集合由宿主 content 声明，任意非空串名）；单变更强制
-- "预检段（只读）→ 提交段（纯整数运算，不可失败）"（§2.5），失败一律在预检段以 blocked
-- result 返回、零改动；不写 state.output（§2.7）；事件走 session_state.publish 通用总线。
--
-- 私有节 data = { balances = { [币名]=整数≥0 } }（§3.3）；"已声明" = balances 键存在
-- （0 余额亦已声明）。restore 流程无 content，声明集只能由存档回填，故运行期一律以节为准。
-- 查询严格性（§2.10）：balance 严格 number（未声明 → 0）；can_spend 严格 boolean
-- （未声明 → false 字面量，绝不返回 blocked 真值表）；判定次序冻结：形状 → 未知 → 量词；
-- "未知 vs 不足"的权威区分只在变更操作（grant/spend）的 blocked 结果
-- （unknown_currency / insufficient_wallet / wallet_overflow）。
-- 通知（§3.3/§3.5 R3 修订）：先落账后通知，事件 "wallet_changed"={currency,delta,balance}，
-- delta 0 亦发（语义=操作成功可观察）；单独使用（无事务窗口）时经 session_state.publish
-- 即时送达，行为与 R2 冻结一致。组合事务（transact:run）窗口内，事件由 txn_gate 缓冲、
-- 提交段全部成功后统一送达（首个通知回调可见完整交易新态）。
-- 重入守卫（§3.5 R3 修订）：grant/spend 入口经 txn_gate.check_mutation——通知段在途时
-- fail("transact_reentry")（编程错误非 blocked，覆盖"直接 wallet 回调重入"）；无窗口
-- 时为 no-op，公开单独使用零行为变化。load_data 写入口守卫（reentry-load-guard 集成
-- 批 2026-11-22，REENTRY-LOAD-GUARD-HANDOFF.md §2；处方=TRADE-LOAD-GUARD-HANDOFF.md
-- §3.1）：经 txn_gate.active——提交段+通知段窗口在途一律拒绝（事务提交段只调
-- grant/spend，从不回调 load_data），守卫先于形状校验；恢复期/无窗口单独调用 no-op。
-- load_data 逐键上限校验镜像 validate（data.balances 键非空串、值整数∈[0,2^53-1]，
-- 写入前预检零改动）——直接误用不再能绕过 §2.3 上限面。
-- 数值范围（§2.3 R3 修订明确）：初始余额（content 自校验）与恢复余额（validate）均须为
-- [0, 2^53-1] 内整数，越界 → content_invalid / 坏档消息（含字段名、范围与实际值）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
-- 事务原子性门闩（R3 修订共件；kernel/multi/resources/* 家族内共用）。
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "wallet"
local MAX_SAFE = 2^53 - 1 -- 整数安全上限（§2.3；Defold Lua 数值为 double，2^53-1 内精确）

local M = {}

------------------------------------------------------------------
-- 结果构造（对齐 fixture multi_tycoon.lua:44-59 的 result/blocked 形状先例）
------------------------------------------------------------------

local function result(success, outcome, message)
    return {
        success = success,
        outcome = outcome,
        message = message,
        lines = { message },
    }
end

local function blocked(code, message)
    local res = result(false, "blocked", message)
    res.code = code
    return res
end

-- 实际值文本（消息契约：含字段名与实际值；风格对齐 save_sections.lua:30-32）。
local function actual_text(value)
    return type(value) == "string" and string.format("「%s」", value) or tostring(value)
end

------------------------------------------------------------------
-- 内容自校验（§3.2）：content.wallet = { currencies = { [币名]=初始余额(整数≥0) } }。
-- 切片缺失（content 或 content.wallet 为 nil）→ 空钱包（运行期全部 unknown_currency）；
-- 切片存在则形状必须完整，错 → content_invalid（消息含字段名与实际值）。
------------------------------------------------------------------

local function check_content(cap_content)
    if not util.is_table(cap_content) then
        util.fail("content_invalid",
            string.format("content.wallet 应为表，实际 %s。", actual_text(cap_content)))
    end
    if not util.is_table(cap_content.currencies) then
        util.fail("content_invalid", string.format(
            "content.wallet.currencies 应为表（币名=初始余额），实际 %s。",
            actual_text(cap_content.currencies)))
    end
    for currency, initial in pairs(cap_content.currencies) do
        if not util.is_nonempty_string(currency) then
            util.fail("content_invalid", string.format(
                "content.wallet.currencies 的键（币名）应为非空字符串，实际 %s。",
                actual_text(currency)))
        end
        if not util.is_integer(initial) or initial < 0 or initial > MAX_SAFE then
            util.fail("content_invalid", string.format(
                "content.wallet.currencies[\"%s\"] 应为 [0, %.0f] 内的整数初始余额，实际 %s。",
                currency, MAX_SAFE, actual_text(initial)))
        end
    end
end

------------------------------------------------------------------
-- setup(ctx) -> handle（§3.1）
------------------------------------------------------------------

local function setup(ctx)
    util.expect(util.is_table(ctx), "wallet setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "wallet setup：ctx.state 应为会话状态表。")

    local session = ctx.state
    -- restore 流程不注入 content（multi-game-contract §3.4）：跳过内容校验与初始化，
    -- 声明集由 load_data 以存档回填（§3.2 第 8 条"restore 无 content 只做结构校验"）。
    local content = ctx.content
    local cap_content = nil
    if content ~= nil then
        util.expect(util.is_table(content), "wallet setup：ctx.content 应为表或 nil。")
        cap_content = content.wallet
    end
    if cap_content ~= nil then
        check_content(cap_content)
    end

    -- 私有节（§3.3 data 形状）：先清空再初始化；balances 键存在 = 币种已声明（0 亦然）。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end
    section.balances = {}
    if cap_content ~= nil then
        section.balances = util.deepcopy(cap_content.currencies) -- setup 即深拷贝快照（§2.8）
    end

    local handle = {}

    -- 每次经 section_data 取节（§3.3 懒建）：不闭包持有，避免外部替换节表后读到旧表。
    local function current_section()
        return session_state.section_data(session, CAP_NAME)
    end

    local function current_balances()
        local balances = current_section().balances
        if not util.is_table(balances) then
            return {}
        end
        return balances
    end

    -- 调用约定归一（对齐 fixture multi_tycoon.lua:132-145 先例）：首参为 handle 本身
    -- （冒号约定，合同 §3.3 冻结写法）则左移取业务参数；点号写法兼容。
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

    -- 形状校验（§2.10 判定次序第一环）：币名非空串、金额整数≥0。
    -- 金额超出整数安全上限不走形状（形状只看整数≥0），由预检段量词环节处理：
    -- grant 余额+amount≤上限 → blocked wallet_overflow（§2.3"超上限 → blocked(*_overflow)"、
    -- §3.3 预检清单），spend 余额<amount → blocked insufficient_wallet。
    local function expect_currency_shape(currency, op)
        if not util.is_nonempty_string(currency) then
            util.fail("invalid_argument",
                string.format("%s 需要币名（非空字符串），实际 %s。", op, actual_text(currency)))
        end
    end

    local function expect_amount_shape(amount, op)
        if not util.is_integer(amount) or amount < 0 then
            util.fail("invalid_argument",
                string.format("%s 需要金额（整数≥0），实际 %s。", op, actual_text(amount)))
        end
    end

    ------------------------------------------------------------------
    -- 只读查询（§3.3/§2.10）：返回值类型冻结，未知定义绝不返回 blocked 表
    ------------------------------------------------------------------

    -- balance(币名) -> 整数（严格 number；未声明 → 0；形状非法 → invalid_argument）。
    function handle.balance(first, second)
        local currency = arg1(first, second)
        expect_currency_shape(currency, "balance")
        local value = current_balances()[currency]
        if value == nil then
            return 0
        end
        return value
    end

    -- can_spend(币名, amount) -> true|false（纯查询，严格 boolean；未声明币名 → false
    -- 字面量；判定次序：形状 → 未知 → 量词；镜像 spend 的"余额≥amount"量词）。
    function handle.can_spend(first, second, third)
        local currency, amount = arg2(first, second, third)
        expect_currency_shape(currency, "can_spend")
        expect_amount_shape(amount, "can_spend")
        local balance = current_balances()[currency]
        if balance == nil then
            return false -- 未声明币名 → false 字面量（§2.10：不得返回 blocked 真值表）
        end
        return balance >= amount
    end

    -- balances_view() -> deepcopy{币名=余额}（改视图不触状态，§2.6）。
    function handle.balances_view()
        return util.deepcopy(current_balances())
    end

    ------------------------------------------------------------------
    -- 变更操作（§3.3）：预检段（只读，失败 blocked 零改动）→ 提交段（纯运算）→ 通知
    ------------------------------------------------------------------

    -- grant(币名, amount≥0)：预检（已声明 → 余额+amount≤上限）；通过则提交并发
    -- "wallet_changed"={currency,delta,balance}（delta 0 亦发）。入口重入守卫（§3.5
    -- R3 修订）：通知段在途 → fail transact_reentry；提交段放行（事务自身提交）。
    function handle.grant(first, second, third)
        txn_gate.check_mutation(session)
        local currency, amount = arg2(first, second, third)
        expect_currency_shape(currency, "grant")
        expect_amount_shape(amount, "grant")
        local balances = current_balances()
        local balance = balances[currency]
        if balance == nil then
            return blocked("unknown_currency",
                string.format("货币「%s」未声明，无法发放。", currency))
        end
        if balance + amount > MAX_SAFE then
            return blocked("wallet_overflow", string.format(
                "货币「%s」发放 %d 后将超出整数安全上限 %d（当前余额 %d）。",
                currency, amount, MAX_SAFE, balance))
        end
        -- 提交段：纯整数运算，不可失败（§2.5）；先落账后通知（§3.5）。
        local new_balance = balance + amount
        balances[currency] = new_balance
        session_state.publish(session, "wallet_changed", {
            currency = currency,
            delta = amount,
            balance = new_balance,
        })
        local res = result(true, "granted", string.format(
            "已发放货币「%s」+%d，当前余额 %d。", currency, amount, new_balance))
        res.currency = currency
        res.delta = amount
        res.balance = new_balance
        return res
    end

    -- spend(币名, amount≥0)：预检（已声明 → 余额≥amount）；提交段扣减（余额可为 0，
    -- 键保留=币种仍已声明）；事件 delta 取负。入口重入守卫同 grant（§3.5 R3 修订）。
    function handle.spend(first, second, third)
        txn_gate.check_mutation(session)
        local currency, amount = arg2(first, second, third)
        expect_currency_shape(currency, "spend")
        expect_amount_shape(amount, "spend")
        local balances = current_balances()
        local balance = balances[currency]
        if balance == nil then
            return blocked("unknown_currency",
                string.format("货币「%s」未声明，无法消耗。", currency))
        end
        if balance < amount then
            return blocked("insufficient_wallet", string.format(
                "货币「%s」余额不足：需要 %d，实际 %d。", currency, amount, balance))
        end
        local new_balance = balance - amount
        balances[currency] = new_balance
        session_state.publish(session, "wallet_changed", {
            currency = currency,
            delta = 0 - amount, -- 0-amount 归一 +0（amount=0 时 delta 为 0 而非 -0）
            balance = new_balance,
        })
        local res = result(true, "spent", string.format(
            "已消耗货币「%s」-%d，当前余额 %d。", currency, amount, new_balance))
        res.currency = currency
        res.delta = 0 - amount
        res.balance = new_balance
        return res
    end

    ------------------------------------------------------------------
    -- 存档回调（§3.6；签名对齐 multi-game-contract §3.1 可选回调 save_data(state)/
    -- load_data(state,data)/validate(data,content)，冒号/点号调用均归一支持）
    ------------------------------------------------------------------

    -- save_data(state) -> deepcopy{ balances={...} }（经 save_sections.export 组包，
    -- export 侧再做一次深拷贝使 record 自持）。
    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local balances = session_state.section_data(st, CAP_NAME).balances
        return { balances = util.deepcopy(util.is_table(balances) and balances or {}) }
    end

    -- validate(data, content) -> nil 通过 / 坏档消息（含字段名与实际值）。
    -- 只做 data 结构校验；坏档拦截、跨 game_id 隔离、未知节/缺节/版本不符均由底座
    -- game:restore 逐条 save_invalid，能力不重复实现（§3.6）。
    function handle.validate(first, second, third)
        local data = arg2(first, second, third)
        if not util.is_table(data) then
            return string.format("wallet 存档 data 应为表，实际 %s。", actual_text(data))
        end
        if not util.is_table(data.balances) then
            return string.format(
                "wallet 存档 balances 字段应为表，实际 %s。", actual_text(data.balances))
        end
        for currency, value in pairs(data.balances) do
            if not util.is_nonempty_string(currency) then
                return string.format(
                    "wallet 存档 balances 的键（币名）应为非空字符串，实际 %s。",
                    actual_text(currency))
            end
            if not util.is_integer(value) or value < 0 or value > MAX_SAFE then
                return string.format(
                    "wallet 存档 balances[\"%s\"] 应为 [0, %.0f] 内的整数余额，实际 %s。",
                    currency, MAX_SAFE, actual_text(value))
            end
        end
        return nil
    end

    -- load_data(state, data)：清-重填私有节（深拷贝逐键，对齐 fixture load_data 先例）。
    -- game.lua:267-284 已打断别名（load_data 收到独立深拷贝），此处清空安全。
    -- reentry-load-guard 集成批（2026-11-22，REENTRY-LOAD-GUARD-HANDOFF.md §2；处方
    -- = TRADE-LOAD-GUARD-HANDOFF.md §3.1）：写入口加事务窗口守卫——目标会话窗口在途
    -- （txn_gate.active 公开只读查询，写入面零触碰）→ fail("transact_reentry")：
    -- 通知段栈内清-重填可改写任意余额，绕过 grant/spend 的 check_mutation 与 §2.3
    -- 上限面（TRADE-LOAD-GUARD-HANDOFF.md §1 缺陷实证：注入 2^60 成功）；守卫先于
    -- 形状校验（grant/spend 的 check_mutation 入口纪律同款，wallet.lua:209-244），
    -- 守卫目标=实际被写入的会话（st 缺省=本会话，与下方 section_data(st) 同一目标；
    -- st 非表跳过——由 section_data 对非表 state 的原始错误兜底，直接误用面不变）。
    -- 提交段拒绝论证：transact/chest 提交段只调用 wallet/inventory handle 的
    -- grant/spend/add/remove（transact.lua:321-350、chest.lua:308-338），从不回调
    -- load_data——栈内到达本入口者必非事务自身提交调用，故提交段一并拒绝。恢复
    -- 流程无窗口照常回填、单独调用保持合法（守卫 no-op，行为逐字节不变）。
    -- 上限镜像（TRADE-LOAD-GUARD-HANDOFF.md §3.1 第二缺口：load_data 纯清-重填零
    -- 校验，validate 的 [0,2^53-1] 上限面 wallet.lua:304-308 只保护 restore 底座
    -- 路径）：data.balances 逐键核验（键非空串、值整数∈[0, MAX_SAFE]，消息含字段
    -- 名与实际值，镜像 validate 同面）——在任何写入【前】预检，坏数据响亮失败
    -- （invalid_argument）且节零改动（inventory/chest load_data 直接误用响亮失败
    -- 先例；restore 路径 validate 先行拦截同面数据，行为不变）。
    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        local target = (util.is_table(st) and st) or session
        if txn_gate.active(target) then
            util.fail("transact_reentry", "wallet load_data：目标会话事务窗口在途"
                .. "（txn_gate.active）——通知段栈内余额改写会绕过 grant/spend 预检与"
                .. "上限面，明确拒绝；可能抛错的监听器宿主须自行 pcall。")
        end
        st = st or session
        util.expect(util.is_table(data), "wallet load_data 需要 data 表。")
        if not util.is_table(data.balances) then
            util.fail("invalid_argument", string.format(
                "wallet load_data：data.balances 应为表（币名=余额），实际 %s。",
                actual_text(data.balances)))
        end
        for currency, value in pairs(data.balances) do
            if not util.is_nonempty_string(currency) then
                util.fail("invalid_argument", string.format(
                    "wallet load_data：data.balances 的键（币名）应为非空字符串，"
                        .. "实际 %s。", actual_text(currency)))
            end
            if not util.is_integer(value) or value < 0 or value > MAX_SAFE then
                util.fail("invalid_argument", string.format(
                    "wallet load_data：data.balances[\"%s\"] 应为 [0, %.0f] 内的整数"
                        .. "余额，实际 %s。", currency, MAX_SAFE, actual_text(value)))
            end
        end
        local section = session_state.section_data(st, CAP_NAME)
        for key in pairs(section) do
            section[key] = nil
        end
        for key, value in pairs(data) do
            section[key] = util.deepcopy(value)
        end
    end

    return handle
end

-- def 工厂（§3.1）：M.def() -> { name="wallet", version=1, requires={}, setup(ctx)->handle }。
-- 每次调用返回新 def 表；version=1 无迁移链（节 version≠1 由底座整体拒绝）。
function M.def()
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = setup,
    }
end

return M
