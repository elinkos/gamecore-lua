-- tests/test_world_events_story.lua -- world_events↔story 事件剧情联动桥专项验收（2026-11-22）。
-- 依据：合同 .zcode/world-events-story-contract.md §5 用例矩阵 + ask 逐条（通知只入队/
-- 显式 drain/busy 不抢/真实完成才确认/失败保留/实例 id 去重不按 event_id 吞/待派发与
-- 挂起关联持久化/确认不得重复领奖/通知异常一致状态/load 期零事件零剧情/未知映射策略
-- 显式/双会话重入有界/不默认订阅 clock·MUD/不改 world_events 源）。
--
-- 验收组：①静态守卫与加载隔离 ②工厂与注册依赖面 ③纯会话对照 ④通知只入队与实例化
-- ⑤drain 完成路径 ⑥drain 挂起路径与关联持久 ⑦显式 confirm 闸 ⑧busy 不抢
-- ⑨失败保留与重试（推进栈内 drain → story_reentry）⑩去重与镜像（已知限制固化）
-- ⑪通知异常一致状态 ⑫存读往返与确认跨档幂等 ⑬坏档逐条 ⑭双会话隔离与 def 复用
-- ⑮派发预算 64/65 边界 ⑯drain 中经剧情命令桥再入通知有界续派 ⑰回归终检。
--
-- 共享 Lua 状态说明（test_story_time_keys.lua 同口径）：既有 legacy 测试已把被禁模块
-- 载入 package.loaded，隔离断言采用"清缓存 → 重新加载新入口 → 断言被禁键仍为 nil"。
-- 派发语义依据（合同 §3，2026-11-22 实读）：kernel/multi/world_events.lua:781-787
-- （world_event_triggered 载荷冻结）、kernel/multi/story.lua:474-491（推进门闩）/
-- :516-523（start）/:580-589（is_busy/is_segment_completed）；kernel/multi/story_time_keys.lua:
-- 308-339（drain 先例）；kernel/multi/save_sections.lua:204-267（校验全过才回填）。

local H = require("tests.helpers")
-- 基线增量统计（test_story_time_keys.lua 口径）：公共入口下前序模块的通过/失败不进入本汇总。
local base_passed, base_failed = H.results.passed, H.results.failed
local util = require("kernel.util")
local multi = require("kernel.multi.game")

-- 模块引用在 ①b 加载隔离用例内清缓存后统一重新加载（此后全部用例使用该批实例）。
local world_events_cap, story_cap, bridge

-- 项目根（同 run_tests.lua 推导方式）：本文件上一级是 lua-rpg/。
local ROOT_DIR = debug.getinfo(1, "S").source:gsub("^@", "")
    :match("^(.*)[/\\][^/\\]+$"):match("^(.*)[/\\][^/\\]+$") or "."

------------------------------------------------------------------
-- 静态守卫与隔离工具（test_story_time_keys.lua 同款）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
-- 桥不得 require 的能力源文件与机器/装载子集、随机源与资源族（黑盒依赖合同冻结签名）。
local SOURCE_FAMILY = {
    "kernel.multi.world_events", "kernel.multi.world_random", "kernel.multi.story",
    "kernel.multi.story_machine", "kernel.multi.story_content",
    "kernel.multi.resources.wallet", "kernel.multi.resources.inventory",
    "kernel.multi.resources.transact", "kernel.multi.resources.rules",
    "kernel.multi.resources.txn_gate", "kernel.multi.resources.expression",
}
local MULTI_MODULES = {
    "kernel.multi.capability", "kernel.multi.game",
    "kernel.multi.save_sections", "kernel.multi.session_state",
    "kernel.multi.world_events", "kernel.multi.story", "kernel.multi.world_events_story",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(SOURCE_FAMILY) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_MODULES) do package.loaded[name] = nil end
end

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

local function read_source(path)
    -- 测试宿主层可用 io（run_tests.lua 先例）：不依赖 READER 全局（独立定向运行兼容）。
    local file = io.open(ROOT_DIR .. "/" .. path, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. path)
    end
    local text = file:read("*a")
    file:close()
    return text
end

-- require 静态扫描（[%w%._]+ 使下划线模块 world_events_story 可被完整扫出）。
local function scan_requires(src, whitelist, where)
    for mod in src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then
                ok = true
                break
            end
        end
        if not ok then
            H.fail(where .. "：require 越界 " .. mod)
        end
    end
end

------------------------------------------------------------------
-- 内容与装配
------------------------------------------------------------------

-- 事件池（全部走 trigger_required 定向触发；ev_root→ev_child 分支级联各发布一次）。
local function pkg(events)
    return { format = "world_events.v1", version = 1, events = events }
end
local function ev(id, trigger, extra)
    local event = { id = id, name = "事件" .. id, description = "测试事件" .. id .. "。",
        trigger = trigger or ("t_" .. id), weight = 1 }
    if extra ~= nil then
        for key, value in pairs(extra) do event[key] = value end
    end
    return event
end
local POOL = pkg({
    ev("ev_done"), ev("ev_twice"), ev("ev_long"), ev("ev_retry"), ev("ev_spawn"),
    ev("ev_unmapped"),
    ev("ev_root", "t_root", {
        branches = { { when = { type = "always" }, target_event_id = "ev_child" } },
    }),
    ev("ev_child"),
})

-- 剧情文档：seg_done/seg_retry/seg_outer 仅命令步 → story:start 同步完成（drain
-- 「completed→确认」观察窗）；seg_long 首步对白 → 挂起（「prompt→保留」观察窗）；
-- seg_spawn 命令步 spawn_event → 派发中经宿主命令桥再入通知（⑯）。
local DOC_MAIN = { version = 1, segments = {
    { name = "seg_done", steps = {
        { kind = "command", name = "set_flag", args = { "flag_done" } } } },
    { name = "seg_long", steps = {
        { kind = "dialogue", speaker = "信使", text = "长段第一句。" } } },
    { name = "seg_retry", steps = {
        { kind = "command", name = "set_flag", args = { "flag_retry" } } } },
    { name = "seg_outer", steps = {
        { kind = "command", name = "set_flag", args = { "flag_outer" } } } },
    { name = "seg_spawn", steps = {
        { kind = "command", name = "spawn_event", args = { "ev_done" } } } },
} }

-- 纯 story 文档（无桥命令词表引用；独立会话对照面）。
local DOC_PURE = { version = 1, segments = {
    { name = "intro", steps = {
        { kind = "command", name = "set_flag", args = { "touched" } } } },
} }

-- 宿主映射（ask：内容映射 event_id→story segment 由宿主注入）。
local MAPPING = {
    ev_done = "seg_done", ev_twice = "seg_done", ev_long = "seg_long",
    ev_retry = "seg_retry", ev_spawn = "seg_spawn",
    ev_root = "seg_done", ev_child = "seg_done",
}

local function content(doc)
    return { world_events = POOL, story_segments = doc or DOC_MAIN }
end

-- spawn_event 命令桥（⑯ 用）：派发中的剧情命令回调里再触发世界事件 → 通知入队。
local spawn_box = {}
local function spawn_commands()
    return { spawn_event = {
        arity = { 1, 1 },
        fn = function(args)
            spawn_box.we:trigger_required(args[1])
        end,
    } }
end

-- 组合会话装配（合同 §2.1：requires={"world_events","story"}，桥排注册数组末位）。
local function compose(session_id, opts)
    opts = opts or {}
    local caps = {
        world_events_cap.def{},
        story_cap.def{ commands = spawn_commands() },
        bridge.def{ mapping = opts.mapping or MAPPING },
    }
    return multi.new_game{
        game_id = session_id,
        capabilities = caps,
        content = content(opts.doc),
        listeners = opts.listeners,
    }
end

-- restore 装配（同 compose 能力数组；内容必须回传供 validate 交叉校验）。
local function restore_caps(mapping)
    return {
        world_events_cap.def{},
        story_cap.def{ commands = spawn_commands() },
        bridge.def{ mapping = mapping or MAPPING },
    }
end

------------------------------------------------------------------
-- 观察工具
------------------------------------------------------------------

local function make_collector()
    local events = {}
    local function listener(event, payload)
        events[#events + 1] = { event = event, payload = util.deepcopy(payload) }
    end
    return events, listener
end

local function count_events(events, name)
    local n = 0
    for _, item in ipairs(events) do
        if item.event == name then
            n = n + 1
        end
    end
    return n
end

local function ids_of(view)
    local out = {}
    for i, entry in ipairs(view) do
        out[i] = entry.instance_id
    end
    return table.concat(out, ",")
end

------------------------------------------------------------------
-- ① 静态守卫与加载隔离
------------------------------------------------------------------

H.test("①a 静态守卫：world_events_story require 白名单恰 {kernel.util, kernel.multi.session_state}（[%w%._]+ 扫描含下划线模块）、无动态执行/IO 通道、源文件族零出现", function()
    local src = read_source("kernel/multi/world_events_story.lua")
    scan_requires(src, { "kernel.util", "kernel.multi.session_state" },
        "kernel/multi/world_events_story.lua")
    for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute" }) do
        if src:find(banned, 1, true) then
            H.fail("world_events_story.lua：源码含动态执行/IO 通道 " .. banned)
        end
    end
    -- 桥源码不出现能力源文件/机器/装载/随机源/资源族 dotted require（黑盒依赖合同签名）。
    for _, mod in ipairs(SOURCE_FAMILY) do
        if src:find(mod, 1, true) then
            H.fail("world_events_story.lua：源码出现依赖源文件 require " .. mod)
        end
    end
    -- world_events/story 能力 require 白名单冻结不变（两能力零改动的源级证据）。
    scan_requires(read_source("kernel/multi/world_events.lua"),
        { "kernel.util", "kernel.multi.world_random" }, "kernel/multi/world_events.lua（白名单冻结不变）")
    scan_requires(read_source("kernel/multi/story.lua"), {
        "kernel.util", "kernel.multi.session_state", "kernel.multi.story_machine",
        "kernel.multi.story_content", "kernel.common.expr",
    }, "kernel/multi/story.lua（白名单冻结不变）")
end)

H.test("①b 加载隔离：清缓存单独 require 桥 → legacy 十键/源文件族零连带；装配组合会话全程零被禁键", function()
    clear_cache()
    bridge = require("kernel.multi.world_events_story")
    H.truthy(type(bridge.def) == "function", "require 桥返回工厂表（def）")
    -- 桥单独加载的完整缺席检查（仅此处做：清缓存后单独 require 桥，require 白名单恰二的运行期证据）。
    assert_forbidden_absent("require 桥之后")
    for _, name in ipairs(SOURCE_FAMILY) do
        if package.loaded[name] ~= nil then
            H.fail("require 桥之后 package.loaded 出现桥禁 require 的源文件 " .. name)
        end
    end
    -- 其余能力与入口统一在此加载（后续用例共用）。
    world_events_cap = require("kernel.multi.world_events")
    story_cap = require("kernel.multi.story")
    multi = require("kernel.multi.game")

    local game = compose("iso-load")
    local we = game:capability("world_events")
    we:trigger_required("ev_done")
    game:capability("world_events_story"):drain()
    game:save()
    assert_forbidden_absent("组合会话 new_game/trigger/drain/save 之后")
end)

H.test("①c 专名守卫：「江湖」零出现于桥源码", function()
    local src = read_source("kernel/multi/world_events_story.lua")
    if src:find("江湖", 1, true) then
        H.fail("world_events_story.lua：出现游戏专名「江湖」（合同 §6.3）")
    end
end)

------------------------------------------------------------------
-- ② 工厂与注册依赖面
------------------------------------------------------------------

H.test("②a def 形状矩阵：缺 options/缺 mapping/未知键/键值类型错 → invalid_argument；requires 显式冻结 {world_events,story}", function()
    H.expect_error_code("invalid_argument", bridge.def, nil)
    H.expect_error_code("invalid_argument", bridge.def, "not-table")
    H.expect_error_code("invalid_argument", bridge.def, {})
    H.expect_error_code("invalid_argument", bridge.def, { mapping = "x" })
    H.expect_error_code("invalid_argument", bridge.def, { mapping = {}, extra = 1 })
    H.expect_error_code("invalid_argument", bridge.def, { mapping = { [""] = "seg_done" } })
    H.expect_error_code("invalid_argument", bridge.def, { mapping = { [123] = "seg_done" } })
    H.expect_error_code("invalid_argument", bridge.def, { mapping = { ev_done = "" } })
    H.expect_error_code("invalid_argument", bridge.def, { mapping = { ev_done = 7 } })
    local def = bridge.def{ mapping = {} }
    H.eq("world_events_story", def.name, "能力名")
    H.eq(1, def.version, "能力 version")
    H.eq("world_events,story", table.concat(def.requires, ","), "requires 显式冻结")
end)

H.test("②b 注册依赖面：桥单独注册（缺 world_events/story）→ unknown_capability；mapping 快照隔离（def 后改原表不影响会话）", function()
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "deps-missing",
        capabilities = { bridge.def{ mapping = MAPPING } },
        content = content(),
    })
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "deps-partial",
        capabilities = { world_events_cap.def{}, bridge.def{ mapping = MAPPING } },
        content = content(),
    })
    -- mapping 快照：def 期 deepcopy，def 后宿主改原表不影响已产 def 的会话。
    local mutable = {}
    local def_snapshot = bridge.def{ mapping = mutable }
    mutable["ev_done"] = "seg_done" -- def 之后才写入
    local game = multi.new_game{
        game_id = "mapping-snapshot",
        capabilities = { world_events_cap.def{}, story_cap.def{ commands = spawn_commands() },
            def_snapshot },
        content = content(),
    }
    game:capability("world_events"):trigger_required("ev_done")
    local b = game:capability("world_events_story")
    H.eq(0, #b:pending_view(), "def 后写入原表不生效（快照隔离）")
    H.eq(1, b:stats().unmapped, "未映射事件显式计数")
end)

H.test("②c mapping 内容交叉校验（setup 期）：键不在事件池/目标段不存在/空池非空映射 → invalid_argument；空映射被动桥合法", function()
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "bad-key",
        capabilities = restore_caps({ ghost_event = "seg_done" }),
        content = content(),
    })
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "bad-target",
        capabilities = restore_caps({ ev_done = "ghost_seg" }),
        content = content(),
    })
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "no-pool",
        capabilities = restore_caps({ ev_done = "seg_done" }),
        content = { story_segments = DOC_MAIN }, -- 无 world_events 包 → 空池
    })
    -- 空映射被动桥：装配成功、事件全部未映射计数、drain 零派发。
    local game = compose("passive", { mapping = {} })
    game:capability("world_events"):trigger_required("ev_done")
    local b = game:capability("world_events_story")
    H.eq(1, b:stats().received, "被动桥仍计数 received")
    H.eq(1, b:stats().unmapped, "空映射 → 全部 unmapped")
    H.eq(0, #b:pending_view(), "零入队")
    local result = b:drain()
    H.eq(0, #result.ran, "被动桥 drain 零派发")
    H.falsy(game:capability("story"):is_busy(), "零剧情启动")
end)

------------------------------------------------------------------
-- ③ 纯会话对照
------------------------------------------------------------------

H.test("③ 纯会话对照：world_events-only 与 story-only 会话行为零变（不装桥独立运行、存档无桥节）", function()
    local events, listener = make_collector()
    local game = multi.new_game{
        game_id = "we-only",
        capabilities = { world_events_cap.def{} },
        content = { world_events = POOL },
        listeners = { listener },
    }
    local res = game:capability("world_events"):trigger_required("ev_done")
    H.eq("ev_done", res.event.id, "纯事件会话触发正常")
    H.eq(1, count_events(events, "world_event_triggered"), "恰一次发布")
    local record = game:save()
    local names = {}
    for name in pairs(record.sections) do names[#names + 1] = name end
    H.eq("world_events", table.concat(names, ","), "纯事件会话存档仅 world_events 节")
    local game2 = multi.restore(record, { capabilities = { world_events_cap.def{} },
        content = { world_events = POOL } })
    H.truthy(game2:capability("world_events"):has_seen("ev_done"), "纯事件会话存读往返")

    local game3 = multi.new_game{ game_id = "story-only",
        capabilities = { story_cap.def{} }, content = { story_segments = DOC_PURE } }
    local outcome = game3:capability("story"):start("intro")
    H.eq("completed", outcome.status, "纯 story 会话独立完成")
end)

------------------------------------------------------------------
-- ④ 通知只入队与实例化
------------------------------------------------------------------

H.test("④ 通知只入队：触发后剧情零自动启动零 story 事件；实例 id=事件#序号 单调持久；同 event_id 多次真实发生各占实例不吞；分支级联各占实例；未映射显式计数", function()
    local events, listener = make_collector()
    local game = compose("enqueue-only", { listeners = { listener } })
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_long")
    H.falsy(story:is_busy(), "通知只入队：剧情未被自动启动")
    H.eq(0, count_events(events, "story_state_changed"), "零 story 事件（回调不抢跑剧情）")
    H.eq(nil, story:last_story_id(), "last_story_id 未变")
    H.falsy(story:is_segment_completed("seg_long"), "目标段未完成")
    local view = b:pending_view()
    H.eq(1, #view, "恰一条入队")
    H.eq("ev_long#1", view[1].instance_id, "实例 id=事件#序号")
    H.eq("seg_long", view[1].segment_id, "映射目标入条目")
    H.eq("queued", view[1].status, "初始状态 queued")
    H.eq(1, b:save_data().next_seq, "桥序号已消耗并持久化（1）")
    H.eq(1, b:stats().received, "received 计数")
    H.eq(1, b:stats().enqueued, "enqueued 计数")

    -- 同 event_id 多次真实发生：各占实例（不按 event_id 吞）。
    we:trigger_required("ev_twice")
    we:trigger_required("ev_twice")
    view = b:pending_view()
    H.eq(3, #view, "三条待派发")
    H.eq("ev_long#1,ev_twice#2,ev_twice#3", ids_of(view),
        "同 event_id 两次发生 → 两个不同实例（序号单调）")

    -- 未映射事件：不入队，显式计数。
    we:trigger_required("ev_unmapped")
    H.eq(4, b:stats().received, "received 含未映射")
    H.eq(1, b:stats().unmapped, "unmapped 显式计数（未知映射策略可观测）")
    H.eq(3, #b:pending_view(), "未映射不入队")
    H.eq(3, b:save_data().next_seq, "未映射不消耗序号")

    -- 分支级联：每级各一次发布 = 各占实例。
    we:trigger_required("ev_root")
    view = b:pending_view()
    H.eq(5, #view, "级联两级各占一条")
    H.eq("ev_long#1,ev_twice#2,ev_twice#3,ev_root#4,ev_child#5", ids_of(view), "级联实例序号连续")
end)

------------------------------------------------------------------
-- ⑤⑥⑦ drain 完成路径 / 挂起路径 / 显式 confirm
------------------------------------------------------------------

H.test("⑤ drain 完成路径：completed→确认+移除+confirmed 账本；二次 drain 零派发；story 旗标已写", function()
    local game = compose("drain-done")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    we:trigger_required("ev_done")
    we:trigger_required("ev_twice")
    local result = b:drain()
    H.eq(2, #result.ran, "两条都派发")
    H.eq(0, result.pending, "队列清空")
    H.eq(2, result.dispatched, "派发计数")
    H.falsy(result.budget_reached, "未触预算")
    for _, item in ipairs(result.ran) do
        H.eq("completed", item.status, "同步完成")
        H.eq(true, item.acknowledged, "真实完成才确认")
    end
    H.truthy(story:is_segment_completed("seg_done"), "目标段完成（旗标路径）")
    H.truthy(story:flags_view().flag_done, "段内命令已执行")
    H.eq(0, #b:pending_view(), "pending 清空")
    H.eq(2, #b:save_data().confirmed, "确认账本两条（确认序）")
    H.eq("ev_done#1,ev_twice#2", table.concat(b:save_data().confirmed, ","), "账本按确认序")
    local again = b:drain()
    H.eq(0, #again.ran, "已确认不再派发")
end)

H.test("⑥ drain 挂起路径与关联持久：prompt→条目转 prompt 保留；busy 不抢不打断提示；宿主回应后对账确认（真实完成才确认）", function()
    local game = compose("drain-prompt")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    we:trigger_required("ev_long")
    local result = b:drain()
    H.eq(1, #result.ran, "派发一条")
    H.eq("prompt", result.ran[1].status, "挂起")
    H.truthy(result.ran[1].prompt ~= nil and result.ran[1].prompt.prompt_id ~= nil,
        "prompt 交宿主")
    H.falsy(result.ran[1].acknowledged, "挂起不确认（非只看 start 成功）")
    local view = b:pending_view()
    H.eq(1, #view, "条目保留")
    H.eq("prompt", view[1].status, "条目转 prompt（挂起剧情↔事件实例关联持久化）")
    H.eq(1, view[1].dispatch_run, "本实例派发运行身份随 prompt 条目持久化")
    H.falsy(view[1].run_completed, "挂起未完成 → 无本次运行完成证据")
    H.truthy(story:is_busy(), "引擎忙于挂起剧情")
    -- 再次 drain：挂起条目未真实完成 → 即停保留（不抢）。
    local second = b:drain()
    H.eq(0, #second.ran, "未完成不重复派发不确认")
    H.eq(1, second.pending, "条目保留")
    -- 宿主回应完成挂起剧情。
    local prompt = story:pending_prompt()
    H.truthy(prompt ~= nil, "当前提示仍在")
    H.eq("completed", story:reply(prompt.prompt_id).status, "回应后完成")
    local third = b:drain()
    H.eq(1, #third.ran, "对账条目入 ran")
    H.eq("completed", third.ran[1].status, "真实完成才确认")
    H.eq(true, third.ran[1].acknowledged, "acknowledged=true")
    H.eq(0, third.pending, "队列清空")
    H.eq(1, #b:save_data().confirmed, "确认账本一条")
end)

H.test("⑦ 显式 confirm 闸：未完成 false 保留 / 完成 true 移除 / 重复 false（不得重复领奖）/ 未知 false / 非字符串 invalid_argument", function()
    local game = compose("confirm-gate")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    we:trigger_required("ev_long")
    b:drain()
    H.eq(false, b:confirm("ev_long#1"), "剧情未真实完成 → false")
    H.eq(1, #b:pending_view(), "条目保留（零改动）")
    H.falsy(story:is_segment_completed("seg_long"), "confirm 不替代剧情执行")
    local prompt = story:pending_prompt()
    story:reply(prompt.prompt_id)
    H.eq(true, b:confirm("ev_long#1"), "真实完成后确认 → true")
    H.eq(0, #b:pending_view(), "确认后移除")
    H.eq(false, b:confirm("ev_long#1"), "重复确认 → false（不得重复领奖）")
    H.eq(false, b:confirm("nope#9"), "未知实例 → false")
    H.eq(false, b:confirm("ev_done#99"), "不在队列实例 → false")
    H.expect_error_code("invalid_argument", b.confirm, b, 123)
    H.expect_error_code("invalid_argument", b.confirm, b, "")
    -- drain 对账与显式确认同账本：确认过的不重复入账。
    we:trigger_required("ev_done")
    local result = b:drain()
    H.eq(1, #result.ran, "新实例派发")
    H.eq(2, #b:save_data().confirmed, "账本只增新实例（确认序追加）")
    H.eq("ev_long#1,ev_done#2", table.concat(b:save_data().confirmed, ","), "账本顺序")
end)

------------------------------------------------------------------
-- ⑧ busy 不抢 / ⑨ 失败保留
------------------------------------------------------------------

H.test("⑧ busy 不抢：宿主手动剧情挂起时 drain 零派发、条目保留、当前提示不被打断；空闲后续派", function()
    local game = compose("busy-hold")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    local started = story:start("seg_long")
    H.eq("prompt", started.status, "宿主手动启动挂起剧情")
    local prompt_before = story:pending_prompt()
    we:trigger_required("ev_done")
    local result = b:drain()
    H.eq(0, #result.ran, "busy → ran 空")
    H.eq(1, result.pending, "条目留队")
    H.eq("queued", b:pending_view()[1].status, "条目原状保留")
    H.eq(prompt_before.prompt_id, story:pending_prompt().prompt_id, "当前提示未被抢断")
    story:reply(prompt_before.prompt_id)
    result = b:drain()
    H.eq(1, #result.ran, "空闲后续派")
    H.eq("completed", result.ran[1].status, "同步完成")
    H.eq(true, result.ran[1].acknowledged, "确认")
end)

H.test("⑨ 失败保留与重试：推进栈内 drain → story:start 被推进门闩拒绝（story_reentry）→ 条目 failed 保留、错误持久化；空闲后重试成功", function()
    local game = compose("fail-retry")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    we:trigger_required("ev_retry")
    local captured = nil
    game:on_event(function(event, payload)
        if event == "story_state_changed" and payload.segment_completed ~= nil
            and captured == nil then
            captured = b:drain() -- 推进栈内再入派发 → 门闩（story.lua:474-491）
        end
    end)
    H.eq("completed", story:start("seg_outer").status, "外层宿主剧情同步完成")
    H.truthy(captured ~= nil, "通知回调内 drain 已执行")
    H.eq(1, #captured.ran, "失败条目入 ran")
    H.eq("failed", captured.ran[1].status, "status=failed")
    H.truthy(type(captured.ran[1].error) == "table"
        and captured.ran[1].error.code == "story_reentry", "error.code=story_reentry 原样保留")
    H.eq("failed", b:pending_view()[1].status, "条目保留（可重试）")
    H.falsy(b:pending_view()[1].dispatch_run,
        "门闩拒绝的派发无本实例运行身份（未开始，可重派）")
    H.falsy(b:pending_view()[1].run_completed, "无本次运行完成证据")
    H.truthy(type(b:pending_view()[1].error) == "table"
        and b:pending_view()[1].error.message ~= nil, "错误随条目持久化")
    local result = b:drain()
    H.eq(1, #result.ran, "空闲后重试")
    H.eq(1, result.dispatched, "无本实例标记的 failed → 重新派发（非零派发确认）")
    H.eq("completed", result.ran[1].status, "重试成功")
    H.eq(true, result.ran[1].acknowledged, "确认")
    H.eq(0, result.pending, "队列清空")
end)

------------------------------------------------------------------
-- ⑩ 去重与镜像 / ⑪ 通知异常一致状态
------------------------------------------------------------------

H.test("⑩ 去重与实例 id 语义：显式 instance_seq 重发去重（duplicate 计数、零 next_seq 消耗）；无显式序号同值重发按新实例（载荷冻结下不可分辨——已知限制固化）；显式与桥派发共用实例 id 空间", function()
    local game = compose("dedup-instance")
    local we = game:capability("world_events")
    local b = game:capability("world_events_story")
    local function publish_at(seq)
        game:publish("world_event_triggered", {
            event_id = "ev_done", trigger = "t_done", name = "事件ev_done",
            description = "测试事件ev_done。", via_branch = false, instance_seq = seq,
        })
    end
    publish_at(7)
    H.eq(1, #b:pending_view(), "显式 instance_seq 入队")
    H.eq("ev_done#7", b:pending_view()[1].instance_id, "实例 id 用显式序号")
    H.eq(0, b:save_data().next_seq, "显式序号零 next_seq 消耗")
    publish_at(7)
    H.eq(1, #b:pending_view(), "同实例重发去重（不重复入队）")
    H.eq(1, b:stats().duplicate, "duplicate 显式计数")
    b:drain() -- 真实完成 → 确认移除
    H.eq(0, #b:pending_view(), "已确认")
    publish_at(7)
    H.eq(0, #b:pending_view(), "已确认实例重投 → 去重不入队（不得重复领奖）")
    H.eq(2, b:stats().duplicate, "两次重投均计数")
    -- 无显式序号的同值重发：与真实再发生按值不可区分 → 新实例（合同 §3.2 已知限制）。
    local function publish_plain()
        game:publish("world_event_triggered", {
            event_id = "ev_done", trigger = "t_done", name = "事件ev_done",
            description = "测试事件ev_done。", via_branch = false,
        })
    end
    publish_plain()
    publish_plain()
    local view = b:pending_view()
    H.eq(2, #view, "两条各占实例（不吞多次真实发生）")
    H.eq("ev_done#1,ev_done#2", ids_of(view), "桥派发序号从 1 起步（显式 7 未消耗计数器）")
end)

H.test("⑪ 通知异常一致状态：上游监听器抛错 → 桥零半态（零入队零序号）；畸形载荷 → invalid_argument 零状态；桥后监听器抛错 → 入队已提交且存读往返不丢", function()
    -- (a) host 监听器（注册先于桥监听器）在通知栈内抛错：桥监听器本轮不执行。
    local function bad_listener(event, payload)
        if event == "world_event_triggered" then
            error({ code = "listener_boom", message = "通知异常哨兵" }, 0)
        end
    end
    local game_a = compose("notify-upstream", { listeners = { bad_listener } })
    local b_a = game_a:capability("world_events_story")
    local we_a = game_a:capability("world_events")
    H.expect_error_code("listener_boom", we_a.trigger_required, we_a, "ev_done")
    H.truthy(game_a:capability("world_events"):has_seen("ev_done"),
        "world_events 已应用事件（非原子前缀，桥上游路径明示限制）")
    H.eq(0, #b_a:pending_view(), "桥零半态（通知未入队）")
    H.eq(0, b_a:stats().received, "零计数（状态=未收到通知，明确一致）")
    H.eq(0, b_a:save_data().next_seq, "序号未消耗")

    -- (b) 畸形载荷：invalid_argument 原样冒泡到发布调用方，桥零状态。
    local game_b = compose("notify-malformed")
    local we_b = game_b:capability("world_events")
    local b_b = game_b:capability("world_events_story")
    H.expect_error_code("invalid_argument", game_b.publish, game_b, "world_event_triggered", nil)
    H.expect_error_code("invalid_argument", game_b.publish, game_b, "world_event_triggered", { event_id = 123 })
    H.expect_error_code("invalid_argument", game_b.publish, game_b, "world_event_triggered",
        { event_id = "ev_done", instance_seq = "x" })
    H.expect_error_code("invalid_argument", game_b.publish, game_b, "world_event_triggered",
        { event_id = "ev_done", instance_seq = -1 })
    H.eq(0, #b_b:pending_view(), "畸形载荷零入队")
    H.eq(0, b_b:stats().received, "零计数")
    H.eq(0, b_b:save_data().next_seq, "零序号消耗")
    H.falsy(we_b:has_seen("ev_done"), "桥校验不影响 world_events（该路径未触发引擎）")

    -- (c) 桥后监听器抛错：入队已提交（明确一致），存读往返不丢。
    local game_c = compose("notify-downstream")
    local b_c = game_c:capability("world_events_story")
    game_c:on_event(bad_listener) -- 注册晚于桥监听器
    local we_c = game_c:capability("world_events")
    H.expect_error_code("listener_boom", we_c.trigger_required, we_c, "ev_done")
    H.eq(1, #b_c:pending_view(), "入队已提交（桥先于抛错监听器执行）")
    H.eq(1, b_c:stats().received, "received 已记账")
    H.eq(1, b_c:stats().enqueued, "enqueued 已记账")
    local record = game_c:save()
    local game_d = multi.restore(record, {
        capabilities = restore_caps(), content = content(),
        listeners = { function() H.fail("restore 期间不得有事件") end },
    })
    H.eq(1, #game_d:capability("world_events_story"):pending_view(),
        "通知异常后的明确一致状态跨存档保留（不丢）")
    H.eq("ev_done#1", game_d:capability("world_events_story"):pending_view()[1].instance_id,
        "实例 id 精确保留")
end)

------------------------------------------------------------------
-- ⑫ 存读往返与确认跨档幂等
------------------------------------------------------------------

H.test("⑫ 存读往返：pending/confirmed/next_seq/stats 精确保留不丢不重；恢复零事件；挂起关联跨档；恢复后 confirm 未完成 false、对账确认后续派不重；确认跨档幂等（不得重复领奖）", function()
    local game = compose("roundtrip")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    we:trigger_required("ev_done")
    H.eq(1, #b:drain().ran, "首事件同步完成（确认账本 1 条）")
    we:trigger_required("ev_long")
    b:drain() -- 挂起（status=prompt）
    we:trigger_required("ev_done") -- 排队
    local prompt_before = story:pending_prompt()
    local stats_before = b:stats()
    local record = game:save()

    local restore_events, restore_listener = make_collector()
    local game2 = multi.restore(record, {
        capabilities = restore_caps(), content = content(),
        listeners = { restore_listener },
    })
    H.eq(0, #restore_events, "restore 全程零事件（load 期零事件零剧情）")
    local story2 = game2:capability("story")
    local b2 = game2:capability("world_events_story")
    -- 全节恢复对账：不丢不重。
    local view = b2:pending_view()
    H.eq(2, #view, "两条待派发恢复")
    H.eq("ev_long#2,ev_done#3", ids_of(view), "实例 id 精确保留（顺序保持）")
    H.eq("prompt", view[1].status, "挂起关联跨档持久化")
    H.eq("queued", view[2].status, "排队条目跨档")
    H.eq(3, b2:save_data().next_seq, "next_seq 精确保留（不重派发序号）")
    H.eq(1, #b2:save_data().confirmed, "确认账本保留")
    H.eq("ev_done#1", b2:save_data().confirmed[1], "已确认实例跨档")
    H.eq(stats_before.received, b2:stats().received, "stats 精确保留")
    H.eq(stats_before.enqueued, b2:stats().enqueued, "stats.enqueued 精确保留")
    H.eq(false, b2:confirm("ev_done#1"), "已确认实例跨档 confirm → false（不得重复领奖）")
    H.eq(false, b2:confirm("ev_long#2"), "挂起未完成 → false 保留（可恢复完成点）")
    -- 挂起剧情本体恢复（story 节），提示 id 一致。
    H.truthy(story2:pending_prompt() ~= nil, "挂起剧情恢复")
    H.eq(prompt_before.prompt_id, story2:pending_prompt().prompt_id, "提示 id 一致（关联可续）")
    -- drain：挂起未完成 → 即停保留（不抢）。
    local first = b2:drain()
    H.eq(0, #first.ran, "挂起未完成零派发")
    H.eq(2, first.pending, "两条保留")
    -- 宿主回应完成挂起剧情 → drain 对账确认 + 续派排队条目。
    story2:reply(prompt_before.prompt_id)
    local second = b2:drain()
    H.eq(2, #second.ran, "对账确认 + 续派")
    H.eq("completed", second.ran[1].status, "挂起条目真实完成才确认")
    H.eq("ev_long#2", second.ran[1].instance_id, "挂起实例先确认")
    H.eq("completed", second.ran[2].status, "排队条目派发完成")
    H.eq("ev_done#3", second.ran[2].instance_id, "排队实例后派（FIFO 不乱序）")
    H.eq(0, second.pending, "队列清空")
    H.eq(3, #b2:save_data().confirmed, "账本三条")
    H.truthy(story2:is_segment_completed("seg_long"), "挂起段完成")
    -- 再存再恢复：确认跨档幂等终检。
    local record2 = game2:save()
    local game3 = multi.restore(record2, { capabilities = restore_caps(), content = content() })
    local b3 = game3:capability("world_events_story")
    H.eq(0, #b3:pending_view(), "清空状态跨档")
    H.eq(3, #b3:save_data().confirmed, "账本跨档不重")
    H.eq(false, b3:confirm("ev_long#2"), "重复确认跨档 → false（不得重复领奖）")
    local again = b3:drain()
    H.eq(0, #again.ran, "恢复后不重派")
end)

------------------------------------------------------------------
-- ⑬ 坏档逐条
------------------------------------------------------------------

H.test("⑬ 组合坏档逐条：data/条目/stats 形状与交叉不变量矩阵 → save_invalid（save_sections.lua:220-226）", function()
    local game = compose("bad-save-base")
    local we = game:capability("world_events")
    local b = game:capability("world_events_story")
    we:trigger_required("ev_done")
    b:drain() -- confirmed 1 条
    we:trigger_required("ev_long")
    b:drain() -- prompt 1 条
    we:trigger_required("ev_retry") -- queued 1 条
    local base = game:save()
    local function mutated(fn)
        local record = util.deepcopy(base)
        fn(record.sections.world_events_story.data)
        return record
    end
    local caps = function() return restore_caps() end
    local content_tbl = content()
    local function expect_save_invalid(fn, substr, what)
        local err = H.expect_error_code("save_invalid", multi.restore, mutated(fn),
            { capabilities = caps(), content = content_tbl })
        H.contains({ tostring(err.message) }, substr, what .. " 消息含关键子串")
    end

    expect_save_invalid(function(d) d.extra = 1 end, "未知键", "data 未知键")
    expect_save_invalid(function(d) d.next_seq = "x" end, "next_seq", "next_seq 类型")
    expect_save_invalid(function(d) d.next_seq = -1 end, "next_seq", "next_seq 负数")
    expect_save_invalid(function(d) d.next_seq = 1.5 end, "next_seq", "next_seq 非整数")
    expect_save_invalid(function(d) d.pending = "x" end, "pending 必须是数组", "pending 非数组")
    expect_save_invalid(function(d) d.pending[1].instance_id = "" end, "instance_id", "instance_id 空")
    expect_save_invalid(function(d) d.pending[3] = util.deepcopy(d.pending[2]) end,
        "重复实例", "pending 实例重复")
    expect_save_invalid(function(d) d.pending[1].event_id = "ghost_event" end, "mapping",
        "event_id 不在当前映射（跨映射拒绝）")
    expect_save_invalid(function(d) d.pending[2].seq = 1.5 end, "seq", "seq 非整数")
    expect_save_invalid(function(d) d.pending[2].segment_id = "ghost_seg" end, "剧情段",
        "segment_id 不在内容")
    expect_save_invalid(function(d) d.pending[2].status = "bogus" end, "status", "status 非法")
    expect_save_invalid(function(d)
        d.pending[1].status = "failed" end, "error 必须是表", "failed 缺 error")
    expect_save_invalid(function(d)
        d.pending[1].status = "failed"
        d.pending[1].error = { message = "" } end, "error.message", "error.message 空")
    expect_save_invalid(function(d)
        d.pending[1].status = "failed"
        d.pending[1].error = { message = "x", code = "" } end, "error.code", "error.code 空")
    expect_save_invalid(function(d) d.pending[1].error = { message = "x" } end,
        "仅 failed", "非 failed 带 error")
    expect_save_invalid(function(d)
        d.pending[2].status = "prompt" end, "至多一个 prompt", "prompt 条目 >1 不变式")
    expect_save_invalid(function(d) d.pending[1].unknown_key = 1 end, "未知键", "条目未知键")
    expect_save_invalid(function(d) d.confirmed = "x" end, "confirmed 必须是数组", "confirmed 非数组")
    expect_save_invalid(function(d) table.insert(d.confirmed, d.confirmed[1]) end,
        "重复实例", "confirmed 重复")
    expect_save_invalid(function(d) table.insert(d.confirmed, d.pending[2].instance_id) end,
        "重叠", "pending∩confirmed 重叠")
    expect_save_invalid(function(d) d.stats = "x" end, "stats 必须是表", "stats 非表")
    expect_save_invalid(function(d) d.stats.extra = 1 end, "未知键", "stats 未知键")
    expect_save_invalid(function(d) d.stats.received = -1 end, "received", "stats 负数")
end)

------------------------------------------------------------------
-- ⑭ 双会话隔离 / ⑮ 派发预算 / ⑯ 派发中再入通知
------------------------------------------------------------------

H.test("⑭ 双会话隔离与 def 复用：同一 def 实例装配两会话 → 队列/序号/账本/计数互不串；跨 game_id 档案拒绝；各回各档", function()
    local shared_def = bridge.def{ mapping = MAPPING }
    local caps_a = { world_events_cap.def{}, story_cap.def{ commands = spawn_commands() },
        shared_def }
    local caps_b = { world_events_cap.def{}, story_cap.def{ commands = spawn_commands() },
        shared_def }
    local game_a = multi.new_game{ game_id = "iso-a", capabilities = caps_a, content = content() }
    local game_b = multi.new_game{ game_id = "iso-b", capabilities = caps_b, content = content() }
    local we_a = game_a:capability("world_events")
    local b_a = game_a:capability("world_events_story")
    local b_b = game_b:capability("world_events_story")
    we_a:trigger_required("ev_done")
    H.eq(1, #b_a:pending_view(), "A 有条目")
    H.eq(0, #b_b:pending_view(), "B 零条目（队列互不串）")
    H.eq(1, b_a:save_data().next_seq, "A 序号推进")
    H.eq(0, b_b:save_data().next_seq, "B 序号未动")
    b_a:drain()
    H.truthy(game_a:capability("story"):is_segment_completed("seg_done"), "A 派发完成")
    H.falsy(game_b:capability("story"):is_segment_completed("seg_done"), "B 零联动")
    H.eq(1, #b_a:save_data().confirmed, "A 账本")
    H.eq(0, #b_b:save_data().confirmed, "B 零账本")
    H.expect_error_code("save_invalid", multi.restore, game_a:save(), {
        game_id = "iso-b", capabilities = restore_caps(), content = content(),
    })
    local ra = multi.restore(game_a:save(),
        { capabilities = restore_caps(), content = content() })
    H.eq(1, #ra:capability("world_events_story"):save_data().confirmed, "A 档恢复 A 账本")
end)

H.test("⑮ 派发预算有界：65 条排队 → 单次 drain 恰派发 64（budget_reached=true、余量保留）；再次 drain 续推清空（重入有界不饿死）", function()
    local game = compose("budget")
    local we = game:capability("world_events")
    local b = game:capability("world_events_story")
    for _ = 1, 65 do
        we:trigger_required("ev_done")
    end
    H.eq(65, #b:pending_view(), "65 条排队（不吞多次真实事件）")
    local first = b:drain()
    H.eq(64, #first.ran, "单次 drain 恰派发 64")
    H.eq(64, first.dispatched, "派发计数")
    H.truthy(first.budget_reached, "预算触顶标记")
    H.eq(1, first.pending, "余量保留")
    H.eq(64, #b:save_data().confirmed, "64 条已确认")
    local second = b:drain()
    H.eq(1, #second.ran, "再次 drain 续推")
    H.falsy(second.budget_reached, "余量未触顶")
    H.eq(0, second.pending, "队列清空")
    H.eq(65, #b:save_data().confirmed, "全部确认不丢")
end)

H.test("⑯ drain 派发中经剧情命令桥再入通知：通知入队与派发解耦、同轮有界续派、实例序号衔接", function()
    local game = compose("spawn-mid-drain")
    spawn_box.we = game:capability("world_events")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    we:trigger_required("ev_spawn")
    local result = b:drain()
    H.eq(2, #result.ran, "ev_spawn 派发 seg_spawn → 命令回调再入通知 ev_done → 同轮续派")
    H.eq("ev_spawn#1,ev_done#2", ids_of(result.ran), "实例序号衔接（再入通知消耗下一序号）")
    H.eq(0, result.pending, "队列清空")
    H.truthy(story:is_segment_completed("seg_spawn"), "seg_spawn 完成")
    H.truthy(story:is_segment_completed("seg_done"), "seg_done 完成")
    H.eq(2, #b:save_data().confirmed, "两条确认")
end)

------------------------------------------------------------------
-- ⑰ 回归终检
------------------------------------------------------------------

H.test("⑰ 回归终检：全套用例结束后 package.loaded 无 legacy 十键（隔离态贯穿）", function()
    assert_forbidden_absent("全部用例结束（终检）")
end)

------------------------------------------------------------------
-- 统计收尾（test_story_time_keys.lua 同款：基线增量统计，公共入口下不重复计数）
------------------------------------------------------------------

local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== world_events_story 组合桥测试结果（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failed then
    io.write("失败明细:\n")
    for i = base_failed + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end

io.write(string.format("TESTS-WORLD-EVENTS-STORY PASS %d FAIL %d\n", mod_passed, mod_failed))

-- 失败处置按宿主契约分流（test_multi_clock.lua 口径）：独立宿主于文件末尾 os.exit 上报
-- （不吞）；公共入口 run_tests.lua 已逐用例统计本模块失败，此处不再 error。
if mod_failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
