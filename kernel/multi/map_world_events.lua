-- kernel/multi/map_world_events.lua -- 可选 map ↔ world_events 联动桥。
-- 响应地图事件（zone_changed / map_location_changed），按声明式规则路由到 world_events:try_trigger。
-- 解决 CORE-CAPABILITIES §5 中「世界事件 ↔ map 桥未建成」缺口。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "map_world_events"
local DEF_OPT_KEYS = { zone_triggers = true, map_triggers = true, location_triggers = true, default_location_trigger = true, default_zone_trigger = true }

local setup
local M = {}

local function normalize_map(t, label)
    if t == nil then return {} end
    if not util.is_table(t) then
        util.fail("invalid_argument", "map_world_events " .. label .. " 必须是字符串映射表。")
    end
    local out = {}
    for k, v in pairs(t) do
        if not util.is_nonempty_string(k) or not util.is_nonempty_string(v) then
            util.fail("invalid_argument", "map_world_events " .. label .. " 键值必须是非空字符串。")
        end
        out[k] = v
    end
    return out
end

function M.def(options)
    local opts = {
        zone_triggers = {},
        map_triggers = {},
        location_triggers = {},
        default_location_trigger = nil,
        default_zone_trigger = nil,
    }
    if options ~= nil then
        if type(options) ~= "table" then
            util.fail("invalid_argument", "map_world_events.def 需要 options 表或 nil。")
        end
        for k in pairs(options) do
            if not DEF_OPT_KEYS[k] then
                util.fail("invalid_argument", "map_world_events.def 含未知键：" .. tostring(k))
            end
        end
        opts.zone_triggers = normalize_map(options.zone_triggers, "zone_triggers")
        opts.map_triggers = normalize_map(options.map_triggers, "map_triggers")
        opts.location_triggers = normalize_map(options.location_triggers, "location_triggers")
        if options.default_location_trigger ~= nil then
            util.expect(util.is_nonempty_string(options.default_location_trigger),
                "default_location_trigger 必须是非空字符串。")
            opts.default_location_trigger = options.default_location_trigger
        end
        if options.default_zone_trigger ~= nil then
            util.expect(util.is_nonempty_string(options.default_zone_trigger),
                "default_zone_trigger 必须是非空字符串。")
            opts.default_zone_trigger = options.default_zone_trigger
        end
    end

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "map", "world_events" },
        setup = function(ctx)
            return setup(ctx, opts)
        end,
    }
end

setup = function(ctx, opts)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "map_world_events setup 需要 ctx.state。")
    local session = ctx.state
    ctx.capability("map")
    local we = ctx.capability("world_events")

    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end

    session_state.on_event(session, function(ev, payload)
        if ev == "map_location_changed" and util.is_table(payload) then
            local loc_key = tostring(payload.map_id) .. "/" .. tostring(payload.location_id)
            local trigger = opts.location_triggers[loc_key]
                or opts.map_triggers[payload.map_id]
                or opts.default_location_trigger
            if trigger ~= nil then
                we:try_trigger(trigger)
            end
        elseif ev == "zone_changed" and util.is_table(payload) then
            local trigger = opts.zone_triggers[payload.zone_id] or opts.default_zone_trigger
            if trigger ~= nil then
                we:try_trigger(trigger)
            end
        end
    end)

    local handle = {}
    function handle.save_data() return {} end
    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) or next(data) ~= nil then
            return "map_world_events 存档 data 必须为空表。"
        end
        return nil
    end
    function handle.load_data(first, second, third)
        local st, data = first, second
        if first == handle then st, data = second, third end
        util.expect(util.is_table(st) and util.is_table(data), "map_world_events load_data 需要表。")
        local s = session_state.section_data(st, CAP_NAME)
        for k in pairs(s) do s[k] = nil end
    end
    return handle
end

return M
