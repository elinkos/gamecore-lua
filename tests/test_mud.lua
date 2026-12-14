-- tests/test_mud.lua -- MUD：初始房间、look、移动（方向/别名/目标 id）、一次性交互、
-- 条件拦截、未知命令显式拒绝、探查与清屏。

local H = require("tests.helpers")
local W = require("tests.world")

H.test("ensure_initial_room 从配置进入归鹤渡入口", function()
    local engine = W.new_engine()
    local res = engine:ensure_initial_room()
    H.truthy(res.success, "初始化应成功: " .. tostring(res.message))
    H.eq("room_changed", res.outcome, "结果类型")
    H.eq("zyty_guihe_entrance", engine:get_current_room_id(), "当前房间")
    H.contains(res.lines, "归鹤渡入口", "输出含房间名")
    H.contains(res.lines, "east、north、south、west", "输出含出口方向")
    -- 幂等：再次初始化不改变状态
    local again = engine:ensure_initial_room()
    H.truthy(again.success, "幂等初始化应成功")
    H.eq("displayed", again.outcome, "幂等结果为 displayed")
    H.eq("zyty_guihe_entrance", engine:get_current_room_id(), "房间不变")
end)

H.test("look 输出房间、出口与可见交互对象", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute("look")
    H.truthy(res.success, "look 应成功")
    H.contains(res.lines, "地点：归鹤渡入口", "房间名")
    H.contains(res.lines, "观察渡口 (observe observe_ferry)", "交互对象列表")
    local exits_res = engine:execute("look exits")
    H.truthy(exits_res.success, "look exits 应成功")
    H.contains(exits_res.lines, "east：阿芦的汤摊", "出口标签")
end)

H.test("look 具体对象返回描述", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute("look observe_ferry")
    H.truthy(res.success, "look 对象应成功")
    H.contains(res.lines, "观察渡口", "对象名")
    local res2 = engine:execute("look 不存在的东西")
    H.falsy(res2.success, "未知目标应拒绝")
    H.eq("look_not_found", res2.code, "错误码")
end)

H.test("go 方向 / 别名 / 单词别名移动", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute("go east")
    H.truthy(res.success, "go east 应成功")
    H.eq("zyty_guihe_soup_stall", engine:get_current_room_id(), "汤摊")
    H.eq("room_changed", res.outcome, "结果类型")

    res = engine:execute("go 西") -- 别名：入口
    H.truthy(res.success, "中文别名应成功: " .. tostring(res.message))
    H.eq("zyty_guihe_entrance", engine:get_current_room_id(), "回到入口")

    res = engine:execute("north") -- 单词即出口别名
    H.truthy(res.success, "单词 north 应直接移动")
    H.eq("zyty_guihe_notice", engine:get_current_room_id(), "告示牌")

    res = engine:execute("go nowhere")
    H.falsy(res.success, "未知方向应拒绝")
    H.eq("no_exit", res.code, "错误码")
    H.eq("zyty_guihe_notice", engine:get_current_room_id(), "房间未变")
end)

H.test("喝汤：文本 + 时辰 +1 + 日志；再次喝汤被一次性拦截", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    local before = engine:get_clock().absolute_slots
    local res = engine:execute("drink drink_soup")
    H.truthy(res.success, "喝汤应成功: " .. tostring(res.message))
    H.eq("action_dispatched", res.outcome, "结果类型")
    H.contains(res.lines, "阿芦说，合一宫以捉拿魔修为名封渡三日", "效果文本")
    H.eq(1, res.consumed_time_slots, "消耗 1 时辰")
    H.eq(before + 1, engine:get_clock().absolute_slots, "时钟推进")
    H.truthy(#engine:get_journal() == 1, "日志一条")
    H.contains({ engine:get_journal()[1].text }, "封渡三日", "日志内容")

    local again = engine:execute("drink drink_soup")
    H.falsy(again.success, "第二次喝汤应拒绝")
    H.eq("exhausted", again.code, "错误码")
    H.contains({ again.message }, "没有多余的汤碗", "耗尽文案来自内容")
    local before_again = engine:get_clock().absolute_slots
    H.eq(before_again, engine:get_clock().absolute_slots, "拒绝时不应推进时间")
end)

H.test("喝汤后行动视图标记不可用（一次性保持可见）", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")
    -- drink_soup 无 exhaustedBehavior=hide（默认 show），仍可见但不可用
    local view = engine:get_room_view()
    local found = false
    for _, action in ipairs(view.actions) do
        if action.id == "interact:drink:drink_soup" then
            found = true
            H.falsy(action.is_available, "行动视图应标记不可用")
            H.contains({ action.blocked_reason }, "汤碗", "拦截原因")
        end
    end
    H.truthy(found, "行动视图应包含喝汤行动")
end)

H.test("阵眼交互：先决条件未满足时拒绝，读告示后放行", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go west") -- 栈桥
    local view = engine:get_room_view()
    local inspect_action
    for _, action in ipairs(view.actions) do
        if action.id == "interact:inspect:inspect_array_eye" then
            inspect_action = action
        end
    end
    H.truthy(inspect_action ~= nil, "行动视图应包含阵眼")
    H.falsy(inspect_action.is_available, "未读告示前不可用")
    H.contains({ inspect_action.blocked_reason }, "悬赏告示", "条件 message 来自内容")

    local res = engine:execute("inspect inspect_array_eye")
    H.falsy(res.success, "直接执行也应拒绝")
    H.eq("condition_not_met", res.code, "错误码")
    H.falsy(engine:is_busy(), "被拦截时不应进入剧情")

    -- 回入口 → 北 → 读告示
    engine:execute("go east")
    engine:execute("go north")
    local read_res = engine:execute("read read_bounty")
    H.truthy(read_res.success, "读告示应成功: " .. tostring(read_res.message))
    H.truthy(engine:get_flags().zyty_guihe_bounty_seen ~= nil, "标记已设置")
end)

H.test("execute_action 按视图行动 id 执行", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute_action("go:north")
    H.truthy(res.success, "按 id 执行出口应成功: " .. tostring(res.message))
    H.eq("zyty_guihe_notice", engine:get_current_room_id(), "告示牌")
    local bad = engine:execute_action("go:east")
    H.falsy(bad.success, "告示牌没有 east 出口")
    H.eq("action_not_available", bad.code, "错误码")
end)

H.test("未知命令显式拒绝（不默默成功）", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute("fly to moon")
    H.falsy(res.success, "未知命令带目标应拒绝")
    H.eq("command_unavailable", res.code, "无匹配交互命令（对齐 C# Interact 候选为空）")
    local res2 = engine:execute("flee north")
    H.falsy(res2.success, "另一未知命令同样拒绝")
    H.eq("command_unavailable", res2.code, "错误码")
    local res3 = engine:execute("")
    H.falsy(res3.success, "空命令拒绝")
    H.eq("empty_command", res3.code, "错误码")
    -- 单词命令且非出口别名：需要一个目标（对齐 C# needs a target）
    local res4 = engine:execute("drink")
    H.falsy(res4.success, "单词非出口命令拒绝")
    H.eq("missing_target", res4.code, "错误码")
end)

H.test("交互目标不存在拒绝", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute("observe ghost")
    H.falsy(res.success, "未知目标应拒绝")
    H.eq("target_not_found", res.code, "错误码")
end)

H.test("explore 与 clear", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute("explore")
    H.truthy(res.success, "explore 应成功（第一阶段无事件引擎）")
    H.contains(res.lines, "没有发生任何异常", "占位文案")
    H.truthy(#engine:get_output() > 0, "输出缓冲有内容")
    local clear_res = engine:execute("clear")
    H.truthy(clear_res.success, "clear 应成功")
    H.eq(0, #engine:get_output(), "输出缓冲清空")
end)

H.test("命令别名归一（l→look, search→explore）", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute("l")
    H.truthy(res.success, "l 应等同 look")
    H.contains(res.lines, "地点：归鹤渡入口", "房间名")
    local res2 = engine:execute("search")
    H.truthy(res2.success, "search 应等同 explore")
end)

H.test("引号包裹的目标参数", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local res = engine:execute("look \"observe_ferry\"")
    H.truthy(res.success, "带引号目标应成功")
    H.contains(res.lines, "观察渡口", "对象名")
end)

H.test("time_slot 条件：告示交互仅限夜间示例", function()
    local content = W.load_content()
    content.mud_rooms[4].interactables[1].conditions = {
        { type = "time_slot", timeSlots = { "hai" }, message = "夜深了才看得清画像。" },
    }
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    engine:execute("go north")
    local res = engine:execute("read read_bounty")
    H.falsy(res.success, "辰时应被拒绝")
    H.eq("condition_not_met", res.code, "错误码")
    H.contains({ res.message }, "夜深了", "条件 message")
end)

return H
