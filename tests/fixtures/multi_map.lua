-- tests/fixtures/multi_map.lua -- 可选 map 能力与两桥验收 fixture（合同
-- .zcode/world-map-contract.md §9）。纯数据 + 组装助手：本文件不 require 任何
-- kernel 模块（纯数据），不触碰 legacy RPG 模块；会话组装归 tests/test_multi_map.lua
-- 与 tests/test_multi_map_bridges.lua。
--
-- 场景矩阵：
--   基座（无桥）：zones 干净图（无未知 connects）+ 村落图（small，position 允许但
--     忽略）+ 荒野图（large，位移耗时 floor(dist/10)）。location 无 mud_room。
--   使能门负例：keep_map 引用 mud_room（无桥 → content_invalid「需组合 mud 桥」；
--     桥在而 mud_rooms 缺 → content_invalid；桥在但房间 id 不存在 → content_invalid）。
--   warning 正例：capital.connects 含未知目标 ghost_valley → 装载成功 + warning
--     （边记 resolved=false，C# WorldLocationCatalogService.cs:351-365 parity）。
--   +map_clock：荒野图 large 位移耗时>0 推进 clock（camp→ruins dist=50→cost 5，
--     camp→shrine dist=10→cost 1，ruins→shrine dist=√2000≈44.72→cost 4）。
--   +map_mud：堡楼图 gate 绑定 mud 房 hall（委托 mud:enter_room）。

local F = {}

------------------------------------------------------------------
-- 世界区（zone）数组
------------------------------------------------------------------

F.zone_heartland = {
    id = "heartland", name = "中心地", type = "plain", tier = 0,
    connects = { "east_march", "capital" },
}
F.zone_east = {
    id = "east_march", name = "东境", type = "border", tier = 1,
    connects = { "heartland" },
}
F.zone_capital = {
    id = "capital", name = "都城", type = "city", tier = 1,
    connects = { "heartland", "ghost_valley" }, -- ghost_valley 不存在 → warning+边保留
}
F.zone_capital_clean = {
    id = "capital", name = "都城", type = "city", tier = 1,
    connects = { "heartland" },
}

-- 干净基座（零未知 connects）。
F.zones_base = { F.zone_heartland, F.zone_east, F.zone_capital_clean }

-- 带未知 connects 目标（warning 正例）。
F.zones_with_ghost = { F.zone_heartland, F.zone_east, F.zone_capital }

------------------------------------------------------------------
-- 地图（map）与地点（location）
------------------------------------------------------------------

-- 小图：position 允许但忽略（C# MapService.cs:227-233 parity）；移动零耗时。
F.map_village = {
    id = "village_map", kind = "small", name = "村落图", description = "一座安静的小村。",
    locations = {
        { id = "well", name = "水井" },
        { id = "shop_door", name = "铺门", position = { x = 3, y = 4 } },
    },
}

-- 大图：位移耗时 floor(dist/10)（MapService.cs:238 parity）：
--   camp(0,0)→ruins(30,40)：dist=50 → cost 5；camp→shrine(10,0)：dist=10 → cost 1；
--   ruins→shrine：dist=√2000≈44.72 → cost 4。
F.map_wild = {
    id = "wild_map", kind = "large", name = "荒野图", description = "广袤的荒野。",
    locations = {
        { id = "camp", name = "营地", position = { x = 0, y = 0 } },
        { id = "ruins", name = "遗迹", position = { x = 30, y = 40 } },
        { id = "shrine", name = "神龛", position = { x = 10, y = 0 } },
    },
}

-- 堡楼图：gate 绑定 mud 房 hall（+map_mud 组合委托面）；ghost_room 仅供使能门负例
-- （桥在而 id 不在 mud_room_ids → content_invalid）。
F.map_keep = {
    id = "keep_map", kind = "small", name = "堡楼图", description = "一座堡楼。",
    locations = {
        { id = "gate", name = "堡门", mud_room = "hall" },
        { id = "yard", name = "堡院" },
    },
}

-- 使能门负例专用图：引用不存在的 mud 房间。
F.map_keep_bad_room = {
    id = "keep_bad_map", kind = "small", name = "坏绑定图",
    locations = {
        { id = "gate", name = "堡门", mud_room = "ghost_room" },
    },
}

F.maps_base = { F.map_village, F.map_wild }

------------------------------------------------------------------
-- mud 房间（raw 形；map 仅取 id 集，不解析房内部——出口/交互归 mud 能力）
------------------------------------------------------------------

F.mud_hall = {
    id = "hall", name = "堡楼大厅", description = "堡楼的大厅。",
    exits = { { direction = "east", targetRoomId = "vault", label = "耳房" } },
}
F.mud_vault = { id = "vault", name = "耳房", description = "狭小的耳房。" }
F.mud_rooms = { F.mud_hall, F.mud_vault }

------------------------------------------------------------------
-- content 组装助手
------------------------------------------------------------------

function F.content_world(zones, maps)
    return { world_zones = zones, world_maps = maps }
end

function F.content_map_mud(zones, maps, mud_rooms)
    return { world_zones = zones, world_maps = maps, mud_rooms = mud_rooms }
end

return F
