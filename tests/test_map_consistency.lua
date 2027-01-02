-- tests/test_map_consistency.lua -- map move 跨能力一致性契约专项（2026-11-22 地图
-- 一致性批；修订 world-map 合同 §4.3/§A，机制=map.lua「move 一致性契约」三段式）。
-- 十组验收（ask 覆盖清单：地图-only、两桥/三者组合、业务 blocked、首中通知异常、
-- 回调重入、跨会话、存读继续、静态守卫）：
--   ① map-only：成功回执完整；业务拒绝零改动零事件；kit 增补面（snapshot/restore）
--      形状拒绝
--   ② map+clock+map_clock（两桥之一）：成功恰一次推进+事件提交序；业务拒绝零耗时
--   ③ map+mud+map_mud（两桥之二）：真实委托成功事件序；真实业务拒绝（story busy
--      经 mud:enter_room 冻结面前置门）三能力零改动
--   ④ 三能力组合（map+mud+clock+两桥）：一次 move 三态一致+事件提交序；提交段内部
--      错误（缺陷 kit 注入）按提交前快照回滚（可恢复状态：map 零改动、mud 节还原、
--      原始错误原样冒泡、回执 committed=false、门闩复位可继续）
--   ⑤ 首中通知异常（三变体）：异常原值冒泡不伪报业务失败；已提交三能力状态一致；
--      回执 committed=true/notified=false；首个通知回调可见完整提交态；中止后续通知
--   ⑥ 通知异常后重试不重复耗时：记忆位已提交 → 重试同地点 cost=0、clock 零推进、
--      visited 不重复
--   ⑦ 回调重入：通知段栈内 move 再入 → map_reentry 原样冒泡为通知异常（首次 move
--      已提交、门闩复位）；pcall 吞掉则外层完整完成
--   ⑧ 跨会话隔离：A 通知异常回执（在途形态）不影响 B 正常 move；回执按会话弱键独立；
--      各会话 clock 独立推进
--   ⑨ 存读继续：成功存读三态一致续用；通知异常后存读=已提交状态一致、恢复新会话
--      回执 nil（回执不持久化，已提交节状态即持久事实）、重试零耗时
--   ⑩ 静态守卫：恰 require 白名单（三文件）；桥零代发/零动态执行通道；十键 nil；
--      桥 snapshot/restore 真实节往返（接线生效证明）；未绑定 kit 惰性解析兜底
-- 装配约定：每会话每桥恰一只 wire() kit（kit 惰性解析跨深拷贝存活）；restore 重新
-- wire（test_multi_map_bridges 同款）。收尾协议同 test_multi_map.lua。

local H = require("tests.helpers")
local util = require("kernel.util")
local F = require("tests.fixtures.multi_map")

------------------------------------------------------------------
-- 静态守卫与断言工具（test_multi_map.lua:30-78 同口径）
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
        "kernel.multi.story", "kernel.multi.mud_story",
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

local function clear_events(events)
    for i = 1, #events do events[i] = nil end
end

-- 三能力组合专用大图：camp(0,0)→gate(30,40) dist=50 → cost 5，且 gate 绑定 mud 房
-- hall——一次 move 同时触达 mud/map/clock 三能力提交。
local map_wild_keep = {
    id = "wild_keep", kind = "large", name = "荒野堡楼", description = "广袤荒野中的堡楼。",
    locations = {
        { id = "camp", name = "营地", position = { x = 0, y = 0 } },
        { id = "gate", name = "堡门", position = { x = 30, y = 40 }, mud_room = "hall" },
        { id = "shrine", name = "神龛", position = { x = 10, y = 0 } },
    },
}

local function content_trio(maps)
    return { world_zones = F.zones_base, world_maps = maps or { map_wild_keep },
        mud_rooms = F.mud_rooms }
end

clear_cache()
local multi = require("kernel.multi.game")
local map_cap = require("kernel.multi.map")
local map_clock = require("kernel.multi.map_clock")
local map_mud = require("kernel.multi.map_mud")
local clock_cap = require("kernel.multi.clock")
local mud_cap = require("kernel.multi.mud")
local story_cap = require("kernel.multi.story")
local mud_story = require("kernel.multi.mud_story")

H.test("① map-only 一致性：未运行回执 nil；成功回执完整；业务拒绝零改动零事件；kit 增补面形状拒绝", function()
    local events = {}
    local game = multi.new_game{
        game_id = "map-cons-a",
        capabilities = { map_cap.def({ initial_zone_id = "heartland" }) },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev) events[#events + 1] = ev end },
    }
    local h = game:capability("map")
    H.eq(nil, h:move_receipt(), "未运行 move 前回执为 nil")
    H.truthy(h:enter_map("wild_map").ok, "进入大图")
    local res = h:move("ruins")
    H.truthy(res.ok, "map-only move 成功")
    H.eq(5, res.consumed_slots, "耗时只回执（无 clock 桥零推进）")
    H.eq("ruins", h:current_location_id(), "current_location_id 提交")
    H.eq("wild_map/ruins", table.concat(h:visited_locations(), ","), "visited 恰一")
    H.truthy(type(h:move_receipt()) == "table"
        and h:move_receipt().committed == true and h:move_receipt().notified == true,
        "成功回执 committed=true/notified=true")
    H.eq("map_changed,map_location_changed", table.concat(events, ","),
        "事件恰两次且形状不变（单能力语义保持）")
    -- 业务拒绝（unknown_location）：零改动、零事件、回执 committed=false。
    local events_before = #events
    local res_bad = h:move("ghost_spot")
    H.falsy(res_bad.ok, "unknown_location 拒绝")
    H.eq("unknown_location", res_bad.code, "拒绝 code 保留")
    H.eq("ruins", h:current_location_id(), "拒绝零改动：位置不变")
    H.eq(events_before, #events, "拒绝零事件")
    H.eq(1, #h:visited_locations(), "拒绝不新增 visited")
    H.truthy(type(h:move_receipt()) == "table" and h:move_receipt().committed == false,
        "拒绝回执 committed=false")
    -- kit 形状增补面（一致性批新冻结）：缺 snapshot/restore → invalid_argument。
    H.expect_error_code("invalid_argument", map_cap.def, { mud_kit = {
        __kind = "map_mud",
        mud_port = { enter_room = function() end, current_room_id = function() end },
    } })
    H.expect_error_code("invalid_argument", map_cap.def, { clock_kit = {
        __kind = "map_clock", clock_port = { advance = function() end },
    } })
end)

H.test("② map+clock 桥：成功恰一次推进+事件提交序+回执完整；业务拒绝零耗时零事件", function()
    local kit = map_clock.wire()
    local events = {}
    local game = multi.new_game{
        game_id = "map-cons-b",
        capabilities = {
            map_cap.def({ clock_kit = kit, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit }),
        },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev) events[#events + 1] = ev end },
    }
    local h = game:capability("map")
    local clock = game:capability("clock")
    H.truthy(h:enter_map("wild_map").ok, "进入大图")
    local abs_before = clock:absolute_slots(clock:snapshot())
    local res = h:move("ruins")
    H.truthy(res.ok, "组合 move 成功")
    H.eq(5, res.consumed_slots, "consumed_slots=5")
    H.eq(5, clock:absolute_slots(clock:snapshot()) - abs_before, "clock 恰推进 5（一次）")
    H.eq("map_changed,clock_changed,map_location_changed", table.concat(events, ","),
        "事件序=提交序（clock_changed→map_location_changed；单桥相对次序与旧一致）")
    H.truthy(h:move_receipt().committed == true and h:move_receipt().notified == true,
        "成功回执完整")
    -- 业务拒绝（unknown_location）：零耗时（clock 零推进）、零事件、回执 false。
    local abs_saved = clock:absolute_slots(clock:snapshot())
    local events_before = #events
    local res_bad = h:move("ghost_spot")
    H.falsy(res_bad.ok, "unknown_location 拒绝")
    H.eq(abs_saved, clock:absolute_slots(clock:snapshot()),
        "业务拒绝零耗时（clock 零推进）")
    H.eq(events_before, #events, "业务拒绝零事件")
    H.truthy(h:move_receipt().committed == false, "拒绝回执 committed=false")
end)

H.test("③ map+mud 桥：真实委托成功（事件提交序+回执完整）；真实业务拒绝（story busy 经 mud 冻结面前置门）三能力零改动", function()
    -- 真实委托成功：mud 房间态与 map 态一致提交。
    local kit = map_mud.wire()
    local events = {}
    local game = multi.new_game{
        game_id = "map-cons-c",
        capabilities = {
            map_cap.def({ mud_kit = kit, initial_zone_id = "heartland" }),
            mud_cap.def({ initial_room_id = "vault" }),
            map_mud.def({ kit = kit }),
        },
        content = F.content_map_mud(F.zones_base, { F.map_keep }, F.mud_rooms),
        listeners = { function(ev) events[#events + 1] = ev end },
    }
    local h = game:capability("map")
    local mud = game:capability("mud")
    mud:ensure_initial_room()
    clear_events(events)
    H.truthy(h:enter_map("keep_map").ok, "进入堡楼图")
    local res = h:move("gate")
    H.truthy(res.ok, "真实委托 move 成功")
    H.eq("hall", mud:current_room_id(), "mud 进入绑定房（提交一致）")
    H.eq("gate", h:current_location_id(), "map 提交")
    H.eq("map_changed,room_changed,map_location_changed", table.concat(events, ","),
        "事件序=提交序（room_changed→map_location_changed）")
    H.truthy(h:move_receipt().committed == true and h:move_receipt().notified == true,
        "成功回执完整")

    -- 真实业务拒绝：story 段挂起（busy）→ mud:enter_room 冻结面前置门 blocked
    -- story_busy（mud_machine.lua enter_room_public story_busy_gate）→ 整体
    -- mud_blocked 且 map/mud 零改动、零事件、不新增 visited、回执 committed=false。
    local kit_story = mud_story.wire()
    local kit_mud2 = map_mud.wire()
    local events2 = {}
    local game2 = multi.new_game{
        game_id = "map-cons-c2",
        capabilities = {
            story_cap.def({}),
            mud_cap.def({ story_kit = kit_story, initial_room_id = "vault" }),
            map_cap.def({ mud_kit = kit_mud2, initial_zone_id = "heartland" }),
            map_mud.def({ kit = kit_mud2 }),
            mud_story.def({ kit = kit_story }),
        },
        content = {
            world_zones = F.zones_base,
            world_maps = { F.map_keep },
            mud_rooms = F.mud_rooms,
            story_segments = { version = 1, segments = {
                { name = "busy_seg", steps = { { kind = "dialogue",
                    speaker = "旁白", text = "剧情进行中。" } } } } },
        },
        listeners = { function(ev) events2[#events2 + 1] = ev end },
    }
    local h2 = game2:capability("map")
    local mud2 = game2:capability("mud")
    local story2 = game2:capability("story")
    mud2:ensure_initial_room()
    H.truthy(story2:start("busy_seg").status == "prompt", "剧情挂起（busy）")
    H.truthy(h2:enter_map("keep_map").ok,
        "story busy 不拦 enter_map（map 零 story 依赖）")
    local events_before2 = #events2
    local res2 = h2:move("gate")
    H.falsy(res2.ok, "真实 mud 业务门拒绝 → 整体失败")
    H.eq("mud_blocked", res2.code, "整体 code=mud_blocked")
    H.truthy(type(res2.mud) == "table" and res2.mud.code == "story_busy",
        "mud 原结果透传（真实 story_busy 门，非替身）")
    H.eq(nil, h2:current_location_id(), "map 层零改动（业务拒绝不移动）")
    H.eq("vault", mud2:current_room_id(), "mud 房间零改动")
    H.eq(0, #h2:visited_locations(), "不新增 visited")
    H.eq(events_before2, #events2, "拒绝路径零事件送达")
    H.truthy(type(h2:move_receipt()) == "table" and h2:move_receipt().committed == false,
        "拒绝回执 committed=false")
end)

H.test("④ 三能力组合：一次 move 三态一致+事件提交序；提交段内部错误按快照回滚（可恢复状态）+门闩复位可继续", function()
    -- 成功：camp→gate cost=5 且 gate 绑定 hall——mud/map/clock 三态一次一致提交。
    local kit_clock = map_clock.wire()
    local kit_mud = map_mud.wire()
    local events = {}
    local game = multi.new_game{
        game_id = "map-cons-d",
        capabilities = {
            map_cap.def({
                clock_kit = kit_clock, mud_kit = kit_mud,
                initial_zone_id = "heartland",
            }),
            clock_cap.def({}),
            mud_cap.def({ initial_room_id = "vault" }),
            map_clock.def({ kit = kit_clock }),
            map_mud.def({ kit = kit_mud }),
        },
        content = content_trio(),
        listeners = { function(ev) events[#events + 1] = ev end },
    }
    local h = game:capability("map")
    local clock = game:capability("clock")
    local mud = game:capability("mud")
    mud:ensure_initial_room()
    H.truthy(h:enter_map("wild_keep").ok, "进入大图绑定图")
    clear_events(events)
    local abs_before = clock:absolute_slots(clock:snapshot())
    local res = h:move("gate")
    H.truthy(res.ok, "三能力组合 move 成功")
    H.eq(5, res.consumed_slots, "耗时 5 回执")
    H.eq("hall", mud:current_room_id(), "mud 提交（三态一致）")
    H.eq("gate", h:current_location_id(), "map 提交（三态一致）")
    H.eq(5, clock:absolute_slots(clock:snapshot()) - abs_before, "clock 提交 5（三态一致）")
    H.eq("room_changed,clock_changed,map_location_changed", table.concat(events, ","),
        "三事件提交序（map_location_changed 恒最后=提交完成哨兵）")
    H.truthy(type(res.mud) == "table" and res.mud.success == true, "mud result 透传")
    H.truthy(h:move_receipt().committed == true and h:move_receipt().notified == true,
        "成功回执完整")

    -- 提交段内部错误（伪造 clock kit：advance 抛错；mud/map 已提交、clock 未提交）
    -- → 按提交前快照回滚已触达节：map 零改动、mud 房间还原 vault（真实桥 restore
    -- 接线生效）、原始错误原样冒泡、回执 committed=false；门闩复位后会话可继续。
    local clock_restore_calls = 0
    local broken_clock_kit = {
        __kind = "map_clock",
        clock_port = {
            advance = function()
                error({ code = "clock_defect", message = "提交段缺陷注入。" })
            end,
            snapshot = function() return {} end,
            restore = function() clock_restore_calls = clock_restore_calls + 1 end,
        },
    }
    local kit_mud2 = map_mud.wire()
    local game2 = multi.new_game{
        game_id = "map-cons-d2",
        capabilities = {
            map_cap.def({
                clock_kit = broken_clock_kit, mud_kit = kit_mud2,
                initial_zone_id = "heartland",
            }),
            clock_cap.def({}),
            mud_cap.def({ initial_room_id = "vault" }),
            map_mud.def({ kit = kit_mud2 }),
        },
        content = content_trio({ map_wild_keep, F.map_village }),
    }
    local h2 = game2:capability("map")
    local mud2 = game2:capability("mud")
    mud2:ensure_initial_room()
    H.truthy(h2:enter_map("wild_keep").ok, "缺陷注入会话进入大图")
    local ok, err = pcall(h2.move, h2, "gate")
    H.falsy(ok, "提交段内部错误 → move 抛错（不伪报业务失败）")
    H.truthy(type(err) == "table" and err.code == "clock_defect", "原始错误原样冒泡")
    H.eq(nil, h2:current_location_id(), "回滚：map 层零改动（可恢复状态）")
    H.eq(0, #h2:visited_locations(), "回滚：visited 零新增")
    H.eq("vault", mud2:current_room_id(), "回滚：mud 房间还原（真实桥 restore 生效）")
    H.truthy(clock_restore_calls >= 1, "clock 桥 restore 被调用（回滚接线执行）")
    H.truthy(type(h2:move_receipt()) == "table" and h2:move_receipt().committed == false,
        "内部错误回执 committed=false")
    -- 回滚后状态干净、门闩复位：小图未绑定地点（零耗时零委托，不触缺陷 kit）可继续。
    H.truthy(h2:enter_map("village_map").ok, "回滚后换小图")
    local res_ok = h2:move("well")
    H.truthy(res_ok.ok, "回滚后会话可继续（门闩复位、状态干净）")
    H.eq(0, res_ok.consumed_slots, "小图零耗时（不触缺陷 kit）")
    H.truthy(h2:move_receipt().committed == true and h2:move_receipt().notified == true,
        "续跑回执完整")
end)

H.test("⑤ 首中通知异常（三变体）：原值冒泡不伪报；已提交三能力状态一致；首个通知回调可见完整提交态；中止后续通知", function()
    -- 变体 A（map+clock）：首个通知 clock_changed 抛表哨兵。
    local SENTINEL = { tag = "cons-boom" }
    local kit = map_clock.wire()
    local delivered = {}
    local thrown_a = false
    local game -- 先声明再赋值：监听器闭包捕获该局部（test_multi_map.lua:392 同径）
    game = multi.new_game{
        game_id = "map-cons-e",
        capabilities = {
            map_cap.def({ clock_kit = kit, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit }),
        },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev)
            delivered[#delivered + 1] = ev
            if ev == "clock_changed" and not thrown_a then
                thrown_a = true
                local h0 = game:capability("map")
                H.truthy(type(h0:move_receipt()) == "table"
                    and h0:move_receipt().committed == true
                    and h0:move_receipt().notified == false,
                    "首个通知回调查询回执：committed=true/notified=false（提交/通知段边界）")
                H.eq("ruins", h0:current_location_id(),
                    "首个通知回调可见 map 已提交（完整提交态）")
                error(SENTINEL) -- 表哨兵原值（不转译不包装）
            end
        end },
    }
    local h = game:capability("map")
    local clock = game:capability("clock")
    H.truthy(h:enter_map("wild_map").ok, "变体 A 进入大图")
    local abs_before = clock:absolute_slots(clock:snapshot())
    clear_events(delivered)
    local ok, err = pcall(h.move, h, "ruins")
    H.falsy(ok, "通知异常 → move 抛错")
    H.truthy(rawequal(err, SENTINEL), "表哨兵原值冒泡（不伪报业务失败/不转译）")
    H.eq(5, clock:absolute_slots(clock:snapshot()) - abs_before,
        "clock 已提交（通知异常不回滚提交态）")
    H.eq("ruins", h:current_location_id(), "map 已提交")
    H.truthy(h:move_receipt().committed == true and h:move_receipt().notified == false,
        "回执 committed=true/notified=false")
    H.truthy(#delivered == 1 and delivered[1] == "clock_changed",
        "首个异常中止通知流：map_location_changed 未送达")

    -- 变体 B（map+mud）：首个通知 room_changed 抛字符串哨兵（armed 于 move 前置位
    -- ——ensure_initial_room 自身的 room_changed 不误触）。
    local kit_mud = map_mud.wire()
    local delivered2 = {}
    local armed_b = false
    local thrown_b = false
    local game2
    game2 = multi.new_game{
        game_id = "map-cons-e2",
        capabilities = {
            map_cap.def({ mud_kit = kit_mud, initial_zone_id = "heartland" }),
            mud_cap.def({ initial_room_id = "vault" }),
            map_mud.def({ kit = kit_mud }),
        },
        content = F.content_map_mud(F.zones_base, { F.map_keep }, F.mud_rooms),
        listeners = { function(ev)
            delivered2[#delivered2 + 1] = ev
            if ev == "room_changed" and armed_b and not thrown_b then
                thrown_b = true
                error("boom-room", 0) -- 字符串哨兵原值（level 0 恒等，不带位置前缀）
            end
        end },
    }
    local h2 = game2:capability("map")
    local mud2 = game2:capability("mud")
    mud2:ensure_initial_room()
    H.truthy(h2:enter_map("keep_map").ok, "变体 B 进入堡楼图")
    armed_b = true
    clear_events(delivered2)
    local ok2, err2 = pcall(h2.move, h2, "gate")
    H.falsy(ok2, "变体 B 通知异常 → move 抛错")
    H.eq("boom-room", err2, "字符串哨兵原值冒泡")
    H.eq("hall", mud2:current_room_id(), "mud 已提交")
    H.eq("gate", h2:current_location_id(), "map 已提交")
    H.truthy(h2:move_receipt().committed == true and h2:move_receipt().notified == false,
        "回执 committed=true/notified=false")
    H.truthy(#delivered2 == 1 and delivered2[1] == "room_changed",
        "map_location_changed 未送达（中止）")

    -- 变体 C（三能力组合）：首个通知 room_changed 抛出 → 三态全部已提交且一致，
    -- clock_changed/map_location_changed 均未送达。
    local kit_clock3 = map_clock.wire()
    local kit_mud3 = map_mud.wire()
    local delivered3 = {}
    local armed_c = false
    local thrown_c = false
    local game3
    game3 = multi.new_game{
        game_id = "map-cons-e3",
        capabilities = {
            map_cap.def({
                clock_kit = kit_clock3, mud_kit = kit_mud3,
                initial_zone_id = "heartland",
            }),
            clock_cap.def({}),
            mud_cap.def({ initial_room_id = "vault" }),
            map_clock.def({ kit = kit_clock3 }),
            map_mud.def({ kit = kit_mud3 }),
        },
        content = content_trio(),
        listeners = { function(ev)
            delivered3[#delivered3 + 1] = ev
            if ev == "room_changed" and armed_c and not thrown_c then
                thrown_c = true
                error({ tag = "trio-boom" })
            end
        end },
    }
    local h3 = game3:capability("map")
    local clock3 = game3:capability("clock")
    local mud3 = game3:capability("mud")
    mud3:ensure_initial_room()
    H.truthy(h3:enter_map("wild_keep").ok, "变体 C 进入大图绑定图")
    local abs_before3 = clock3:absolute_slots(clock3:snapshot())
    armed_c = true
    clear_events(delivered3)
    local ok3, err3 = pcall(h3.move, h3, "gate")
    H.falsy(ok3, "变体 C 通知异常 → move 抛错")
    H.truthy(type(err3) == "table" and err3.tag == "trio-boom", "哨兵原值冒泡")
    H.eq("hall", mud3:current_room_id(), "mud 已提交（三态一致）")
    H.eq("gate", h3:current_location_id(), "map 已提交（三态一致）")
    H.eq(5, clock3:absolute_slots(clock3:snapshot()) - abs_before3,
        "clock 已提交（三态一致）")
    H.truthy(h3:move_receipt().committed == true and h3:move_receipt().notified == false,
        "回执 committed=true/notified=false")
    H.truthy(#delivered3 == 1 and delivered3[1] == "room_changed",
        "clock_changed/map_location_changed 均未送达（中止）")
end)

H.test("⑥ 通知异常后重试不重复耗时：记忆位已提交 → 重试同地点 cost=0、clock 零推进、visited 不重复", function()
    local kit = map_clock.wire()
    local thrown = false
    local game
    game = multi.new_game{
        game_id = "map-cons-f",
        capabilities = {
            map_cap.def({ clock_kit = kit, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit }),
        },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev)
            if ev == "clock_changed" and not thrown then
                thrown = true
                error("retry-boom", 0)
            end
        end },
    }
    local h = game:capability("map")
    local clock = game:capability("clock")
    H.truthy(h:enter_map("wild_map").ok, "进入大图")
    local abs_before = clock:absolute_slots(clock:snapshot())
    local ok, err = pcall(h.move, h, "ruins")
    H.falsy(ok, "首次 move 通知异常（已提交）")
    H.eq("retry-boom", err, "哨兵原值")
    local abs_after_first = clock:absolute_slots(clock:snapshot())
    H.eq(5, abs_after_first - abs_before, "首次提交恰推进 5")
    -- 重试（监听器已解除武装）：经已提交记忆位重算 cost=0 → clock 零推进。
    local res = h:move("ruins")
    H.truthy(res.ok, "重试成功")
    H.eq(0, res.consumed_slots, "重试 cost=0（记忆位已提交重算）")
    H.eq(abs_after_first, clock:absolute_slots(clock:snapshot()),
        "重试零推进（不重复耗时）")
    H.eq(1, #h:visited_locations(), "visited 不重复")
    H.eq("ruins", h:current_location_id(), "位置一致")
    H.truthy(h:move_receipt().committed == true and h:move_receipt().notified == true,
        "重试回执完整")
end)

H.test("⑦ 回调重入：通知段栈内 move 再入 → map_reentry 原样冒泡为通知异常（首次 move 已提交、门闩复位）；pcall 吞掉则外层完整完成", function()
    -- 变体 A：监听器不捕获再入 → map_reentry 成为通知异常原样冒泡。
    local armed_a = false
    local game
    game = multi.new_game{
        game_id = "map-cons-g",
        capabilities = { map_cap.def({ initial_zone_id = "heartland" }) },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev)
            if ev == "map_location_changed" and not armed_a then
                armed_a = true
                game:capability("map"):move("shrine") -- 通知栈内再入，不捕获
            end
        end },
    }
    local h = game:capability("map")
    H.truthy(h:enter_map("wild_map").ok, "变体 A 进入大图")
    local ok, err = pcall(h.move, h, "ruins")
    H.falsy(ok, "通知栈内再入 → 外层 move 抛错")
    H.truthy(type(err) == "table" and err.code == "map_reentry",
        "错误码 map_reentry（再入自身门闩，非伪报业务失败）")
    H.eq("ruins", h:current_location_id(), "首次 move 已提交")
    H.truthy(h:move_receipt().committed == true and h:move_receipt().notified == false,
        "回执 committed=true/notified=false")
    H.truthy(h:move("shrine").ok, "门闩复位后 move 正常（错误路径复位）")

    -- 变体 B：监听器 pcall 捕获再入 → 外层 move 完整完成（notified=true），再入
    -- 不产生任何状态（内层 advance_call 在门闩检查即失败）。
    local armed_b = false
    local game2
    game2 = multi.new_game{
        game_id = "map-cons-g2",
        capabilities = { map_cap.def({ initial_zone_id = "heartland" }) },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev)
            if ev == "map_location_changed" and not armed_b then
                armed_b = true
                local ok_inner = pcall(game2:capability("map").move,
                    game2:capability("map"), "shrine")
                H.falsy(ok_inner, "栈内再入确被拒（map_reentry）")
                H.eq("ruins", game2:capability("map"):current_location_id(),
                    "再入零状态改动（内层在门闩检查即失败）")
            end
        end },
    }
    local h2 = game2:capability("map")
    H.truthy(h2:enter_map("wild_map").ok, "变体 B 进入大图")
    local res = h2:move("ruins")
    H.truthy(res.ok, "外层 move 完整完成（监听器吞掉再入错误）")
    H.truthy(h2:move_receipt().committed == true and h2:move_receipt().notified == true,
        "外层回执完整（内层失败不清外层回执）")
    H.truthy(h2:move("shrine").ok, "变体 B 后续 move 正常")
end)

H.test("⑧ 跨会话隔离：A 通知异常回执（在途形态）不影响 B 正常 move；回执按会话独立；clock 各自推进", function()
    local kit_a = map_clock.wire()
    local kit_b = map_clock.wire()
    local thrown_a = false
    local game_a
    game_a = multi.new_game{
        game_id = "map-cons-h-a",
        capabilities = {
            map_cap.def({ clock_kit = kit_a, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit_a }),
        },
        content = F.content_world(F.zones_base, F.maps_base),
        listeners = { function(ev)
            if ev == "clock_changed" and not thrown_a then
                thrown_a = true
                error("a-boom", 0)
            end
        end },
    }
    local game_b = multi.new_game{
        game_id = "map-cons-h-b",
        capabilities = {
            map_cap.def({ clock_kit = kit_b, initial_zone_id = "heartland" }),
            clock_cap.def({}),
            map_clock.def({ kit = kit_b }),
        },
        content = F.content_world(F.zones_base, F.maps_base),
    }
    local ha = game_a:capability("map")
    local hb = game_b:capability("map")
    local clock_a = game_a:capability("clock")
    local clock_b = game_b:capability("clock")
    ha:enter_map("wild_map")
    hb:enter_map("wild_map")
    local abs_a0 = clock_a:absolute_slots(clock_a:snapshot())
    local abs_b0 = clock_b:absolute_slots(clock_b:snapshot())
    local ok_a = pcall(ha.move, ha, "ruins")
    H.falsy(ok_a, "A 通知异常")
    local res_b = hb:move("ruins")
    H.truthy(res_b.ok, "B 会话正常 move（不受 A 在途/异常影响——门闩与回执按会话弱键隔离）")
    H.truthy(hb:move_receipt().committed == true and hb:move_receipt().notified == true,
        "B 回执完整")
    local ra = ha:move_receipt()
    H.truthy(type(ra) == "table" and ra.committed == true and ra.notified == false,
        "A 回执保持在途形态（B 的运行不改写 A 回执）")
    H.truthy(ra ~= hb:move_receipt(), "回执按会话独立（不同表）")
    H.eq(5, clock_a:absolute_slots(clock_a:snapshot()) - abs_a0, "A clock 恰推进 5")
    H.eq(5, clock_b:absolute_slots(clock_b:snapshot()) - abs_b0, "B clock 恰推进 5")
    -- A 会话复位后可继续（重试零耗时）。
    local res_a2 = ha:move("ruins")
    H.truthy(res_a2.ok and res_a2.consumed_slots == 0, "A 重试零耗时（跨异常续用）")
end)

H.test("⑨ 存读继续：成功存读三态一致续用；通知异常后存读=已提交状态一致、恢复新会话回执 nil、重试零耗时", function()
    -- 变体 1：三能力组合成功 → save → restore（重新 wire）→ 三态一致 + 续用。
    local kit_clock = map_clock.wire()
    local kit_mud = map_mud.wire()
    local game = multi.new_game{
        game_id = "map-cons-i",
        capabilities = {
            map_cap.def({
                clock_kit = kit_clock, mud_kit = kit_mud,
                initial_zone_id = "heartland",
            }),
            clock_cap.def({}),
            mud_cap.def({ initial_room_id = "vault" }),
            map_clock.def({ kit = kit_clock }),
            map_mud.def({ kit = kit_mud }),
        },
        content = content_trio(),
    }
    local h = game:capability("map")
    local clock = game:capability("clock")
    local mud = game:capability("mud")
    mud:ensure_initial_room()
    h:enter_map("wild_keep")
    local res = h:move("gate")
    H.truthy(res.ok, "组合 move 成功")
    local abs_saved = clock:absolute_slots(clock:snapshot())
    local record = game:save()
    local kit_clock2 = map_clock.wire()
    local kit_mud2 = map_mud.wire()
    local game2 = multi.restore(record, {
        capabilities = {
            map_cap.def({
                clock_kit = kit_clock2, mud_kit = kit_mud2,
                initial_zone_id = "heartland",
            }),
            clock_cap.def({}),
            mud_cap.def({ initial_room_id = "vault" }),
            map_clock.def({ kit = kit_clock2 }),
            map_mud.def({ kit = kit_mud2 }),
        },
        content = content_trio(),
    })
    local h2 = game2:capability("map")
    local clock2 = game2:capability("clock")
    H.eq("gate", h2:current_location_id(), "恢复：map 态一致")
    H.eq("hall", game2:capability("mud"):current_room_id(), "恢复：mud 态一致")
    H.eq(abs_saved, clock2:absolute_slots(clock2:snapshot()), "恢复：clock 态一致")
    H.eq(1, #h2:visited_locations(), "恢复：visited 一致")
    local res2 = h2:move("shrine")
    H.truthy(res2.ok, "恢复后桥续用")
    H.eq(4, res2.consumed_slots, "恢复后记忆位续用（gate→shrine cost=4）")

    -- 变体 2：通知异常后 save → restore → 已提交状态一致、恢复新会话回执 nil
    -- （回执不持久化——已提交节状态即持久事实）、重试零耗时。
    local kit_clock3 = map_clock.wire()
    local kit_mud3 = map_mud.wire()
    local thrown = false
    local game3
    game3 = multi.new_game{
        game_id = "map-cons-i2",
        capabilities = {
            map_cap.def({
                clock_kit = kit_clock3, mud_kit = kit_mud3,
                initial_zone_id = "heartland",
            }),
            clock_cap.def({}),
            mud_cap.def({ initial_room_id = "vault" }),
            map_clock.def({ kit = kit_clock3 }),
            map_mud.def({ kit = kit_mud3 }),
        },
        content = content_trio(),
        listeners = { function(ev)
            if ev == "clock_changed" and not thrown then
                thrown = true
                error("save-boom", 0)
            end
        end },
    }
    local h3 = game3:capability("map")
    local clock3 = game3:capability("clock")
    game3:capability("mud"):ensure_initial_room()
    h3:enter_map("wild_keep")
    local ok3 = pcall(h3.move, h3, "gate")
    H.falsy(ok3, "通知异常（已提交）")
    local abs_saved3 = clock3:absolute_slots(clock3:snapshot())
    local record3 = game3:save()
    local kit_clock4 = map_clock.wire()
    local kit_mud4 = map_mud.wire()
    local game4 = multi.restore(record3, {
        capabilities = {
            map_cap.def({
                clock_kit = kit_clock4, mud_kit = kit_mud4,
                initial_zone_id = "heartland",
            }),
            clock_cap.def({}),
            mud_cap.def({ initial_room_id = "vault" }),
            map_clock.def({ kit = kit_clock4 }),
            map_mud.def({ kit = kit_mud4 }),
        },
        content = content_trio(),
    })
    local h4 = game4:capability("map")
    local clock4 = game4:capability("clock")
    H.eq("gate", h4:current_location_id(), "恢复：map 已提交状态一致")
    H.eq("hall", game4:capability("mud"):current_room_id(), "恢复：mud 已提交状态一致")
    H.eq(abs_saved3, clock4:absolute_slots(clock4:snapshot()),
        "恢复：clock 已提交状态一致")
    H.eq(nil, h4:move_receipt(), "恢复新会话回执 nil（回执不持久化，无挂起恢复标记需求）")
    local res4 = h4:move("gate")
    H.truthy(res4.ok and res4.consumed_slots == 0, "恢复后重试零耗时（记忆位已提交）")
    H.eq(abs_saved3, clock4:absolute_slots(clock4:snapshot()), "重试零推进")
end)

H.test("⑩ 静态守卫：恰 require 白名单（三文件）；桥零代发/零动态执行；十键 nil；桥 snapshot/restore 真实节往返与未绑定兜底", function()
    scan_requires(read_source("kernel/multi/map.lua"),
        { "kernel.util", "kernel.multi.session_state", "kernel.multi.map_machine" },
        "map.lua")
    scan_requires(read_source("kernel/multi/map_clock.lua"),
        { "kernel.util", "kernel.multi.session_state", "kernel.common.calendar" },
        "map_clock.lua")
    scan_requires(read_source("kernel/multi/map_mud.lua"),
        { "kernel.util", "kernel.multi.session_state" }, "map_mud.lua")
    for _, rel in ipairs({ "kernel/multi/map_clock.lua", "kernel/multi/map_mud.lua" }) do
        local src = read_source(rel)
        H.falsy(src:find("session_state%.publish", 1, false) ~= nil,
            rel .. " 不得含 session_state.publish（桥不代发事件）")
        for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute" }) do
            H.falsy(src:find(banned, 1, true) ~= nil,
                rel .. " 含动态执行/IO 通道 " .. banned)
        end
    end
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        H.falsy(package.loaded[name] ~= nil,
            "加载 map/两桥/game/clock/mud/story 后被禁 legacy 模块 " .. name .. " 不得出现")
    end
    -- 桥 snapshot/restore 真实节往返（接线生效证明）：clock 节回滚、mud 节整节还原。
    local kit_clock = map_clock.wire()
    local kit_mud = map_mud.wire()
    local game = multi.new_game{
        game_id = "map-cons-j",
        capabilities = {
            map_cap.def({
                clock_kit = kit_clock, mud_kit = kit_mud,
                initial_zone_id = "heartland",
            }),
            clock_cap.def({}),
            mud_cap.def({ initial_room_id = "vault" }),
            map_clock.def({ kit = kit_clock }),
            map_mud.def({ kit = kit_mud }),
        },
        content = F.content_map_mud(F.zones_base, { F.map_village, F.map_keep },
            F.mud_rooms),
    }
    local clock = game:capability("clock")
    local mud = game:capability("mud")
    mud:ensure_initial_room()
    local clock_snap = kit_clock.clock_port.snapshot()
    local mud_snap = kit_mud.mud_port.snapshot()
    clock:advance_time_slots(3)
    mud:enter_room("hall")
    local abs_mutated = clock:absolute_slots(clock:snapshot())
    H.truthy(abs_mutated > clock:absolute_slots(clock_snap),
        "clock 节确有推进（往返前提）")
    H.eq("hall", mud:current_room_id(), "mud 节确有变更（往返前提）")
    kit_clock.clock_port.restore(clock_snap)
    kit_mud.mud_port.restore(mud_snap)
    H.eq(clock:absolute_slots(clock_snap), clock:absolute_slots(clock:snapshot()),
        "clock 节还原（snapshot→restore 往返）")
    H.eq("vault", mud:current_room_id(), "mud 节整节还原（含 current_room_id）")
    -- 未绑定 kit 的 snapshot/restore → invalid_argument（惰性解析兜底，enter_room 同径）。
    local loose_clock = map_clock.wire()
    H.expect_error_code("invalid_argument", loose_clock.clock_port.snapshot)
    H.expect_error_code("invalid_argument", loose_clock.clock_port.restore, {})
    local loose_mud = map_mud.wire()
    H.expect_error_code("invalid_argument", loose_mud.mud_port.snapshot)
    H.expect_error_code("invalid_argument", loose_mud.mud_port.restore, {})
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-MAP-CONSISTENCY PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
