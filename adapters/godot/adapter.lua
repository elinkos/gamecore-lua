-- adapters/godot/adapter.lua -- Godot 4+ 宿主适配层（Lua GDExtension / C# Lua 互操作桥）。
--
-- 设计与 C# core (engine-free-core) 对齐：
--   * 通过注入式 bridge（FileAccess / DirAccess / GD 日志）屏蔽 Godot 资源路径（res://）
--     与持久化路径（user://）差异；
--   * 与 multi/runtime 配合实现纯数据驱动的多文件 content_source 与 JSON 槽位存档；
--   * 零硬编码游戏专名，可在 Godot 运行时或纯 Lua 桩测试中无修改运行。

local util = require("kernel.util")
local runtime = require("kernel.multi.runtime")

local M = {}

local function normalize_bridge(bridge)
    local b = bridge or _G.GodotBridge
    if type(b) ~= "table" or type(b.read_text) ~= "function" then
        util.fail("invalid_argument",
            "adapters.godot.adapter 需要含 read_text(path) 的 Godot bridge 表。")
    end
    return b
end

local function normalize_dir(dir)
    return (string.gsub(dir, "/+$", ""))
end

function M.logger(bridge)
    local b = type(bridge) == "table" and bridge or {}
    return {
        info = function(msg)
            if type(b.log_info) == "function" then
                b.log_info(tostring(msg))
            elseif type(print) == "function" then
                print("[Godot][info] " .. tostring(msg))
            end
        end,
        warn = function(msg)
            if type(b.log_warn) == "function" then
                b.log_warn(tostring(msg))
            elseif type(print) == "function" then
                print("[Godot][warn] " .. tostring(msg))
            end
        end,
        error = function(msg)
            if type(b.log_error) == "function" then
                b.log_error(tostring(msg))
            elseif type(print) == "function" then
                print("[Godot][error] " .. tostring(msg))
            end
        end,
    }
end

local function validate_rel_path(path, label)
    util.expect(util.is_nonempty_string(path), label .. " 必须是非空字符串。")
    local norm = string.gsub(path, "\\", "/")
    if norm:match("^[A-Za-z]:") or norm:match("%.%.$") or norm:match("%.%.%/") or norm:match("^%.%.") then
        util.fail("invalid_argument", label .. " 不允许路径穿越：" .. tostring(path))
    end
    return norm
end

local function sanitize_slot(slot)
    local raw = tostring(slot)
    if raw == "" or raw == "." or raw == ".." or raw:find("..", 1, true) ~= nil then
        util.fail("invalid_argument", "存档槽位名非法：" .. raw)
    end
    return (string.gsub(raw, "[^%w_%-]", "_"))
end

function M.content_source(bridge, content_root)
    local b = normalize_bridge(bridge)
    local root = content_root and normalize_dir(content_root) or nil
    return {
        read_text = function(path)
            local norm = validate_rel_path(path, "godot.content_source path")
            local target = norm
            if root and not norm:match("^[A-Za-z]+://") then
                if string.sub(norm, 1, 1) == "/" then
                    util.fail("invalid_argument", "godot.content_source 禁止绝对路径越界：" .. tostring(path))
                end
                target = root .. "/" .. norm
            end
            return b.read_text(target)
        end,
    }
end

function M.persistence(bridge, save_dir)
    local b = normalize_bridge(bridge)
    if type(b.write_text) ~= "function" then
        util.fail("invalid_argument",
            "adapters.godot.adapter persistence 需要 bridge.write_text(path, text)。")
    end
    local root = normalize_dir(save_dir or "user://saves")

    local function slot_path(slot)
        return root .. "/save_" .. sanitize_slot(slot) .. ".json"
    end

    return {
        exists = type(b.file_exists) == "function" and function(slot)
            return b.file_exists(slot_path(slot)) == true
        end or nil,
        save = function(slot, payload)
            return b.write_text(slot_path(slot), tostring(payload)) == true
        end,
        load = function(slot)
            local text = b.read_text(slot_path(slot))
            if type(text) ~= "string" or text == "" then
                return nil
            end
            return text
        end,
        delete = type(b.delete_file) == "function" and function(slot)
            return b.delete_file(slot_path(slot))
        end or nil,
    }
end

function M.new_runtime(bridge, options)
    options = options or {}
    local b = normalize_bridge(bridge)
    local manifest = options.manifest
    if options.content == nil and manifest == nil then
        manifest = {
            base_dir = options.content_root or "res://content",
            game_config = "game-config.json",
        }
    end

    local persist = options.persistence
    if persist == nil and type(b.write_text) == "function" then
        persist = M.persistence(b, options.save_dir)
    end

    return runtime.new_runtime({
        game_id = options.game_id,
        content = options.content,
        content_source = options.content == nil and M.content_source(b, options.content_root) or nil,
        manifest = manifest,
        persistence = persist,
        save_format = "json",
        json = options.json,
        log = options.log or M.logger(b),
        random = options.random or (type(b.next_int) == "function" and { next_int = b.next_int } or nil),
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
