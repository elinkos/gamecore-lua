-- tests/test_acceptance_semantics.lua -- 2026-11-19 验收补充语义专项测试：
-- 1) 归鹤渡移动不耗时
-- 2) 喝汤精确 1 时段、不扣钱、无喝汤旗标、journal 时间为推进后
-- 3) ask 无需先喝汤、不耗时、请求发出即占次数（读档不能重放）
-- 4) 选项 0/1/2 分别 hostage/confident/soup
-- 5) branch 只执行首个命中的 case（多旗标时 hostage 优先）
-- 6) 阵眼仅要求 bounty_seen（不要求 asked），未回答走 fallback，阵眼不耗时
-- 7) busy 存档默认拒绝；旧提示 ID / 重复回复必须拒绝
-- 8) 稳定交互次数独立于旗标（见 test_save.lua 对应用例）

local H = require("tests.helpers")
local rpg = require("kernel.init")
local W = require("tests.world")

H.test("[语义1] 归鹤渡移动不耗时（go / 别名 / execute_action / ensure_initial_room）", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local before = engine:get_clock().absolute_slots
    H.truthy(engine:execute("go east").success, "go east")
    H.truthy(engine:execute("go west").success, "go west")
    H.truthy(engine:execute("north").success, "单词别名移动")
    H.truthy(engine:execute_action("go:south").success, "execute_action 移动")
    H.truthy(engine:execute("go 西").success, "中文别名移动")
    H.truthy(engine:execute("go east").success, "go east")
    H.eq(before, engine:get_clock().absolute_slots, "移动前后绝对时辰不变")
end)

H.test("[语义2] 喝汤：精确 1 时段、无旗标（不扣钱）、journal 时间为推进后", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    local before = engine:get_clock().absolute_slots
    local res = engine:execute("drink drink_soup")
    H.truthy(res.success, "喝汤成功")
    H.eq(before + 1, engine:get_clock().absolute_slots, "恰好 +1 时段（不是 0 或更多）")
    -- 无喝汤旗标
    local flags = engine:get_flags()
    H.eq(0, (function() local n = 0 for _ in pairs(flags) do n = n + 1 end return n end)(),
        "喝汤不设置任何旗标")
    -- journal 时间快照为推进后时刻
    local entry = engine:get_journal()[1]
    H.truthy(entry ~= nil, "journal 有条目")
    H.eq(5, entry.time_slot, "条目时辰 = 推进后的巳时（辰4+1）")
    local clock_now = engine:get_clock()
    H.eq(clock_now.year, entry.year, "条目年 = 推进后")
    H.eq(clock_now.month, entry.month, "条目月 = 推进后")
    H.eq(clock_now.day, entry.day, "条目日 = 推进后")
    -- 不扣钱：内核第一阶段无货币系统，效果清单中无任何货币效果（结构证明）
    H.contains(res.lines, "阿芦说，合一宫", "文本效果正常")
    H.eq(1, res.consumed_time_slots, "consumed_time_slots 恒为 1")
end)

H.test("[语义3a] ask 无需先喝汤、不耗时", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    local before = engine:get_clock().absolute_slots
    -- 全新引擎，未喝过汤，直接 ask
    local res = engine:execute("ask ask_soup_girl")
    H.truthy(res.success, "未喝汤也可 ask: " .. tostring(res.message))
    H.eq(before, engine:get_clock().absolute_slots, "ask 不耗时")
    W.finish_story(engine, 1)
    H.eq(before, engine:get_clock().absolute_slots, "整个问答流程不耗时")
end)

H.test("[语义3b] ask 请求发出即占次数（busy 期计数已=1），读档不能重放", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    local res = engine:execute("ask ask_soup_girl")
    H.truthy(res.success, "启动剧情")
    H.truthy(engine:is_busy(), "剧情挂起中")
    -- busy 期用显式 allow_busy 存档查看：请求发出即已占次数
    local record = engine:save({ allow_busy = true })
    H.eq(1, (record.mud.interactions["mud:zyty_guihe_soup_stall|ask_soup_girl"]),
        "挂起中（未回复任何提示）计数已为 1")
    W.finish_story(engine, 1)
    local final_record = engine:save()
    H.eq(1, (final_record.mud.interactions["mud:zyty_guihe_soup_stall|ask_soup_girl"]),
        "完成后仍为 1（只占一次）")
    -- 读档不能重放
    local restored = rpg.restore(final_record, { content = W.load_content() })
    local replay = restored:execute("ask ask_soup_girl")
    H.falsy(replay.success, "读档后再次 ask 应拒绝")
    H.eq("exhausted", replay.code, "错误码")
end)

H.test("[语义4] 选项 0/1/2 分别置 hostage/confident/soup", function()
    -- 选项 1（第二项）→ confident
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go north")
    engine:execute("read read_bounty")
    engine:execute("go south")
    local prompt = W.walk_to_aflu_choice(engine)
    engine:story_reply(prompt.prompt_id, 2) -- 第二项
    W.finish_story(engine)
    H.truthy(engine:get_flags().zyty_guihe_answer_confident ~= nil, "选项 1 → confident")
    H.falsy(engine:get_flags().zyty_guihe_answer_hostage ~= nil, "未置 hostage")
    H.falsy(engine:get_flags().zyty_guihe_answer_soup ~= nil, "未置 soup")

    -- 选项 2（第三项）→ soup
    local engine2 = W.new_engine()
    engine2:ensure_initial_room()
    local prompt2 = W.walk_to_aflu_choice(engine2)
    engine2:story_reply(prompt2.prompt_id, 3)
    W.finish_story(engine2)
    H.truthy(engine2:get_flags().zyty_guihe_answer_soup ~= nil, "选项 2 → soup")
    H.falsy(engine2:get_flags().zyty_guihe_answer_confident ~= nil, "未置 confident")

    -- 选项 0（第一项）→ hostage（主链路已有，此处补显式断言）
    local engine3 = W.new_engine()
    engine3:ensure_initial_room()
    local prompt3 = W.walk_to_aflu_choice(engine3)
    engine3:story_reply(prompt3.prompt_id, 1)
    W.finish_story(engine3)
    H.truthy(engine3:get_flags().zyty_guihe_answer_hostage ~= nil, "选项 0 → hostage")
end)

H.test("[语义5] branch 只执行首个命中 case；多旗标时 hostage 优先", function()
    local content = W.load_content()
    -- 全部旗标已置的探针段（case 顺序与 inspect_array 相同）
    table.insert(content.story_segments.segments, {
        name = "test_priority_all",
        steps = {
            { kind = "command", name = "set_flag", args = { "zyty_guihe_answer_hostage" } },
            { kind = "command", name = "set_flag", args = { "zyty_guihe_answer_confident" } },
            { kind = "command", name = "set_flag", args = { "zyty_guihe_answer_soup" } },
            { kind = "branch", cases = {
                { when = { "pred", "has_flag", "zyty_guihe_answer_hostage" },
                  steps = { { kind = "dialogue", speaker = "燕孤鸿", text = "PRIORITY_HOSTAGE_LINE" } } },
                { when = { "pred", "has_flag", "zyty_guihe_answer_confident" },
                  steps = { { kind = "dialogue", speaker = "燕孤鸿", text = "PRIORITY_CONFIDENT_LINE" } } },
                { when = { "pred", "has_flag", "zyty_guihe_answer_soup" },
                  steps = { { kind = "dialogue", speaker = "燕孤鸿", text = "PRIORITY_SOUP_LINE" } } },
              }, fallback = { { kind = "dialogue", speaker = "燕孤鸿", text = "PRIORITY_FALLBACK_LINE" } } },
        },
    })
    -- 仅 confident+soup 的探针段（验证“首个命中”而非“永远第一项”）
    table.insert(content.story_segments.segments, {
        name = "test_priority_no_hostage",
        steps = {
            { kind = "command", name = "set_flag", args = { "zyty_guihe_answer_confident" } },
            { kind = "command", name = "set_flag", args = { "zyty_guihe_answer_soup" } },
            { kind = "branch", cases = {
                { when = { "pred", "has_flag", "zyty_guihe_answer_hostage" },
                  steps = { { kind = "dialogue", speaker = "燕孤鸿", text = "PRIORITY_HOSTAGE_LINE" } } },
                { when = { "pred", "has_flag", "zyty_guihe_answer_confident" },
                  steps = { { kind = "dialogue", speaker = "燕孤鸿", text = "PRIORITY_CONFIDENT_LINE" } } },
                { when = { "pred", "has_flag", "zyty_guihe_answer_soup" },
                  steps = { { kind = "dialogue", speaker = "燕孤鸿", text = "PRIORITY_SOUP_LINE" } } },
              }, fallback = { { kind = "dialogue", speaker = "燕孤鸿", text = "PRIORITY_FALLBACK_LINE" } } },
        },
    })
    -- 说书棚挂两个探针交互
    table.insert(content.mud_rooms[5].interactables,
        { id = "probe_all", name = "探针A", command = "probe",
          flow = { type = "story", targetId = "test_priority_all" } })
    table.insert(content.mud_rooms[5].interactables,
        { id = "probe_no_hostage", name = "探针B", command = "probe2",
          flow = { type = "story", targetId = "test_priority_no_hostage" } })

    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    engine:execute("go south")
    -- 探针A：三旗标全真 → 只执行第一个 case（hostage）
    local res = engine:execute("probe probe_all")
    H.truthy(res.success, "探针A启动: " .. tostring(res.message))
    local prompt = engine:get_pending_prompt()
    H.contains({ prompt.text }, "PRIORITY_HOSTAGE_LINE", "命中首个 case（hostage）")
    H.not_contains({ prompt.text }, "PRIORITY_CONFIDENT_LINE", "不执行第二个 case")
    H.not_contains({ prompt.text }, "PRIORITY_SOUP_LINE", "不执行第三个 case")
    H.not_contains({ prompt.text }, "PRIORITY_FALLBACK_LINE", "不走 fallback")
    W.finish_story(engine)

    -- 探针B 用全新引擎（探针A置的旗标不得影响本用例）：
    -- 无 hostage → 命中 confident（首个命中项，而非永远第一项）
    local engine2 = W.new_engine({ content = content })
    engine2:ensure_initial_room()
    engine2:execute("go south")
    local res2 = engine2:execute("probe2 probe_no_hostage")
    H.truthy(res2.success, "探针B启动")
    prompt = engine2:get_pending_prompt()
    H.contains({ prompt.text }, "PRIORITY_CONFIDENT_LINE", "无 hostage 时命中 confident")
    H.not_contains({ prompt.text }, "PRIORITY_HOSTAGE_LINE", "hostage 未置时不得命中")
    H.not_contains({ prompt.text }, "PRIORITY_SOUP_LINE", "不继续执行后续 case")
    W.finish_story(engine2)
end)

H.test("[语义6] 阵眼仅要求 bounty_seen（不要求 asked）；未回答走 fallback；阵眼不耗时", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go north")
    engine:execute("read read_bounty")   -- 置 bounty_seen（此交互自身耗 1 时段）
    engine:execute("go south")
    engine:execute("go west")
    -- 全程未 ask 阿芦 → asked 旗标不存在
    H.truthy(engine:get_flags().zyty_guihe_asked_aflu == nil, "asked 旗标未设置")
    local before = engine:get_clock().absolute_slots
    local res = engine:execute("inspect inspect_array_eye")
    H.truthy(res.success, "阵眼不要求 asked，直接可检视: " .. tostring(res.message))
    local prompt = engine:get_pending_prompt()
    engine:story_reply(prompt.prompt_id)
    prompt = engine:get_pending_prompt()
    H.contains({ prompt.text }, "河灯阵不是为了立刻杀人", "未回答走 fallback")
    W.finish_story(engine)
    H.eq(before, engine:get_clock().absolute_slots, "阵眼检视全程不耗时")
end)

H.test("[语义7] busy 存档默认拒绝；旧提示 ID 与重复回复必须拒绝", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    local ask = engine:execute("ask ask_soup_girl")
    H.truthy(ask.success, "剧情启动")
    -- busy 存档默认拒绝
    H.expect_error_code("story_busy", engine.save, engine)
    -- 旧提示 ID 拒绝
    H.eq("stale_prompt", engine:story_reply("zyty_guihe_ask_aflu#999").code, "旧 ID 拒绝")
    -- 正常回应后，同 ID 重复回复拒绝
    local prompt = engine:get_pending_prompt()
    H.truthy(engine:story_reply(prompt.prompt_id).success, "首次回应成功")
    H.eq("stale_prompt", engine:story_reply(prompt.prompt_id).code, "重复回应同 ID 拒绝")
    -- choice 回复一次后再用同 ID 回复拒绝
    prompt = engine:get_pending_prompt()
    H.truthy(engine:story_reply(prompt.prompt_id, 1).success, "选择回应成功")
    H.eq("stale_prompt", engine:story_reply(prompt.prompt_id, 1).code, "重复选择回应拒绝")
    W.finish_story(engine)
    H.eq("not_waiting", engine:story_reply(prompt.prompt_id).code, "完成后无提示可回应")
end)

return H
