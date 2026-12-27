-- adapters/defold/multi_adapter.lua -- Defold 引擎 multi 架构适配层。
-- 对接 kernel/multi/runtime.lua：支持多文件数据驱动 manifest、Defold 原生 json、
-- sys.load_resource 资源包读取与 sys.save/sys.load（二进制表或 JSON 字符串）落盘。

local util = require("kernel.util")
local runtime = require("kernel.multi.runtime")

local M = {}

local function get_env_api(options)
    local sys_api = (options and options.sys) or _G.sys
    local json_api = (options and options.json) or _G.json
    if type(sys_api) ~= "table" or type(sys_api.load_resource) ~= "function"
        or type(sys_api.get_save_file) ~= "function"
        or type(sys_api.save) ~= "function"
        or type(sys_api.load) ~= "function" then
        util.fail("invalid_argument",
            "adapters.defold.multi_adapter 需要在 Defold 宿主环境运行（或注入 options.sys 桩）。")
    end
    return sys_api, json_api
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
    local sys_api, json_api = get_env_api(options)
    return {
        read_text = function(path)
            local text = sys_api.load_resource(path)
            return text
        end,
        json = type(json_api) == "table" and json_api or nil,
    }
end

function M.persistence(options)
    options = options or {}
    local sys_api = get_env_api(options)
    local app_id = options.app_id or "lua_rpg"
    local save_prefix = options.save_prefix or "save_"
    util.expect(util.is_nonempty_string(app_id), "defold.multi_adapter app_id 必须是非空字符串。")

    local function path_for(slot)
        local raw = tostring(slot)
        if raw == "" or raw == "." or raw == ".." or raw:find("..", 1, true) ~= nil then
            util.fail("invalid_argument", "defold.multi_adapter 存档槽位名非法：" .. raw)
        end
        local safe = (string.gsub(raw, "[^%w_%-]", "_"))
        return sys_api.get_save_file(app_id, save_prefix .. safe)
    end

    return {
        save = function(slot, payload)
            -- sys.save 只接受 Lua table；若 save_format="json"，用包装表 { json = str }。
            local tbl = type(payload) == "string" and { __json = payload } or payload
            return sys_api.save(path_for(slot), tbl)
        end,
        load = function(slot)
            local data = sys_api.load(path_for(slot))
            if type(data) ~= "table" or next(data) == nil then
                return nil
            end
            if type(data.__json) == "string" then
                return data.__json
            end
            return data
        end,
        delete = type(sys_api.rmfile) == "function" and function(slot)
            return sys_api.rmfile(path_for(slot))
        end or nil,
    }
end

function M.new_runtime(options)
    options = options or {}
    local _, json_api = get_env_api(options)
    local save_format = options.save_format or "table"
    return runtime.new_runtime({
        game_id = options.game_id,
        content = options.content,
        content_source = options.content == nil and M.content_source(options) or nil,
        manifest = options.manifest,
        persistence = options.persistence or M.persistence(options),
        save_format = save_format,
        json = type(json_api) == "table" and json_api or nil,
        log = options.log or M.logger(options.print),
        random = options.random,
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
