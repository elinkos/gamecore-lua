-- kernel/multi/map_clock.lua -- 可选 map↔clock 组合桥（world-map 批任务 C，独占新文件）。
-- 合同：.zcode/world-map-contract.md §4.3（范式=mud_clock.lua wire/kit，桥无状态节恒空）。
--
-- 定位：把可选 clock 能力接到 map 能力的 clock 端口（map.lua §4.2：large 图 move
-- 耗时>0 且 clock 端口在场才 clock_port.advance(cost,0)）——耗时推进全部经 clock
-- 能力冻结面（kernel/multi/clock.lua §3.2 活时钟三入口 advance_days/
-- advance_time_slots，每次成功恰发布一次 clock_changed {}）。本模块零日历算术复制、
-- 零自有时钟存储：slots_per_day 取 kernel.common.calendar 冻结常量（纯库不在
-- FORBIDDEN_LEGACY，optional-time 合同 §1.4；mud_clock.lua 同径先例），
-- advance 委托 clock handle 活时钟入口，桥不代发 clock_changed。
--
-- snapshot/restore 接线（2026-11-22 地图一致性批；clock.lua 零改动）：clock_port 增
-- snapshot()/restore(data)——clock 私有节整节深拷贝/清-重填（txn_gate.snapshot/
-- restore:129-153 同径）。理由：map.move 三段式提交段内部错误须按提交前快照回滚
-- 已触达节、无跨能力半态（可恢复状态）；业务拒绝（含 mud 门拒绝）先于 clock 提交，
-- clock 无需准备面——回滚只需不透明节拷贝，经本桥实现（map.lua「move 一致性契约」）。
--
-- 装配（范式=mud_clock.lua:11-16）：宿主先 wire() 产 kit，kit 传入 map.def
-- （options.clock_kit，表深拷贝快照、函数引用保留 util.lua:51-60——桥端口闭包经
-- 原 kit 表惰性解析 __impl，跨拷贝存活，map.lua:11-14 同径）与 map_clock.def{kit=kit}
-- （requires={"map","clock"}，注册期缺依赖 unknown_capability，capability.lua:93-96）。
-- kit 是一次会话装配的耗材：绑定第二会话 → setup fail invalid_argument（双会话隔离
-- 守卫）。restore 请重新 wire。
--
-- advance(delta_slots, delta_days)（合同 §4.3）：dd>0→handle.advance_days(dd)、
-- ds>0→handle.advance_time_slots(ds)——各入口自发布 clock_changed {}（multi/clock
-- 合同 §3.2；amount=0 亦发布，本桥仅在 >0 时调入口），ds 与 dd 均正→两次事件
-- （mud_clock.lua:106-113 同径 diverge）。返回 consumed_slots
-- （= ds + dd * slots_per_day；map.lua move 回执以端口返回为准，§4.2）。
--
-- 存档（范式=mud_clock.lua:24-26/191-238）：桥无状态，节 "map_clock" 恒空——
-- save_data→{} / validate 拒非空表 / load_data 清-重填；时钟在 clock 节、地图态在
-- map 节，桥不转存不过桥。
--
-- 硬约束（world-map 合同 §3 禁改清单）：require 白名单恰 {kernel.util,
-- kernel.multi.session_state, kernel.common.calendar}——禁 legacy 十模块与 clock/map 源文件；
-- 无动态执行/IO 通道；零专名；不写 state.output；模块级零可变共享状态。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local calendar = require("kernel.common.calendar")

local CAP_NAME = "map_clock"

-- 前向声明：setup 在 M.def 之后定义（mud_clock.lua:38 先例）。
local setup

local M = {}

------------------------------------------------------------------
-- kit 惰性解析（mud_clock.lua:47-55 先例）
------------------------------------------------------------------

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "map_clock 桥尚未绑定会话：%s 被调时 kit 未传入 map_clock.def"
                .. "（或桥未完成 setup）。", what))
    end
    return impl
end

------------------------------------------------------------------
-- check_kit（mud_clock.lua:61-76 同径；合同 §4.3 kit 形状）
------------------------------------------------------------------

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__kind ~= CAP_NAME
        or not util.is_table(kit.clock_port)
        or type(kit.clock_port.advance) ~= "function" then
        util.fail("invalid_argument",
            "map_clock.def options.kit 必须是 map_clock.wire 的产物表。")
    end
end
M.check_kit = check_kit

------------------------------------------------------------------
-- wire 工厂（合同 §4.3）：产 kit（clock 端口）。
------------------------------------------------------------------

function M.wire(opts)
    if opts ~= nil and (type(opts) ~= "table" or next(opts) ~= nil) then
        util.fail("invalid_argument",
            "map_clock.wire opts 仅接受 nil 或空表（无配置面）。")
    end

    -- kit：闭包组捕获 kit 本体（惰性解析 __impl）；wire/def 每次调用产新闭包组，
    -- 模块级零可变共享状态。
    local kit = { __wire = true, __kind = CAP_NAME, __session = nil, __impl = nil }

    -- clock 端口（map.lua §4.2 消费面恰 advance + 一致性批增补 snapshot/restore——
    -- 提交段节快照回滚面）：advance(delta_slots, delta_days) -> consumed_slots。委托
    -- clock handle 活时钟入口（各入口自发布 clock_changed，桥不代发不镜像，world-map
    -- 合同 §6；该事件在 map.move 三段式下经提交段缓冲、通知段送达——map.lua
    -- 「move 一致性契约」）。
    kit.clock_port = {
        advance = function(delta_slots, delta_days)
            local impl = impl_of(kit, "clock 端口 advance")
            -- 合同 §4.3 次序：dd>0→advance_days、ds>0→advance_time_slots
            -- （mud_clock.lua:106-113 同径）。
            if (delta_days or 0) > 0 then
                impl.clock:advance_days(delta_days)
            end
            if (delta_slots or 0) > 0 then
                impl.clock:advance_time_slots(delta_slots)
            end
            return (delta_slots or 0) + (delta_days or 0) * calendar.TIME_SLOTS_PER_DAY
        end,
        -- 提交段快照/回滚（2026-11-22 地图一致性批，必要最小 clock 内部准备/提交接线
        -- 的桥侧实现；clock.lua 零改动）：clock 私有节（节名=能力名 "clock"，四字段
        -- 活时钟记录）整节深拷贝/清-重填（txn_gate.snapshot/restore:129-153 同径）。
        -- 理由：map.move 三段式提交段内部错误（底座缺陷/缺陷 kit）须按提交前快照
        -- 回滚已触达节、无跨能力半态（可恢复状态）；clock 无业务拒绝门（amount 校验
        -- 由 map 侧 cost 整数保证），回滚只需不透明节拷贝——经本桥以
        -- session_state.section_data 实现（桥 require 白名单不变恰三）。
        snapshot = function()
            local impl = impl_of(kit, "clock 端口 snapshot")
            return util.deepcopy(session_state.section_data(impl.session, "clock"))
        end,
        restore = function(data)
            local impl = impl_of(kit, "clock 端口 restore")
            util.expect(util.is_table(data), "clock 端口 restore 需要快照表。")
            local section = session_state.section_data(impl.session, "clock")
            for key in pairs(section) do
                section[key] = nil
            end
            for key, value in pairs(data) do
                section[key] = util.deepcopy(value)
            end
        end,
    }

    return kit
end

------------------------------------------------------------------
-- def 工厂（合同 §4.3）：opts{kit=wire 产物}；requires={"map","clock"}。
------------------------------------------------------------------

local DEF_OPT_KEYS = { kit = true }

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "map_clock.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "map_clock.def options 含未知键 %s（冻结键仅 kit）。", tostring(key)))
            end
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if kit == nil then
        util.fail("invalid_argument",
            "map_clock.def options.kit 必须是 map_clock.wire 的产物表（缺 kit）。")
    end
    check_kit(kit)

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "map", "clock" },
        setup = function(ctx)
            return setup(ctx, { kit = kit })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle：绑定 kit + 无状态节
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "map_clock setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "map_clock setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "map_clock setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- kit 绑定（合同 §4.3）：一次会话装配一只 kit；复用 → invalid_argument（双会话
    -- 隔离守卫，mud_clock.lua:177-184 同径）。
    local kit = opts.kit
    if kit.__session ~= nil then
        util.fail("invalid_argument",
            "map_clock kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话装配的"
                .. "耗材；restore 请重新 wire）。")
    end
    kit.__session = session
    kit.__impl = {
        clock = ctx.capability("clock"),
        session = session,
    }

    -- 桥无状态（mud_clock.lua:191-195 同径）：setup 清节即幂等，存档节最小化。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- handle：零业务 API（端口面经 kit.clock_port、活时钟变更经 clock handle），
    -- 仅存档回调（冒号/点号均支持，save_sections.lua:127/221/253 点号调用口径）。
    local handle = {}

    function handle.save_data()
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("map_clock 存档 data 必须是表，实际 %s。", tostring(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "map_clock 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。", count)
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
        util.expect(util.is_table(st), "map_clock load_data 需要 state 表。")
        util.expect(util.is_table(data), "map_clock load_data 需要 data 表。")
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
