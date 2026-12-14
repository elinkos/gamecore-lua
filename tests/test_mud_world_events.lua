-- tests/test_mud_world_events.lua -- mud explore 触发源桥专项（合同
-- .zcode/world-events-effects-contract.md 2026-11-30 §3.2/§7）。
-- 验收组：①静态守卫 ②def/kit 形状与双会话隔离 ③无合格事件零副作用 ④explore 命中
-- 恰一次 ⑤look 不触发 ⑥search 别名触发 ⑦三桥 E2E（explore→事件→资源效果恰一次）
-- ⑧存档节空 + 恢复续接。

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local mud_cap = require("kernel.multi.mud")
local world_events_cap = require("kernel.multi.world_events")
local wallet_cap = require("kernel.multi.resources.wallet")
local inventory_cap = require("kernel.multi.resources.inventory")
local transact_cap = require("kernel.multi.resources.transact")
local rules_cap = require("kernel.multi.resources.rules")
local bridge = require("kernel.multi.mud_world_events")
local bridge_res = require("kernel.multi.world_events_resources")

local ROOT_DIR = debug.getinfo(1, "S").source:gsub("^@", "")
    :match("^(.*)[/\\][^/\\]+$"):match("^(.*)[/\\][^/\\]+$") or "."

local BRIDGE_SOURCES = { "kernel/multi/mud_world_events.lua" }
local BRIDGE_WHITELIST = { "kernel.util", "kernel.multi.session_state" }
local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function read_source(rel)
    local file = io.open(ROOT_DIR .. "/" .. rel, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. rel)
    end
    local text = file:read("*a")
    file:close()
    return text
end

local function scan_requires(src, whitelist, where)
    for mod in src:gmatch("require%(%s*\"([%w%.]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then ok = true break end
        end
        if not ok then
            H.fail(where .. "：require 越界 " .. mod)
        end
    end
end

local event_explore = { id = "ev_find", name = "发现", description = "描述", trigger = "explore" }
local event_other = { id = "ev_other", name = "无关", description = "描述", trigger = "other" }
local event_reward = {
    id = "ev_reward", name = "补给", description = "描述", trigger = "explore",
    effects = { resources = { transact = { effects = { grant_currencies = { coin = 5 } } } } },
}

local function content(events)
    return {
        mud_rooms = { {
            id = "hall", name = "石厅", description = "描述",
            exits = {}, interactables = {} } },
        world_events = { format = "world_events.v1", version = 1, events = events },
        wallet = { currencies = { coin = 100 } },
        inventory = { items = { herb = { name = "药草" } } },
    }
end

local function base_caps(kit)
    return {
        mud_cap.def{ initial_room_id = "hall" },
        world_events_cap.def(),
        bridge.def{ kit = kit },
    }
end

local function compose(session_id, events, kit)
    kit = kit or bridge.wire()
    local game = multi.new_game{
        game_id = session_id,
        capabilities = base_caps(kit),
        content = content(events),
    }
    game:capability("mud"):ensure_initial_room()
    return game
end

H.test("①静态守卫：require 白名单恰 util/session_state，legacy 零连带", function()
    for _, rel in ipairs(BRIDGE_SOURCES) do
        scan_requires(read_source(rel), BRIDGE_WHITELIST, rel)
    end
    local game = compose("static-guard", { event_explore })
    game:capability("mud"):execute("explore")
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail("静态守卫：package.loaded 出现被禁 legacy 模块 " .. name)
        end
    end
end)

H.test("②def/kit 形状与双会话隔离", function()
    H.expect_error_code("invalid_argument", bridge.def, { kit = {} })
    H.expect_error_code("invalid_argument", bridge.def, { kit = bridge.wire(), nope = 1 })
    H.expect_error_code("invalid_argument", bridge.wire, { nope = 1 })
    local kit = bridge.wire()
    compose("iso-a", { event_explore }, kit)
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "iso-b",
        capabilities = base_caps(kit),
        content = content({ event_explore }),
    })
end)

H.test("③无合格事件：explore 成功零副作用", function()
    local game = compose("no-hit", { event_other })
    local res = game:capability("mud"):execute("explore")
    H.truthy(res.success == true, "explore 照常成功")
    H.eq(game:capability("world_events"):total_triggered(), 0, "无 explore 触发词事件→零触发")
end)

H.test("④explore 命中恰一次", function()
    local game = compose("hit", { event_explore })
    game:capability("mud"):execute("explore")
    local world = game:capability("world_events")
    H.eq(world:total_triggered(), 1, "mud_explored → try_trigger 恰一次")
    H.truthy(world:has_seen("ev_find"), "事件已 seen")
end)

H.test("⑤look 不触发", function()
    local game = compose("look-only", { event_explore })
    game:capability("mud"):execute("look")
    H.eq(game:capability("world_events"):total_triggered(), 0, "displayed 同 outcome 不误触发")
end)

H.test("⑥search 别名触发", function()
    local game = compose("alias", { event_explore })
    game:capability("mud"):execute("search")
    H.eq(game:capability("world_events"):total_triggered(), 1, "search→explore 别名同触发")
end)

H.test("⑦三桥 E2E：explore → 事件 → 资源效果恰一次", function()
    local kit = bridge.wire()
    local game = multi.new_game{
        game_id = "e2e",
        capabilities = {
            mud_cap.def{ initial_room_id = "hall" },
            world_events_cap.def(),
            wallet_cap.def(),
            inventory_cap.def(),
            transact_cap.def(),
            rules_cap.def(),
            bridge_res.def{ kit = bridge_res.wire{ effects = true }, effects = true },
            bridge.def{ kit = kit },
        },
        content = content({ event_reward }),
    }
    game:capability("mud"):ensure_initial_room()
    game:capability("mud"):execute("explore")
    H.eq(game:capability("world_events"):total_triggered(), 1, "事件恰一次")
    H.eq(game:capability("wallet"):balances_view().coin, 105, "资源效果恰一次应用")
end)

H.test("⑧存档节空 + 恢复续接（restore 重 wire）", function()
    local kit = bridge.wire()
    local game = compose("save-load", { event_explore }, kit)
    game:capability("mud"):execute("explore")
    local record = game:save()
    local sec = record.sections["mud_world_events"]
    H.truthy(util.is_table(sec) and sec.version == 1
        and util.is_table(sec.data) and next(sec.data) == nil,
        "桥存档节恒空（{version=1, data={}}）")
    local game2 = multi.restore(record, {
        capabilities = base_caps(bridge.wire()),
        content = content({ event_explore }),
    })
    H.truthy(game2:capability("world_events"):has_seen("ev_find"), "恢复态保持 seen")
    game2:capability("mud"):execute("explore")
    H.eq(game2:capability("world_events"):total_triggered(), 2, "恢复后 explore 续接触发")
end)
