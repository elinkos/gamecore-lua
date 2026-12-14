-- tests/test_story_mud_batch.lua -- C 集成批端到端验收：加载器接线后的 jump / not_has_flag /
-- 出口条件 / cooldownBehavior 经 kernel.init 公共 API 全链路生效。
--
-- 契约：lua-rpg/.zcode/interaction-story-contract.md §4（content_loader 补丁规格）、§5-C。
-- 模式同 test_story_cursor.lua:38-50：真实示例内容 + 探针段/探针交互挂初始房间
-- zyty_guihe_entrance，不触碰 examples/ 内容文件；全部经 rpg.new_session（内含
-- content_loader.load）——即 A/B 直驱引擎用例之外的"经加载器"端到端层。
--
-- 语义依据（契约 §1/§2，本轮实读）：
--   - jump：StoryRunner.cs:164-166/:96-101 冒泡换段；被跳出段 MarkCompleted+SetLastStory
--     （StoryService.cs:72-76）→ 源段 completed 事件恰一次、prompt_id/last_story_id 落新段。
--   - not_has_flag 严格（StoryStatePredicates.cs:46-47）：仅 boolean true 的旗标为假。
--   - 出口条件：MudRoomDefinition.cs:43；Go 条件不满足即 Blocked（:763-771）；视图行动
--     先条件后房间存在性（:449-461）。
--   - 冷却可见性独立：CooldownBehavior（InteractionLifecycleService.cs:73），缺省 "show"；
--     is_hide 只认 "hide"，"disable"/"show" 均可见但不可用（blocked_code=cooldown）。

local H = require("tests.helpers")
local rpg = require("kernel.init")
local W = require("tests.world")

------------------------------------------------------------------
-- 探针夹具（真实示例内容 + 探针段/交互/出口，每测试全新副本）
------------------------------------------------------------------

local ENTRANCE_ROOM = "zyty_guihe_entrance"

local function find_room(content, room_id)
    for _, room in ipairs(content.mud_rooms) do
        if room.id == room_id then
            return room
        end
    end
    H.fail("探针房间不存在：" .. room_id)
end

-- 探针段（raw JSON 形状，经 content_loader.load 装配）：
-- 根帧 [对白, branch]；case not_has_flag → jump 目标段；fallback → 留在原地。
local SEG_JUMP_START = {
    name = "batch_jump_start",
    steps = {
        { kind = "dialogue", speaker = "守门人", text = "JUMP_OPEN" },
        { kind = "branch",
          cases = {
              { when = { "pred", "not_has_flag", "batch_jump_flag" },
                steps = { { kind = "jump", target = "batch_jump_target" } } },
          },
          fallback = { { kind = "dialogue", speaker = "守门人", text = "JUMP_STAYED" } } },
    },
}

local SEG_JUMP_TARGET = {
    name = "batch_jump_target",
    steps = { { kind = "dialogue", speaker = "渡口", text = "JUMP_ARRIVED" } },
}

-- 探针段各挂一个专用 flow 交互（command 与 id 同名，execute "<cmd> <id>" 触发）。
local function probe_content(extras)
    extras = extras or {}
    local content = W.load_content()
    local room = find_room(content, ENTRANCE_ROOM)
    for _, seg in ipairs({ SEG_JUMP_START, SEG_JUMP_TARGET }) do
        table.insert(content.story_segments.segments, seg)
        table.insert(room.interactables, {
            id = "probe_" .. seg.name,
            name = "探针" .. seg.name,
            command = "probe_" .. seg.name,
            flow = { type = "story", targetId = seg.name },
        })
    end
    for _, inter in ipairs(extras.interactables or {}) do
        table.insert(room.interactables, inter)
    end
    for _, exit in ipairs(extras.exits or {}) do
        table.insert(room.exits, exit)
    end
    return content
end

local function view_action(view, id)
    for _, action in ipairs(view.actions) do
        if action.id == id then
            return action
        end
    end
    return nil
end

------------------------------------------------------------------
-- jump + not_has_flag：经加载器装载并端到端跳段（契约 §5-C 第 1 项）
------------------------------------------------------------------

H.test("[跳段①] jump+not_has_flag 经加载器装载：整栈换段进目标段，源段标完成且事件恰一次", function()
    local content = probe_content()
    local completed_counts = {}
    local engine = rpg.new_session({ content = content, listeners = {
        function(event, payload)
            if event == "story_state_changed" and payload and payload.segment_completed then
                completed_counts[payload.segment_completed] =
                    (completed_counts[payload.segment_completed] or 0) + 1
            end
        end,
    } })
    local res = engine:ensure_initial_room()
    H.truthy(res.success, "初始化初始房间应成功: " .. tostring(res.message))

    local start = engine:execute("probe_batch_jump_start probe_batch_jump_start")
    H.truthy(start.success and start.story ~= nil and start.story.status == "prompt",
        "探针剧情应启动并挂起: " .. tostring(start.message))
    -- 段首对白先挂起（jump 在 branch 执行时才发生）
    local prompt = engine:get_pending_prompt()
    H.eq("batch_jump_start#1", prompt.prompt_id, "源段首步对白挂起")
    H.eq("JUMP_OPEN", prompt.text, "源段首步文本")
    local opened = engine:story_reply(prompt.prompt_id)
    H.truthy(opened.success, "回应源段首步应成功")

    -- not_has_flag(batch_jump_flag)=真（旗标未置）→ case 命中 → jump 整帧栈替换：
    -- 挂起点已在目标段（对齐 StoryRunner.cs:164-166 冒泡换段）。
    prompt = engine:get_pending_prompt()
    H.eq("batch_jump_target#1", prompt.prompt_id, "跳段后 prompt_id 用新段 id")
    H.eq("JUMP_ARRIVED", prompt.text, "目标段首步文本")
    H.eq("batch_jump_start", engine:get_last_story_id(),
        "被跳出段已 MarkCompleted+SetLastStory（StoryService.cs:72-76）")
    H.truthy(engine:is_segment_completed("batch_jump_start"), "源段标完成")
    H.falsy(engine:is_segment_completed("batch_jump_target"), "目标段尚未完成")

    local reply = engine:story_reply(prompt.prompt_id)
    H.truthy(reply.success, "目标段回应应完成: " .. tostring(reply.message))
    H.eq("story_completed", reply.outcome, "整段（目标段）完成")
    H.eq("batch_jump_target", reply.story.segment_id, "完成回报的目标段 id")
    H.truthy(engine:is_segment_completed("batch_jump_target"), "目标段标完成")
    H.eq("batch_jump_target", engine:get_last_story_id(), "完成后 last_story_id=目标段")
    H.eq(1, completed_counts["batch_jump_start"] or 0, "源段 completed 事件恰一次（jump 时）")
    H.eq(1, completed_counts["batch_jump_target"] or 0, "目标段 completed 事件恰一次（完成时）")
end)

H.test("[跳段②] not_has_flag 为假（旗标已置）：不走 jump 走 fallback，目标段未进入", function()
    local content = probe_content({
        interactables = {
            { id = "batch_flagman", name = "旗手", command = "batchsetflag",
              effects = { { type = "set_story_flag", targetId = "batch_jump_flag" } } },
        },
    })
    local engine = rpg.new_session({ content = content })
    engine:ensure_initial_room()

    local setres = engine:execute("batchsetflag batch_flagman")
    H.truthy(setres.success, "MUD 效果置旗应成功: " .. tostring(setres.message))
    local start = engine:execute("probe_batch_jump_start probe_batch_jump_start")
    H.truthy(start.success and start.story ~= nil, "剧情应启动")
    local prompt = engine:get_pending_prompt()
    H.eq("batch_jump_start#1", prompt.prompt_id, "源段首步对白挂起")
    H.eq("JUMP_OPEN", prompt.text, "源段首步文本")
    local opened = engine:story_reply(prompt.prompt_id)
    H.truthy(opened.success, "回应源段首步应成功")
    prompt = engine:get_pending_prompt()
    -- 根帧 index 在 branch 执行时已自增到 3（branch 位于 index 2），子帧 via=0
    H.eq("batch_jump_start#3.0.1", prompt.prompt_id, "branch fallback 子帧（via=0）")
    H.eq("JUMP_STAYED", prompt.text, "未跳段：停在源段 fallback")
    local reply = engine:story_reply(prompt.prompt_id)
    H.truthy(reply.success, "回应应完成")
    H.eq("story_completed", reply.outcome, "源段正常完成")
    H.truthy(engine:is_segment_completed("batch_jump_start"), "源段完成")
    H.falsy(engine:is_segment_completed("batch_jump_target"), "目标段未进入、未完成")
end)

------------------------------------------------------------------
-- 出口条件：经加载器装载后 go/视图/execute_action 三路拦截（契约 §5-C 第 2 项）
------------------------------------------------------------------

H.test("[出口①] 出口 conditions 经加载器装载：go/视图/execute_action 拦截，旗标置后放行", function()
    local content = probe_content({
        exits = {
            { direction = "batch_gate", targetRoomId = "zyty_guihe_soup_stall",
              conditions = { { type = "has_story_flag", targetId = "batch_gate_flag",
                  message = "大门紧闭，需要火把。" } } },
        },
        interactables = {
            { id = "batch_gate_opener", name = "火把架", command = "batchopengate",
              effects = { { type = "set_story_flag", targetId = "batch_gate_flag" },
                  { type = "text", text = "火把点亮。" } } },
        },
    })
    local warnings = {}
    local engine = rpg.new_session({ content = content,
        log = { warn = function(msg) warnings[#warnings + 1] = tostring(msg) end } })
    for _, msg in ipairs(warnings) do
        H.truthy(msg:find("conditions", 1, true) == nil,
            "出口 conditions 属白名单字段，不应产生未知键告警: " .. msg)
    end
    engine:ensure_initial_room()

    -- go：条件不满足即 Blocked（对齐 MudCommandService.cs:763-771）
    local go = engine:execute("go batch_gate")
    H.falsy(go.success, "条件不满足时 go 应被拦截")
    H.eq("blocked", go.outcome, "outcome=blocked")
    H.eq("condition_not_met", go.code, "拦截码 condition_not_met")
    H.contains({ go.message }, "大门紧闭，需要火把。", "自定义条件文案生效")

    -- 视图：出口行动先条件后房间存在性（:449-461）；本例目标房间存在，纯条件拦截
    local action = view_action(engine:get_room_view(), "go:batch_gate")
    H.truthy(action ~= nil, "视图应含受条件拦截的出口行动")
    H.falsy(action.is_available, "视图行动标记不可用")
    H.eq("condition_not_met", action.blocked_code, "视图拦截码")
    H.contains({ action.blocked_reason }, "大门紧闭", "视图拦截原因（自定义文案）")
    H.contains(action.preview_lines, "不可用：", "预览行含不可用前缀")

    -- execute_action：与视图同一判定
    local via_action = engine:execute_action("go:batch_gate")
    H.falsy(via_action.success, "execute_action 同样拦截")
    H.eq("condition_not_met", via_action.code, "execute_action 拦截码")

    -- MUD 效果置旗（宽松旗标为真）→ 出口放行
    local setres = engine:execute("batchopengate batch_gate_opener")
    H.truthy(setres.success, "置旗交互应成功: " .. tostring(setres.message))
    local pass = engine:execute("go batch_gate")
    H.truthy(pass.success, "旗标置后出口放行: " .. tostring(pass.message))
    H.eq("zyty_guihe_soup_stall", engine:get_current_room_id(), "已进入目标房间")
end)

------------------------------------------------------------------
-- cooldownBehavior：经加载器装载生效（契约 §5-C 第 3 项）
------------------------------------------------------------------

H.test("[冷却①] cooldownBehavior 装载生效：hide 冷却期隐藏，缺省/disable 可见不可用，截止恢复", function()
    local content = probe_content({
        interactables = {
            { id = "batch_cd_hide", name = "隐钟", command = "batchhide",
              effects = { { type = "text", text = "嗡。" } },
              execution = { cooldownTimeSlots = 2, cooldownBehavior = "hide" } },
            { id = "batch_cd_show", name = "鸣钟", command = "batchshow",
              effects = { { type = "text", text = "锵。" } },
              execution = { cooldownTimeSlots = 2 } }, -- 缺省 → show
            { id = "batch_cd_disable", name = "哑钟", command = "batchdisable",
              effects = { { type = "text", text = "咚。" } },
              execution = { cooldownTimeSlots = 2, cooldownBehavior = "disable" } },
            { id = "batch_wait", name = "更漏", command = "batchwait",
              effects = { { type = "advance_time", timeSlots = 2 } },
              execution = { maxExecutions = 0 } },
        },
    })
    local warnings = {}
    local engine = rpg.new_session({ content = content,
        log = { warn = function(msg) warnings[#warnings + 1] = tostring(msg) end } })
    for _, msg in ipairs(warnings) do
        H.truthy(msg:find("cooldownBehavior", 1, true) == nil,
            "cooldownBehavior 属白名单字段，不应产生未知键告警: " .. msg)
    end
    engine:ensure_initial_room()

    for _, pair in ipairs({ { "batchhide", "batch_cd_hide" }, { "batchshow", "batch_cd_show" },
                            { "batchdisable", "batch_cd_disable" } }) do
        local r = engine:execute(pair[1] .. " " .. pair[2])
        H.truthy(r.success, "首次执行" .. pair[2] .. "应成功: " .. tostring(r.message))
    end

    -- 冷却期（2×2 矩阵的加载器侧切片：耗尽期矩阵归 test_mud_exit_cooldown.lua）
    local view = engine:get_room_view()
    H.falsy(view_action(view, "interact:batchhide:batch_cd_hide") ~= nil,
        "cooldownBehavior=hide 冷却期从视图隐藏（InteractionLifecycleService.cs:73）")
    local shown = view_action(view, "interact:batchshow:batch_cd_show")
    H.truthy(shown ~= nil, "缺省 cooldownBehavior(show) 冷却期可见")
    H.falsy(shown.is_available, "缺省行为冷却期不可用")
    H.eq("cooldown", shown.blocked_code, "缺省行为拦截码 cooldown")
    local disabled = view_action(view, "interact:batchdisable:batch_cd_disable")
    H.truthy(disabled ~= nil, "cooldownBehavior=disable 可见（is_hide 只认 hide）")
    H.falsy(disabled.is_available, "disable 可见但不可用")
    H.eq("cooldown", disabled.blocked_code, "disable 拦截码 cooldown")

    local look = engine:execute("look")
    H.not_contains(look.lines, "隐钟", "look 不列 hide 的冷却对象")
    H.contains(look.lines, "鸣钟", "look 列出缺省行为对象")
    H.contains(look.lines, "哑钟", "look 列出 disable 行为对象")

    local hidden_action = engine:execute_action("interact:batchhide:batch_cd_hide")
    H.falsy(hidden_action.success, "隐藏行动按 id 执行仍被拒")
    H.eq("action_not_available", hidden_action.code, "不在视图 → action_not_available（非 cooldown）")

    -- 推进 2 时辰恰达冷却截止 ⇒ 三者恢复可见可用
    local wait_res = engine:execute("batchwait batch_wait")
    H.truthy(wait_res.success, "推进时间应成功: " .. tostring(wait_res.message))
    local after = engine:get_room_view()
    for _, id in ipairs({ "interact:batchhide:batch_cd_hide", "interact:batchshow:batch_cd_show",
                          "interact:batchdisable:batch_cd_disable" }) do
        local a = view_action(after, id)
        H.truthy(a ~= nil, "截止后行动恢复可见: " .. id)
        H.truthy(a.is_available, "截止后恢复可用: " .. id)
    end
end)

------------------------------------------------------------------
-- 加载负例：content_invalid 且消息含路径（契约 §5-C 第 4 项）
------------------------------------------------------------------

H.test("[负例①] jump 空目标：content_invalid 且消息含加载期 steps 路径", function()
    local content = W.load_content()
    local segs = content.story_segments.segments
    table.insert(segs, { name = "batch_bad_empty",
        steps = { { kind = "jump", target = "" } } })
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message },
        string.format("story_segments.segments[%d].steps[1].target", #segs),
        "错误含加载期路径（段下标=追加位置）")
    H.contains({ err.message }, "必须是非空字符串", "空 target 被显式拒绝")
end)

H.test("[负例②] jump 目标段缺失：content_invalid 且消息含段 id 与 target 路径", function()
    local content = W.load_content()
    table.insert(content.story_segments.segments, {
        name = "batch_jump_missing",
        steps = {
            { kind = "dialogue", speaker = "x", text = "y" },
            { kind = "jump", target = "batch_no_such_seg" },
        },
    })
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message }, "story_segments[batch_jump_missing].steps[2].target",
        "第二遍引用校验路径（按段 id）")
    H.contains({ err.message }, "jump 目标段「batch_no_such_seg」不存在。", "指明缺失目标段")
end)

H.test("[负例③] cooldownBehavior 非法值：content_invalid 且消息含 execution 路径", function()
    local content = W.load_content()
    local room = find_room(content, ENTRANCE_ROOM)
    table.insert(room.interactables, {
        id = "batch_bad_behavior", name = "坏行为", command = "batchbad",
        effects = { { type = "text", text = "x" } },
        execution = { maxExecutions = 1, cooldownBehavior = "blink" },
    })
    local room_index
    for i, r in ipairs(content.mud_rooms) do
        if r.id == ENTRANCE_ROOM then
            room_index = i
        end
    end
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message }, string.format("mud_rooms[%d].interactables[%d].execution.cooldownBehavior",
        room_index, #room.interactables), "错误含字段路径")
    H.contains({ err.message }, "必须是 show / hide / disable。", "指明合法值集")
end)

return H
