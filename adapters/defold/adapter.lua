-- adapters/defold/adapter.lua -- Defold 宿主适配层（legacy kernel.init 兼容 + 数据驱动可配置扩展）。
-- 职责：为纯 Lua 内核注入宿主能力（JSON 解码、内容加载、日志、存档落盘）。
-- 本文件可以调用引擎 API（sys/json/print），kernel/ 内的代码不行（见 PLAN §0）。

local rpg = require("kernel.init")

local M = {
    rpg = rpg,
    APP_ID = "guihe_lua_rpg",
    CONTENT_ROOT = "/examples/guihe/content",
}

local function normalize_root(root)
    local r = root or M.CONTENT_ROOT
    return (string.gsub(r, "/+$", ""))
end

-- 从打包的自定义资源读取并解码内容（game.project [project] custom_resources）。
-- 保持无参默认走 guihe 示例以兼容既有脚本；传 options 支持任意游戏目录与 manifest。
function M.load_content(options)
    options = options or {}
    local root = normalize_root(options.content_root)
    local function read(path)
        local full_path = (string.sub(path, 1, 1) == "/") and (root .. path) or (root .. "/" .. path)
        local text = sys.load_resource(full_path)
        if not text then
            error("内容资源缺失：" .. full_path)
        end
        return json.decode(text)
    end
    local game_config = read(options.game_config_path or "/game-config.json")
    local mud_path = options.mud_rooms_path or game_config.mudRoomsFile or game_config.mud_rooms_file or "/mud-rooms.json"
    local story_path = options.story_path or game_config.storyFile or game_config.story_file or "/story/zyty-guihe.story.json"
    return {
        game_config = game_config,
        mud_rooms = read(mud_path),
        story_segments = read(story_path),
    }
end

function M.logger()
    return {
        info = function(msg) print("[info] " .. tostring(msg)) end,
        warn = function(msg) print("[warn] " .. tostring(msg)) end,
        error = function(msg) print("[error] " .. tostring(msg)) end,
    }
end

-- 创建会话（引擎实例）。
function M.new_session(options)
    options = options or {}
    return rpg.new_session({
        content = options.content or M.load_content(options),
        json = { decode = json.decode, encode = json.encode },
        log = options.log or M.logger(),
        placeholders = options.placeholders,
        elapsed_years = options.elapsed_years,
        listeners = options.listeners,
    })
end

-- 存档落盘：sys.save/sys.load（纯数据 record，见 kernel/save_service.lua）。
function M.save_slot_path(slot, app_id)
    return sys.get_save_file(app_id or M.APP_ID, "save" .. tostring(slot))
end

function M.write_save(slot, record, app_id)
    return sys.save(M.save_slot_path(slot, app_id), record)
end

function M.read_save(slot, app_id)
    return sys.load(M.save_slot_path(slot, app_id))
end

function M.restore(record, options)
    options = options or {}
    return rpg.restore(record, {
        content = options.content or M.load_content(options),
        log = options.log or M.logger(),
        placeholders = options.placeholders,
    })
end

return M
