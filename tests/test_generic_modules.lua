-- tests/test_generic_modules.lua -- 跨品类通用模块（定步长仿真/Tag-Buff状态效果/本地化/效用AI/任务与剧情联动/地图事件桥/版本化存档迁移）验收。

local H = require("tests.helpers")

local source_info = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source_info:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT_DIR = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."

local function read_source(rel_path)
    if type(READER) == "table" and type(READER.read) == "function" then
        return READER.read(rel_path)
    end
    local f = io.open(ROOT_DIR .. "/" .. rel_path, "r")
    if not f then error("读取源码失败: " .. rel_path) end
    local txt = f:read("*a")
    f:close()
    return txt
end

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function assert_whitelist(rel_path, whitelist)
    local src = read_source(rel_path)
    for mod in src:gmatch('require%(%s*"([%w%._]+)"%s*%)') do
        local ok = false
        for _, a in ipairs(whitelist) do
            if mod == a then ok = true; break end
        end
        H.truthy(ok, rel_path .. " 越界 require: " .. mod)
    end
    for _, banned in ipairs({ "loadstring", "dofile", "io.", "os.", "sys.", "love.", "debug." }) do
        H.falsy(src:find(banned, 1, true) ~= nil, rel_path .. " 禁止访问: " .. banned)
    end
end

------------------------------------------------------------------
-- 1. 静态隔离守卫
------------------------------------------------------------------

H.test("[通用扩展] 静态守卫：七个新增模块严守白名单与零引擎API", function()
    assert_whitelist("kernel/multi/simulation.lua", { "kernel.util", "kernel.multi.session_state" })
    assert_whitelist("kernel/multi/status_effects.lua", { "kernel.util", "kernel.multi.session_state" })
    assert_whitelist("kernel/multi/localization.lua", { "kernel.util", "kernel.multi.session_state" })
    assert_whitelist("kernel/multi/utility_ai.lua", { "kernel.util", "kernel.multi.session_state" })
    assert_whitelist("kernel/multi/quests.lua", { "kernel.util", "kernel.multi.session_state", "kernel.multi.resources.txn_gate" })
    assert_whitelist("kernel/multi/story_quests.lua", { "kernel.util", "kernel.multi.session_state", "kernel.multi.resources.txn_gate" })
    assert_whitelist("kernel/multi/map_world_events.lua", { "kernel.util", "kernel.multi.session_state" })

    for _, k in ipairs(FORBIDDEN_LEGACY) do package.loaded[k] = nil end
    require("kernel.multi.simulation")
    require("kernel.multi.status_effects")
    require("kernel.multi.localization")
    require("kernel.multi.utility_ai")
    require("kernel.multi.quests")
    require("kernel.multi.story_quests")
    require("kernel.multi.map_world_events")
    for _, k in ipairs(FORBIDDEN_LEGACY) do
        H.eq(nil, package.loaded[k], "加载新模块不得触发 legacy " .. k)
    end
end)

------------------------------------------------------------------
-- 2. 定步长仿真调度器（simulation）
------------------------------------------------------------------

H.test("[simulation] 定步长累积、防死亡螺旋钳制、优先级确定性排序与存读恢复", function()
    local multi = require("kernel.multi.game")
    local sim_cap = require("kernel.multi.simulation")
    local fired = {}

    local game = multi.new_game{
        game_id = "sim-1",
        capabilities = { sim_cap.def{ step_dt = 0.1, max_substeps = 3 } },
        listeners = {
            function(ev, p)
                if ev == "simulation_timer_fired" then
                    fired[#fired + 1] = p.task_id .. "@" .. tostring(p.tick)
                end
            end,
        },
    }
    local sim = game:capability("simulation")
    sim:schedule_after("low_prio", 2, 1)
    sim:schedule_after("high_prio", 2, 10)
    sim:schedule_every("beat", 1, 2, 5)

    local s1 = sim:step(0.25)
    H.eq(2, s1.executed_ticks)
    H.falsy(s1.clamped)
    H.eq("beat@1,high_prio@2,low_prio@2", table.concat(fired, ","))

    -- 防死亡螺旋：大 dt 被 max_substeps=3 钳制
    local s2 = sim:step(5.0)
    H.eq(3, s2.executed_ticks)
    H.truthy(s2.clamped)
    H.eq(5, s2.tick)

    sim:set_time_scale(2.0)
    sim:set_paused(true)
    local rec = game:save()
    local restored = multi.restore(rec, {
        capabilities = { sim_cap.def{ step_dt = 0.1, max_substeps = 3 } },
    })
    local snap = restored:capability("simulation"):snapshot()
    H.eq(5, snap.tick)
    H.eq(2.0, snap.time_scale)
    H.truthy(snap.paused)
    H.eq(1, #snap.tasks)
    H.eq("beat", snap.tasks[1].id)
end)

------------------------------------------------------------------
-- 3. Tag / Buff 状态效果与属性修饰器（status_effects）
------------------------------------------------------------------

H.test("[status_effects] refresh/replace/stack、Tag驱散、四类修饰器求值与存档往返", function()
    local multi = require("kernel.multi.game")
    local se_cap = require("kernel.multi.status_effects")

    local content = {
        status_effects = {
            fury = {
                tags = { "combat", "buff" },
                stack_policy = "stack",
                max_stacks = 3,
                modifiers = {
                    { stat = "attack", op = "flat", value = 5 },
                    { stat = "attack", op = "percent_add", value = 0.2 },
                },
            },
            haste = {
                tags = { "combat", "buff" },
                stack_policy = "refresh",
                modifiers = {
                    { stat = "attack", op = "mult", value = 1.5 },
                },
            },
            stun = {
                tags = { "debuff", "control" },
                stack_policy = "replace",
                modifiers = {
                    { stat = "speed", op = "override", value = 0 },
                },
            },
        },
    }

    local game = multi.new_game{ game_id = "se-1", capabilities = { se_cap.def() }, content = content }
    local se = game:capability("status_effects")
    H.eq(1, se:apply("fury", 3))
    H.eq(2, se:apply("fury", 2))
    H.eq(1, se:apply("haste", 1))
    H.eq(1, se:apply("stun", 4))

    -- (10 + 10) * (1 + 0.4) * 1.5 = 42.0
    H.truthy(math.abs(se:evaluate_stat(10, "attack") - 42.0) < 1e-6)
    H.eq(0, se:evaluate_stat(25, "speed"))

    local expired = se:tick(1)
    H.eq(1, #expired)
    H.eq("haste", expired[1])
    H.falsy(se:has("haste"))
    H.truthy(se:has_tag("control"))

    local cleared = se:clear_tag("control")
    H.eq("stun", cleared[1])
    H.eq(25, se:evaluate_stat(25, "speed"))

    local rec = game:save()
    local g2 = multi.restore(rec, { capabilities = { se_cap.def() }, content = content })
    local se2 = g2:capability("status_effects")
    H.eq(2, se2:stacks("fury"))
    H.truthy(math.abs(se2:evaluate_stat(10, "attack") - 28.0) < 1e-6)
end)

------------------------------------------------------------------
-- 4. 多语言本地化（localization）与 效用 AI（utility_ai）
------------------------------------------------------------------

H.test("[localization & utility_ai] 回退链插值、语种入档恢复与确定性效用决策", function()
    local multi = require("kernel.multi.game")
    local loc_cap = require("kernel.multi.localization")
    local ai_cap = require("kernel.multi.utility_ai")

    local content = {
        localization = {
            default_locale = "zh-CN",
            fallback_chain = { "en-US" },
            locales = {
                ["zh-CN"] = { ["ui.greet"] = "你好，{name}！" },
                ["en-US"] = { ["ui.greet"] = "Hello, {name}!", ["ui.coins"] = "Coins: $n$" },
            },
        },
    }
    local game = multi.new_game{
        game_id = "loc-ai-1",
        capabilities = { loc_cap.def(), ai_cap.def() },
        content = content,
    }
    local loc = game:capability("localization")
    H.eq("你好，玩家！", loc:t("ui.greet", { name = "玩家" }))
    H.eq("Coins: 99", loc:t("ui.coins", { n = 99 }))
    H.eq("[ui.missing]", loc:t("ui.missing"))

    loc:set_locale("en-US")
    local rec = game:save()
    local g2 = multi.restore(rec, { capabilities = { loc_cap.def(), ai_cap.def() }, content = content })
    H.eq("en-US", g2:capability("localization"):locale())
    H.eq("Hello, Alex!", g2:capability("localization"):t("ui.greet", { name = "Alex" }))

    local ai = g2:capability("utility_ai")
    local best = ai:decide({
        { id = "vetoed", base_weight = 10, considerations = { { score = 0.1, min_score = 0.3 } } },
        { id = "zeta", base_weight = 2, considerations = { { eval = function(c) return c.hp end } } },
        { id = "alpha", base_weight = 2, considerations = { { eval = function(c) return c.hp end } } },
    }, { hp = 0.5 })
    H.eq("alpha", best.id, "同分按字典序确定性破平")
    H.eq(1.0, best.score)
end)

------------------------------------------------------------------
-- 5. Quests + Story_Quests + Map_World_Events + 版本化存档迁移全闭环
------------------------------------------------------------------

H.test("[quests / bridges / migrations] 剧情任务联动、地图世界事件桥与版本迁移链端到端", function()
    local headless = require("adapters.headless.adapter")
    local json = require("kernel.multi.json")

    local files = {
        ["game-config.json"] = json.encode({
            version = 1,
            gameId = "multi_genre_demo",
            defaultCurrency = "credit",
            initialZoneId = "sector_1",
            localizationFile = "loc.json",
            questsFile = "quests.json",
            statusEffectsFile = "effects.json",
            storyFiles = { "story.json" },
            worldZonesFile = "zones.json",
            worldMapsFile = "maps.json",
            worldEventsFile = "events.json",
            walletFile = "wallet.json",
            inventoryFile = "inventory.json",
            capabilities = {
                clock = true,
                wallet = true,
                inventory = true,
                transact = true,
                rules = true,
                localization = true,
                status_effects = true,
                simulation = { step_dt = 0.1, max_substeps = 4 },
                utility_ai = true,
                quests = { allow_rewards = true },
                story = true,
                story_quests = true,
                map = true,
                world_events = true,
                map_world_events = { default_location_trigger = "on_move" },
                world_events_resources = true,
            },
        }),
        ["loc.json"] = json.encode({
            default_locale = "en",
            locales = { en = { title = "Outpost" }, zh = { title = "前哨站" } },
        }),
        ["quests.json"] = json.encode({
            scout_sector = {
                title = "侦察前哨",
                objectives = { { id = "visit_outpost", target_count = 1 } },
                rewards = { transact = { effects = { grant_currencies = { credit = 250 } } } },
            },
        }),
        ["effects.json"] = json.encode({
            shield = { tags = { "defense" }, stack_policy = "refresh", modifiers = { { stat = "armor", op = "flat", value = 15 } } },
        }),
        ["story.json"] = json.encode({
            version = 1,
            segments = {
                {
                    name = "briefing",
                    steps = {
                        { kind = "command", name = "quest_accept", args = { "scout_sector" } },
                        { kind = "command", name = "quest_advance", args = { "scout_sector", "visit_outpost", 1 } },
                        { kind = "branch", cases = {
                            { when = 'quest_ready("scout_sector")', steps = {
                                { kind = "command", name = "quest_complete", args = { "scout_sector" } },
                                { kind = "dialogue", speaker = "Commander", text = "Mission clear." },
                            } },
                        }, fallback = {} },
                    },
                },
            },
        }),
        ["zones.json"] = json.encode({ { id = "sector_1", name = "Sector 1", tier = 1, connects = {} } }),
        ["maps.json"] = json.encode({
            {
                id = "base_map",
                kind = "small",
                name = "Base",
                locations = { { id = "outpost", name = "Outpost" } },
            },
        }),
        ["events.json"] = json.encode({
            format = "world_events.v1",
            version = 1,
            events = {
                {
                    id = "ev_cache",
                    name = "Supply Drop",
                    description = "Found supplies.",
                    trigger = "on_move",
                    weight = 1,
                    effects = { resources = { transact = { effects = { grant_currencies = { credit = 50 } } } } },
                },
            },
        }),
        ["wallet.json"] = json.encode({ currencies = { credit = 0 } }),
        ["inventory.json"] = json.encode({ items = {} }),
    }

    local migrations = {
        format = {
            [0] = function(rec)
                rec.format = "multi-game"
                rec.version = 1
                return rec
            end,
        },
        sections = {
            wallet = {
                [0] = function(data)
                    data.balances = data.balances or {}
                    data.balances.credit = (data.balances.credit or 0) + 10 -- 补偿迁移金
                    return data
                end,
            },
        },
    }

    local rt = headless.new_runtime({
        files = files,
        manifest = { game_config = "game-config.json" },
        migrations = migrations,
        random = { next_int = function(a) return a end },
    })

    rt:new_game()
    local st = rt:capability("story")
    local r = st:start("briefing")
    H.eq("prompt", r.status)
    st:reply(r.prompt.prompt_id)

    H.truthy(rt:capability("quests"):is_completed("scout_sector"), "story_quests 完成任务并触发发奖")
    H.eq(250, rt:capability("wallet"):balance("credit"))

    -- 地图移动触发 map_world_events → world_events_resources 发放 +50
    rt:capability("map"):enter_map("base_map")
    rt:capability("map"):move("outpost")
    H.eq(300, rt:capability("wallet"):balance("credit"), "map ↔ world_events ↔ resources 全链路触发")

    -- 模拟旧版本存档（format v0 + wallet 节 v0），通过迁移管线升级后恢复
    local raw_rec = rt:save_record()
    raw_rec.format = "legacy-v0"
    raw_rec.version = 0
    raw_rec.sections.wallet.version = 0
    local migrated_game = rt:restore(raw_rec)
    H.eq(310, migrated_game:capability("wallet"):balance("credit"), "迁移链正确升级旧档并保留原状态")
    H.truthy(migrated_game:capability("quests"):is_completed("scout_sector"))
end)

H.test("generic modules/runtime: top-level simulation & utilityAi config keys work without capabilities table", function()
    local headless = require("adapters.headless.adapter")
    local json = require("kernel.multi.json")

    local rt = headless.new_runtime({
        files = {
            ["game-config.json"] = json.encode({
                version = 1,
                gameId = "top_level_cfg_demo",
                simulation = { step_dt = 0.05, max_substeps = 3 },
                utilityAi = true,
            }),
        },
        manifest = { game_config = "game-config.json" },
    })

    rt:new_game()
    H.truthy(rt:has_capability("simulation"), "top-level game-config.simulation object enables simulation capability")
    H.truthy(rt:has_capability("utility_ai"), "top-level game-config.utilityAi enables utility_ai capability")
    local sim = rt:capability("simulation")
    H.eq(0.05, sim:snapshot().step_dt)
    H.eq(3, sim:snapshot().max_substeps)

    local adv = sim:step(0.12)
    H.eq(2, adv.executed_ticks)
    H.falsy(rt:has_capability("wallet"), "unconfigured modules stay unloaded")
    H.falsy(rt:has_capability("story"), "unconfigured story module stays unloaded")
end)

H.test("[adapters parity] Defold multi / Love2D / Godot 适配器透传跨品类配置并完成存读往返", function()
    local defold_multi = require("adapters.defold.multi_adapter")
    local love_adapter = require("adapters.love2d.adapter")
    local godot_adapter = require("adapters.godot.adapter")
    local json = require("kernel.multi.json")

    local content_files = {
        ["game-config.json"] = json.encode({
            version = 1,
            gameId = "adapter_parity",
            localizationFile = "loc.json",
            statusEffectsFile = "fx.json",
        }),
        ["loc.json"] = json.encode({
            default_locale = "en",
            locales = { en = { wave = "Wave {n}" }, zh = { wave = "第{n}波" } },
        }),
        ["fx.json"] = json.encode({
            haste = { tags = { "speed" }, stack_policy = "refresh", modifiers = { { stat = "spd", op = "flat", value = 5 } } },
        }),
    }

    -- 1) Defold multi_adapter 桩（table 持久化 + sys.load_resource）
    local defold_saves = {}
    local mock_sys = {
        load_resource = function(p) return content_files[(p:gsub("^/+", ""))] end,
        get_save_file = function(app, file) return app .. "/" .. file end,
        save = function(path, tbl) defold_saves[path] = tbl; return true end,
        load = function(path) return defold_saves[path] end,
    }
    local d_rt = defold_multi.new_runtime({
        sys = mock_sys,
        json = { decode = json.decode, encode = json.encode },
        manifest = { game_config = "game-config.json" },
        simulation = { step_dt = 0.05, max_substeps = 4 },
        utility_ai = true,
    })
    d_rt:new_game()
    H.eq(2, d_rt:capability("simulation"):step(0.11).executed_ticks)
    d_rt:capability("localization"):set_locale("zh")
    d_rt:capability("status_effects"):apply("haste", 3)
    d_rt:save("slot1")
    d_rt:load("slot1")
    H.eq("zh", d_rt:capability("localization"):locale())
    H.eq(15, d_rt:capability("status_effects"):evaluate_stat(10, "spd"))

    -- 2) Love2D adapter 桩
    local love_saves = {}
    local mock_love = {
        filesystem = {
            read = function(p) return content_files[p] or love_saves[p] end,
            write = function(p, txt) love_saves[p] = txt; return true end,
            createDirectory = function() return true end,
        },
        math = { random = function(a) return a end },
    }
    local l_rt = love_adapter.new_runtime({
        love = mock_love,
        manifest = { game_config = "game-config.json" },
        simulation = { step_dt = 0.05 },
        utility_ai = true,
    })
    l_rt:new_game()
    H.eq(0.05, l_rt:capability("simulation"):snapshot().step_dt)
    H.truthy(l_rt:has_capability("utility_ai"))

    -- 3) Godot adapter 桩
    local godot_saves = {}
    local mock_godot = {
        read_text = function(p)
            local rel = p:gsub("^res://content/", "")
            return content_files[rel] or godot_saves[p]
        end,
        write_text = function(p, txt) godot_saves[p] = txt; return true end,
        file_exists = function(p) return godot_saves[p] ~= nil end,
    }
    local g_rt = godot_adapter.new_runtime(mock_godot, {
        simulation = { step_dt = 0.02, max_substeps = 6 },
        utility_ai = true,
    })
    g_rt:new_game()
    H.eq(0.02, g_rt:capability("simulation"):snapshot().step_dt)
    g_rt:capability("status_effects"):apply("haste", 2)
    g_rt:save("s1")
    g_rt:load("s1")
    H.eq(15, g_rt:capability("status_effects"):evaluate_stat(10, "spd"))
end)
