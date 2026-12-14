-- kernel/multi/map.lua -- 可选 map 能力（区域图/地图图两层世界结构，2026-11-22）。
-- 合同：.zcode/world-map-contract.md §4.2（任务 B；图内核与内容装载归 map_machine
-- 任务 A §4.1，本文件只组装不复制装载/图算法）。
--
-- 定位：区域（zone）图与地图（map）图两层世界结构接入 kernel/multi 通用底座为可选
-- 能力：travel/解锁/可达、enter_map/move/大图记忆位/到访标记、区域查询与投影计数、
-- 分节存档。基座无桥独立可跑（§5）：零 clock/mud/story/资源/旗标依赖；move 耗时只
-- 回执不推进；location.mud_room 引用在装载期拒绝（「需组合 mud 桥」由 map_machine
-- 使能门发出，本文件只注入 allow_mud_binding/mud_room_ids）。
--
-- require 白名单（合同 §4.2 冻结，恰三）：kernel.util + kernel.multi.session_state +
-- kernel.multi.map_machine。禁止 require legacy 十模块与 clock/mud/map_clock/map_mud
-- 源文件（桥 kit 经 def options 注入——表深拷贝快照、函数引用保留 util.lua:51-60；
-- 桥端口闭包经原 kit 表惰性解析 __impl，跨拷贝存活，mud.lua:11-14 同径）。
--
-- 能力形状：def(options) -> { name="map", version=1, requires={}, setup }。options
-- 冻结键 { initial_zone_id, clock_kit, mud_kit }（未知键 invalid_argument，
-- mud.lua:146-160 同径）：
--   initial_zone_id  非空串或 nil（缺省 nil → current_zone_id 维持 nil，travel →
--                    blocked no_zone；setup 期校验已知 world_zone，未知 invalid_argument）。
--   clock_kit        map_clock.wire 产物（__kind="map_clock"，启用 large 图耗时
--                    clock_port.advance(cost,0) 推进）。
--   mud_kit          map_mud.wire 产物（__kind="map_mud"，启用 location.mud_room 绑定
--                    装载与 move 委托 mud_port.enter_room）。
--   kit 形状在 def 期校验（__kind + 端口面在场，mud.lua:84-118 同径）。
--
-- setup(ctx)（§4.2）：content.world_zones 与 content.world_maps 皆 nil/非数组 →
--   invalid_argument；allow_mud_binding=mud_kit~=nil，mud_room_ids 仅取
--   content.mud_rooms 的 id 集（不解析房内部——出口/交互归 mud 能力冻结面；桥在而
--   mud_rooms 缺/条目无非空 id → content_invalid）；map_machine.load 装载
--   （content_invalid 原样冒泡；warnings 经 ctx.log.warn）；私有节
--   section_data(ctx.state,"map")={ current_zone_id, current_map_id,
--   current_location_id, positions, unlocked_zones, visited_locations }（后两者运行期
--   为集合表，存档期转字节序数组；initial_zone_id 存在 → 校验已知并置 current+unlocked）。
--   补充守卫（visited 键完整性）：map/location id 含「/」→ content_invalid——visited
--   键 "<mapId>/<locationId>"（§4.2，WorldLocationCatalogService.cs:80-85 同形）与
--   catalog 节点 id "map-location:{map}/{loc}" 均以「/」分隔，含「/」的 id 使存读往返
--   不可解析（forbid_pipe 同径，mud_content.lua:264-270；任务 A 只禁冒号）。
--
-- handle 冻结面（调用约定归一：冒号/点号均支持，mud.lua:347-352 先例）。
-- 推进：travel(zone_id)（unknown_zone/no_zone/zone_not_reachable blocked；成功
--   unlock+置 current+发布 zone_changed，WorldMapService.cs:60-76 parity）、
--   unlock_zone(zone_id)（unknown_zone；成功置 unlocked+发布 zone_unlocked）、
--   enter_map(map_id)（unknown_map；置 current_map_id、current_location_id=nil，
--   large 图记忆位缺省 {x=0,y=0}（MapService.cs:47-54 parity）、发布 map_changed）、
--   move(location_id)（no_map/unknown_location blocked；large 图耗时=
--   move_cost(记忆位缺省 Zero, position)>0 且 clock 端口在场才 clock.advance(cost,0)
--   （仅 >0 调用，mud_clock.lua:106-113 同径）；无 clock 桥只回执零推进（不强制时钟，
--   §A diverge）；更新记忆位（large 且有 position）、visited_locations
--   ["mapId/locationId"]=true、current_location_id、发布 map_location_changed
--   {map_id, location_id, consumed_slots}）。成功 result 形 {ok=true, ...}；
--   拒绝 {ok=false, code=…, message=…}。
-- 查询（只读、不受门闩、深拷返回）：current_zone_id/current_map_id/current_location_id/
--   accessible_zones（当前区 connects∩已知，过滤未解析目标，字节序，
--   WorldMapService.cs:49-58 parity）/unlocked_zones（字节序）/visited_locations
--   （键数组，字节序）/zones_at_tier(tier)（tier 严格相等匹配，字节序，
--   :78-79 parity）/zone_view/map_view（未知 → nil）/world_view
--   （=map_machine.projection，WorldLocationProjectionService.cs:93-108 简化 parity）；
--   move_receipt()（明确提交回执只读查询，见「move 一致性契约」节）。
-- 推进门闩范围（一致性批）：advance_call 包裹 move 全程（预检/提交/通知三段）——通知
--   回调栈内再入 travel/enter_map/move 仍 fail("map_reentry")（与旧同步发布期一致）；
--   mud.lua:326-339 同型：弱键按会话表；跨会话互不误拦；查询不受限；正常与错误路径
--   同点复位；unlock_zone 为单步置位+发布，合同门闩条目仅列三者，不入闩。map_mud
--   委托 mud:enter_room 触发的是 mud 自己的 mud_reentry 门闩（各按能力隔离），与 map
--   门闩无叠加互锁（§4.2）。
-- move 一致性契约（2026-11-22 地图一致性批修订 world-map 合同 §4.3/§A；三段式=
--   resources/txn_gate.lua:1-36 资源事务同范式移植，协调者=map，最小 Lua 机制=事件
--   缓冲 + 节快照回滚；不复制 MUD 引擎——业务门即真实 mud_port.enter_room）：
--   1) 预检段（只读）：no_map/unknown_location → blocked，三能力零改动零事件零耗时，
--      回执 committed=false；
--   2) 提交段（listeners 暂换采集器，txn_gate.begin:114-127 同径——段内无宿主代码
--      在栈）：mud 业务门先行（真实 mud_port.enter_room；其拒绝路径先于 mud 机器
--      内部任何状态写——mud_machine.lua:890-898 story_busy/:504-518 room_not_found
--      实读）→ 拒绝则整体 {ok=false, code="mud_blocked", message, mud=原 result}
--      且 map/mud/clock 三能力零改动（修订旧 §A「map 先提交不回滚」diverge）；门过
--      后依序 map 层提交（记忆位/visited/current_location_id）→ clock_port.advance
--      （cost>0 且端口在场；0 不调入口）→ 缓冲发布 map_location_changed；段内内部
--      错误（底座缺陷/缺陷 kit）→ 按提交前快照回滚已触达节（map 本地 + 两桥端口
--      snapshot/restore——节级深拷贝清-重填，txn_gate.snapshot/restore:129-153 同径；
--      mud/clock 源文件零改动，理由=真实 enter_room 业务门先于其任何内部写、回滚只需
--      不透明整节拷贝）并原样重抛原始错误（不转译不伪报业务失败），回执 committed=false；
--   3) 通知段：提交全部成功先写回执 committed=true/notified=false，再恢复真实
--      listeners 按提交序统一送达缓冲事件（事件序=提交序，txn_gate §3.5 parity；
--      map_location_changed 恒为该次 move 最后一个事件=提交完成哨兵）；首个监听器
--      异常中止通知流，已提交三能力状态保持完整（不回滚），异常原值冒泡（不伪报
--      业务失败），回执保持 notified=false——此后重试同地点经已提交记忆位重算
--      cost=0，不重复耗时（clock 只回执零推进）。
-- 明确提交回执（txn_gate.lua:18-24 同径；模块级会话弱键表 move_receipts，查询面
--   handle.move_receipt() 只读）：nil=本会话尚未记录 move 运行（restore 后新会话亦
--   nil——回执不持久化，已提交节状态即持久事实、无需挂起恢复标记）；{committed=false}=
--   业务拒绝或内部错误（后者已按快照回滚，零改动）；{committed=true, notified=false}=
--   已提交但通知未完成；{committed=true, notified=true}=完整完成。提交与否只读回执/
--   返回值，禁止凭异常类型猜测（shop.lua:19-20 同径）。travel/enter_map/unlock_zone
--   为单能力推进（零耗时零委托），保持同步单事件语义不入三段（门闩照旧）。
--
-- 存档（§8）：节 "map"，version=1。save_data → { current_zone_id, current_map_id,
--   current_location_id, positions, unlocked_zones(字节序数组), visited_locations
--   (字节序数组) }；validate(data,content) 逐条坏档消息（save_sections 转 save_invalid，
--   消息含字段名与实际值）：未知键拒绝（mud.lua:436-440 同径）；current_zone_id/
--   current_map_id nil 或已知实体；current_location_id nil 或已知地点且 current_map_id
--   为 nil 时必须 nil、否则须属当前图；positions 对象、键已知图、值恰 {x=整数,y=整数}；
--   unlocked_zones 数组且元素为已知 zone；visited_locations 数组且元素符合
--   "^([^/]+)/([^/]+)$" 且该图地点存在。load_data：validate 同径 + 以档重建集合形状
--   （unlocked/visited 数组 → 集合表）+ current_zone_id 非 nil 时并入 unlocked
--   （WorldMapState.cs:31-37 parity）；零发布零副作用（restore 期零事件）。
--
-- 事件（§6，session_state.publish 同步直调）：zone_changed {zone_id}；
--   zone_unlocked {zone_id}；map_changed {map_id}；map_location_changed
--   {map_id, location_id, consumed_slots}。clock_changed 由 clock 能力入口发布，
--   map/桥不代发不镜像。move 的事件（含 mud room_changed/clock clock_changed）经
--   提交段缓冲、通知段按提交序统一送达（一致性批修订）；单能力事件（travel/
--   enter_map/unlock_zone）保持同步直调。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local map_machine = require("kernel.multi.map_machine")

local CAP_NAME = "map"

-- 前向声明：setup 在 M.def 之后定义（mud.lua:66 先例）。
local setup

-- 推进重入门闩（mud.lua:71 同型）：会话状态表 -> 推进在途标记，弱键（会话弃置可回收）。
-- travel/enter_map/move 推进期间置位——事件监听/桥回调栈内再入 → fail("map_reentry")；
-- 跨会话互不误拦（按会话表隔离）；查询不受限；正常与错误路径同点复位。
local advancing = setmetatable({}, { __mode = "k" })

-- 明确提交回执（txn_gate.lua:46-48 同径）：会话状态表 -> 最近一次 move 回执，弱键
-- （会话弃置可回收）。语义见文件头「move 一致性契约」；回执不持久化——restore 新
-- 会话回执为 nil，已提交节状态即持久事实。
local move_receipts = setmetatable({}, { __mode = "k" })

local M = {}

------------------------------------------------------------------
-- 内部工具
------------------------------------------------------------------

-- 集合表 -> 字节序键数组（table.sort 字节序，save_sections.lua:51 同径）。
local function sorted_keys(t)
    local out = {}
    for key in pairs(t or {}) do
        out[#out + 1] = key
    end
    table.sort(out)
    return out
end

-- 游戏内拒绝 result 表（PLAN.md §2.4；{code,message} 契约错误由 util.fail 抛出）。
local function blocked(code, message)
    return { ok = false, code = code, message = message }
end

-- 推进门闩（mud.lua:326-339 同型）：pcall 包裹使正常与错误路径同点复位，错误原样重抛。
local function advance_call(session, fn)
    if advancing[session] then
        util.fail("map_reentry",
            "map 推进重入：本会话 map 同步推进栈内（事件监听/桥回调）禁止再次调用 "
                .. "travel/enter_map/move。")
    end
    advancing[session] = true
    local ok, outcome = pcall(fn)
    advancing[session] = nil -- 门闩复位：正常与错误路径同点清除（mud.lua:334 同径）
    if not ok then
        error(outcome, 0)
    end
    return outcome
end

------------------------------------------------------------------
-- kit 形状校验（def 期；__kind + 端口面在场，mud.lua:84-118 同径；kit 形状=合同
-- §4.3 + 一致性批增补 snapshot/restore——提交段节快照回滚面，见「move 一致性契约」）
------------------------------------------------------------------

local function check_clock_kit(kit)
    if not util.is_table(kit) or kit.__kind ~= "map_clock"
        or not util.is_table(kit.clock_port)
        or type(kit.clock_port.advance) ~= "function"
        or type(kit.clock_port.snapshot) ~= "function"
        or type(kit.clock_port.restore) ~= "function" then
        util.fail("invalid_argument",
            "map.def options.clock_kit 必须是 map_clock.wire 的产物表。")
    end
end

local function check_mud_kit(kit)
    if not util.is_table(kit) or kit.__kind ~= "map_mud"
        or not util.is_table(kit.mud_port)
        or type(kit.mud_port.enter_room) ~= "function"
        or type(kit.mud_port.current_room_id) ~= "function"
        or type(kit.mud_port.snapshot) ~= "function"
        or type(kit.mud_port.restore) ~= "function" then
        util.fail("invalid_argument",
            "map.def options.mud_kit 必须是 map_mud.wire 的产物表。")
    end
end

------------------------------------------------------------------
-- def 工厂（options 形状校验 + 快照，mud.lua:146-192 同径）
------------------------------------------------------------------

local DEF_OPT_KEYS = { initial_zone_id = true, clock_kit = true, mud_kit = true }

function M.def(options)
    if options ~= nil and type(options) ~= "table" then
        util.fail("invalid_argument",
            "map.def 需要 options 表或 nil，实际 " .. type(options) .. "。")
    end
    local opts = {}
    if options ~= nil then
        for key in pairs(options) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "map.def options 含未知键 %s（冻结键：initial_zone_id/clock_kit/mud_kit）。",
                    tostring(key)))
            end
        end
        if options.initial_zone_id ~= nil then
            if not util.is_nonempty_string(options.initial_zone_id) then
                util.fail("invalid_argument",
                    "map.def options.initial_zone_id 必须是非空字符串或 nil。")
            end
            opts.initial_zone_id = options.initial_zone_id
        end
        if options.clock_kit ~= nil then
            check_clock_kit(options.clock_kit)
            opts.clock_kit = util.deepcopy(options.clock_kit)
        end
        if options.mud_kit ~= nil then
            check_mud_kit(options.mud_kit)
            opts.mud_kit = util.deepcopy(options.mud_kit)
        end
    end

    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            return setup(ctx, opts)
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "map setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "map setup：ctx.state 应为会话状态表。")
    local session = ctx.state
    local content = ctx.content

    -- 内容门（§4.2；mud.lua:201-204 同径）：world_zones/world_maps 皆 nil/非数组 →
    -- invalid_argument（其一为数组即可，装载层允许空图）。
    local has_zones = type(content) == "table" and util.is_array(content.world_zones)
    local has_maps = type(content) == "table" and util.is_array(content.world_maps)
    if not has_zones and not has_maps then
        util.fail("invalid_argument",
            "map 能力需要 content.world_zones 或 content.world_maps（数组）。")
    end

    -- 使能门数据（§4.1 opts）：allow_mud_binding=mud 桥在场；mud_room_ids 仅取
    -- content.mud_rooms 的 id 集（不解析房间内部——出口/交互归 mud 能力冻结面）。
    local allow_mud_binding = opts.mud_kit ~= nil
    local mud_room_ids = nil
    if allow_mud_binding then
        local mud_rooms = content ~= nil and content.mud_rooms or nil
        if not util.is_array(mud_rooms) then
            util.fail("content_invalid",
                "map 装载：已组合 mud 桥但 content.mud_rooms 缺失"
                    .. "（mud_room 绑定需房间 id 集防悬空引用）。")
        end
        mud_room_ids = {}
        for i, room in ipairs(mud_rooms) do
            if type(room) ~= "table" or not util.is_nonempty_string(room.id) then
                util.fail("content_invalid", string.format(
                    "map 装载：content.mud_rooms[%d] 缺少非空字符串 id"
                        .. "（map 仅取 id 集，不解析房间内部）。", i))
            end
            mud_room_ids[room.id] = true
        end
    end

    -- 装载（content_invalid 原样冒泡：game.lua setup 失败即逆序回滚；未知 connects
    -- 目标等 warning 由装载层聚合，经 ctx.log.warn 外送）。
    local loaded = map_machine.load(content.world_zones, content.world_maps, {
        allow_mud_binding = allow_mud_binding,
        mud_room_ids = mud_room_ids,
    })
    if type(ctx.log) == "table" and type(ctx.log.warn) == "function" then
        for _, warning in ipairs(loaded.warnings or {}) do
            ctx.log.warn(warning)
        end
    end
    local graph = loaded

    -- visited 键完整性守卫（见文件头）：map/location id 含「/」→ content_invalid
    -- （存读往返不可解析；任务 A 只禁冒号，此处补齐 visited 键分隔符）。
    for map_id, map_def in pairs(graph.maps) do
        if type(map_id) == "string" and string.find(map_id, "/", 1, true) then
            util.fail("content_invalid", string.format(
                "map 装载：地图 id「%s」含「/」（visited 键分隔符），拒绝装载。", map_id))
        end
        for _, loc in ipairs(type(map_def) == "table" and map_def.locations or {}) do
            if type(loc) == "table" and type(loc.id) == "string"
                and string.find(loc.id, "/", 1, true) then
                util.fail("content_invalid", string.format(
                    "map 装载：地图「%s」的地点 id「%s」含「/」（visited 键分隔符），"
                        .. "拒绝装载。", map_id, loc.id))
            end
        end
    end

    -- 地点索引（§4.1 map.locations=[…]；location.id 图内唯一）。
    local locations_by_map = {}
    for map_id, map_def in pairs(graph.maps) do
        local index = {}
        for _, loc in ipairs(map_def.locations or {}) do
            index[loc.id] = loc
        end
        locations_by_map[map_id] = index
    end

    -- 能力私有节（§4.2 形状冻结；mud.lua:248-256 同径，清节即幂等）。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end
    section.current_zone_id = nil
    section.current_map_id = nil
    section.current_location_id = nil
    section.positions = {}
    section.unlocked_zones = {}
    section.visited_locations = {}
    if opts.initial_zone_id ~= nil then
        if graph.zones[opts.initial_zone_id] == nil then
            util.fail("invalid_argument", string.format(
                "map.def options.initial_zone_id「%s」在当前内容中不存在"
                    .. "（须为已知 world_zone）。", opts.initial_zone_id))
        end
        section.current_zone_id = opts.initial_zone_id
        section.unlocked_zones[opts.initial_zone_id] = true
    end

    -- 端口（§4.2）：桥端口仅桥在场才有（§5 无桥独立可跑）；以下闭包每次现取节——
    -- restore 整节替换后节表身份变化（save_sections.lua:249-251），不捕获 setup 期节表。
    local clock_port = opts.clock_kit ~= nil and opts.clock_kit.clock_port or nil
    local mud_port = opts.mud_kit ~= nil and opts.mud_kit.mud_port or nil
    local function current_section()
        return session_state.section_data(session, CAP_NAME)
    end

    ------------------------------------------------------------------
    -- 存档校验（闭包持装载图；save_data/validate/load_data 三回调共用，§8）
    ------------------------------------------------------------------

    local SAVE_KEYS = {
        current_zone_id = true, current_map_id = true, current_location_id = true,
        positions = true, unlocked_zones = true, visited_locations = true,
    }

    -- 存档数据校验（§8 逐条返回消息；save_sections 转 save_invalid）：合法返回 nil。
    local function validate_data(data)
        if not util.is_table(data) then
            return string.format("map 存档 data 必须是表，实际 %s。", type(data))
        end
        for key in pairs(data) do
            if not SAVE_KEYS[key] then
                return string.format("map 存档含未知键：%s。", tostring(key))
            end
        end
        if data.current_zone_id ~= nil then
            if not util.is_nonempty_string(data.current_zone_id) then
                return string.format(
                    "map.current_zone_id 必须是非空字符串或 null，实际 %s。",
                    tostring(data.current_zone_id))
            end
            if graph.zones[data.current_zone_id] == nil then
                return string.format(
                    "map.current_zone_id「%s」在当前内容中不存在。", data.current_zone_id)
            end
        end
        if data.current_map_id ~= nil then
            if not util.is_nonempty_string(data.current_map_id) then
                return string.format(
                    "map.current_map_id 必须是非空字符串或 null，实际 %s。",
                    tostring(data.current_map_id))
            end
            if graph.maps[data.current_map_id] == nil then
                return string.format(
                    "map.current_map_id「%s」在当前内容中不存在。", data.current_map_id)
            end
        end
        if data.current_location_id ~= nil then
            if data.current_map_id == nil then
                return "map.current_location_id 非 null 但 current_map_id 为 null"
                    .. "（地点必须归属当前地图）。"
            end
            if not util.is_nonempty_string(data.current_location_id) then
                return string.format(
                    "map.current_location_id 必须是非空字符串或 null，实际 %s。",
                    tostring(data.current_location_id))
            end
            local index = locations_by_map[data.current_map_id]
            if index == nil or index[data.current_location_id] == nil then
                return string.format(
                    "map.current_location_id「%s」不属于当前地图「%s」。",
                    data.current_location_id, data.current_map_id)
            end
        end
        if type(data.positions) ~= "table" then
            return string.format("map.positions 必须是对象，实际 %s。", type(data.positions))
        end
        for map_id, pos in pairs(data.positions) do
            if type(map_id) ~= "string" or graph.maps[map_id] == nil then
                return string.format(
                    "map.positions 键「%s」在当前内容中不是已知地图。", tostring(map_id))
            end
            if type(pos) ~= "table" then
                return string.format("map.positions[\"%s\"] 必须是 {x,y} 对象，实际 %s。",
                    map_id, type(pos))
            end
            for axis in pairs(pos) do
                if axis ~= "x" and axis ~= "y" then
                    return string.format("map.positions[\"%s\"] 含未知键 %s（只允许 x/y）。",
                        map_id, tostring(axis))
                end
            end
            if not util.is_integer(pos.x) then
                return string.format("map.positions[\"%s\"].x 必须是整数，实际 %s。",
                    map_id, tostring(pos.x))
            end
            if not util.is_integer(pos.y) then
                return string.format("map.positions[\"%s\"].y 必须是整数，实际 %s。",
                    map_id, tostring(pos.y))
            end
        end
        if type(data.unlocked_zones) ~= "table" or not util.is_array(data.unlocked_zones) then
            return "map.unlocked_zones 必须是数组。"
        end
        for i, zone_id in ipairs(data.unlocked_zones) do
            if not util.is_nonempty_string(zone_id) then
                return string.format("map.unlocked_zones[%d] 必须是非空字符串，实际 %s。",
                    i, tostring(zone_id))
            end
            if graph.zones[zone_id] == nil then
                return string.format(
                    "map.unlocked_zones[%d] 引用的区域「%s」在当前内容中不存在。",
                    i, zone_id)
            end
        end
        if type(data.visited_locations) ~= "table"
            or not util.is_array(data.visited_locations) then
            return "map.visited_locations 必须是数组。"
        end
        for i, visited_key in ipairs(data.visited_locations) do
            local key_map_id, key_location_id
            if type(visited_key) == "string" then
                key_map_id, key_location_id =
                    string.match(visited_key, "^([^/]+)/([^/]+)$")
            end
            if key_map_id == nil or key_location_id == nil then
                return string.format(
                    "map.visited_locations[%d]「%s」不符合 <mapId>/<locationId> 格式。",
                    i, tostring(visited_key))
            end
            local index = locations_by_map[key_map_id]
            if index == nil then
                return string.format(
                    "map.visited_locations[%d] 引用的地图「%s」在当前内容中不存在。",
                    i, key_map_id)
            end
            if index[key_location_id] == nil then
                return string.format(
                    "map.visited_locations[%d] 引用的地点「%s」在地图「%s」中不存在。",
                    i, key_location_id, key_map_id)
            end
        end
        return nil
    end

    ------------------------------------------------------------------
    -- handle（调用约定归一：冒号/点号均支持，mud.lua:347-352 先例）
    ------------------------------------------------------------------

    local handle = {}

    local function arg1(first, second)
        if first == handle then
            return second
        end
        return first
    end

    ------------------------------------------------------------------
    -- 推进（travel/enter_map/move 受门闩；unlock_zone 单步置位+发布）
    ------------------------------------------------------------------

    function handle.travel(first, second)
        local zone_id = arg1(first, second)
        return advance_call(session, function()
            local current = current_section()
            if not util.is_nonempty_string(zone_id) or graph.zones[zone_id] == nil then
                return blocked("unknown_zone",
                    string.format("未知区域：「%s」。", tostring(zone_id)))
            end
            if current.current_zone_id == nil then
                return blocked("no_zone",
                    "尚未处于任何区域（current_zone_id 为空），无法 travel。")
            end
            -- 可达（WorldMapService.cs:60-76 parity）：目标 ∈ 当前区 connects ∨ 已解锁。
            local reachable = current.unlocked_zones[zone_id] == true
            if not reachable then
                local from = graph.zones[current.current_zone_id]
                for _, target_id in ipairs(from ~= nil and from.connects or {}) do
                    if target_id == zone_id then
                        reachable = true
                        break
                    end
                end
            end
            if not reachable then
                return blocked("zone_not_reachable", string.format(
                    "区域「%s」不可达：不在当前区域「%s」的 connects 且未解锁。",
                    zone_id, current.current_zone_id))
            end
            -- 成功：unlock + 置 current（WorldMapState.cs:45-50 SetCurrentZone 自动
            -- 解锁 parity）+ 发布 zone_changed。
            current.unlocked_zones[zone_id] = true
            current.current_zone_id = zone_id
            session_state.publish(session, "zone_changed", { zone_id = zone_id })
            return { ok = true, zone_id = zone_id }
        end)
    end

    function handle.unlock_zone(first, second)
        local zone_id = arg1(first, second)
        local current = current_section()
        if not util.is_nonempty_string(zone_id) or graph.zones[zone_id] == nil then
            return blocked("unknown_zone",
                string.format("未知区域：「%s」。", tostring(zone_id)))
        end
        current.unlocked_zones[zone_id] = true
        session_state.publish(session, "zone_unlocked", { zone_id = zone_id })
        return { ok = true, zone_id = zone_id }
    end

    function handle.enter_map(first, second)
        local map_id = arg1(first, second)
        return advance_call(session, function()
            local current = current_section()
            local map_def = graph.maps[map_id]
            if map_def == nil then
                return blocked("unknown_map",
                    string.format("未知地图：「%s」。", tostring(map_id)))
            end
            current.current_map_id = map_id
            current.current_location_id = nil
            -- large 图记忆位缺省 {x=0,y=0}（MapService.cs:47-54 parity：TryGet 命中
            -- 保留记忆位，否则 Zero 并写回）；small 图无记忆位（C# :227-233 parity）。
            if map_def.kind == "large" and current.positions[map_id] == nil then
                current.positions[map_id] = { x = 0, y = 0 }
            end
            session_state.publish(session, "map_changed", { map_id = map_id })
            return { ok = true, map_id = map_id }
        end)
    end

    -- 提交段回滚（txn_gate.restore:141-153 同径）：清-重填 map 私有节（原节表对象内
    -- 清空再逐键深拷贝回填——能力侧每次经 current_section 取节即读到恢复值，无别名
    -- 残留）。
    local function restore_map_section(snap)
        local section = session_state.section_data(session, CAP_NAME)
        for key in pairs(section) do
            section[key] = nil
        end
        for key, value in pairs(snap) do
            section[key] = util.deepcopy(value)
        end
    end

    function handle.move(first, second)
        local location_id = arg1(first, second)
        return advance_call(session, function()
            move_receipts[session] = nil -- 每轮运行回执自此起算（陈旧回执不跨运行误标）
            ----------------------------------------------------------------
            -- 预检段（只读）：拒绝即整体失败——三能力零改动零事件零耗时。
            ----------------------------------------------------------------
            local current = current_section()
            local map_id = current.current_map_id
            if map_id == nil then
                move_receipts[session] = { committed = false }
                return blocked("no_map",
                    "尚未进入任何地图（current_map_id 为空），无法 move。")
            end
            local map_def = graph.maps[map_id] -- 不变式：current_map_id 恒为已知图
            local index = locations_by_map[map_id]
            local loc = index ~= nil and index[location_id] or nil
            if loc == nil then
                move_receipts[session] = { committed = false }
                return blocked("unknown_location", string.format(
                    "地点「%s」不属于当前地图「%s」。", tostring(location_id), map_id))
            end
            local has_position = type(loc.position) == "table"
            local is_large = map_def ~= nil and map_def.kind == "large"
            -- 大图耗时（MapService.cs:227-246 parity）：记忆位缺省 Zero（C# TryGet 失败
            -- → MapPosition.Zero）；小图或无 position 的地点 → 0（C# 直接 return 0）。
            -- 耗时先算后提交（预检段只读，提交与否见下三段）。
            local cost = 0
            if is_large and has_position then
                local from_pos = current.positions[map_id] or { x = 0, y = 0 }
                cost = map_machine.move_cost(from_pos, loc.position)
                if type(cost) ~= "number" then
                    cost = 0 -- 装载层契约返回整数；非数值防御
                end
            end
            -- 耗时回执与推进（§0/§4.2/§5）：耗时只计算并回执于结果（consumed_slots），
            -- map_clock 桥显式组合才推进 clock 能力——仅 cost>0 且 clock 端口在场才调
            -- clock.advance(cost,0)（0 不调入口，mud_clock.lua:106-113 同径）；无 clock
            -- 桥只回执零推进（不强制时钟，§A diverge）。
            local consumed_slots = cost
            local delegate_mud = loc.mud_room ~= nil and mud_port ~= nil
            local advance_clock = cost > 0 and clock_port ~= nil

            ----------------------------------------------------------------
            -- 内部准备：提交前节快照（txn_gate.snapshot:129-137 同径）——提交段内部
            -- 错误的回滚依据。map 本地节恒快照；mud/clock 节经桥端口按将触达的提交
            -- 步骤快照（桥不解析节内部，整节深拷贝）。
            ----------------------------------------------------------------
            local map_snap = util.deepcopy(current_section())
            local mud_snap = nil
            local clock_snap = nil
            if delegate_mud then
                mud_snap = mud_port.snapshot()
            end
            if advance_clock then
                clock_snap = clock_port.snapshot()
            end

            ----------------------------------------------------------------
            -- 提交段：listeners 暂换采集器（txn_gate.begin:114-127 同径——事件按序
            -- 缓冲不即时送达，段内无宿主代码在栈；拒绝/回滚路径缓冲一并丢弃）。
            ----------------------------------------------------------------
            local saved_listeners = util.is_table(session.listeners)
                and session.listeners or {}
            local buffer = {}
            session.listeners = { function(event, payload)
                buffer[#buffer + 1] =
                    { event = event, payload = util.deepcopy(payload) }
            end }

            local mud_result = nil
            local function commit_body()
                -- 1) mud 业务门（先于一切提交；其拒绝路径在 mud 机器内部先于任何
                --    状态写——mud_machine.lua:890-898 story_busy/:504-518
                --    room_not_found 实读）。拒绝 → 携带原 result 返回（零改动；
                --    拒绝路径零发布，缓冲为空可安全丢弃）。
                if delegate_mud then
                    mud_result = mud_port.enter_room(loc.mud_room)
                    if type(mud_result) ~= "table" or mud_result.success ~= true then
                        return { mud_rejected = mud_result }
                    end
                end
                -- 2) map 层提交：记忆位（large 且有 position）、visited、
                --    current_location_id。
                if is_large and has_position then
                    current.positions[map_id] = { x = loc.position.x, y = loc.position.y }
                end
                current.visited_locations[map_id .. "/" .. location_id] = true
                current.current_location_id = location_id
                -- 3) clock 推进（仅 cost>0 且端口在场，0 不调入口，mud_clock.lua:
                --    106-113 同径）；回执以端口返回为准（§4.3）。
                if advance_clock then
                    local advanced = clock_port.advance(cost, 0)
                    if type(advanced) == "number" then
                        consumed_slots = advanced
                    end
                end
                -- 4) map_location_changed 缓冲发布（提交完成哨兵：恒为该次 move
                --    最后一个事件）。
                session_state.publish(session, "map_location_changed", {
                    map_id = map_id,
                    location_id = location_id,
                    consumed_slots = consumed_slots,
                })
                return nil
            end

            local commit_ok, commit_outcome = pcall(commit_body)
            if not commit_ok then
                -- 提交段内部错误（底座缺陷/缺陷 kit）：按提交前快照回滚已触达节——
                -- 无跨能力半态（可恢复状态）；缓冲事件一并丢弃（描述未提交状态）；
                -- 原始错误原样冒泡（不转译不伪报业务失败），回执 committed=false。
                restore_map_section(map_snap)
                if mud_snap ~= nil then
                    mud_port.restore(mud_snap)
                end
                if clock_snap ~= nil then
                    clock_port.restore(clock_snap)
                end
                session.listeners = saved_listeners
                move_receipts[session] = { committed = false }
                error(commit_outcome, 0)
            end
            if type(commit_outcome) == "table"
                and commit_outcome.mud_rejected ~= nil then
                -- mud 业务拒绝（先于一切提交）：三能力零改动零耗时零 visited（本批
                -- 修订旧 §A「map 层已提交不回滚」diverge——业务拒绝不移动）。缓冲为
                -- 空，恢复 listeners 即可。
                session.listeners = saved_listeners
                move_receipts[session] = { committed = false }
                return {
                    ok = false,
                    code = "mud_blocked",
                    message = string.format(
                        "map move 委托 mud:enter_room「%s」被拒：%s。",
                        loc.mud_room, tostring(commit_outcome.mud_rejected.message)),
                    mud = commit_outcome.mud_rejected,
                }
            end

            ----------------------------------------------------------------
            -- 通知段：提交段全部成功——先写回执 committed=true/notified=false
            -- （提交/通知段边界），再恢复真实 listeners 按提交序统一送达缓冲事件
            -- （事件序=提交序；map_location_changed 恒最后=提交完成哨兵）。
            ----------------------------------------------------------------
            move_receipts[session] = { committed = true, notified = false }
            session.listeners = saved_listeners
            local notify_ok, notify_err = pcall(function()
                for _, item in ipairs(buffer) do
                    session_state.publish(session, item.event, item.payload)
                end
            end)
            if not notify_ok then
                -- 首个监听器异常中止通知流：三能力已提交状态保持完整（不回滚），
                -- 回执保持 committed=true/notified=false（异常后经 move_receipt()
                -- 显式查询判定，不凭异常类型猜测），异常原值冒泡（不伪报业务失败）。
                -- 重试同地点经已提交记忆位重算 cost=0，不重复耗时。
                error(notify_err, 0)
            end
            move_receipts[session].notified = true
            if mud_result ~= nil then
                return {
                    ok = true,
                    map_id = map_id,
                    location_id = location_id,
                    consumed_slots = consumed_slots,
                    mud = mud_result,
                }
            end
            return {
                ok = true,
                map_id = map_id,
                location_id = location_id,
                consumed_slots = consumed_slots,
            }
        end)
    end

    ------------------------------------------------------------------
    -- 查询（只读、不受门闩、深拷返回）
    ------------------------------------------------------------------

    function handle.current_zone_id()
        return current_section().current_zone_id
    end

    function handle.current_map_id()
        return current_section().current_map_id
    end

    function handle.current_location_id()
        return current_section().current_location_id
    end

    -- 明确提交回执只读查询（txn_gate.receipt:100-104 同径；不受门闩——通知回调栈内
    -- 查询可见 committed=true/notified=false 在途形态）。语义见文件头「move 一致性
    -- 契约」；返回 map 持有的回执表本体（两布尔字段，宿主勿改——txn_gate.receipt 同径）。
    function handle.move_receipt()
        return move_receipts[session]
    end

    -- 当前区 connects ∩ 已知 zone（WorldMapService.cs:49-58 parity），过滤未解析目标
    -- （合同 §A），字节序。无当前区 → 空数组。
    function handle.accessible_zones()
        local current = current_section()
        local zone_id = current.current_zone_id
        if zone_id == nil then
            return {}
        end
        local zone = graph.zones[zone_id]
        if zone == nil then
            return {} -- 不变式上不可达，防御
        end
        local out = {}
        for _, target_id in ipairs(zone.connects or {}) do
            if graph.zones[target_id] ~= nil then
                out[#out + 1] = target_id
            end
        end
        table.sort(out)
        return out
    end

    function handle.unlocked_zones()
        return sorted_keys(current_section().unlocked_zones)
    end

    function handle.visited_locations()
        return sorted_keys(current_section().visited_locations)
    end

    -- 按层查询（WorldMapService.cs:78-79 parity）：tier 严格相等匹配（nil 匹配未设
    -- tier 的区域），字节序。
    function handle.zones_at_tier(first, second)
        local tier = arg1(first, second)
        local out = {}
        for zone_id, zone in pairs(graph.zones) do
            if zone.tier == tier then
                out[#out + 1] = zone_id
            end
        end
        table.sort(out)
        return out
    end

    function handle.zone_view(first, second)
        local zone_id = arg1(first, second)
        local zone = graph.zones[zone_id]
        if zone == nil then
            return nil
        end
        return util.deepcopy(zone)
    end

    function handle.map_view(first, second)
        local map_id = arg1(first, second)
        local map_def = graph.maps[map_id]
        if map_def == nil then
            return nil
        end
        return util.deepcopy(map_def)
    end

    -- 全图投影计数（WorldLocationProjectionService.cs:93-108 简化 parity，§4.1）。
    function handle.world_view()
        return util.deepcopy(map_machine.projection(graph))
    end

    ------------------------------------------------------------------
    -- 存档回调（save_sections 冻结机制自动调用；点/冒号调用均支持，§8）
    ------------------------------------------------------------------

    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local current = session_state.section_data(st, CAP_NAME)
        return {
            current_zone_id = current.current_zone_id,
            current_map_id = current.current_map_id,
            current_location_id = current.current_location_id,
            positions = util.deepcopy(current.positions),
            unlocked_zones = sorted_keys(current.unlocked_zones),
            visited_locations = sorted_keys(current.visited_locations),
        }
    end

    function handle.validate(first, second)
        return validate_data(arg1(first, second))
    end

    -- 对账（§8）：整节替换已由 save_sections 承担（save_sections.lua:249-251）；本回调
    -- validate 同径 + 以档重建集合形状 + current 并入 unlocked。零发布零副作用。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "map load_data 需要 state 表。")
        local message = validate_data(data)
        if message ~= nil then
            util.fail("save_invalid", message)
        end
        -- 先深拷打断别名（clock.lua:276 同径——直调 save_sections.restore 时 data 与
        -- 节同表，清节会连同 data 一起清空）。
        local fresh = util.deepcopy(data)
        local current = session_state.section_data(st, CAP_NAME)
        for key in pairs(current) do
            current[key] = nil
        end
        current.current_zone_id = fresh.current_zone_id
        current.current_map_id = fresh.current_map_id
        current.current_location_id = fresh.current_location_id
        current.positions = fresh.positions
        local unlocked = {}
        for _, zone_id in ipairs(fresh.unlocked_zones) do
            unlocked[zone_id] = true
        end
        if fresh.current_zone_id ~= nil then
            unlocked[fresh.current_zone_id] = true -- 对账：current 并入 unlocked
        end
        current.unlocked_zones = unlocked
        local visited = {}
        for _, visited_key in ipairs(fresh.visited_locations) do
            visited[visited_key] = true
        end
        current.visited_locations = visited
    end

    return handle
end

return M
