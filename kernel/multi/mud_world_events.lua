-- kernel/multi/mud_world_events.lua -- 可选 mud↔world_events explore 触发源桥
-- （独占新文件，2026-11-30）。合同：.zcode/world-events-effects-contract.md（§2/§3.2）。
--
-- 定位：把可选 mud 能力发布的 "mud_explored"{room_id}（mud.lua 能力层在成功 explore
-- 恰发一次，机器零改动零发布）接到可选 world_events 能力——每次通知恰调一次
-- world_events:try_trigger("explore")（trigger 词表自由，事件以 trigger="explore" 声明
-- 即参与；无合格事件 → nil，零通知零副作用，确定性掷点序列照常推进）。命中的事件由
-- 世界事件引擎自身发布 "world_event_triggered"，既有两桥（world_events_story 剧情
-- 联动 / world_events_resources 资源效果）各自按其合同消费——本桥零转发零解释。
--
-- 装配（范式=mud_clock.lua wire/kit/def）：宿主先 wire() 产 kit，def{kit=kit} 排注册
-- 数组末位（requires={"mud","world_events"}，注册期缺依赖 unknown_capability，
-- capability.lua:93-96）。kit 一次会话耗材：绑定第二会话 → setup fail
-- invalid_argument；restore 请重新 wire。
--
-- 存档（范式=mud_resources.lua 桥无状态节）：桥无状态，节 "mud_world_events" 恒空
-- ——save_data→{} / validate 拒非空表 / load_data 清-重填；事件计数与 seen 在
-- world_events 节、mud 状态在 mud 节，桥不转存不过桥。读档不重放 explore 通知
-- （桥无持久队列），恢复后重新 wire 即续接。
--
-- 硬约束（合同 §3.2 白名单守卫）：require 恰 {kernel.util,
-- kernel.multi.session_state}——禁 legacy 十模块与 mud/world_events 源文件；
-- 无动态执行/IO 通道；零专名；不写 state.output；模块级零可变共享状态。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "mud_world_events"
local DEF_OPT_KEYS = { kit = true }
local EXPLORE_TRIGGER = "explore"

local function show(value)
    if type(value) == "string" then
        return string.format("「%s」", value)
    end
    return tostring(value)
end

-- 前向声明（mud.lua:69 先例）：setup 在 M.def 之后定义，def 闭包捕获本局部。
local setup
local M = {}

------------------------------------------------------------------
-- wire / def（范式=mud_time_keys.lua wire/kit/def）
------------------------------------------------------------------

function M.wire(opts)
    if opts ~= nil then
        util.fail("invalid_argument",
            "mud_world_events.wire 不接受参数（本桥无注入面），实际 " .. show(opts) .. "。")
    end
    local kit = { __wire = true, __session = nil, __impl = nil }
    return kit
end

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true then
        util.fail("invalid_argument",
            "mud_world_events.def options.kit 必须是 mud_world_events.wire 的产物表。")
    end
end

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "mud_world_events.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "mud_world_events.def options 含未知键 %s（冻结键仅 kit）。", show(key)))
            end
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if kit ~= nil then
        check_kit(kit)
    end

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "mud", "world_events" },
        setup = function(ctx)
            return setup(ctx, { kit = kit })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle（合同 §3.2：绑定 kit + 无状态节 + 事件监听）
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "mud_world_events setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "mud_world_events setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "mud_world_events setup 需要 ctx.capability 门面。")
    local session = ctx.state

    local kit = opts.kit
    if kit ~= nil then
        if kit.__session ~= nil then
            util.fail("invalid_argument",
                "mud_world_events kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话"
                    .. "装配的耗材；restore 请重新 wire）。")
        end
        kit.__session = session
        kit.__impl = {
            world_events = ctx.capability("world_events"),
        }
    end
    local impl = kit ~= nil and kit.__impl or nil
    if impl == nil or type(impl.world_events.try_trigger) ~= "function" then
        util.fail("invalid_argument",
            "mud_world_events setup：world_events handle 缺 try_trigger 冻结面"
                .. "（world_events.lua §3.2）。")
    end

    -- 桥无状态（合同 §3.2）：setup 清节即幂等，存档节最小化为空表。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- 监听（合同 §3.2）：每次 "mud_explored" 通知恰调一次 try_trigger("explore")；
    -- 无合格事件 → nil 零副作用；命中事件由引擎自身发布，本桥零转发零解释。
    -- try_trigger 异常原样冒泡（世界事件重入守卫归引擎，world_events.lua:697-717）。
    session_state.on_event(session, function(event, payload)
        if event ~= "mud_explored" then
            return
        end
        impl.world_events.try_trigger(EXPLORE_TRIGGER)
    end)

    -- handle：零业务 API（触发只在通知面），仅存档回调（合同 §3.2 存档节）。
    local handle = {}

    function handle.save_data()
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("mud_world_events 存档 data 必须是表，实际 %s。", show(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "mud_world_events 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。",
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
        util.expect(util.is_table(st), "mud_world_events load_data 需要 state 表。")
        util.expect(util.is_table(data), "mud_world_events load_data 需要 data 表。")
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
