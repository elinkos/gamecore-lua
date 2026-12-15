-- tests/test_net_sync.lua -- 可选联网同步能力模块（kernel/multi/net_sync.lua）验收测试。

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

H.test("[net_sync] 静态隔离守卫：仅允许 kernel.util 与 session_state，零引擎/legacy 污染", function()
    local src = read_source("kernel/multi/net_sync.lua")
    for mod in src:gmatch('require%(%s*"([%w%._]+)"%s*%)') do
        H.truthy(mod == "kernel.util" or mod == "kernel.multi.session_state", "net_sync 越界 require: " .. mod)
    end
    for _, banned in ipairs({ "loadstring", "dofile", "io.", "os.", "sys.", "love.", "debug." }) do
        H.falsy(src:find(banned, 1, true) ~= nil, "net_sync 禁止出现字样: " .. banned)
    end
    for _, k in ipairs(FORBIDDEN_LEGACY) do package.loaded[k] = nil end
    require("kernel.multi.net_sync")
    for _, k in ipairs(FORBIDDEN_LEGACY) do
        H.eq(nil, package.loaded[k], "require net_sync 不得拉起 legacy: " .. k)
    end
end)

H.test("[net_sync] 运行时按需挂载、回环延迟收发、事件联动 Buff 与无存档污染", function()
    local net_sync = require("kernel.multi.net_sync")
    local headless = require("adapters.headless.adapter")
    local json = require("kernel.multi.json")

    local client, server, ctrl = net_sync.new_loopback_pair({ one_way_latency = 0.05 })
    local events_seen = 0
    local rt

    rt = headless.new_runtime({
        files = {
            ["game-config.json"] = json.encode({
                version = 1,
                gameId = "mmo_client_demo",
                statusEffectsFile = "fx.json",
                netSync = { interpolation_delay = 0.10, max_extrapolation = 0.15 },
            }),
            ["fx.json"] = json.encode({
                fury = { tags = { "combat" }, stack_policy = "stack", max_stacks = 3, modifiers = { { stat = "atk", op = "flat", value = 15 } } },
            }),
        },
        manifest = { game_config = "game-config.json" },
        net_transport = client,
        listeners = {
            function(ev, pkt)
                if ev == "net_channel_2" and type(pkt) == "table" and pkt.payload and pkt.payload.grant_fury then
                    events_seen = events_seen + 1
                    rt:capability("status_effects"):apply("fury", 5)
                end
            end,
        },
    })

    rt:new_game()
    local net = rt:capability("net_sync")
    net:connect("arena-1.invalid:7000")
    H.eq("connected", net:state())
    H.eq(0.10, net:rtt())

    -- 服务端可靠频道发一条施加权威 Buff 消息
    H.truthy(server:send(2, { grant_fury = true }, true))
    -- 延迟未到 50ms
    ctrl.advance_time(0.02)
    H.eq(0, net:pump(0.02))
    H.eq(0, events_seen)

    -- 推进超过 50ms，客户端收包并由事件总线联动 status_effects
    ctrl.advance_time(0.04)
    H.eq(1, net:pump(0.04))
    H.eq(1, events_seen)
    H.eq(115, rt:capability("status_effects"):evaluate_stat(100, "atk"))

    -- 存读档检查：net_sync 为空瞬态节，不向本地存档注入无关网络垃圾
    local save_rec = rt:save_record()
    H.truthy(type(save_rec.sections.net_sync.data) == "table")
    H.eq(nil, next(save_rec.sections.net_sync.data))
    local restored = rt:restore(save_rec)
    H.truthy(rt:has_capability("net_sync"))
    H.truthy(restored:capability("net_sync") ~= nil)
end)

H.test("[net_sync] 预测缓冲重演纠偏（平滑混合 vs 硬吸附）与远端实体快照跨pi插值/外推/AOI清理", function()
    local multi = require("kernel.multi.game")
    local net_sync = require("kernel.multi.net_sync")

    local game = multi.new_game({
        game_id = "sync-math",
        capabilities = { net_sync.def({ max_pending_inputs = 8, max_snapshots_per_entity = 4, max_extrapolation = 0.15 }) },
    })
    local net = game:capability("net_sync")

    for i = 1, 4 do
        local seq = net:push_local_input(i * 0.05, { dx = 1, dy = 0 })
        H.eq(i, seq)
    end
    H.eq(4, net:pending_input_count())

    local function step_fn(pos, frame)
        return { x = pos.x + frame.input.dx, y = pos.y + frame.input.dy }
    end

    -- seq 1..2 被确认在 (1.6, 0)，重演 3,4 得 (3.6, 0)，当前预测 (4.0, 0) 误差 0.4 <= 1.0，平滑混合 0.5 -> 3.8
    local smooth = net:reconcile_position({ x = 1.6, y = 0 }, 2, step_fn, { x = 4.0, y = 0 }, 1.0, 0.5)
    H.falsy(smooth.snapped)
    H.eq(2, smooth.replayed_inputs)
    H.truthy(math.abs(smooth.x - 3.8) < 1e-6)
    H.eq(2, net:pending_input_count())

    -- 偏差超阈值 1.5 -> 硬吸附
    local snap = net:reconcile_position({ x = 0, y = 0 }, 2, step_fn, { x = 10, y = 0 }, 1.5, 0.25)
    H.truthy(snap.snapped)
    H.truthy(math.abs(snap.x - 2.0) < 1e-6)

    -- 远端实体乱序快照 + 跨越 ±pi 角度插值 + 有界外推 + AOI 淘汰
    net:ingest_snapshot(101, 0.30, { x = 30, y = 0, yaw = -3.0, state_flags = 2, hp = 80, max_hp = 100 })
    net:ingest_snapshot(101, 0.10, { x = 10, y = 0, yaw = 3.0, state_flags = 1, hp = 100, max_hp = 100 })
    net:ingest_snapshot(101, 0.20, { x = 20, y = 0, yaw = math.pi, state_flags = 1, hp = 90, max_hp = 100 })

    local mid = net:sample_entity(101, 0.15)
    H.falsy(mid.extrapolated)
    H.truthy(math.abs(mid.x - 15) < 1e-6)

    local wrap_mid = net:sample_entity(101, 0.25)
    H.truthy(math.abs(wrap_mid.yaw) > 3.0, "跨 pi 边界插值走最短弧")

    local extrap = net:sample_entity(101, 1.00)
    H.truthy(extrap.extrapolated)
    H.truthy(math.abs(extrap.x - 45) < 1e-6, "外推不得突破 max_extrapolation=0.15s 上限")

    net:ingest_snapshot(202, 5.00, { x = 1, y = 0 })
    H.eq(2, net:tracked_entity_count())
    H.eq(1, net:prune_entities(5.10, 1.0))
    H.eq(1, net:tracked_entity_count())
    H.eq(nil, net:sample_entity(101, 0.20))
end)
