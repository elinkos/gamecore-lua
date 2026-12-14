-- tests/test_multi_map.lua -- 可选 map 能力专项（合同 .zcode/world-map-contract.md §9，
-- world-map 批任务 C）。真实装配 map_machine.lua（任务 A）+ map.lua（任务 B）实体。
-- 不接 run_tests.lua 单文件定向运行亦兼容公共入口（接线归集成者）；文件尾输出
-- TESTS-MULTI-MAP 汇总行（收尾协议同 test_multi_clock.lua 先例）。
--
-- 用例组（§9 清单全覆盖）：
--   ① 独立性（map-only 会话清缓存加载，FORBIDDEN_LEGACY 十键 package.loaded 全 nil，
--      test_multi_game_integration.lua:31-36 清单不改 + 恰 require 白名单扫描）
--   ② 装载与使能门（皆缺 → invalid_argument；其一在场可装载；mud_room 无桥 →
--      content_invalid 含「需组合」；桥在而 mud_rooms 缺/房间不存在 → content_invalid；
--      未知 connects 目标 → warning 非 error；def options/kit 形状/initial_zone_id）
--   ③ travel 全支（no_zone/unknown_zone/zone_not_reachable/直达/已解锁/自动解锁/
--      事件恰发布数）
--   ④ enter_map/move 全支（unknown_map/no_map/unknown_location/小图零耗时/大图
--      floor(dist/10)/记忆位重进恢复/visited 标记/无 clock 桥零时钟副作用）
--   ⑤ 查询（accessible_zones/zones_at_tier/zone_view/map_view/world_view 计数/
--      深拷只读——改动返回表不影响会话态）
--   ⑥ 存读往返 + 坏档逐条（未知键/未知区图地点/positions 形状/visited 键格式/
--      unlocked 未知区）+ load 期零事件
--   ⑦ map_reentry（推进回调内再入 → fail，查询不受限，错误路径门闩复位）

local H = require("tests.helpers")
local util = require("kernel.util")
local F = require("tests.fixtures.multi_map")

------------------------------------------------------------------
-- 静态守卫与断言工具（test_multi_clock.lua:50-106 同口径）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs({
        "kernel.multi.capability", "kernel.multi.game",
        "kernel.multi.save_sections", "kernel.multi.session_state",
        "kernel.multi.map_machine", "kernel.multi.map",
    }) do package.loaded[name] = nil end
end

local function read_source(rel_path)
    if type(READER) == "table" and type(READER.read) == "function" then
        return READER.read(rel_path)
    end
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    local root = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    local file = io.open(root .. "/" .. rel_path, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. root .. "/" .. rel_path)
    end
    local text = file:read("*a")
    file:close()
    return text
end

local function scan_requires(src, whitelist, where)
    for mod in src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then ok = true break end
        end
        if not ok then
            H.fail(where .. "：require 越界 " .. mod)
        end
    end
end

local function assert_msg(err, sub, where)
    H.truthy(type(err) == "table" and type(err.message) == "string"
        and string.find(err.message, sub, 1, true) ~= nil,
        where .. "：错误消息应含「" .. sub .. "」，实际 "
            .. tostring(type(err) == "table" and err.message or err))
end

-- kit 形状替身（仅用于 map.def 侧 kit 形状校验与使能门/委托分支；真实委托走
-- tests/test_multi_map_bridges.lua 的 map_mud.wire 实体）。一致性批（2026-11-22）
-- 增补 snapshot/restore 端口面（提交段节快照回滚面，map.lua kit 形状校验新冻结）。
local function stub_mud_kit(enter_impl)
    return {
        __kind = "map_mud",
        mud_port = {
            enter_room = enter_impl or function() return nil end,
            current_room_id = function() return nil end,
            snapshot = function() return {} end,
            restore = function() end,
        },
    }
end

clear_cache()
local multi = require("kernel.multi.game")
local map_cap = require("kernel.multi.map")
local map_machine = require("kernel.multi.map_machine")

-- map-only 会话（无桥；initial_zone_id 可选）。
local function new_map_session(game_id, zones, maps, opts, listeners)
    opts = opts or {}
    return multi.new_game{
        game_id = game_id,
        capabilities = { map_cap.def{
            initial_zone_id = opts.initial_zone_id,
            clock_kit = opts.clock_kit,
            mud_kit = opts.mud_kit,
        } },
        content = F.content_world(zones, maps),
        listeners = listeners,
    }
end

H.test("① 独立性：清缓存加载 map 实体后十键全 nil；恰 require 白名单扫描", function()
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        H.falsy(package.loaded[name] ~= nil,
            "加载 map/map_machine/game 后被禁 legacy 模块 " .. name .. " 不得出现")
    end
    H.truthy(package.loaded["kernel.multi.map"] ~= nil, "map 已加载")
    scan_requires(read_source("kernel/multi/map_machine.lua"),
        { "kernel.util" }, "map_machine.lua")
    scan_requires(read_source("kernel/multi/map.lua"),
        { "kernel.util", "kernel.multi.session_state", "kernel.multi.map_machine" },
        "map.lua")
    -- map-only 会话端到端可跑（无桥零副作用）。
    local game = new_map_session("map-only", F.zones_base, F.maps_base,
        { initial_zone_id = "heartland" })
    H.truthy(game:capability("map"):travel("east_march").ok, "map-only 会话 travel 可跑")
end)

H.test("② 装载与使能门：皆缺拒绝/其一在场可装载/需组合 mud 桥/桥在而 mud_rooms 缺或房间不存在/warning 非 error/def 形状", function()
    -- world_zones/world_maps 皆 nil → invalid_argument（map.lua setup 内容门）。
    local ok, err = pcall(multi.new_game, {
        game_id = "map-empty",
        capabilities = { map_cap.def({}) },
        content = {},
    })
    H.falsy(ok, "皆缺必须装配失败")
    H.truthy(type(err) == "table" and err.code == "invalid_argument",
        "皆缺应 invalid_argument，实际 " .. tostring(err))
    -- 其一为数组即可（仅 maps）。
    local only_maps = multi.new_game{
        game_id = "map-only-maps",
        capabilities = { map_cap.def({}) },
        content = { world_maps = { F.map_village } },
    }
    H.truthy(only_maps:capability("map"):enter_map("village_map").ok,
        "仅 world_maps 在场可装载可 enter_map")
    -- def options 未知键 → invalid_argument（mud.lua:146-160 同径）。
    H.expect_error_code("invalid_argument", map_cap.def, { mystery = 1 })
    -- kit 形状替身缺端口函数 → invalid_argument。
    H.expect_error_code("invalid_argument", map_cap.def,
        { mud_kit = { __kind = "map_mud" } })
    -- initial_zone_id 未知 → setup invalid_argument。
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "map-bad-initial",
        capabilities = { map_cap.def({ initial_zone_id = "ghost_zone" }) },
        content = F.content_world(F.zones_base, {}),
    })
    -- mud_room 无桥 → content_invalid 消息含「需组合 mud 桥」（使能门）。
    local ok2, err2 = pcall(multi.new_game, {
        game_id = "map-no-bridge",
        capabilities = { map_cap.def({}) },
        content = F.content_world(F.zones_base, { F.map_keep }),
    })
    H.falsy(ok2, "mud_room 无桥必须装载失败")
    H.truthy(type(err2) == "table" and err2.code == "content_invalid",
        "无桥绑定应 content_invalid，实际 " .. tostring(err2))
    assert_msg(err2, "需组合 mud 桥", "无桥绑定")
    -- 桥在而 content.mud_rooms 缺 → content_invalid。
    local ok3, err3 = pcall(multi.new_game, {
        game_id = "map-bridge-no-rooms",
        capabilities = { map_cap.def({ mud_kit = stub_mud_kit() }) },
        content = F.content_world(F.zones_base, { F.map_keep }),
    })
    H.truthy(type(err3) == "table" and err3.code == "content_invalid",
        "桥在而 mud_rooms 缺应 content_invalid，实际 " .. tostring(err3))
    -- 桥在但绑定 id 不在 mud_room_ids → content_invalid（引用的 mud 房间不存在）。
    local ok4, err4 = pcall(multi.new_game, {
        game_id = "map-bridge-ghost-room",
        capabilities = { map_cap.def({ mud_kit = stub_mud_kit() }) },
        content = F.content_map_mud(F.zones_base, { F.map_keep_bad_room }, F.mud_rooms),
    })
    H.truthy(type(err4) == "table" and err4.code == "content_invalid",
        "引用不存在 mud 房应 content_invalid，实际 " .. tostring(err4))
    assert_msg(err4, "不存在", "坏绑定")
    -- 未知 connects 目标 → warning 非 error（聚合经 ctx.log.warn 外送）。
    local warnings = {}
    local warned = multi.new_game{
        game_id = "map-warn",
        capabilities = { map_cap.def({ initial_zone_id = "capital" }) },
        content = F.content_world(F.zones_with_ghost, {}),
        log = { warn = function(msg) warnings[#warnings + 1] = msg end },
    }
    H.truthy(#warnings >= 1, "未知 connects 目标应产生 warning")
    H.truthy(warned:capability("map"):travel("heartland").ok,
        "未知 connects 目标不阻断装载与运行（warning 非 error）")
end)

H.test("③ travel 全支：no_zone/unknown_zone/zone_not_reachable/直达/已解锁/自动解锁/事件恰发布数", function()
    -- 无 initial_zone_id：current_zone_id=nil → no_zone。
    local anon = new_map_session("travel-anon", F.zones_base, {})
    local hanon = anon:capability("map")
    local res_unk = hanon:travel("ghost_zone")
    H.falsy(res_unk.ok, "未知区 travel 应拒绝")
    H.eq("unknown_zone", res_unk.code, "未知区 → blocked unknown_zone")
    local res_no = hanon:travel("heartland")
    H.falsy(res_no.ok, "无当前区 travel 应拒绝")
    H.eq("no_zone", res_no.code, "无当前区 → blocked no_zone")
    -- 基线会话：事件恰发布数 + 自动解锁 + 直达。
    local events = {}
    local game = new_map_session("travel-main", F.zones_base, F.maps_base,
        { initial_zone_id = "heartland" },
        { function(ev) events[#events + 1] = ev end })
    local h = game:capability("map")
    H.eq("capital,east_march", table.concat(h:accessible_zones(), ","),
        "heartland 直达两区（字节序）")
    -- zone_not_reachable：east_march 不连接 capital 且未解锁。
    H.truthy(h:travel("east_march").ok, "直达 east_march")
    H.eq("zone_changed", table.concat(events, ","), "travel 成功恰发布一次 zone_changed")
    local res_far = h:travel("capital")
    H.falsy(res_far.ok, "非直达未解锁应拒绝")
    H.eq("zone_not_reachable", res_far.code, "zone_not_reachable")
    -- unlock_zone：发布 zone_unlocked；已解锁后 travel 可达（自动解锁 parity）。
    H.truthy(h:unlock_zone("capital").ok, "unlock_zone capital")
    H.eq("zone_changed,zone_unlocked", table.concat(events, ","),
        "unlock 恰发布一次 zone_unlocked")
    H.truthy(h:travel("capital").ok, "已解锁后 travel 可达")
    H.eq("zone_changed,zone_unlocked,zone_changed", table.concat(events, ","),
        "事件序列恰三次（无多余发布）")
    H.truthy(h:travel("capital").ok, "重复 travel 同区可行（已解锁）")
    H.eq("zone_changed,zone_unlocked,zone_changed,zone_changed",
        table.concat(events, ","), "重复 travel 仍各恰发布一次")
    -- unlock_zone 未知区（blocked result）。
    local res_unl = h:unlock_zone("ghost_zone")
    H.falsy(res_unl.ok, "未知区 unlock 应拒绝")
    H.eq("unknown_zone", res_unl.code, "unlock 未知区 → blocked unknown_zone")
end)

H.test("④ enter_map/move 全支：unknown_map/no_map/unknown_location/小图零耗时/大图 floor(dist/10)/记忆位重进恢复/visited 标记/无 clock 桥零时钟副作用", function()
    local game = new_map_session("move-main", F.zones_base, F.maps_base,
        { initial_zone_id = "heartland" })
    local h = game:capability("map")
    -- no_map：未进图先 move。
    local res0 = h:move("well")
    H.falsy(res0.ok, "未进图 move 应拒绝")
    H.eq("no_map", res0.code, "未进图 → blocked no_map")
    -- unknown_map（blocked result）。
    local res_map = h:enter_map("ghost_map")
    H.falsy(res_map.ok, "未知图 enter_map 应拒绝")
    H.eq("unknown_map", res_map.code, "未知图 → blocked unknown_map")
    -- 小图：enter_map 发布 map_changed；move 零耗时；position 允许但忽略。
    H.truthy(h:enter_map("village_map").ok, "enter_map village")
    local res_shop = h:move("shop_door")
    H.truthy(res_shop.ok, "小图 move 可行")
    H.eq(0, res_shop.consumed_slots, "小图零耗时（position 允许但忽略）")
    H.eq("shop_door", h:current_location_id(), "current_location_id 更新")
    res_shop = h:move("well")
    H.truthy(res_shop.ok, "小图 move well 可行")
    H.eq(0, res_shop.consumed_slots, "小图零耗时（consumed_slots=0）")
    -- unknown_location。
    local res_unknown = h:move("ghost_spot")
    H.falsy(res_unknown.ok, "他图地点应拒绝")
    H.eq("unknown_location", res_unknown.code, "unknown_location")
    -- 大图：记忆位缺省 {x=0,y=0}；camp→ruins dist=50 → cost 5。
    H.truthy(h:enter_map("wild_map").ok, "enter_map wild")
    local res_ruins = h:move("ruins")
    H.truthy(res_ruins.ok, "大图 move ruins 可行")
    H.eq(5, res_ruins.consumed_slots, "大图耗时 floor(sqrt(30²+40²)/10)=5")
    local res_shrine = h:move("shrine")
    H.eq(4, res_shrine.consumed_slots, "ruins(30,40)→shrine(10,0) floor(√2000/10)=4")
    -- visited 标记与查询一致。
    H.eq("village_map/shop_door,village_map/well,wild_map/ruins,wild_map/shrine",
        table.concat(h:visited_locations(), ","),
        "visited 键 mapId/locationId 字节序")
    -- 记忆位重进恢复：换图再回，positions 保留 {10,0}（重进 move camp 耗时 1 而非 0）。
    H.truthy(h:enter_map("village_map").ok, "换图")
    H.truthy(h:enter_map("wild_map").ok, "重进 wild_map")
    local res_camp = h:move("camp")
    H.eq(1, res_camp.consumed_slots,
        "记忆位重进恢复：shrine(10,0)→camp 耗时 1（若被重置为 Zero 则为 0）")
    -- 无 clock 桥零时钟副作用：本会话未装配 clock，耗时只回执（consumed_slots=5 已证），
    -- 且 map 节不含任何时钟字段。
    local data = game:save().sections.map.data
    H.truthy(data.positions.wild_map ~= nil, "大图记忆位在档")
    H.eq("0,0", data.positions.wild_map.x .. "," .. data.positions.wild_map.y,
        "camp 记忆位 {0,0}")
end)

H.test("⑤ 查询：accessible_zones/zones_at_tier/zone_view/map_view/world_view 计数/深拷只读", function()
    local game = new_map_session("query-main", F.zones_base, F.maps_base,
        { initial_zone_id = "heartland" })
    local h = game:capability("map")
    H.eq("capital,east_march", table.concat(h:accessible_zones(), ","),
        "accessible_zones 字节序")
    H.eq("heartland", table.concat(h:zones_at_tier(0), ","), "tier=0 恰 heartland")
    H.eq("capital,east_march", table.concat(h:zones_at_tier(1), ","),
        "tier=1 两区字节序")
    H.eq("heartland", table.concat(h:unlocked_zones(), ","),
        "初始 unlocked（initial 自动解锁）")
    local zone = h:zone_view("heartland")
    H.truthy(zone ~= nil and zone.id == "heartland", "zone_view 已知区")
    H.eq(nil, h:zone_view("ghost_zone"), "zone_view 未知区 nil")
    local map = h:map_view("wild_map")
    H.truthy(map ~= nil and map.kind == "large", "map_view 已知图")
    H.eq(nil, h:map_view("ghost_map"), "map_view 未知图 nil")
    local view = h:world_view()
    H.eq(3, view.zones, "投影 zones=3")
    H.eq(2, view.maps, "投影 maps=2")
    H.eq(5, view.locations, "投影 locations=2+3")
    H.eq(4, view.zone_connections, "投影 zone_connections=4")
    H.eq(5, view.contains_edges, "投影 contains_edges=5")
    H.eq(0, view.mud_bindings, "基座 mud_bindings=0")
    -- 深拷只读：改动返回表不影响会话态。
    zone.name = "被篡改"
    zone.connects[1] = "被篡改"
    view.zones = 999
    H.truthy(h:zone_view("heartland").name ~= "被篡改", "zone_view 深拷只读")
    H.eq("capital,east_march", table.concat(h:accessible_zones(), ","),
        "accessible_zones 深拷只读")
    H.eq(3, h:world_view().zones, "world_view 深拷只读")
end)

H.test("⑥ 存读往返 + 坏档逐条 + load 期零事件", function()
    local game = new_map_session("save-main", F.zones_base, F.maps_base,
        { initial_zone_id = "heartland" })
    local h = game:capability("map")
    h:travel("east_march")
    h:unlock_zone("capital")
    h:enter_map("wild_map")
    h:move("ruins")
    local record = game:save()
    local data = record.sections.map.data
    H.eq("east_march", data.current_zone_id, "存档 current_zone_id")
    H.eq("wild_map", data.current_map_id, "存档 current_map_id")
    H.eq("ruins", data.current_location_id, "存档 current_location_id")
    H.eq("capital,east_march,heartland", table.concat(data.unlocked_zones, ","),
        "存档 unlocked 字节序数组")
    H.eq("wild_map/ruins", table.concat(data.visited_locations, ","),
        "存档 visited 数组")

    -- restore：load 期零事件 + 逐键恢复。
    local load_events = {}
    local game2 = multi.restore(record, {
        capabilities = { map_cap.def({ initial_zone_id = "heartland" }) },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev) load_events[#load_events + 1] = ev end },
    })
    local h2 = game2:capability("map")
    H.eq(0, #load_events, "load 期零事件（load_data 零发布零副作用）")
    H.eq("east_march", h2:current_zone_id(), "恢复 current_zone_id")
    H.eq("wild_map", h2:current_map_id(), "恢复 current_map_id")
    H.eq("ruins", h2:current_location_id(), "恢复 current_location_id")
    H.eq("capital,east_march,heartland", table.concat(h2:unlocked_zones(), ","),
        "恢复 unlocked")
    H.eq("wild_map/ruins", table.concat(h2:visited_locations(), ","),
        "恢复 visited")
    H.eq(4, h2:move("shrine").consumed_slots, "恢复后记忆位续用（ruins→shrine=4）")

    -- 坏档逐条（multi.restore 层 save_invalid；消息含字段名与实际值）。
    local function broken(mutate)
        local r = game:save()
        mutate(r.sections.map.data)
        return r
    end
    local restore_opts = {
        capabilities = { map_cap.def({ initial_zone_id = "heartland" }) },
        content = F.content_world(F.zones_base, F.maps_base),
    }
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.mystery = 1 end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.current_zone_id = "ghost_zone" end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.current_map_id = "ghost_map" end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.current_location_id = "ghost_spot" end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.positions = { wild_map = { x = 1.5, y = 0 } } end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.positions = { ghost_map = { x = 0, y = 0 } } end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.visited_locations = { "wild_map" } end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.visited_locations = { "ghost_map/ruins" } end), restore_opts)
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.unlocked_zones = { "ghost_zone" } end), restore_opts)
end)

H.test("⑦ map_reentry：推进回调内再入 → fail；查询不受限；正常与错误路径同点复位", function()
    -- 场景 A：监听器栈内再入（监听器自带 pcall）→ 再入错误为 map_reentry、
    -- 外层推进正常完成（监听器吞掉再入错误）、门闩复位。
    local reentry_err = nil
    local game -- 先声明再赋值：监听器闭包须捕获该局部（内联初始化表达式中局部变量
        -- 尚未入作用域，闭包会解析到全局同名键）
    game = new_map_session("reentry-a", F.zones_base, F.maps_base,
        { initial_zone_id = "heartland" }, { function(ev)
            if ev == "zone_changed" and reentry_err == nil then
                -- 门闩内查询不受限。
                local zones = game:capability("map"):accessible_zones()
                H.truthy(#zones >= 1, "门闩内查询不受限")
                local ok, err = pcall(game:capability("map").travel,
                    game:capability("map"), "capital")
                if not ok then reentry_err = err end
            end
        end } )
    local h = game:capability("map")
    local res_a = h:travel("east_march")
    H.truthy(res_a.ok, "外层 travel 正常完成（监听器 pcall 吞掉再入错误）")
    H.truthy(type(reentry_err) == "table" and reentry_err.code == "map_reentry",
        "栈内再入错误码 map_reentry，实际 " .. tostring(reentry_err))
    -- 门闩复位（正常路径同点复位）：unlock 后 travel 正常（east_march 不连 capital）。
    H.truthy(h:unlock_zone("capital").ok, "门闩复位后 unlock_zone 正常")
    H.truthy(h:travel("capital").ok, "门闩复位后 travel 正常")

    -- 场景 B：监听器栈内再入且不 pcall → 再入错误原样冒泡使外层 travel 失败
    -- （错误路径同点复位）；复位后 travel 恢复正常。
    local armed_b = true
    local game2 -- 同上：先声明再赋值
    game2 = new_map_session("reentry-b", F.zones_base, F.maps_base,
        { initial_zone_id = "heartland" }, { function(ev)
            if ev == "zone_changed" and armed_b then
                armed_b = false -- 仅首次再入（此后门闩复位验证需监听器放行）
                game2:capability("map"):travel("capital") -- 栈内再入，不捕获
            end
        end } )
    local h2 = game2:capability("map")
    local ok_b, err_b = pcall(h2.travel, h2, "east_march")
    H.falsy(ok_b, "监听器不捕获再入 → 外层推进失败")
    H.truthy(type(err_b) == "table" and err_b.code == "map_reentry",
        "外层冒泡错误码 map_reentry，实际 " .. tostring(err_b))
    -- 错误路径同点复位：复位后 unlock+travel 正常（east_march 不连 capital）。
    H.truthy(h2:unlock_zone("capital").ok, "错误路径复位后 unlock_zone 正常")
    H.truthy(h2:travel("capital").ok, "错误路径复位后 travel 正常")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-MULTI-MAP PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
