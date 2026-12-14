-- tests/test_time_keys_story.lua -- 限时剧情 time_keys 的 C 命令/谓词切片：
-- 内容加载（set_time_key/clear_time_key 元数与 days 整数校验、谓词白名单、未知命令仍拒）、
-- 故事执行（set/clear 事件计数、branch has_time_key/not_has_time_key 分支、target 段
-- 不存在执行期 invalid_argument 且不写键）、内核全链 set→推进时钟→check_expired→
-- acknowledge→重设（对齐 C# StoryServiceTests.cs:448-593 基准）。
-- 内容表全部在本文件自建，不改 examples/。依赖任务 A 的 kernel/time_keys.lua（合同 §2）。

local H = require("tests.helpers")
local rpg = require("kernel.init")
local W = require("tests.world")
local loader = require("kernel.content_loader")
local state_mod = require("kernel.state")
local clock_mod = require("kernel.clock")
local story_engine = require("kernel.story_engine")
local time_keys = require("kernel.time_keys")

------------------------------------------------------------------
-- 自建内容（合同 §7 C：勿改 examples/）
------------------------------------------------------------------

local function build_segments()
    return {
        { name = "set_rescue", steps = {
            { kind = "command", name = "set_time_key", args = { "rescue", 3, "rescue_timeout" } },
            { kind = "dialogue", speaker = "旁白", text = "救援计时开始。" },
        } },
        { name = "set_cooldown", steps = {
            { kind = "command", name = "set_time_key", args = { "cooldown", 1 } },
            { kind = "dialogue", speaker = "旁白", text = "冷却开始。" },
        } },
        { name = "set_rescue_old", steps = {
            { kind = "command", name = "set_time_key", args = { "rescue", 1, "timeout_old" } },
            { kind = "dialogue", speaker = "旁白", text = "旧限计时开始。" },
        } },
        { name = "cancel_rescue", steps = {
            { kind = "command", name = "clear_time_key", args = { "rescue" } },
            { kind = "dialogue", speaker = "旁白", text = "计时取消。" },
        } },
        { name = "branch_check", steps = {
            { kind = "branch", cases = {
                { when = { "pred", "has_time_key", "rescue" },
                  steps = { { kind = "dialogue", speaker = "旁白", text = "TIME_KEY_SET" } } },
                { when = { "pred", "not_has_time_key", "rescue" },
                  steps = { { kind = "dialogue", speaker = "旁白", text = "TIME_KEY_MISSING" } } },
            }, fallback = { { kind = "dialogue", speaker = "旁白", text = "BRANCH_FALLBACK" } } },
        } },
        { name = "bad_target", steps = {
            { kind = "command", name = "set_time_key", args = { "rescue", 3, "missing_seg" } },
        } },
        { name = "rescue_timeout", steps = {
            { kind = "dialogue", speaker = "旁白", text = "救援超时。" },
        } },
        { name = "timeout_old", steps = {
            { kind = "dialogue", speaker = "旁白", text = "旧限超时。" },
        } },
    }
end

local function build_content()
    return {
        game_config = { initialMudRoomId = "room_hub" },
        mud_rooms = {
            {
                id = "room_hub", name = "试炼厅", description = "",
                interactables = {
                    { id = "stone_start", name = "启动石", command = "touch",
                      flow = { type = "story", targetId = "set_rescue" } },
                    { id = "stone_cooldown", name = "冷却石", command = "ignite",
                      flow = { type = "story", targetId = "set_cooldown" } },
                    { id = "stone_old", name = "旧限石", command = "kindle",
                      flow = { type = "story", targetId = "set_rescue_old" } },
                    { id = "stone_cancel", name = "取消石", command = "wipe",
                      flow = { type = "story", targetId = "cancel_rescue" } },
                    { id = "stone_branch", name = "分支石", command = "probe",
                      flow = { type = "story", targetId = "branch_check" } },
                    { id = "stone_bad", name = "断链石", command = "smash",
                      flow = { type = "story", targetId = "bad_target" } },
                    { id = "dial_days", name = "日晷", command = "wait",
                      effects = { { type = "advance_time", days = 3 } } },
                    { id = "dial_slot", name = "更漏", command = "tick",
                      effects = { { type = "advance_time", timeSlots = 1 } } },
                },
            },
        },
        story_segments = { version = 1, segments = build_segments() },
    }
end

------------------------------------------------------------------
-- 夹具：公共入口引擎与内核级 ctx（合同 §5：清扫/确认由宿主驱动，测试模拟宿主调用）
------------------------------------------------------------------

-- 经公共入口 new_session 构造引擎；time_key 相关事件捕获进 events。
local function new_engine_with_capture(events)
    local engine = rpg.new_session({
        content = build_content(),
        listeners = { function(event, payload)
            if event == "story_state_changed" then
                events[#events + 1] = payload
            end
        end },
    })
    engine:ensure_initial_room()
    return engine
end

-- 内核级 ctx（结构对齐 init.lua build_engine_ctx）：全链测试直接驱动 story_engine
-- 与 time_keys 的宿主级 API，不经过 MUD。
local function new_kernel_ctx(events)
    local state = state_mod.new(0) -- 起始 江湖一年一月一日·辰时（time_slot=4）
    local ctx = {
        state = state,
        content = loader.load(build_content()),
        log = { info = function() end, warn = function() end, error = function() end },
        placeholders = {},
    }
    if events then
        state_mod.on_event(state, function(event, payload)
            if event == "story_state_changed" then
                events[#events + 1] = payload
            end
        end)
    end
    return ctx
end

-- 启动剧情段并回应到完成；回应失败显式报错（不吞失败）。
local function run_segment(ctx, segment_id)
    local outcome = story_engine.start(ctx, segment_id)
    local guard = 0
    while outcome.status == "prompt" do
        guard = guard + 1
        if guard > 100 then
            H.fail("剧情推进超过 100 步，疑似死循环")
        end
        outcome = story_engine.reply(ctx, outcome.prompt.prompt_id)
        if outcome.success == false then
            H.fail("剧情回应失败: " .. tostring(outcome.message))
        end
    end
    return outcome
end

-- 统计 events 中 time_key 型事件；返回 {count, last}。
local function time_key_events(events)
    local count, last = 0, nil
    for _, payload in ipairs(events) do
        if payload.time_key ~= nil then
            count = count + 1
            last = payload
        end
    end
    return count, last
end

-- 追加一个含单条 branch（首 case 用给定 when）的段并加载，返回错误（失败时 H.fail）。
local function load_when_error(when)
    local content = build_content()
    table.insert(content.story_segments.segments, {
        name = "when_probe",
        steps = { { kind = "branch",
            cases = { { when = when,
                steps = { { kind = "dialogue", speaker = "旁白", text = "中" } } } },
            fallback = { { kind = "dialogue", speaker = "旁白", text = "落" } } } },
    })
    return H.expect_error_code("content_invalid", loader.load, content)
end

-- 追加一个含单条 set_time_key 命令的段并加载，返回错误。
local function load_set_time_key_error(args)
    local content = build_content()
    table.insert(content.story_segments.segments, {
        name = "cmd_probe",
        steps = { { kind = "command", name = "set_time_key", args = args } },
    })
    return H.expect_error_code("content_invalid", loader.load, content)
end

------------------------------------------------------------------
-- 内容加载（合同 §3.2）
------------------------------------------------------------------

H.test("加载：set_time_key 两参与三参合法装载", function()
    local content = loader.load(build_content())
    local step = content.story_segments.set_rescue.steps[1]
    H.eq("set_time_key", step.name, "命令名")
    H.eq(3, #step.args, "三参形式")
    H.eq("rescue", step.args[1], "key 保持字符串")
    H.eq(3, step.args[2], "days 保持数字字面量")
    H.eq("rescue_timeout", step.args[3], "target 保持字符串")
    H.eq(2, #content.story_segments.set_cooldown.steps[1].args, "两参形式保留")
    H.eq(1, #content.story_segments.cancel_rescue.steps[1].args, "clear_time_key 单参装载")
end)

H.test("加载：set_time_key days 必须是 ≥1 的整数字面量（数字串拒绝）", function()
    local cases = {
        { { "k", 0 }, "0" }, { { "k", -1 }, "负数" },
        { { "k", 1.5 }, "小数" }, { { "k", "3" }, "数字串" },
        { { "k", true }, "布尔" },
    }
    for _, case in ipairs(cases) do
        local err = load_set_time_key_error(case[1])
        H.contains({ err.message }, "set_time_key", case[2] .. " 的错误应指明命令名")
        H.contains({ err.message }, "days", case[2] .. " 的错误应指明字段")
    end
end)

H.test("加载：set_time_key 元数与参数类型校验", function()
    local cases = {
        { { "k" }, "1 参" },
        { { "k", 3, "t", "x" }, "4 参" },
        { { "", 3 }, "空 key" },
        { { "k", 3, 42 }, "target 为数字" },
    }
    for _, case in ipairs(cases) do
        local err = load_set_time_key_error(case[1])
        H.contains({ err.message }, "set_time_key", case[2] .. " 的错误应指明命令名")
    end
end)

H.test("加载：set_time_key 的 target 不做加载期存在性校验", function()
    local content = build_content()
    table.insert(content.story_segments.segments, {
        name = "loose_target",
        steps = {
            { kind = "command", name = "set_time_key", args = { "k", 1, "no_such_seg" } },
            { kind = "dialogue", speaker = "旁白", text = "完" },
        },
    })
    local loaded = loader.load(content)
    H.truthy(loaded.story_segments.loose_target ~= nil,
        "target 段不存在也应加载成功（执行期校验，对齐 C# StoryStateCommands.cs:192-195）")
end)

H.test("加载：clear_time_key 需要且只需要 1 个非空字符串", function()
    local cases = {
        { {}, "0 参" }, { { "k", "x" }, "2 参" }, { { "" }, "空串" }, { { 5 }, "非串" },
    }
    for _, case in ipairs(cases) do
        local content = build_content()
        table.insert(content.story_segments.segments, {
            name = "clear_probe",
            steps = { { kind = "command", name = "clear_time_key", args = case[1] } },
        })
        local err = H.expect_error_code("content_invalid", loader.load, content)
        H.contains({ err.message }, "clear_time_key", case[2] .. " 的错误应指明命令名")
    end
end)

H.test("加载：has_time_key / not_has_time_key 谓词装载与校验", function()
    -- 合法装载（branch_check 段两种谓词并存）
    local content = loader.load(build_content())
    local branch = content.story_segments.branch_check.steps[1]
    H.eq("has_time_key", branch.cases[1].when.name, "谓词一")
    H.eq("not_has_time_key", branch.cases[2].when.name, "谓词二")
    -- 元数错误
    local err = load_when_error({ "pred", "has_time_key", "a", "b" })
    H.contains({ err.message }, "has_time_key", "元数错误应指明谓词名")
    -- 非字符串参数
    err = load_when_error({ "pred", "not_has_time_key", 5 })
    H.contains({ err.message }, "非空字符串", "非串参数拒绝")
    -- 未知谓词仍拒绝，且文案含更新后的支持清单
    err = load_when_error({ "pred", "has_money", "100" })
    H.contains({ err.message }, "has_money", "指明未知谓词名")
    H.contains({ err.message }, "not_has_time_key", "支持清单已更新")
end)

H.test("加载：未知命令仍拒绝（文案含命令名与更新后的支持清单）；set_flag 现规则不变", function()
    local content = build_content()
    table.insert(content.story_segments.segments, {
        name = "unknown_cmd",
        steps = { { kind = "command", name = "grant_exp", args = { "100" } } },
    })
    local err = H.expect_error_code("content_invalid", loader.load, content)
    H.contains({ err.message }, "grant_exp", "错误信息应指明命令名")
    H.contains({ err.message }, "set_time_key", "支持清单已更新")
    -- set_flag 数字参数维持现拒绝规则
    local content2 = build_content()
    table.insert(content2.story_segments.segments, {
        name = "flag_probe",
        steps = { { kind = "command", name = "set_flag", args = { 5 } } },
    })
    err = H.expect_error_code("content_invalid", loader.load, content2)
    H.contains({ err.message }, "set_flag", "现规则错误信息不变")
end)

------------------------------------------------------------------
-- 故事执行（经公共入口 MUD 路径）
------------------------------------------------------------------

H.test("执行：set_time_key 无条件发事件；clear_time_key 存在才发、不存在不发不报错", function()
    local events = {}
    local engine = new_engine_with_capture(events)
    local res = engine:execute("touch stone_start")
    H.truthy(res.success, "剧情应启动: " .. tostring(res.message))
    W.finish_story(engine)
    local count, last = time_key_events(events)
    H.eq(1, count, "set 应恰好发一次 time_key 事件（无条件）")
    H.eq("rescue", last.time_key, "事件 key")
    H.truthy(last.set == true, "set=true")

    -- 键确实写入：branch has_time_key 命中
    local probe = engine:execute("probe stone_branch")
    H.truthy(probe.success, "分支剧情应启动: " .. tostring(probe.message))
    local prompt = engine:get_pending_prompt()
    H.contains({ prompt.text }, "TIME_KEY_SET", "has_time_key 命中")
    W.finish_story(engine)

    -- clear：存在 → 删除 + 事件
    local cancel = engine:execute("wipe stone_cancel")
    H.truthy(cancel.success, "取消剧情应启动: " .. tostring(cancel.message))
    W.finish_story(engine)
    count, last = time_key_events(events)
    H.eq(2, count, "clear 存在时再发一次")
    H.eq("rescue", last.time_key, "事件 key")
    H.truthy(last.set == false, "set=false")

    -- clear：不存在 → 无事件、不报错（对齐 C# StoryStateCommands.cs:241-250）
    local again = engine:execute("wipe stone_cancel")
    H.truthy(again.success, "clear 不存在的键不报错: " .. tostring(again.message))
    W.finish_story(engine)
    count = time_key_events(events)
    H.eq(2, count, "不存在时不发事件")

    -- 删除后分支走 not_has_time_key
    local probe2 = engine:execute("probe stone_branch")
    H.truthy(probe2.success, "分支剧情再次启动")
    prompt = engine:get_pending_prompt()
    H.contains({ prompt.text }, "TIME_KEY_MISSING", "not_has_time_key 命中")
    W.finish_story(engine)
end)

H.test("执行：branch not_has_time_key 在从未设键时命中", function()
    local events = {}
    local engine = new_engine_with_capture(events)
    local res = engine:execute("probe stone_branch")
    H.truthy(res.success, "分支剧情应启动: " .. tostring(res.message))
    local prompt = engine:get_pending_prompt()
    H.contains({ prompt.text }, "TIME_KEY_MISSING", "无键时 not_has_time_key 命中")
    W.finish_story(engine)
    local count = time_key_events(events)
    H.eq(0, count, "分支判定不发事件")
end)

H.test("执行：set_time_key 目标段不存在 → invalid_argument 且不写键", function()
    -- 公共入口 MUD 路径：错误码原样传播（故事运行中断）
    local events = {}
    local engine = new_engine_with_capture(events)
    local err = H.expect_error_code("invalid_argument", function()
        return engine:execute("smash stone_bad")
    end)
    H.contains({ err.message }, "missing_seg", "错误应指明缺失段 id")

    -- 内核路径：校验发生在写键之前（先校验后写键，§0.2）
    local ctx = new_kernel_ctx(events)
    err = H.expect_error_code("invalid_argument", story_engine.start, ctx, "bad_target")
    H.contains({ err.message }, "missing_seg", "错误应指明缺失段 id")
    H.falsy(ctx.state.story.time_keys.rescue, "不写键")
    H.falsy(next(ctx.state.story.time_keys), "time_keys 保持空表")
    local count = time_key_events(events)
    H.eq(0, count, "失败不发布 set 事件")
end)

------------------------------------------------------------------
-- 内核全链（合同 §5：清扫/确认由宿主驱动，测试模拟宿主按序调用）
------------------------------------------------------------------

H.test("全链：set→推进时钟→check_expired→acknowledge→重设（旧确认失效）", function()
    local events = {}
    local ctx = new_kernel_ctx(events)

    run_segment(ctx, "set_rescue")
    local entry = ctx.state.story.time_keys.rescue
    H.truthy(entry ~= nil, "键已写入")
    H.eq("rescue", entry.key, "key")
    H.eq(3, entry.limit_days, "limit_days")
    H.eq("rescue_timeout", entry.target_story_id, "target")
    H.eq(1, entry.started_at.year, "started 年")
    H.eq(1, entry.started_at.month, "started 月")
    H.eq(1, entry.started_at.day, "started 日")
    H.eq(4, entry.started_at.time_slot, "started 时辰（辰=4）")
    H.eq(4, entry.deadline_at.day, "deadline=起始+3 整日")
    H.eq(4, entry.deadline_at.time_slot, "deadline 保留时辰")
    local count = time_key_events(events)
    H.eq(1, count, "set 无条件发事件")

    -- 推进 3 整日：期限相等不过期（严格 >，对齐 StoryServiceTests.cs:488-489）
    clock_mod.advance_days(ctx.state.clock, 3)
    H.eq(0, #time_keys.check_expired(ctx.state), "期限相等不过期")

    -- 再推进 1 时辰：严格过期；有目标键只返回不删、可重复返回（幂等）
    clock_mod.advance_time_slots(ctx.state.clock, 1)
    local expired = time_keys.check_expired(ctx.state)
    H.eq(1, #expired, "返回一条过期条目")
    H.eq("rescue", expired[1].key, "条目 key")
    H.eq("rescue_timeout", expired[1].target_story_id, "条目 target")
    H.eq(4, expired[1].deadline_at.day, "条目 deadline 日")
    H.truthy(time_keys.has(ctx.state, "rescue"), "有目标键不删除")
    H.eq(1, #time_keys.check_expired(ctx.state), "可重复返回（幂等）")
    count = time_key_events(events)
    H.eq(1, count, "只返回不发事件")

    -- acknowledge：成功删除 + 恰一次事件；重复确认 false
    H.truthy(time_keys.acknowledge(ctx.state, expired[1]), "确认成功")
    H.falsy(time_keys.has(ctx.state, "rescue"), "确认后键删除")
    count, last = time_key_events(events)
    H.eq(2, count, "确认发一次事件")
    H.eq("rescue", last.time_key, "确认事件 key")
    H.truthy(last.set == false, "确认事件 set=false")
    H.falsy(time_keys.acknowledge(ctx.state, expired[1]), "重复确认失败")

    -- 重设同 key 使旧确认失效（对齐 StoryServiceTests.cs:543-558）
    run_segment(ctx, "set_rescue_old") -- rescue 1 日 → timeout_old
    clock_mod.advance_days(ctx.state.clock, 1)
    clock_mod.advance_time_slots(ctx.state.clock, 1)
    local old_expired = time_keys.check_expired(ctx.state)[1]
    H.truthy(old_expired ~= nil, "旧期限条目返回")
    H.eq(5, old_expired.deadline_at.day, "旧 deadline=day5")
    run_segment(ctx, "set_rescue") -- 同 key 重设 3 日 → rescue_timeout
    local replaced = ctx.state.story.time_keys.rescue
    H.truthy(replaced ~= nil, "重设后键保留（整体替换）")
    H.eq(3, replaced.limit_days, "新 limit_days")
    H.eq(8, replaced.deadline_at.day, "新 deadline=旧起始+3 整日（day5 时辰6 → day8）")
    H.falsy(time_keys.acknowledge(ctx.state, old_expired), "旧确认对新期限失效")
    H.truthy(time_keys.has(ctx.state, "rescue"), "确认失败键保留")
    H.eq(8, ctx.state.story.time_keys.rescue.deadline_at.day, "键未被误删")
    count = time_key_events(events)
    H.eq(4, count, "失败确认不发事件")
end)

H.test("全链：无目标键（两参）过期由清扫就地删除并恰发一次 cleared 事件", function()
    local events = {}
    local ctx = new_kernel_ctx(events)

    run_segment(ctx, "set_cooldown") -- set_time_key cooldown 1（两参）
    local entry = ctx.state.story.time_keys.cooldown
    H.truthy(entry ~= nil, "键已写入")
    H.eq("", entry.target_story_id, "无目标 → 空串（纯冷却键）")
    H.eq(1, entry.limit_days, "limit_days")

    clock_mod.advance_days(ctx.state.clock, 1)
    H.truthy(time_keys.has(ctx.state, "cooldown"), "期限相等不过期")
    H.eq(0, #time_keys.check_expired(ctx.state), "未过期不删除")

    clock_mod.advance_time_slots(ctx.state.clock, 1)
    local expired = time_keys.check_expired(ctx.state)
    H.eq(0, #expired, "无目标键就地删除、不进入返回列表")
    H.falsy(time_keys.has(ctx.state, "cooldown"), "键已被删除")
    -- 恰发一次 cleared 事件
    local cleared_count, cleared_payload = 0, nil
    for _, payload in ipairs(events) do
        if payload.cleared ~= nil then
            cleared_count = cleared_count + 1
            cleared_payload = payload
        end
    end
    H.eq(1, cleared_count, "恰发一次 cleared 事件")
    H.eq("cooldown", cleared_payload.cleared[1], "cleared 数组含被删 key")
end)

return H
