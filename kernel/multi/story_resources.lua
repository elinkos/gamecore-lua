-- kernel/multi/story_resources.lua -- 可选剧情资源组合桥（独占新文件，2026-11-22）。
-- 合同：.zcode/story-resources-contract.md（2026-11-22）。
--
-- 定位：把资源能力族（wallet/inventory/rules/transact）接到可选 story 能力的宿主扩展
-- 端口（story.def options.predicates/commands/variables 冻结面，story.lua:153-205 装载、
-- story.lua:355-405 运行期端口）上——查询条件进 when，声明式效果进 "transact" 命令，
-- 效果全权委托 rules:apply（其内部 transact:run 预检→提交→通知三段冻结）。本模块
-- 零复制剧情执行器/装载器、零自有资源存储、零自有事务、零预检复刻——story 能力与
-- 资源族源文件零改动、零 require（黑盒依赖合同冻结签名）。
--
-- 装配（合同 §2）：宿主先 wire() 产 kit，三件套传入 story.def（predicates/commands/
-- variables——story.def 对表深拷贝、函数引用保留，util.lua:51-60，闭包经 kit 表惰性
-- 解析跨拷贝存活），桥 def{kit=kit, effects=…} 排注册数组末位（requires={story,
-- inventory,wallet[,rules]}，注册期 unknown_capability 兜底 capability.lua:93-96）。
-- kit 是一次会话装配的耗材：绑定第二会话 → setup fail invalid_argument（双会话隔离守卫）。
--
-- 查询词表（合同 §3，对齐 kernel/multi/resources/expression.lua 先例）：
--   谓词（严格 boolean）：has(item,count≥1) / not_have(item) / can_spend(cur,amount≥0)，
--     arity 冻结 2/1/2；声明性探针（inventory:stack_limit / wallet:balances_view 键集）
--     未声明 id/币 → unknown_item/unknown_currency 响亮拒绝（偏离只在桥面，原语零改动）。
--   变量（严格 number）：count_<item_id> / balance_<currency>；其余名 nil →
--     EXPRT_VAR_UNKNOWN。when 只读、零写 API（写路径只在 §4 命令面且需显式 effects=true）。
-- 效果词表（合同 §4）：story 命令 "transact"，args[1]=rules rule {conditions?,effects}，
--   原样委托 rules:apply——success=false（业务 blocked：资源不足/未知定义/条件未满足…）
--   → 桥抛 story_command_blocked（携带原 result）：资源不足不得悄悄当成功跳过奖励/扣款；
--   此刻零状态零事件（transact 预检 blocked 恒零改动），机器游标停留命令步
--   （story_machine.lua:251-253 增量在端口返回之后）、pending=nil。
--   【提交握手（2026-11-22 剧情命令恢复批，修订本批旧"存档不变量闭合"结论）】：
--   命令异常后由 story 适配层显式查询本桥回执钩子（commands.transact.receipt →
--   txn_gate.receipt：blocked/内部错误=committed=false；已提交但通知未完成=
--   committed=true,notified=false）——不凭异常类型猜测：未提交不置恢复标记（恢复时
--   重执行，不悄悄跳过），已提交未通知完成由适配层在 runtime 置可持久化恢复标记
--   applied_command=true（随游标入档/校验/恢复，机器消费跳过重执行→恰一次），由此
--   pending=nil 的 mid-advance 恢复态可入档（story validate 按 applied_command 严格
--   校验：与 pending 互斥、游标末端必须命令步）；事务窗口在途（提交/通知段，宿主栈上
--   唯一可能是通知回调）时本桥 save_data 明确拒绝导出（save_in_transaction）——危险栈
--   内不得导出无恢复标记的"已提交未越步"必坏档。事务通知外部副作用不回滚、不承诺
--   崩溃时磁盘原子性（resources-contract §6 冻结口径不变）。
--   监听器异常发生在完整提交之后：原值经桥原样冒泡（零 pcall 零转译），状态保持已提交、
--   同会话 reply→not_waiting/start→story_busy、恢复入口 story:resume（消费标记继续）、
--   事务窗口必复位（txn_gate 承担）——未提交/已提交的判定只看回执，不看异常类型。
--
-- 存档（合同 §5，2026-11-22 提交握手批增补 save_data 拒绝面）：桥无状态，节
-- "story_resources" 恒空——save_data→{}（事务窗口在途时 fail save_in_transaction 明确
-- 拒绝导出）/ validate 拒非空表 / load_data 清-重填（对齐 rules.lua:349-388 先例）；
-- 资源在 wallet/inventory 节、游标与恢复标记在 story 节，桥不转存不过桥（不把资源写入
-- story 私有状态或通用根状态）。
--
-- 硬约束（合同 §7，2026-11-22 提交握手批修订）：require 白名单恰 {kernel.util,
-- kernel.multi.session_state, kernel.multi.resources.txn_gate}——txn_gate 为资源族
-- 模块级共件（非能力源文件依赖），本批授权的明确提交回执读取面（clear_receipt/
-- receipt，回执写入在 transact:run）；仍禁 legacy 十模块与 story/wallet/inventory/
-- rules/transact 源文件；无动态执行/IO 通道；零专名；不写 state.output；模块级零
-- 可变共享状态。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
-- 明确提交回执读取（2026-11-22 提交握手批；模块级共件，非能力依赖——运行期经
-- ctx.capability 取的 handle 面零变化）。
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "story_resources"
local TRANSACT_COMMAND = "transact"

-- 前向声明：setup 在 M.def 之后定义（def 返回的闭包捕获本局部，story.lua:88-89 先例）。
local setup

local M = {}

------------------------------------------------------------------
-- 形状工具（消息含字段名与实际值；对齐 inventory.lua:76-84 先例）
------------------------------------------------------------------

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
-- kit 惰性解析（合同 §2）：闭包捕获 kit 表本体，桥 setup 绑定 __impl/__session。
-- story.def 对 predicates/commands 深拷贝只复制表结构，函数引用原样穿越——
-- 拷贝后的注册表与原 kit 共享同一批闭包，绑定后全部就绪。
------------------------------------------------------------------

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "story_resources 桥尚未绑定会话：%s 被调时 kit 未传入 story_resources.def"
                .. "（或桥未完成 setup）。", what))
    end
    return impl
end

-- 声明性探针（合同 §3）：未声明 id/币响亮拒绝，绝不静默 0/false（正负向皆然）。
local function probe_item(impl, item_id, what)
    -- inventory:stack_limit 冻结语义：未声明 fail("unknown_item")；已声明返回上限或
    -- nil（nil=已声明且无上限）——探针只取其声明性，丢弃上限值（expression.lua:244-248 先例）。
    impl.inventory:stack_limit(item_id)
end

local function probe_currency(impl, currency, what)
    -- 币种声明集见证（同 transact.lua:181-188 预检先例）：balances_view 键集。
    local view = impl.wallet:balances_view()
    if view[currency] == nil then
        util.fail("unknown_currency",
            string.format("story_resources %s 引用的币种未声明：%s。", what, show(currency)))
    end
end

------------------------------------------------------------------
-- wire 工厂（合同 §2）：产 kit（story.def 三件套）。
------------------------------------------------------------------

local WIRE_OPT_KEYS = { effects = true }

-- kit 谓词形状检查（先形状后探针，家族判定次序第一环；消息点名通道）。
local function expect_item_id(item_id, what)
    if not util.is_nonempty_string(item_id) then
        util.fail("invalid_argument", string.format(
            "story_resources %s 需要 item_id（非空字符串），实际 %s。", what, show(item_id)))
    end
end

local function expect_currency(currency, what)
    if not util.is_nonempty_string(currency) then
        util.fail("invalid_argument", string.format(
            "story_resources %s 需要 currency（非空字符串），实际 %s。", what, show(currency)))
    end
end

local function expect_count(count, what)
    if not util.is_integer(count) or count < 1 then
        util.fail("invalid_argument", string.format(
            "story_resources %s 需要 count（整数≥1，零个请用 not_have），实际 %s。",
            what, show(count)))
    end
end

local function expect_amount(amount, what)
    if not util.is_integer(amount) or amount < 0 then
        util.fail("invalid_argument", string.format(
            "story_resources %s 需要 amount（整数≥0），实际 %s。", what, show(amount)))
    end
end

function M.wire(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "story_resources.wire 需要 opts 表或 nil，实际 " .. type(opts) .. "。")
    end
    local effects = false
    if opts ~= nil then
        for key in pairs(opts) do
            if not WIRE_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "story_resources.wire opts 含未知键 %s（冻结键仅 effects）。", show(key)))
            end
        end
        if opts.effects ~= nil then
            if type(opts.effects) ~= "boolean" then
                util.fail("invalid_argument", string.format(
                    "story_resources.wire opts.effects 必须为 boolean 或 nil，实际 %s。",
                    show(opts.effects)))
            end
            effects = opts.effects
        end
    end

    -- kit：闭包组捕获 kit 本体（惰性解析 __impl）；wire/def 每次调用产新闭包组，
    -- 模块级零可变共享状态（合同 §7）。
    local kit = { __wire = true, __mode = effects, __session = nil, __impl = nil }

    kit.predicates = {
        has = {
            arity = 2,
            fn = function(args)
                local impl = impl_of(kit, "谓词 has")
                local item_id, count = args[1], args[2]
                expect_item_id(item_id, "谓词 has")
                expect_count(count, "谓词 has")
                probe_item(impl, item_id, "谓词 has")
                return impl.inventory:has(item_id, count) -- 冻结语义：严格 boolean
            end,
        },
        not_have = {
            arity = 1,
            fn = function(args)
                local impl = impl_of(kit, "谓词 not_have")
                local item_id = args[1]
                expect_item_id(item_id, "谓词 not_have")
                probe_item(impl, item_id, "谓词 not_have")
                return impl.inventory:count(item_id) == 0 -- "0 个为不持有"（严格 boolean）
            end,
        },
        can_spend = {
            arity = 2,
            fn = function(args)
                local impl = impl_of(kit, "谓词 can_spend")
                local currency, amount = args[1], args[2]
                expect_currency(currency, "谓词 can_spend")
                expect_amount(amount, "谓词 can_spend")
                probe_currency(impl, currency, "谓词 can_spend")
                return impl.wallet:can_spend(currency, amount) -- 冻结语义：严格 boolean
            end,
        },
    }

    if effects then
        kit.commands = {
            [TRANSACT_COMMAND] = {
                arity = { 1, 1 },
                fn = function(args)
                    local impl = impl_of(kit, "命令 " .. TRANSACT_COMMAND)
                    if impl.rules == nil then
                        -- 防御面（def/wire 模式不一致已在 def 期拒绝；到达此处属装配缺陷）。
                        util.fail("unknown_capability",
                            "story_resources 效果通道未启用：需以 def{effects=true} 注册"
                                .. "并先注册 rules 能力。")
                    end
                    -- 提交回执窗口起点（2026-11-22 提交握手批）：先清上一轮运行回执——
                    -- 本命令本次执行的回执自此起算（transact:run begin 亦清一次双保险），
                    -- blocked/内部错误/通知中断的回执咨询只反映本次运行，杜绝陈旧回执
                    -- 误标恢复点。
                    txn_gate.clear_receipt(impl.session)
                    -- 效果全权委托 rules:apply（合同 §4）：其冻结校验/条件门/transact:run
                    -- 三段（预检→提交→通知）原样生效。本桥零预检零 pcall 零转译。
                    local res = impl.rules:apply(args[1])
                    if type(res) ~= "table" or res.success ~= true then
                        -- 业务 blocked（资源不足/未知定义/条件未满足/容量上限…）：不得悄悄
                        -- 当成功跳过奖励/扣款——抛 story_command_blocked（携带原 result）。
                        -- 此刻 transact 预检 blocked 恒零改动零事件；机器游标停留命令步
                        -- （增量在端口返回之后）；回执=committed=false（未提交），恢复时
                        -- 重执行（story 适配层查询回执后不置恢复标记）。
                        local detail = type(res) == "table" and tostring(res.message)
                            or tostring(res)
                        local code = type(res) == "table" and tostring(res.code) or "blocked"
                        error({
                            code = "story_command_blocked",
                            message = string.format(
                                "剧情资源命令 %s 未执行（业务失败 %s，零状态变更，"
                                    .. "游标停留于命令步）：%s",
                                TRANSACT_COMMAND, code, detail),
                            result = res,
                        }, 0)
                    end
                    -- success：正常返回（机器推进游标越过命令步，剧情继续）。
                end,
                -- 提交回执钩子（story.def commands 可选面，2026-11-22 提交握手批）：
                -- story 适配层在命令异常后显式查询（pcall 包裹调用，钩子失败不掩盖原
                -- 异常）——回执语义见 txn_gate（未提交=false/已提交未通知完成=true,false/
                -- 完整=true,true）。
                receipt = function()
                    local impl = impl_of(kit, "命令 " .. TRANSACT_COMMAND .. " 回执")
                    return txn_gate.receipt(impl.session)
                end,
            },
        }
    else
        kit.commands = {}
    end

    -- 变量通道（严格 number）：count_<item_id> / balance_<currency>；其余名 nil →
    -- EXPRT_VAR_UNKNOWN（未知变量显式拒绝，expression.lua:261-278 同构）。
    kit.variables = function(name)
        if type(name) == "string" then
            if name:sub(1, 6) == "count_" then
                local item_id = name:sub(7)
                if item_id ~= "" then
                    local impl = impl_of(kit, "变量 " .. name)
                    probe_item(impl, item_id, "变量 " .. name)
                    return impl.inventory:count(item_id) -- 严格 number
                end
            elseif name:sub(1, 8) == "balance_" then
                local currency = name:sub(9)
                if currency ~= "" then
                    local impl = impl_of(kit, "变量 " .. name)
                    probe_currency(impl, currency, "变量 " .. name)
                    return impl.wallet:balance(currency) -- 严格 number
                end
            end
        end
        return nil
    end

    return kit
end

------------------------------------------------------------------
-- def 工厂（合同 §2）：opts{effects=boolean|nil, kit=kit|nil}。
------------------------------------------------------------------

local DEF_OPT_KEYS = { effects = true, kit = true }

local function check_kit(kit, effects)
    if not util.is_table(kit) or kit.__wire ~= true
        or not util.is_table(kit.predicates) or not util.is_table(kit.commands)
        or type(kit.variables) ~= "function" then
        util.fail("invalid_argument",
            "story_resources.def options.kit 必须是 story_resources.wire 的产物表。")
    end
    if kit.__mode ~= effects then
        util.fail("invalid_argument", string.format(
            "story_resources.def options.kit 与 effects 模式不一致（kit %s / def %s）——"
                .. "效果命令注入面必须与依赖面一致。",
            tostring(kit.__mode), tostring(effects)))
    end
end

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "story_resources.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local effects = false
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "story_resources.def options 含未知键 %s（冻结键仅 effects/kit）。",
                    show(key)))
            end
        end
        if opts.effects ~= nil then
            if type(opts.effects) ~= "boolean" then
                util.fail("invalid_argument", string.format(
                    "story_resources.def options.effects 必须为 boolean 或 nil，实际 %s。",
                    show(opts.effects)))
            end
            effects = opts.effects
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if kit ~= nil then
        check_kit(kit, effects)
    end

    return {
        name = CAP_NAME,
        version = 1,
        requires = effects
            and { "story", "inventory", "wallet", "rules" }
            or { "story", "inventory", "wallet" },
        setup = function(ctx)
            return setup(ctx, { kit = kit, effects = effects })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle（合同 §2/§5）：绑定 kit + 无状态节
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "story_resources setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "story_resources setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "story_resources setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- kit 绑定（合同 §2）：一次会话装配一只 kit；复用 → invalid_argument（双会话隔离守卫）。
    local kit = opts.kit
    if kit ~= nil then
        if kit.__session ~= nil then
            util.fail("invalid_argument",
                "story_resources kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话"
                    .. "装配的耗材；restore 请重新 wire）。")
        end
        kit.__session = session
        kit.__impl = {
            inventory = ctx.capability("inventory"),
            wallet = ctx.capability("wallet"),
            rules = opts.effects and ctx.capability("rules") or nil,
            session = session, -- 提交回执读取面（txn_gate.clear_receipt/receipt，2026-11-22）
        }
    end

    -- 桥无状态（合同 §5）：setup 清节即幂等，存档节最小化为空表。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- handle：零业务 API（查询在 when 面、效果只在命令面；宿主经资源族 handle 显式变更），
    -- 仅存档回调（§5）。
    local handle = {}

    -- save_data：恒空表（save_sections.export 以 dot 调 handle.save_data(state)，
    -- save_sections.lua:126-131）；事务窗口在途（提交段/通知段）时明确拒绝导出
    -- （2026-11-22 提交握手批：危险栈内 save → fail save_in_transaction——通知回调栈内
    -- 导出会捕获"已提交但游标未越过命令"的无恢复标记态，restore 后重执行=重复扣款
    -- 风险；窗口在途时宿主栈上唯一可能是事务通知回调，拒绝是保守且明确的统一口径）。
    function handle.save_data()
        if txn_gate.active(session) then
            util.fail("save_in_transaction", string.format(
                "story_resources 存档导出拒绝：本会话事务窗口在途（提交段/通知段），"
                    .. "危险栈内不得导出存档——请在外层捕获事务异常、经 story:resume "
                    .. "消费恢复标记后再存档。"))
        end
        return {}
    end

    -- validate：非表 / 非空表 → 坏档消息（含实际键数）；空表通过（返回 nil）。
    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("story_resources 存档 data 必须是表，实际 %s。", show(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "story_resources 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。",
                count)
        end
        return nil
    end

    -- load_data：清-重填私有节（深拷贝逐键，对齐 rules.lua:372-388 先例）；
    -- story_resources 节应经 validate 保证为空表，此处不做重复坏档拦截（合同 §5）。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "story_resources load_data 需要 state 表。")
        util.expect(util.is_table(data), "story_resources load_data 需要 data 表。")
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
