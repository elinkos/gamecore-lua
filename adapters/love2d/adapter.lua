-- adapters/love2d/adapter.lua -- LÖVE2D（LuaJIT）宿主适配层。
-- 对接 kernel/multi/runtime.lua：使用 love.filesystem 读写包内内容与用户存档，
-- 内置 pure-Lua RFC 8259 JSON 编解码与 love.math 随机源。

local util = require("kernel.util")
local runtime = require("kernel.multi.runtime")

local M = {}

local function get_love_fs(options)
    local love_api = (options and options.love) or _G.love
    if type(love_api) ~= "table" or type(love_api.filesystem) ~= "table"
        or type(love_api.filesystem.read) ~= "function"
        or type(love_api.filesystem.write) ~= "function" then
        util.fail("invalid_argument",
            "adapters.love2d.adapter 需要在 LÖVE2D 环境运行（或注入 options.love 桩）。")
    end
    return love_api, love_api.filesystem
end

function M.logger(log_fn)
    local printer = log_fn or print
    return {
        info = function(msg) printer("[info] " .. tostring(msg)) end,
        warn = function(msg) printer("[warn] " .. tostring(msg)) end,
        error = function(msg) printer("[error] " .. tostring(msg)) end,
    }
end

function M.content_source(options)
    options = options or {}
    local _, fs = get_love_fs(options)
    return {
        read_text = function(path)
            local clean = (string.gsub(path, "^/+", ""))
            local contents = fs.read(clean)
            if not contents then
                return nil
            end
            return contents
        end,
    }
end

function M.persistence(options)
    options = options or {}
    local _, fs = get_love_fs(options)
    local save_dir = options.save_dir or "saves"
    local clean_dir = (string.gsub(save_dir, "/+$", ""))

    local function slot_path(slot)
        local raw = tostring(slot)
        if raw == "" or raw == "." or raw == ".." or raw:find("..", 1, true) ~= nil then
            util.fail("invalid_argument", "love2d.adapter 存档槽位名非法：" .. raw)
        end
        local safe = (string.gsub(raw, "[^%w_%-]", "_"))
        return clean_dir .. "/" .. safe .. ".json"
    end

    return {
        exists = function(slot)
            if type(fs.getInfo) == "function" then
                return fs.getInfo(slot_path(slot)) ~= nil
            end
            local data = fs.read(slot_path(slot))
            return type(data) == "string"
        end,
        save = function(slot, payload)
            if type(fs.createDirectory) == "function" then
                fs.createDirectory(clean_dir)
            end
            local ok = fs.write(slot_path(slot), tostring(payload))
            return ok == true
        end,
        load = function(slot)
            local contents = fs.read(slot_path(slot))
            if type(contents) ~= "string" then
                return nil
            end
            return contents
        end,
        delete = type(fs.remove) == "function" and function(slot)
            return fs.remove(slot_path(slot))
        end or nil,
    }
end

function M.random(options)
    local love_api = (options and options.love) or _G.love
    if type(love_api) == "table" and type(love_api.math) == "table"
        and type(love_api.math.random) == "function" then
        return {
            next_int = function(min, max)
                if max <= min then
                    return min
                end
                return love_api.math.random(min, max - 1)
            end,
        }
    end
    return nil
end

function M.new_runtime(options)
    options = options or {}
    return runtime.new_runtime({
        game_id = options.game_id,
        content = options.content,
        content_source = options.content == nil and M.content_source(options) or nil,
        manifest = options.manifest,
        persistence = options.persistence or M.persistence(options),
        save_format = options.save_format or "json",
        json = options.json,
        log = options.log or M.logger(options.print),
        random = options.random or M.random(options),
        listeners = options.listeners,
        enable = options.enable,
        placeholders = options.placeholders,
        default_currency = options.default_currency,
        step_budget = options.step_budget,
        initial_room_id = options.initial_room_id,
        initial_zone_id = options.initial_zone_id,
        enable_clock = options.enable_clock,
        enable_time_keys = options.enable_time_keys,
        enable_simulation = options.enable_simulation,
        simulation = options.simulation,
        enable_utility_ai = options.enable_utility_ai,
        utility_ai = options.utility_ai,
        enable_net_sync = options.enable_net_sync,
        net_sync = options.net_sync,
        net_transport = options.net_transport,
        enable_abilities = options.enable_abilities,
        abilities = options.abilities,
        migrations = options.migrations,
        world_event_story_mapping = options.world_event_story_mapping,
        predicates = options.predicates,
        commands = options.commands,
        variables = options.variables,
        extra_capabilities = options.extra_capabilities,
    })
end

return M
