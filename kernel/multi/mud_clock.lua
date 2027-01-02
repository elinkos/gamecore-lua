-- kernel/multi/mud_clock.lua -- 可选 mud↔clock 组合桥（独占新文件，2026-11-22）。
-- 合同：.zcode/optional-mud-contract.md §4.4（任务 D，可并行）。
--
-- 定位：把可选 clock 能力接到 mud 机器的 clock 端口（mud_machine §4.1）上——时辰条件
-- /冷却数学/advance_time 效果全部经 clock 能力冻结面（kernel/multi/clock.lua §3.2：
-- 离线 5 面 + 活时钟三入口，每次成功恰发布一次 clock_changed {}）。本模块零日历算术
-- 复制、零自有时钟存储——slots_per_day/slot_names/slot_index 取 kernel.common.calendar 冻结
-- 常量（纯库不在 FORBIDDEN_LEGACY，optional-time 合同 §1.4；kernel.common.expr 先例），
-- time_slot()/absolute_slots() 委托 clock handle snapshot/absolute_slots，advance 委托
-- 活时钟入口。
--
-- 装配（范式=story_resources.lua:1-15/315-356）：宿主先 wire() 产 kit，kit 传入
-- mud.def（options.clock_kit，表深拷贝快照、函数引用保留）与 mud_clock.def{kit=kit}
-- （requires={"mud","clock"}，注册期缺依赖 unknown_capability）。kit 是一次会话装配的
-- 耗材：绑定第二会话 → setup fail invalid_argument（双会话隔离守卫）。restore 请重新
-- wire。
--
-- advance(delta_slots, delta_days)（合同 §4.4）：dd>0→handle.advance_days(dd)、
-- ds>0→handle.advance_time_slots(ds)——各入口自发布 clock_changed {}（multi/clock
-- 合同 §3.2；amount=0 亦发布，本桥仅在 >0 时调入口），ds 与 dd 均正→两次事件，
-- legacy mud_engine.lua:414-421 一次——有意 diverge（合同 §A）。返回 consumed_slots
-- （ds + dd * slots_per_day，机器"时间推进：%d 时辰。"文案与 consumed_time_slots 用）。
--
-- 存档（范式=story_resources.lua:401-447）：桥无状态，节 "mud_clock" 恒空——save_data→{}
-- / validate 拒非空表 / load_data 清-重填；时钟在 clock 节、冷却在 mud 节，桥不转存
-- 不过桥。
--
-- 硬约束（合同 §7 十键守卫）：require 白名单恰 {kernel.util, kernel.multi.session_state,
-- kernel.common.calendar}——仍禁 legacy 十模块与 clock/mud 源文件；无动态执行/IO 通道；零专名；
-- 不写 state.output；模块级零可变共享状态。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local calendar = require("kernel.common.calendar")

local CAP_NAME = "mud_clock"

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
            "mud_clock 桥尚未绑定会话：%s 被调时 kit 未传入 mud_clock.def"
                .. "（或桥未完成 setup）。", what))
    end
    return impl
end

------------------------------------------------------------------
-- wire 工厂（合同 §4.4）：产 kit（clock 端口 + 装载时序数据面）。
------------------------------------------------------------------

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__kind ~= CAP_NAME
        or not util.is_table(kit.clock_port)
        or not util.is_integer(kit.clock_port.slots_per_day)
        or kit.clock_port.slots_per_day < 1
        or not util.is_array(kit.clock_port.slot_names)
        or #kit.clock_port.slot_names ~= kit.clock_port.slots_per_day
        or type(kit.clock_port.time_slot) ~= "function"
        or type(kit.clock_port.absolute_slots) ~= "function"
        or type(kit.clock_port.advance) ~= "function"
        or not util.is_table(kit.slot_data) then
        util.fail("invalid_argument",
            "mud_clock.def options.kit 必须是 mud_clock.wire 的产物表。")
    end
end
M.check_kit = check_kit

function M.wire(opts)
    if opts ~= nil and (type(opts) ~= "table" or next(opts) ~= nil) then
        util.fail("invalid_argument",
            "mud_clock.wire opts 仅接受 nil 或空表（日历结构为既有冻结语义）。")
    end

    -- kit：闭包组捕获 kit 本体（惰性解析 __impl）；wire/def 每次调用产新闭包组，
    -- 模块级零可变共享状态（合同 §7）。
    local kit = { __wire = true, __kind = CAP_NAME, __session = nil, __impl = nil }

    -- clock 端口（mud_machine §4.1 形状）：slots_per_day/slot_names 为 calendar 冻结
    -- 常量（时辰名供 time_slot 条件默认文案逐字保留——mud_conditions.lua:37-41）。
    kit.clock_port = {
        slots_per_day = calendar.TIME_SLOTS_PER_DAY,
        slot_names = calendar.SLOT_NAMES,
        time_slot = function()
            local impl = impl_of(kit, "clock 端口 time_slot")
            return impl.clock:snapshot().time_slot
        end,
        absolute_slots = function()
            local impl = impl_of(kit, "clock 端口 absolute_slots")
            -- snapshot 为合法四字段记录（clock handle absolute_slots 逐字段校验后计算）。
            return impl.clock:absolute_slots(impl.clock:snapshot())
        end,
        advance = function(delta_slots, delta_days)
            local impl = impl_of(kit, "clock 端口 advance")
            -- 合同 §4.4 次序：dd>0→advance_days、ds>0→advance_time_slots（各入口自发布
            -- clock_changed {}；ds 与 dd 均正→两次事件，legacy 一次——有意 diverge §A）。
            if (delta_days or 0) > 0 then
                impl.clock:advance_days(delta_days)
            end
            if (delta_slots or 0) > 0 then
                impl.clock:advance_time_slots(delta_slots)
            end
            return (delta_slots or 0) + (delta_days or 0) * calendar.TIME_SLOTS_PER_DAY
        end,
    }

    -- 装载时序数据面（mud_content.load opts.clock）：时辰解析（0..slots_per_day-1 与
    -- 名称索引）需要 index 表；与机器端口共享同一冻结常量。
    kit.slot_data = {
        slots_per_day = calendar.TIME_SLOTS_PER_DAY,
        slot_names = calendar.SLOT_NAMES,
        slot_index = calendar.SLOT_INDEX,
    }

    return kit
end

------------------------------------------------------------------
-- def 工厂（合同 §4.4）：opts{kit=wire 产物}；requires={"mud","clock"}。
------------------------------------------------------------------

local DEF_OPT_KEYS = { kit = true }

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "mud_clock.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "mud_clock.def options 含未知键 %s（冻结键仅 kit）。", tostring(key)))
            end
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if kit == nil then
        util.fail("invalid_argument",
            "mud_clock.def options.kit 必须是 mud_clock.wire 的产物表（缺 kit）。")
    end
    check_kit(kit)

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "mud", "clock" },
        setup = function(ctx)
            return setup(ctx, { kit = kit })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle：绑定 kit + 无状态节
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "mud_clock setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "mud_clock setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "mud_clock setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- kit 绑定（合同 §4.4）：一次会话装配一只 kit；复用 → invalid_argument（双会话
    -- 隔离守卫）。
    local kit = opts.kit
    if kit.__session ~= nil then
        util.fail("invalid_argument",
            "mud_clock kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话装配的"
                .. "耗材；restore 请重新 wire）。")
    end
    kit.__session = session
    kit.__impl = {
        clock = ctx.capability("clock"),
        session = session,
    }

    -- 桥无状态（范式=story_resources.lua:386-390）：setup 清节即幂等，存档节最小化。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- handle：零业务 API（端口面经 kit.clock_port、活时钟变更经 clock handle），仅存档回调。
    local handle = {}

    function handle.save_data()
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("mud_clock 存档 data 必须是表，实际 %s。", tostring(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "mud_clock 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。", count)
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
        util.expect(util.is_table(st), "mud_clock load_data 需要 state 表。")
        util.expect(util.is_table(data), "mud_clock load_data 需要 data 表。")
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
