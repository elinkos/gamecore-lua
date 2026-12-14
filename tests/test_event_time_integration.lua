-- tests/test_event_time_integration.lua -- world_events↔story 桥与 mud↔time_keys 条件的
-- 最终集成端到端验收（2026-11-24，集成者批）。
--
-- 依据：本批 ask 四项覆盖 + 两份合同（.zcode/world-events-story-contract.md、
-- .zcode/mud-time-conditions-contract.md）的公共面。
--
-- 覆盖：
--   ① 静态守卫与加载隔离：两桥 require 白名单冻结；组合会话全程无 legacy 十键。
--   ② 无 RPG 事件→剧情→挂起存读→完成→确认（通知只入队；save/restore 后不抢跑；
--      回应完成才确认，确认账本跨档；重复 drain 零派发）。
--   ③ 两个同 event_id 实例：各自占实例、各自派发完成、确认账本两条（不合并丢失）。
--   ④ 剧情资源提交异常恢复后不重复派发（挂起路径）：命令提交已发出但监听器抛错 →
--      恢复标记 → save/restore → resume 消费标记 → drain 仅确认不重派发；资源恰一次。
--   ⑤ 剧情资源提交异常恢复后不重复派发（同步派发路径）：异常发生在桥 drain 的
--      story.start 内 → 条目 failed；宿主 resume 完成后再次 drain 必须确认而非重跑。
--   ⑥ MUD 时间条件只读 + 三入口一致：条件评估零事件零写入；置键后
--      build_room_view / execute / execute_action 三入口同径放行。
--
-- 运行方式：本文件按 ask 只由 .zcode/verify_event_time_bridges.py 以独立 Lua 5.1 宿主
-- 运行（不接 tests/run_tests.lua 的 files 清单——该清单本批只追加两专项）。独立宿主
-- 自建 READER（若有共享入口 READER 则沿用）；失败>0 时文件末尾 error 上报，不吞失败。

local H = require("tests.helpers")

-- 宿主适配：独立运行时（无 run_tests.lua 的 READER）自建读取器。
local STANDALONE = READER == nil
if STANDALONE then
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path
    READER = {}
    function READER.read(path)
        local abs = ROOT .. "/" .. path
        local file = io.open(abs, "r")
        if not file then
            error("测试读取源码失败：找不到 " .. abs)
        end
        local text = file:read("*a")
        file:close()
        return text
    end
end

local util = require("kernel.util")
local multi = require("kernel.multi.game")
local world_events_cap = require("kernel.multi.world_events")
local story_cap = require("kernel.multi.story")
local world_events_story = require("kernel.multi.world_events_story")
local wallet_cap = require("kernel.multi.resources.wallet")
local inventory_cap = require("kernel.multi.resources.inventory")
local transact_cap = require("kernel.multi.resources.transact")
local rules_cap = require("kernel.multi.resources.rules")
local story_resources = require("kernel.multi.story_resources")
local clock_cap = require("kernel.multi.clock")
local time_keys_cap = require("kernel.multi.time_keys")
local mud_cap = require("kernel.multi.mud")
local mud_time_keys = require("kernel.multi.mud_time_keys")
local F = require("tests.fixtures.multi_mud")

H.current_file = "tests/test_event_time_integration.lua"

io.write("== tests/test_event_time_integration.lua（宿主: " .. _VERSION .. "）==\n")
io.write("项目根: " .. tostring(ROOT) .. "\n")

local base_passed = H.results.passed
local base_failed = H.results.failed
local base_failures = #H.results.failures

------------------------------------------------------------------
-- 常量与工具
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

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

local function deep_eq(a, b)
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    for k, v in pairs(a) do
        if not deep_eq(v, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

local function make_collector()
    local events = {}
    return events, function(event, payload)
        events[#events + 1] = { event = event, payload = util.deepcopy(payload) }
    end
end

local function count_events(events, name, predicate)
    local n = 0
    for _, item in ipairs(events) do
        if item.event == name and (predicate == nil or predicate(item.payload)) then
            n = n + 1
        end
    end
    return n
end

-- 通用事件包 / 剧情文档。
local function pkg(events)
    return { format = "world_events.v1", version = 1, events = events }
end

local function ev(id, trigger)
    return { id = id, name = "事件" .. id, description = "测试事件" .. id .. "。",
        trigger = trigger or ("t_" .. id), weight = 1 }
end

local POOL = pkg({
    ev("ev_wait"), ev("ev_twice"), ev("ev_res"), ev("ev_res_head"),
})

-- 纯剧情文档（无资源词表；通用会话专用）。
local DOC_GENERIC = { version = 1, segments = {
    { name = "seg_wait", steps = {
        { kind = "dialogue", speaker = "信使", text = "只有一句话。" } } },
    { name = "seg_twice", steps = {
        { kind = "command", name = "set_flag", args = { "twice_done" } } } },
} }

-- 资源剧情文档（transact 命令；资源会话专用）。
local DOC_RES = { version = 1, segments = {
    { name = "seg_res", steps = {
        { kind = "dialogue", speaker = "商人", text = "先听我说。" },
        { kind = "command", name = "transact", args = { {
            effects = { charge = { coin = 10 }, grant_items = { gem = 1 } } } } },
        { kind = "dialogue", speaker = "商人", text = "成交。" } } },
    { name = "seg_res_head", steps = {
        { kind = "command", name = "transact", args = { {
            effects = { charge = { coin = 10 }, grant_items = { gem = 1 } } } } },
        { kind = "dialogue", speaker = "商人", text = "已成交。" } } },
} }

-- 映射按内容切片（mapping 键∈事件池、值∈当前剧情文档，setup 期交叉校验）。
local MAPPING_GENERIC = { ev_wait = "seg_wait", ev_twice = "seg_twice" }
local MAPPING_RES = { ev_res = "seg_res", ev_res_head = "seg_res_head" }

local function generic_caps()
    return {
        world_events_cap.def{},
        story_cap.def{},
        world_events_story.def{ mapping = MAPPING_GENERIC },
    }
end

local function generic_content()
    return { world_events = POOL, story_segments = DOC_GENERIC }
end

local function resource_caps(kit)
    return {
        world_events_cap.def{},
        story_cap.def{ predicates = kit.predicates, commands = kit.commands,
            variables = kit.variables },
        wallet_cap.def(),
        inventory_cap.def(),
        transact_cap.def(),
        rules_cap.def(),
        story_resources.def{ kit = kit, effects = true },
        world_events_story.def{ mapping = MAPPING_RES },
    }
end

local function resource_content()
    return {
        world_events = POOL,
        story_segments = DOC_RES,
        wallet = { currencies = { coin = 100 } },
        inventory = { items = { gem = { name = "宝石" } } },
    }
end

------------------------------------------------------------------
-- ① 静态守卫与加载隔离
------------------------------------------------------------------

H.test("①a 静态守卫：world_events_story / mud_time_keys require 白名单冻结；桥不反向依赖源文件", function()
    scan_requires(READER.read("kernel/multi/world_events_story.lua"),
        { "kernel.util", "kernel.multi.session_state" }, "world_events_story")
    scan_requires(READER.read("kernel/multi/mud_time_keys.lua"),
        { "kernel.util", "kernel.multi.session_state" }, "mud_time_keys")
    -- 两能力源文件仍零改动面（白名单冻结）由各自专项覆盖；此处只验桥面。
end)

H.test("①b 加载隔离：组合会话（事件+剧情+资源）全程 package.loaded 无 legacy 十键", function()
    assert_forbidden_absent("加载前")
    local kit = story_resources.wire{ effects = true }
    local game = multi.new_game{
        game_id = "et-iso",
        capabilities = resource_caps(kit),
        content = resource_content(),
    }
    game:capability("world_events"):trigger_required("ev_res")
    game:capability("world_events_story"):drain()
    game:save()
    assert_forbidden_absent("全链路后")
end)

------------------------------------------------------------------
-- ② 无 RPG 事件→剧情→挂起存读→完成→确认
------------------------------------------------------------------

H.test("② 无 RPG：事件只入队→drain 挂起→save/restore 不抢跑→回应完成→drain 确认（不重复派发）", function()
    local events, listener = make_collector()
    local game = multi.new_game{
        game_id = "et-prompt",
        capabilities = generic_caps(),
        content = generic_content(),
        listeners = { listener },
    }
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_wait")
    H.eq(1, count_events(events, "world_event_triggered"), "事件恰发布一次")
    H.falsy(story:is_busy(), "通知只入队：剧情未自动启动")
    H.eq(0, count_events(events, "story_state_changed"), "回调不抢跑剧情")
    H.eq(1, #b:pending_view(), "事件实例入队")

    local result = b:drain()
    H.eq(1, #result.ran, "drain 派发一条")
    H.eq("prompt", result.ran[1].status, "首步对白 → 挂起")
    H.eq("prompt", b:pending_view()[1].status, "条目转 prompt 保留")
    H.truthy(story:is_busy(), "剧情挂起中")

    -- 存读：挂起剧情↔事件实例关联持久化，恢复后 drain 不抢跑。
    local record = game:save()
    H.eq("prompt", record.sections.world_events_story.data.pending[1].status,
        "存档保留 prompt 关联")
    local restored = multi.restore(record, {
        game_id = "et-prompt",
        capabilities = generic_caps(),
        content = generic_content(),
        listeners = { listener },
    })
    local rs = restored:capability("story")
    local rb = restored:capability("world_events_story")
    local after = rb:drain()
    H.eq(0, #after.ran, "恢复后未完成 → 零派发（busy 不抢）")
    H.eq(1, after.pending, "条目保留")
    H.eq(1, #rb:pending_view(), "不重复入队")

    -- 回应完成 → drain 仅确认，不再启动剧情。
    local prompt = rs:pending_prompt()
    H.truthy(prompt ~= nil, "恢复后当前提示仍在")
    H.eq("completed", rs:reply(prompt.prompt_id).status, "回应后剧情完成")
    local completed_events_before = count_events(events, "story_state_changed",
        function(p) return p.segment_completed == "seg_wait" end)
    local third = rb:drain()
    H.eq(1, #third.ran, "对账条目入 ran")
    H.eq("completed", third.ran[1].status, "真实完成才确认")
    H.eq(true, third.ran[1].acknowledged, "acknowledged=true")
    H.eq(0, third.pending, "队列清空")
    H.eq(1, #rb:save_data().confirmed, "确认账本一条")
    H.eq(0, #rb:drain().ran, "已确认后重复 drain 零派发")
    H.eq(completed_events_before, count_events(events, "story_state_changed",
        function(p) return p.segment_completed == "seg_wait" end),
        "drain 确认不重跑剧情（段完成事件不增）")
end)

------------------------------------------------------------------
-- ③ 两个同 event_id 实例不合并丢失
------------------------------------------------------------------

H.test("③ 同 event_id 两次真实发生：两个实例各自派发完成，确认账本两条，不合并不丢失", function()
    local game = multi.new_game{
        game_id = "et-twice",
        capabilities = generic_caps(),
        content = generic_content(),
    }
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_twice")
    we:trigger_required("ev_twice")
    local view = b:pending_view()
    H.eq(2, #view, "两次发生 → 两个实例")
    H.eq("ev_twice#1,ev_twice#2", view[1].instance_id .. "," .. view[2].instance_id,
        "实例 id 序号单调、互不合并")

    local result = b:drain()
    H.eq(2, result.dispatched, "两条各派发一次")
    H.eq(2, #result.ran, "两条都有结果")
    for _, item in ipairs(result.ran) do
        H.eq("completed", item.status, "各自完成")
        H.eq(true, item.acknowledged, "各自确认")
    end
    H.eq(0, #b:pending_view(), "队列清空")
    H.eq("ev_twice#1,ev_twice#2", table.concat(b:save_data().confirmed, ","),
        "确认账本两条（不合并丢失）")
    H.truthy(story:flags_view().twice_done, "剧情段已执行（至少一次）")
end)

------------------------------------------------------------------
-- ④ 剧情资源提交异常恢复（挂起路径）→ 不重复派发
------------------------------------------------------------------

H.test("④ 资源提交异常恢复（挂起路径）：通知抛错→恢复标记→存读→resume→drain 仅确认；资源恰一次", function()
    local throw_budget = 1
    local events, listener = make_collector()
    local function guarded_listener(event, payload)
        listener(event, payload)
        if event == "wallet_changed" and throw_budget > 0 then
            throw_budget = throw_budget - 1
            error({ code = "listener-boom",
                message = "资源提交后通知异常注入（首个 wallet_changed）。" }, 0)
        end
    end

    local kit = story_resources.wire{ effects = true }
    local game = multi.new_game{
        game_id = "et-res-prompt",
        capabilities = resource_caps(kit),
        content = resource_content(),
        listeners = { guarded_listener },
    }
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")

    we:trigger_required("ev_res")
    local first = b:drain()
    H.eq("prompt", first.ran[1].status, "首步对白挂起")
    local prompt = story:pending_prompt()
    local err = H.expect_error_code("listener-boom", story.reply, story, prompt.prompt_id)
    H.truthy(err.result == nil, "监听器异常原值冒泡（非 story_command_blocked）")
    -- 已提交：资源恰一次；剧情尚未越过命令步 → 恢复标记在位。
    H.eq(90, wallet:balance("coin"), "提交已发生（扣 10）")
    H.eq(1, inventory:count("gem"), "提交已发生（发 1）")
    H.eq("prompt", b:pending_view()[1].status, "桥条目保持 prompt（不丢不重）")
    local rt = game._state.sections.story.runtime
    H.truthy(rt ~= nil and rt.pending == nil and rt.applied_command == true,
        "已提交未越步恢复标记在位")

    -- 存读 → 恢复 → resume 消费标记 → 完成。
    local record = game:save()
    local kit2 = story_resources.wire{ effects = true }
    local restored = multi.restore(record, {
        game_id = "et-res-prompt",
        capabilities = resource_caps(kit2),
        content = resource_content(),
        listeners = { guarded_listener },
    })
    local rs = restored:capability("story")
    local rb = restored:capability("world_events_story")
    local rwallet = restored:capability("wallet")
    local rinventory = restored:capability("inventory")
    H.eq(90, rwallet:balance("coin"), "恢复后余额按档（不重复扣）")
    H.eq(1, rinventory:count("gem"), "恢复后物品按档（不重复发）")
    H.eq("prompt", rb:pending_view()[1].status, "桥关联跨档保留")
    local no = rb:drain()
    H.eq(0, #no.ran, "未完成 → 零派发")

    H.eq("prompt", rs:resume().status, "resume 消费恢复标记推进至对白")
    local p2 = rs:pending_prompt()
    H.eq("completed", rs:reply(p2.prompt_id).status, "回应后剧情完成")
    local completed_before = count_events(events, "story_state_changed",
        function(p) return p.segment_completed == "seg_res" end)
    local ok = rb:drain()
    H.eq(1, #ok.ran, "drain 对账确认")
    H.eq("completed", ok.ran[1].status, "真实完成才确认")
    H.eq(0, ok.pending, "队列清空")
    H.eq(1, #rb:save_data().confirmed, "确认恰一条")
    H.eq(90, rwallet:balance("coin"), "确认/恢复不重复派发扣款")
    H.eq(1, rinventory:count("gem"), "确认/恢复不重复派发发奖")
    H.eq(completed_before, count_events(events, "story_state_changed",
        function(p) return p.segment_completed == "seg_res" end),
        "drain 确认不重跑剧情段")
    H.eq(0, #rb:drain().ran, "再次 drain 零派发")
end)

------------------------------------------------------------------
-- ⑤ 剧情资源提交异常恢复（同步派发路径）→ 不重复派发
------------------------------------------------------------------

H.test("⑤ 资源提交异常恢复（同步派发路径）：drain 内抛错→条目 failed→resume 完成后 drain 确认不重跑", function()
    local throw_budget = 1
    local events, listener = make_collector()
    local function guarded_listener(event, payload)
        listener(event, payload)
        if event == "wallet_changed" and throw_budget > 0 then
            throw_budget = throw_budget - 1
            error({ code = "listener-boom",
                message = "资源提交后通知异常注入（drain 同步派发）。" }, 0)
        end
    end

    local kit = story_resources.wire{ effects = true }
    local game = multi.new_game{
        game_id = "et-res-head",
        capabilities = resource_caps(kit),
        content = resource_content(),
        listeners = { guarded_listener },
    }
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")

    we:trigger_required("ev_res_head")
    local result = b:drain()
    H.eq(1, #result.ran, "派发尝试入 ran")
    H.eq("failed", result.ran[1].status, "同步派发抛错 → 条目 failed 保留")
    H.eq(90, wallet:balance("coin"), "提交已发生（扣 10）")
    H.eq(1, inventory:count("gem"), "提交已发生（发 1）")
    H.eq("failed", b:pending_view()[1].status, "条目持久化 failed")

    -- 宿主 rescate：resume 消费恢复标记并完成。
    H.eq("prompt", story:resume().status, "resume 推进至对白")
    local p = story:pending_prompt()
    H.eq("completed", story:reply(p.prompt_id).status, "回应后剧情完成")
    local completed_before = count_events(events, "story_state_changed",
        function(pl) return pl.segment_completed == "seg_res_head" end)

    local after = b:drain()
    H.eq(1, #after.ran, "failed 条目对账入 ran")
    H.eq("completed", after.ran[1].status, "已真实完成 → 直接确认（不再 story:start）")
    H.eq(true, after.ran[1].acknowledged, "acknowledged=true")
    H.eq(0, after.pending, "队列清空")
    H.eq(1, #b:save_data().confirmed, "确认恰一条")
    H.eq(90, wallet:balance("coin"), "不重复派发：不重复扣款")
    H.eq(1, inventory:count("gem"), "不重复派发：不重复发奖")
    H.eq(completed_before, count_events(events, "story_state_changed",
        function(pl) return pl.segment_completed == "seg_res_head" end),
        "不重复派发：剧情段不重跑")
end)

------------------------------------------------------------------
-- ⑥ MUD 时间条件：只读 + 三入口一致
------------------------------------------------------------------

local function rooms_time()
    local rooms = F.rooms_base()
    table.insert(rooms[1].exits, {
        direction = "eastgate", targetRoomId = "closet", label = "限时门", aliases = {},
        conditions = { { type = "has_time_key", targetId = "gate_key" } },
    })
    table.insert(rooms[2].interactables, {
        id = "sealed_rune", name = "封存符文", command = "touch", aliases = {},
        conditions = { { type = "has_time_key", targetId = "gate_key" } },
        effects = { { type = "text", text = "符文感应到限时印记。" } },
    })
    return rooms
end

local function new_time_combo(game_id, listeners)
    local kit = mud_time_keys.wire()
    return multi.new_game({
        game_id = game_id,
        capabilities = {
            clock_cap.def({}),
            time_keys_cap.def({}),
            mud_cap.def({ time_keys_kit = kit, initial_room_id = "hall" }),
            mud_time_keys.def({ kit = kit }),
        },
        content = { mud_rooms = rooms_time() },
        listeners = listeners,
    })
end

local function find_action(view, action_id)
    for _, action in ipairs(view.actions) do
        if action.id == action_id then
            return action
        end
    end
    return nil
end

H.test("⑥ MUD 时间条件只读 + 三入口一致：无键三入口同径拦截零事件零写入；置键后同径放行", function()
    local events, listener = make_collector()
    local game = new_time_combo("et-mud-time", { listener })
    local mud = game:capability("mud")
    local tk = game:capability("time_keys")
    H.truthy(mud:ensure_initial_room().success, "会话就绪")
    -- 基线：就绪本身是宿主动作（发布房间事件），只读口径从条件评估前起算。
    local events_before = #events

    -- 只读快照：time_keys / mud 私有节。
    local tk_before = util.deepcopy(game._state.sections.time_keys)
    local mud_before = util.deepcopy(game._state.sections.mud)

    local view = mud:build_room_view("hall")
    local action = find_action(view, "go:eastgate")
    H.truthy(action ~= nil, "视图含限时门行动")
    H.falsy(action.is_available, "无键 → 视图不可用")
    H.eq("condition_not_met", action.blocked_code, "视图拦截码")
    H.eq("需要限时键：gate_key。", action.blocked_reason, "视图缺省文案")

    local res = mud:execute("go eastgate")
    H.falsy(res.success, "无键 → go 拒绝")
    H.eq("condition_not_met", res.code, "go 拦截码")
    H.eq("需要限时键：gate_key。", res.message, "go 同径文案")

    res = mud:execute_action("go:eastgate")
    H.falsy(res.success, "无键 → execute_action 拒绝")
    H.eq("condition_not_met", res.code, "execute_action 拦截码")
    H.eq("需要限时键：gate_key。", res.message, "execute_action 同径文案")

    -- 只读证明：条件评估不写键、不写 mud 节、不发通知。
    H.falsy(tk:has("gate_key"), "条件评估不创建限时键")
    H.truthy(deep_eq(tk_before, game._state.sections.time_keys),
        "time_keys 私有节零写入")
    H.truthy(deep_eq(mud_before, game._state.sections.mud),
        "mud 私有节零写入")
    H.eq(events_before, #events, "条件评估零事件")

    -- 宿主显式置键 → 三入口同径放行。
    tk:set("gate_key", 1)
    view = mud:build_room_view("hall")
    H.truthy(find_action(view, "go:eastgate").is_available, "置键 → 视图放行")
    res = mud:execute_action("go:eastgate")
    H.truthy(res.success, "置键 → execute_action 放行")
    H.eq("closet", mud:current_room_id(), "execute_action 已进入目标房")
    H.truthy(mud:enter_room("hall").success, "回石厅")
    res = mud:execute("go eastgate")
    H.truthy(res.success, "置键 → go 放行")
    H.eq("closet", mud:current_room_id(), "go 已进入目标房")
end)

------------------------------------------------------------------
-- 收尾统计
------------------------------------------------------------------

local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== event/time 组合集成测试结果（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failures then
    io.write("失败明细:\n")
    for i = base_failures + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end
io.write(string.format("TESTS-EVENT-TIME-INTEGRATION PASS %d FAIL %d\n",
    mod_passed, mod_failed))

if mod_failed > 0 and STANDALONE then
    error("event/time integration tests failed")
end
