-- tests/test_integration.lua -- 验收走查（PLAN §8）：移动→喝汤消耗时段→阿芦选择 0→
-- 告示→阵眼出现「先撤渡民」→保存恢复与一次性交互保持。另覆盖任务要求的
-- 非法行动 / 过期提示 / 忙状态 / 多会话隔离 / 存档字段校验的反例索引。

local H = require("tests.helpers")
local rpg = require("kernel.init")
local W = require("tests.world")

H.test("[验收] 完整走查：喝汤→选项0→告示→阵眼先撤渡民→存档恢复", function()
    local engine = W.new_engine()
    H.eq(31, engine:get_clock().year, "开局：三十年后（第 31 年）")

    -- 1. 初始化初始房间（来自内容配置，不写死内核）
    local enter = engine:ensure_initial_room()
    H.truthy(enter.success, "进入归鹤渡入口")
    H.eq("zyty_guihe_entrance", engine:get_current_room_id(), "初始房间")

    -- 2. look 输出
    local look = engine:execute("look")
    H.truthy(look.success, "look 成功")
    H.contains(look.lines, "封渡木牌", "房间描述")

    -- 3. 移动到汤摊并喝汤：消耗 1 时辰（一次性）
    H.truthy(engine:execute("go east").success, "go east")
    local before_slots = engine:get_clock().absolute_slots
    local drink = engine:execute("drink drink_soup")
    H.truthy(drink.success, "喝汤成功")
    H.eq(before_slots + 1, engine:get_clock().absolute_slots, "时辰 +1")
    local drink_again = engine:execute("drink drink_soup")
    H.eq("exhausted", drink_again.code, "一次性：第二次拒绝")

    -- 4. 阿芦问答，选择 0（山里没有人质）
    local ask = engine:execute("ask ask_soup_girl")
    H.truthy(ask.success, "询问阿芦")
    local prompt = engine:get_pending_prompt()
    H.eq("dialogue", prompt.kind, "对白")
    H.truthy(engine:story_reply(prompt.prompt_id).success, "回应阿芦对白")
    prompt = engine:get_pending_prompt()
    H.eq("choice", prompt.kind, "选择")
    local choose = engine:story_reply(prompt.prompt_id, 1)
    H.truthy(choose.success, "选择 0 成功")
    W.finish_story(engine)
    H.truthy(engine:get_flags().zyty_guihe_answer_hostage ~= nil, "hostage 标记")

    -- 5. 告示牌读悬赏（置 bounty_seen，阵眼前置）
    H.truthy(engine:execute("go west").success, "回入口")
    H.truthy(engine:execute("go north").success, "到告示牌")
    local read = engine:execute("read read_bounty")
    H.truthy(read.success, "读告示")
    H.truthy(engine:get_flags().zyty_guihe_bounty_seen ~= nil, "bounty_seen 标记")

    -- 6. 栈桥检视阵眼：branch 命中 hostage → 「先撤渡民」
    H.truthy(engine:execute("go south").success, "回入口")
    H.truthy(engine:execute("go west").success, "到栈桥")
    local inspect = engine:execute("inspect inspect_array_eye")
    H.truthy(inspect.success, "阵眼剧情启动")
    prompt = engine:get_pending_prompt()
    H.truthy(engine:story_reply(prompt.prompt_id).success, "主角对白回应")
    prompt = engine:get_pending_prompt()
    H.contains({ prompt.text }, "先撤渡民", "燕孤鸿关键台词")

    -- 7. 剧情走完 + 保存
    while engine:is_busy() do
        prompt = engine:get_pending_prompt()
        if prompt.kind == "choice" then
            H.truthy(engine:story_reply(prompt.prompt_id, 1).success, "选择回应")
        else
            H.truthy(engine:story_reply(prompt.prompt_id).success, "对白回应")
        end
    end
    H.truthy(engine:is_segment_completed("zyty_guihe_inspect_array"), "阵眼段完成")
    H.truthy(engine:get_flags().zyty_guihe_yan_support ~= nil, "yan_support 标记")

    local record = engine:save()

    -- 8. 恢复：状态全部保持，一次性交互仍拒绝，剧情完成状态保持
    local restored = rpg.restore(record, { content = W.load_content() })
    H.eq("zyty_guihe_pier", restored:get_current_room_id(), "恢复到栈桥")
    H.eq(engine:get_clock().absolute_slots, restored:get_clock().absolute_slots, "时钟保持")
    H.truthy(restored:is_segment_completed("zyty_guihe_ask_aflu"), "阿芦段完成保持")
    H.truthy(restored:is_segment_completed("zyty_guihe_inspect_array"), "阵眼段完成保持")
    local restored_drink = restored:execute_action("interact:drink:drink_soup") -- 需先回汤摊才存在；此处应在栈桥被拒
    H.eq("action_not_available", restored_drink.code, "行动 id 属于其它房间")
    restored:execute("go east")
    restored:execute("go east")
    local still_exhausted = restored:execute("drink drink_soup")
    H.eq("exhausted", still_exhausted.code, "恢复后喝汤仍耗尽")
    H.eq(1, (restored:save().mud.interactions["mud:zyty_guihe_soup_stall|drink_soup"]),
        "计数仍是 1")
end)

H.test("[反例] 非法行动汇总", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    H.falsy(engine:execute("teleport").success, "未知命令拒绝")
    H.falsy(engine:execute("go void").success, "未知方向拒绝")
    H.falsy(engine:execute("drink 无此物").success, "未知目标拒绝")
    H.falsy(engine:execute_action("interact:drink:drink_soup").success, "其它房间的行动 id 拒绝")
    local empty = engine:execute("   ")
    H.falsy(empty.success, "空白命令拒绝")
    H.eq("empty_command", empty.code, "错误码")
end)

H.test("[反例] 过期提示与忙状态汇总", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("ask ask_soup_girl")
    local prompt = engine:get_pending_prompt()
    -- 未回应时的过期提示
    H.eq("stale_prompt", engine:story_reply("zyty_guihe_ask_aflu#999").code, "过期 ID 拒绝")
    -- 忙状态
    H.eq("story_busy", engine:execute("look").code, "busy 拒绝")
    -- 回应后旧 ID 仍拒绝
    H.truthy(engine:story_reply(prompt.prompt_id).success, "正确回应")
    H.eq("stale_prompt", engine:story_reply(prompt.prompt_id).code, "已回应提示再次回应拒绝")
    -- 走完剧情后 not_waiting
    W.finish_story(engine, 1)
    H.eq("not_waiting", engine:story_reply(prompt.prompt_id).code, "完成后无提示可回应")
end)

H.test("[反例] 存档字段校验汇总索引", function()
    -- 详细逐项见 test_save.lua / test_save_validation.lua；此处验证 python/bob 走查引用的汇总点：
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.story.completed["not_a_segment"] = true
    -- completed 键引用未知剧情段拒绝（PLAN §6 恢复校验「剧情段引用存在」，2026-11-20 补齐，
    -- 与 story_runtime.segment_id 同契约；详细用例见 test_save_validation.lua）
    local err = H.expect_error_code("save_invalid", rpg.restore, record,
        { content = W.load_content() })
    H.contains({ err.message }, "not_a_segment", "消息指明未知段 id")
    local bad = engine:save()
    bad.story_runtime = { segment_id = "x", cursor = {}, pending = { prompt_id = "y", kind = "dialogue" } }
    H.expect_error_code("save_invalid", rpg.restore, bad, { content = W.load_content() })
end)

return H
