-- adapters/headless/adapter.lua -- 无引擎纯 Lua 宿主适配层（CLI / 服务端 / 测试 / 仿真）。
--
-- 提供：
--   * 内存级 content_source 与 persistence（零 io/os，可在最严格沙箱中运行）；
--   * 可选标准文件系统 fs_content_source / fs_persistence（显式按需使用 io.open/os.remove）；
--   * new_runtime(options) 快捷装配 kernel/multi/runtime。

local util = require("kernel.util")
local runtime = require("kernel.multi.runtime")

local M = {}

function M.memory_content_source(files)
    util.expect(type(files) == "table", "headless.memory_content_source 需要 {[path]=text} 表。")
    local store = {}
    for k, v in pairs(files) do
        store[(string.gsub(tostring(k), "^/+", ""))] = tostring(v)
    end
    return {
        read_text = function(path)
            local clean = (string.gsub(tostring(path), "^/+", ""))
            return store[clean]
        end,
    }
end

function M.memory_persistence(initial_slots)
    local slots = {}
    if type(initial_slots) == "table" then
        for k, v in pairs(initial_slots) do
            slots[tostring(k)] = v
        end
    end
    return {
        exists = function(slot)
            return slots[tostring(slot)] ~= nil
        end,
        save = function(slot, payload)
            slots[tostring(slot)] = type(payload) == "table" and util.deepcopy(payload) or payload
            return true
        end,
        load = function(slot)
            local v = slots[tostring(slot)]
            return type(v) == "table" and util.deepcopy(v) or v
        end,
        delete = function(slot)
            local key = tostring(slot)
            local existed = slots[key] ~= nil
            slots[key] = nil
            return existed
        end,
        slots = function()
            local out = {}
            for k in pairs(slots) do
                out[#out + 1] = k
            end
            table.sort(out)
            return out
        end,
    }
end

function M.fs_content_source(base_dir)
    if type(io) ~= "table" or type(io.open) ~= "function" then
        util.fail("invalid_argument", "当前 Lua 沙箱未暴露 io.open，无法使用 fs_content_source。")
    end
    local clean_base = base_dir and (string.gsub(base_dir, "[/\\]+$", "")) or nil
    return {
        read_text = function(path)
            util.expect(util.is_nonempty_string(path), "headless.fs_content_source.read_text 需要非空字符串路径。")
            local norm = string.gsub(path, "\\", "/")
            norm = (string.gsub(norm, "^/+", ""))
            if norm == "" or norm:match("^[A-Za-z]:") or norm:match("^%.%.") or norm:match("/%.%./") or norm:match("/%.%.$") then
                util.fail("invalid_argument", "headless.fs_content_source 禁止路径穿越：" .. tostring(path))
            end
            local full = clean_base and (clean_base .. "/" .. norm) or norm
            local f = io.open(full, "rb")
            if not f then
                return nil
            end
            local text = f:read("*a")
            f:close()
            return text
        end,
    }
end

function M.fs_persistence(save_dir)
    if type(io) ~= "table" or type(io.open) ~= "function" then
        util.fail("invalid_argument", "当前 Lua 沙箱未暴露 io.open，无法使用 fs_persistence。")
    end
    local clean_dir = (string.gsub(save_dir or ".", "[/\\]+$", ""))
    local function path_for(slot)
        local raw = tostring(slot)
        if raw == "" or raw == "." or raw == ".." or raw:find("..", 1, true) ~= nil then
            util.fail("invalid_argument", "headless.fs_persistence 存档槽位名非法：" .. raw)
        end
        local safe = (string.gsub(raw, "[^%w_%-]", "_"))
        return clean_dir .. "/save_" .. safe .. ".json"
    end
    return {
        exists = function(slot)
            local f = io.open(path_for(slot), "rb")
            if f then
                f:close()
                return true
            end
            return false
        end,
        save = function(slot, payload)
            local f, err = io.open(path_for(slot), "wb")
            if not f then
                util.fail("save_failed", "写入存档文件失败：" .. tostring(err))
            end
            f:write(tostring(payload))
            f:close()
            return true
        end,
        load = function(slot)
            local f = io.open(path_for(slot), "rb")
            if not f then
                return nil
            end
            local text = f:read("*a")
            f:close()
            return text
        end,
        delete = type(os) == "table" and type(os.remove) == "function" and function(slot)
            local ok = os.remove(path_for(slot))
            return ok == true
        end or nil,
    }
end

function M.noop_logger()
    return {
        info = function() end,
        warn = function() end,
        error = function() end,
    }
end

function M.new_runtime(options)
    options = options or {}
    local files = options.files
    local src = options.content_source or (files and M.memory_content_source(files) or nil)
    local persist = options.persistence or M.memory_persistence()
    return runtime.new_runtime({
        game_id = options.game_id,
        content = options.content,
        content_source = src,
        manifest = options.manifest,
        persistence = persist,
        save_format = options.save_format or "json",
        json = options.json,
        log = options.log or M.noop_logger(),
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
