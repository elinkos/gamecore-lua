-- tests/test_save.lua -- 存档导出/恢复：往返一致、一次性交互保持、挂起剧情恢复、
-- 字段校验拒绝损坏存档、多会话隔离。

local H = require("tests.helpers")
local rpg = require("kernel.init")
local W = require("tests.world")

H.test("存档往返：房间/时钟/标记/日志/完成段保持", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")
    engine:execute("ask ask_soup_girl")
    local prompt = engine:get_pending_prompt()
    engine:story_reply(prompt.prompt_id)
    prompt = engine:get_pending_prompt()
    engine:story_reply(prompt.prompt_id, 1)
    W.finish_story(engine)

    local record = engine:save()
    H.eq(1, record.version, "版本")
    H.eq("guihe", record.game_id, "game_id")
    H.eq(31, record.clock.year, "年份（30 年偏移）")
    H.truthy(record.mud.current_room_id == "zyty_guihe_soup_stall", "当前房间")
    H.truthy(record.story.completed["zyty_guihe_ask_aflu"] == true, "完成段入档")
    H.eq(1, record.mud.interactions["mud:zyty_guihe_soup_stall|drink_soup"], "交互计数")
    H.eq(1, #record.journal, "日志条数")

    local restored = rpg.restore(record, { content = W.load_content() })
    H.eq("zyty_guihe_soup_stall", restored:get_current_room_id(), "恢复房间")
    H.eq(engine:get_clock().absolute_slots, restored:get_clock().absolute_slots, "时钟一致")
    H.truthy(restored:is_segment_completed("zyty_guihe_ask_aflu"), "完成段恢复")
    H.eq(engine:get_last_story_id(), restored:get_last_story_id(), "last_story_id")
    H.truthy(restored:get_flags().zyty_guihe_answer_hostage ~= nil, "标记恢复")
    H.eq(1, #restored:get_journal(), "日志恢复")
    H.falsy(restored:is_busy(), "无挂起剧情")
    -- 再存档应与原存档一致（除 output 之外的字段）
    local record2 = restored:save()
    H.truthy(table.concat({
        tostring(record2.mud.current_room_id) .. "|" .. record2.clock.year .. "|" ..
        record2.clock.month .. "|" .. record2.clock.day .. "|" .. record2.clock.time_slot,
    }, "") == table.concat({
        tostring(record.mud.current_room_id) .. "|" .. record.clock.year .. "|" ..
        record.clock.month .. "|" .. record.clock.day .. "|" .. record.clock.time_slot,
    }, ""), "核心字段一致")
end)

H.test("一次性交互耗尽状态在恢复后保持", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")
    local record = engine:save()
    local restored = rpg.restore(record, { content = W.load_content() })
    local res = restored:execute("drink drink_soup")
    H.falsy(res.success, "恢复后再次喝汤应被拒绝")
    H.eq("exhausted", res.code, "错误码")
    H.contains({ res.message }, "没有多余的汤碗", "耗尽文案")
    H.eq(1, (record.mud.interactions["mud:zyty_guihe_soup_stall|drink_soup"]), "计数不变")
end)

H.test("busy 存档默认拒绝；allow_busy 显式放开后挂起剧情可恢复", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("ask ask_soup_girl")
    H.truthy(engine:is_busy(), "剧情挂起中")
    -- 默认拒绝
    H.expect_error_code("story_busy", engine.save, engine)
    -- 显式放开
    local record = engine:save({ allow_busy = true })
    H.truthy(record.story_runtime ~= nil, "story_runtime 入档")
    H.eq("zyty_guihe_ask_aflu", record.story_runtime.segment_id, "段 id")
    H.eq("zyty_guihe_ask_aflu#1", record.story_runtime.pending.prompt_id, "pending id")

    local restored = rpg.restore(record, { content = W.load_content() })
    H.truthy(restored:is_busy(), "恢复后仍忙")
    local look_res = restored:execute("look")
    H.falsy(look_res.success, "恢复后 MUD 命令仍被拒")
    H.eq("story_busy", look_res.code, "错误码")
    -- 用原 prompt_id 回应
    local res = restored:story_reply(record.story_runtime.pending.prompt_id)
    H.truthy(res.success, "原提示 ID 回应成功: " .. tostring(res.message))
    local restored_prompt = restored:get_pending_prompt()
    H.eq("choice", restored_prompt.kind, "推进到选择")
    H.eq("zyty_guihe_ask_aflu#2", restored_prompt.prompt_id, "选择提示 ID")
    W.finish_story(restored, 1)
    H.truthy(restored:is_segment_completed("zyty_guihe_ask_aflu"), "段完成")
end)

H.test("挂起中的剧情可存档恢复并用原 prompt_id 回应", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("ask ask_soup_girl")   -- 对白挂起
    local prompt = engine:get_pending_prompt()
    local record = engine:save({ allow_busy = true })

    local restored = rpg.restore(record, { content = W.load_content() })
    H.truthy(restored:is_busy(), "恢复后仍忙")
    local look_res = restored:execute("look")
    H.falsy(look_res.success, "恢复后 MUD 命令仍被拒")
    H.eq("story_busy", look_res.code, "错误码")
    -- 用原 prompt_id 回应
    local res = restored:story_reply(prompt.prompt_id)
    H.truthy(res.success, "原提示 ID 回应成功: " .. tostring(res.message))
    local restored_prompt = restored:get_pending_prompt()
    H.eq("choice", restored_prompt.kind, "推进到选择")
    H.eq("zyty_guihe_ask_aflu#2", restored_prompt.prompt_id, "选择提示 ID")
    W.finish_story(restored, 1)
    H.truthy(restored:is_segment_completed("zyty_guihe_ask_aflu"), "段完成")
end)

H.test("choice 挂起（深层游标）存档恢复", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("ask ask_soup_girl")
    local prompt = engine:get_pending_prompt()
    engine:story_reply(prompt.prompt_id)
    prompt = engine:get_pending_prompt()  -- choice 挂起
    local record = engine:save({ allow_busy = true })
    H.eq("choice", record.story_runtime.pending.kind, "choice pending")
    local restored = rpg.restore(record, { content = W.load_content() })
    H.eq("choice", restored:get_pending_prompt().kind, "恢复 choice")
    H.eq(3, #restored:get_pending_prompt().options, "选项完整")
    -- 回复选项 1 并走完
    local res = restored:story_reply(record.story_runtime.pending.prompt_id, 1)
    H.truthy(res.success, "恢复后选择成功")
    W.finish_story(restored)
    H.truthy(restored:is_segment_completed("zyty_guihe_ask_aflu"), "段完成")
end)

H.test("损坏存档：版本不匹配拒绝", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.version = 999
    H.expect_error_code("save_invalid", rpg.restore, record, { content = W.load_content() })
    record.version = nil
    H.expect_error_code("save_invalid", rpg.restore, record, { content = W.load_content() })
end)

H.test("损坏存档：game_id 不匹配拒绝（命名空间校验）", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.game_id = "another_game"
    H.expect_error_code("save_invalid", rpg.restore, record, { content = W.load_content() })
end)

H.test("损坏存档：时钟字段越界拒绝", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.clock.month = 13
    H.expect_error_code("save_invalid", rpg.restore, record, { content = W.load_content() })
    local record2 = engine:save()
    record2.clock.time_slot = 12
    H.expect_error_code("save_invalid", rpg.restore, record2, { content = W.load_content() })
    local record3 = engine:save()
    record3.clock.day = 0
    H.expect_error_code("save_invalid", rpg.restore, record3, { content = W.load_content() })
end)

H.test("损坏存档：当前房间不存在拒绝", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.mud.current_room_id = "no_such_room"
    H.expect_error_code("save_invalid", rpg.restore, record, { content = W.load_content() })
end)

H.test("损坏存档：交互计数非法拒绝", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.mud.interactions["mud:x|y"] = -1
    H.expect_error_code("save_invalid", rpg.restore, record, { content = W.load_content() })
    local record2 = engine:save()
    record2.mud.interactions["bad_key"] = 1
    H.expect_error_code("save_invalid", rpg.restore, record2, { content = W.load_content() })
    local record3 = engine:save()
    record3.mud.interactions["mud:x|y"] = 1.5
    H.expect_error_code("save_invalid", rpg.restore, record3, { content = W.load_content() })
end)

H.test("损坏存档：剧情标记值类型非法拒绝", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.story.variables["flag_x"] = { table = true }
    H.expect_error_code("save_invalid", rpg.restore, record, { content = W.load_content() })
end)

H.test("损坏存档：story_runtime 游标越界/不一致拒绝", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("ask ask_soup_girl")
    local record2 = engine:save({ allow_busy = true })
    record2.story_runtime.cursor[1].index = 99
    H.expect_error_code("save_invalid", rpg.restore, record2, { content = W.load_content() })
    -- prompt_id 与游标重算不一致
    local record3 = engine:save({ allow_busy = true })
    record3.story_runtime.pending.prompt_id = "zyty_guihe_ask_aflu#42"
    H.expect_error_code("save_invalid", rpg.restore, record3, { content = W.load_content() })
    -- pending.kind 与步骤类型不一致
    local record4 = engine:save({ allow_busy = true })
    record4.story_runtime.pending.kind = "choice"
    H.expect_error_code("save_invalid", rpg.restore, record4, { content = W.load_content() })
    -- 段不存在
    local record5 = engine:save({ allow_busy = true })
    record5.story_runtime.segment_id = "no_such_segment"
    H.expect_error_code("save_invalid", rpg.restore, record5, { content = W.load_content() })
end)

H.test("交互次数独立于旗标：清旗标不清次数，读档不能重放效果", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")
    H.truthy(engine:get_flags().zyty_guihe_answer_hostage == nil, "喝汤不产生旗标")
    local record = engine:save()
    -- 从存档中清掉全部旗标（模拟旗标与次数互不绑定）
    record.story.variables = {}
    local restored = rpg.restore(record, { content = W.load_content() })
    H.eq(1, #restored:get_journal(), "日志保持（不随旗标丢失）")
    local again = restored:execute("drink drink_soup")
    H.falsy(again.success, "旗标清空后一次性交互仍不可重放")
    H.eq("exhausted", again.code, "错误码")
    H.eq(1, (restored:save().mud.interactions["mud:zyty_guihe_soup_stall|drink_soup"]),
        "计数保持为 1，未被旗标重置")
end)

H.test("多会话隔离：两个实例互不影响", function()
    local a = W.new_engine()
    local b = W.new_engine()
    a:ensure_initial_room()
    b:ensure_initial_room()

    a:execute("go east")
    H.eq("zyty_guihe_soup_stall", a:get_current_room_id(), "A 在汤摊")
    H.eq("zyty_guihe_entrance", b:get_current_room_id(), "B 在入口")

    a:execute("drink drink_soup")
    local res_b = b:execute("drink drink_soup")
    H.falsy(res_b.success, "B 在入口没有喝汤命令")
    H.eq("command_unavailable", res_b.code, "B 拒绝")

    -- A 挂起剧情不影响 B
    a:execute("ask ask_soup_girl")
    H.truthy(a:is_busy(), "A 忙")
    H.falsy(b:is_busy(), "B 不忙")
    local b_res = b:execute("go north")
    H.truthy(b_res.success, "B 可自由行动")
    H.eq("zyty_guihe_notice", b:get_current_room_id(), "B 到告示牌")

    -- 存档彼此独立（A 挂起中，按默认语义须显式放开才可存档）
    local record_a = a:save({ allow_busy = true })
    local record_b = b:save()
    H.neq(record_a.mud.current_room_id, record_b.mud.current_room_id, "存档房间不同")
    local restored_b = rpg.restore(record_b, { content = W.load_content() })
    H.eq("zyty_guihe_notice", restored_b:get_current_room_id(), "恢复 B 不受 A 影响")
    H.falsy(restored_b:is_busy(), "B 无剧情")
end)

H.test("必填状态字段缺失必须 save_invalid（不得静默重置，删字段不可绕过一次性）", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")

    local r1 = engine:save()
    r1.mud.interactions = nil
    H.expect_error_code("save_invalid", rpg.restore, r1, { content = W.load_content() })

    local r2 = engine:save()
    r2.mud.cooldowns = nil
    H.expect_error_code("save_invalid", rpg.restore, r2, { content = W.load_content() })

    local r3 = engine:save()
    r3.story.variables = nil
    H.expect_error_code("save_invalid", rpg.restore, r3, { content = W.load_content() })

    local r4 = engine:save()
    r4.story.completed = nil
    H.expect_error_code("save_invalid", rpg.restore, r4, { content = W.load_content() })

    local r5 = engine:save()
    r5.journal = nil
    H.expect_error_code("save_invalid", rpg.restore, r5, { content = W.load_content() })

    -- 对照：字段齐全时正常恢复（喝汤仍不可重放）
    local restored = rpg.restore(engine:save(), { content = W.load_content() })
    H.eq("exhausted", restored:execute("drink drink_soup").code, "一次性状态保持")
end)

H.test("交互键引用校验：未知房间/未知交互对象拒绝；合法已执行键放行", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local content = W.load_content()

    local r1 = engine:save()
    r1.mud.interactions["mud:no_such_room|drink_soup"] = 1
    local err = H.expect_error_code("save_invalid", rpg.restore, r1, { content = content })
    H.contains({ err.message }, "no_such_room", "指明未知房间")

    local r2 = engine:save()
    r2.mud.interactions["mud:zyty_guihe_soup_stall|no_such_thing"] = 1
    local err2 = H.expect_error_code("save_invalid", rpg.restore, r2, { content = content })
    H.contains({ err2.message }, "no_such_thing", "指明未知交互对象")

    local r3 = engine:save()
    r3.mud.cooldowns["mud:zyty_guihe_entrance|ghost"] = 10
    local err3 = H.expect_error_code("save_invalid", rpg.restore, r3, { content = content })
    H.contains({ err3.message }, "ghost", "冷却键同样引用校验")

    -- 合法键（observe_ferry 无 execution 策略也属真实交互对象）放行且保留
    local r4 = engine:save()
    r4.mud.interactions["mud:zyty_guihe_entrance|observe_ferry"] = 2
    r4.mud.cooldowns["mud:zyty_guihe_entrance|observe_ferry"] = 42
    local restored = rpg.restore(r4, { content = content })
    H.eq(2, (restored:save().mud.interactions["mud:zyty_guihe_entrance|observe_ferry"]),
        "合法键计数保留")
    H.eq(42, (restored:save().mud.cooldowns["mud:zyty_guihe_entrance|observe_ferry"]),
        "合法键冷却保留")
end)

H.test("journal 恢复包含时辰快照", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")
    local entry = engine:get_journal()[1]
    H.truthy(entry.year == 31 and entry.day == 1, "快照年份/日")
    local record = engine:save()
    H.eq(31, record.journal[1].year, "入档快照")
    H.truthy(record.journal[1].time_slot ~= nil, "入档时辰")
end)

return H
