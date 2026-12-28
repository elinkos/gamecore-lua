-- tests/test_abilities.lua -- 类 UE GAS 通用技能、属性集、充能与 Tag 裁决能力验收测试。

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

H.test("[abilities] 静态隔离守卫：仅允许 kernel.util 与 session_state，零 legacy 污染", function()
    local src = read_source("kernel/multi/abilities.lua")
    for mod in src:gmatch('require%(%s*"([%w%._]+)"%s*%)') do
        H.truthy(mod == "kernel.util" or mod == "kernel.multi.session_state", "abilities 越界 require: " .. mod)
    end
    for _, banned in ipairs({ "loadstring", "dofile", "io.", "os.", "sys.", "love.", "debug." }) do
        H.falsy(src:find(banned, 1, true) ~= nil, "abilities 禁止出现: " .. banned)
    end
    for _, k in ipairs(FORBIDDEN_LEGACY) do package.loaded[k] = nil end
    require("kernel.multi.abilities")
    for _, k in ipairs(FORBIDDEN_LEGACY) do
        H.eq(nil, package.loaded[k], "require abilities 不得拉起 legacy: " .. k)
    end
end)

H.test("[abilities] 通用 GAS 全链路：默认瞬发、限次充能回充、Tag门控、分段窗口、打断与存读恢复", function()
    local headless = require("adapters.headless.adapter")
    local json = require("kernel.multi.json")

    local events = {}
    local files = {
        ["game-config.json"] = json.encode({
            version = 1,
            gameId = "universal_gas_demo",
            statusEffectsFile = "fx.json",
            abilitiesFile = "abilities.json",
        }),
        ["fx.json"] = json.encode({
            stun = { tags = { "state.stunned" }, stack_policy = "refresh" },
            vitality = { tags = { "buff" }, stack_policy = "refresh", modifiers = { { stat = "max_hp", op = "flat", value = 50 } } },
            trance = { tags = { "buff.trance" }, stack_policy = "stack", max_stacks = 3, modifiers = { { stat = "attack", op = "flat", value = 15 } } },
        }),
        ["abilities.json"] = json.encode({
            attributes = {
                max_hp = { base = 100, min = 1 },
                hp = { base = 100, min = 0, max_attr = "max_hp" },
                stamina = { base = 100, min = 0, max = 100 },
                attack = { base = 20, min = 0 },
            },
            abilities = {
                -- 默认瞬发（三段未填即为 0）
                turn_heal = {
                    tags = { "ability.support" },
                    activation_blocked_tags = { "state.stunned" },
                    costs = { { attr = "stamina", amount = 15 } },
                    cooldown_ticks = 2,
                    self_effects_on_execution = { { id = "vitality", duration_ticks = 6 } },
                    cue_id = "cue.heal",
                },
                -- 限次充能技（无冷却自动回充）
                encounter_ult = {
                    tags = { "ability.ultimate" },
                    max_charges = 2,
                    cooldown_ticks = 0,
                    cue_id = "cue.ult",
                },
                -- 分段技（Startup/Active/Recovery）
                heavy_cleave = {
                    tags = { "ability.heavy", "ability.attack" },
                    activation_blocked_tags = { "state.stunned" },
                    block_abilities_with_tags = { "ability.light" },
                    costs = { { attr = "stamina", amount = 35 } },
                    cooldown_ticks = 5,
                    startup_ticks = 1,
                    active_ticks = 2,
                    recovery_ticks = 2,
                    self_effects_on_execution = { { id = "trance", duration_ticks = 8 } },
                    cue_id = "cue.cleave",
                },
                light_slash = {
                    tags = { "ability.light", "ability.attack" },
                    costs = { { attr = "stamina", amount = 15 } },
                    cooldown_ticks = 2,
                    startup_ticks = 1,
                    active_ticks = 1,
                    recovery_ticks = 1,
                },
                -- 多段充能且自动回充位移技
                dash_step = {
                    tags = { "ability.movement" },
                    activation_blocked_tags = { "state.stunned" },
                    activation_owned_tags = { "state.invulnerable" },
                    cancel_abilities_with_tags = { "ability.attack" },
                    costs = { { attr = "stamina", amount = 20 } },
                    max_charges = 2,
                    cooldown_ticks = 3,
                    startup_ticks = 0,
                    active_ticks = 2,
                    recovery_ticks = 1,
                    cue_id = "cue.dash",
                },
            },
        }),
    }

    local rt = headless.new_runtime({
        files = files,
        manifest = { game_config = "game-config.json" },
        listeners = {
            function(ev, p)
                if ev:sub(1, 8) == "ability_" then
                    events[#events + 1] = ev .. ":" .. tostring(p.ability_id or p.cue_id)
                end
            end,
        },
    })

    rt:new_game()
    local ab = rt:capability("abilities")
    local fx = rt:capability("status_effects")

    -- 1. 默认瞬发回合技能：立即结算执行效果与目标透传，零滞留
    local heal_res = ab:activate("turn_heal", { "ally_1" })
    H.truthy(heal_res.ok)
    H.falsy(ab:is_active("turn_heal"))
    H.eq(85, ab:get_attr_current("stamina"))
    H.eq(2, ab:cooldown("turn_heal"))
    H.eq(150, ab:get_attr_current("max_hp"))

    -- 2. 限次大招：用完 2 次拒绝，restore_charges 恢复 1 次
    H.eq(2, ab:charges("encounter_ult"))
    H.truthy(ab:activate("encounter_ult", { "boss" }).ok)
    H.truthy(ab:activate("encounter_ult", { "boss" }).ok)
    H.eq(0, ab:charges("encounter_ult"))
    local no_chg = ab:activate("encounter_ult", { "boss" })
    H.falsy(no_chg.ok)
    H.eq("no_charges_remaining", no_chg.reason)
    H.eq(1, ab:restore_charges("encounter_ult", 1))

    ab:tick(2)
    ab:set_attr_base("stamina", 100)

    -- 3. 眩晕阻止激活，零耗费、零冷却
    fx:apply("stun", 2)
    local blocked = ab:activate("heavy_cleave")
    H.falsy(blocked.ok)
    H.eq("blocked_by_tag", blocked.reason)
    H.eq(100, ab:get_attr_current("stamina"))
    H.eq(0, ab:cooldown("heavy_cleave"))
    fx:remove("stun")

    -- 4. 分段重击 + 阻塞 + 执行窗口 + confirm_execution
    local r = ab:activate("heavy_cleave")
    H.truthy(r.ok)
    H.eq(65, ab:get_attr_current("stamina"))
    local light_blocked = ab:activate("light_slash")
    H.falsy(light_blocked.ok)
    H.eq("blocked_by_tag", light_blocked.reason)

    ab:tick(1)
    local ph, _ = ab:active_phase("heavy_cleave")
    H.eq("active", ph)
    ab:confirm_execution("heavy_cleave", { "mob_1" })
    H.eq(35, ab:get_attr_current("attack"))

    -- 5. 多充能位移打断重击并自动回充
    local dr = ab:activate("dash_step")
    H.truthy(dr.ok)
    H.falsy(ab:is_active("heavy_cleave"))
    H.truthy(ab:has_tag("state.invulnerable"))
    H.eq(1, ab:charges("dash_step"))
    H.eq(3, ab:cooldown("dash_step"))

    H.eq(1, ab:tick(3))
    H.falsy(ab:has_tag("state.invulnerable"))
    H.eq(2, ab:charges("dash_step"))
    H.eq(0, ab:cooldown("dash_step"))

    -- 存读档恢复验证（含 charges 与 cooldowns）
    ab:add_tag("state.berserk")
    H.truthy(ab:activate("dash_step").ok)
    local rec = rt:save_record()
    local restored = rt:restore(rec)
    local r_ab = restored:capability("abilities")
    H.truthy(r_ab:has_tag("state.berserk"))
    H.eq(1, r_ab:charges("dash_step"))
    H.eq(3, r_ab:cooldown("dash_step"))
    H.eq(1, r_ab:charges("encounter_ult"))
    H.eq(35, r_ab:get_attr_current("attack"))
end)

H.test("abilities & status_effects: 层级父子 Tag 前缀匹配与兄弟引用计数", function()
    local headless = require("adapters.headless.adapter")
    local json = require("kernel.multi.json")

    local files = {
        ["game-config.json"] = json.encode({
            version = 1,
            gameId = "hier_tags",
            statusEffectsFile = "fx.json",
            abilitiesFile = "abilities.json",
        }),
        ["fx.json"] = json.encode({
            burn = { tags = { "state.debuff.burn" }, stack_policy = "refresh" },
            poison = { tags = { "state.debuff.poison" }, stack_policy = "refresh" },
        }),
        ["abilities.json"] = json.encode({
            attributes = {},
            abilities = {
                heavy_combo = {
                    tags = { "ability.attack.melee" },
                    activation_owned_tags = { "state.combat.channel" },
                    block_abilities_with_tags = { "ability.attack" },
                    startup_ticks = 3,
                },
                light_jab = {
                    tags = { "ability.attack.light" },
                },
                cast_shield = {
                    tags = { "ability.defense" },
                    activation_blocked_tags = { "state.combat" },
                },
            },
        }),
    }

    local rt = headless.new_runtime({ files = files, manifest = { game_config = "game-config.json" } })
    rt:new_game()
    local fx = rt:capability("status_effects")
    local ab = rt:capability("abilities")

    -- 状态效果层级 Tag 与兄弟计数隔离
    fx:apply("burn", 5)
    fx:apply("poison", 5)
    H.truthy(fx:has_tag("state"))
    H.truthy(fx:has_tag("state.debuff"))
    H.truthy(fx:has_tag("state.debuff.burn"))
    H.truthy(ab:has_tag("state.debuff"))

    H.truthy(fx:remove("burn"))
    H.falsy(fx:has_tag("state.debuff.burn"))
    H.truthy(fx:has_tag("state.debuff"))

    local cleared = fx:clear_tag("state.debuff")
    H.eq(1, #cleared)
    H.eq("poison", cleared[1])
    H.falsy(fx:has_tag("state.debuff"))
    H.falsy(fx:has_tag("state"))

    -- 技能松散 Tag 引用计数（移除未直接挂载的父级 Tag 不破坏子 Tag）
    H.truthy(ab:add_tag("state.cc.stun"))
    H.truthy(ab:add_tag("state.cc.silence"))
    H.falsy(ab:remove_tag("state.cc"))
    H.truthy(ab:has_tag("state.cc"))
    H.truthy(ab:remove_tag("state.cc.stun"))
    H.truthy(ab:has_tag("state.cc"))
    H.truthy(ab:remove_tag("state.cc.silence"))
    H.falsy(ab:has_tag("state.cc"))
    H.falsy(ab:has_tag("state"))

    -- 运行中技能 activation_owned_tags + 父前缀阻塞 + 取消子技能 + 存读档保持计数
    H.truthy(ab:activate("heavy_combo").ok)
    H.truthy(ab:has_tag("state.combat"))
    local blk_l = ab:activate("light_jab")
    H.falsy(blk_l.ok)
    H.eq("blocked_by_tag", blk_l.reason)
    H.eq("ability.attack", blk_l.detail)

    local blk_s = ab:activate("cast_shield")
    H.falsy(blk_s.ok)
    H.eq("blocked_by_tag", blk_s.reason)
    H.eq("state.combat", blk_s.detail)

    local rec = rt:save_record()
    local restored = rt:restore(rec)
    local r_ab = restored:capability("abilities")
    H.truthy(r_ab:has_tag("state.combat"))
    H.eq(1, r_ab:cancel_by_tag("ability.attack"))
    H.falsy(r_ab:has_tag("state.combat"))
    H.truthy(r_ab:activate("light_jab").ok)
end)

H.test("abilities & status_effects: 周期性 DoT/HoT 跨模块联动、结转、钳制与存读档", function()
    local headless = require("adapters.headless.adapter")
    local json = require("kernel.multi.json")

    local periodic_events = {}
    local files = {
        ["game-config.json"] = json.encode({
            version = 1,
            gameId = "periodic_dot_hot",
            statusEffectsFile = "fx.json",
            abilitiesFile = "abilities.json",
        }),
        ["fx.json"] = json.encode({
            burn_dot = {
                tags = { "state.debuff.burn" },
                stack_policy = "stack",
                max_stacks = 3,
                period_ticks = 2,
                periodic_attr = "hp",
                periodic_delta = -5,
                trigger_on_apply = true,
                scale_by_stacks = true,
            },
            fixed_regen = {
                tags = { "state.buff.hot" },
                stack_policy = "stack",
                max_stacks = 2,
                period_ticks = 3,
                periodic_attr = "hp",
                periodic_delta = 6,
                trigger_on_apply = false,
                scale_by_stacks = false,
            },
        }),
        ["abilities.json"] = json.encode({
            attributes = {
                max_hp = { base = 100, min = 1 },
                hp = { base = 95, min = 0, max_attr = "max_hp" },
            },
            abilities = {},
        }),
    }

    local rt = headless.new_runtime({
        files = files,
        manifest = { game_config = "game-config.json" },
        listeners = {
            function(ev, p)
                if ev == "ability_periodic_applied" then
                    periodic_events[#periodic_events + 1] = p
                end
            end,
        },
    })
    rt:new_game()
    local fx = rt:capability("status_effects")
    local ab = rt:capability("abilities")

    -- 1. 挂上即触 (-5 => 90)
    fx:apply("burn_dot", 5)
    H.eq(90, ab:get_attr_base("hp"))
    H.eq(1, #periodic_events)
    H.eq(-5, periodic_events[1].applied_delta)

    fx:apply("burn_dot", 5)
    fx:apply("fixed_regen", 7)
    fx:apply("fixed_regen", 7)
    H.eq(2, fx:stacks("fixed_regen"))

    -- 2. 推进 3 tick：burn 触发 -10 (余 1 tick 结转)，regen 触发 +6 => 86
    fx:tick(3)
    H.eq(86, ab:get_attr_base("hp"))

    -- 3. 存读档恢复后再推进 3 tick：burn 在余 2 tick 内仅再触发 1 次(-10 => 76)后过期，regen 触发 +6 => 82
    local rec = rt:save_record()
    periodic_events = {}
    local restored = rt:restore(rec)
    local r_fx = restored:capability("status_effects")
    local r_ab = restored:capability("abilities")
    H.eq(86, r_ab:get_attr_base("hp"))

    local expired = r_fx:tick(3)
    H.eq(1, #expired)
    H.eq("burn_dot", expired[1])
    H.eq(82, r_ab:get_attr_base("hp"))
    H.eq(2, #periodic_events)

    -- 4. 上下限钳制与 applied_delta 校验
    r_ab:set_attr_base("hp", 98)
    r_fx:tick(3)
    r_fx:apply("fixed_regen", 4)
    periodic_events = {}
    r_fx:tick(3)
    H.eq(100, r_ab:get_attr_base("hp"))
    H.eq(1, #periodic_events)
    H.eq(2, periodic_events[1].applied_delta)

    r_ab:set_attr_base("hp", 3)
    periodic_events = {}
    r_fx:apply("burn_dot", 2)
    H.eq(0, r_ab:get_attr_base("hp"))
    H.eq(1, #periodic_events)
    H.eq(-3, periodic_events[1].applied_delta)
end)

H.test("hardening: P0 回归（环检测/Tag边界/永久Buff/循环deepcopy/单遍插值/校验/退订）", function()
    local util = require("kernel.util")
    local session_state = require("kernel.multi.session_state")
    local net_sync = require("kernel.multi.net_sync")
    local headless = require("adapters.headless.adapter")
    local json = require("kernel.multi.json")

    -- 1. util.is_integer 拒斥 ±Inf/NaN；deepcopy 支持循环引用
    H.falsy(util.is_integer(math.huge))
    H.falsy(util.is_integer(-math.huge))
    H.falsy(util.is_integer(0 / 0))
    local cyc = { name = "root" }
    cyc.self = cyc
    local cyc_copy = util.deepcopy(cyc)
    H.eq("root", cyc_copy.name)
    H.truthy(cyc_copy.self == cyc_copy)

    -- 2. session_state.on_event 返回退订函数且 publish 使用快照
    local st = session_state.new()
    local fired = 0
    local unsub
    unsub = session_state.on_event(st, function()
        fired = fired + 1
        session_state.on_event(st, function() fired = fired + 100 end)
    end)
    session_state.publish(st, "ping", {})
    H.eq(1, fired)
    H.truthy(unsub())
    H.falsy(unsub())

    -- 3. runtime 透传含环的 net_sync.transport（不栈溢出且保留原始引用）
    local client, server = net_sync.new_loopback_pair()
    local rt_net = headless.new_runtime({
        content = { game_config = { version = 1, gameId = "net_ref" } },
        enable = { net_sync = { transport = client } },
    })
    rt_net:new_game()
    local net = rt_net:capability("net_sync")
    net:connect("127.0.0.1:7777")
    H.eq("connected", server:state())

    -- 4. max_attr 互环检测
    local ok_cycle = pcall(function()
        local rt_bad = headless.new_runtime({
            files = {
                ["game-config.json"] = json.encode({ version = 1, gameId = "bad_attr", abilitiesFile = "ab.json" }),
                ["ab.json"] = json.encode({
                    attributes = {
                        a = { base = 10, max_attr = "b" },
                        b = { base = 10, max_attr = "a" },
                    },
                    abilities = {},
                }),
            },
            manifest = { game_config = "game-config.json" },
        })
        rt_bad:new_game()
    end)
    H.falsy(ok_cycle)

    -- 5. 畸形点分 Tag（"a..b" 不产生伪前缀 "a."）+ 永久 Buff 不被限时 refresh/stack 降级
    local rt_fx = headless.new_runtime({
        files = {
            ["game-config.json"] = json.encode({
                version = 1, gameId = "fx_hard", statusEffectsFile = "fx.json", abilitiesFile = "ab.json",
            }),
            ["fx.json"] = json.encode({
                aura = { tags = { "a..b" }, stack_policy = "refresh" },
                perm_stack = { tags = { "buff.perm" }, stack_policy = "stack", max_stacks = 3 },
            }),
            ["ab.json"] = json.encode({ attributes = {}, abilities = {} }),
        },
        manifest = { game_config = "game-config.json" },
    })
    rt_fx:new_game()
    local fx = rt_fx:capability("status_effects")
    local ab = rt_fx:capability("abilities")

    fx:apply("aura", 5)
    H.truthy(fx:has_tag("a"))
    H.truthy(fx:has_tag("a..b"))
    H.falsy(fx:has_tag("a."))

    fx:apply("perm_stack", nil)
    fx:apply("perm_stack", 2)
    fx:tick(10)
    H.truthy(fx:has("perm_stack"))
    H.eq(2, fx:stacks("perm_stack"))

    -- 6. validate 拒绝未知键与非法参数
    H.truthy(ab:validate({ next_seq = 1, attr_bases = {}, loose_tags = {}, cooldowns = {}, active = {}, bogus = 1 }) ~= nil)
    H.truthy(fx:validate({ next_seq = 1, active = { { id = "aura", stacks = 1, remaining = 1, permanent = false, seq = 1, extra = 1 } } }) ~= nil)

    -- 7. localization 单遍插值防止二次展开
    local rt_loc = headless.new_runtime({
        content = {
            localization = {
                default_locale = "zh",
                locales = { zh = { greet = "hi {name} / $secret$" } },
            },
        },
    })
    rt_loc:new_game()
    local loc = rt_loc:capability("localization")
    H.eq("hi $secret$ / TOP", loc:t("greet", { name = "$secret$", secret = "TOP" }))

    -- 8. 异常路径穿越拒绝
    local ok_trav = pcall(function()
        headless.fs_content_source(".").read_text("../../etc/passwd")
    end)
    H.falsy(ok_trav)
end)

H.test("iteration2: json 安全上限、重复键拒绝与 net_sync 环形缓冲/通道/浮点通道归一", function()
    local json = require("kernel.multi.json")
    local net_sync = require("kernel.multi.net_sync")
    local headless = require("adapters.headless.adapter")

    -- 1. JSON max_depth 上限、max_bytes、max_nodes 与 reject_duplicate_keys
    H.falsy(pcall(json.decode, "{}", { max_depth = 257 }))
    H.falsy(pcall(json.decode, '{"a":123456}', { max_bytes = 5 }))
    H.falsy(pcall(json.decode, "[1,2,3,4,5]", { max_nodes = 3 }))
    H.falsy(pcall(json.decode, '{"a":1,"a":2}', { reject_duplicate_keys = true }))
    H.eq(2, json.decode('{"a":1,"a":2}').a)

    -- 2. net_sync O(1) 环形输入缓冲、last_acked_seq、remove_entity、clear、channel handler 与浮点通道 2.0
    local client, server = net_sync.new_loopback_pair()
    local ch_events = 0
    local rt = headless.new_runtime({
        content = { game_config = { version = 1, gameId = "net_iter2" } },
        enable = { net_sync = { transport = client, max_pending_inputs = 3 } },
        listeners = {
            function(ev)
                if ev == "net_channel_2" then ch_events = ch_events + 1 end
            end,
        },
    })
    rt:new_game()
    local net = rt:capability("net_sync")
    for i = 1, 5 do
        net:push_local_input(i * 0.1, { idx = i })
    end
    H.eq(3, net:pending_input_count())
    local kept = net:acknowledge_inputs(3)
    H.eq(2, #kept)
    H.eq(4, kept[1].seq)
    H.eq(5, kept[2].seq)
    H.eq(3, net:last_acked_seq())

    net:ingest_snapshot("e1", 1.0, { x = 1, y = 0, z = 0 })
    H.truthy(net:remove_entity("e1"))
    H.falsy(net:remove_entity("e1"))
    net:ingest_snapshot("e2", 1.0, { x = 2, y = 0, z = 0 })
    net:clear()
    H.eq(0, net:tracked_entity_count())
    H.eq(0, net:pending_input_count())

    local direct_hits = 0
    local unsub = net:register_channel_handler(2, function() direct_hits = direct_hits + 1 end)
    net:connect("127.0.0.1:8888")
    server:send(2, { ok = true }, true)
    net:pump(0.1)
    H.eq(1, direct_hits)
    H.eq(1, ch_events)
    H.truthy(unsub())
    -- 浮点通道 2.0 在 Lua 5.3/5.4/5.5 下也应归一路由至 net_channel_2
    server:send(2.0, { ok = true }, true)
    net:pump(0.1)
    H.eq(1, direct_hits)
    H.eq(2, ch_events)
end)

H.test("post-audit regressions: duplicate null json key, confirm_execution guards, -0.0/NaN net_sync, session token, trigger_on_apply", function()
    local json = require("kernel.multi.json")
    local net_sync = require("kernel.multi.net_sync")
    local session_state = require("kernel.multi.session_state")
    local headless = require("adapters.headless.adapter")

    -- 1. json reject_duplicate_keys 必须拦截首值为 null 的重复键
    H.falsy(pcall(json.decode, '{"a":null,"a":1}', { reject_duplicate_keys = true }))
    H.falsy(pcall(json.decode, '{"a":null,"a":null}', { reject_duplicate_keys = true }))
    H.truthy(pcall(json.decode, '{"a":null,"b":1}', { reject_duplicate_keys = true }))

    -- 2. confirm_execution 必须拒绝未激活 / 非 active 阶段 / 重复确认
    local rt_ab = headless.new_runtime({
        content = {
            game_config = { version = 1, gameId = "confirm_guard" },
            abilities = {
                attributes = {},
                abilities = {
                    swing = { startup_ticks = 1, active_ticks = 2, recovery_ticks = 1 },
                },
            },
        },
    })
    rt_ab:new_game()
    local ab = rt_ab:capability("abilities")
    H.falsy(pcall(ab.confirm_execution, ab, "swing")) -- 未激活
    H.truthy(ab:activate("swing").ok)
    H.falsy(pcall(ab.confirm_execution, ab, "swing")) -- startup 阶段
    ab:tick(1)
    H.truthy(pcall(ab.confirm_execution, ab, "swing")) -- active 阶段首次确认
    H.falsy(pcall(ab.confirm_execution, ab, "swing")) -- 重复确认拒绝

    -- 3. net_sync -0.0 通道归一、NaN 拒绝与 bind_transport 断开旧传输
    local c1, s1 = net_sync.new_loopback_pair()
    local c2 = net_sync.new_loopback_pair()
    local ch0_events = 0
    local rt_net = headless.new_runtime({
        content = { game_config = { version = 1, gameId = "net_negzero" } },
        enable = { net_sync = { transport = c1 } },
        listeners = {
            function(ev)
                if ev == "net_channel_0" then ch0_events = ch0_events + 1 end
            end,
        },
    })
    rt_net:new_game()
    local net = rt_net:capability("net_sync")
    H.falsy(pcall(net.register_channel_handler, net, 0 / 0, function() end))
    local h0 = 0
    net:register_channel_handler(0, function() h0 = h0 + 1 end)
    net:connect("127.0.0.1:9000")
    s1:send(-0.0, { ok = true }, true)
    net:pump(0.1)
    H.eq(1, h0)
    H.eq(1, ch0_events)
    net:bind_transport(c2)
    H.eq("disconnected", c1:state())

    -- 4. session_state 同一函数重复注册时，解绑第一个只移除第一个
    local st = session_state.new()
    local calls = 0
    local fn = function() calls = calls + 1 end
    local u1 = session_state.on_event(st, fn)
    local u2 = session_state.on_event(st, fn)
    H.truthy(u1())
    H.falsy(u1())
    session_state.publish(st, "ping", {})
    H.eq(1, calls)
    H.truthy(u2())
    session_state.publish(st, "ping", {})
    H.eq(1, calls)

    -- 5. status_effects 首次 apply trigger_on_apply 回调内若移除自身，应返回 0 栈
    local fx
    local rt_fx = headless.new_runtime({
        content = {
            game_config = { version = 1, gameId = "fx_rm_self" },
            status_effects = {
                pulse = {
                    stack_policy = "stack",
                    max_stacks = 3,
                    period_ticks = 2,
                    periodic_attr = "hp",
                    periodic_delta = -5,
                    trigger_on_apply = true,
                },
            },
        },
        listeners = {
            function(ev, p)
                if ev == "status_effect_periodic" and p.effect_id == "pulse" and fx ~= nil then
                    fx:remove("pulse")
                end
            end,
        },
    })
    rt_fx:new_game()
    fx = rt_fx:capability("status_effects")
    H.eq(0, fx:apply("pulse", 5))
end)
