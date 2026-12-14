-- tests/test_world_events_story_edges.lua -- world_events↔story 桥实例归属专项
-- （2026-11-25 归属修复批；本批起由 .zcode/verify_event_time_bridges.py 专项检查）。
--
-- 核心不变式（本文件逐条以“段体执行计数”断言）：
--   某 event 发生 N 次 → 其映射剧情体的带副作用命令恰好执行 N 次；单实例在
--   重试/挂起恢复/存读/重入 下恰好执行一次，不得重复；也不得零派发就被确认吞掉。
--
-- 修复批取代旧判据：旧的段级 is_segment_completed 永久粘滞（story.lua:585-589），
-- 无法区分“本次派发造成的完成”与历史完成；旧 dispatch_started 只在“派发前段未完成”
-- 时保留，遇到“段预先完成 + 完成通知抛错”会撤标 → 恢复对账重新派发 → 段体重复执行
-- （修复前实测 1→2→3）。本批改为双证据（ask ②+① 组合，只用 story 公开面）：
--   · dispatch_run（正整数）：每次 story:start 前的本运行身份；story_reentry 拒绝即撤回；
--   · run_completed=true：桥监听 story_state_changed 的 segment_completed，只归属当前
--     在途实例（段匹配 + 运行身份在场 + 未记录）。
--   对账只认 run_completed（不读 is_segment_completed）；无证据的 failed 一律重派。
--
-- 覆盖组：
--   A 同 event_id 两次真实发生 → 段体恰 2 次、两实例各确认。
--   B 单实例跨 story_reentry 重试与存读：拒绝→failed 无证据→save/restore→空闲 drain
--     真派发→段体恰 1 次。
--   C 段预先完成 + 完成通知抛错（上游监听器先抛，桥本轮未观测）→ 本实例恰 1 次（总 2）；
--     resume 再次完成发布后归属确认，dispatched=0，绝不 3 次。
--   C2 同上但桥先于抛错监听器观测完成（同步捕获）→ run_completed 在场，恢复后不重派。
--   D failed→prompt 清 error（D2 不回退）→ save/restore → reply 完成 → 段体恰 1 次。
--   E 恢复后不重复确认、不丢待派发（prompt+queued 跨档，再存再读幂等）。
--   F 派发预算 64/65 不退化（各实例各执行一次）。
--   G validate 新形状：dispatch_run 正整数、run_completed 须 true 且有 dispatch_run、
--     prompt 带 error 仍拒、未知键仍拒。
--   H 桥源码静态守卫：require 恰二、无 IO/动态执行、归属不再调用 is_segment_completed。
--   I 负控：运行时把“本次运行完成证据”写入撤掉（不改仓库源文件）→ C 场景退化为
--     重复执行（dispatched=1、段体 3 次）——证明被撤条件即 C 中断言的承载者。
--
-- 运行：公共入口 tests/run_tests.lua 追加；独立宿主可直接 dofile（文件尾部按
-- mod_failed 上报，不吞失败）。

local H = require("tests.helpers")
local base_passed, base_failed = H.results.passed, H.results.failed

-- 独立运行适配（与 tests/test_event_time_integration.lua 同款）：无 READER 时自建。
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
local bridge_cap = require("kernel.multi.world_events_story")

H.current_file = "tests/test_world_events_story_edges.lua"

------------------------------------------------------------------
-- 执行计数与注入命令（“段体真实跑了几遍”的唯一可观测证据）
------------------------------------------------------------------

local RUNS = {}
local function reset_runs()
    for key in pairs(RUNS) do
        RUNS[key] = nil
    end
end
local function runs(key)
    return RUNS[key] or 0
end

local BOOM = { remaining = 0 }

local function commands()
    return {
        bump = {
            arity = { 1, 1 },
            fn = function(args)
                local key = args[1]
                RUNS[key] = (RUNS[key] or 0) + 1
            end,
        },
        boom_once = {
            arity = { 0, 0 },
            fn = function()
                if BOOM.remaining > 0 then
                    BOOM.remaining = BOOM.remaining - 1
                    error({ code = "boom_injected", message = "注入命令异常（首跑）。" }, 0)
                end
            end,
        },
    }
end

------------------------------------------------------------------
-- 内容与装配
------------------------------------------------------------------

local function ev(id)
    return { id = id, name = "事件" .. id, description = "测试事件" .. id .. "。",
        trigger = "t_" .. id, weight = 1 }
end

local POOL = { format = "world_events.v1", version = 1, events = {
    ev("ev_a"), ev("ev_n"), ev("ev_p"), ev("ev_rescue"), ev("ev_outer"),
    ev("ev_row"), ev("ev_q"),
} }

-- seg_count / seg_note：单命令步（start 同步完成，每次执行 bump 一次）。
-- seg_dlg_cmd：先对白挂起，宿主 reply 后执行命令并完成（挂起→完成的计数窗）。
-- seg_rescue：首命令可注入抛错、resume 重执行后完成（运行身份在场的恢复窗）。
-- seg_outer：宿主手动剧情（完成发布，用于回调内 drain 构造 story_reentry）。
local DOC = { version = 1, segments = {
    { name = "seg_count", steps = {
        { kind = "command", name = "bump", args = { "seg_count" } } } },
    { name = "seg_note", steps = {
        { kind = "command", name = "bump", args = { "seg_note" } } } },
    { name = "seg_dlg_cmd", steps = {
        { kind = "dialogue", speaker = "信使", text = "挂起第一句。" },
        { kind = "command", name = "bump", args = { "seg_dlg_cmd" } } } },
    { name = "seg_rescue", steps = {
        { kind = "command", name = "boom_once", args = {} },
        { kind = "command", name = "bump", args = { "seg_rescue" } } } },
    { name = "seg_outer", steps = {
        { kind = "command", name = "bump", args = { "seg_outer" } } } },
} }

local MAPPING = {
    ev_a = "seg_count", ev_n = "seg_note", ev_p = "seg_dlg_cmd",
    ev_rescue = "seg_rescue", ev_outer = "seg_outer", ev_row = "seg_count",
    ev_q = "seg_count",
}

local function content()
    return { world_events = POOL, story_segments = DOC }
end

local function caps()
    return {
        world_events_cap.def{},
        story_cap.def{ commands = commands() },
        bridge_cap.def{ mapping = MAPPING },
    }
end

local function new_game(game_id, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = caps(),
        content = content(),
        listeners = listeners,
    }
end

-- 注入替身桥（负控用；只替换桥 def，其余能力同生产装配）。
local function new_game_with_bridge(game_id, listeners, bridge_def)
    return multi.new_game{
        game_id = game_id,
        capabilities = {
            world_events_cap.def{},
            story_cap.def{ commands = commands() },
            bridge_def,
        },
        content = content(),
        listeners = listeners,
    }
end

local function restore(record)
    return multi.restore(record, { capabilities = caps(), content = content() })
end

local function ids_of(view)
    local out = {}
    for i, entry in ipairs(view) do
        out[i] = entry.instance_id
    end
    return table.concat(out, ",")
end

-- 完成通知抛错监听器（可配置剩余次数；注册位置决定桥能否先观测到完成事件）。
local function notifier(target_segment, budget)
    local state = { remaining = budget }
    return state, function(event, payload)
        if event == "story_state_changed" and payload ~= nil
            and payload.segment_completed == target_segment and state.remaining > 0 then
            state.remaining = state.remaining - 1
            error({ code = "notify_boom", message = "完成通知抛错注入。" }, 0)
        end
    end
end

------------------------------------------------------------------
-- A 同 event_id 两次真实发生 → 恰 2 次
------------------------------------------------------------------

H.test("A 同 event_id 两次真实发生：段体恰好执行 2 次、两实例各自确认（不合并、不吞）", function()
    reset_runs()
    local game = new_game("edges-A")
    local we = game:capability("world_events")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_a")
    local first = b:drain()
    H.eq("completed", first.ran[1].status, "第一实例同步完成")
    H.eq(1, runs("seg_count"), "第一实例执行 1 次")

    we:trigger_required("ev_a")
    local second = b:drain()
    H.eq(1, second.dispatched, "第二实例真实派发（dispatched=1，非零派发确认）")
    H.eq("ev_a#2", second.ran[1].instance_id, "第二实例 id 独立")
    H.eq(2, runs("seg_count"), "同一事件第二次真实发生 → 段体恰好执行 2 次（不吞不重）")
    H.eq(0, second.pending, "队列清空")
    H.eq("ev_a#1,ev_a#2", table.concat(b:save_data().confirmed, ","), "两实例各占确认账本")
end)

------------------------------------------------------------------
-- B 单实例跨重试 + 存读 → 恰 1 次
------------------------------------------------------------------

H.test("B 单实例跨 story_reentry 重试与存读：拒绝无证据→跨档→空闲 drain 真派发→段体恰 1 次", function()
    reset_runs()
    local game = new_game("edges-B")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_a")
    local captured
    game:on_event(function(event, payload)
        if event == "story_state_changed" and payload.segment_completed == "seg_outer" then
            captured = b:drain() -- 推进栈内再入：story:start 被门闩拒绝
        end
    end)
    H.eq("completed", story:start("seg_outer").status, "外层宿主剧情同步完成（触发回调）")
    H.eq("failed", captured.ran[1].status, "推进栈内派发 → failed")
    H.eq("story_reentry", captured.ran[1].error.code, "error.code=story_reentry")
    H.eq(0, runs("seg_count"), "门闩在进入机器前拒绝 → 零执行")
    local view = b:pending_view()
    H.eq("failed", view[1].status, "条目保留（可恢复点）")
    H.falsy(view[1].dispatch_run, "未真正开始的派发无运行身份")
    H.falsy(view[1].run_completed, "无本次运行完成证据")

    local record = game:save()
    local game2 = restore(record)
    local b2 = game2:capability("world_events_story")
    H.eq("failed", b2:pending_view()[1].status, "failed 跨档保留")
    H.falsy(b2:pending_view()[1].dispatch_run, "运行身份跨档仍撤回")
    H.falsy(b2:pending_view()[1].run_completed, "完成证据跨档仍空")

    local after = b2:drain()
    H.eq(1, after.dispatched, "空闲后真的重新派发（非零派发确认）")
    H.eq("ev_a#1", after.ran[1].instance_id, "确认的是同一实例")
    H.eq("completed", after.ran[1].status, "真实完成")
    H.eq(true, after.ran[1].acknowledged, "acknowledged=true")
    H.eq(1, runs("seg_count"), "单实例全程恰好执行 1 次（不是 0 也不是 2）")
    H.eq(0, after.pending, "队列清空")
    H.eq("ev_a#1", table.concat(b2:save_data().confirmed, ","), "确认账本恰一条")
end)

------------------------------------------------------------------
-- C 段预先完成 + 完成通知抛错（上游监听器先抛）→ 恰 1 次
------------------------------------------------------------------

H.test("C 段预先完成 + 完成通知抛错（上游监听器先抛，桥本轮未观测）→ 本实例恰 1 次（总 2）；resume 后归属确认且不重派", function()
    reset_runs()
    local budget, guarded = notifier("seg_note", 0)
    local game = new_game("edges-C", { guarded })
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_n")
    H.eq("completed", b:drain().ran[1].status, "第一实例完成（段历史完成态建立）")
    H.eq(1, runs("seg_note"), "前置：段已真实执行 1 次")
    H.truthy(story:is_segment_completed("seg_note"), "段级完成态粘滞（不再作为归属判据）")

    budget.remaining = 1
    we:trigger_required("ev_n") -- 第二实例（同段）
    local second = b:drain()
    H.eq("failed", second.ran[1].status, "完成通知抛错 → 条目 failed")
    H.eq(2, runs("seg_note"), "本实例确实执行了段体一次（总 2）")
    local view = b:pending_view()
    H.eq("failed", view[1].status, "条目保留")
    H.eq(1, view[1].dispatch_run, "本运行身份在场")
    H.falsy(view[1].run_completed, "上游监听器先抛错 → 桥本轮未观测完成（§8.1 已知限制）")
    H.truthy(story:is_busy(), "失败后剧情运行时保留（可 resume）")
    H.eq(0, #b:drain().ran, "busy 不抢：零派发（不重跑）")

    H.eq("completed", story:resume().status, "resume 再次完成（完成事件重新发布，桥捕获）")
    H.eq(2, runs("seg_note"), "resume 完成不重跑段体")

    local after = b:drain()
    H.eq(1, #after.ran, "对账一条")
    H.eq(0, after.dispatched, "本次运行完成证据在场 → 直接确认，绝不 story:start 重跑")
    H.eq("completed", after.ran[1].status, "status=completed")
    H.eq(true, after.ran[1].acknowledged, "acknowledged=true")
    H.eq(2, runs("seg_note"), "本实例全程恰好执行 1 次（总 2，绝非 3）")
    H.eq(0, after.pending, "队列清空")
    H.eq("ev_n#1,ev_n#2", table.concat(b:save_data().confirmed, ","), "两实例各占账本")
end)

------------------------------------------------------------------
-- C2 桥先于抛错监听器观测完成（同步捕获）→ 恢复后不重派
------------------------------------------------------------------

H.test("C2 桥先观测完成再遇监听器抛错：run_completed 同步在场；resume 后确认不重派（段体总 2）", function()
    reset_runs()
    local game = new_game("edges-C2")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_n")
    H.eq("completed", b:drain().ran[1].status, "第一实例完成")
    H.eq(1, runs("seg_note"), "前置执行 1 次")

    local budget, guarded = notifier("seg_note", 1)
    game:on_event(guarded) -- 注册晚于桥监听器 → 桥先观测完成事件
    we:trigger_required("ev_n")
    local second = b:drain()
    H.eq("failed", second.ran[1].status, "监听器抛错 → 条目 failed")
    H.eq(2, runs("seg_note"), "本实例执行段体一次（总 2）")
    H.eq(true, b:pending_view()[1].run_completed, "桥先于抛错监听器观测到本次运行完成")
    H.eq(1, b:pending_view()[1].dispatch_run, "运行身份在场")
    H.eq(0, budget.remaining, "抛错预算已耗尽")

    -- 完成证据已可归因 → 对账直接确认（纯账面，不打断宿主仍保留的运行时）。
    local reconciled = b:drain()
    H.eq(1, #reconciled.ran, "完成证据在场 → 对账确认一条")
    H.eq(0, reconciled.dispatched, "零派发确认（绝不 story:start 重跑）")
    H.eq(true, reconciled.ran[1].acknowledged, "acknowledged=true")
    H.eq(0, reconciled.pending, "队列清空")
    H.truthy(story:is_busy(), "确认不打断宿主保留的运行时（由宿主 resume 收尾）")
    H.eq(2, runs("seg_note"), "本实例恰 1 次（总 2）")
    H.eq("completed", story:resume().status, "宿主 resume 收尾")
    H.eq(2, runs("seg_note"), "收尾不重跑段体")
end)

------------------------------------------------------------------
-- D failed→prompt 清 error → 存读 → reply → 恰 1 次
------------------------------------------------------------------

H.test("D failed→prompt 清 error（D2 不回退）→ save/restore → reply 完成 → 段体恰 1 次、不重复确认", function()
    reset_runs()
    local game = new_game("edges-D")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_p")
    local captured
    game:on_event(function(event, payload)
        if event == "story_state_changed" and payload.segment_completed == "seg_outer" then
            captured = b:drain()
        end
    end)
    story:start("seg_outer")
    H.eq("failed", captured.ran[1].status, "回调内派发 → failed")
    H.falsy(b:pending_view()[1].dispatch_run, "未开始 → 无运行身份")
    H.eq(0, runs("seg_dlg_cmd"), "回调内零执行")

    local retry = b:drain()
    H.eq("prompt", retry.ran[1].status, "空闲重试 → 挂起")
    local view = b:pending_view()
    H.eq("prompt", view[1].status, "条目转 prompt")
    H.eq(nil, view[1].error, "转 prompt 清空 error（D2 修复保持）")
    H.eq(1, view[1].dispatch_run, "本次运行身份在场")
    H.falsy(view[1].run_completed, "挂起尚未完成 → 无完成证据")
    H.eq(nil, b:save_data().pending[1].error, "存档快照的 prompt 条目无 error")
    H.eq(0, runs("seg_dlg_cmd"), "挂起在命令步之前 → 尚未执行")

    local record = game:save()
    local game2 = restore(record)
    local story2 = game2:capability("story")
    local b2 = game2:capability("world_events_story")
    local view2 = b2:pending_view()
    H.eq("prompt", view2[1].status, "prompt 跨档")
    H.eq(nil, view2[1].error, "error 跨档仍空")
    H.eq(1, view2[1].dispatch_run, "运行身份跨档保留")
    H.falsy(view2[1].run_completed, "完成证据跨档仍空")
    local prompt2 = story2:pending_prompt()
    H.truthy(prompt2 ~= nil, "挂起剧情跨档恢复")

    local held = b2:drain()
    H.eq(0, #held.ran, "挂起未完成 → 零派发零确认")
    H.eq(1, held.pending, "条目保留")

    H.eq("completed", story2:reply(prompt2.prompt_id).status, "回应后完成")
    H.eq(1, runs("seg_dlg_cmd"), "跨存读续推：段体恰好执行 1 次")
    local after = b2:drain()
    H.eq(0, after.dispatched, "完成证据在场 → 对账确认不派发")
    H.eq(true, after.ran[1].acknowledged, "acknowledged=true")
    H.eq(0, after.pending, "队列清空")
    H.eq(1, runs("seg_dlg_cmd"), "全程未重复执行")
    H.eq(1, #b2:save_data().confirmed, "确认恰一条")

    local game3 = restore(game2:save())
    local b3 = game3:capability("world_events_story")
    H.eq(false, b3:confirm("ev_p#1"), "恢复后重复确认 → false（不得重复领奖）")
    H.eq(0, b3:drain().dispatched, "恢复后零派发")
    H.eq(1, runs("seg_dlg_cmd"), "段体仍为 1 次")
end)

------------------------------------------------------------------
-- E 恢复后不重复确认、不丢待派发
------------------------------------------------------------------

H.test("E 恢复后不丢待派发、不重复确认：prompt+queued 跨档；回应后同轮确认+续派；再存再读幂等", function()
    reset_runs()
    local game = new_game("edges-E")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_p")
    b:drain()
    H.eq("prompt", b:pending_view()[1].status, "第一条挂起")
    we:trigger_required("ev_q")
    H.eq(2, #b:pending_view(), "第二条排队")
    local prompt_before = story:pending_prompt()

    local record = game:save()
    local game2 = restore(record)
    local story2 = game2:capability("story")
    local b2 = game2:capability("world_events_story")
    local view2 = b2:pending_view()
    H.eq(2, #view2, "两条待派发跨档不丢")
    H.eq("ev_p#1,ev_q#2", ids_of(view2), "实例 id 与顺序跨档")
    H.eq("prompt,queued", view2[1].status .. "," .. view2[2].status, "状态跨档")
    H.eq(0, runs("seg_count"), "恢复期零派发")
    H.eq(0, #b2:drain().ran, "挂起未完成即停（不确认不续派）")
    H.eq(2, #b2:pending_view(), "两条保留")

    H.eq("completed", story2:reply(prompt_before.prompt_id).status, "回应后完成")
    local after = b2:drain()
    H.eq(2, #after.ran, "确认 + 续派两条")
    H.eq("ev_p#1", after.ran[1].instance_id, "挂起实例先确认（FIFO）")
    H.eq(true, after.ran[1].acknowledged, "挂起实例确认")
    H.eq("ev_q#2", after.ran[2].instance_id, "排队实例后派")
    H.eq(1, after.dispatched, "仅 queued 条目派发（prompt 对账不派发）")
    H.eq(1, runs("seg_count"), "queued 实例真实执行一次")
    H.eq(0, after.pending, "队列清空")
    H.eq("ev_p#1,ev_q#2", table.concat(b2:save_data().confirmed, ","), "账本按确认序两条")

    local game3 = restore(game2:save())
    local b3 = game3:capability("world_events_story")
    H.eq(2, #b3:save_data().confirmed, "账本跨档不重")
    H.eq(false, b3:confirm("ev_p#1"), "重复确认跨档 → false")
    H.eq(false, b3:confirm("ev_q#2"), "重复确认跨档 → false")
    local idle = b3:drain()
    H.eq(0, #idle.ran, "恢复后零重复派发")
    H.eq(0, idle.dispatched, "零派发")
    H.eq(1, runs("seg_count"), "段未再跑（仍为 1）")
end)

------------------------------------------------------------------
-- F 派发预算不退化
------------------------------------------------------------------

H.test("F 派发预算 64/65 不退化：65 条 → 单次 drain 恰 64（budget_reached），续推清空且各实例真实执行", function()
    reset_runs()
    local game = new_game("edges-F")
    local we = game:capability("world_events")
    local b = game:capability("world_events_story")
    for _ = 1, 65 do
        we:trigger_required("ev_row")
    end
    H.eq(65, #b:pending_view(), "65 条排队（实例不吞）")
    local first = b:drain()
    H.eq(64, #first.ran, "单次 drain 恰派发 64")
    H.eq(64, first.dispatched, "派发计数 64")
    H.truthy(first.budget_reached, "预算触顶")
    H.eq(1, first.pending, "余量保留")
    H.eq(64, runs("seg_count"), "64 个实例各执行一次")
    local second = b:drain()
    H.eq(1, #second.ran, "再次 drain 续推")
    H.falsy(second.budget_reached, "余量未触顶")
    H.eq(0, second.pending, "队列清空")
    H.eq(65, runs("seg_count"), "65 个实例各执行一次（不重不丢）")
    H.eq(65, #b:save_data().confirmed, "全部确认不丢")
end)

------------------------------------------------------------------
-- G validate / 存档形状
------------------------------------------------------------------

H.test("G validate 形状：dispatch_run 必须正整数、run_completed 须 true 且须有 dispatch_run；prompt 带 error 仍拒；未知键仍拒", function()
    reset_runs()
    local game = new_game("edges-G")
    local we = game:capability("world_events")
    local b = game:capability("world_events_story")
    we:trigger_required("ev_p")
    b:drain()
    local base = b:save_data()
    H.eq("prompt", base.pending[1].status, "基线 prompt 条目")
    H.eq(1, base.pending[1].dispatch_run, "基线运行身份")
    H.falsy(base.pending[1].run_completed, "基线无完成证据")

    local function check(mutate, substr, what)
        local data = util.deepcopy(base)
        mutate(data)
        local msg = b:validate(data)
        H.truthy(type(msg) == "string", what .. "：应判坏档")
        H.contains({ msg }, substr, what .. "：消息含关键子串")
    end

    H.eq(nil, b:validate(util.deepcopy(base)), "合法新形状（dispatch_run）通过")
    local with_done = util.deepcopy(base)
    with_done.pending[1].run_completed = true
    H.eq(nil, b:validate(with_done), "run_completed=true 且有 dispatch_run 合法")
    check(function(d) d.pending[1].dispatch_run = 0 end, "dispatch_run", "运行身份 0 非法")
    check(function(d) d.pending[1].dispatch_run = -1 end, "dispatch_run", "运行身份负数非法")
    check(function(d) d.pending[1].dispatch_run = "1" end, "dispatch_run", "运行身份非数字非法")
    check(function(d) d.pending[1].run_completed = 1 end, "run_completed", "完成证据非 true 非法")
    check(function(d)
        d.pending[1].run_completed = true
        d.pending[1].dispatch_run = nil
    end, "run_completed", "完成证据缺运行身份 → 不可归因拒绝")
    check(function(d) d.pending[1].error = { message = "x" } end, "仅 failed", "prompt 携带 error 仍拒")
    check(function(d) d.pending[1].another_key = 1 end, "未知键", "未知键仍拒")
end)

------------------------------------------------------------------
-- H 静态守卫
------------------------------------------------------------------

H.test("H 桥源码静态守卫：require 恰二、无 IO/动态执行；归属判据不再调用 is_segment_completed", function()
    local src = READER.read("kernel/multi/world_events_story.lua")
    local allowed = { ["kernel.util"] = true, ["kernel.multi.session_state"] = true }
    local seen = 0
    for mod in src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        seen = seen + 1
        H.truthy(allowed[mod], "桥 require 白名单外模块：" .. mod)
    end
    H.eq(2, seen, "桥 require 恰两条（白名单冻结）")
    for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute" }) do
        H.falsy(src:find(banned, 1, true), "桥源码含动态执行/IO 通道 " .. banned)
    end
    H.truthy(src:find("dispatch_run", 1, true) ~= nil, "运行身份键在源码中存在")
    H.truthy(src:find("run_completed", 1, true) ~= nil, "本次运行完成证据键在源码中存在")
    -- 代码面（剔除整行注释）不得再调用段级 is_segment_completed 做归属/确认判据。
    local code_lines = {}
    for line in (src .. "\n"):gmatch("([^\n]*)\n") do
        if not line:match("^%s*%-%-") then
            code_lines[#code_lines + 1] = line
        end
    end
    local code = table.concat(code_lines, "\n")
    H.falsy(code:find("is_segment_completed", 1, true) ~= nil,
        "归属/确认代码不得再读段级完成态（历史完成粘滞）")
    H.truthy(code:find("is_busy", 1, true) ~= nil, "busy 门闩仍在")
end)

------------------------------------------------------------------
-- I 负控：运行时撤掉“本次运行完成证据”写入 → C 场景退化为重复执行
------------------------------------------------------------------

H.test("I 负控：撤掉完成证据写入（运行时改载，不改仓库源文件）→ C 场景变 repeated（dispatched=1、段体 3 次）", function()
    reset_runs()
    local src = READER.read("kernel/multi/world_events_story.lua")
    local patched, count = src:gsub("item%.run_completed = true", "item.run_completed = nil", 1)
    H.eq(1, count, "负控补丁命中“本次运行完成证据”唯一写入点")
    local chunk, err
    if setfenv and loadstring then
        chunk, err = loadstring(patched, "patched_bridge_negative_control")
        H.truthy(chunk ~= nil, "负控补丁可加载: " .. tostring(err))
        setfenv(chunk, _G)
    else
        chunk, err = load(patched, "patched_bridge_negative_control", "t", _G)
        H.truthy(chunk ~= nil, "负控补丁可加载: " .. tostring(err))
    end
    local patched_module = chunk()
    H.truthy(type(patched_module) == "table" and type(patched_module.def) == "function",
        "负控桥模块形状有效")

    local budget, guarded = notifier("seg_note", 0)
    local game = new_game_with_bridge("edges-I", { guarded },
        patched_module.def{ mapping = MAPPING })
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    we:trigger_required("ev_n")
    H.eq("completed", b:drain().ran[1].status, "负控前置：第一实例完成")
    budget.remaining = 1
    we:trigger_required("ev_n")
    H.eq("failed", b:drain().ran[1].status, "负控：完成通知抛错 → failed")
    H.eq(2, runs("seg_note"), "负控：本实例已执行一次（总 2）")
    H.eq(0, #b:drain().ran, "负控：busy 不抢")
    H.eq("completed", story:resume().status, "负控：resume 完成")
    local after = b:drain()
    -- 撤掉完成证据后对账无归属 → 重新派发：正是 C 中 dispatched=0 / 总 2 断言的反面。
    H.eq(1, after.dispatched, "负控：无归属证据 → 恢复对账重新派发（C 期望 0）")
    H.eq(3, runs("seg_note"), "负控：本实例被重复执行（总 3；C 期望 2）")
    H.eq("completed", after.ran[1].status, "负控：第二次派发仍能完成")
end)

------------------------------------------------------------------
-- J 同段预先完成的挂起重放：未完成不得提前确认
------------------------------------------------------------------

H.test("J 同段预先完成 + 新实例挂起重放：挂起未完成不得提前确认（run_completed 为空时零确认）；reply 后恰再执行 1 次", function()
    reset_runs()
    local game = new_game("edges-J")
    local we = game:capability("world_events")
    local story = game:capability("story")
    local b = game:capability("world_events_story")

    -- 先由宿主把 seg_dlg_cmd 真实跑完一次（建立粘滞的段级完成态）。
    H.eq("prompt", story:start("seg_dlg_cmd").status, "宿主首跑挂起")
    H.eq("completed", story:reply(story:pending_prompt().prompt_id).status, "宿主完成首跑")
    H.eq(1, runs("seg_dlg_cmd"), "前置：段体已执行 1 次")
    H.truthy(story:is_segment_completed("seg_dlg_cmd"), "段级完成态粘滞")

    we:trigger_required("ev_p")
    local first = b:drain()
    H.eq("prompt", first.ran[1].status, "同段新实例挂起重放")
    H.eq(1, runs("seg_dlg_cmd"), "挂起在命令步前 → 尚未执行")
    H.falsy(b:pending_view()[1].run_completed, "本次运行未完成 → 无完成证据")

    -- 旧判据（is_segment_completed）在此会把挂起条目提前确认（零执行吞实例）；
    -- 新判据无完成证据 → 即停保留，绝不确认。
    local held = b:drain()
    H.eq(0, #held.ran, "挂起未完成 → 零确认零派发")
    H.eq(1, held.pending, "条目保留")
    H.eq(0, #b:save_data().confirmed, "确认账本无新增（未提前确认；宿主自跑不入桥账本）")

    H.eq("completed", story:reply(story:pending_prompt().prompt_id).status, "回应后完成")
    H.eq(2, runs("seg_dlg_cmd"), "本实例恰执行 1 次（总 2）")
    local after = b:drain()
    H.eq(0, after.dispatched, "完成证据在场 → 零派发确认")
    H.eq(true, after.ran[1].acknowledged, "acknowledged=true")
    H.eq(2, runs("seg_dlg_cmd"), "全程不重复执行")
    H.eq("ev_p#1", table.concat(b:save_data().confirmed, ","), "确认账本恰本实例一条")
end)

------------------------------------------------------------------
-- 统计收尾
------------------------------------------------------------------

local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== world_events_story 实例归属专项（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failed then
    io.write("失败明细:\n")
    for i = base_failed + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end
io.write(string.format("TESTS-WORLD-EVENTS-STORY-EDGES PASS %d FAIL %d\n", mod_passed, mod_failed))

if mod_failed > 0 and STANDALONE and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
