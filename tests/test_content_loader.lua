-- tests/test_content_loader.lua -- 内容子集加载与校验：合法内容通过；非法类型/引用显式拒绝。

local H = require("tests.helpers")
local rpg = require("kernel.init")
local W = require("tests.world")

H.test("真实示例内容（归鹤渡）加载成功", function()
    local engine = W.new_engine()
    H.truthy(engine ~= nil, "引擎实例应创建成功")
    local clock = engine:get_clock()
    H.eq(31, clock.year, "示例配置 30 年偏移 → 第 31 年")
    H.eq("chen", clock.time_slot_name, "起始时辰")
end)

H.test("空配置时未配置初始地点", function()
    local content = W.load_content()
    content.game_config.initialMudRoomId = ""
    local engine = W.new_engine({ content = content })
    local res = engine:ensure_initial_room()
    H.falsy(res.success, "应拒绝")
    H.eq("no_initial_room", res.code, "错误码")
end)

H.test("未知 effect 类型加载失败（不默默当成功）", function()
    local content = W.load_content()
    table.insert(content.mud_rooms[2].interactables, {
        id = "bad_effect", name = "坏效果", command = "bad",
        effects = { { type = "add_item", targetId = "某物", quantity = 1 } },
    })
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message }, "add_item", "错误信息应指明类型")
end)

H.test("未知 condition 类型加载失败", function()
    local content = W.load_content()
    content.mud_rooms[1].interactables[1].conditions = {
        { type = "has_silver", amount = 10 },
    }
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("非 story 的 flow 类型加载失败", function()
    local content = W.load_content()
    -- 汤摊 ask_soup_girl 有 flow
    content.mud_rooms[3].interactables[2].flow = { type = "shop", targetId = "shop_x" }
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("出口目标房间不存在加载失败", function()
    local content = W.load_content()
    content.mud_rooms[2].exits[1].targetRoomId = "no_such_room"
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("flow 指向不存在的剧情段加载失败", function()
    local content = W.load_content()
    -- 栈桥 inspect_array_eye 有 flow
    content.mud_rooms[7].interactables[1].flow.targetId = "no_such_segment"
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("房间 id 重复加载失败", function()
    local content = W.load_content()
    local dup = {}
    for k, v in pairs(content.mud_rooms[1]) do dup[k] = v end
    dup.name = "重复房间"
    table.insert(content.mud_rooms, dup)
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("无 flow 且无 effects 的交互对象加载失败", function()
    local content = W.load_content()
    table.insert(content.mud_rooms[1].interactables, {
        id = "empty_thing", name = "空对象", command = "empty",
    })
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("advance_time 无时间消耗加载失败", function()
    local content = W.load_content()
    content.mud_rooms[1].interactables[1].effects[2].timeSlots = 0
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("未知剧情命令加载失败", function()
    local content = W.load_content()
    local seg = content.story_segments.segments[1]
    table.insert(seg.steps, { kind = "command", name = "grant_exp", args = { "100" } })
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message }, "grant_exp", "错误信息应指明命令名")
end)

H.test("未知 pred 加载失败", function()
    local content = W.load_content()
    local seg = content.story_segments.segments[2]
    for _, step in ipairs(seg.steps) do
        if step.kind == "branch" then
            step.cases[1].when = { "pred", "has_money", "100" }
        end
    end
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("when 非 pred 形式加载失败", function()
    local content = W.load_content()
    local seg = content.story_segments.segments[2]
    for _, step in ipairs(seg.steps) do
        if step.kind == "branch" then
            step.cases[1].when = { "expr", "money > 100" }
        end
    end
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message }, "pred", "错误信息应说明仅支持 pred")
end)

H.test("choice 无选项加载失败", function()
    local content = W.load_content()
    local seg = content.story_segments.segments[1]
    for _, step in ipairs(seg.steps) do
        if step.kind == "choice" then
            step.options = {}
        end
    end
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("segment id 重复加载失败", function()
    local content = W.load_content()
    local seg = content.story_segments.segments[1]
    table.insert(content.story_segments.segments, {
        name = seg.name, steps = { { kind = "dialogue", speaker = "x", text = "y" } },
    })
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("非法 execution behavior 加载失败", function()
    local content = W.load_content()
    content.mud_rooms[1].interactables[1].execution = { maxExecutions = 1, exhaustedBehavior = "vanish" }
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("config.initialMudRoomId 引用不存在房间加载失败（new_session 即抛）", function()
    local content = W.load_content()
    content.game_config.initialMudRoomId = "no_such_room"
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message }, "no_such_room", "指明未知初始房间")
    H.contains({ err.message }, "initialMudRoomId", "指明配置字段")
end)

H.test("config.postStorySandboxMudRoomId 引用不存在房间加载失败", function()
    local content = W.load_content()
    content.game_config.postStorySandboxMudRoomId = "no_such_room"
    H.expect_error_code("content_invalid", W.new_engine, { content = content })
end)

H.test("房间/交互对象 id 含竖线加载失败（交互键格式完整性）", function()
    local content = W.load_content()
    content.mud_rooms[1].id = "bad|room"
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message }, "不允许包含", "指明竖线禁用")
    local content2 = W.load_content()
    content2.mud_rooms[1].interactables[1].id = "bad|inter"
    H.expect_error_code("content_invalid", W.new_engine, { content = content2 })
end)

H.test("not_has_flag 谓词装载成功（M.STORY_PREDS 接线 story_predicates.REGISTRY）", function()
    local content = W.load_content()
    local seg = content.story_segments.segments[2]
    for _, step in ipairs(seg.steps) do
        if step.kind == "branch" then
            step.cases[1].when = { "pred", "not_has_flag", "some_flag" }
        end
    end
    local engine = W.new_engine({ content = content })
    H.truthy(engine ~= nil, "四谓词注册表经 REGISTRY 单一来源，not_has_flag 合法装载")
end)

H.test("execution.cooldownBehavior=disable 装载成功（值集扩充 show/hide/disable）", function()
    local content = W.load_content()
    content.mud_rooms[1].interactables[1].execution = {
        maxExecutions = 1, exhaustedBehavior = "disable", cooldownBehavior = "disable",
        cooldownTimeSlots = 1,
    }
    local warnings = {}
    local engine = rpg.new_session({
        content = content,
        log = { warn = function(msg) warnings[#warnings + 1] = tostring(msg) end },
    })
    H.truthy(engine ~= nil, "disable 属合法行为值且 cooldownBehavior 已白名单")
    for _, msg in ipairs(warnings) do
        H.truthy(msg:find("cooldownBehavior", 1, true) == nil,
            "cooldownBehavior 不应产生未知键告警: " .. msg)
    end
end)

H.test("未知剧情步骤类型文案含 jump（jump 已入支持清单）", function()
    local content = W.load_content()
    local seg = content.story_segments.segments[1]
    table.insert(seg.steps, { kind = "weather", target = "x" })
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message }, "weather", "错误信息应指明类型")
    H.contains({ err.message }, "jump", "支持清单文案已含 jump")
end)

H.test("配置未知键忽略并给出 warning", function()
    local content = W.load_content()
    content.game_config.someFutureKey = 123
    local warnings = {}
    local engine = rpg.new_session({
        content = content,
        log = { warn = function(msg) warnings[#warnings + 1] = msg end },
    })
    H.truthy(engine ~= nil, "未知配置键不阻断加载")
    H.truthy(#warnings >= 1, "应产生 warning")
end)

return H
