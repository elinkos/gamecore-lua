-- tests/test_interaction_story_integration.lua -- 交互/剧情批集成端到端验收（集成批新增）。
--
-- 契约：lua-rpg/.zcode/interaction-story-contract.md §1-§5；集成验收范围（编排任务书）：
--   ① 严格剧情旗标与 MUD 宽松语义各有独立入口；② jump 缺目标；③ 循环/跨段预算；
--   ④ 合法长流程；⑤ 挂起恢复；⑥ 出口 blocked 视图与 execute 一致；
--   ⑦ disable/cooldownBehavior 缺省、隐藏/不可用；⑧ 旧内容兼容；⑨ 存档连续性。
--
-- 与前批专测的分工（避免重复钉同一层）：
--   - A（test_story_flags_jump.lua）：引擎层手搭规范化 content——严格谓词单元、jump/预算
--     的全部引擎语义（含 ctx.step_budget 小值路径——init.lua 按契约冻结不接线，公共 API
--     层只能用默认 100000，故小值预算覆盖保留在 A）。
--   - B（test_mud_exit_cooldown.lua）：mud_engine 层手搭内容——出口条件/2×2 行为矩阵单元。
--   - C（test_story_mud_batch.lua）：经加载器的 jump/not_has_flag/出口/cooldownBehavior 首批
--     端到端切片 + 加载负例（根级 steps 的 jump 缺目标）。
--   - 本文件：全部经 kernel.init 公共 API（new_session/restore/execute/execute_action/save）
--     的集成验收，内容经真实加载器装配（探针段挂在示例内容初始房间，模式同
--     test_story_cursor.lua:38-50），补齐 C 未覆盖的端到端语义（见各测试头注）。
--
-- 已知设计差异（如实记录，详见 INTERACTION-STORY-HANDOFF.md）：
--   - 加载器对 jump 目标做 fail-fast 存在性校验（比 C# 世界载入 ValidateJumpTargets=false
--     更严，契约 §2.2 授权），因此公共 API 层 jump 缺目标表现为 content_invalid；
--     运行期缺段防御（invalid_argument）不可经公共 API 触达，覆盖保留在 A jump⑫。
--   - 同理，出口 targetRoomId 缺失在加载期即 content_invalid：room_not_found 出口行动与
--     "先条件后房间存在性"顺序不可经加载器内容触达，覆盖保留在 B 手搭内容测试
--     （test_mud_exit_cooldown.lua）。另：go 命令路径 outcome="failed"（enter_room）、
--     execute_action 路径 outcome="blocked"，一致性按 code 与房间未移动断言，不钉 outcome。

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

-- 探针段挂到初始房间（每个段自动配一个专用 flow 交互：command 与 id 同为 probe_<name>）。
local function probe_content(extras)
    extras = extras or {}
    local content = W.load_content()
    local room = find_room(content, ENTRANCE_ROOM)
    for _, seg in ipairs(extras.segments or {}) do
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

local function journal_texts(engine)
    local out = {}
    for _, entry in ipairs(engine:get_journal()) do
        out[#out + 1] = entry.text
    end
    return out
end

------------------------------------------------------------------
-- ① 严格剧情旗标 ↔ MUD 宽松语义：同一 number 变量、两条独立入口（经公共 API）
------------------------------------------------------------------

H.test("[集成①] 同一 number 旗标：剧情 branch 严格（has_flag 假→not_has_flag 跳段）↔ MUD 出口宽松放行", function()
    -- 探针段：case1 has_flag（严格——number 必假）、case2 not_has_flag→jump、fallback 留守；
    -- 探针出口：has_story_flag 同一旗标（宽松——number 视为真）。
    local content = probe_content({
        segments = {
            { name = "ise_strict_seg",
              steps = {
                  { kind = "dialogue", speaker = "守门人", text = "ISE_STRICT_OPEN" },
                  { kind = "branch",
                    cases = {
                        { when = { "pred", "has_flag", "ise_num_flag" },
                          steps = { { kind = "dialogue", speaker = "守门人", text = "ISE_HAS_CASE" } } },
                        { when = { "pred", "not_has_flag", "ise_num_flag" },
                          steps = { { kind = "jump", target = "ise_strict_target" } } },
                    },
                    fallback = { { kind = "dialogue", speaker = "守门人", text = "ISE_STRICT_FALLBACK" } } },
                  { kind = "dialogue", speaker = "守门人", text = "ISE_NEVER_AFTER" },
              } },
            { name = "ise_strict_target",
              steps = { { kind = "dialogue", speaker = "渡口", text = "ISE_STRICT_TARGET" } } },
        },
        exits = {
            { direction = "ise_gate", targetRoomId = "zyty_guihe_soup_stall",
              conditions = { { type = "has_story_flag", targetId = "ise_num_flag",
                  message = "闸门未开。" } } },
        },
    })
    -- 变量非布尔值的唯一公共入口：空闲存档 + 篡改变量 + restore
    -- （save_service.lua:102-112 接受 number/string 变量；内核内 set_flag 只产 boolean true，
    --   number/string 只能来自宿主侧存档，故本对照必须走存档恢复链路）。
    local base = W.new_engine({ content = content })
    base:ensure_initial_room()
    -- 对照：旗标缺失时 MUD 出口拦截（宽松语义对缺失同样为假）
    local gate0 = view_action(base:get_room_view(), "go:ise_gate")
    H.truthy(gate0 ~= nil, "对照视图含探针出口")
    H.falsy(gate0.is_available, "旗标缺失：MUD 出口拦截")
    H.eq("condition_not_met", gate0.blocked_code, "对照拦截码")

    local record = base:save()
    record.story.variables["ise_num_flag"] = 5
    local engine = rpg.restore(record, { content = content })

    -- 剧情入口（严格语义，story_predicates.has_flag 仅 boolean true 为真）：
    local start = engine:execute("probe_ise_strict_seg probe_ise_strict_seg")
    H.truthy(start.success and start.story ~= nil and start.story.status == "prompt",
        "探针剧情应启动并挂起: " .. tostring(start.message))
    local prompt = engine:get_pending_prompt()
    H.eq("ise_strict_seg#1", prompt.prompt_id, "源段首步对白挂起")
    local opened = engine:story_reply(prompt.prompt_id)
    H.truthy(opened.success, "回应源段首步应成功")
    prompt = engine:get_pending_prompt()
    H.eq("ise_strict_target#1", prompt.prompt_id, "not_has_flag 命中 → jump 整栈换段")
    H.eq("ISE_STRICT_TARGET", prompt.text,
        "严格语义证据：has_flag 对 number 为假（若宽松则命中 ISE_HAS_CASE，not_has_flag 反为假走 fallback）")
    local reply = engine:story_reply(prompt.prompt_id)
    H.truthy(reply.success and reply.outcome == "story_completed", "目标段回应应完成: "
        .. tostring(reply.message))
    H.truthy(engine:is_segment_completed("ise_strict_seg"), "源段标完成")
    H.truthy(engine:is_segment_completed("ise_strict_target"), "目标段标完成")

    -- MUD 入口（宽松语义，state.has_flag 非布尔视为真）：同一 number 旗标放行同一出口。
    local gate = view_action(engine:get_room_view(), "go:ise_gate")
    H.truthy(gate ~= nil and gate.is_available,
        "MUD 宽松证据：number 旗标对 has_story_flag 为真（若严格则出口仍被拦截）")
    local go = engine:execute("go ise_gate")
    H.truthy(go.success, "旗标置后出口放行: " .. tostring(go.message))
    H.eq("zyty_guihe_soup_stall", engine:get_current_room_id(), "已进入目标房间")
end)

------------------------------------------------------------------
-- ② jump 缺目标：经加载器在嵌套位置（choice options / branch cases / fallback）拦截
------------------------------------------------------------------

H.test("[集成②] jump 缺目标经加载器嵌套路径拦截：content_invalid 且消息含各嵌套 target 路径", function()
    -- C 的 test_story_mud_batch.lua [负例②] 只钉根级 steps；此处钉嵌套递归校验
    -- （content_loader.check_jump_targets 递归 options[].steps / cases[].steps / fallback）。
    local content = W.load_content()
    table.insert(content.story_segments.segments, {
        name = "ise_nested_bad",
        steps = {
            { kind = "dialogue", speaker = "x", text = "y" },
            { kind = "choice", prompt = { speaker = "x", text = "z" },
              options = { { text = "跳", steps = { { kind = "jump", target = "ise_no_such_a" } } } } },
            { kind = "branch",
              cases = { { when = { "pred", "has_flag", "ise_f" },
                          steps = { { kind = "jump", target = "ise_no_such_b" } } } },
              fallback = { { kind = "jump", target = "ise_no_such_c" } } },
        },
    })
    local err = H.expect_error_code("content_invalid", W.new_engine, { content = content })
    H.contains({ err.message },
        "story_segments[ise_nested_bad].steps[2].options[1].steps[1].target",
        "choice 选项内嵌 jump 的校验路径")
    H.contains({ err.message }, "jump 目标段「ise_no_such_a」不存在。", "指明缺失目标段 a")
    H.contains({ err.message },
        "story_segments[ise_nested_bad].steps[3].cases[1].steps[1].target",
        "branch case 内嵌 jump 的校验路径")
    H.contains({ err.message }, "jump 目标段「ise_no_such_b」不存在。", "指明缺失目标段 b")
    H.contains({ err.message },
        "story_segments[ise_nested_bad].steps[3].fallback.steps[1].target",
        "branch fallback 内嵌 jump 的校验路径")
    H.contains({ err.message }, "jump 目标段「ise_no_such_c」不存在。", "指明缺失目标段 c")
end)

------------------------------------------------------------------
-- ③ 循环预算：A→B→A 经公共 API 被默认预算截断（计数为 runtime 级跨段累计）
------------------------------------------------------------------

H.test("[集成③] A→B→A jump 循环经公共 API 被默认预算截断：错误冒泡出 execute，两段已标完成且仍忙", function()
    local content = probe_content({
        segments = {
            { name = "ise_loop_a", steps = { { kind = "jump", target = "ise_loop_b" } } },
            { name = "ise_loop_b", steps = { { kind = "jump", target = "ise_loop_a" } } },
        },
    })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()

    -- 截断本身即跨段语义证据：若预算按段重置，单段仅 1 步、循环永不终止；
    -- 只有 runtime 级计数才会累计到 100000 上限并在第 100001 步执行前中断
    -- （对齐 StoryRunner.cs:18/:278-287；engine_ctx.step_budget 小值路径归 A jump⑰⑱）。
    local err = H.expect_error_code("story_budget_exceeded", engine.execute, engine,
        "probe_ise_loop_a probe_ise_loop_a")
    H.contains({ err.message }, "预算", "超限消息含预算信息")
    H.truthy(engine:is_busy(), "截断后运行时保留（仍忙，可诊断）")
    H.truthy(engine:is_segment_completed("ise_loop_a"), "循环中被跳出的段 a 已标完成")
    H.truthy(engine:is_segment_completed("ise_loop_b"), "循环中被跳出的段 b 已标完成")
    H.eq("zyty_guihe_entrance", engine:get_current_room_id(), "房间未被移动（错误冒泡不吞会话）")
end)

------------------------------------------------------------------
-- ④ 合法长流程：A→B→C→D 多段链经公共 API 走完（预算内跨段合法通过）
------------------------------------------------------------------

H.test("[集成④] 合法长流程 A→B→C→D：三连 jump 各段挂起推进，全段恰一次完成、命令副作用保留", function()
    local content = probe_content({
        segments = {
            { name = "ise_chain_a",
              steps = { { kind = "dialogue", speaker = "旁白", text = "CHA_1" },
                        { kind = "jump", target = "ise_chain_b" } } },
            { name = "ise_chain_b",
              steps = { { kind = "dialogue", speaker = "旁白", text = "CHB_1" },
                        { kind = "command", name = "set_flag", args = { "ise_chain_flag" } },
                        { kind = "jump", target = "ise_chain_c" } } },
            { name = "ise_chain_c",
              steps = { { kind = "dialogue", speaker = "旁白", text = "CHC_1" },
                        { kind = "jump", target = "ise_chain_d" } } },
            { name = "ise_chain_d",
              steps = { { kind = "dialogue", speaker = "旁白", text = "CHD_1" },
                        { kind = "command", name = "log", args = { "ise_chain_done" } } } },
        },
    })
    local counts = {}
    local engine = W.new_engine({ content = content, listeners = {
        function(event, payload)
            if event == "story_state_changed" and payload and payload.segment_completed then
                counts[payload.segment_completed] = (counts[payload.segment_completed] or 0) + 1
            end
        end,
    } })
    engine:ensure_initial_room()

    local res = engine:execute("probe_ise_chain_a probe_ise_chain_a")
    H.truthy(res.success and res.story ~= nil and res.story.status == "prompt", "剧情应启动挂起")
    local p = engine:get_pending_prompt()
    H.eq("ise_chain_a#1", p.prompt_id, "A 段首提示")
    engine:story_reply(p.prompt_id)
    p = engine:get_pending_prompt()
    H.eq("ise_chain_b#1", p.prompt_id, "A→B jump 后挂起于 B 段")
    H.eq("CHB_1", p.text, "B 段文本")
    engine:story_reply(p.prompt_id)
    p = engine:get_pending_prompt()
    H.eq("ise_chain_c#1", p.prompt_id, "B→C jump 后挂起于 C 段")
    engine:story_reply(p.prompt_id)
    p = engine:get_pending_prompt()
    H.eq("ise_chain_d#1", p.prompt_id, "C→D jump 后挂起于 D 段")
    local fin = engine:story_reply(p.prompt_id)
    H.truthy(fin.success and fin.outcome == "story_completed", "D 段收尾应完成: "
        .. tostring(fin.message))
    H.eq("ise_chain_d", fin.story.segment_id, "完成回报=末段")

    H.falsy(engine:is_busy(), "完成后不忙")
    for _, seg_id in ipairs({ "ise_chain_a", "ise_chain_b", "ise_chain_c", "ise_chain_d" }) do
        H.truthy(engine:is_segment_completed(seg_id), "段完成：" .. seg_id)
        H.eq(1, counts[seg_id] or 0, seg_id .. " completed 事件恰一次")
    end
    H.eq("ise_chain_d", engine:get_last_story_id(), "last_story_id=末段")
    H.truthy(engine:get_flags().ise_chain_flag == true, "中段 set_flag 命令副作用保留")
    H.contains(journal_texts(engine), "ise_chain_done", "末段 log 命令副作用保留")
end)

------------------------------------------------------------------
-- ⑤ 挂起恢复：jump 落入目标段后 allow_busy 存档 → restore → 原 prompt_id 回应至完成
------------------------------------------------------------------

H.test("[集成⑤] jump 后挂起于目标段：公共 API 存读往返 pending 一致，源段完成态随档，回应至完成", function()
    local content = probe_content({
        segments = {
            { name = "ise_sr_a",
              steps = { { kind = "dialogue", speaker = "旁白", text = "SRA_1" },
                        { kind = "jump", target = "ise_sr_b" } } },
            { name = "ise_sr_b",
              steps = { { kind = "dialogue", speaker = "旁白", text = "SRB_1" },
                        { kind = "dialogue", speaker = "旁白", text = "SRB_2" },
                        { kind = "command", name = "set_flag", args = { "ise_sr_flag" } } } },
        },
    })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    engine:execute("probe_ise_sr_a probe_ise_sr_a")
    engine:story_reply(engine:get_pending_prompt().prompt_id)  -- → jump → ise_sr_b#1 挂起

    local record = engine:save({ allow_busy = true })
    H.eq("ise_sr_b", record.story_runtime.segment_id, "存档 segment_id=目标段（整栈替换后）")
    H.eq("ise_sr_b#1", record.story_runtime.pending.prompt_id, "存档 pending=目标段提示")
    H.eq(1, #record.story_runtime.cursor, "游标为单根帧（无子帧残留）")

    local restored = rpg.restore(record, { content = content })
    H.truthy(restored:is_busy(), "恢复后仍忙")
    H.truthy(restored:is_segment_completed("ise_sr_a"), "源段完成态随档恢复")
    local rp = restored:get_pending_prompt()
    H.eq("ise_sr_b#1", rp.prompt_id, "恢复后原 prompt_id 一致")
    H.eq("SRB_1", rp.text, "恢复后挂起文本一致")

    local r1 = restored:story_reply(rp.prompt_id)
    H.truthy(r1.success and r1.outcome == "story_advanced", "原 prompt_id 回应成功: "
        .. tostring(r1.message))
    H.eq("ise_sr_b#2", r1.story.prompt.prompt_id, "推进到目标段第二步")
    local fin = restored:story_reply(restored:get_pending_prompt().prompt_id)
    H.truthy(fin.success and fin.outcome == "story_completed", "回应至完成: "
        .. tostring(fin.message))
    H.truthy(restored:is_segment_completed("ise_sr_b"), "目标段标完成")
    H.eq("ise_sr_b", restored:get_last_story_id(), "last_story_id=目标段")
    H.truthy(restored:get_flags().ise_sr_flag == true, "目标段尾部命令已执行")
    H.truthy(restored:save() ~= nil, "完成后空闲存档无需 allow_busy")
end)

------------------------------------------------------------------
-- ⑥ 出口 blocked：视图行动 ↔ go 命令 ↔ execute_action 三路一致
------------------------------------------------------------------

H.test("[集成⑥] 出口一致性：视图 condition_not_met 码 = execute_action 码 = go 码，置旗后三路放行", function()
    -- 注：出口 targetRoomId 缺失在加载期即 content_invalid（resolve_references fail-fast），
    -- 故 room_not_found 出口行动不可经加载器内容触达；其与"先条件后房间存在性"顺序的
    -- 覆盖保留在 B 侧手搭内容测试（test_mud_exit_cooldown.lua，MudCommandService.cs:449-461）。
    local content = probe_content({
        exits = {
            { direction = "ise_gate", targetRoomId = "zyty_guihe_soup_stall",
              conditions = { { type = "has_story_flag", targetId = "ise_gate_flag",
                  message = "闸门未开。" } } },
        },
        interactables = {
            { id = "ise_gate_opener", name = "闸门绞盘", command = "iseopen",
              effects = { { type = "set_story_flag", targetId = "ise_gate_flag" },
                  { type = "text", text = "绞盘转动。" } } },
        },
    })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()

    -- 视图判定（出口条件，MudRoomDefinition.cs:43）
    local gate = view_action(engine:get_room_view(), "go:ise_gate")
    H.truthy(gate ~= nil, "视图含条件出口行动")
    H.falsy(gate.is_available, "条件出口不可用")
    H.eq("condition_not_met", gate.blocked_code, "条件出口视图码")
    H.eq("闸门未开。", gate.blocked_reason, "条件出口视图原因（自定义文案）")
    H.contains(gate.preview_lines, "不可用：闸门未开。", "预览行含不可用前缀")
    local east = view_action(engine:get_room_view(), "go:east")
    H.truthy(east.is_available and east.blocked_code == nil, "既有无条件出口照常可用（回归基线）")

    -- 一致性扫描：视图每个不可用出口行动，execute_action 必以同一 code 拒绝且不移动
    local before_room = engine:get_current_room_id()
    for _, action in ipairs(engine:get_room_view().actions) do
        if action.kind == "travel" and not action.is_available then
            local via = engine:execute_action(action.id)
            H.falsy(via.success, "execute_action 拒绝不可用出口: " .. action.id)
            H.eq("blocked", via.outcome, "execute_action 失败类型: " .. action.id)
            H.eq(action.blocked_code, via.code, "视图码与 execute_action 码一致: " .. action.id)
        end
    end
    H.eq(before_room, engine:get_current_room_id(), "扫描拒绝均未移动房间")

    -- go 命令路径：同一判定与同一文案（视图与命令同出自 mud_conditions.evaluate_all，
    -- 对齐 MudCommandService.cs:763-771 Go 条件不满足即 Blocked）
    local go_gate = engine:execute("go ise_gate")
    H.falsy(go_gate.success, "go 条件出口被拦截")
    H.eq("blocked", go_gate.outcome, "go 失败类型 blocked")
    H.eq(gate.blocked_code, go_gate.code, "go 失败码与视图码一致")
    H.eq(gate.blocked_reason, go_gate.message, "go 文案与视图 blocked_reason 一致")
    H.eq(before_room, engine:get_current_room_id(), "拦截后房间未变")

    -- 置旗后：视图放行 ↔ execute_action 放行（可用路径同一判定）
    local open = engine:execute("iseopen ise_gate_opener")
    H.truthy(open.success, "置旗交互应成功: " .. tostring(open.message))
    local gate2 = view_action(engine:get_room_view(), "go:ise_gate")
    H.truthy(gate2.is_available and gate2.blocked_code == nil, "置旗后视图放行")
    local via = engine:execute_action("go:ise_gate")
    H.truthy(via.success, "execute_action 放行与视图一致: " .. tostring(via.message))
    H.eq("zyty_guihe_soup_stall", engine:get_current_room_id(), "已进入目标房间")
end)

------------------------------------------------------------------
-- ⑦ cooldownBehavior 缺省/disable/hide 端到端：可见性、execute_action 拒绝码、截止恢复
------------------------------------------------------------------

H.test("[集成⑦] cooldownBehavior 三值端到端：缺省与 disable 可见不可用（cooldown 码），hide 隐藏，截止恢复", function()
    local content = probe_content({
        interactables = {
            { id = "ise_cd_default", name = "更鼓", command = "iseding",
              effects = { { type = "text", text = "咚。" } },
              execution = { cooldownTimeSlots = 3 } },                       -- 缺省 → show
            { id = "ise_cd_disable", name = "哑钟", command = "isegong",
              effects = { { type = "text", text = "闷响。" } },
              execution = { cooldownTimeSlots = 3, cooldownBehavior = "disable" } },
            { id = "ise_cd_hide", name = "隐磬", command = "isemute",
              effects = { { type = "text", text = "无声。" } },
              execution = { cooldownTimeSlots = 3, cooldownBehavior = "hide" } },
            { id = "ise_wait", name = "沙漏", command = "isewait",
              effects = { { type = "advance_time", timeSlots = 3 } },
              execution = { maxExecutions = 0 } },
        },
    })
    local warnings = {}
    local engine = rpg.new_session({ content = content,
        log = { warn = function(msg) warnings[#warnings + 1] = tostring(msg) end } })
    for _, msg in ipairs(warnings) do
        H.truthy(msg:find("cooldownBehavior", 1, true) == nil,
            "cooldownBehavior 属白名单键，不应产生未知键告警: " .. msg)
    end
    engine:ensure_initial_room()

    for _, pair in ipairs({ { "iseding", "ise_cd_default" }, { "isegong", "ise_cd_disable" },
                            { "isemute", "ise_cd_hide" } }) do
        local r = engine:execute(pair[1] .. " " .. pair[2])
        H.truthy(r.success, "首次执行" .. pair[2] .. "应成功: " .. tostring(r.message))
    end

    -- 冷却期：缺省 show 与 disable 均可见但不可用（InteractionLifecycleService.cs:73；
    -- is_hide 只认 "hide"），hide 从视图与 look 隐藏
    local view = engine:get_room_view()
    local def = view_action(view, "interact:iseding:ise_cd_default")
    H.truthy(def ~= nil, "缺省行为冷却期可见")
    H.falsy(def.is_available, "缺省行为冷却期不可用")
    H.eq("cooldown", def.blocked_code, "缺省行为拦截码")
    local dis = view_action(view, "interact:isegong:ise_cd_disable")
    H.truthy(dis ~= nil, "disable 冷却期可见")
    H.falsy(dis.is_available, "disable 冷却期不可用")
    H.eq("cooldown", dis.blocked_code, "disable 拦截码")
    H.falsy(view_action(view, "interact:isemute:ise_cd_hide") ~= nil,
        "hide 冷却期从视图隐藏")
    local look = engine:execute("look")
    H.contains(look.lines, "更鼓", "look 列出缺省行为对象")
    H.contains(look.lines, "哑钟", "look 列出 disable 对象")
    H.not_contains(look.lines, "隐磬", "look 不列 hide 对象")

    -- execute_action 与原始命令路径的拒绝码与视图一致
    local via_def = engine:execute_action("interact:iseding:ise_cd_default")
    H.falsy(via_def.success, "execute_action 拒绝冷却中的缺省行为对象")
    H.eq("cooldown", via_def.code, "缺省行为 execute_action 拒绝码")
    local via_dis = engine:execute_action("interact:isegong:ise_cd_disable")
    H.falsy(via_dis.success, "execute_action 拒绝冷却中的 disable 对象（可见但不可用）")
    H.eq("cooldown", via_dis.code, "disable execute_action 拒绝码（非 action_not_available）")
    local raw_hide = engine:execute("isemute ise_cd_hide")
    H.falsy(raw_hide.success, "hide 对象原始命令仍拒（候选匹配不过滤可见性）")
    H.eq("cooldown", raw_hide.code, "hide 对象原始命令拒绝码")

    -- 推进 3 时辰恰达截止：三值全部恢复可见可用
    local wait = engine:execute("isewait ise_wait")
    H.truthy(wait.success, "推进时间应成功: " .. tostring(wait.message))
    local after = engine:get_room_view()
    for _, id in ipairs({ "interact:iseding:ise_cd_default", "interact:isegong:ise_cd_disable",
                          "interact:isemute:ise_cd_hide" }) do
        local a = view_action(after, id)
        H.truthy(a ~= nil, "截止后恢复可见: " .. id)
        H.truthy(a.is_available, "截止后恢复可用: " .. id)
    end
    local again = engine:execute("isemute ise_cd_hide")
    H.truthy(again.success, "hide 对象截止后恢复执行: " .. tostring(again.message))
end)

------------------------------------------------------------------
-- ⑧ 旧内容兼容：无任何新键的既有示例内容零告警、行为不变
------------------------------------------------------------------

H.test("[集成⑧] 旧内容兼容：示例内容（无 conditions/cooldownBehavior/not_has_flag）零告警，出口/耗尽/剧情全链路不变", function()
    local warnings = {}
    local engine = rpg.new_session({ content = W.load_content(),
        log = { warn = function(msg) warnings[#warnings + 1] = tostring(msg) end } })
    H.truthy(engine ~= nil, "旧内容照常装载")
    H.eq(0, #warnings, "本批新增键不得向旧内容引入任何未知键告警")
    engine:ensure_initial_room()

    -- 出口：旧内容无出口条件 → 全部照常可用
    for _, action in ipairs(engine:get_room_view().actions) do
        if action.kind == "travel" then
            H.truthy(action.is_available, "旧出口照常可用: " .. action.id)
            H.eq(nil, action.blocked_code, "旧出口无拦截码: " .. action.id)
        end
    end

    -- 耗尽期缺省行为不变（本批只改冷却分支）：observe_ferry maxExecutions=1，
    -- 用尽后可见（缺省 show）但不可用（exhausted 码）
    local observe = engine:execute("observe observe_ferry")
    H.truthy(observe.success, "旧交互首次执行应成功: " .. tostring(observe.message))
    local ferry = view_action(engine:get_room_view(), "interact:observe:observe_ferry")
    H.truthy(ferry ~= nil, "耗尽后缺省 show 仍可见")
    H.falsy(ferry.is_available, "耗尽后不可用")
    H.eq("exhausted", ferry.blocked_code, "耗尽拦截码不变")

    -- 剧情全链路不变（既有 has_flag branch 语义经严格谓词仍布尔真值命中）
    local res = engine:execute("go east")
    H.truthy(res.success, "移动应成功: " .. tostring(res.message))
    res = engine:execute("drink drink_soup")
    H.truthy(res.success, "喝汤应成功: " .. tostring(res.message))
    res = engine:execute("ask ask_soup_girl")
    H.truthy(res.success and res.story ~= nil and res.story.status == "prompt",
        "进入剧情提示: " .. tostring(res.message))
    local fin = W.finish_story(engine)
    H.truthy(fin.success and fin.outcome == "story_completed", "既有剧情走完: "
        .. tostring(fin.message))
    H.truthy(engine:is_segment_completed("zyty_guihe_ask_aflu"), "既有剧情段标完成")
    H.eq("zyty_guihe_ask_aflu", engine:get_last_story_id(), "last_story_id 写入不变")
end)

------------------------------------------------------------------
-- ⑨ 存档连续性：MUD 冷却/旗标 + 剧情挂起（jump 目标段）同档往返，读档后连续到期
------------------------------------------------------------------

H.test("[集成⑨] 存档连续性：冷却截止绝对时辰与旗标随档、jump 后挂起读档续完、冷却按绝对时辰到期", function()
    local content = probe_content({
        segments = {
            { name = "ise_cont_a",
              steps = { { kind = "dialogue", speaker = "旁白", text = "CA_1" },
                        { kind = "jump", target = "ise_cont_b" } } },
            { name = "ise_cont_b",
              steps = { { kind = "dialogue", speaker = "旁白", text = "CB_1" },
                        { kind = "dialogue", speaker = "旁白", text = "CB_2" },
                        { kind = "command", name = "set_flag", args = { "ise_cont_flag" } } } },
        },
        exits = {
            { direction = "ise_gate", targetRoomId = "zyty_guihe_soup_stall",
              conditions = { { type = "has_story_flag", targetId = "ise_gate_flag",
                  message = "闸门未开。" } } },
        },
        interactables = {
            { id = "ise_cd", name = "铜铃", command = "iseding",
              effects = { { type = "text", text = "铃。" } },
              execution = { cooldownTimeSlots = 2 } },
            { id = "ise_opener", name = "绞盘", command = "iseopen",
              effects = { { type = "set_story_flag", targetId = "ise_gate_flag" },
                  { type = "text", text = "绞盘转动。" } } },
            { id = "ise_wait", name = "沙漏", command = "isewait",
              effects = { { type = "advance_time", timeSlots = 2 } },
              execution = { maxExecutions = 0 } },
        },
    })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    H.truthy(engine:execute("iseding ise_cd").success, "铜铃首次执行（入冷却）")
    H.truthy(engine:execute("iseopen ise_opener").success, "置旗交互应成功")

    engine:execute("probe_ise_cont_a probe_ise_cont_a")
    engine:story_reply(engine:get_pending_prompt().prompt_id)  -- → jump → ise_cont_b#1 挂起
    local record = engine:save({ allow_busy = true })
    H.eq("ise_cont_b", record.story_runtime.segment_id, "存档 segment_id=jump 目标段")
    H.truthy(record.story.variables.ise_gate_flag == true, "旗标随档")
    H.truthy(record.mud.cooldowns["mud:" .. ENTRANCE_ROOM .. "|ise_cd"] ~= nil,
        "冷却随档（键格式 mud:<room>|<id>）")

    local restored = rpg.restore(record, { content = content })
    H.truthy(restored:is_busy(), "读档后剧情仍挂起")
    H.eq("ise_cont_b#1", restored:get_pending_prompt().prompt_id, "读档后 pending 一致")
    H.truthy(restored:is_segment_completed("ise_cont_a"), "源段完成态随档")
    H.truthy(restored:get_flags().ise_gate_flag == true, "旗标读档不变")
    H.eq("story_busy", restored:execute("look").code, "挂起期间 MUD 命令被拦（busy 状态随档保持）")

    -- 先续完剧情再验 MUD 连续性（busy 期间 execute 一律 story_busy）
    restored:story_reply("ise_cont_b#1")
    local fin = restored:story_reply(restored:get_pending_prompt().prompt_id)
    H.truthy(fin.success and fin.outcome == "story_completed", "读档后续完剧情: "
        .. tostring(fin.message))
    H.truthy(restored:is_segment_completed("ise_cont_b"), "目标段标完成")
    H.eq("ise_cont_b", restored:get_last_story_id(), "last_story_id=目标段")
    H.truthy(restored:get_flags().ise_cont_flag == true, "目标段命令副作用保留")

    -- MUD 连续性：冷却未到（读档不重置计时）、旗标出口放行
    local cd1 = restored:execute("iseding ise_cd")
    H.falsy(cd1.success, "读档后冷却期内仍拒绝")
    H.eq("cooldown", cd1.code, "读档后失败码不变")
    H.truthy(restored:execute("isewait ise_wait").success, "推进 2 时辰恰达截止")
    H.truthy(restored:execute("iseding ise_cd").success, "冷却按绝对时辰连续到期后放行")
    local gate = view_action(restored:get_room_view(), "go:ise_gate")
    H.truthy(gate ~= nil and gate.is_available, "旗标出口读档后放行")
    local go_gate = restored:execute("go ise_gate")
    H.truthy(go_gate.success, "读档会话出口放行: " .. tostring(go_gate.message))

    -- 完成后空闲存档往返：不忙、旧提示 ID 拒绝（not_waiting）
    local idle_restored = rpg.restore(restored:save(), { content = content })
    H.falsy(idle_restored:is_busy(), "空闲存档读回不忙")
    H.eq("not_waiting", idle_restored:story_reply("ise_cont_b#1").code,
        "完成后再回应 ⇒ not_waiting")
end)

return H
