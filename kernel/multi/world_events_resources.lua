-- kernel/multi/world_events_resources.lua -- 可选 world_events↔resources 资源效果桥
-- （独占新文件，2026-11-30）。合同：.zcode/world-events-effects-contract.md（§2/§3.1）。
--
-- 定位：把可选 world_events 能力事件声明的资源效果（effects.resources.transact 规则，
-- world_events.lua 引擎只透传零解释）接到资源族 rules handle——订阅
-- "world_event_triggered"，每通知恰一次：clear_receipt → rules:apply（黑盒三段冻结：
-- 预检→提交→通知，rules.lua:333-340）→ 读 txn_gate.receipt；未提交 →
-- fail("world_event_effects_blocked")（事件已触发、set_attributes 已应用不回滚——
-- 链非原子先例 WORLD-EVENTS-BOUNDS ④；资源侧零副作用，资源不足不得悄悄当成功）。
-- 本模块零复制资源逻辑、零自有事务、零预检复刻——资源族与 world_events 源文件零
-- require（黑盒依赖合同冻结签名）。旗标面（C# setFlag/lifeAttributes）不在本桥：
-- 旗标联动走既有 world_events_story 桥（合同 §6 非目标）。
--
-- 装配（范式=story_resources.lua:152-356）：宿主先 wire{effects=true} 产 kit，def{kit,
-- effects=true} 排注册数组末位（requires={world_events,inventory,wallet,rules}，注册期
-- 缺依赖 unknown_capability，capability.lua:93-96）。kit 一次会话耗材：绑定第二会话
-- → setup fail invalid_argument；restore 请重新 wire。
--
-- 内容自校验（合同 §3.1，setup 期）：遍历 ctx.content.world_events.events，
-- effects.resources 恰 {transact=rule}、rule 恰 {conditions?, effects?} 键（深层形状归
-- rules:apply 冻结校验，首次触发即验证）；world_events 引擎对 resources 只做表形状
-- 透传（world_events.lua EFFECT_KEY_WHITELIST），未装桥时事件照常触发、资源效果不应用
-- （显式组合语义，同 battle reward_sink 无桥）。
--
-- 存档（范式=story_resources.lua:401-447）：桥无状态，节 "world_events_resources"
-- 恒空——save_data→{}（txn_gate.active 事务窗口在途 fail save_in_transaction 拒导出）/
-- validate 拒非空表 / load_data 清-重填。资源在 wallet/inventory 节、事件计数在
-- world_events 节；读档不重放事件通知（world_events load 零事件断言），资源效果恰一次
-- 由「只对 live 通知应用」结构保证。
--
-- 硬约束（合同 §3.1 白名单守卫）：require 恰 {kernel.util, kernel.multi.session_state,
-- kernel.multi.resources.txn_gate}——禁 legacy 十模块与 world_events/inventory/wallet/
-- rules/transact 源文件；无动态执行/IO 通道；零专名；不写 state.output；模块级零可变
-- 共享状态。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "world_events_resources"
local DEF_OPT_KEYS = { kit = true, effects = true }
local WIRE_OPT_KEYS = { effects = true }
local RESOURCE_KEYS = { transact = true }
local RULE_KEYS = { conditions = true, effects = true }

-- 前向声明（mud.lua:69 先例）：setup 在 M.def 之后定义，def 闭包捕获本局部。
local setup
local M = {}

local function show(value)
    if type(value) == "string" then
        return string.format("「%s」", value)
    end
    return tostring(value)
end

------------------------------------------------------------------
-- wire / def（范式=story_resources.lua:152-356）
------------------------------------------------------------------

function M.wire(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "world_events_resources.wire 需要 opts 表或 nil，实际 " .. type(opts) .. "。")
    end
    local effects = true
    if opts ~= nil then
        for key in pairs(opts) do
            if not WIRE_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "world_events_resources.wire opts 含未知键 %s（冻结键仅 effects）。",
                    show(key)))
            end
        end
        if opts.effects ~= nil then
            if type(opts.effects) ~= "boolean" then
                util.fail("invalid_argument", string.format(
                    "world_events_resources.wire opts.effects 必须为 boolean 或 nil，实际 %s。",
                    show(opts.effects)))
            end
            effects = opts.effects
        end
    end
    if effects ~= true then
        util.fail("invalid_argument",
            "world_events_resources.wire 仅支持 effects=true（本桥无独立查询面）。")
    end

    -- kit：闭包经 setup 惰性绑定 impl（story_resources.lua:176-186 先例）。
    local kit = { __wire = true, __mode = true, __session = nil, __impl = nil }
    return kit
end

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__mode ~= true then
        util.fail("invalid_argument",
            "world_events_resources.def options.kit 必须是 world_events_resources.wire 的产物表。")
    end
end

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "world_events_resources.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local effects = true
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "world_events_resources.def options 含未知键 %s（冻结键仅 kit/effects）。",
                    show(key)))
            end
        end
        if opts.effects ~= nil then
            if type(opts.effects) ~= "boolean" then
                util.fail("invalid_argument", string.format(
                    "world_events_resources.def options.effects 必须为 boolean 或 nil，实际 %s。",
                    show(opts.effects)))
            end
            effects = opts.effects
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if effects ~= true then
        util.fail("invalid_argument",
            "world_events_resources.def 仅支持 effects=true（本桥无独立查询面）。")
    end
    if kit ~= nil then
        check_kit(kit)
    end

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "world_events", "inventory", "wallet", "rules" },
        setup = function(ctx)
            return setup(ctx, { kit = kit, effects = effects })
        end,
    }
end

------------------------------------------------------------------
-- 内容自校验（§3.1）：事件 id → transact 规则映射（setup 闭包私有）
------------------------------------------------------------------

local function collect_rules(ctx)
    local rules_by_event = {}
    local content = ctx.content
    if content == nil or content.world_events == nil then
        return rules_by_event
    end
    local package = content.world_events
    local events = package.events
    if not util.is_array(events) then
        return rules_by_event
    end
    for _, event in ipairs(events) do
        if util.is_table(event) and util.is_nonempty_string(event.id)
            and util.is_table(event.effects) and event.effects.resources ~= nil then
            local resources = event.effects.resources
            if not util.is_table(resources) then
                util.fail("invalid_argument", "事件 " .. show(event.id)
                    .. " 的 effects.resources 必须是表，实际 " .. show(resources) .. "。")
            end
            for key, rule in pairs(resources) do
                if not RESOURCE_KEYS[key] then
                    util.fail("invalid_argument", "事件 " .. show(event.id)
                        .. " 的 effects.resources 含未知键 " .. show(key)
                        .. "（冻结键=transact）。")
                end
                if not util.is_table(rule) then
                    util.fail("invalid_argument", "事件 " .. show(event.id)
                        .. " 的 effects.resources.transact 必须是表，实际 " .. show(rule) .. "。")
                end
                for rule_key in pairs(rule) do
                    if not RULE_KEYS[rule_key] then
                        util.fail("invalid_argument", "事件 " .. show(event.id)
                            .. " 的 transact 规则含未知键 " .. show(rule_key)
                            .. "（冻结键=conditions/effects）。")
                    end
                end
                rules_by_event[event.id] = rule
            end
        end
    end
    return rules_by_event
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle（合同 §3.1：绑定 kit + 无状态节 + 事件监听）
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "world_events_resources setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "world_events_resources setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "world_events_resources setup 需要 ctx.capability 门面。")
    local session = ctx.state

    local kit = opts.kit
    if kit ~= nil then
        if kit.__session ~= nil then
            util.fail("invalid_argument",
                "world_events_resources kit 已绑定会话，不可复用于其它会话装配（kit 是一次"
                    .. "会话装配的耗材；restore 请重新 wire）。")
        end
        kit.__session = session
        kit.__impl = {
            rules = ctx.capability("rules"),
            session = session,
        }
    end

    local rules_by_event = collect_rules(ctx)

    -- 桥无状态（合同 §3.1）：setup 清节即幂等，存档节最小化为空表。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- 应用（合同 §3.1.②）：clear_receipt → rules:apply（异常原样冒泡：契约违规/
    -- 通知监听器异常不 pcall 不转译）→ receipt 真实提交回执判定。
    local function apply_rule(rule)
        local impl = kit.__impl
        txn_gate.clear_receipt(impl.session)
        local result = impl.rules.apply(impl.rules, rule)
        local receipt = txn_gate.receipt(impl.session)
        if receipt == nil or receipt.committed ~= true then
            util.fail("world_event_effects_blocked",
                "世界事件资源效果未获提交回执（committed=false/nil）：资源侧零副作用，"
                    .. "事件已触发不回滚。原 result："
                    .. (util.is_table(result) and show(result.message) or show(result)))
        end
        if not util.is_table(result) or result.success ~= true then
            util.fail("world_event_effects_blocked",
                "世界事件资源规则 success≠true 但回执 committed=true（违反 transact 冻结面）："
                    .. (util.is_table(result) and show(result.message) or show(result)))
        end
        return result
    end

    -- 监听（合同 §3.1）：每 "world_event_triggered" 通知恰一次；无映射事件零操作；
    -- 级联事件由其自身通知各恰一次应用（桥零去重零抑制）。
    session_state.on_event(session, function(event, payload)
        if event ~= "world_event_triggered" then
            return
        end
        local event_id = util.is_table(payload) and payload.event_id or nil
        if not util.is_nonempty_string(event_id) then
            return
        end
        local rule = rules_by_event[event_id]
        if rule ~= nil then
            apply_rule(rule)
        end
    end)

    -- handle：零业务 API（应用只在通知面），仅存档回调（合同 §3.1 存档节）。
    local handle = {}

    function handle.save_data()
        if txn_gate.active(session) then
            util.fail("save_in_transaction",
                "world_events_resources 存档导出拒绝：本会话事务窗口在途（提交段/通知段），"
                    .. "危险栈内不得导出存档（story_resources.lua 先例同径）。")
        end
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("world_events_resources 存档 data 必须是表，实际 %s。", show(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "world_events_resources 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。",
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
        util.expect(util.is_table(st), "world_events_resources load_data 需要 state 表。")
        util.expect(util.is_table(data), "world_events_resources load_data 需要 data 表。")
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
