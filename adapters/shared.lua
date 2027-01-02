-- adapters/shared.lua -- 多引擎适配器共享的 runtime.new_runtime 参数转发器，避免各端表字段漂移。

local util = require("kernel.util")

local M = {}

M.NIL = {}

function M.validate_rel_path(path, label)
    util.expect(util.is_nonempty_string(path), label .. " 必须是非空字符串。")
    local norm = string.gsub(path, "\\", "/")
    if norm:match("^[A-Za-z]:") then
        util.fail("invalid_argument", label .. " 不允许路径穿越：" .. tostring(path))
    end
    local rest = norm
    local scheme_end = norm:match("^[A-Za-z]+://()")
    if scheme_end then
        rest = string.sub(norm, scheme_end)
    end
    for seg in string.gmatch(rest, "[^/]+") do
        if seg == ".." then
            util.fail("invalid_argument", label .. " 不允许路径穿越：" .. tostring(path))
        end
    end
    return norm
end

function M.validate_slot(slot, label)
    util.expect(type(slot) == "string" or type(slot) == "number", label .. " 必须是字符串或数字。")
    local raw = tostring(slot)
    if raw == "" or raw == "." or raw == ".." or not raw:match("^[A-Za-z0-9_%-]+$") then
        util.fail("invalid_argument", label .. " 槽位名非法（仅允许字母、数字、下划线与连字符）：" .. raw)
    end
    return raw
end

function M.forward_runtime_options(options, overrides)
    local opts = options or {}
    local ov = overrides or {}
    local function pick(key)
        local v = ov[key]
        if v == M.NIL then
            return nil
        end
        if v ~= nil then
            return v
        end
        return opts[key]
    end
    return {
        game_id = pick("game_id"),
        content = pick("content"),
        content_source = pick("content_source"),
        manifest = pick("manifest"),
        persistence = pick("persistence"),
        save_format = pick("save_format"),
        json = pick("json"),
        log = pick("log"),
        random = pick("random"),
        listeners = pick("listeners"),
        enable = pick("enable"),
        placeholders = pick("placeholders"),
        default_currency = pick("default_currency"),
        step_budget = pick("step_budget"),
        initial_room_id = pick("initial_room_id"),
        initial_zone_id = pick("initial_zone_id"),
        enable_clock = pick("enable_clock"),
        enable_time_keys = pick("enable_time_keys"),
        enable_simulation = pick("enable_simulation"),
        simulation = pick("simulation"),
        enable_utility_ai = pick("enable_utility_ai"),
        utility_ai = pick("utility_ai"),
        enable_net_sync = pick("enable_net_sync"),
        net_sync = pick("net_sync"),
        net_transport = pick("net_transport"),
        enable_abilities = pick("enable_abilities"),
        abilities = pick("abilities"),
        enable_cards = pick("enable_cards"),
        cards = pick("cards"),
        enable_turn_queue = pick("enable_turn_queue"),
        turn_queue = pick("turn_queue"),
        migrations = pick("migrations"),
        world_event_story_mapping = pick("world_event_story_mapping"),
        predicates = pick("predicates"),
        commands = pick("commands"),
        variables = pick("variables"),
        extra_capabilities = pick("extra_capabilities"),
    }
end

return M
