-- tests/test_time_keys_integration.lua -- 限时剧情 time_keys 集成端到端验收（集成者切片）。
-- 覆盖（验收清单 ↔ 用例）：
--   设置/清除/覆盖 + 命令与谓词加载运行 ………………… 用例 1（公共入口 MUD 全链）
--   期限相等不触发 / 超过触发、带目标保留幂等 ………… 用例 2
--   带目标排序（deadline 总时辰数 → key 字节序）+ 排空 … 用例 3
--   无目标删除（clock_changed 清扫、cleared 恰一次）…… 用例 4
--   排空挂起在提示 → 不抢答、宿主手动确认 …………… 用例 5
--   忙时不抢当前剧情 ……………………………………… 用例 6
--   三元组确认失败保留重试 ……………………………… 用例 7
--   排空失败（故事中断）键保留可重试 …………………… 用例 8
--   存读往返 / 读档通知（恢复时清扫+入队）……………… 用例 9/10
--   坏档 / 版本策略（save_invalid 不静默）……………… 用例 11
-- 驱动对齐 C# TimedStoryCoordinator：clock_changed/读档只清扫入队（kernel/init.lua
-- attach_timed_story_driver），排空/确认由宿主（本测试模拟宿主）显式调用。
-- 内容表全部自建，不改 examples/。

local STANDALONE = ROOT == nil -- 公共入口 run_tests.lua 已注入全局 ROOT；独立 dofile 时自建
if STANDALONE then
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path
end

local H = require("tests.helpers")
local rpg = require("kernel.init")
local loader = require("kernel.content_loader")

H.current_file = "tests/test_time_keys_integration.lua"

io.write("== tests/test_time_keys_integration.lua（宿主: " .. _VERSION .. "）==\n")

-- 本模块增量统计（同 test_time_keys_save.lua）：公共入口下 H.results 为共享累计表，
-- 尾部汇总只取相对基线的增量差值；不清零、不篡改共享表。
local base_passed = H.results.passed
local base_failed = H.results.failed
local base_failures = #H.results.failures

------------------------------------------------------------------
-- 自建内容
------------------------------------------------------------------

local function build_segments()
    return {
        { name = "set_rescue", steps = {
            { kind = "command", name = "set_time_key", args = { "rescue", 3, "seg_prompt" } },
            { kind = "dialogue", speaker = "旁白", text = "救援计时开始。" },
        } },
        { name = "set_cooldown", steps = {
            { kind = "command", name = "set_time_key", args = { "cooldown", 1 } },
            { kind = "dialogue", speaker = "旁白", text = "冷却开始。" },
        } },
        { name = "set_rescue_short", steps = {
            { kind = "command", name = "set_time_key", args = { "rescue", 1, "seg_auto" } },
            { kind = "dialogue", speaker = "旁白", text = "短限计时开始。" },
        } },
        { name = "cancel_rescue", steps = {
            { kind = "command", name = "clear_time_key", args = { "rescue" } },
            { kind = "dialogue", speaker = "旁白", text = "计时取消。" },
        } },
        { name = "set_sort_beta", steps = {
            { kind = "command", name = "set_time_key", args = { "Beta", 2, "seg_auto" } },
            { kind = "dialogue", speaker = "旁白", text = "乙计时。" },
        } },
        { name = "set_sort_alpha", steps = {
            { kind = "command", name = "set_time_key", args = { "alpha", 2, "seg_auto" } },
            { kind = "dialogue", speaker = "旁白", text = "甲计时。" },
        } },
        { name = "set_sort_gamma", steps = {
            { kind = "command", name = "set_time_key", args = { "gamma", 3, "seg_auto" } },
            { kind = "dialogue", speaker = "旁白", text = "丙计时。" },
        } },
        { name = "set_fkey", steps = {
            { kind = "command", name = "set_time_key", args = { "fkey", 1, "seg_fail" } },
            { kind = "dialogue", speaker = "旁白", text = "故障计时开始。" },
        } },
        { name = "branch_check", steps = {
            { kind = "branch", cases = {
                { when = { "pred", "has_time_key", "rescue" },
                  steps = { { kind = "dialogue", speaker = "旁白", text = "TIME_KEY_SET" } } },
                { when = { "pred", "not_has_time_key", "rescue" },
                  steps = { { kind = "dialogue", speaker = "旁白", text = "TIME_KEY_MISSING" } } },
            }, fallback = { { kind = "dialogue", speaker = "旁白", text = "BRANCH_FALLBACK" } } },
        } },
        -- 限时剧情目标段：同步完成 / 挂起在提示 / 执行中断（target 未在加载期校验）
        { name = "seg_auto", steps = {
            { kind = "command", name = "log", args = { "限时剧情同步完成。" } },
        } },
        { name = "seg_prompt", steps = {
            { kind = "dialogue", speaker = "信使", text = "救援超时。" },
        } },
        { name = "seg_fail", steps = {
            { kind = "command", name = "set_time_key", args = { "inner", 1, "no_such_seg" } },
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
                    { id = "stone_set", name = "启动石", command = "touch",
                      flow = { type = "story", targetId = "set_rescue" } },
                    { id = "stone_cooldown", name = "冷却石", command = "ignite",
                      flow = { type = "story", targetId = "set_cooldown" } },
                    { id = "stone_short", name = "短限石", command = "kindle",
                      flow = { type = "story", targetId = "set_rescue_short" } },
                    { id = "stone_cancel", name = "取消石", command = "wipe",
                      flow = { type = "story", targetId = "cancel_rescue" } },
                    { id = "stone_beta", name = "乙石", command = "tap",
                      flow = { type = "story", targetId = "set_sort_beta" } },
                    { id = "stone_alpha", name = "甲石", command = "press",
                      flow = { type = "story", targetId = "set_sort_alpha" } },
                    { id = "stone_gamma", name = "丙石", command = "turn",
                      flow = { type = "story", targetId = "set_sort_gamma" } },
                    { id = "stone_fkey", name = "故障石", command = "flip",
                      flow = { type = "story", targetId = "set_fkey" } },
                    { id = "stone_branch", name = "分支石", command = "probe",
                      flow = { type = "story", targetId = "branch_check" } },
                    { id = "dial_1d", name = "一日晷", command = "rest",
                      effects = { { type = "advance_time", days = 1 } } },
                    { id = "dial_2d", name = "两日晷", command = "wait",
                      effects = { { type = "advance_time", days = 2 } } },
                    { id = "dial_3d", name = "三日晷", command = "stay",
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
-- 夹具与断言辅助
------------------------------------------------------------------

-- 经公共入口构造引擎（attach_timed_story_driver 已订阅 clock_changed 并做初始清扫）。
local function new_engine(events)
    local listeners = nil
    if events then
        listeners = { function(event, payload)
            if event == "story_state_changed" then
                events[#events + 1] = payload
            end
        end }
    end
    local engine = rpg.new_session({ content = build_content(), listeners = listeners })
    engine:ensure_initial_room()
    return engine
end

local function run(engine, cmdline)
    local res = engine:execute(cmdline)
    H.truthy(res.success, "命令应成功: " .. cmdline .. " → " .. tostring(res.message))
    return res
end

-- 回应直到剧情结束（choice 一律选 1）；失败显式报错不吞。
local function finish_story(engine)
    local guard = 0
    while engine:is_busy() do
        guard = guard + 1
        if guard > 100 then
            H.fail("剧情推进超过 100 步，疑似死循环")
        end
        local prompt = engine:get_pending_prompt()
        H.truthy(prompt ~= nil, "busy 状态但没有 pending 提示（内核不变式被破坏）")
        local res
        if prompt.kind == "choice" then
            res = engine:story_reply(prompt.prompt_id, 1)
        else
            res = engine:story_reply(prompt.prompt_id)
        end
        H.truthy(res.success,
            "剧情回应应成功: code=" .. tostring(res.code) .. " msg=" .. tostring(res.message))
    end
end

-- 启动分支段并断言谓词命中文本。
local function probe_branch(engine, expected)
    run(engine, "probe stone_branch")
    local prompt = engine:get_pending_prompt()
    H.contains({ prompt.text }, expected, "谓词分支应命中 " .. expected)
    finish_story(engine)
end

local function count_key_set(events, flag)
    local count = 0
    for _, payload in ipairs(events or {}) do
        if payload.time_key ~= nil and payload.set == flag then
            count = count + 1
        end
    end
    return count
end

local function collect_cleared(events)
    local out = {}
    for _, payload in ipairs(events or {}) do
        if payload.cleared ~= nil then
            out[#out + 1] = payload
        end
    end
    return out
end

-- 新引擎设置 rescue（3 日 → seg_prompt）并完成故事后存档，供坏档用例篡改。
local function fresh_record()
    local engine = new_engine(nil)
    run(engine, "touch stone_set")
    finish_story(engine)
    return engine:save()
end

------------------------------------------------------------------
-- 用例
------------------------------------------------------------------

H.test("用例1 加载运行：set/clear/覆盖命令 + has/not_has 谓词经公共入口端到端", function()
    local events = {}
    local engine = new_engine(events)
    -- 设置（三参带目标）：起始 day1·辰4，+3 整日 → deadline day4·辰4（时辰保留）
    run(engine, "touch stone_set")
    finish_story(engine)
    local keys = engine:get_time_keys()
    H.eq(1, #keys, "设置后恰一键")
    H.eq("rescue", keys[1].key, "key")
    H.eq(3, keys[1].limit_days, "limit_days")
    H.eq("seg_prompt", keys[1].target_story_id, "target")
    H.eq(1, keys[1].started_at.day, "started 日")
    H.eq(4, keys[1].started_at.time_slot, "started 时辰（辰=4）")
    H.eq(4, keys[1].deadline_at.day, "deadline=起始+3 整日")
    H.eq(4, keys[1].deadline_at.time_slot, "deadline 保留时辰")
    H.eq(1, count_key_set(events, true), "set 无条件发事件")
    probe_branch(engine, "TIME_KEY_SET")

    -- 覆盖：同 key 重设整体替换（1 日 → seg_auto）
    run(engine, "kindle stone_short")
    finish_story(engine)
    keys = engine:get_time_keys()
    H.eq(1, #keys, "同 key 不新增")
    H.eq(1, keys[1].limit_days, "覆盖后 limit_days 替换")
    H.eq("seg_auto", keys[1].target_story_id, "覆盖后 target 替换")
    H.eq(2, count_key_set(events, true), "覆盖再发一次 set 事件")
    probe_branch(engine, "TIME_KEY_SET")

    -- 清除：存在才删除才发事件
    run(engine, "wipe stone_cancel")
    finish_story(engine)
    H.eq(0, #engine:get_time_keys(), "clear 后删除")
    H.eq(1, count_key_set(events, false), "clear 发一次 set=false")
    probe_branch(engine, "TIME_KEY_MISSING")

    -- 清除不存在的键：不报错、不发事件（对齐 StoryStateCommands.cs:241-250）
    run(engine, "wipe stone_cancel")
    finish_story(engine)
    H.eq(1, count_key_set(events, false), "clear 不存在不发事件")
end)

H.test("用例2 期限边界：相等不触发；超过 1 时辰触发；带目标键幂等保留", function()
    local events = {}
    local engine = new_engine(events)
    run(engine, "touch stone_set")
    finish_story(engine)
    run(engine, "stay dial_3d") -- 恰好 3 整日：当前 day4·辰4 == deadline
    H.eq(0, #engine:check_expired_story_keys(), "期限相等不过期（严格 >）")
    H.eq(1, #engine:get_time_keys(), "键保留")
    H.eq(0, #collect_cleared(events), "未过期不清扫不发事件")
    run(engine, "tick dial_slot") -- +1 时辰：严格超过
    local report = engine:check_expired_story_keys()
    H.eq(1, #report, "过期返回一条")
    H.eq("rescue", report[1].key, "条目 key")
    H.eq("seg_prompt", report[1].target_story_id, "条目 target")
    H.eq(4, report[1].deadline_at.day, "条目 deadline 日")
    H.eq(4, report[1].deadline_at.time_slot, "条目 deadline 时辰")
    H.eq(1, #engine:get_time_keys(), "带目标键只返回不删除")
    H.eq(1, #engine:check_expired_story_keys(), "可重复返回（幂等）")
    H.eq(1, count_key_set(events, true), "只返回不发新事件")
    H.eq(0, #collect_cleared(events), "未删键不发 cleared")
end)

H.test("用例3 排序与排空：deadline 总时辰数 → key 字节序；同步完成成功才确认", function()
    local events = {}
    local engine = new_engine(events)
    run(engine, "tap stone_beta")     -- Beta   2 日 → seg_auto
    finish_story(engine)
    run(engine, "press stone_alpha")  -- alpha  2 日 → seg_auto
    finish_story(engine)
    run(engine, "turn stone_gamma")   -- gamma  3 日 → seg_auto
    finish_story(engine)
    local keys = engine:get_time_keys()
    H.eq(3, #keys, "三键")
    H.eq("Beta", keys[1].key, "导出按 key 字节序（Ordinal：B<a，区别于忽略大小写）")
    H.eq("alpha", keys[2].key, "导出序二")
    H.eq("gamma", keys[3].key, "导出序三")
    run(engine, "stay dial_3d")  -- day4·辰4：Beta/alpha（day3·辰4）与 gamma（day4·辰4）均过期
    run(engine, "tick dial_slot")
    local report = engine:check_expired_story_keys()
    H.eq(3, #report, "三条全部过期")
    H.eq("Beta", report[1].key, "同 deadline 按 key 字节序排前")
    H.eq("alpha", report[2].key, "同 deadline 字节序排后")
    H.eq("gamma", report[3].key, "deadline 更晚者靠后")
    local result = engine:drain_expired_story_keys()
    H.eq(3, #result.ran, "按序排空三条")
    H.eq("Beta", result.ran[1].key, "排空序一")
    H.eq("alpha", result.ran[2].key, "排空序二")
    H.eq("gamma", result.ran[3].key, "排空序三")
    for i = 1, 3 do
        H.eq("completed", result.ran[i].status, "第 " .. i .. " 条同步完成")
        H.truthy(result.ran[i].acknowledged, "第 " .. i .. " 条成功才确认")
    end
    H.eq(0, result.pending, "队列排空")
    H.eq(0, #engine:get_time_keys(), "确认后全部删除")
    H.eq(3, count_key_set(events, false), "恰三次确认事件")
    H.falsy(engine:is_busy(), "引擎空闲")
end)

H.test("用例4 无目标键：clock_changed 清扫就地删除、cleared 恰一次", function()
    local events = {}
    local engine = new_engine(events)
    run(engine, "ignite stone_cooldown")
    finish_story(engine)
    local keys = engine:get_time_keys()
    H.eq(1, #keys, "设置一键")
    H.eq("", keys[1].target_story_id, "两参形式 → 空串（纯冷却键）")
    run(engine, "rest dial_1d") -- 恰好 1 日 = deadline
    H.eq(0, #engine:check_expired_story_keys(), "期限相等不过期")
    H.eq(1, #engine:get_time_keys(), "未过期不删除")
    H.eq(0, #collect_cleared(events), "未过期不清扫")
    run(engine, "tick dial_slot") -- +1 时辰：clock_changed 已自动清扫
    H.eq(0, #engine:check_expired_story_keys(), "无目标键不进入返回列表")
    H.eq(0, #engine:get_time_keys(), "就地删除")
    local cleared = collect_cleared(events)
    H.eq(1, #cleared, "恰发一次 cleared 事件")
    H.truthy(cleared[1].cleared ~= nil and cleared[1].cleared[1] == "cooldown",
        "cleared 数组含被删 key")
    run(engine, "tick dial_slot")
    H.eq(1, #collect_cleared(events), "不重复发 cleared")
end)

H.test("用例5 排空挂起：保留键交宿主回应（不自动抢答），完成后手动确认", function()
    local engine = new_engine(nil)
    run(engine, "touch stone_set")
    finish_story(engine)
    run(engine, "stay dial_3d")
    run(engine, "tick dial_slot")
    local result = engine:drain_expired_story_keys()
    H.eq(1, #result.ran, "排空一条")
    local item = result.ran[1]
    H.eq("rescue", item.key, "条目 key")
    H.eq("prompt", item.status, "挂起在提示")
    H.falsy(item.acknowledged, "未完成不确认")
    H.truthy(item.prompt ~= nil and item.prompt.kind == "dialogue", "提示交宿主")
    H.truthy(engine:is_busy(), "引擎忙于限时剧情")
    H.eq(1, #engine:get_time_keys(), "键保留")
    local res = engine:story_reply(item.prompt.prompt_id)
    H.truthy(res.success and res.outcome == "story_completed",
        "宿主回应后剧情完成（Engine:story_reply 以 outcome 报告）")
    H.truthy(engine:acknowledge_story_key(item.expired), "宿主手动确认成功")
    H.eq(0, #engine:get_time_keys(), "确认后删除")
    H.falsy(engine:acknowledge_story_key(item.expired), "重复确认 false")
end)

H.test("用例6 忙时不抢剧情：排空暂停入队；空闲后恢复执行", function()
    local events = {}
    local engine = new_engine(events)
    run(engine, "kindle stone_short") -- rescue 1 日 → seg_auto
    finish_story(engine)
    run(engine, "wait dial_2d") -- 已过期：clock_changed 只清扫入队，不排空
    H.eq(1, #engine:check_expired_story_keys(), "过期条目已入队待排空")
    run(engine, "probe stone_branch") -- 另起剧情并挂起在提示
    local prompt = engine:get_pending_prompt()
    H.contains({ prompt.text }, "TIME_KEY_SET", "当前剧情挂起在提示")
    local result = engine:drain_expired_story_keys()
    H.eq(0, #result.ran, "忙时不启动限时剧情")
    H.eq(1, result.pending, "条目留在队列")
    H.truthy(engine:is_busy(), "原剧情未被抢断")
    H.contains({ engine:get_pending_prompt().text }, "TIME_KEY_SET", "提示未被替换")
    finish_story(engine)
    result = engine:drain_expired_story_keys()
    H.eq(1, #result.ran, "空闲后排空")
    H.eq("completed", result.ran[1].status, "同步完成")
    H.truthy(result.ran[1].acknowledged, "成功才确认")
    H.eq(0, #engine:get_time_keys(), "确认后删除")
end)

H.test("用例7 确认三元组：deadline/target 不符失败保留，原条目重试成功", function()
    local engine = new_engine(nil)
    run(engine, "touch stone_set")
    finish_story(engine)
    run(engine, "stay dial_3d")
    run(engine, "tick dial_slot")
    local entry = engine:check_expired_story_keys()[1]
    H.truthy(entry ~= nil, "取得过期条目")
    local bad_deadline = {
        key = entry.key,
        target_story_id = entry.target_story_id,
        deadline_at = { year = entry.deadline_at.year, month = entry.deadline_at.month,
            day = entry.deadline_at.day + 1, time_slot = entry.deadline_at.time_slot },
    }
    H.falsy(engine:acknowledge_story_key(bad_deadline), "deadline 不符 → false")
    H.eq(1, #engine:get_time_keys(), "失败保留")
    H.falsy(engine:acknowledge_story_key({ key = entry.key,
        target_story_id = "wrong_target", deadline_at = entry.deadline_at }),
        "target 不符 → false")
    H.eq(1, #engine:get_time_keys(), "失败仍保留")
    H.truthy(engine:acknowledge_story_key(entry), "原条目重试成功")
    H.eq(0, #engine:get_time_keys(), "重试成功后删除")
end)

H.test("用例8 排空失败：故事中断记录错误、键保留、下次清扫重新返回可重试", function()
    local engine = new_engine(nil)
    run(engine, "flip stone_fkey") -- fkey 1 日 → seg_fail（内部 set_time_key 目标缺失）
    finish_story(engine)
    run(engine, "rest dial_1d")
    run(engine, "tick dial_slot")
    local result = engine:drain_expired_story_keys()
    H.eq(1, #result.ran, "排空一条")
    H.eq("failed", result.ran[1].status, "故事执行中断")
    H.truthy(result.ran[1].error ~= nil and result.ran[1].error.code == "invalid_argument",
        "错误码原样记录")
    H.falsy(result.ran[1].acknowledged, "失败不确认")
    H.eq(1, #engine:get_time_keys(), "失败键保留")
    local retry = engine:check_expired_story_keys()
    H.eq(1, #retry, "下次清扫重新返回（重试入口）")
    H.eq("fkey", retry[1].key, "重试条目 key")
end)

H.test("用例9 存读往返：导出字节序、字段全保留、恢复不重算 deadline", function()
    local engine = new_engine(nil)
    run(engine, "touch stone_set")     -- rescue 3 日 → seg_prompt
    finish_story(engine)
    run(engine, "ignite stone_cooldown") -- cooldown 1 日（无目标）
    finish_story(engine)
    local record = engine:save()
    local tk = record.story.time_keys
    H.eq(2, #tk, "导出数组两条")
    H.eq("cooldown", tk[1].key, "导出按 key 字节序")
    H.eq("rescue", tk[2].key, "导出序二")
    H.eq(4, tk[2].deadline_at.day, "day1+3 → day4")
    H.eq(4, tk[2].deadline_at.time_slot, "时辰保留")
    local restored = rpg.restore(record, { content = build_content() })
    local keys = restored:get_time_keys()
    H.eq(2, #keys, "恢复两条")
    local by_key = {}
    for _, entry in ipairs(keys) do
        by_key[entry.key] = entry
    end
    for _, src in ipairs(tk) do
        local entry = by_key[src.key]
        H.truthy(entry ~= nil, "恢复含 " .. src.key)
        H.eq(src.limit_days, entry.limit_days, src.key .. ".limit_days")
        H.eq(src.target_story_id, entry.target_story_id, src.key .. ".target_story_id")
        for _, field in ipairs({ "year", "month", "day", "time_slot" }) do
            H.eq(src.started_at[field], entry.started_at[field],
                src.key .. ".started_at." .. field)
            H.eq(src.deadline_at[field], entry.deadline_at[field],
                src.key .. ".deadline_at." .. field)
        end
    end
    H.eq(0, #restored:check_expired_story_keys(), "恢复后未过期不触发")
    H.eq(0, restored:drain_expired_story_keys().pending, "无待处理限时剧情")
end)

H.test("用例10 读档通知：恢复时初始清扫无目标键、入队有目标键（对齐 SaveLoadedEvent）", function()
    local engine = new_engine(nil)
    run(engine, "touch stone_set")
    finish_story(engine)
    run(engine, "ignite stone_cooldown")
    finish_story(engine)
    local record = engine:save()
    record.clock = { year = 1, month = 1, day = 5, time_slot = 6 } -- 合法范围内拨快：读档时已过期
    local cleared_events = {}
    local restored = rpg.restore(record, { content = build_content(),
        listeners = { function(event, payload)
            if event == "story_state_changed" and payload.cleared ~= nil then
                cleared_events[#cleared_events + 1] = payload
            end
        end } })
    local keys = restored:get_time_keys()
    H.eq(1, #keys, "无目标键读档即清扫")
    H.eq("rescue", keys[1].key, "有目标键保留")
    H.eq(1, #cleared_events, "初始清扫恰发一次 cleared（读档通知路径）")
    H.truthy(cleared_events[1].cleared[1] == "cooldown", "cleared 含被删 key")
    local result = restored:drain_expired_story_keys()
    H.eq(1, #result.ran, "有目标键读档后入队，排空执行")
    H.eq("prompt", result.ran[1].status, "seg_prompt 挂起")
    local res = restored:story_reply(result.ran[1].prompt.prompt_id)
    H.truthy(res.success and res.outcome == "story_completed",
        "宿主回应完成（Engine:story_reply 以 outcome 报告）")
    H.truthy(restored:acknowledge_story_key(result.ran[1].expired), "确认成功")
    H.eq(0, #restored:get_time_keys(), "确认后删除")
end)

H.test("用例11 坏档与版本策略：save_invalid 不静默；缺字段兼容恢复空集", function()
    local content = { content = build_content() }
    -- version ≠ 1 → 整体拒绝（SaveGame.cs:44-54 等价：版本不等于当前即拒绝）
    local r1 = fresh_record()
    r1.version = 46
    local err = H.expect_error_code("save_invalid", rpg.restore, r1, content)
    H.contains({ err.message }, "版本", "版本错误文案")
    -- limit_days 非法
    local r2 = fresh_record()
    r2.story.time_keys[1].limit_days = 0
    err = H.expect_error_code("save_invalid", rpg.restore, r2, content)
    H.contains({ err.message }, "limit_days", "消息含字段名")
    -- 非空 target 引用缺失（本仓更严方向，先例 save_service.lua:114-117）
    local r3 = fresh_record()
    r3.story.time_keys[1].target_story_id = "no_such_seg"
    err = H.expect_error_code("save_invalid", rpg.restore, r3, content)
    H.contains({ err.message }, "no_such_seg", "消息含 target")
    -- 时钟字段越界
    local r4 = fresh_record()
    r4.story.time_keys[1].deadline_at.day = 31
    err = H.expect_error_code("save_invalid", rpg.restore, r4, content)
    H.contains({ err.message }, "deadline_at", "消息含字段路径")
    -- version=1 缺 time_keys 字段 → 兼容恢复空集（可选字段向后兼容，M.VERSION 保持 1）
    local r5 = fresh_record()
    r5.story.time_keys = nil
    local restored = rpg.restore(r5, content)
    H.eq(0, #restored:get_time_keys(), "缺字段兼容恢复空集")
end)

H.test("用例12 内容加载：含 time_keys 命令/谓词的内容经加载器校验，未知命令仍拒绝", function()
    local content = loader.load(build_content())
    H.truthy(content.story_segments.set_rescue ~= nil, "含新命令的内容加载成功")
    H.eq(3, #content.story_segments.set_rescue.steps[1].args, "set_time_key 三参保留")
    H.eq(2, #content.story_segments.set_cooldown.steps[1].args, "两参形式保留")
    H.eq("has_time_key", content.story_segments.branch_check.steps[1].cases[1].when.name,
        "谓词装载")
    local bad = build_content()
    table.insert(bad.story_segments.segments, {
        name = "unknown_cmd",
        steps = { { kind = "command", name = "grant_exp", args = { "1" } } },
    })
    local err = H.expect_error_code("content_invalid", loader.load, bad)
    H.contains({ err.message }, "grant_exp", "未知命令仍拒绝")
end)

------------------------------------------------------------------

-- 本模块增量统计与独立宿主失败上报（不吞失败）。
local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== time_keys 集成测试结果（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failures then
    io.write("失败明细:\n")
    for i = base_failures + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end

if mod_failed > 0 and STANDALONE then
    error("time keys integration tests failed")
end
