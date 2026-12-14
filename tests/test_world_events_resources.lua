-- tests/test_world_events_resources.lua -- 世界事件资源效果桥专项（合同
-- .zcode/world-events-effects-contract.md 2026-11-30 §3.1/§7）。
-- 验收组：①静态守卫（require 白名单/legacy 零连带）②wire/def 形状 ③触发恰一次应用
-- ④blocked 响亮（资源侧零副作用）⑤无映射事件零操作 ⑥双会话隔离 ⑦存档节空+恢复续接
-- ⑧未装桥透传（显式组合语义）⑨内容非法键装配期拒绝。

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local world_events_cap = require("kernel.multi.world_events")
local wallet_cap = require("kernel.multi.resources.wallet")
local inventory_cap = require("kernel.multi.resources.inventory")
local transact_cap = require("kernel.multi.resources.transact")
local rules_cap = require("kernel.multi.resources.rules")
local bridge = require("kernel.multi.world_events_resources")

local ROOT_DIR = debug.getinfo(1, "S").source:gsub("^@", "")
    :match("^(.*)[/\\][^/\\]+$"):match("^(.*)[/\\][^/\\]+$") or "."

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
local BRIDGE_SOURCES = { "kernel/multi/world_events_resources.lua" }
local BRIDGE_WHITELIST = {
    "kernel.util", "kernel.multi.session_state", "kernel.multi.resources.txn_gate",
}

local function read_source(rel)
    local file = io.open(ROOT_DIR .. "/" .. rel, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. rel)
    end
    local text = file:read("*a")
    file:close()
    return text
end

local function scan_requires(src, whitelist, where)
    for mod in src:gmatch("require%(%s*\"([%w%.]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then ok = true break end
        end
        if not ok then
            H.fail(where .. "：require 越界 " .. mod)
        end
    end
end

local event_reward = {
    id = "ev_reward", name = "补给", description = "描述", trigger = "explore",
    effects = { resources = { transact = { effects = { grant_currencies = { coin = 5 } } } } },
}
local event_plain = { id = "ev_plain", name = "无事", description = "描述", trigger = "plain" }

local function content(events, balances)
    return {
        world_events = { format = "world_events.v1", version = 1, events = events },
        wallet = { currencies = balances or { coin = 100 } },
        inventory = { items = { herb = { name = "药草" } } },
    }
end

local function base_caps(kit)
    return {
        world_events_cap.def(),
        wallet_cap.def(),
        inventory_cap.def(),
        transact_cap.def(),
        rules_cap.def(),
        bridge.def{ kit = kit, effects = true },
    }
end

local function compose(session_id, events, balances, kit)
    kit = kit or bridge.wire{ effects = true }
    return multi.new_game{
        game_id = session_id,
        capabilities = base_caps(kit),
        content = content(events, balances),
    }
end

H.test("①静态守卫：require 白名单恰 util/session_state/txn_gate，legacy 零连带", function()
    for _, rel in ipairs(BRIDGE_SOURCES) do
        scan_requires(read_source(rel), BRIDGE_WHITELIST, rel)
    end
    local game = compose("static-guard", { event_reward })
    game:capability("world_events"):try_trigger("explore")
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail("静态守卫：package.loaded 出现被禁 legacy 模块 " .. name)
        end
    end
end)

H.test("②wire/def 形状：模式/未知键/kit 产物校验", function()
    H.expect_error_code("invalid_argument", bridge.wire, { effects = false })
    H.expect_error_code("invalid_argument", bridge.wire, { effects = "yes" })
    H.expect_error_code("invalid_argument", bridge.wire, { nope = 1 })
    H.expect_error_code("invalid_argument", bridge.def, { kit = {}, effects = true })
    H.expect_error_code("invalid_argument", bridge.def, { kit = bridge.wire{ effects = true }, effects = false })
    H.expect_error_code("invalid_argument", bridge.def, { kit = bridge.wire{ effects = true }, nope = 1 })
end)

H.test("③触发恰一次应用：world_event_triggered → grant_currencies", function()
    local game = compose("apply-ok", { event_reward })
    local world = game:capability("world_events")
    local hit = world:try_trigger("explore")
    H.truthy(hit ~= nil and hit.event ~= nil and hit.event.id == "ev_reward",
        "单事件权重池 explore 必命中")
    H.eq(game:capability("wallet"):balances_view().coin, 105, "资源效果经 rules 三段提交")
    H.eq(world:total_triggered(), 1, "引擎计数恰一次")
end)

H.test("④blocked 响亮：余额不足 → world_event_effects_blocked，资源侧零副作用", function()
    local events = { {
        id = "ev_cost", name = "缴费", description = "描述", trigger = "explore",
        effects = { resources = { transact = { effects = { charge = { coin = 1000 } } } } },
    } }
    local game = compose("apply-blocked", events)
    local world = game:capability("world_events")
    H.expect_error_code("world_event_effects_blocked",
        function() world:try_trigger("explore") end)
    H.eq(game:capability("wallet"):balances_view().coin, 100, "资源侧零副作用")
end)

H.test("⑤无映射事件零操作", function()
    local game = compose("no-map", { event_reward, event_plain })
    local world = game:capability("world_events")
    local hit = world:try_trigger("plain")
    H.truthy(hit ~= nil and hit.event.id == "ev_plain", "plain 池命中")
    H.eq(game:capability("wallet"):balances_view().coin, 100, "无 resources 映射零操作")
    world:try_trigger("explore")
    H.eq(game:capability("wallet"):balances_view().coin, 105, "有映射事件照常应用")
end)

H.test("⑥双会话隔离：kit 复用 → invalid_argument", function()
    local kit = bridge.wire{ effects = true }
    compose("iso-a", { event_reward }, nil, kit)
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "iso-b",
        capabilities = base_caps(kit),
        content = content({ event_reward }),
    })
end)

H.test("⑦存档节空 + 恢复续接（restore 重 wire）", function()
    local kit = bridge.wire{ effects = true }
    local game = compose("save-load", { event_reward }, nil, kit)
    game:capability("world_events"):try_trigger("explore")
    local record = game:save()
    local sec = record.sections["world_events_resources"]
    H.truthy(util.is_table(sec) and sec.version == 1
        and util.is_table(sec.data) and next(sec.data) == nil,
        "桥存档节恒空（{version=1, data={}}）")
    local kit2 = bridge.wire{ effects = true }
    local game2 = multi.restore(record, {
        capabilities = base_caps(kit2),
        content = content({ event_reward }),
    })
    H.truthy(game2:capability("world_events"):has_seen("ev_reward"), "恢复态保持 seen")
    game2:capability("world_events"):try_trigger("explore")
    H.eq(game2:capability("wallet"):balances_view().coin, 110, "恢复后触发续接应用（105+5）")
end)

H.test("⑧未装桥透传：事件照常触发，资源效果不应用", function()
    local game = multi.new_game{
        game_id = "no-bridge",
        capabilities = { world_events_cap.def(), wallet_cap.def(), inventory_cap.def() },
        content = content({ event_reward }),
    }
    local hit = game:capability("world_events"):try_trigger("explore")
    H.truthy(hit ~= nil, "引擎透传不报错")
    H.eq(game:capability("wallet"):balances_view().coin, 100, "未装桥零应用")
end)

H.test("⑨内容非法键装配期拒绝", function()
    local bad = { {
        id = "ev_bad", name = "坏键", description = "描述", trigger = "explore",
        effects = { resources = { nope = {} } },
    } }
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "bad-key",
        capabilities = base_caps(bridge.wire{ effects = true }),
        content = content(bad),
    })
end)
