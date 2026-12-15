-- tests/test_abilities.lua -- 类 UE GAS 技能、属性集与 Tag 裁决能力验收测试。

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

H.test("[abilities] GAS 全链路：Tag门控、原子扣耗、阶段时间轴、命中联动Buff、闪避打断与存读恢复", function()
    local headless = require("adapters.headless.adapter")
    local json = require("kernel.multi.json")

    local events = {}
    local files = {
        ["game-config.json"] = json.encode({
            version = 1,
            gameId = "gas_action_demo",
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
                light_slash = {
                    tags = { "ability.light", "ability.attack" },
                    activation_blocked_tags = { "state.stunned" },
                    costs = { { attr = "stamina", amount = 15 } },
                    cooldown_ticks = 2,
                    startup_ticks = 1,
                    active_ticks = 1,
                    recovery_ticks = 1,
                    cue_id = "cue.light",
                },
                heavy_cleave = {
                    tags = { "ability.heavy", "ability.attack" },
                    activation_blocked_tags = { "state.stunned" },
                    block_abilities_with_tags = { "ability.light" },
                    costs = { { attr = "stamina", amount = 35 } },
                    cooldown_ticks = 5,
                    startup_ticks = 1,
                    active_ticks = 2,
                    recovery_ticks = 2,
                    self_effects_on_hit = { { id = "trance", duration_ticks = 8 } },
                    cue_id = "cue.cleave",
                },
                dodge_roll = {
                    tags = { "ability.dodge" },
                    activation_blocked_tags = { "state.stunned" },
                    activation_owned_tags = { "state.invulnerable" },
                    cancel_abilities_with_tags = { "ability.attack" },
                    costs = { { attr = "stamina", amount = 20 } },
                    cooldown_ticks = 3,
                    startup_ticks = 0,
                    active_ticks = 2,
                    recovery_ticks = 1,
                    cue_id = "cue.dodge",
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

    -- Buff 修改 max_hp 并保持属性实时求值联动
    fx:apply("vitality", 10)
    H.eq(150, ab:get_attr_current("max_hp"))

    -- 眩晕状态阻止激活，零耗费、零冷却
    fx:apply("stun", 2)
    local blocked = ab:activate("heavy_cleave")
    H.falsy(blocked.ok)
    H.eq("blocked_by_tag", blocked.reason)
    H.eq(100, ab:get_attr_current("stamina"))
    H.eq(0, ab:cooldown("heavy_cleave"))

    fx:remove("stun")

    -- 激活重击进入 startup，同时互斥阻塞 light_slash
    local r = ab:activate("heavy_cleave")
    H.truthy(r.ok)
    H.eq(65, ab:get_attr_current("stamina"))
    H.eq(5, ab:cooldown("heavy_cleave"))
    local ph, rem = ab:active_phase("heavy_cleave")
    H.eq("startup", ph)
    H.eq(1, rem)

    local light_blocked = ab:activate("light_slash")
    H.falsy(light_blocked.ok)
    H.eq("blocked_by_tag", light_blocked.reason)

    -- 推进 1 tick -> 进入 active 判定窗并发出 hitbox_window + 确认命中联动 stance Buff
    ab:tick(1)
    ph, rem = ab:active_phase("heavy_cleave")
    H.eq("active", ph)
    ab:confirm_hit("heavy_cleave", { "mob_1" })
    H.eq(35, ab:get_attr_current("attack"))

    -- 闪避打断重击，附带无敌 Tag 并消耗体力
    local dr = ab:activate("dodge_roll")
    H.truthy(dr.ok)
    H.falsy(ab:is_active("heavy_cleave"))
    H.truthy(ab:has_tag("state.invulnerable"))
    H.eq(45, ab:get_attr_current("stamina"))

    -- 推进 3 tick 结束闪避并清理无敌 Tag，重击冷却剩 1
    H.eq(1, ab:tick(3))
    H.falsy(ab:has_tag("state.invulnerable"))
    H.eq(1, ab:cooldown("heavy_cleave"))

    -- 存读档恢复验证
    ab:add_tag("state.berserk")
    local rec = rt:save_record()
    local restored = rt:restore(rec)
    local r_ab = restored:capability("abilities")
    H.truthy(r_ab:has_tag("state.berserk"))
    H.eq(45, r_ab:get_attr_current("stamina"))
    H.eq(1, r_ab:cooldown("heavy_cleave"))
    H.eq(35, r_ab:get_attr_current("attack"))
end)
