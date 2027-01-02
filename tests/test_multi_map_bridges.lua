-- tests/test_multi_map_bridges.lua -- map 两桥（map_clock/map_mud）组合验收（合同
-- .zcode/world-map-contract.md §9，world-map 批任务 C；2026-11-22 地图一致性批按
-- 新契约增强 ②——业务拒绝三能力零改动，旧 §A diverge 断言反转）。五组验收：
--   ① map_clock 桥（耗时>0 恰一次 advance / consumed_slots 回执 /
--      clock_changed 事件源=clock 能力——桥不代发）
--   ② map_mud 桥（绑定地点 move 委托 enter_room / blocked 透传 mud_blocked /
--      业务拒绝 map 层零改动零事件=一致性契约修订）
--   ③ 桥 kit 耗材守卫（双会话绑定拒绝、kit 未绑定 invalid_argument）与未知 kit
--      形状拒绝（含注册序 unknown_capability）
--   ④ map+map_mud+mud、map+map_clock+clock 组合端到端（存读往返重新 wire、恢复后
--      桥续用）+ require 白名单静态守卫（恰 require 集合断言）
--   ⑤ 静态守卫（十键 package.loaded 全 nil；桥源码零代发 clock_changed、零动态执行
--      通道；禁改文件 diff 为空归 .zcode/verify_world_trade.py 文件清单核验）
-- 装配约定：每会话每桥恰一只 wire() kit，同一 kit 同时传 map.def 与桥 def（kit 惰性
-- 解析跨深拷贝存活——分叉两只 kit 会使端口闭包解析到未绑定 kit）；restore 重新 wire。

local H = require("tests.helpers")
local util = require("kernel.util")
local F = require("tests.fixtures.multi_map")

------------------------------------------------------------------
-- 静态守卫工具（test_multi_clock.lua:50-106 同口径）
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
        "kernel.multi.map_clock", "kernel.multi.map_mud",
        "kernel.multi.clock", "kernel.multi.mud",
        "kernel.common.calendar",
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

local function count_events(events, name)
    local n = 0
    for _, ev in ipairs(events) do
        if ev == name then n = n + 1 end
    end
    return n
end

clear_cache()
local multi = require("kernel.multi.game")
local map_cap = require("kernel.multi.map")
local map_clock = require("kernel.multi.map_clock")
local map_mud = require("kernel.multi.map_mud")
local clock_cap = require("kernel.multi.clock")
local mud_cap = require("kernel.multi.mud")

H.test("① map_clock 桥：耗时>0 恰一次 advance；consumed_slots 回执；clock_changed 事件源=clock 能力", function()
    local kit = map_clock.wire()
    local clock_events = 0
    local game = multi.new_game{
        game_id = "mc-a",
        capabilities = {
            map_cap.def({ clock_kit = kit, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit }), -- 桥排末位（§5）
        },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev)
            if ev == "clock_changed" then clock_events = clock_events + 1 end
        end },
    }
    local h = game:capability("map")
    local clock = game:capability("clock")
    H.truthy(h:enter_map("wild_map").ok, "进入大图")
    local before = clock:snapshot().time_slot
    -- cost=0（小图 move）→ 不推进。
    H.truthy(h:enter_map("village_map").ok, "换小图")
    local res0 = h:move("well")
    H.eq(0, res0.consumed_slots, "小图耗时 0")
    H.eq(0, clock_events, "耗时 0 不调 advance（仅 >0 调入口）→ 零 clock_changed")
    -- cost=5 → 恰一次 advance_time_slots(5)，consumed_slots 回执=5。
    H.truthy(h:enter_map("wild_map").ok, "回大图（记忆位保留）")
    local res5 = h:move("ruins")
    H.eq(5, res5.consumed_slots, "consumed_slots 回执 = floor(√(30²+40²)/10) = 5")
    H.eq(1, clock_events, "恰发布一次 clock_changed（桥不代发，事件源=clock 入口）")
    H.truthy(clock:snapshot().time_slot ~= before, "clock 活时钟被推进")
    local res4 = h:move("shrine")
    H.eq(4, res4.consumed_slots, "ruins→shrine 耗时 4")
    H.eq(2, clock_events, "第二次推进恰再一次 clock_changed")
    -- payload 形状 {}（clock 合同 §3.2）+ map_location_changed 带 consumed_slots。
    local payloads = {}
    local kit_b = map_clock.wire()
    local game2 = multi.new_game{
        game_id = "mc-b",
        capabilities = {
            map_cap.def({ clock_kit = kit_b, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit_b }),
        },
        content = F.content_world(F.zones_base, F.maps_base),
    }
    H.truthy(game2:capability("map"):enter_map("wild_map").ok, "第二会话进入大图")
    local got_payload = nil
    game2:on_event(function(ev, payload)
        if ev == "map_location_changed" then got_payload = payload end
    end)
    game2:capability("map"):move("ruins")
    H.truthy(got_payload ~= nil, "map_location_changed 发布")
    H.eq(5, got_payload.consumed_slots, "map_location_changed 载荷 consumed_slots=5")
end)

H.test("② map_mud 桥：绑定地点 move 委托 enter_room；blocked 透传 mud_blocked；业务拒绝 map 层零改动（一致性契约）", function()
    -- 真实委托：map+mud+map_mud。
    local kit = map_mud.wire()
    local mud_events = {}
    local game = multi.new_game{
        game_id = "mm-a",
        capabilities = {
            map_cap.def({ mud_kit = kit, initial_zone_id = "heartland" }),
            mud_cap.def({ initial_room_id = "vault" }),
            map_mud.def({ kit = kit }),
        },
        content = F.content_map_mud(F.zones_base,
            { F.map_village, F.map_keep }, F.mud_rooms),
        listeners = { function(ev) mud_events[#mud_events + 1] = ev end },
    }
    local h = game:capability("map")
    local mud = game:capability("mud")
    mud:ensure_initial_room() -- mud 初始房为显式入口（mud.lua:371；会发布 room_changed）
    H.eq("vault", mud:current_room_id(), "mud 初始房 vault（未委托）")
    for i = 1, #mud_events do mud_events[i] = nil end -- 清 ensure 的事件，隔离委托计数
    H.truthy(h:enter_map("keep_map").ok, "进入堡楼图")
    local res = h:move("gate")
    H.truthy(res.ok, "绑定地点 move 成功")
    H.truthy(type(res.mud) == "table" and res.mud.success == true,
        "mud result 原样透传（res.mud.success）")
    H.eq("hall", mud:current_room_id(), "委托生效：mud 进入绑定房 hall")
    H.eq(1, count_events(mud_events, "room_changed"), "委托恰触发一次 mud room_changed")
    H.eq("gate", h:current_location_id(), "map 层 current_location_id 已提交")
    -- 一致性批增强：回执完整完成 + move 事件按提交序送达（room_changed 先于
    -- map_location_changed；map_location_changed 恒为该次 move 最后事件=提交完成
    -- 哨兵；map_changed 为前置 enter_map 事件）。
    H.truthy(type(h:move_receipt()) == "table"
        and h:move_receipt().committed == true and h:move_receipt().notified == true,
        "成功回执 committed=true/notified=true")
    H.eq("map_changed,room_changed,map_location_changed",
        table.concat(mud_events, ","),
        "move 事件序=提交序（room_changed→map_location_changed）")

    -- blocked/failed 透传 + 业务拒绝三能力零改动（2026-11-22 地图一致性批修订：
    -- 旧断言「map 层已提交不回滚（§A diverge）」按新一致性契约反转为「业务拒绝
    -- 不移动、不耗时、不新增 visited」；map 侧分支语义以 kit 形状替身定向——真实
    -- mud 房 enter_room 对已知房恒成功，见 dbg 结论）。
    local stub_kit = {
        __kind = "map_mud",
        mud_port = {
            enter_room = function(room_id)
                return { success = false, outcome = "blocked", code = "condition_not_met",
                    message = "房间入口条件未满足。", lines = { "房间入口条件未满足。" } }
            end,
            current_room_id = function() return nil end,
            snapshot = function() return {} end,
            restore = function() end,
        },
    }
    local rejected_events = {}
    local game2 = multi.new_game{
        game_id = "mm-b",
        capabilities = { map_cap.def({ mud_kit = stub_kit, initial_zone_id = "heartland" }) },
        content = F.content_map_mud(F.zones_base, { F.map_keep }, F.mud_rooms),
        listeners = { function(ev) rejected_events[#rejected_events + 1] = ev end },
    }
    local h2 = game2:capability("map")
    H.truthy(h2:enter_map("keep_map").ok, "替身会话进入堡楼图")
    local events_before_reject = #rejected_events -- enter_map 的 map_changed 已计数
    local res2 = h2:move("gate")
    H.falsy(res2.ok, "mud 拒绝 → 整体失败")
    H.eq("mud_blocked", res2.code, "整体 code=mud_blocked")
    H.truthy(type(res2.mud) == "table" and res2.mud.code == "condition_not_met",
        "mud=原 result 透传（code 保留）")
    H.eq(nil, h2:current_location_id(),
        "map 层零改动（业务拒绝不移动——一致性契约修订，旧 diverge 断言反转）")
    H.truthy(h2:visited_locations() and #h2:visited_locations() == 0,
        "visited 零新增（业务拒绝不标记）")
    H.eq(events_before_reject, #rejected_events,
        "拒绝路径零事件送达（缓冲丢弃；旧契约会送达 map_location_changed）")
    H.truthy(type(h2:move_receipt()) == "table"
        and h2:move_receipt().committed == false,
        "明确提交回执 committed=false（拒绝路径）")
end)

H.test("③ 桥 kit 耗材守卫：双会话绑定拒绝、kit 未绑定 invalid_argument、未知 kit 形状与注册序", function()
    -- 双会话绑定拒绝（kit 是一次会话装配的耗材）。
    local kit = map_clock.wire()
    multi.new_game{
        game_id = "kit-a",
        capabilities = { map_cap.def({ clock_kit = kit }), clock_cap.def({}),
            map_clock.def({ kit = kit }) },
        content = F.content_world(F.zones_base, {}),
    }
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "kit-b",
        capabilities = { map_cap.def({ clock_kit = kit }), clock_cap.def({}),
            map_clock.def({ kit = kit }) },
        content = F.content_world(F.zones_base, {}),
    })
    local kit_mud = map_mud.wire()
    multi.new_game{
        game_id = "kit-mud-a",
        capabilities = { map_cap.def({ mud_kit = kit_mud }), mud_cap.def({}),
            map_mud.def({ kit = kit_mud }) },
        content = F.content_map_mud(F.zones_base, {}, F.mud_rooms),
    }
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "kit-mud-b",
        capabilities = { map_cap.def({ mud_kit = kit_mud }), mud_cap.def({}),
            map_mud.def({ kit = kit_mud }) },
        content = F.content_map_mud(F.zones_base, {}, F.mud_rooms),
    })
    -- kit 未绑定（惰性解析兜底）：wire 后不经 def 装配直调端口 → invalid_argument。
    local loose = map_clock.wire()
    H.expect_error_code("invalid_argument", loose.clock_port.advance, 1, 0)
    local loose_mud = map_mud.wire()
    H.expect_error_code("invalid_argument", loose_mud.mud_port.enter_room, "hall")
    H.expect_error_code("invalid_argument", loose_mud.mud_port.current_room_id)
    -- 未知 kit 形状拒绝（map.def 侧 + 桥 def 侧）。
    H.expect_error_code("invalid_argument", map_cap.def, { clock_kit = { nope = 1 } })
    H.expect_error_code("invalid_argument", map_cap.def, { mud_kit = "not-a-kit" })
    H.expect_error_code("invalid_argument", map_clock.def, { kit = { __kind = "map_clock" } })
    H.expect_error_code("invalid_argument", map_clock.def, {})
    H.expect_error_code("invalid_argument", map_mud.def, { kit = {} })
    H.expect_error_code("invalid_argument", map_clock.def, { kit = map_clock.wire(), x = 1 })
    -- 注册序：桥 requires 引用其后——桥先注册 → unknown_capability（capability.lua:93-96）。
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "bridge-first",
        capabilities = { map_clock.def({ kit = map_clock.wire() }) },
        content = F.content_world(F.zones_base, {}),
    })
end)

H.test("④ 组合端到端：map+map_clock+clock 与 map+map_mud+mud 存读往返（restore 重新 wire）+ require 白名单静态守卫", function()
    -- map+map_clock+clock：推进 → 存档 → restore（重新 wire）→ 状态与桥续用。
    local kit = map_clock.wire()
    local game = multi.new_game{
        game_id = "combo-clock",
        capabilities = {
            map_cap.def({ clock_kit = kit, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit }),
        },
        content = F.content_world(F.zones_base, F.maps_base),
    }
    local h = game:capability("map")
    h:enter_map("wild_map")
    H.truthy(h:move("ruins").ok, "组合推进 ruins（clock 同步推进）")
    local record = game:save()
    H.truthy(record.sections.map_clock ~= nil, "map_clock 节在档")
    H.eq(0, #(function() local n = {} for _ in pairs(record.sections.map_clock.data) do n[#n+1] = n end return n end)(),
        "map_clock 节数据恒空（桥无状态）")
    local kit2 = map_clock.wire() -- restore 重新 wire（kit 耗材）
    local load_events = 0
    local game2 = multi.restore(record, {
        capabilities = {
            map_cap.def({ clock_kit = kit2, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit2 }),
        },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function() load_events = load_events + 1 end },
    })
    H.eq(0, load_events, "restore 期零事件")
    local h2 = game2:capability("map")
    H.eq(4, h2:move("shrine").consumed_slots, "恢复后桥续用：ruins→shrine 耗时 4 并推进")
    H.truthy(game2:capability("clock"):snapshot().time_slot ~= nil, "clock 节恢复在场")

    -- map+map_mud+mud：委托 → 存档 → restore（重新 wire）→ 双侧状态恢复 + 桥续用。
    local kit3 = map_mud.wire()
    local game3 = multi.new_game{
        game_id = "combo-mud",
        capabilities = {
            map_cap.def({ mud_kit = kit3, initial_zone_id = "heartland" }),
            mud_cap.def({ initial_room_id = "vault" }),
            map_mud.def({ kit = kit3 }),
        },
        content = F.content_map_mud(F.zones_base,
            { F.map_village, F.map_keep }, F.mud_rooms),
    }
    local h3 = game3:capability("map")
    H.truthy(h3:enter_map("keep_map").ok, "进入堡楼图")
    H.truthy(h3:move("gate").ok, "委托进 hall")
    local record3 = game3:save()
    H.truthy(record3.sections.map_mud ~= nil, "map_mud 节在档")
    local kit4 = map_mud.wire()
    local load_events3 = 0
    local game4 = multi.restore(record3, {
        capabilities = {
            map_cap.def({ mud_kit = kit4, initial_zone_id = "heartland" }),
            mud_cap.def({ initial_room_id = "vault" }),
            map_mud.def({ kit = kit4 }),
        },
        content = F.content_map_mud(F.zones_base,
            { F.map_village, F.map_keep }, F.mud_rooms),
        listeners = { function() load_events3 = load_events3 + 1 end },
    })
    H.eq(0, load_events3, "restore 期零事件（mud 侧）")
    H.eq("hall", game4:capability("mud"):current_room_id(), "mud 房间态恢复")
    H.eq("keep_map", game4:capability("map"):current_map_id(), "map 态恢复")
    H.truthy(game4:capability("map"):move("yard").ok, "恢复后桥续用（非绑定地点）")

    -- require 白名单静态守卫（恰 require 集合断言；world-map 合同 §4.3）。
    scan_requires(read_source("kernel/multi/map_clock.lua"),
        { "kernel.util", "kernel.multi.session_state", "kernel.common.calendar" },
        "map_clock.lua")
    scan_requires(read_source("kernel/multi/map_mud.lua"),
        { "kernel.util", "kernel.multi.session_state" }, "map_mud.lua")
end)

H.test("⑤ 静态守卫：十键 package.loaded 全 nil；桥源码零代发 clock_changed、零动态执行通道", function()
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        H.falsy(package.loaded[name] ~= nil,
            "加载 map/两桥/game/clock/mud 后被禁 legacy 模块 " .. name .. " 不得出现")
    end
    -- 桥零代发：桥源码不得出现 session_state.publish（clock_changed 由 clock 能力
    -- 入口发布，房间变更由 mud 能力发布；§6 不代发不镜像）。
    for _, rel in ipairs({ "kernel/multi/map_clock.lua", "kernel/multi/map_mud.lua" }) do
        local src = read_source(rel)
        H.falsy(src:find("session_state%.publish", 1, false) ~= nil,
            rel .. " 不得含 session_state.publish（桥不代发事件）")
        for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute" }) do
            H.falsy(src:find(banned, 1, true) ~= nil,
                rel .. " 含动态执行/IO 通道 " .. banned)
        end
    end
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-MULTI-MAP-BRIDGES PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
