-- tests/test_story_cursor.lua -- 2026-11-20 验收补齐：剧情状态机游标边界专项测试（纯验收，无内核改动）。
--
-- 覆盖缺口（PLAN.md §4/§6）：
--   - branch 下降游标：PLAN.md:193「branch → 求值 cases[].when，首个真值压入对应 case.steps；
--     全假压入 fallback；两者皆空则跳过（不压栈）」——branch 层 via=1..#cases 与 via=0→fallback
--     的挂起存读此前零覆盖（test_save.lua:114-132 只覆盖 ask_soup_girl 两层 choice 游标）；
--   - story_engine.lua:93-108 的 branch via 校验与「父步骤不是 choice/branch」拒绝路径无测试；
--   - PLAN.md:204「剧情运行时参与存档：segment_id + cursor + pending」与 PLAN.md:240-241
--     「choice/branch 的 via 越界 ⇒ save_invalid」的交汇链路（branch 挂起 → allow_busy 存档 →
--     restore → 用原 prompt_id 回应至完成）无测试。
--
-- 模式同 test_acceptance_semantics.lua：在真实内容上自建探针段与探针交互（挂在初始房间
-- zyty_guihe_entrance，ensure_initial_room 后即可触发），不触碰 examples/ 内容文件。
--
-- 已知实现细节（如实记录，不影响验收结论）：content_loader.lua:508 对缺失/空 fallback 一律
-- 装配为空表 {}（checker:array），因此「父 branch 无 fallback + via=0」的篡改经由
-- story_engine.lua:121-124 的末端 index 校验（1..0）拒绝，而非 story_engine.lua:96-99 的
-- 专用文案——两条路径均产生 save_invalid（PLAN.md:240-241 要求满足）。
--
-- 由 .zcode/verify_story_cursor.py 独立运行（公共测试入口 tests/run_tests.lua 未列入本文件）。

local H = require("tests.helpers")
local rpg = require("kernel.init")
local W = require("tests.world")

------------------------------------------------------------------
-- 探针夹具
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

-- 为每个探针段在初始房间挂一个专用命令交互（flow=story）。
local function probe_content(segments)
    local content = W.load_content()
    local room = find_room(content, ENTRANCE_ROOM)
    for _, seg in ipairs(segments) do
        table.insert(content.story_segments.segments, seg)
        table.insert(room.interactables, {
            id = "probe_" .. seg.name,
            name = "探针" .. seg.name,
            command = "probe_" .. seg.name,
            flow = { type = "story", targetId = seg.name },
        })
    end
    return content
end

local function start_probe(engine, seg_name)
    -- 交互对象 id 为 probe_<seg_name>：command 与目标都用它（目标按 id 匹配）。
    local res = engine:execute("probe_" .. seg_name .. " probe_" .. seg_name)
    H.truthy(res.success and res.story ~= nil and res.story.status == "prompt",
        "探针剧情应启动并挂起: " .. tostring(res.message))
    return res
end

-- ①/③ 用：branch 单 case（命令置旗标必真）+ fallback；case 内两步对白可挂第二层。
local SEG_BRANCH_CASE = {
    name = "tc_cursor_branch_case",
    steps = {
        { kind = "command", name = "set_flag", args = { "tc_cursor_case_flag" } },
        { kind = "branch",
          cases = {
              { when = { "pred", "has_flag", "tc_cursor_case_flag" },
                steps = {
                    { kind = "dialogue", speaker = "探针", text = "CASE_STEP_1" },
                    { kind = "dialogue", speaker = "探针", text = "CASE_STEP_2" },
                } },
          },
          fallback = { { kind = "dialogue", speaker = "探针", text = "CASE_FALLBACK_LINE" } } },
        { kind = "dialogue", speaker = "探针", text = "CASE_AFTER_LINE" },
    },
}

-- ② 用：case 全假（旗标永不设置）必走 fallback；fallback 内三步可在第二步挂起。
local SEG_BRANCH_FALLBACK = {
    name = "tc_cursor_branch_fallback",
    steps = {
        { kind = "command", name = "set_flag", args = { "tc_cursor_fb_flag" } },
        { kind = "branch",
          cases = {
              { when = { "pred", "has_flag", "tc_cursor_never_flag" },
                steps = { { kind = "dialogue", speaker = "探针", text = "NEVER_CASE_LINE" } } },
          },
          fallback = {
              { kind = "dialogue", speaker = "探针", text = "FB_STEP_1" },
              { kind = "dialogue", speaker = "探针", text = "FB_STEP_2" },
              { kind = "command", name = "set_flag", args = { "tc_cursor_fallback_done" } },
          } },
        { kind = "dialogue", speaker = "探针", text = "FB_AFTER_LINE" },
    },
}

-- ③a 用：branch 只有 case、无 fallback 键（装配为空表）。
local SEG_BRANCH_NOFB = {
    name = "tc_cursor_branch_nofb",
    steps = {
        { kind = "command", name = "set_flag", args = { "tc_cursor_nofb_flag" } },
        { kind = "branch",
          cases = {
              { when = { "pred", "has_flag", "tc_cursor_nofb_flag" },
                steps = { { kind = "dialogue", speaker = "探针", text = "NOFB_CASE_LINE" } } },
          } },
        { kind = "dialogue", speaker = "探针", text = "NOFB_AFTER_LINE" },
    },
}

-- ④/⑥ 用：choice 第一个选项 steps 为空（回应后不压栈直接推进根帧）。
local SEG_CHOICE_EMPTY = {
    name = "tc_cursor_choice_empty",
    steps = {
        { kind = "dialogue", speaker = "探针", text = "CE_OPEN_LINE" },
        { kind = "choice",
          prompt = { speaker = "探针", text = "CE_PICK_LINE" },
          options = {
              { text = "空回应选项", steps = {} },
              { text = "带内容选项", steps = {
                    { kind = "dialogue", speaker = "探针", text = "CE_OPT2_LINE" } } },
          } },
        { kind = "dialogue", speaker = "探针", text = "CE_AFTER_LINE" },
    },
}

-- ⑤ 用：branch 全假且无 fallback 键（两者皆空 → 跳过不压栈）。
local SEG_BRANCH_SKIP = {
    name = "tc_cursor_branch_skip",
    steps = {
        { kind = "command", name = "set_flag", args = { "tc_cursor_skip_flag" } },
        { kind = "branch",
          cases = {
              { when = { "pred", "has_flag", "tc_cursor_never_flag" },
                steps = { { kind = "dialogue", speaker = "探针", text = "SKIP_NEVER_LINE" } } },
          } },
        { kind = "dialogue", speaker = "探针", text = "SKIP_AFTER_LINE" },
    },
}

------------------------------------------------------------------
-- ① branch case（via=1）挂起：allow_busy 存读往返 + 原 prompt_id 回应至完成
------------------------------------------------------------------

H.test("[游标①] branch case 内挂起（via=1）：存读往返 pending 一致，原 prompt_id 回应至完成", function()
    local content = probe_content({ SEG_BRANCH_CASE })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()

    start_probe(engine, SEG_BRANCH_CASE.name)
    local prompt = engine:get_pending_prompt()
    -- 根帧已越过 branch（index 3），case 子帧 via=1 index=1
    H.eq("tc_cursor_branch_case#3.1.1", prompt.prompt_id, "branch 命中 case：prompt_id 含 via=1 段")
    H.eq("dialogue", prompt.kind, "case 第一步是对白")
    H.eq("CASE_STEP_1", prompt.text, "case 第一步文本")
    engine:story_reply(prompt.prompt_id)

    prompt = engine:get_pending_prompt()
    H.eq("tc_cursor_branch_case#3.1.2", prompt.prompt_id, "挂起在 case 第二步（游标 2 层）")
    H.eq("CASE_STEP_2", prompt.text, "挂起文本")

    local record = engine:save({ allow_busy = true })
    H.eq(prompt.prompt_id, record.story_runtime.pending.prompt_id, "存档 pending.prompt_id 与挂起一致")
    H.eq("dialogue", record.story_runtime.pending.kind, "存档 pending.kind 一致")
    H.eq(2, #record.story_runtime.cursor, "游标 2 层（根 + case 子帧）")
    H.eq(3, record.story_runtime.cursor[1].index, "根帧 index 已越过 branch")
    H.eq(2, record.story_runtime.cursor[2].index, "case 子帧 index")
    H.eq(1, record.story_runtime.cursor[2].via, "case 子帧 via=1")

    local restored = rpg.restore(record, { content = content })
    H.truthy(restored:is_busy(), "恢复后仍忙")
    local rp = restored:get_pending_prompt()
    H.eq(record.story_runtime.pending.prompt_id, rp.prompt_id, "恢复后 pending.prompt_id 一致")
    H.eq(record.story_runtime.pending.kind, rp.kind, "恢复后 pending.kind 一致")
    H.eq("CASE_STEP_2", rp.text, "恢复后挂起文本一致")
    H.eq("探针", rp.speaker, "恢复后说话人一致")

    local reply = restored:story_reply(record.story_runtime.pending.prompt_id)
    H.truthy(reply.success, "用原 prompt_id 回应成功: " .. tostring(reply.message))
    H.eq("tc_cursor_branch_case#3", reply.story.prompt.prompt_id, "case 帧弹栈，推进到根帧 branch 后步骤")
    H.eq("CASE_AFTER_LINE", reply.story.prompt.text, "根帧后续文本")

    W.finish_story(restored)
    H.truthy(restored:is_segment_completed("tc_cursor_branch_case"), "段完成置位")
    H.eq("tc_cursor_branch_case", restored:get_last_story_id(), "last_story_id 写入")
    H.truthy(restored:get_flags().tc_cursor_case_flag ~= nil, "branch 前置命令旗标保持")
end)

------------------------------------------------------------------
-- ② branch fallback（via=0）挂起：同链路
------------------------------------------------------------------

H.test("[游标②] branch fallback 内挂起（via=0）：存读往返，原 prompt_id 回应至完成", function()
    local content = probe_content({ SEG_BRANCH_FALLBACK })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()

    start_probe(engine, SEG_BRANCH_FALLBACK.name)
    local prompt = engine:get_pending_prompt()
    H.eq("tc_cursor_branch_fallback#3.0.1", prompt.prompt_id, "全假 case 走 fallback：via=0")
    H.eq("FB_STEP_1", prompt.text, "fallback 第一步文本")
    H.not_contains({ prompt.text }, "NEVER_CASE_LINE", "不执行未命中 case")
    engine:story_reply(prompt.prompt_id)

    prompt = engine:get_pending_prompt()
    H.eq("tc_cursor_branch_fallback#3.0.2", prompt.prompt_id, "挂起在 fallback 第二步")

    local record = engine:save({ allow_busy = true })
    H.eq(prompt.prompt_id, record.story_runtime.pending.prompt_id, "存档 pending.prompt_id 一致")
    H.eq(2, #record.story_runtime.cursor, "游标 2 层")
    H.eq(0, record.story_runtime.cursor[2].via, "fallback 子帧 via=0")
    H.eq(2, record.story_runtime.cursor[2].index, "fallback 子帧 index")

    local restored = rpg.restore(record, { content = content })
    local rp = restored:get_pending_prompt()
    H.eq(record.story_runtime.pending.prompt_id, rp.prompt_id, "恢复后 pending.prompt_id 一致")
    H.eq("FB_STEP_2", rp.text, "恢复后挂起文本一致")

    local reply = restored:story_reply(record.story_runtime.pending.prompt_id)
    H.truthy(reply.success, "原 prompt_id 回应成功: " .. tostring(reply.message))
    H.eq("tc_cursor_branch_fallback#3", reply.story.prompt.prompt_id, "fallback 帧弹栈，推进到根帧")
    H.truthy(restored:get_flags().tc_cursor_fallback_done ~= nil,
        "fallback 尾部命令在恢复后已执行（帧栈重建正确）")

    W.finish_story(restored)
    H.truthy(restored:is_segment_completed("tc_cursor_branch_fallback"), "段完成置位")
    H.eq("tc_cursor_branch_fallback", restored:get_last_story_id(), "last_story_id 写入")
end)

------------------------------------------------------------------
-- ③ 篡改 cursor：branch 层非法 via / 非法父步骤 ⇒ save_invalid（PLAN.md:240-241）
------------------------------------------------------------------

-- ③a 公共步骤：跑到 no-fallback branch 的 case 内挂起并出档。
local function save_nofb_record(content)
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    start_probe(engine, "tc_cursor_branch_nofb")
    local prompt = engine:get_pending_prompt()
    H.eq("tc_cursor_branch_nofb#3.1.1", prompt.prompt_id, "no-fallback branch 正常命中 case")
    return engine:save({ allow_busy = true })
end

H.test("[游标③a] 篡改游标：branch 层 via=0 但父 branch 无 fallback ⇒ save_invalid", function()
    local content = probe_content({ SEG_BRANCH_NOFB })
    local record = save_nofb_record(content)
    H.eq(1, record.story_runtime.cursor[2].via, "存档时 via=1（case 命中）")
    -- 篡改：声明走 fallback，但该 branch 未配置 fallback。
    record.story_runtime.cursor[2].via = 0
    local err = H.expect_error_code("save_invalid", rpg.restore, record, { content = content })
    H.contains({ err.message }, "cursor[2]", "错误指明第 2 层游标")
end)

H.test("[游标③b] 篡改游标：branch 层 via 超出 cases 范围 ⇒ save_invalid", function()
    local content = probe_content({ SEG_BRANCH_CASE })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    start_probe(engine, SEG_BRANCH_CASE.name)
    local record = engine:save({ allow_busy = true })   -- 挂在 #3.1.1，cursor={{3},{1,via=1}}
    -- 篡改：单 case 段的 via 越界到 2。
    record.story_runtime.cursor[2].via = 2
    local err = H.expect_error_code("save_invalid", rpg.restore, record, { content = content })
    H.contains({ err.message }, "超出分支范围", "错误指明 branch via 越界")
    -- 再篡改：非整数 via 同样拒绝。
    local record2 = engine:save({ allow_busy = true })
    record2.story_runtime.cursor[2].via = 1.5
    H.expect_error_code("save_invalid", rpg.restore, record2, { content = content })
end)

H.test("[游标③c] 篡改游标：父步骤为 dialogue 时出现第 2 层 ⇒ save_invalid", function()
    local content = probe_content({ SEG_BRANCH_CASE })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    start_probe(engine, SEG_BRANCH_CASE.name)
    local record = engine:save({ allow_busy = true })
    -- 篡改：根帧 index=4 的派生步骤（index 3）是 dialogue，不允许下降第 2 层。
    record.story_runtime.cursor = { { index = 4 }, { index = 1, via = 1 } }
    local err = H.expect_error_code("save_invalid", rpg.restore, record, { content = content })
    H.contains({ err.message }, "不是 choice/branch", "错误指明父步骤类型非法")
end)

------------------------------------------------------------------
-- ④ choice 空 steps 选项：回应后不压栈，直接推进根帧下一步
------------------------------------------------------------------

H.test("[游标④] choice 空 steps 选项回应后推进根帧下一步（prompt_id 无 via 段）", function()
    local content = probe_content({ SEG_CHOICE_EMPTY })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()

    start_probe(engine, SEG_CHOICE_EMPTY.name)
    local prompt = engine:get_pending_prompt()
    H.eq("tc_cursor_choice_empty#1", prompt.prompt_id, "首提示为根帧对白")
    engine:story_reply(prompt.prompt_id)

    prompt = engine:get_pending_prompt()
    H.eq("tc_cursor_choice_empty#2", prompt.prompt_id, "choice 挂起")
    H.eq("choice", prompt.kind, "choice 类型")
    H.eq(2, #prompt.options, "两个选项")
    H.eq("空回应选项", prompt.options[1], "选项文本")

    local reply = engine:story_reply(prompt.prompt_id, 1)
    H.truthy(reply.success, "回应空 steps 选项成功: " .. tostring(reply.message))
    H.eq("tc_cursor_choice_empty#3", reply.story.prompt.prompt_id,
        "空 steps 选项不压栈：直接推进根帧下一步")
    H.falsy(string.find(reply.story.prompt.prompt_id, "%.", 1, false), "prompt_id 无 via 段")
    H.eq("dialogue", reply.story.prompt.kind, "根帧下一步是对白")
    H.eq("CE_AFTER_LINE", reply.story.prompt.text, "根帧下一步文本")

    W.finish_story(engine)
    H.truthy(engine:is_segment_completed("tc_cursor_choice_empty"), "段完成置位")
end)

------------------------------------------------------------------
-- ⑤ 全假 case 且无 fallback：branch 跳过不压栈（PLAN.md:193-194）
------------------------------------------------------------------

H.test("[游标⑤] 全假 case 且无 fallback：branch 跳过，首个提示为 branch 后步骤", function()
    local content = probe_content({ SEG_BRANCH_SKIP })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()

    local res = start_probe(engine, SEG_BRANCH_SKIP.name)
    -- branch 之后步骤（根 index 3）即为首个提示：id 只含根索引、无 via 段。
    H.eq("tc_cursor_branch_skip#3", res.story.prompt.prompt_id,
        "branch 全假且无 fallback：跳过不压栈，首个提示为 branch 后步骤")
    H.falsy(string.find(res.story.prompt.prompt_id, "%.", 1, false), "prompt_id 无 via 段")
    H.eq("SKIP_AFTER_LINE", res.story.prompt.text, "提示文本为 branch 后步骤")
    H.truthy(engine:get_flags().tc_cursor_skip_flag ~= nil, "branch 前置命令已执行")

    W.finish_story(engine)
    H.truthy(engine:is_segment_completed("tc_cursor_branch_skip"), "段完成置位")
end)

------------------------------------------------------------------
-- ⑥ restore 后回复校验语义保持（PLAN.md §4 回复校验经存读往返不失效）
------------------------------------------------------------------

H.test("[游标⑥] restore 后 stale_prompt / invalid_choice / not_waiting 仍正确拒绝", function()
    local content = probe_content({ SEG_CHOICE_EMPTY })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    start_probe(engine, SEG_CHOICE_EMPTY.name)
    engine:story_reply(engine:get_pending_prompt().prompt_id)   -- 推进到 choice #2
    local prompt = engine:get_pending_prompt()
    local record = engine:save({ allow_busy = true })

    local restored = rpg.restore(record, { content = content })
    local pending_id = record.story_runtime.pending.prompt_id

    -- stale_prompt：不匹配/历史 ID 拒绝
    H.eq("stale_prompt", restored:story_reply("tc_cursor_choice_empty#999", 1).code,
        "恢复后不匹配 ID 拒绝")
    H.eq("stale_prompt", restored:story_reply("tc_cursor_choice_empty#1", 1).code,
        "恢复后历史 ID 拒绝")
    -- invalid_choice：序号 0 / 超界 / 非整数拒绝
    H.eq("invalid_choice", restored:story_reply(pending_id, 0).code, "序号 0 拒绝")
    H.eq("invalid_choice", restored:story_reply(pending_id, 3).code, "序号超出选项数拒绝")
    H.eq("invalid_choice", restored:story_reply(pending_id, 1.5).code, "非整数序号拒绝")
    -- 拒绝不消耗挂起点：原 ID 仍可正常回应
    local reply = restored:story_reply(pending_id, 1)
    H.truthy(reply.success, "多次拒绝后原 ID 回应仍成功: " .. tostring(reply.message))
    H.eq("tc_cursor_choice_empty#3", reply.story.prompt.prompt_id, "推进到根帧下一步")
    -- not_waiting：完成后无提示可回应
    local fin = restored:story_reply(restored:get_pending_prompt().prompt_id)
    H.truthy(fin.success and fin.outcome == "story_completed", "回应后剧情完成")
    H.eq("not_waiting", restored:story_reply("tc_cursor_choice_empty#3").code,
        "完成后再回应 ⇒ not_waiting")

    -- 从未挂剧情的普通存档恢复后同样 not_waiting
    local idle = W.new_engine({ content = content })
    idle:ensure_initial_room()
    local idle_restored = rpg.restore(idle:save(), { content = content })
    H.eq("not_waiting", idle_restored:story_reply("tc_cursor_choice_empty#1").code,
        "无剧情存档恢复后回应 ⇒ not_waiting")
end)

return H
