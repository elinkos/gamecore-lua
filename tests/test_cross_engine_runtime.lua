-- tests/test_cross_engine_runtime.lua -- 跨引擎宿主门面、JSON 编解码、RPG 命令桥与多引擎适配器验收。

local H = require("tests.helpers")
local util = require("kernel.util")

local source_info = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source_info:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT_DIR = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."

local function read_source(rel_path)
    if type(READER) == "table" and type(READER.read) == "function" then
        return READER.read(rel_path)
    end
    local f = io.open(ROOT_DIR .. "/" .. rel_path, "r")
    if not f then
        error("读取源码失败: " .. rel_path)
    end
    local txt = f:read("*a")
    f:close()
    return txt
end

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function assert_clean_kernel_file(rel_path, allowed_requires)
    local src = read_source(rel_path)
    for mod in src:gmatch('require%(%s*"([%w%._]+)"%s*%)') do
        if allowed_requires then
            local ok = false
            for _, a in ipairs(allowed_requires) do
                if mod == a then ok = true; break end
            end
            H.truthy(ok, rel_path .. " 不得越界 require: " .. mod)
        end
        for _, leg in ipairs(FORBIDDEN_LEGACY) do
            H.neq(leg, mod, rel_path .. " 不得依赖 legacy 模块 " .. leg)
        end
    end
    for _, banned in ipairs({ "loadstring", "dofile", "io.", "os.", "debug.", "sys.", "love.", "vmath.", "gui." }) do
        H.falsy(src:find(banned, 1, true) ~= nil, rel_path .. " 不得含引擎/IO 通道: " .. banned)
    end
end

------------------------------------------------------------------
-- 1. 静态隔离与时钟跨版本大数提示修复验证
------------------------------------------------------------------

H.test("[跨引擎] 静态隔离：json / story_rpg_commands / runtime 零 legacy 与零引擎 API", function()
    assert_clean_kernel_file("kernel/multi/json.lua", { "kernel.util" })
    assert_clean_kernel_file("kernel/multi/story_rpg_commands.lua", {
        "kernel.util", "kernel.multi.session_state", "kernel.multi.resources.txn_gate",
    })
    assert_clean_kernel_file("kernel/multi/runtime.lua")
    local rt_src = read_source("kernel/multi/runtime.lua")
    for mod in rt_src:gmatch('require%(%s*"([%w%._]+)"%s*%)') do
        H.truthy(mod:sub(1, 7) == "kernel.", "runtime.lua 仅允许 require kernel.* 模块: " .. mod)
    end

    for _, k in ipairs(FORBIDDEN_LEGACY) do
        package.loaded[k] = nil
    end
    package.loaded["kernel.multi.runtime"] = nil
    package.loaded["kernel.multi.json"] = nil
    package.loaded["kernel.multi.story_rpg_commands"] = nil

    local rt_mod = require("kernel.multi.runtime")
    H.truthy(type(rt_mod.new_runtime) == "function", "加载 runtime 模块成功")
    for _, k in ipairs(FORBIDDEN_LEGACY) do
        H.eq(nil, package.loaded[k], "加载 multi/runtime 后不得加载 legacy 模块 " .. k)
    end
end)

H.test("[跨版本] clock 与 multi/clock year 越界错误含 '≥1'（兼容 Lua 5.1..5.5）", function()
    local clock_legacy = require("kernel.clock")
    local e1 = H.expect_error_code("save_invalid", clock_legacy.from_record,
        { year = 0, month = 1, day = 1, time_slot = 4 })
    H.contains({ e1.message }, "≥1", "legacy clock.year 范围文案含 ≥1")

    local multi = require("kernel.multi.game")
    local multi_clock = require("kernel.multi.clock")
    local g = multi.new_game{ game_id = "clk-fix", capabilities = { multi_clock.def{} } }
    local rec = g:save()
    rec.sections.clock.data.year = 1.5
    local e2 = H.expect_error_code("save_invalid", multi.restore, rec, { capabilities = { multi_clock.def{} } })
    H.contains({ e2.message }, "clock.year", "multi/clock 坏档消息含字段名")
    H.contains({ e2.message }, "≥1", "multi/clock year 范围文案含 ≥1")
end)

------------------------------------------------------------------
-- 2. Pure-Lua RFC 8259 JSON 编解码
------------------------------------------------------------------

H.test("[JSON] 确定性键序、整数/浮点归一、UTF-8 与代理对编解码、边界与拒绝矩阵", function()
    local json = require("kernel.multi.json")

    local obj = { b = 2, a = 1, arr = { true, false, "中文\"换行\n\t", 3.5 }, empty = {} }
    local encoded = json.encode(obj)
    H.eq('{"a":1,"arr":[true,false,"中文\\"换行\\n\\t",3.5],"b":2,"empty":{}}', encoded,
        "对象按字节序编码")

    -- Lua 5.3/5.4/5.5 下整值浮点（例如 10 / 2 -> 5.0）不得输出 5.0
    local whole_float = 10 / 2
    H.eq('{"v":5}', json.encode({ v = whole_float }), "整值浮点按无小数整数序列化")
    H.eq("0", json.encode(-0.0), "负零归一为 0")

    local decoded = json.decode(encoded)
    H.eq(1, decoded.a)
    H.eq(2, decoded.b)
    H.eq("中文\"换行\n\t", decoded.arr[3])
    H.eq(3.5, decoded.arr[4])

    -- \uXXXX 与 UTF-16 代理对 😀 (U+1F600 = \uD83D\uDE00)
    local emoji = json.decode('{"msg":"Hi \\u4E2D\\u6587 \\uD83D\\uDE00"}')
    H.eq("Hi 中文 \240\159\152\128", emoji.msg, "正确解码 BMP 与 UTF-16 代理对")

    -- 拒绝循环表、NaN/Inf、稀疏数组、混合表、非法语法
    local cyc = {}
    cyc.self = cyc
    H.expect_error_code("invalid_argument", json.encode, cyc)
    H.expect_error_code("invalid_argument", json.encode, { x = 0 / 0 })
    H.expect_error_code("invalid_argument", json.encode, { x = math.huge })
    H.expect_error_code("invalid_argument", json.encode, { [1] = "a", [3] = "c" })
    H.expect_error_code("invalid_argument", json.encode, { [1] = "a", k = "v" })

    H.expect_error_code("invalid_argument", json.decode, '{"a":01}')
    H.expect_error_code("invalid_argument", json.decode, '{"a":1.}')
    H.expect_error_code("invalid_argument", json.decode, '[1,2,]')
    H.expect_error_code("invalid_argument", json.decode, '{"a":"\\uD83D"}')
    H.expect_error_code("invalid_argument", json.decode, '{"a":1} trailing')
end)

------------------------------------------------------------------
-- 3. story_rpg_commands 具名命令桥 + 事务回执恢复
------------------------------------------------------------------

H.test("[RPG命令桥] item/cost_item/get_money/cost_money/give_currency/cost_currency 全流程与恢复", function()
    local multi = require("kernel.multi.game")
    local story = require("kernel.multi.story")
    local wallet = require("kernel.multi.resources.wallet")
    local inventory = require("kernel.multi.resources.inventory")
    local transact = require("kernel.multi.resources.transact")
    local rules = require("kernel.multi.resources.rules")
    local story_res = require("kernel.multi.story_resources")
    local rpg_cmd = require("kernel.multi.story_rpg_commands")

    local doc = {
        version = 1,
        segments = {
            {
                name = "quest_reward",
                steps = {
                    { kind = "command", name = "item", args = { "herb", 2 } },
                    { kind = "command", name = "get_money", args = { 50 } },
                    { kind = "command", name = "give_currency", args = { "gem", 3 } },
                    { kind = "command", name = "cost_item", args = { "herb", 1 } },
                    { kind = "command", name = "cost_money", args = { 20 } },
                    { kind = "command", name = "cost_currency", args = { "gem", 1 } },
                    { kind = "dialogue", speaker = "npc", text = "结算完毕" },
                },
            },
            {
                name = "fail_branch",
                steps = {
                    { kind = "command", name = "cost_money", args = { 9999 } },
                    { kind = "dialogue", speaker = "npc", text = "不该到达" },
                },
            },
        },
    }
    local content = {
        story_segments = doc,
        wallet = { currencies = { gold = 10, gem = 0 } },
        inventory = { items = { herb = { name = "草药" } } },
    }

    local sr_kit = story_res.wire{ effects = true }
    local rpg_kit = rpg_cmd.wire{ default_currency = "gold" }
    local cmds = {}
    for k, v in pairs(sr_kit.commands) do cmds[k] = v end
    for k, v in pairs(rpg_kit.commands) do cmds[k] = v end

    local game = multi.new_game{
        game_id = "rpg-cmd-1",
        capabilities = {
            story.def{ predicates = sr_kit.predicates, variables = sr_kit.variables, commands = cmds },
            wallet.def(), inventory.def(), transact.def(), rules.def(),
            story_res.def{ effects = true, kit = sr_kit },
            rpg_cmd.def{ kit = rpg_kit },
        },
        content = content,
    }

    local st = game:capability("story")
    local r = st:start("quest_reward")
    H.eq("prompt", r.status)
    st:reply(r.prompt.prompt_id)

    H.eq(1, game:capability("inventory"):count("herb"), "草药 +2 -1 = 1")
    H.eq(40, game:capability("wallet"):balance("gold"), "金币 10 +50 -20 = 40")
    H.eq(2, game:capability("wallet"):balance("gem"), "宝石 0 +3 -1 = 2")

    -- 资源不足阻塞并原地停留
    H.expect_error_code("story_command_blocked", st.start, st, "fail_branch")
    H.eq(40, game:capability("wallet"):balance("gold"), "失败后余额零改动")

    -- 无 default_currency 时 1 参 get_money 拒绝对 2 参放行
    local no_def_kit = rpg_cmd.wire()
    local no_def_cmds = { get_money = no_def_kit.commands.get_money }
    local doc2 = {
        version = 1,
        segments = {
            { name = "one_arg", steps = { { kind = "command", name = "get_money", args = { 10 } } } },
            { name = "two_arg", steps = { { kind = "command", name = "get_money", args = { 10, "silver" } } } },
        },
    }
    local g2 = multi.new_game{
        game_id = "rpg-cmd-nodef",
        capabilities = {
            story.def{ commands = no_def_cmds },
            wallet.def(), inventory.def(), transact.def(), rules.def(),
            rpg_cmd.def{ kit = no_def_kit },
        },
        content = { story_segments = doc2, wallet = { currencies = { silver = 5 } }, inventory = { items = {} } },
    }
    g2:capability("story"):start("two_arg")
    H.eq(15, g2:capability("wallet"):balance("silver"), "显式 2 参跨币种正常入账")
    H.expect_error_code("invalid_argument", g2:capability("story").start, g2:capability("story"), "one_arg")

    -- 通知抛错恢复恰一次
    local crash_on_wallet = true
    local sr_k3 = story_res.wire{ effects = true }
    local rpg_k3 = rpg_cmd.wire{ default_currency = "gold" }
    local g3 = multi.new_game{
        game_id = "rpg-cmd-once",
        capabilities = {
            story.def{ predicates = sr_k3.predicates, variables = sr_k3.variables, commands = rpg_k3.commands },
            wallet.def(), inventory.def(), transact.def(), rules.def(),
            story_res.def{ effects = true, kit = sr_k3 },
            rpg_cmd.def{ kit = rpg_k3 },
        },
        content = content,
        listeners = {
            function(ev)
                if ev == "wallet_changed" and crash_on_wallet then
                    crash_on_wallet = false
                    error("ui_notify_boom")
                end
            end,
        },
    }
    local st3 = g3:capability("story")
    local ok = pcall(st3.start, st3, "quest_reward")
    H.falsy(ok, "通知异常冒泡")
    H.eq(2, g3:capability("inventory"):count("herb"), "步骤 1 草药已落账 2")
    H.eq(60, g3:capability("wallet"):balance("gold"), "步骤 2 get_money(50) 在通知抛错前已提交，不回滚")
    local done = st3:resume()
    H.eq("prompt", done.status)
    st3:reply(done.prompt.prompt_id)
    H.eq(1, g3:capability("inventory"):count("herb"), "草药最终 2-1=1")
    H.eq(40, g3:capability("wallet"):balance("gold"), "金币最终 10+50-20=40，步骤 2 恢复未重放")
end)

------------------------------------------------------------------
-- 4. Runtime 多文件 Content 加载、能力自动编排、跨引擎适配器集成
------------------------------------------------------------------

local function make_sample_files(prefix)
    local json = require("kernel.multi.json")
    local pfx = prefix or ""
    return {
        [pfx .. "game-config.json"] = json.encode({
            version = 1,
            gameId = "cross_engine_demo",
            defaultCurrency = "coin",
            initialMudRoomId = "town_square",
            initialZoneId = "zone_north",
            textPlaceholders = { HERO = "行者" },
            storyFiles = { "story/part1.json", "story/part2.json" },
            mudRoomsFile = "mud-rooms.json",
            worldZonesFile = "world-zones.json",
            worldMapsFile = "world-maps.json",
            walletFile = "wallet.json",
            inventoryFile = "inventory.json",
            shopFile = "shop.json",
            worldEventsFile = "world-events.json",
            worldEventStoryMapping = { ev_festival = "festival_seg" },
            capabilities = {
                clock = true,
                time_keys = true,
                wallet = true,
                inventory = true,
                transact = true,
                rules = true,
                expression = { effects = true },
                shop = true,
                story = true,
                story_rpg_commands = true,
                mud = true,
                map = true,
                world_events = true,
                world_events_story = { mapping = { ev_festival = "festival_seg" } },
                world_events_resources = true,
                mud_world_events = true,
                battle = true,
            },
        }),
        [pfx .. "story/part1.json"] = json.encode({
            version = 1,
            segments = {
                {
                    name = "intro",
                    steps = {
                        { kind = "dialogue", speaker = "向导", text = "欢迎来到边城，$HERO$。" },
                        { kind = "command", name = "item", args = { "bread", 2 } },
                        { kind = "command", name = "get_money", args = { 30 } },
                    },
                },
            },
        }),
        [pfx .. "story/part2.json"] = json.encode({
            version = 1,
            segments = {
                {
                    name = "festival_seg",
                    steps = {
                        { kind = "dialogue", speaker = "镇长", text = "庆典开启！" },
                        { kind = "command", name = "set_flag", args = { "festival_seen" } },
                    },
                },
            },
        }),
        [pfx .. "mud-rooms.json"] = json.encode({
            {
                id = "town_square",
                name = "镇中广场",
                description = "青石铺就的广场。",
                exits = {
                    { direction = "east", targetRoomId = "market", label = "集市" },
                },
                interactables = {
                    {
                        id = "talk_guide",
                        name = "与向导交谈",
                        command = "talk",
                        description = "向导在此等候。",
                        flow = { type = "story", targetId = "intro" },
                        execution = { maxExecutions = 1, exhaustedMessage = "已经聊过了。" },
                    },
                    {
                        id = "search_square",
                        name = "巡视广场",
                        command = "explore",
                        description = "四处察看。",
                        effects = { { type = "text", text = "一切安好。" } },
                    },
                },
            },
            {
                id = "market",
                name = "东市",
                description = "商贩云集。",
                exits = {
                    { direction = "west", targetRoomId = "town_square", label = "回广场" },
                },
                interactables = {},
            },
        }),
        [pfx .. "world-zones.json"] = json.encode({
            { id = "zone_north", name = "北境", tier = 1, connects = {} },
        }),
        [pfx .. "world-maps.json"] = json.encode({
            {
                id = "town_map",
                kind = "small",
                name = "边城图",
                locations = {
                    { id = "loc_sq", name = "广场", mud_room = "town_square" },
                    { id = "loc_mk", name = "东市", mud_room = "market" },
                },
            },
        }),
        [pfx .. "wallet.json"] = json.encode({ currencies = { coin = 100 } }),
        [pfx .. "inventory.json"] = json.encode({
            items = { bread = { name = "干粮", max_stack = 10 }, potion = { name = "伤药", max_stack = 5 } },
        }),
        [pfx .. "shop.json"] = json.encode({
            shops = {
                apothecary = {
                    products = {
                        { item = "potion", price = { coin = 25 }, purchase_limit = 2 },
                    },
                },
            },
            sell = { bread = { currency = "coin", unit_price = 5 } },
        }),
        [pfx .. "world-events.json"] = json.encode({
            format = "world_events.v1",
            version = 1,
            events = {
                {
                    id = "ev_festival",
                    name = "庆典",
                    description = "镇上举行庆典。",
                    trigger = "explore",
                    weight = 1,
                    effects = {
                        resources = { transact = { effects = { grant_currencies = { coin = 10 } } } },
                    },
                },
            },
        }),
    }
end

H.test("[Headless适配器] 多文件数据驱动 + 全能力自动连线 + JSON 存读盘 + 事件监听持久", function()
    local headless = require("adapters.headless.adapter")
    local events = {}
    local files = make_sample_files("")

    local rt = headless.new_runtime({
        files = files,
        manifest = { game_config = "game-config.json" },
        listeners = { function(ev, payload) events[#events + 1] = { ev = ev, payload = payload } end },
        random = { next_int = function(min, _max) return min end },
    })

    local g = rt:new_game()
    H.eq("cross_engine_demo", g:game_id())
    H.truthy(rt:has_capability("story") and rt:has_capability("mud") and rt:has_capability("map")
        and rt:has_capability("shop") and rt:has_capability("world_events_story"))

    local mud = rt:capability("mud")
    H.truthy(mud:ensure_initial_room().success)
    local ask = mud:execute("talk talk_guide")
    H.eq("prompt", ask.story.status)
    H.eq("欢迎来到边城，行者。", ask.story.prompt.text, "game-config 占位符自动生效")
    local finish = rt:capability("story"):reply(ask.story.prompt.prompt_id)
    H.eq("completed", finish.status)
    H.eq(2, rt:capability("inventory"):count("bread"))
    H.eq(130, rt:capability("wallet"):balance("coin"))

    -- 商店购买 + 地图移动绑定 MUD
    H.truthy(rt:capability("shop"):buy("apothecary", 1, 1).success)
    H.eq(1, rt:capability("inventory"):count("potion"))
    H.eq(105, rt:capability("wallet"):balance("coin"))
    H.truthy(rt:capability("map"):enter_map("town_map").ok)
    H.truthy(rt:capability("map"):move("loc_mk").ok)
    H.eq("market", mud:current_room_id(), "map 移动联动 MUD 切换房间")

    -- 触发 explore -> 世界事件资源加成 (+10 coin) + 世界事件剧情队列 -> drain
    mud:execute("go west")
    mud:execute("explore search_square")
    H.eq(115, rt:capability("wallet"):balance("coin"), "世界事件资源桥发放金币")
    local dr = rt:drain_pending()
    H.eq("prompt", dr.world_events_story.ran[1].status)
    local ev_prompt = rt:capability("story"):pending_prompt()
    rt:capability("story"):reply(ev_prompt.prompt_id)
    H.truthy(rt:capability("story"):is_segment_completed("festival_seg"))

    -- 保存到 JSON 槽位，重新打开新会话并回档验证连续性
    H.truthy(rt:save("slot1"))
    H.truthy(rt:has_save("slot1"))

    local g_new = rt:new_game()
    H.eq(0, g_new:capability("inventory"):count("potion"), "新游戏状态干净")

    local g_loaded = rt:load("slot1")
    H.eq(1, g_loaded:capability("inventory"):count("potion"), "读档恢复购买物品")
    H.eq(115, g_loaded:capability("wallet"):balance("coin"), "读档恢复金币")
    H.eq("town_square", g_loaded:capability("mud"):current_room_id(), "读档恢复房间")

    -- 空槽 try_load 干净返回 nil,nil；坏档不破坏当前会话
    local empty_g, empty_err = rt:try_load("missing_slot")
    H.eq(nil, empty_g)
    H.eq(nil, empty_err)
    H.expect_error_code("save_not_found", rt.load, rt, "missing_slot")

    -- 监听器在 load 后的新操作仍持续收到事件
    local count_before = #events
    g_loaded:capability("clock"):advance_days(1)
    H.truthy(#events > count_before, "runtime 持久化监听器跨读档继续生效")
    rt:shutdown()
end)

H.test("[Godot & Love2D & Defold 适配器] 各引擎适配器端口注入与存读闭环", function()
    local godot = require("adapters.godot.adapter")
    local love2d = require("adapters.love2d.adapter")
    local defold_multi = require("adapters.defold.multi_adapter")
    local defold_legacy = require("adapters.defold.adapter")
    local json = require("kernel.multi.json")

    -- A. Godot adapter
    local godot_fs = make_sample_files("res://content/")
    local godot_saves = {}
    local godot_logs = {}
    local rt_godot = godot.new_runtime({
        read_text = function(path) return godot_fs[path] or godot_saves[path] end,
        write_text = function(path, text) godot_saves[path] = text; return true end,
        file_exists = function(path) return (godot_fs[path] or godot_saves[path]) ~= nil end,
        delete_file = function(path) godot_saves[path] = nil; return true end,
        log_info = function(msg) godot_logs[#godot_logs + 1] = msg end,
    }, {
        content_root = "res://content",
        save_dir = "user://rpg_saves",
    })
    rt_godot:new_game()
    rt_godot:capability("clock"):advance_days(3)
    rt_godot:save("1")
    H.truthy(godot_saves["user://rpg_saves/save_1.json"] ~= nil, "Godot 写出 user:// JSON 存档")
    local g_godot_back = rt_godot:load("1")
    H.eq(4, g_godot_back:capability("clock"):snapshot().day)

    -- B. LOVE2D adapter
    local love_files = make_sample_files("content/")
    local love_mock = {
        filesystem = {
            createDirectory = function() end,
            read = function(p) return love_files[p] end,
            write = function(p, text) love_files[p] = text; return true end,
            getInfo = function(p) return love_files[p] ~= nil and { type = "file" } or nil end,
            remove = function(p) love_files[p] = nil; return true end,
        },
        math = { random = function(a, _b) return a end },
    }
    local rt_love = love2d.new_runtime({
        love = love_mock,
        manifest = { base_dir = "content", game_config = "game-config.json" },
        save_dir = "saves",
    })
    rt_love:new_game()
    rt_love:capability("story"):start("intro")
    rt_love:save("quick")
    H.truthy(love_files["saves/quick.json"] ~= nil, "Love2D 写出 JSON 存档")
    local g_love_back = rt_love:load("quick")
    H.truthy(g_love_back:capability("story"):is_busy(), "Love2D 读档恢复挂起剧情")

    -- C. Defold multi adapter（表直存路径）
    local defold_files = make_sample_files("/assets/")
    local defold_saves = {}
    local rt_defold = defold_multi.new_runtime({
        sys = {
            load_resource = function(p) return defold_files[p] end,
            get_save_file = function(app, file) return app .. "::" .. file end,
            save = function(p, tbl) defold_saves[p] = util.deepcopy(tbl); return true end,
            load = function(p) return util.deepcopy(defold_saves[p] or {}) end,
        },
        json = { decode = json.decode, encode = json.encode },
        app_id = "custom_defold_game",
        manifest = { base_dir = "/assets", game_config = "game-config.json" },
    })
    rt_defold:new_game()
    rt_defold:capability("wallet"):grant("coin", 77)
    rt_defold:save("slotA")
    H.truthy(defold_saves["custom_defold_game::save_slotA"] ~= nil)
    local g_defold_back = rt_defold:load("slotA")
    H.eq(177, g_defold_back:capability("wallet"):balance("coin"))

    -- D. Legacy Defold adapter 支持自定义 options 且保持向后兼容
    local saved_sys, saved_json = _G.sys, _G.json
    local legacy_res = {
        ["/custom/game-config.json"] = json.encode({
            version = 1,
            gameId = "custom_legacy",
            initialMudRoomId = "r1",
        }),
        ["/custom/rooms.json"] = json.encode({
            { id = "r1", name = "起点", description = "测试房间", exits = {}, interactables = {} },
        }),
        ["/custom/story/main.json"] = json.encode({
            version = 1,
            segments = { { name = "s1", steps = { { kind = "dialogue", speaker = "a", text = "hi" } } } },
        }),
    }
    _G.sys = {
        load_resource = function(p) return legacy_res[p] end,
        get_save_file = function(app, name) return app .. "/" .. name end,
        save = function() return true end,
        load = function() return {} end,
    }
    _G.json = { decode = json.decode, encode = json.encode }
    local ok_leg, err_leg = pcall(function()
        H.eq("custom_app/save2", defold_legacy.save_slot_path(2, "custom_app"))
        local eng = defold_legacy.new_session({
            content_root = "/custom",
            mud_rooms_path = "/rooms.json",
            story_path = "/story/main.json",
        })
        H.truthy(eng:ensure_initial_room().success)
        H.eq("r1", eng:get_current_room_id())
    end)
    _G.sys, _G.json = saved_sys, saved_json
    H.truthy(ok_leg, "legacy defold adapter 自定义目录测试失败: " .. tostring(err_leg))
end)

H.test("post-audit regressions: enable merge, godot path rules, shared.NIL, rt:load duplicate keys, headless fs_persistence", function()
    local headless = require("adapters.headless.adapter")
    local godot = require("adapters.godot.adapter")
    local shared = require("adapters.shared")

    -- 1. options.enable 不应吞掉显式 enable_abilities / world_event_story_mapping 覆盖
    local rt_merge = headless.new_runtime({
        content = {
            game_config = { version = 1, gameId = "merge_ov" },
            abilities = { attributes = {}, abilities = { jab = {} } },
        },
        enable = { clock = true },
        enable_abilities = true,
    })
    rt_merge:new_game()
    H.truthy(rt_merge:capability("abilities") ~= nil)
    H.truthy(rt_merge:capability("clock") ~= nil)

    -- 2. godot validate_rel_path 放行含 .. 的合法文件名，拒绝跨根 user:// 协议
    local captured_path
    local src = godot.content_source({ read_text = function(p) captured_path = p; return "ok" end }, "res://content")
    H.eq("ok", src.read_text("story/v1..2.json"))
    H.eq("res://content/story/v1..2.json", captured_path)
    H.eq("ok", src.read_text("data.."))
    H.falsy(pcall(src.read_text, "user://secret.json"))
    H.falsy(pcall(src.read_text, "../escape.json"))

    -- 3. shared.forward_runtime_options 支持 shared.NIL 显式清空选项
    local forwarded = shared.forward_runtime_options(
        { content_source = { read_text = function() end } },
        { content_source = shared.NIL })
    H.eq(nil, forwarded.content_source)

    -- 4. rt:load 拒绝重复键存档 JSON
    local mem = headless.memory_persistence({ bad = '{"format":"x","format":"y"}' })
    local rt_dup = headless.new_runtime({
        content = { game_config = { version = 1, gameId = "dup_save" } },
        persistence = mem,
    })
    H.falsy(pcall(rt_dup.load, rt_dup, "bad"))

    -- 5. headless.fs_persistence 往返写入、覆盖保存与非字符串负载拒绝
    local has_io = type(io) == "table" and type(io.open) == "function"
    local has_os_rm = type(os) == "table" and type(os.remove) == "function"
    if has_io and has_os_rm then
        local fp = headless.fs_persistence(".")
        local slot = "__tmp_gamecore_test_slot"
        H.falsy(pcall(fp.save, slot, { bad = true }))
        fp.save(slot, '{"v":1}')
        H.eq('{"v":1}', fp.load(slot))
        fp.save(slot, '{"v":2}')
        H.eq('{"v":2}', fp.load(slot))
        fp.delete(slot)
    end

    -- 6. love2d / defold 适配器路径穿越拒绝 & json.encode 上限 & net_sync future ack 钳制 & status_effects validate
    local love2d = require("adapters.love2d.adapter")
    local lsrc = love2d.content_source({ love = { filesystem = { read = function(p) return p end, write = function() return true end } } })
    H.falsy(pcall(lsrc.read_text, "../secret.json"))
    H.falsy(pcall(lsrc.read_text, "/abs.json"))
    local json = require("kernel.multi.json")
    H.falsy(pcall(json.encode, { a = 123456 }, { max_bytes = 5 }))
    H.falsy(pcall(json.encode, { 1, 2, 3, 4 }, { max_nodes = 3 }))
    local net_sync = require("kernel.multi.net_sync")
    local c1 = net_sync.new_loopback_pair()
    local rt_n = headless.new_runtime({
        content = { game_config = { version = 1, gameId = "ack_clamp" } },
        enable = { net_sync = { transport = c1, max_pending_inputs = 4 } },
    })
    rt_n:new_game()
    local n = rt_n:capability("net_sync")
    n:push_local_input(0.1, { x = 1 })
    n:push_local_input(0.2, { x = 2 })
    local kept = n:acknowledge_inputs(1)
    kept[1].seq = 999 -- 修改返回副本不得污染内部 ring
    H.eq(2, n:acknowledge_inputs(999) and n:last_acked_seq())
    local fx_rt = headless.new_runtime({
        content = {
            game_config = { version = 1, gameId = "fx_val" },
            status_effects = { plain = { stack_policy = "refresh" } },
        },
    })
    fx_rt:new_game()
    local fx = fx_rt:capability("status_effects")
    H.truthy(fx:validate({ next_seq = 2, active = { { id = "plain", stacks = 1, permanent = false, remaining = 2, seq = 1, next_period_ticks = 1 } } }) ~= nil)

    -- 7. 破坏性重构契约：严格槽位白名单、严格 UTF-8、数组 null 拒绝、GAS base 消耗校验与快照环形绕回
    local fp_strict = headless.fs_persistence(".")
    H.falsy(pcall(fp_strict.exists, "a/b"))
    H.falsy(pcall(fp_strict.exists, "a:b"))
    H.falsy(pcall(fp_strict.exists, "slot.1"))
    H.falsy(pcall(json.decode, '{"s":"\192\175"}')) -- 过长 UTF-8
    H.falsy(pcall(json.decode, '{"s":"\237\160\128"}')) -- UTF-8 代理项
    H.falsy(pcall(json.encode, "\255")) -- 非法 UTF-8 编码
    H.falsy(pcall(json.decode, '[1,null,3]')) -- 拒绝稀疏数组 null

    -- net_sync 快照环形缓冲绕回与乱序覆盖
    local c2 = net_sync.new_loopback_pair()
    local rt_ring = headless.new_runtime({
        content = { game_config = { version = 1, gameId = "ring_wrap" } },
        enable = { net_sync = { transport = c2, max_snapshots_per_entity = 3 } },
    })
    rt_ring:new_game()
    local nr = rt_ring:capability("net_sync")
    nr:ingest_snapshot(7, 1.0, { x = 1, y = 0 })
    nr:ingest_snapshot(7, 2.0, { x = 2, y = 0 })
    nr:ingest_snapshot(7, 3.0, { x = 3, y = 0 })
    nr:ingest_snapshot(7, 4.0, { x = 4, y = 0 }) -- 绕回淘汰 t=1.0
    nr:ingest_snapshot(7, 2.5, { x = 2.5, y = 0 }) -- 乱序插入，保持 2.5/3.0/4.0
    H.eq(2.5, nr:sample_entity(7, 2.0).x)
    H.eq(3.5, nr:sample_entity(7, 3.5).x)

    -- GAS 消耗严格校验 base（增益不制造免费白嫖）
    local rt_gas = headless.new_runtime({
        content = {
            game_config = { version = 1, gameId = "gas_base_cost" },
            status_effects = {
                mp_buff = { stack_policy = "refresh", modifiers = { { stat = "mp", op = "flat", value = 50 } } },
            },
            abilities = {
                attributes = { mp = { base = 0, min = 0, max = 100 } },
                abilities = { bolt = { costs = { { attr = "mp", amount = 20 } } } },
            },
        },
    })
    rt_gas:new_game()
    rt_gas:capability("status_effects"):apply("mp_buff", 5)
    local ab = rt_gas:capability("abilities")
    H.eq(50, ab:get_attr_current("mp"))
    H.eq(0, ab:get_attr_base("mp"))
    local res = ab:activate("bolt")
    H.falsy(res.ok)
    H.eq("insufficient_cost", res.reason)
end)
