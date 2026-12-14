-- examples/multi_cross_engine/cross_engine_example.lua -- 跨引擎通用核心最小运行示例。
local source_info = debug.getinfo(1, "S").source:gsub("^@", "")
local example_dir = source_info:match("^(.*)[/\\][^/\\]+$") or "."
local root_dir = example_dir:match("^(.*)[/\\][^/\\]+$")
root_dir = root_dir and root_dir:match("^(.*)[/\\][^/\\]+$") or "."
package.path = root_dir .. "/?.lua;" .. root_dir .. "/?/init.lua;" .. package.path

local headless = require("adapters.headless.adapter")

local rt = headless.new_runtime({
    game_id = "cross_genre_sample",
    content = {
        localization = {
            default_locale = "zh-CN",
            fallback_chain = { "en-US" },
            locales = {
                ["zh-CN"] = { status = "护甲={armor}，信用点={credit}" },
                ["en-US"] = { status = "Armor={armor}, Credits={credit}" },
            },
        },
        status_effects = {
            power_shield = {
                tags = { "defense" },
                stack_policy = "stack",
                max_stacks = 3,
                modifiers = { { stat = "armor", op = "flat", value = 10 } },
            },
        },
        quests = {
            reach_hub = {
                title = "抵达枢纽",
                objectives = { { id = "arrive", target_count = 1 } },
                rewards = { transact = { effects = { grant_currencies = { credit = 100 } } } },
            },
        },
        wallet = { currencies = { credit = 50 } },
        inventory = { items = {} },
    },
    enable = {
        wallet = true,
        inventory = true,
        transact = true,
        rules = true,
        localization = true,
        status_effects = true,
        simulation = { step_dt = 0.05, max_substeps = 8 },
        utility_ai = true,
        quests = { allow_rewards = true },
    },
})

local game = rt:new_game()
local sim = game:capability("simulation")
local effects = game:capability("status_effects")
local loc = game:capability("localization")
local ai = game:capability("utility_ai")
local quests = game:capability("quests")

sim:schedule_after("buff_tick", 2, 1)
sim:step(0.1)
effects:apply("power_shield", 3)
effects:apply("power_shield", 3)

local best_action = ai:decide({
    { id = "repair", base_weight = 1.0, considerations = { { score = 0.8 } } },
    { id = "attack", base_weight = 1.0, considerations = { { score = 0.4 } } },
})
assert(best_action.id == "repair")

assert(quests:accept("reach_hub").success)
assert(quests:advance("reach_hub", "arrive", 1).success)
assert(quests:complete("reach_hub").success)

local armor = effects:evaluate_stat(5, "armor")
local credit = game:capability("wallet"):balance("credit")
print(loc:t("status", { armor = armor, credit = credit }))
loc:set_locale("en-US")
print(loc:t("status", { armor = armor, credit = credit }))
print("EXAMPLE-MULTI-CROSS-ENGINE-PASS")
