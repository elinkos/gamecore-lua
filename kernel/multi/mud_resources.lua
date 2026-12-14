-- kernel/multi/mud_resources.lua -- 可选 mud↔resources 组合桥（独占新文件，2026-11-22）。
-- 合同：.zcode/optional-mud-contract.md §4.4（任务 D，可并行）。
--
-- 定位：把资源能力族（inventory/wallet/rules）接到 mud 机器的 rules 端口
-- （mud_machine §4.1）上——transact 效果（multi 新词表）全权委托 rules handle apply
-- （黑盒冻结签名：rule 形状→conditions 门→transact:run 预检→提交→通知三段冻结，
-- rules.lua:333-340）+ 提交回执读取（txn_gate.receipt/clear_receipt，
-- story_resources.lua:49-60 先例）。本模块零复制资源逻辑、零自有事务、零预检复刻——
-- 资源族源文件零改动、零 require（黑盒依赖合同冻结签名）。
--
-- 装配（范式=story_resources.lua:1-15/315-356）：宿主先 wire({effects}) 产 kit，kit
-- 传入 mud.def（options.resources_kit，表深拷贝快照、函数引用保留）与
-- mud_resources.def{kit=kit, effects=…}（requires={mud,inventory,wallet[,rules]}，
-- 注册期缺依赖 unknown_capability，capability.lua:93-96；effects=false 仅查询面——
-- 本批查询通道为空、rules_port=nil，效果通道须 effects=true）。kit 是一次会话装配的
-- 耗材：绑定第二会话 → setup fail invalid_argument（双会话隔离守卫）。restore 请重新
-- wire。
--
-- 端口语义（合同 §7）：kit.rules_port.apply(rule)——先 clear_receipt（本效果本次执行
-- 的回执自此起算，杜绝陈旧回执误标恢复点，story_resources.lua:229-230 先例）再委托
-- rules:apply；success=false（业务 blocked：资源不足/条件未满足…）由机器转 blocked
-- （携带原 result 码），资源侧零改动由 transact 预检冻结保证；异常（含通知监听器
-- 异常）原值冒泡——机器在异常路径经 rules_port.receipt 显式查询回执（committed=true
-- 且 notified~=true → mud 节置 pending_rule 恰一次恢复标记；未提交不置标记，恢复重
-- 执行不悄悄跳过）。receipt()=txn_gate.receipt(session) 只读查询（窗口已清而回执保留
-- ——通知异常冒泡后的读取时刻）。
--
-- 存档（范式=story_resources.lua:401-447）：桥无状态，节 "mud_resources" 恒空——
-- save_data→{} / validate 拒非空表 / load_data 清-重填；资源在 wallet/inventory 节、
-- pending_rule 在 mud 节，桥不转存不过桥。
--
-- 硬约束（合同 §7 十键守卫）：require 白名单恰 {kernel.util, kernel.multi.session_state,
-- kernel.multi.resources.txn_gate}——txn_gate 为资源族模块级共件（非能力源文件依赖），
-- 明确提交回执读取面（clear_receipt/receipt，回执写入在 transact:run）；仍禁 legacy
-- 十模块与 wallet/inventory/rules/transact/mud 源文件；无动态执行/IO 通道；零专名；
-- 不写 state.output；模块级零可变共享状态。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
-- 明确提交回执读取（模块级共件，非能力依赖——运行期经 ctx.capability 取的 handle 面
-- 零变化，story_resources.lua:58-60 先例）。
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "mud_resources"

-- 前向声明：setup 在 M.def 之后定义。
local setup

local M = {}

------------------------------------------------------------------
-- kit 惰性解析（story_resources.lua:90-98 先例）
------------------------------------------------------------------

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "mud_resources 桥尚未绑定会话：%s 被调时 kit 未传入 mud_resources.def"
                .. "（或桥未完成 setup）。", what))
    end
    return impl
end

------------------------------------------------------------------
-- wire 工厂（合同 §4.4）：opts{effects=boolean|nil}，产 kit（rules 端口）。
------------------------------------------------------------------

local WIRE_OPT_KEYS = { effects = true }

local function check_kit(kit, effects)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__kind ~= CAP_NAME
        or kit.__mode ~= effects then
        util.fail("invalid_argument",
            "mud_resources.def options.kit 必须是 mud_resources.wire 的产物表"
                .. "（且与 effects 模式一致）。")
    end
    if effects then
        if not util.is_table(kit.rules_port)
            or type(kit.rules_port.apply) ~= "function"
            or type(kit.rules_port.receipt) ~= "function" then
            util.fail("invalid_argument",
                "mud_resources.def options.kit 必须是 mud_resources.wire 的产物表"
                    .. "（effects=true 时 rules_port 缺失）。")
        end
    elseif kit.rules_port ~= nil then
        util.fail("invalid_argument",
            "mud_resources.def options.kit 与 effects 模式不一致"
                .. "（kit 携带 rules_port 而 def effects=false）。")
    end
end
M.check_kit = check_kit

function M.wire(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "mud_resources.wire 需要 opts 表或 nil，实际 " .. type(opts) .. "。")
    end
    local effects = false
    if opts ~= nil then
        for key in pairs(opts) do
            if not WIRE_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "mud_resources.wire opts 含未知键 %s（冻结键仅 effects）。", tostring(key)))
            end
        end
        if opts.effects ~= nil then
            if type(opts.effects) ~= "boolean" then
                util.fail("invalid_argument", string.format(
                    "mud_resources.wire opts.effects 必须为 boolean 或 nil，实际 %s。",
                    tostring(opts.effects)))
            end
            effects = opts.effects
        end
    end

    -- kit：闭包组捕获 kit 本体（惰性解析 __impl）；wire/def 每次调用产新闭包组，
    -- 模块级零可变共享状态（合同 §7）。
    local kit = { __wire = true, __kind = CAP_NAME, __mode = effects,
        __session = nil, __impl = nil }

    if effects then
        -- rules 端口（mud_machine §4.1 形状 + receipt 回执面）。
        kit.rules_port = {
            apply = function(rule)
                local impl = impl_of(kit, "rules 端口 apply")
                -- 提交回执窗口起点：先清上一轮运行回执——本效果本次执行的回执自此起算
                -- （transact:run begin 亦清一次双保险），杜绝陈旧回执误标恢复点。
                txn_gate.clear_receipt(impl.session)
                -- 效果全权委托 rules:apply（合同 §7）：其冻结校验/条件门/transact:run
                -- 三段（预检→提交→通知）原样生效。本桥零预检零 pcall 零转译。
                return impl.rules:apply(rule)
            end,
            receipt = function()
                local impl = impl_of(kit, "rules 端口 receipt")
                return txn_gate.receipt(impl.session)
            end,
        }
    else
        kit.rules_port = nil -- 仅查询面（本批查询通道为空）
    end

    return kit
end

------------------------------------------------------------------
-- def 工厂（合同 §4.4）：opts{effects=boolean|nil, kit=wire 产物}。
------------------------------------------------------------------

local DEF_OPT_KEYS = { effects = true, kit = true }

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "mud_resources.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local effects = false
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "mud_resources.def options 含未知键 %s（冻结键仅 effects/kit）。",
                    tostring(key)))
            end
        end
        if opts.effects ~= nil then
            if type(opts.effects) ~= "boolean" then
                util.fail("invalid_argument", string.format(
                    "mud_resources.def options.effects 必须为 boolean 或 nil，实际 %s。",
                    tostring(opts.effects)))
            end
            effects = opts.effects
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if kit == nil then
        util.fail("invalid_argument",
            "mud_resources.def options.kit 必须是 mud_resources.wire 的产物表（缺 kit）。")
    end
    check_kit(kit, effects)

    return {
        name = CAP_NAME,
        version = 1,
        requires = effects
            and { "mud", "inventory", "wallet", "rules" }
            or { "mud", "inventory", "wallet" },
        setup = function(ctx)
            return setup(ctx, { kit = kit, effects = effects })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle：绑定 kit + 无状态节
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "mud_resources setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "mud_resources setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "mud_resources setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- kit 绑定（合同 §4.4）：一次会话装配一只 kit；复用 → invalid_argument（双会话
    -- 隔离守卫）。
    local kit = opts.kit
    if kit.__session ~= nil then
        util.fail("invalid_argument",
            "mud_resources kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话装配的"
                .. "耗材；restore 请重新 wire）。")
    end
    kit.__session = session
    kit.__impl = {
        inventory = ctx.capability("inventory"),
        wallet = ctx.capability("wallet"),
        rules = opts.effects and ctx.capability("rules") or nil,
        session = session, -- 提交回执读取面（txn_gate.clear_receipt/receipt）
    }

    -- 桥无状态（范式=story_resources.lua:386-390）：setup 清节即幂等，存档节最小化。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- handle：零业务 API（效果面经 kit.rules_port→rules handle），仅存档回调。
    local handle = {}

    -- save_data：恒空表；事务窗口在途（提交段/通知段）时明确拒绝导出
    -- （范式=story_resources.lua:401-409：危险栈内 save → fail save_in_transaction——
    -- 通知回调栈内导出会捕获"已提交但 pending_rule 未置"的无恢复标记态，restore 后
    -- 重执行=重复扣款风险；合同 §12 resources 桥验收项）。
    function handle.save_data()
        if txn_gate.active(session) then
            util.fail("save_in_transaction", string.format(
                "mud_resources 存档导出拒绝：本会话事务窗口在途（提交段/通知段），"
                    .. "危险栈内不得导出存档——请在外层捕获事务异常、待 mud 节置"
                    .. " pending_rule 恢复标记后再存档。"))
        end
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("mud_resources 存档 data 必须是表，实际 %s。", tostring(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "mud_resources 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。", count)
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
        util.expect(util.is_table(st), "mud_resources load_data 需要 state 表。")
        util.expect(util.is_table(data), "mud_resources load_data 需要 data 表。")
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

return M
