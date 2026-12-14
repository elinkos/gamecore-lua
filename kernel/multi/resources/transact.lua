-- kernel/multi/resources/transact.lua -- 组合事务能力（资源批 R3，独占文件）。
-- 合同：.zcode/resources-contract.md（R2 评审修订 2026-11-22）：
--   §3.5 transact handle（preview 只读预检 / run 三阶段次序冻结 / applied 形状 /
--         监听器异常界定 / run 重入门闩）；
--   §3.6 存档（save_data -> {} / validate 拒非空表 / load_data 清-重填私有节）；
--   §2.10 判定次序冻结：形状 → 未知 → 量词；未知定义不得以 blocked 真值表冒充 false；
--   §3.1 def 工厂与依赖注册时序（capabilities 数组中 transact 排 inventory/wallet 之后，
--         底座注册期 requires 引用未注册名 fail("unknown_capability") 兜底，
--         capability.lua:93-96；setup_order 保证依赖先行 setup，capability.lua:128-175）。
-- 硬约束（§4①）：只 require kernel/multi/* 与 kernel/util.lua，禁 require legacy 十模块；
--   也不 require wallet/inventory 源文件——运行期经 ctx.capability 取依赖 handle（§3.1），
--   只依赖合同冻结签名（§3.3/§3.4）。
-- 通用性（§2.1）：零专名——币种/物品集合由宿主 content 声明，代码与消息不含任何游戏专名。
--
-- remove_items 扩展批（2026-11-22）：plan 新增 remove_items 组（物品扣减，形状同
--   grant_items 的 [id]=count≥1），提交段插入第三组（charge → grant_currencies →
--   remove_items → grant_items，各资源"先扣后加"），applied.removed_items 仅在 plan
--   实际提供该组时出现（旧调用返回形状不变）；预检/提交判定基准（中间状态容量与余额、
--   不采用净额检查）的冻结说明见 tests/test_resource_consumption.lua 头注；合同文本
--   （resources-contract.md §3.5）与 test_resource_rules.lua 旧"remove_items 未知键"
--   断言的精确更新归集成者串行处理。
--
-- 预检只读判定（§3.5"逐项用 3.3/3.4 预检规则校验"）只经由被冻结的查询签名，不读被调
-- 内部数据：
--   币种声明集 = wallet:balances_view() 的键集（§3.3：私有节 balances=[币名]=余额，
--               content 声明即有键，spend/grant 只改值不增删键）；
--   物品声明集 = inventory:stack_limit(id)（§2.10：未声明 → fail("unknown_item")，
--               nil 仅表示"已声明且无上限"；非 unknown_item 的被调错误原样冒泡不转译）；
--   现有数量   = inventory:count(id)（§3.4：无条目 → 0）。
-- 组合无预检漏判论证（§3.5 提交次序冻结；remove_items 扩展批 2026-11-22 修订判定基准：
--   预检与提交同序、逐段模拟"先扣后加"的中间状态判定，不采用净额检查——同币/同物品
--   "扣+加"若按净额（终态=原始-扣+加）判定会绕过扣减不足，如持有 2 扣 5 加 3 净额为 0
--   可过而扣减提交时持有不足；逐段判定对提交时状态完全一致，既不漏判也不保守多拒）：
--   charge 只减且最先提交（提交时该币余额=原始余额）→ 不足判定对原始余额，无漏判；
--   grant_currencies 只增且其次（提交时余额=原始-charge 的中间余额）→ 溢出判定对同一
--   中间余额（同币先扣后加采用中间余额；旧版按原始判定属保守多拒，本批改齐）；
--   remove_items 只减库存且第三提交（此前无任何库存变更，提交时该物品持有=原始持有）
--   → 不足判定对原始持有，无漏判（code 同 inventory:remove：unknown_item /
--   insufficient_stock）；
--   grant_items 只增库存且最后提交（提交时数量=原始-扣减 的中间数量）→ stack_limit/
--   溢出复核对同一中间数量（同物品先扣后加采用中间容量，如上限 5 持有 5"扣 5 加 5"准确
--   放行；旧版按原始判定保守多拒，本批改齐；未扣物品=原始数量，无漏判）。
--
-- 监听器异常界定（§3.5 R3 修订，底座 publish 无捕获，session_state.lua:25-29 直调监听器）：
--   本模块不把异常转译为 blocked/invalid_argument/result；异常携带原始值原样冒泡。
--   run 的两次 pcall 均只服务于 §3.5 语义，不改变异常值：
--   · 主体 pcall（提交/预检段）：内部错误时按提交前快照回滚状态（无部分状态残留，
--     txn_gate.cancel）并以 error(res,0) 原样重抛原始错误值；
--   · 通知段 pcall（txn_gate.notify 内部）：首个监听器异常即中止通知流，状态保持
--     完整已提交（不回滚），窗口清理后原样重抛。
--   已送达通知引发的宿主外部副作用不承诺回滚（§6）。
-- 原子提交（§3.5 R3 修订）：run 冻结为「预检段 → 提交段 → 通知段」——预检全过且
--   提交段全部资源状态变更成功后，才由 txn_gate 按提交序统一送达缓冲事件（事件序列
--   = 提交调用顺序不变）；首个通知回调即可见完整交易新态；业务失败零改动零成功事件；
--   提交段内部错误按快照回滚无半态。
-- 重入防护（§3.5 R3 修订）：门闩按会话隔离（txn_gate 弱键窗口表，取代旧模块级门闩
--   ——同进程多会话互不误拦，跨会话正常交易不受影响），覆盖 transact:run 重入与
--   通知段内直接 wallet/inventory 变更重入（grant/spend/add/remove 经
--   txn_gate.check_mutation 拒绝，不能只防 transact:run 而可从直接 API 破坏提交）；
--   窗口在途重入 → fail("transact_reentry")（编程错误，非 blocked）；preview 纯只读、
--   不设门闩、可重入。
-- 明确提交回执（2026-11-22 剧情命令恢复批）：run 按「预检→提交→通知」段序向 txn_gate
--   写入会话级回执（blocked/内部错误→committed=false；提交段成功→committed=true,
--   notified=false；通知完整送达→notified=true，见 txn_gate.lua 回执节）。run 自身
--   返回值与异常值语义零变化；回执供 story 命令桥异常后显式查询（禁止凭异常类型猜测）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
-- 事务原子性门闩（R3 修订共件，kernel/multi/resources/* 家族内共用；非依赖能力，
-- 不构成对 wallet/inventory 源文件的 require）。
local txn_gate = require("kernel.multi.resources.txn_gate")

local M = {}

-- 整数安全上限（§2.3：Defold Lua 数值为 double，2^53-1 为整数安全上限）。
local MAX_AMOUNT = 2^53 - 1

local CAP_NAME = "transact"

------------------------------------------------------------------
-- 结果构造（对齐 fixture blocked 先例：result{success,outcome,message,lines[,code]}）
------------------------------------------------------------------

local function result(success, outcome, message)
    return { success = success, outcome = outcome, message = message, lines = { message } }
end

local function blocked(code, message)
    local res = result(false, "blocked", message)
    res.code = code
    return res
end

------------------------------------------------------------------
-- plan 形状校验（§2.10 判定次序第一段：形状违规一律 fail invalid_argument，
-- 对整个 plan 先检完毕，才进入逐项未知/量词判定）
------------------------------------------------------------------

local PLAN_KEYS = {
    charge = true, grant_currencies = true, remove_items = true, grant_items = true,
}

-- 键名字节序数组（table.sort 即字节序，对齐 save_sections.lua:51 先例），保证
-- "首个失败"与消息跨宿主可复现。
local function sorted_keys(map)
    local keys = {}
    for key in pairs(map) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    return keys
end

local function group_size(plan, key)
    if type(plan[key]) ~= "table" then
        return 0
    end
    return #sorted_keys(plan[key])
end

-- 校验 [名]=数量 映射：键非空串、数量为 [min_amount, MAX_AMOUNT] 整数（§2.10 形状）。
-- 先逐键查非空串（混合类型键 table.sort 会抛裸错误，故排序前先拦截形状违规）。
local function check_amount_map(map, where, min_amount)
    for key in pairs(map) do
        if not util.is_nonempty_string(key) then
            util.fail("invalid_argument", string.format(
                "%s 的键必须是非空字符串，实际 %s。", where, tostring(key)))
        end
    end
    for _, key in ipairs(sorted_keys(map)) do
        local amount = map[key]
        if not util.is_integer(amount) or amount < min_amount or amount > MAX_AMOUNT then
            util.fail("invalid_argument", string.format(
                "%s[\"%s\"] 的数量必须是 [%d, %d] 内的整数，实际 %s。",
                where, key, min_amount, MAX_AMOUNT, tostring(amount)))
        end
    end
end

-- 校验 plan 的一个键组：存在则必须是表且逐项合法；返回该组是否非空。
local function check_amount_group(plan, key, min_amount)
    local map = plan[key]
    if map == nil then
        return false
    end
    if not util.is_table(map) then
        util.fail("invalid_argument",
            string.format("plan.%s 必须是表，实际 %s。", key, type(map)))
    end
    check_amount_map(map, "plan." .. key, min_amount)
    return next(map) ~= nil
end

local function check_plan_shape(plan)
    if not util.is_table(plan) then
        util.fail("invalid_argument", "transact plan 必须是表，实际 " .. type(plan) .. "。")
    end
    for key in pairs(plan) do
        if not PLAN_KEYS[key] then
            util.fail("invalid_argument", string.format(
                "plan 含未知键 %s（冻结键仅 charge/grant_currencies/remove_items/grant_items）。",
                tostring(key)))
        end
    end
    local has_charge = check_amount_group(plan, "charge", 0)
    local has_grant_currencies = check_amount_group(plan, "grant_currencies", 0)
    local has_remove_items = check_amount_group(plan, "remove_items", 1)
    local has_grant_items = check_amount_group(plan, "grant_items", 1)
    if not (has_charge or has_grant_currencies or has_remove_items or has_grant_items) then
        util.fail("invalid_argument",
            "plan 不得全空：charge/grant_currencies/remove_items/grant_items 四键至少一项非空。")
    end
end

------------------------------------------------------------------
-- 预检（preview 与 run 第一阶段共用：同规则同码，零改动）
-- 逐项按提交段次序遍历（charge 币名字节序 → grant_currencies 币名字节序 →
-- remove_items id 字节序 → grant_items id 字节序），每项内部按 §2.10 次序：
-- 未知 → 量词；首个失败即 blocked。判定基准 = 提交段次序下的中间状态（先扣后加）：
-- charge/remove 不足对原始值判定（提交时=原始），grant 溢出/容量对扣除后的中间值判定
-- （提交时=中间值）——不用净额检查（见文件头"组合无预检漏判论证"）。
------------------------------------------------------------------

local function precheck(wallet_handle, inventory_handle, plan)
    -- wallet:balances_view() 懒取一次（§3.3 声明集见证；deepcopy 纯查询，零改动）
    local wallet_view = nil
    local function balances()
        if wallet_view == nil then
            wallet_view = wallet_handle:balances_view()
        end
        return wallet_view
    end

    -- 中间状态累积（预检局部表，不落任何节；charge/remove 记录本事务已扣量，
    -- 供后续 grant 组换算提交时状态）
    local charged = {}
    local removed = {}

    -- charge：预检规则同 wallet:spend（§3.3：已声明、余额≥amount；charge 最先提交，
    -- 提交时该币余额=原始余额，故对原始判定无漏判）
    if util.is_table(plan.charge) then
        for _, name in ipairs(sorted_keys(plan.charge)) do
            local amount = plan.charge[name]
            local have = balances()[name]
            if have == nil then
                return blocked("unknown_currency", string.format(
                    "事务预检失败（charge）：币种「%s」未声明。", name))
            end
            if have < amount then
                return blocked("insufficient_wallet", string.format(
                    "事务预检失败（charge）：币种「%s」余额不足，需 %d，有 %d。",
                    name, amount, have))
            end
            charged[name] = amount
        end
    end

    -- grant_currencies：预检规则同 wallet:grant（§3.3：已声明、余额+amount≤2^53-1）；
    -- 余额基准 = 原始-charge 的中间余额（提交时状态，同币先扣后加采用中间余额）
    if util.is_table(plan.grant_currencies) then
        for _, name in ipairs(sorted_keys(plan.grant_currencies)) do
            local amount = plan.grant_currencies[name]
            local have = balances()[name]
            if have == nil then
                return blocked("unknown_currency", string.format(
                    "事务预检失败（grant_currencies）：币种「%s」未声明。", name))
            end
            local intermediate = have - (charged[name] or 0)
            if intermediate + amount > MAX_AMOUNT then
                return blocked("wallet_overflow", string.format(
                    "事务预检失败（grant_currencies）：币种「%s」加 %d 将超整数上限 %d（现有 %d）。",
                    name, amount, MAX_AMOUNT, intermediate))
            end
        end
    end

    -- remove_items：预检规则同 inventory:remove（§3.4：已声明、持有≥count，未知先于
    -- 量词）；remove 为首个库存变更（提交时该物品持有=原始持有），对原始判定无漏判
    if util.is_table(plan.remove_items) then
        for _, id in ipairs(sorted_keys(plan.remove_items)) do
            local count = plan.remove_items[id]
            local ok, limit_or_err = pcall(inventory_handle.stack_limit, inventory_handle, id)
            if not ok then
                if type(limit_or_err) == "table" and limit_or_err.code == "unknown_item" then
                    return blocked("unknown_item", string.format(
                        "事务预检失败（remove_items）：物品「%s」未声明。", id))
                end
                error(limit_or_err, 0) -- 非预期被调错误原样冒泡，不转译
            end
            local held = inventory_handle:count(id)
            if held < count then
                return blocked("insufficient_stock", string.format(
                    "事务预检失败（remove_items）：物品「%s」库存不足，需 %d，有 %d。",
                    id, count, held))
            end
            removed[id] = count
        end
    end

    -- grant_items：预检规则同 inventory:add（§3.4：已声明、现有+count≤stack_limit，
    -- nil 则≤2^53-1），含合并现有堆叠后的复核；数量基准 = 原始-扣减 的中间数量
    -- （提交时状态，同物品先扣后加采用中间容量；未扣物品=原始数量）
    if util.is_table(plan.grant_items) then
        for _, id in ipairs(sorted_keys(plan.grant_items)) do
            local count = plan.grant_items[id]
            local ok, limit_or_err = pcall(inventory_handle.stack_limit, inventory_handle, id)
            if not ok then
                if type(limit_or_err) == "table" and limit_or_err.code == "unknown_item" then
                    return blocked("unknown_item", string.format(
                        "事务预检失败（grant_items）：物品「%s」未声明。", id))
                end
                error(limit_or_err, 0) -- 非预期被调错误原样冒泡，不转译
            end
            local existing = inventory_handle:count(id)
            local intermediate = existing - (removed[id] or 0)
            local merged = intermediate + count
            if merged > MAX_AMOUNT then
                return blocked("inventory_overflow", string.format(
                    "事务预检失败（grant_items）：物品「%s」合并 %d 后将超整数上限 %d（现有 %d）。",
                    id, count, MAX_AMOUNT, intermediate))
            end
            if limit_or_err ~= nil and merged > limit_or_err then
                return blocked("stack_limit", string.format(
                    "事务预检失败（grant_items）：物品「%s」合并 %d 后超堆叠上限 %d（现有 %d）。",
                    id, count, limit_or_err, intermediate))
            end
        end
    end

    return nil
end

------------------------------------------------------------------
-- 提交段（§3.5 第二段次序冻结；remove_items 扩展批 2026-11-22 插入第三组）：
-- charge 各币（币名字节序）wallet:spend → grant_currencies 各币（字节序）wallet:grant →
-- remove_items 各 item（id 字节序）inventory:remove（扣减/归零删条目由被调承担）→
-- grant_items 各 item（id 字节序）一次性 inventory:add(整量)。各资源"先扣后加"：
-- 同物品先扣后加使 grant_items 提交时数量=原始-扣减（预检按同一中间数量判定）。
-- 窗口在途（txn_gate.begin 已暂换 session.listeners），
-- 被调发出的全部事件由 txn_gate 按序缓冲、不即时送达（先全部落账后统一通知），
-- 事件序列 = 提交调用顺序（§3.5 R3 修订：通知段统一送达）。被调返回 blocked/未成功
-- 视为底座缺陷 fail("invalid_argument")（§2.5：响亮失败；状态由调用方 run 按快照
-- 回滚，无部分残留）。
------------------------------------------------------------------

local function expect_committed(res, what, key, amount)
    if type(res) ~= "table" or res.success ~= true then
        local detail
        if type(res) == "table" then
            detail = string.format("code=%s outcome=%s",
                tostring(res.code), tostring(res.outcome))
        else
            detail = "返回值类型 " .. type(res)
        end
        util.fail("invalid_argument", string.format(
            "提交段被调 %s(\"%s\", %s) 未成功（%s）——视为底座缺陷，响亮失败，不回滚不补偿。",
            what, key, tostring(amount), detail))
    end
end

local function commit(wallet_handle, inventory_handle, plan, applied)
    if util.is_table(plan.charge) then
        for _, name in ipairs(sorted_keys(plan.charge)) do
            local amount = plan.charge[name]
            expect_committed(wallet_handle:spend(name, amount), "wallet:spend", name, amount)
            applied.charged[name] = amount
        end
    end
    if util.is_table(plan.grant_currencies) then
        for _, name in ipairs(sorted_keys(plan.grant_currencies)) do
            local amount = plan.grant_currencies[name]
            expect_committed(wallet_handle:grant(name, amount), "wallet:grant", name, amount)
            applied.granted_currencies[name] = amount
        end
    end
    if util.is_table(plan.remove_items) then
        for _, id in ipairs(sorted_keys(plan.remove_items)) do
            local count = plan.remove_items[id]
            expect_committed(inventory_handle:remove(id, count), "inventory:remove", id, count)
            applied.removed_items[id] = count
        end
    end
    if util.is_table(plan.grant_items) then
        for _, id in ipairs(sorted_keys(plan.grant_items)) do
            local count = plan.grant_items[id]
            expect_committed(inventory_handle:add(id, count), "inventory:add", id, count)
            applied.granted_items[id] = count
        end
    end
end

------------------------------------------------------------------
-- run 三段主体（预检段 → 提交段；通知段由 handle:run 在主体成功后驱动）
------------------------------------------------------------------

local function run_body(wallet_handle, inventory_handle, plan)
    -- 预检段：与 preview 同规则同码全量复核；任何业务失败 blocked 返回，
    -- 状态零变化、零成功事件（窗口内无任何提交调用、缓冲为空）。
    check_plan_shape(plan)
    local first_failure = precheck(wallet_handle, inventory_handle, plan)
    if first_failure ~= nil then
        return first_failure
    end
    -- 提交段（次序冻结；事件由 txn_gate 缓冲）。applied 仅含 plan 实际提供的键组
    -- （§3.5 形状冻结；remove_items 扩展批：applied.removed_items 同规则——仅在
    -- plan 实际提供 remove_items 时出现，旧调用返回形状不变）。
    local applied = {}
    if util.is_table(plan.charge) then
        applied.charged = {}
    end
    if util.is_table(plan.grant_currencies) then
        applied.granted_currencies = {}
    end
    if util.is_table(plan.remove_items) then
        applied.removed_items = {}
    end
    if util.is_table(plan.grant_items) then
        applied.granted_items = {}
    end
    commit(wallet_handle, inventory_handle, plan, applied)
    -- 提交段全部成功（本函数不含通知；结果由 handle:run 交 txn_gate.notify 送达）。
    local res = result(true, "executed", "事务已提交。")
    res.applied = applied
    return res
end

------------------------------------------------------------------
-- def 工厂（§3.1）
------------------------------------------------------------------

local function setup(ctx)
    util.expect(util.is_table(ctx), "transact setup 需要 ctx 表。")
    util.expect(type(ctx.capability) == "function", "transact setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- 依赖 handle（§3.1：setup_order 保证 inventory/wallet 先行 setup，此处必已就绪；
    -- capabilities 数组缺任一依赖时注册期已 fail("unknown_capability")，不会进入 setup）。
    local inventory_handle = ctx.capability("inventory")
    local wallet_handle = ctx.capability("wallet")

    -- 私有节（§3.3 懒建）：协调者无状态，setup 清节即幂等。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    local handle = {}

    ------------------------------------------------------------------
    -- 业务 API（§3.5）
    ------------------------------------------------------------------

    -- preview：只读预检。不改任何节、不设门闩、可重入（含 run 执行中，§5.3）。
    -- 成功消息计数顺序 = 提交段次序；无 remove_items 的 plan 沿用旧三组格式
    -- （旧调用返回逐字节不变）。
    function handle:preview(plan)
        check_plan_shape(plan)
        local first_failure = precheck(wallet_handle, inventory_handle, plan)
        if first_failure ~= nil then
            return first_failure
        end
        local message
        if util.is_table(plan.remove_items) then
            message = string.format(
                "事务预检通过：扣款 %d 项、发币 %d 项、扣物品 %d 项、发物品 %d 项。",
                group_size(plan, "charge"),
                group_size(plan, "grant_currencies"),
                group_size(plan, "remove_items"),
                group_size(plan, "grant_items"))
        else
            message = string.format(
                "事务预检通过：扣款 %d 项、发币 %d 项、发物品 %d 项。",
                group_size(plan, "charge"),
                group_size(plan, "grant_currencies"),
                group_size(plan, "grant_items"))
        end
        return result(true, "feasible", message)
    end

    -- run：三段次序冻结（§3.5 R3 修订）——预检段（全量复核，业务失败 blocked 零改动
    -- 零成功事件）→ 提交段（全部资源状态变更成功；事件由 txn_gate 缓冲不送达）→
    -- 通知段（txn_gate.notify 按提交序统一送达；首个通知回调可见完整交易新态）。
    -- 门闩按会话（R3 修订）：begin 进入即置位；正常/业务失败/内部错误/通知异常全部
    -- 路径复位（txn_gate 承担）。pcall 唯一目的 = 内部错误时按快照回滚无半态 + 原始
    -- 错误值原样重抛（error(res,0)，不转译为任何 result 形状）。
    function handle:run(plan)
        txn_gate.begin(session) -- 在途重入 → fail("transact_reentry")（§3.5）；回执已清空
        local snapshot = txn_gate.snapshot(session) -- 内部准备：提交段回滚依据
        local ok, res = pcall(run_body, wallet_handle, inventory_handle, plan)
        if not ok then
            -- 内部错误（含提交段被调 blocked 的底座缺陷 fail）：按快照回滚——无部分
            -- 状态残留；缓冲事件丢弃（通知未发出、无宿主外部副作用）；门闩复位。
            txn_gate.cancel(session, snapshot)
            txn_gate.mark_uncommitted(session) -- 明确回执（2026-11-22）：内部错误回滚=未提交
            error(res, 0) -- 原始错误值原样冒泡（不变值不改形）
        end
        if type(res) ~= "table" or res.success ~= true then
            -- 预检段业务失败：状态零变化、零成功事件（缓冲本为空），门闩复位。
            txn_gate.cancel(session, nil)
            txn_gate.mark_uncommitted(session) -- 明确回执（2026-11-22）：业务 blocked=未提交
            return res
        end
        -- 提交段全部成功：先写明确回执 committed=true/notified=false（提交/通知段边界
        -- ——通知中断时 story 命令桥据此置恢复标记），再通知段统一送达缓冲事件
        -- （保持完整已提交状态）。
        txn_gate.mark_committed(session)
        txn_gate.notify(session)
        txn_gate.mark_notified(session) -- 通知段完整送达（notify 异常时不可达，回执保持 false）
        return res
    end

    ------------------------------------------------------------------
    -- 可选回调（§3.6；调用约定归一：首参为 handle 本身（冒号约定）则左移，
    -- 对齐 fixture load_data/validate 先例）
    ------------------------------------------------------------------

    -- save_data：协调者无状态 → 恒空表
    --（save_sections.export 以 dot 调 handle.save_data(state)，save_sections.lua:127）。
    function handle.save_data()
        return {}
    end

    -- validate：非空表 → 坏档消息（含字段名与实际值，§3.6）；nil 通过。
    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("transact 存档 data 必须是表，实际 %s。", type(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "transact 存档 data 必须为空表（协调者无状态），实际 data 含 %d 个键。", count)
        end
        return nil
    end

    -- load_data：清-重填私有节（深拷贝逐键，对齐 fixture load_data 先例）；
    -- transact 节应经 validate 保证为空表，此处不做重复坏档拦截（§3.6）。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "load_data 需要 state 表。")
        util.expect(util.is_table(data), "load_data 需要 data 表。")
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
        requires = { "inventory", "wallet" },
        setup = setup,
    }
end

return M
