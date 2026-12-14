-- kernel/multi/map_machine.lua -- 世界地图纯图内核 + 内容装载聚合校验（合同
-- .zcode/world-map-contract.md §4.1，任务 A）。
--
-- 定位：map 能力的纯函数内核——世界区（zone）连接图 + 地图（map）地点图两层结构、
-- 内容装载聚合校验、移动耗时与投影计数。零存储零事件零 require 之外副作用；
-- 会话态（当前区/图/地点、大图记忆位、解锁区、到访地点）一律由 kernel/multi/map.lua
-- 经私有节+端口持有（合同 §4.2），本模块不持有任何会话状态。
--
-- C# 行为参照（iml/src/，parity 而非翻译）：
--   WorldLocationCatalogService.cs:74-119    节点 id 方案 map-location:{map}/{loc}
--   WorldLocationCatalogService.cs:351-365   区连接目标不存在 → 边保留（TargetLocationId
--                                            为 null 的 parity=边记 resolved=false+warning）
--   MapDefinition.cs:12                      map kind 缺省 Small
--   MapService.cs:227-246 + MapPosition.cs:3-13
--                                            大图位移耗时 (int)(dist/10) 截断；position
--                                            在移动侧按图 kind 判定（小图允许但忽略，
--                                            装载层照常收数）
--   WorldLocationProjectionService.cs:93-108 投影计数（简化 parity，不含交互）
--
-- 装载聚合先例：kernel/multi/mud_content.lua:424-425/:464-467——自建 checker 校验
-- 失败聚合全部错误后 fail("content_invalid")（只引用不改）。
--
-- require 白名单（合同 §4.1 冻结）：恰 kernel.util。故校验收集器就地实现，不复用
-- story_content.Checker（mud_content 的注入式共享收集器依赖该 require）。
--
-- 使能门（opts）：location.mud_room 绑定须 allow_mud_binding=true 且房间 id 在
-- opts.mud_room_ids（{id=true} 集，由 map.lua 自 ctx.content.mud_rooms 仅取 id
-- 构造）。禁止解析 mud 房内部——出口/交互归 mud 能力，mud 房仅作绑定目标字符串、
-- 不建节点（区分 MUD 房间与地图地点；两参 raw 均 nil → 空图，皆缺的 invalid_argument
-- 拒绝归 map.lua setup 期）。

local util = require("kernel.util")

local M = {}

------------------------------------------------------------------
-- 节点/边常量（合同 §4.1：mud 房仅作绑定目标字符串，不建节点）
------------------------------------------------------------------

-- 词表形式（键=规范串）：成员判断 M.NODE_KINDS[k] 真值可用，取规范串亦可用。
M.NODE_KINDS = { world_zone = "world_zone", map = "map", map_location = "map_location" }
M.EDGE_KINDS = { zone_connection = "zone_connection", map_contains = "map_contains" }

local EDGE = M.EDGE_KINDS

local MAP_KINDS = { small = true, large = true }

------------------------------------------------------------------
-- 校验收集器（mud_content.lua:424-425 聚合先例的就地实现）
------------------------------------------------------------------

local Checker = {}
Checker.__index = Checker

function Checker.new()
    return setmetatable({ errors = {}, warnings = {} }, Checker)
end

function Checker:error(path, reason)
    self.errors[#self.errors + 1] = string.format("%s: %s", path, reason)
end

function Checker:warn(path, reason)
    self.warnings[#self.warnings + 1] = string.format("%s: %s", path, reason)
end

function Checker:require_string(tbl, key, path)
    local value = tbl[key]
    if type(value) ~= "string" or value == "" then
        self:error(path .. "." .. key, "必须是非空字符串。")
        return nil
    end
    return value
end

function Checker:optional_string(tbl, key, path, default)
    local value = tbl[key]
    if value == nil then
        return default
    end
    if type(value) ~= "string" then
        self:error(path .. "." .. key, "必须是字符串。")
        return default
    end
    return value
end

-- 序列字段：缺失/空 -> 返回空表；非序列 -> 错误。
function Checker:array(tbl, key, path)
    local value = tbl[key]
    if value == nil then
        return {}
    end
    if not util.is_array(value) then
        self:error(path .. "." .. key, "必须是数组。")
        return {}
    end
    return value
end

------------------------------------------------------------------
-- 字段校验
------------------------------------------------------------------

-- map/loc id 禁含「:」：地点节点 id 形 map-location:{map}/{loc}（合同 §4.1；
-- mud_content.lua:264-270 forbid_pipe 同径——分隔符禁入 id）。
local function forbid_colon(checker, value, path, what)
    if type(value) == "string" and value:find(":", 1, true) then
        checker:error(path, string.format("%s 的 id 不允许包含「:」（节点 id 分隔符）。", what))
        return false
    end
    return true
end

-- position={x=整数,y=整数} 可选（C# MapService.cs:227-233：小图允许但忽略——
-- 收数照常，忽略行为在 map.lua 移动侧按图 kind 判定）。非法 -> 错误并丢弃。
local function check_position(checker, value, path)
    if value == nil then
        return nil
    end
    if type(value) ~= "table"
        or not util.is_integer(value.x) or not util.is_integer(value.y) then
        checker:error(path, "必须是含整数 x 与 y 的对象。")
        return nil
    end
    return { x = value.x, y = value.y }
end

-- 使能门（合同 §4.1）：mud_room 存在而未使能 -> 「需组合 mud 桥」；使能而
-- mud_room_ids 缺失已在 opts 级聚合（防悬空引用）；使能且集合无此 id -> 引用
-- 房间不存在。mud_room_ids 为 {id=true} 集——只做 id 隶属判断，禁解析 mud 房内部。
local function check_mud_binding(checker, room_id, path, binding)
    if not binding.allow then
        checker:error(path .. ".mud_room", string.format(
            "地图地点绑定 mud 房间「%s」需组合 mud 桥（map_mud）。", room_id))
        return
    end
    if binding.ids == nil then
        return -- opts.mud_room_ids 缺失已聚合报错，避免逐地点重复计数
    end
    if not binding.ids[room_id] then
        checker:error(path .. ".mud_room",
            string.format("引用的 mud 房间「%s」不存在。", room_id))
    end
end

------------------------------------------------------------------
-- 装载：world_zones（先全量入册，再统一解析 connects → 边）
------------------------------------------------------------------

local function load_world_zones(checker, raw, zones, zone_order)
    if raw == nil then
        return
    end
    if not util.is_array(raw) then
        checker:error("world_zones", "内容必须是区域数组。")
        return
    end
    for i, zone_raw in ipairs(raw) do
        local path = string.format("world_zones[%d]", i)
        if type(zone_raw) ~= "table" then
            checker:error(path, "区域必须是对象。")
        else
            local id = checker:require_string(zone_raw, "id", path)
            if id and zones[id] then
                checker:error(path, string.format("区域 id「%s」重复。", id))
                id = nil
            end
            local name = checker:optional_string(zone_raw, "name", path, id or "")
            local zone_type = zone_raw.type
            if zone_type ~= nil and (type(zone_type) ~= "string" or zone_type == "") then
                checker:error(path .. ".type", "必须是非空字符串。")
                zone_type = nil
            end
            local tier = zone_raw.tier
            if tier ~= nil and (not util.is_integer(tier) or tier < 0) then
                checker:error(path .. ".tier", "必须是非负整数。")
                tier = nil
            end
            -- connects=[非空串]（去重保序）：connect_pos 记去重后元素的原序列号，
            -- 供解析期 warning 路径精确回指。
            local connects = {}
            local connect_pos = {}
            local seen = {}
            for j, target in ipairs(checker:array(zone_raw, "connects", path)) do
                if type(target) ~= "string" or target == "" then
                    checker:error(string.format("%s.connects[%d]", path, j),
                        "必须是非空字符串。")
                elseif not seen[target] then
                    seen[target] = true
                    connects[#connects + 1] = target
                    connect_pos[#connect_pos + 1] = j
                end
            end
            if id then
                local zone = {
                    id = id,
                    name = name,
                    type = zone_type,
                    tier = tier,
                    connects = connects,
                }
                zones[id] = zone
                zone_order[#zone_order + 1] =
                    { path = path, zone = zone, connect_pos = connect_pos }
            end
        end
    end
end

-- 解析期（全量入册后）：connects 指向不存在 zone → 不报错，边记 resolved=false
-- + warning（C# WorldLocationCatalogService.cs:351-365 parity）。
local function resolve_zone_connections(checker, zone_order, zones, edges)
    for _, entry in ipairs(zone_order) do
        for k, target in ipairs(entry.zone.connects) do
            local resolved = zones[target] ~= nil
            if not resolved then
                checker:warn(string.format("%s.connects[%d]", entry.path,
                    entry.connect_pos[k]), string.format(
                    "连接目标区域「%s」不存在，边保留（resolved=false）。", target))
            end
            edges[#edges + 1] = {
                kind = EDGE.zone_connection,
                from = entry.zone.id,
                to = target,
                resolved = resolved,
            }
        end
    end
end

------------------------------------------------------------------
-- 装载：world_maps / locations（contains 边随地点即时生成）
------------------------------------------------------------------

local function load_map_locations(checker, raw, map_path, map_id, map, binding,
        locations, edges)
    local seen = {}
    for j, loc_raw in ipairs(raw) do
        local path = string.format("%s.locations[%d]", map_path, j)
        if type(loc_raw) ~= "table" then
            checker:error(path, "地图地点必须是对象。")
        else
            local id = checker:require_string(loc_raw, "id", path)
            local id_ok = id ~= nil and forbid_colon(checker, id, path, "地点")
            local name = checker:optional_string(loc_raw, "name", path, id or "")
            local position = check_position(checker, loc_raw.position, path .. ".position")
            local mud_room = loc_raw.mud_room
            if mud_room ~= nil then
                if type(mud_room) ~= "string" or mud_room == "" then
                    checker:error(path .. ".mud_room", "必须是非空字符串。")
                    mud_room = nil
                else
                    check_mud_binding(checker, mud_room, path, binding)
                end
            end
            -- 地图 id 非法（缺失/冒号/重复）时地点仅校验不建记录（节点 id 需合法
            -- map id；错误已聚合，mud_content.lua:319-384 同径）。
            if map_id and id_ok then
                if seen[id] then
                    checker:error(path, string.format("地点 id「%s」重复。", id))
                else
                    seen[id] = true
                    local loc = {
                        node = string.format("map-location:%s/%s", map_id, id),
                        map_id = map_id,
                        id = id,
                        name = name,
                        position = position,
                        mud_room = mud_room,
                    }
                    map.locations[#map.locations + 1] = loc
                    locations[loc.node] = loc
                    edges[#edges + 1] = {
                        kind = EDGE.map_contains,
                        from = map_id,
                        to = loc.node,
                        resolved = true,
                    }
                end
            end
        end
    end
end

local function load_world_maps(checker, raw, binding, maps, locations, edges)
    if raw == nil then
        return
    end
    if not util.is_array(raw) then
        checker:error("world_maps", "内容必须是地图数组。")
        return
    end
    for i, map_raw in ipairs(raw) do
        local path = string.format("world_maps[%d]", i)
        if type(map_raw) ~= "table" then
            checker:error(path, "地图必须是对象。")
        else
            local id = checker:require_string(map_raw, "id", path)
            local id_ok = id ~= nil and forbid_colon(checker, id, path, "地图")
            local kind = map_raw.kind
            if kind == nil then
                kind = "small" -- MapDefinition.cs:12 parity
            elseif type(kind) ~= "string" or not MAP_KINDS[kind] then
                checker:error(path .. ".kind", "必须是「small」或「large」。")
                kind = "small"
            end
            local map = {
                id = id,
                kind = kind,
                name = checker:optional_string(map_raw, "name", path, id or ""),
                description = checker:optional_string(map_raw, "description", path, ""),
                locations = {},
            }
            local store_id = nil
            if id and id_ok then
                if maps[id] then
                    checker:error(path, string.format("地图 id「%s」重复。", id))
                else
                    store_id = id
                end
            end
            load_map_locations(checker, checker:array(map_raw, "locations", path),
                path, store_id, map, binding, locations, edges)
            if store_id then
                maps[id] = map
            end
        end
    end
end

------------------------------------------------------------------
-- 入口
------------------------------------------------------------------

-- raw_world_zones/raw_world_maps：两参均可 nil（皆 nil → 空图；map.lua setup 期
-- 负责皆缺时的 invalid_argument 拒绝，装载层允许空图）。opts：
-- { allow_mud_binding=boolean, mud_room_ids={id=true}|nil }，可整表省略
-- （缺省=禁 mud 绑定）。
-- 返回 { zones={[id]=zone}, maps={[id]=map}, locations={[node_id]=loc},
-- edges, warnings }。校验失败聚合全部错误后 fail("content_invalid")。
function M.load(raw_world_zones, raw_world_maps, opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument", "map_machine.load 需要 opts 表或 nil。")
    end
    local allow_mud_binding = opts ~= nil and opts.allow_mud_binding == true
    local mud_room_ids = opts ~= nil and opts.mud_room_ids or nil
    if allow_mud_binding and mud_room_ids ~= nil and type(mud_room_ids) ~= "table" then
        util.fail("invalid_argument",
            "map_machine.load 使能 mud 绑定时 opts.mud_room_ids 必须是 {id=true} 集合表。")
    end

    local checker = Checker.new()
    if allow_mud_binding and mud_room_ids == nil then
        checker:error("opts.mud_room_ids",
            "使能 mud 绑定需提供 mud_room_ids（content.mud_rooms 缺失，防悬空引用）。")
    end

    local zones, maps, locations, edges = {}, {}, {}, {}
    local zone_order = {}
    load_world_zones(checker, raw_world_zones, zones, zone_order)
    resolve_zone_connections(checker, zone_order, zones, edges)
    load_world_maps(checker, raw_world_maps,
        { allow = allow_mud_binding, ids = mud_room_ids }, maps, locations, edges)

    if #checker.errors > 0 then
        util.fail("content_invalid",
            "内容校验失败，共 " .. #checker.errors .. " 处：\n  - " ..
            table.concat(checker.errors, "\n  - "))
    end

    return {
        zones = zones,
        maps = maps,
        locations = locations,
        edges = edges,
        warnings = checker.warnings,
    }
end

------------------------------------------------------------------
-- 移动耗时（MapService.cs:238 (int)(dist/10) 截断 parity；MapPosition.cs:3-13）
------------------------------------------------------------------

-- from_pos/to_pos：{x=整数,y=整数}（装载/存档校验保证）。nil 入参 → 0。
function M.move_cost(from_pos, to_pos)
    if type(from_pos) ~= "table" or type(to_pos) ~= "table" then
        return 0
    end
    local dx = (to_pos.x or 0) - (from_pos.x or 0)
    local dy = (to_pos.y or 0) - (from_pos.y or 0)
    return math.floor(math.sqrt(dx * dx + dy * dy) / 10)
end

------------------------------------------------------------------
-- 投影计数（WorldLocationProjectionService.cs:93-108 简化 parity，不含交互）
------------------------------------------------------------------

function M.projection(graph)
    local g = type(graph) == "table" and graph or {}
    local zones = g.zones or {}
    local maps = g.maps or {}
    local locations = g.locations or {}
    local edges = g.edges or {}
    local zone_connections, contains_edges = 0, 0
    for _, edge in ipairs(edges) do
        if edge.kind == EDGE.zone_connection then
            zone_connections = zone_connections + 1
        elseif edge.kind == EDGE.map_contains then
            contains_edges = contains_edges + 1
        end
    end
    local mud_bindings = 0
    for _, loc in pairs(locations) do
        if loc.mud_room ~= nil then
            mud_bindings = mud_bindings + 1
        end
    end
    local zones_count, maps_count, locations_count = 0, 0, 0
    for _ in pairs(zones) do
        zones_count = zones_count + 1
    end
    for _ in pairs(maps) do
        maps_count = maps_count + 1
    end
    for _ in pairs(locations) do
        locations_count = locations_count + 1
    end
    return {
        zones = zones_count,
        maps = maps_count,
        locations = locations_count,
        zone_connections = zone_connections,
        contains_edges = contains_edges,
        mud_bindings = mud_bindings,
    }
end

return M
