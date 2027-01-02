-- kernel/multi/runtime.lua -- 跨引擎多能力统一宿主门面（类比 C# GameCoreRuntime）。
--
-- 定位：以纯 Lua（零引擎 API、零 io/os/debug、零 legacy 十模块依赖）承接任何宿主引擎
-- （Defold / Godot / LOVE2D / Unity xLua / Headless）的多能力会话管理、数据驱动内容装配、
-- 桥接自动接线（story/mud/map/time_keys/resources/world_events/battle）与持久化存读盘。

local util = require("kernel.util")
local multi = require("kernel.multi.game")
local json_codec = require("kernel.multi.json")

-- 按需懒加载表：保留字面模块路径供 Defold 打包器与静态守卫识别，运行期仅加载实际启用的模块。
local CAP_LOADERS = {
    clock = function() return require("kernel.multi.clock") end,
    time_keys = function() return require("kernel.multi.time_keys") end,
    wallet = function() return require("kernel.multi.resources.wallet") end,
    inventory = function() return require("kernel.multi.resources.inventory") end,
    transact = function() return require("kernel.multi.resources.transact") end,
    rules = function() return require("kernel.multi.resources.rules") end,
    expression = function() return require("kernel.multi.resources.expression") end,
    shop = function() return require("kernel.multi.resources.shop") end,
    chest = function() return require("kernel.multi.resources.chest") end,
    story = function() return require("kernel.multi.story") end,
    story_time_keys = function() return require("kernel.multi.story_time_keys") end,
    story_resources = function() return require("kernel.multi.story_resources") end,
    story_rpg_commands = function() return require("kernel.multi.story_rpg_commands") end,
    mud = function() return require("kernel.multi.mud") end,
    mud_story = function() return require("kernel.multi.mud_story") end,
    mud_clock = function() return require("kernel.multi.mud_clock") end,
    mud_resources = function() return require("kernel.multi.mud_resources") end,
    mud_time_keys = function() return require("kernel.multi.mud_time_keys") end,
    map = function() return require("kernel.multi.map") end,
    map_clock = function() return require("kernel.multi.map_clock") end,
    map_mud = function() return require("kernel.multi.map_mud") end,
    world_events = function() return require("kernel.multi.world_events") end,
    world_events_story = function() return require("kernel.multi.world_events_story") end,
    world_events_resources = function() return require("kernel.multi.world_events_resources") end,
    mud_world_events = function() return require("kernel.multi.mud_world_events") end,
    battle = function() return require("kernel.multi.battle") end,
    simulation = function() return require("kernel.multi.simulation") end,
    status_effects = function() return require("kernel.multi.status_effects") end,
    localization = function() return require("kernel.multi.localization") end,
    utility_ai = function() return require("kernel.multi.utility_ai") end,
    quests = function() return require("kernel.multi.quests") end,
    story_quests = function() return require("kernel.multi.story_quests") end,
    map_world_events = function() return require("kernel.multi.map_world_events") end,
    net_sync = function() return require("kernel.multi.net_sync") end,
    abilities = function() return require("kernel.multi.abilities") end,
    cards = function() return require("kernel.multi.cards") end,
    turn_queue = function() return require("kernel.multi.turn_queue") end,
}

local function load_cap(key)
    local fn = CAP_LOADERS[key]
    if fn == nil then
        util.fail("invalid_argument", "runtime 未知能力模块：" .. tostring(key))
    end
    return fn()
end

local M = {}

------------------------------------------------------------------
-- 路径拼接与端口校验
------------------------------------------------------------------

local function has_parent_segment(norm_path)
    local rest = norm_path
    local scheme_end = norm_path:match("^[A-Za-z]+://()")
    if scheme_end then
        rest = string.sub(norm_path, scheme_end)
    end
    for seg in string.gmatch(rest, "[^/]+") do
        if seg == ".." then
            return true
        end
    end
    return false
end

local function join_path(base_dir, rel_path)
    local norm_rel = string.gsub(rel_path, "\\", "/")
    if norm_rel:match("^[A-Za-z]:") or has_parent_segment(norm_rel) then
        util.fail("invalid_argument", "runtime 路径不允许越界穿越：" .. tostring(rel_path))
    end
    if not util.is_nonempty_string(base_dir) then
        return norm_rel
    end
    local clean_base = string.gsub(string.gsub(base_dir, "\\", "/"), "/+$", "")
    if norm_rel:match("^[A-Za-z]+://") then
        if clean_base == "" or string.sub(norm_rel, 1, #clean_base + 1) ~= (clean_base .. "/") then
            util.fail("invalid_argument", "runtime 路径不允许跨根协议越界：" .. tostring(rel_path))
        end
        return norm_rel
    end
    if string.sub(norm_rel, 1, 1) == "/" then
        if clean_base ~= "" and string.sub(norm_rel, 1, #clean_base + 1) == (clean_base .. "/") then
            return norm_rel
        end
        util.fail("invalid_argument", "runtime 路径不允许绝对路径越界：" .. tostring(rel_path))
    end
    local clean_rel = string.gsub(norm_rel, "^/+", "")
    if clean_base == "" then
        return "/" .. clean_rel
    end
    return clean_base .. "/" .. clean_rel
end

local function normalize_json(json_port)
    if json_port == nil then
        return { decode = json_codec.decode, encode = json_codec.encode }
    end
    if type(json_port) ~= "table" then
        util.fail("invalid_argument", "runtime json 端口必须是表或 nil。")
    end
    return {
        decode = json_port.decode or json_codec.decode,
        encode = json_port.encode or json_codec.encode,
    }
end

local function merge_story_docs(docs, label)
    local out_segments = {}
    local seen_names = {}
    local version = 1
    for i, doc in ipairs(docs) do
        if type(doc) ~= "table" or type(doc.segments) ~= "table" then
            util.fail("content_invalid", string.format(
                "%s[%d] 不是合法剧情文档（缺少 segments 数组）。", label, i))
        end
        if doc.version ~= nil then
            version = doc.version
        end
        for j, seg in ipairs(doc.segments) do
            if type(seg) ~= "table" or not util.is_nonempty_string(seg.name) then
                util.fail("content_invalid", string.format(
                    "%s[%d].segments[%d] 缺少非空 name。", label, i, j))
            end
            if seen_names[seg.name] then
                util.fail("content_invalid", string.format(
                    "跨剧情文件出现重复段名：%s。", seg.name))
            end
            seen_names[seg.name] = true
            out_segments[#out_segments + 1] = util.deepcopy(seg)
        end
    end
    return { version = version, segments = out_segments }
end

local function read_json_doc(read_text, decode_json, base_dir, entry, label)
    if entry == nil then
        return nil
    end
    if type(entry) == "table" then
        return util.deepcopy(entry)
    end
    if not util.is_nonempty_string(entry) then
        util.fail("invalid_argument", string.format(
            "manifest.%s 必须是路径字符串或预解码表，实际 %s。", label, type(entry)))
    end
    local path = join_path(base_dir, entry)
    local text = read_text(path)
    if not util.is_nonempty_string(text) then
        util.fail("content_invalid", string.format("内容文件缺失或为空：%s（%s）。", path, label))
    end
    return decode_json(text)
end

------------------------------------------------------------------
-- 数据驱动多文件 Content 加载器（替代硬编码路径）
------------------------------------------------------------------

local CONTENT_FILE_MAPPINGS = {
    { target = "mud_rooms", manifest_key = "mud_rooms", config_keys = { "mudRoomsFile", "mud_rooms_file" } },
    { target = "world_events", manifest_key = "world_events", config_keys = { "worldEventsFile", "world_events_file" } },
    { target = "world_zones", manifest_key = "world_zones", config_keys = { "worldZonesFile", "world_zones_file" } },
    { target = "world_maps", manifest_key = "world_maps", config_keys = { "worldMapsFile", "world_maps_file" } },
    { target = "wallet", manifest_key = "wallet", config_keys = { "walletFile", "wallet_file" } },
    { target = "inventory", manifest_key = "inventory", config_keys = { "inventoryFile", "inventory_file" } },
    { target = "shop", manifest_key = "shop", config_keys = { "shopFile", "shop_file" } },
    { target = "chest", manifest_key = "chest", config_keys = { "chestFile", "chest_file" } },
    { target = "battle", manifest_key = "battle", config_keys = { "battleFile", "battle_file" } },
    { target = "time_keys", manifest_key = "time_keys", config_keys = { "timeKeysFile", "time_keys_file" } },
    { target = "localization", manifest_key = "localization", config_keys = { "localizationFile", "localization_file" } },
    { target = "quests", manifest_key = "quests", config_keys = { "questsFile", "quests_file" } },
    { target = "status_effects", manifest_key = "status_effects", config_keys = { "statusEffectsFile", "status_effects_file" } },
    { target = "abilities", manifest_key = "abilities", config_keys = { "abilitiesFile", "abilities_file" } },
    { target = "cards", manifest_key = "cards", config_keys = { "cardsFile", "cards_file" } },
}

function M.load_content(content_source, manifest)
    if type(content_source) ~= "table" or type(content_source.read_text) ~= "function" then
        util.fail("invalid_argument",
            "runtime.load_content 需要含 read_text(path) 的 content_source 端口表。")
    end
    if type(manifest) ~= "table" then
        util.fail("invalid_argument", "runtime.load_content 需要 manifest 表。")
    end

    local json_port = normalize_json(content_source.json or (content_source.decode_json and { decode = content_source.decode_json }))
    local base_dir = manifest.base_dir
    local read_text = content_source.read_text

    local content = {}
    local game_config = nil
    if manifest.game_config ~= nil then
        game_config = read_json_doc(read_text, json_port.decode, base_dir, manifest.game_config, "game_config")
        content.game_config = game_config
    end

    local function config_pick(keys)
        if type(game_config) ~= "table" then
            return nil
        end
        for _, k in ipairs(keys) do
            if game_config[k] ~= nil then
                return game_config[k]
            end
        end
        return nil
    end

    -- 剧情文件：支持单路径、路径数组或内联表；manifest 优先，缺省读 game_config.storyFiles / story_files。
    local story_spec = manifest.story_segments
        or manifest.story_files
        or config_pick({ "storyFiles", "story_files", "storyFile", "story_file" })
    if story_spec ~= nil then
        if type(story_spec) == "table" and type(story_spec.segments) == "table" then
            content.story_segments = util.deepcopy(story_spec)
        elseif type(story_spec) == "table" then
            local docs = {}
            for idx, item in ipairs(story_spec) do
                docs[idx] = read_json_doc(read_text, json_port.decode, base_dir, item, "story_files[" .. idx .. "]")
            end
            content.story_segments = merge_story_docs(docs, "story_files")
        elseif type(story_spec) == "string" then
            content.story_segments = read_json_doc(read_text, json_port.decode, base_dir, story_spec, "story_files")
        else
            util.fail("invalid_argument", "manifest story_files / story_segments 类型非法。")
        end
    end

    for _, spec in ipairs(CONTENT_FILE_MAPPINGS) do
        local entry = manifest[spec.manifest_key]
        if entry == nil then
            entry = config_pick(spec.config_keys)
        end
        if entry ~= nil then
            content[spec.target] = read_json_doc(read_text, json_port.decode, base_dir, entry, spec.manifest_key)
        end
    end

    if type(manifest.extra) == "table" then
        for k, v in pairs(manifest.extra) do
            if content[k] == nil then
                content[k] = read_json_doc(read_text, json_port.decode, base_dir, v, "extra." .. tostring(k))
            end
        end
    end

    return content
end

------------------------------------------------------------------
-- 能力与桥接声明式编排（自动拓扑连线，零重复手配）
------------------------------------------------------------------

local function cfg_pick(tbl, ...)
    if type(tbl) ~= "table" then
        return nil
    end
    local n = select("#", ...)
    for i = 1, n do
        local k = select(i, ...)
        if tbl[k] ~= nil then
            return tbl[k]
        end
    end
    return nil
end

local function copy_enable_map(tbl)
    local out = {}
    for k, v in pairs(tbl) do
        if k == "net_sync" and type(v) == "table" and v.transport ~= nil then
            local nc = {}
            for nk, nv in pairs(v) do
                nc[nk] = (nk == "transport") and nv or util.deepcopy(nv)
            end
            out[k] = nc
        else
            out[k] = util.deepcopy(v)
        end
    end
    return out
end

local function resolve_enable_flags(options, content)
    local gc = type(content) == "table" and content.game_config or nil
    local c = content or {}
    local e
    local explicit_base = false
    if options.enable ~= nil then
        if type(options.enable) ~= "table" then
            util.fail("invalid_argument", "runtime options.enable 必须是表或 nil。")
        end
        e = copy_enable_map(options.enable)
        explicit_base = true
    else
        local gc_caps = cfg_pick(gc, "capabilities")
        if type(gc_caps) == "table" then
            e = copy_enable_map(gc_caps)
            explicit_base = true
        end
    end

    if e == nil then
        e = {}
        if c.wallet ~= nil then e.wallet = true end
        if c.inventory ~= nil then e.inventory = true end
        if c.shop ~= nil then e.shop = true; e.wallet = true; e.inventory = true end
        if c.chest ~= nil then e.chest = true; e.wallet = true; e.inventory = true end
        if e.wallet or e.inventory then
            e.transact = true
            e.rules = true
        end
        if c.story_segments ~= nil then e.story = true end
        if c.mud_rooms ~= nil then e.mud = true end
        if c.world_zones ~= nil or c.world_maps ~= nil then e.map = true end
        if c.world_events ~= nil then e.world_events = true end
        if c.battle ~= nil then e.battle = true end
        if c.localization ~= nil then e.localization = true end
        if c.status_effects ~= nil then e.status_effects = true end
        if c.abilities ~= nil then e.abilities = true end
        if c.cards ~= nil then e.cards = true end
    end

    if options.enable_cards == false then
        e.cards = nil
    else
        local card_cfg = options.cards ~= nil and options.cards or (not explicit_base and cfg_pick(gc, "cards", "cardsConfig") or nil)
        if card_cfg ~= nil then
            e.cards = card_cfg
        elseif options.enable_cards == true or (not explicit_base and cfg_pick(gc, "enableCards", "enable_cards")) then
            e.cards = e.cards or true
        end
    end
    if options.enable_turn_queue == false then
        e.turn_queue = nil
    else
        local tq_cfg = options.turn_queue ~= nil and options.turn_queue or (not explicit_base and cfg_pick(gc, "turnQueue", "turn_queue") or nil)
        if tq_cfg ~= nil then
            e.turn_queue = tq_cfg
        elseif options.enable_turn_queue == true or (not explicit_base and cfg_pick(gc, "enableTurnQueue", "enable_turn_queue")) then
            e.turn_queue = e.turn_queue or true
        end
    end

    if options.enable_abilities == false then
        e.abilities = nil
    else
        local ab_cfg = options.abilities ~= nil and options.abilities or (not explicit_base and cfg_pick(gc, "abilities", "abilitiesConfig") or nil)
        if ab_cfg ~= nil then
            e.abilities = ab_cfg
        elseif options.enable_abilities == true or (not explicit_base and cfg_pick(gc, "enableAbilities", "enable_abilities")) then
            e.abilities = e.abilities or true
        end
    end
    if not explicit_base and c.quests ~= nil then e.quests = true end
    if options.enable_simulation == false then
        e.simulation = nil
    else
        local sim_cfg = options.simulation ~= nil and options.simulation or (not explicit_base and cfg_pick(gc, "simulation", "simulationConfig") or nil)
        if sim_cfg ~= nil then
            e.simulation = sim_cfg
        elseif options.enable_simulation == true or (not explicit_base and cfg_pick(gc, "enableSimulation", "enable_simulation")) then
            e.simulation = e.simulation or true
        end
    end
    if options.enable_utility_ai == false then
        e.utility_ai = nil
    else
        local ai_cfg = options.utility_ai ~= nil and options.utility_ai or (not explicit_base and cfg_pick(gc, "utilityAi", "utility_ai") or nil)
        if ai_cfg ~= nil then
            e.utility_ai = ai_cfg
        elseif options.enable_utility_ai == true or (not explicit_base and cfg_pick(gc, "enableUtilityAi", "enable_utility_ai")) then
            e.utility_ai = e.utility_ai or true
        end
    end
    if options.enable_net_sync == false then
        e.net_sync = nil
    else
        local net_cfg = options.net_sync ~= nil and options.net_sync or (not explicit_base and cfg_pick(gc, "netSync", "net_sync") or nil)
        if net_cfg ~= nil then
            e.net_sync = net_cfg
        elseif options.enable_net_sync == true
            or (not explicit_base and cfg_pick(gc, "enableNetSync", "enable_net_sync"))
            or options.net_transport ~= nil then
            e.net_sync = e.net_sync or true
        end
    end
    if options.enable_time_keys == false then
        e.time_keys = nil
        if options.enable_clock == true
            or (not explicit_base and (cfg_pick(gc, "enableClock", "enable_clock") or cfg_pick(gc, "postStorySandboxElapsedYears") ~= nil)) then
            e.clock = true
        end
    elseif options.enable_time_keys == true
        or (not explicit_base and (c.time_keys ~= nil or cfg_pick(gc, "enableTimeKeys", "enable_time_keys"))) then
        e.clock = true
        e.time_keys = true
    elseif options.enable_clock == true
        or (not explicit_base and (cfg_pick(gc, "enableClock", "enable_clock") or cfg_pick(gc, "postStorySandboxElapsedYears") ~= nil)) then
        e.clock = true
    elseif options.enable_clock == false then
        e.clock = nil
    end
    if options.world_event_story_mapping ~= nil then
        e.world_events_story = { mapping = options.world_event_story_mapping }
    elseif not explicit_base and cfg_pick(gc, "worldEventStoryMapping", "world_event_story_mapping") ~= nil then
        e.world_events_story = {
            mapping = cfg_pick(gc, "worldEventStoryMapping", "world_event_story_mapping"),
        }
    end
    return e
end

local function merge_tables(target, src)
    if type(src) ~= "table" then
        return
    end
    for k, v in pairs(src) do
        target[k] = v
    end
end

local function compose_variables(sources)
    local tables = {}
    local resolvers = {}
    for _, src in ipairs(sources) do
        if type(src) == "table" then
            tables[#tables + 1] = src
        elseif type(src) == "function" then
            resolvers[#resolvers + 1] = src
        end
    end
    if #tables == 0 and #resolvers == 0 then
        return nil
    end
    if #tables == 1 and #resolvers == 0 then
        return tables[1]
    end
    if #tables == 0 and #resolvers == 1 then
        return resolvers[1]
    end
    return function(name)
        for i = 1, #tables do
            local v = tables[i][name]
            if v ~= nil then
                return v
            end
        end
        for i = 1, #resolvers do
            local v = resolvers[i](name)
            if v ~= nil then
                return v
            end
        end
        return nil
    end
end

function M.compose_capabilities(options)
    options = options or {}
    if type(options) ~= "table" then
        util.fail("invalid_argument", "runtime.compose_capabilities 需要 options 表或 nil。")
    end
    local content = options.content or {}
    local gc = type(content) == "table" and content.game_config or nil
    local en = resolve_enable_flags(options, content)

    -- 资源依赖传递补齐
    if en.shop or en.chest or (type(en.expression) == "table" and en.expression.effects)
        or en.story_rpg_commands or en.world_events_resources then
        en.wallet = true
        en.inventory = true
        en.transact = true
        en.rules = true
    elseif en.expression or en.transact or en.rules then
        en.wallet = true
        en.inventory = true
        if en.rules then
            en.transact = true
        end
    end
    if en.time_keys then
        en.clock = true
    end

    local caps = {}
    local kits = {}

    -- 基础无前置能力
    if en.clock then
        caps[#caps + 1] = load_cap("clock").def{}
    end
    if en.time_keys then
        caps[#caps + 1] = load_cap("time_keys").def{}
    end
    if en.wallet then
        caps[#caps + 1] = load_cap("wallet").def{}
    end
    if en.inventory then
        caps[#caps + 1] = load_cap("inventory").def{}
    end
    if en.transact then
        caps[#caps + 1] = load_cap("transact").def{}
    end
    if en.rules then
        caps[#caps + 1] = load_cap("rules").def{}
    end
    if en.expression then
        local expr_opts = type(en.expression) == "table" and en.expression
            or { effects = en.rules == true }
        caps[#caps + 1] = load_cap("expression").def(expr_opts)
    end
    if en.shop then
        caps[#caps + 1] = load_cap("shop").def()
    end
    if en.chest then
        caps[#caps + 1] = load_cap("chest").def()
    end
    if en.simulation then
        local sim_opts = type(en.simulation) == "table" and en.simulation or nil
        caps[#caps + 1] = load_cap("simulation").def(sim_opts)
    end
    if en.status_effects then
        caps[#caps + 1] = load_cap("status_effects").def()
    end
    if en.abilities then
        local ab_opts = type(en.abilities) == "table" and en.abilities or nil
        caps[#caps + 1] = load_cap("abilities").def(ab_opts)
    end
    if en.cards then
        local card_opts = {}
        if type(en.cards) == "table" then
            for k, v in pairs(en.cards) do
                card_opts[k] = (k == "random") and v or util.deepcopy(v)
            end
        end
        if card_opts.random == nil and options.random ~= nil then
            card_opts.random = options.random
        end
        caps[#caps + 1] = load_cap("cards").def(card_opts)
    end
    if en.turn_queue then
        local tq_opts = type(en.turn_queue) == "table" and util.deepcopy(en.turn_queue) or nil
        caps[#caps + 1] = load_cap("turn_queue").def(tq_opts)
    end
    if en.localization then
        local loc_opts = type(en.localization) == "table" and en.localization or nil
        caps[#caps + 1] = load_cap("localization").def(loc_opts)
    end
    if en.utility_ai then
        caps[#caps + 1] = load_cap("utility_ai").def()
    end
    if en.net_sync then
        local net_opts = {}
        if type(en.net_sync) == "table" then
            -- 保留 transport 原始引用，避免deepcopy破坏回环自引用与元表方法
            for k, v in pairs(en.net_sync) do
                net_opts[k] = (k == "transport") and v or util.deepcopy(v)
            end
        end
        if options.net_transport ~= nil and net_opts.transport == nil then
            net_opts.transport = options.net_transport
        end
        caps[#caps + 1] = load_cap("net_sync").def(net_opts)
    end
    if en.quests then
        local allow_q_rewards = (en.rules == true)
        if type(en.quests) == "table" and en.quests.allow_rewards ~= nil then
            allow_q_rewards = en.quests.allow_rewards == true
        end
        caps[#caps + 1] = load_cap("quests").def{ allow_rewards = allow_q_rewards }
    end

    -- Story 及其可选扩展桥
    local bridge_defs = {}
    if en.story then
        local predicates = {}
        local commands = {}
        local var_sources = {}

        if type(options.placeholders) == "table" or cfg_pick(gc, "textPlaceholders", "text_placeholders") then
            local ph = {}
            merge_tables(ph, cfg_pick(gc, "textPlaceholders", "text_placeholders"))
            merge_tables(ph, options.placeholders)
            en._placeholders = ph
        end

        if en.time_keys and (en.story_time_keys ~= false) then
            local cap_story_time_keys = load_cap("story_time_keys")
            local tk_kit = cap_story_time_keys.wire()
            kits.story_time_keys = tk_kit
            merge_tables(predicates, tk_kit.predicates)
            merge_tables(commands, tk_kit.commands)
            bridge_defs[#bridge_defs + 1] = cap_story_time_keys.def{ kit = tk_kit }
        end

        if (en.wallet and en.inventory) and (en.story_resources ~= false) then
            local cap_story_resources = load_cap("story_resources")
            local res_effects = en.rules == true
            local sr_kit = cap_story_resources.wire{ effects = res_effects }
            kits.story_resources = sr_kit
            merge_tables(predicates, sr_kit.predicates)
            merge_tables(commands, sr_kit.commands)
            var_sources[#var_sources + 1] = sr_kit.variables
            bridge_defs[#bridge_defs + 1] = cap_story_resources.def{ effects = res_effects, kit = sr_kit }
        end

        if en.rules and (en.story_rpg_commands ~= false)
            and (en.story_rpg_commands == true or type(en.story_rpg_commands) == "table" or options.default_currency ~= nil or cfg_pick(gc, "defaultCurrency", "default_currency") ~= nil) then
            local cap_story_rpg_commands = load_cap("story_rpg_commands")
            local rpg_opts = type(en.story_rpg_commands) == "table" and util.deepcopy(en.story_rpg_commands) or {}
            if rpg_opts.default_currency == nil then
                rpg_opts.default_currency = options.default_currency or cfg_pick(gc, "defaultCurrency", "default_currency")
            end
            local rpg_kit = cap_story_rpg_commands.wire(rpg_opts)
            kits.story_rpg_commands = rpg_kit
            merge_tables(commands, rpg_kit.commands)
            bridge_defs[#bridge_defs + 1] = cap_story_rpg_commands.def{ kit = rpg_kit }
        end

        if en.quests and (en.story_quests ~= false) then
            local cap_story_quests = load_cap("story_quests")
            local sq_kit = cap_story_quests.wire()
            kits.story_quests = sq_kit
            merge_tables(predicates, sq_kit.predicates)
            merge_tables(commands, sq_kit.commands)
            bridge_defs[#bridge_defs + 1] = cap_story_quests.def{ kit = sq_kit }
        end

        if type(options.predicates) == "table" then
            merge_tables(predicates, options.predicates)
        end
        if type(options.commands) == "table" then
            merge_tables(commands, options.commands)
        end
        if options.variables ~= nil then
            var_sources[#var_sources + 1] = options.variables
        end

        local story_opts = {}
        if type(en.story) == "table" then
            for k, v in pairs(en.story) do
                story_opts[k] = v
            end
        end
        if story_opts.step_budget == nil and options.step_budget ~= nil then
            story_opts.step_budget = options.step_budget
        end
        if story_opts.placeholders == nil and en._placeholders ~= nil then
            story_opts.placeholders = en._placeholders
        end
        if next(predicates) ~= nil then
            story_opts.predicates = predicates
        end
        if next(commands) ~= nil then
            story_opts.commands = commands
        end
        local merged_vars = compose_variables(var_sources)
        if merged_vars ~= nil then
            story_opts.variables = merged_vars
        end
        caps[#caps + 1] = load_cap("story").def(story_opts)
    end

    -- MUD 及其可选扩展桥
    if en.mud then
        local mud_opts = {}
        if type(en.mud) == "table" then
            for k, v in pairs(en.mud) do
                mud_opts[k] = v
            end
        end
        if mud_opts.initial_room_id == nil then
            mud_opts.initial_room_id = options.initial_room_id
                or cfg_pick(gc, "initialMudRoomId", "initial_mud_room_id")
        end

        if en.story and (en.mud_story ~= false) then
            local cap_mud_story = load_cap("mud_story")
            local ms_kit = cap_mud_story.wire()
            kits.mud_story = ms_kit
            mud_opts.story_kit = ms_kit
            bridge_defs[#bridge_defs + 1] = cap_mud_story.def{ kit = ms_kit }
        end
        if en.clock and (en.mud_clock ~= false) then
            local cap_mud_clock = load_cap("mud_clock")
            local mc_kit = cap_mud_clock.wire()
            kits.mud_clock = mc_kit
            mud_opts.clock_kit = mc_kit
            bridge_defs[#bridge_defs + 1] = cap_mud_clock.def{ kit = mc_kit }
        end
        if en.rules and (en.mud_resources ~= false) then
            local cap_mud_resources = load_cap("mud_resources")
            local mr_kit = cap_mud_resources.wire{ effects = true }
            kits.mud_resources = mr_kit
            mud_opts.resources_kit = mr_kit
            bridge_defs[#bridge_defs + 1] = cap_mud_resources.def{ effects = true, kit = mr_kit }
        end
        if en.time_keys and (en.mud_time_keys ~= false) then
            local cap_mud_time_keys = load_cap("mud_time_keys")
            local mtk_kit = cap_mud_time_keys.wire()
            kits.mud_time_keys = mtk_kit
            mud_opts.time_keys_kit = mtk_kit
            bridge_defs[#bridge_defs + 1] = cap_mud_time_keys.def{ kit = mtk_kit }
        end

        caps[#caps + 1] = load_cap("mud").def(mud_opts)
    end

    -- Map 及其可选扩展桥
    if en.map then
        local map_opts = {}
        if type(en.map) == "table" then
            for k, v in pairs(en.map) do
                map_opts[k] = v
            end
        end
        if map_opts.initial_zone_id == nil then
            map_opts.initial_zone_id = options.initial_zone_id
                or cfg_pick(gc, "initialZoneId", "initial_zone_id")
        end
        if en.clock and (en.map_clock ~= false) then
            local cap_map_clock = load_cap("map_clock")
            local mapc_kit = cap_map_clock.wire()
            kits.map_clock = mapc_kit
            map_opts.clock_kit = mapc_kit
            bridge_defs[#bridge_defs + 1] = cap_map_clock.def{ kit = mapc_kit }
        end
        if en.mud and (en.map_mud ~= false) then
            local cap_map_mud = load_cap("map_mud")
            local mapm_kit = cap_map_mud.wire()
            kits.map_mud = mapm_kit
            map_opts.mud_kit = mapm_kit
            bridge_defs[#bridge_defs + 1] = cap_map_mud.def{ kit = mapm_kit }
        end
        caps[#caps + 1] = load_cap("map").def(map_opts)
    end

    -- World Events 及其可选桥接
    if en.world_events then
        local we_opts = {}
        if type(en.world_events) == "table" then
            for k, v in pairs(en.world_events) do
                we_opts[k] = (k == "random") and v or util.deepcopy(v)
            end
        end
        if we_opts.random == nil and options.random ~= nil then
            we_opts.random = options.random
        end
        caps[#caps + 1] = load_cap("world_events").def(we_opts)

        if en.story and en.world_events_story then
            local wes_mapping = type(en.world_events_story) == "table" and en.world_events_story.mapping or {}
            bridge_defs[#bridge_defs + 1] = load_cap("world_events_story").def{ mapping = wes_mapping }
        end
        if en.rules and (en.world_events_resources ~= false) then
            local cap_world_events_resources = load_cap("world_events_resources")
            local wer_kit = cap_world_events_resources.wire{ effects = true }
            kits.world_events_resources = wer_kit
            bridge_defs[#bridge_defs + 1] = cap_world_events_resources.def{ effects = true, kit = wer_kit }
        end
        if en.mud and (en.mud_world_events ~= false) then
            local cap_mud_world_events = load_cap("mud_world_events")
            local mwe_kit = cap_mud_world_events.wire()
            kits.mud_world_events = mwe_kit
            bridge_defs[#bridge_defs + 1] = cap_mud_world_events.def{ kit = mwe_kit }
        end
    end

    -- Battle
    if en.battle then
        caps[#caps + 1] = load_cap("battle")
    end

    -- Map ↔ World Events 桥接（显式配置 map_world_events 或开启）
    if en.map and en.world_events and en.map_world_events then
        local mwe_opts = type(en.map_world_events) == "table" and en.map_world_events or nil
        bridge_defs[#bridge_defs + 1] = load_cap("map_world_events").def(mwe_opts)
    end

    -- 桥定义排在末端注册（capability 依赖拓扑自动排序的显式清晰序）
    for _, bdef in ipairs(bridge_defs) do
        caps[#caps + 1] = bdef
    end

    -- 追加用户自定义附加能力
    if type(options.extra_capabilities) == "table" then
        for _, extra in ipairs(options.extra_capabilities) do
            caps[#caps + 1] = extra
        end
    end

    return caps, kits
end

------------------------------------------------------------------
-- 版本化存档迁移管线（在 multi.restore 严格校验前把旧存档升级至当前格式与节版本）
------------------------------------------------------------------

local MAX_MIGRATION_HOPS = 64

local function apply_step_table(steps, from_ver, arg1, arg2)
    local step = steps[from_ver]
    if step == nil then
        return nil, nil
    end
    if type(step) == "function" then
        return step(arg1, arg2), from_ver + 1
    elseif type(step) == "table" and type(step.up) == "function" then
        local to_ver = step.to_version or (from_ver + 1)
        return step.up(arg1, arg2), to_ver
    end
    util.fail("invalid_argument", "迁移步骤必须是函数或 {to_version, up=fn} 表。")
end

function M.migrate_record(record, migrations)
    if type(record) ~= "table" then
        util.fail("save_invalid", "存档 record 必须是表，实际 " .. type(record) .. "。")
    end
    if migrations == nil then
        return util.deepcopy(record)
    end
    if type(migrations) ~= "table" then
        util.fail("invalid_argument", "runtime migrations 必须是表或 nil。")
    end

    local out = util.deepcopy(record)
    local target_format_ver = migrations.target_version or 1

    if type(migrations.format) == "table" then
        local hops = 0
        while out.version ~= target_format_ver do
            hops = hops + 1
            if hops > MAX_MIGRATION_HOPS then
                util.fail("save_invalid", "存档格式迁移步数超限（疑似环路），目标版本 " .. tostring(target_format_ver) .. "。")
            end
            local cur_ver = out.version
            local next_rec, to_ver = apply_step_table(migrations.format, cur_ver, out)
            if next_rec == nil then
                break
            end
            if type(next_rec) ~= "table" then
                util.fail("save_invalid", "存档格式迁移步骤必须返回 record 表。")
            end
            out = next_rec
            if out.version == nil then
                out.version = to_ver
            end
            if out.version == cur_ver then
                util.fail("save_invalid", "存档格式迁移步骤未推进版本号：" .. tostring(cur_ver))
            end
        end
    end

    if type(migrations.sections) == "table" and type(out.sections) == "table" then
        local targets = migrations.section_versions or {}
        for sec_name, steps in pairs(migrations.sections) do
            local sec = out.sections[sec_name]
            if type(sec) == "table" and type(steps) == "table" then
                local sec_target = targets[sec_name] or 1
                local hops = 0
                while sec.version ~= sec_target do
                    hops = hops + 1
                    if hops > MAX_MIGRATION_HOPS then
                        util.fail("save_invalid", string.format("节「%s」迁移步数超限。", sec_name))
                    end
                    local cur_sec_ver = sec.version
                    local next_data, to_ver = apply_step_table(steps, cur_sec_ver, sec.data, out)
                    if next_data == nil then
                        break
                    end
                    if type(next_data) ~= "table" then
                        util.fail("save_invalid", string.format("节「%s」迁移步骤必须返回 data 表。", sec_name))
                    end
                    sec.data = next_data
                    sec.version = to_ver
                    if sec.version == cur_sec_ver then
                        util.fail("save_invalid", string.format("节「%s」迁移步骤未推进版本号。", sec_name))
                    end
                end
            end
        end
    end

    return out
end

------------------------------------------------------------------
-- Host Runtime 实例工厂（会话管理 / 存读盘 / 事件监听 / drain）
------------------------------------------------------------------

local function opt_or(preferred, fallback)
    if preferred ~= nil then
        return preferred
    end
    return fallback
end

local RUNTIME_OPT_KEYS = {
    game_id = true,
    content = true,
    content_source = true,
    manifest = true,
    persistence = true,
    save_format = true,
    json = true,
    log = true,
    random = true,
    listeners = true,
    enable = true,
    placeholders = true,
    default_currency = true,
    step_budget = true,
    initial_room_id = true,
    initial_zone_id = true,
    enable_clock = true,
    enable_time_keys = true,
    enable_simulation = true,
    simulation = true,
    enable_utility_ai = true,
    utility_ai = true,
    enable_net_sync = true,
    net_sync = true,
    net_transport = true,
    enable_abilities = true,
    abilities = true,
    enable_cards = true,
    cards = true,
    enable_turn_queue = true,
    turn_queue = true,
    migrations = true,
    world_event_story_mapping = true,
    predicates = true,
    commands = true,
    variables = true,
    extra_capabilities = true,
}

function M.new_runtime(options)
    if options ~= nil and type(options) ~= "table" then
        util.fail("invalid_argument", "runtime.new_runtime 需要 options 表，实际 " .. type(options))
    end
    options = options or {}
    for k in pairs(options) do
        if not RUNTIME_OPT_KEYS[k] then
            util.fail("invalid_argument", "runtime.new_runtime 含未知选项：" .. tostring(k))
        end
    end

    local json_port = normalize_json(options.json)
    local base_content
    if options.content ~= nil then
        base_content = util.deepcopy(options.content)
    elseif options.content_source ~= nil then
        base_content = M.load_content(options.content_source, options.manifest)
    else
        base_content = {}
    end

    local gc = type(base_content) == "table" and base_content.game_config or nil
    local default_game_id = options.game_id or cfg_pick(gc, "gameId", "game_id") or "default_game"
    util.expect(util.is_nonempty_string(default_game_id), "runtime game_id 必须是非空字符串。")

    local save_format = options.save_format or "json"
    if save_format ~= "json" and save_format ~= "table" then
        util.fail("invalid_argument", "runtime save_format 仅支持 'json' 或 'table'。")
    end

    local persistence = options.persistence
    if persistence ~= nil then
        if type(persistence) ~= "table"
            or type(persistence.save) ~= "function"
            or type(persistence.load) ~= "function" then
            util.fail("invalid_argument",
                "runtime persistence 必须是含 save(slot, data) 与 load(slot) 函数的表。")
        end
    end

    local persistent_listeners = {}
    if type(options.listeners) == "table" then
        for i, fn in ipairs(options.listeners) do
            util.expect(type(fn) == "function",
                "runtime listeners[" .. tostring(i) .. "] 必须是函数。")
            persistent_listeners[i] = fn
        end
    end

    local active_game = nil
    local rt = {}

    local function dispatch_listeners(ev, payload)
        for i = 1, #persistent_listeners do
            persistent_listeners[i](ev, payload)
        end
    end

    local function build_compose_opts(override)
        override = override or {}
        local content = override.content ~= nil and util.deepcopy(override.content) or util.deepcopy(base_content)
        local compose_opts = {
            content = content,
            enable = override.enable or options.enable,
            placeholders = override.placeholders or options.placeholders,
            default_currency = override.default_currency or options.default_currency,
            step_budget = override.step_budget or options.step_budget,
            initial_room_id = override.initial_room_id or options.initial_room_id,
            initial_zone_id = override.initial_zone_id or options.initial_zone_id,
            enable_clock = opt_or(override.enable_clock, options.enable_clock),
            enable_time_keys = opt_or(override.enable_time_keys, options.enable_time_keys),
            enable_simulation = opt_or(override.enable_simulation, options.enable_simulation),
            simulation = opt_or(override.simulation, options.simulation),
            enable_utility_ai = opt_or(override.enable_utility_ai, options.enable_utility_ai),
            utility_ai = opt_or(override.utility_ai, options.utility_ai),
            enable_net_sync = opt_or(override.enable_net_sync, options.enable_net_sync),
            net_sync = opt_or(override.net_sync, options.net_sync),
            net_transport = opt_or(override.net_transport, options.net_transport),
            enable_abilities = opt_or(override.enable_abilities, options.enable_abilities),
            abilities = opt_or(override.abilities, options.abilities),
            enable_cards = opt_or(override.enable_cards, options.enable_cards),
            cards = opt_or(override.cards, options.cards),
            enable_turn_queue = opt_or(override.enable_turn_queue, options.enable_turn_queue),
            turn_queue = opt_or(override.turn_queue, options.turn_queue),
            world_event_story_mapping = override.world_event_story_mapping or options.world_event_story_mapping,
            predicates = override.predicates or options.predicates,
            commands = override.commands or options.commands,
            variables = override.variables or options.variables,
            random = override.random or options.random,
            extra_capabilities = override.extra_capabilities or options.extra_capabilities,
        }
        return compose_opts, content
    end

    function rt.new_game(self_or_opts, maybe_opts)
        local override = (self_or_opts == rt) and maybe_opts or self_or_opts
        override = override or {}
        local compose_opts, content = build_compose_opts(override)
        local caps = M.compose_capabilities(compose_opts)
        local game_id = override.game_id or default_game_id
        local next_game = multi.new_game{
            game_id = game_id,
            capabilities = caps,
            content = content,
            log = override.log or options.log,
            listeners = { dispatch_listeners },
        }
        local prior = active_game
        active_game = next_game
        if prior ~= nil then
            prior:shutdown()
        end
        return active_game
    end

    function rt.restore(self_or_rec, maybe_rec, maybe_opts)
        local record, override
        if self_or_rec == rt then
            record, override = maybe_rec, maybe_opts
        else
            record, override = self_or_rec, maybe_rec
        end
        override = override or {}
        local compose_opts, content = build_compose_opts(override)
        local caps = M.compose_capabilities(compose_opts)
        local migrations = override.migrations or options.migrations
        local target_record = (migrations ~= nil and type(record) == "table")
            and M.migrate_record(record, migrations) or record
        local next_game = multi.restore(target_record, {
            game_id = override.game_id or default_game_id,
            capabilities = caps,
            content = content,
            log = override.log or options.log,
            listeners = { dispatch_listeners },
        })
        local prior = active_game
        active_game = next_game
        if prior ~= nil then
            prior:shutdown()
        end
        return active_game
    end

    function rt.save_record(self_or_nil)
        if active_game == nil then
            util.fail("invalid_argument", "runtime 当前没有活动会话，无法保存。")
        end
        return active_game:save()
    end

    function rt.restore_record(self_or_rec, maybe_rec, maybe_opts)
        if self_or_rec == rt then
            return rt.restore(rt, maybe_rec, maybe_opts)
        end
        return rt.restore(rt, self_or_rec, maybe_rec)
    end

    function rt.save(self_or_slot, maybe_slot)
        local slot = (self_or_slot == rt) and maybe_slot or self_or_slot
        if persistence == nil then
            util.fail("invalid_argument", "runtime 未配置 persistence 端口，无法 save(slot)。")
        end
        if not util.is_nonempty_string(slot) then
            util.fail("invalid_argument", "save(slot) 的 slot 必须是非空字符串。")
        end
        local record = rt.save_record()
        local payload = (save_format == "json") and json_port.encode(record) or record
        local ok = persistence.save(slot, payload)
        if ok == false then
            util.fail("save_failed", "持久化保存失败（slot=" .. tostring(slot) .. "）。")
        end
        return true
    end

    function rt.load(self_or_slot, maybe_slot, maybe_opts)
        local slot, override
        if self_or_slot == rt then
            slot, override = maybe_slot, maybe_opts
        else
            slot, override = self_or_slot, maybe_slot
        end
        if persistence == nil then
            util.fail("invalid_argument", "runtime 未配置 persistence 端口，无法 load(slot)。")
        end
        if not util.is_nonempty_string(slot) then
            util.fail("invalid_argument", "load(slot) 的 slot 必须是非空字符串。")
        end
        local raw = persistence.load(slot)
        if raw == nil then
            util.fail("save_not_found", "存档槽位不存在或为空：" .. slot)
        end
        local record
        if type(raw) == "string" then
            local ok, decoded
            if json_port.decode == json_codec.decode then
                ok, decoded = pcall(json_port.decode, raw, { reject_duplicate_keys = true })
            else
                ok, decoded = pcall(json_port.decode, raw)
            end
            if not ok or type(decoded) ~= "table" then
                util.fail("save_invalid", "存档 JSON 解析失败（slot=" .. slot .. "）："
                    .. tostring(type(decoded) == "table" and decoded.message or decoded))
            end
            record = decoded
        elseif type(raw) == "table" then
            record = raw
        else
            util.fail("save_invalid", "存档负载类型非法，期望 JSON 字符串或表，实际 " .. type(raw))
        end
        return rt.restore(rt, record, override)
    end

    function rt.has_save(self_or_slot, maybe_slot)
        local slot = (self_or_slot == rt) and maybe_slot or self_or_slot
        if persistence == nil or not util.is_nonempty_string(slot) then
            return false
        end
        if type(persistence.exists) == "function" then
            return persistence.exists(slot) == true
        end
        return persistence.load(slot) ~= nil
    end

    function rt.try_load(self_or_slot, maybe_slot, maybe_opts)
        local slot, override
        if self_or_slot == rt then
            slot, override = maybe_slot, maybe_opts
        else
            slot, override = self_or_slot, maybe_slot
        end
        if persistence == nil or not util.is_nonempty_string(slot) then
            return nil, nil
        end
        if type(persistence.exists) == "function" and persistence.exists(slot) ~= true then
            return nil, nil
        end
        local ok, game_or_err = pcall(rt.load, rt, slot, override)
        if not ok then
            if type(game_or_err) == "table" and game_or_err.code == "save_not_found" then
                return nil, nil
            end
            return nil, game_or_err
        end
        return game_or_err, nil
    end

    function rt.delete_save(self_or_slot, maybe_slot)
        local slot = (self_or_slot == rt) and maybe_slot or self_or_slot
        if persistence == nil or type(persistence.delete) ~= "function" then
            util.fail("invalid_argument", "persistence 端口不支持 delete(slot)。")
        end
        return persistence.delete(slot)
    end

    function rt.game()
        return active_game
    end

    function rt.has_capability(self_or_name, maybe_name)
        local name = (self_or_name == rt) and maybe_name or self_or_name
        if active_game == nil then
            return false
        end
        local ok = pcall(active_game.capability, active_game, name)
        return ok
    end

    function rt.try_capability(self_or_name, maybe_name)
        local name = (self_or_name == rt) and maybe_name or self_or_name
        if active_game == nil then
            return nil
        end
        local ok, cap = pcall(active_game.capability, active_game, name)
        if not ok then
            return nil
        end
        return cap
    end

    function rt.capability(self_or_name, maybe_name)
        local name = (self_or_name == rt) and maybe_name or self_or_name
        if active_game == nil then
            util.fail("invalid_argument", "runtime 当前没有活动会话。")
        end
        return active_game:capability(name)
    end

    function rt.on_event(self_or_fn, maybe_fn)
        local fn = (self_or_fn == rt) and maybe_fn or self_or_fn
        util.expect(type(fn) == "function", "runtime.on_event 需要回调函数。")
        persistent_listeners[#persistent_listeners + 1] = fn
    end

    function rt.drain_pending()
        local summary = {}
        local stk = rt.try_capability(rt, "story_time_keys")
        if stk ~= nil then
            summary.story_time_keys = stk:drain()
        end
        local wes = rt.try_capability(rt, "world_events_story")
        if wes ~= nil then
            summary.world_events_story = wes:drain()
        end
        return summary
    end

    function rt.shutdown()
        local prior = active_game
        active_game = nil
        if prior ~= nil then
            prior:shutdown()
        end
    end

    return rt
end

return M
