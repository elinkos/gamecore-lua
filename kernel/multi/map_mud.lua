-- kernel/multi/map_mud.lua -- 可选 map↔mud 组合桥（world-map 批任务 C，独占新文件）。
-- 合同：.zcode/world-map-contract.md §4.3（范式=mud_clock.lua wire/kit，桥无状态节恒空）。
--
-- 定位：把可选 mud 能力接到 map 能力的 mud 端口（map.lua §4.2：location.mud_room
-- 绑定的 move 委托 mud_port.enter_room）——委托全部经 mud handle 冻结面
-- enter_room（kernel/multi/mud.lua:375-377）与 current_room_id 只读（:379-382）。
-- map 层不解析不复制 mud 房内部（出口/交互归 mud 能力，§4.1 使能门只做 id 隶属
-- 判断）；委托语义（2026-11-22 地图一致性批修订 world-map 合同 §4.3/§A）=map.move
-- 三段式提交段的 mud 业务门先行——真实 enter_room 的拒绝路径先于 mud 机器内部任何
-- 状态写（mud_machine.lua:890-898/:504-518 实读），拒绝 → 整体 mud_blocked 且
-- map/mud/clock 三能力零改动零耗时（修订旧「map 层先提交不回滚」diverge）；成功后
-- map 层提交，room_changed 事件经 map 提交段缓冲、通知段按提交序送达（map.lua
-- 「move 一致性契约」）。嵌套说明：委托触发的是 mud 自己的 mud_reentry 门闩
-- （弱键各按能力隔离），与 map 门闩无叠加互锁（§4.2）。
--
-- snapshot/restore 接线（2026-11-22 地图一致性批，必要最小 mud 内部准备/提交接线的
-- 桥侧实现；mud.lua 零改动）：mud_port 增 snapshot()/restore(data)——mud 私有节
-- （节名=能力名 "mud"）整节深拷贝/清-重填（txn_gate.snapshot/restore:129-153 同径），
-- 桥不解析节内部。理由：map.move 提交段内部错误（底座缺陷/缺陷 kit）须按提交前
-- 快照回滚已触达节、无跨能力半态（可恢复状态）；真实 enter_room 业务门先于其任何
-- 内部写故无需 mud 准备面，回滚只需不透明节拷贝——经本桥以 session_state.section_data
-- 实现（桥 require 白名单不变恰 util+session_state）。
--
-- 装配（范式=mud_clock.lua:11-16）：宿主先 wire() 产 kit，kit 传入 map.def
-- （options.mud_kit，表深拷贝快照、函数引用保留 util.lua:51-60——桥端口闭包经
-- 原 kit 表惰性解析 __impl，跨拷贝存活，map.lua:11-14 同径）与 map_mud.def{kit=kit}
-- （requires={"map","mud"}，注册期缺依赖 unknown_capability，capability.lua:93-96）。
-- kit 是一次会话装配的耗材：绑定第二会话 → setup fail invalid_argument（双会话
-- 隔离守卫）。restore 请重新 wire。
--
-- 存档（范式=mud_clock.lua:24-26/191-238）：桥无状态，节 "map_mud" 恒空——
-- save_data→{} / validate 拒非空表 / load_data 清-重填；房间态在 mud 节、地图态在
-- map 节，桥不转存不过桥。
--
-- 硬约束（world-map 合同 §3 禁改清单）：require 白名单恰 {kernel.util,
-- kernel.multi.session_state}——禁 legacy 十模块与 mud/map 源文件（只黑盒依赖 mud
-- handle 冻结签名，经 ctx.capability 门面 game.lua:105-111 取 handle）；无动态执行/
-- IO 通道；零专名；不写 state.output；模块级零可变共享状态。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "map_mud"

-- 前向声明：setup 在 M.def 之后定义。
local setup

local M = {}

------------------------------------------------------------------
-- kit 惰性解析（mud_clock.lua:47-55 先例）
------------------------------------------------------------------

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "map_mud 桥尚未绑定会话：%s 被调时 kit 未传入 map_mud.def"
                .. "（或桥未完成 setup）。", what))
    end
    return impl
end

------------------------------------------------------------------
-- check_kit（mud_clock.lua:61-76 同径；合同 §4.3 kit 形状）
------------------------------------------------------------------

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__kind ~= CAP_NAME
        or not util.is_table(kit.mud_port)
        or type(kit.mud_port.enter_room) ~= "function"
        or type(kit.mud_port.current_room_id) ~= "function" then
        util.fail("invalid_argument",
            "map_mud.def options.kit 必须是 map_mud.wire 的产物表。")
    end
end
M.check_kit = check_kit

------------------------------------------------------------------
-- wire 工厂（合同 §4.3）：产 kit（mud 端口）。
------------------------------------------------------------------

function M.wire(opts)
    if opts ~= nil and (type(opts) ~= "table" or next(opts) ~= nil) then
        util.fail("invalid_argument",
            "map_mud.wire opts 仅接受 nil 或空表（无配置面）。")
    end

    -- kit：闭包组捕获 kit 本体（惰性解析 __impl）；wire/def 每次调用产新闭包组，
    -- 模块级零可变共享状态。
    local kit = { __wire = true, __kind = CAP_NAME, __session = nil, __impl = nil }

    -- mud 端口（map.lua §4.2 消费面恰 enter_room/current_room_id + 一致性批增补
    -- snapshot/restore——提交段节快照回滚面）：enter_room 委托 mud handle enter_room
    -- 冻结面（mud.lua:375-377）；current_room_id 只读（:379-382）。mud 返回
    -- blocked/failed → 由 map 层整体转 mud_blocked（§4.3 一致性批修订：拒绝先于一切
    -- 提交，三能力零改动），桥原样透传不转译。
    kit.mud_port = {
        enter_room = function(room_id)
            local impl = impl_of(kit, "mud 端口 enter_room")
            return impl.mud:enter_room(room_id)
        end,
        current_room_id = function()
            local impl = impl_of(kit, "mud 端口 current_room_id")
            return impl.mud:current_room_id()
        end,
        -- 提交段快照/回滚（2026-11-22 地图一致性批；txn_gate.snapshot/restore
        -- :129-153 同径）：mud 私有节整节深拷贝/清-重填——桥不解析节内部（不透明
        -- 整节拷贝，不含任何房内部语义），mud 源文件零改动（接线理由：map.move 三段
        -- 式提交段内部错误须无跨能力半态，回滚只需节级拷贝，无需 mud 新内部面）。
        snapshot = function()
            local impl = impl_of(kit, "mud 端口 snapshot")
            return util.deepcopy(session_state.section_data(impl.session, "mud"))
        end,
        restore = function(data)
            local impl = impl_of(kit, "mud 端口 restore")
            util.expect(util.is_table(data), "mud 端口 restore 需要快照表。")
            local section = session_state.section_data(impl.session, "mud")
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
-- def 工厂（合同 §4.3）：opts{kit=wire 产物}；requires={"map","mud"}。
------------------------------------------------------------------

local DEF_OPT_KEYS = { kit = true }

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "map_mud.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "map_mud.def options 含未知键 %s（冻结键仅 kit）。", tostring(key)))
            end
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if kit == nil then
        util.fail("invalid_argument",
            "map_mud.def options.kit 必须是 map_mud.wire 的产物表（缺 kit）。")
    end
    check_kit(kit)

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "map", "mud" },
        setup = function(ctx)
            return setup(ctx, { kit = kit })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle：绑定 kit + 无状态节
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "map_mud setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "map_mud setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "map_mud setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- kit 绑定（合同 §4.3）：一次会话装配一只 kit；复用 → invalid_argument（双会话
    -- 隔离守卫，mud_clock.lua:177-184 同径）。
    local kit = opts.kit
    if kit.__session ~= nil then
        util.fail("invalid_argument",
            "map_mud kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话装配的"
                .. "耗材；restore 请重新 wire）。")
    end
    kit.__session = session
    kit.__impl = {
        mud = ctx.capability("mud"),
        session = session,
    }

    -- 桥无状态（mud_clock.lua:191-195 同径）：setup 清节即幂等，存档节最小化。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- handle：零业务 API（端口面经 kit.mud_port、房间变更经 mud handle），
    -- 仅存档回调（冒号/点号均支持，save_sections.lua:127/221/253 点号调用口径）。
    local handle = {}

    function handle.save_data()
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("map_mud 存档 data 必须是表，实际 %s。", tostring(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "map_mud 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。", count)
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
        util.expect(util.is_table(st), "map_mud load_data 需要 state 表。")
        util.expect(util.is_table(data), "map_mud load_data 需要 data 表。")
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
