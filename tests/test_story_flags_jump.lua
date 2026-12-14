-- tests/test_story_flags_jump.lua -- A 批专项：剧情严格旗标谓词 + jump 步骤 + 步数预算。
--
-- 契约：lua-rpg/.zcode/interaction-story-contract.md §1-§2、§5-A。
-- 模式：直接 require kernel.story_engine / kernel.state 手搭【规范化】content
-- （绕过 content_loader——加载器本批仍拒 jump / not_has_flag，任务 C 接线后经
-- 公共入口 tests/run_tests.lua 回归；本文件暂由独立 lupa 宿主单文件运行，
-- 运行器对 H.results 的汇总使用差值/独立运行时，本文件不重置共享计数、不吞失败）。
--
-- 语义依据（本轮实读）：
--   - 严格 has_flag：StoryStatePredicates.cs:40-44（TryGetVariable && Kind==Boolean &&
--     Boolean）；not_has_flag :46-47 为其反。MUD 宽松：MudActionRuleService.cs:283-291。
--   - jump：StoryRunner.cs:164-166 冒泡换段、:96-101 SegmentExited→换段、
--     StoryService.cs:72-76 每个被跳出段 MarkCompleted+SetLastStory（标当前段）；
--     缺段延至运行期（StoryContentDocumentLoader.cs:14 ValidateJumpTargets=false）。
--   - 预算：StoryRunner.cs:18 默认 100_000、:115 每步 TryStart、:278-287 先查 >=budget
--     再自增（执行前检查）；超限中断（:92-95），jump 链 A→B→A 由预算截断。

local H = require("tests.helpers")
local state_mod = require("kernel.state")
local story_engine = require("kernel.story_engine")
local story_predicates = require("kernel.story_predicates")
local save_service = require("kernel.save_service")

------------------------------------------------------------------
-- 手搭规范化内容夹具（形状同 content_loader 装配输出：segment={id,steps}）
------------------------------------------------------------------

local function seg(id, steps)
    return { id = id, steps = steps }
end

local function content(...)
    local c = { story_segments = {} }
    for _, s in ipairs({ ... }) do
        c.story_segments[s.id] = s
    end
    return c
end

local function d(speaker, text)
    return { kind = "dialogue", speaker = speaker, text = text }
end

local function cmd(name, arg)
    return { kind = "command", name = name, args = { arg } }
end

local function jump(target)
    return { kind = "jump", target = target }
end

-- 规范化 pred 条件（content_loader.load_when 装配形：{kind,name,args}）。
local function pred(name, arg)
    return { kind = "pred", name = name, args = { arg } }
end

local function new_state()
    return state_mod.new(0)
end

local function new_ctx(c, budget)
    local ctx = {
        state = new_state(),
        content = c,
        placeholders = {},
        log = function() end,
    }
    if budget ~= nil then
        ctx.step_budget = budget
    end
    return ctx
end

-- 统计 segment_completed 事件次数（jump 前进"事件恰一次"用）。
local function collect_completed_events(state)
    local counts = {}
    state_mod.on_event(state, function(event, payload)
        if event == "story_state_changed" and payload and payload.segment_completed then
            counts[payload.segment_completed] = (counts[payload.segment_completed] or 0) + 1
        end
    end)
    return counts
end

------------------------------------------------------------------
-- 冻结接口与谓词单元（契约 §4：REGISTRY / 严格 has_flag / evaluate 分派）
------------------------------------------------------------------

H.test("[旗标①] REGISTRY 冻结接口：四谓词、参数个数均为 1", function()
    H.eq(1, story_predicates.REGISTRY.has_flag, "has_flag 参数个数")
    H.eq(1, story_predicates.REGISTRY.not_has_flag, "not_has_flag 参数个数")
    H.eq(1, story_predicates.REGISTRY.has_time_key, "has_time_key 参数个数")
    H.eq(1, story_predicates.REGISTRY.not_has_time_key, "not_has_time_key 参数个数")
    local n = 0
    for _ in pairs(story_predicates.REGISTRY) do
        n = n + 1
    end
    H.eq(4, n, "REGISTRY 恰含四个谓词")
end)

H.test("[旗标②] 严格 has_flag 四值矩阵：true→真；false/nil/number/string→假", function()
    local st = new_state()
    st.story.variables["f_t"] = true
    st.story.variables["f_f"] = false
    st.story.variables["f_n"] = 5
    st.story.variables["f_s"] = "yes"
    H.truthy(story_predicates.has_flag(st, "f_t"), "boolean true 为真")
    H.falsy(story_predicates.has_flag(st, "f_f"), "boolean false 为假")
    H.falsy(story_predicates.has_flag(st, "f_n"), "number 视为假（严格，对齐 :40-44）")
    H.falsy(story_predicates.has_flag(st, "f_s"), "string 视为假（严格）")
    H.falsy(story_predicates.has_flag(st, "f_missing"), "缺失键为假")
end)

H.test("[旗标③] not_has_flag 反演：evaluate 分派四谓词", function()
    local st = new_state()
    st.story.variables["f_t"] = true
    st.story.variables["f_f"] = false
    st.story.variables["f_n"] = 5
    st.story.variables["f_s"] = "yes"
    H.falsy(story_predicates.evaluate(pred("not_has_flag", "f_t"), st), "true 的反为假")
    H.truthy(story_predicates.evaluate(pred("not_has_flag", "f_f"), st), "false 的反为真")
    H.truthy(story_predicates.evaluate(pred("not_has_flag", "f_n"), st), "number 的反为真")
    H.truthy(story_predicates.evaluate(pred("not_has_flag", "f_s"), st), "string 的反为真")
    H.truthy(story_predicates.evaluate(pred("not_has_flag", "f_missing"), st), "缺失键的反为真")
    H.truthy(story_predicates.evaluate(pred("has_flag", "f_t"), st), "evaluate 分派 has_flag")
    -- 非 pred 形式与未知谓词
    H.falsy(story_predicates.evaluate(nil, st), "when=nil 为假（同原 evaluate_when 防御）")
    H.falsy(story_predicates.evaluate({ kind = "expr" }, st), "kind~=pred 为假")
    local err = H.expect_error_code("invalid_argument", story_predicates.evaluate,
        { kind = "pred", name = "follow_story", args = { "x" } }, st)
    H.contains({ err.message }, "未知谓词", "未知谓词 fail 文案")
end)

H.test("[旗标④] has_time_key / not_has_time_key 谓词（engine 命令置键 + branch 分派）", function()
    local seg_tk = seg("tk_seg", {
        { kind = "command", name = "set_time_key", args = { "tk_a", 2, "" } },
        { kind = "branch",
          cases = { { when = pred("has_time_key", "tk_a"),
                      steps = { d("旁白", "HAVE_KEY") } } },
          fallback = { d("旁白", "NO_KEY") } },
        { kind = "branch",
          cases = { { when = pred("not_has_time_key", "tk_ghost"),
                      steps = { d("旁白", "GHOST_ABSENT") } } },
          fallback = { d("旁白", "GHOST_PRESENT") } },
        d("旁白", "END"),
    })
    local c = content(seg_tk)
    local ctx = new_ctx(c)
    local st = ctx.state
    H.falsy(story_predicates.evaluate(pred("has_time_key", "tk_a"), st), "置键前 has_time_key 假")
    H.truthy(story_predicates.evaluate(pred("not_has_time_key", "tk_a"), st), "置键前反为真")

    local r1 = story_engine.start(ctx, "tk_seg")
    H.eq("HAVE_KEY", r1.prompt.text, "has_time_key 命中 case（键刚由命令置入）")
    -- prompt_id 的父帧部分是 branch 已自增后的 index（3 = branch 的下一步），同 test_story_cursor。
    H.eq("tk_seg#3.1.1", r1.prompt.prompt_id, "case 子帧 prompt_id")
    H.truthy(story_predicates.evaluate(pred("has_time_key", "tk_a"), st), "置键后 has_time_key 真")
    H.falsy(story_predicates.evaluate(pred("not_has_time_key", "tk_a"), st), "置键后反为假")

    local r2 = story_engine.reply(ctx, r1.prompt.prompt_id)
    H.eq("GHOST_ABSENT", r2.prompt.text, "not_has_time_key（tk_ghost 未置键）命中 case")
    H.eq("tk_seg#4.1.1", r2.prompt.prompt_id, "第二个 case 子帧 prompt_id")
    local r3 = story_engine.reply(ctx, r2.prompt.prompt_id)
    H.eq("END", r3.prompt.text, "两个 case 子帧弹栈后推进到尾步")
end)

H.test("[旗标⑤] 未知谓词经 branch 引擎路径同样 invalid_argument", function()
    local seg_bad = seg("bad_seg", {
        { kind = "branch",
          cases = { { when = { kind = "pred", name = "nope", args = { "x" } },
                      steps = { d("旁白", "NEVER") } } },
          fallback = {} },
        d("旁白", "AFTER"),
    })
    local ctx = new_ctx(content(seg_bad))
    local err = H.expect_error_code("invalid_argument", story_engine.start, ctx, "bad_seg")
    H.contains({ err.message }, "未知谓词", "引擎路径未知谓词文案")
end)

------------------------------------------------------------------
-- MUD 宽松 / 剧情严格分离对照（§5-A：MUD 侧仅 state 断言）
------------------------------------------------------------------

H.test("[分离⑥] 恢复含 number 变量的 state：剧情 has_flag 假（branch 走 fallback）↔ MUD 宽松真", function()
    local st = new_state()
    st.story.variables["num_flag"] = 5
    -- 经 save/export → restore 往返（save_service.lua:102-112 接受 number 变量）。
    local restored = save_service.restore(save_service.export(st), content(seg("anchor", { d("旁白", "X") })))
    H.falsy(story_predicates.has_flag(restored, "num_flag"),
        "剧情侧严格：number 视为假")
    -- MUD 侧宽松语义 = kernel.state.has_flag（mud_engine 条件共用入口，state.lua:81-90；
    -- 对齐 MudActionRuleService.cs:283-291 非布尔视为真）。仅 state 断言，不跨改 mud_engine。
    H.truthy(state_mod.has_flag(restored, "num_flag"), "MUD 侧宽松：非布尔视为真")

    -- 剧情引擎路径：branch has_flag 必走 fallback（真值变假属契约内缺陷修正）。
    local seg_br = seg("br_seg", {
        { kind = "branch",
          cases = { { when = pred("has_flag", "num_flag"),
                      steps = { d("旁白", "TAKEN") } } },
          fallback = { d("旁白", "FALLBACK") } },
        d("旁白", "AFTER"),
    })
    local ctx = { state = restored, content = content(seg_br), placeholders = {} }
    local res = story_engine.start(ctx, "br_seg")
    H.eq("FALLBACK", res.prompt.text, "number 变量上剧情 branch 不命中 case")
    H.eq("br_seg#2.0.1", res.prompt.prompt_id, "走 fallback 子帧（via=0）")
end)

------------------------------------------------------------------
-- jump 步骤
------------------------------------------------------------------

H.test("[jump⑦] 前进：源段标 completed、事件恰一次、last_story_id=目标段、运行时收尾", function()
    local c = content(
        seg("jf_a", { d("旁白", "A1"), jump("jf_b") }),
        seg("jf_b", { cmd("set_flag", "jf_flag") }))
    local ctx = new_ctx(c)
    local counts = collect_completed_events(ctx.state)
    local res = story_engine.start(ctx, "jf_a")
    H.eq("jf_a#1", res.prompt.prompt_id, "源段首个提示")
    local fin = story_engine.reply(ctx, res.prompt.prompt_id)
    H.truthy(fin.success and fin.status == "completed", "jump 后目标段无挂起步骤直接完成: "
        .. tostring(fin.status))
    H.eq("jf_b", fin.segment_id, "完成段为目标段")
    H.eq("jf_b", ctx.state.story.last_story_id, "last_story_id=目标段（末次 mark）")
    H.truthy(ctx.state.story.completed["jf_a"] == true, "源段标 completed")
    H.truthy(ctx.state.story.completed["jf_b"] == true, "目标段标 completed")
    H.eq(1, counts["jf_a"] or 0, "源段完成事件恰一次")
    H.eq(1, counts["jf_b"] or 0, "目标段完成事件恰一次")
    H.truthy(ctx.state.runtime == nil, "完成后运行时清空（不忙）")
    H.truthy(ctx.state.story.variables["jf_flag"] == true, "目标段命令已执行")
end)

H.test("[jump⑧] 跳段后 prompt_id 用新段 id；挂起期 last_story_id=源段（mark 当前段语义）", function()
    local c = content(
        seg("pid_a", { d("旁白", "A1"), jump("pid_b") }),
        seg("pid_b", { d("旁白", "B1") }))
    local ctx = new_ctx(c)
    story_engine.start(ctx, "pid_a")
    local res = story_engine.reply(ctx, "pid_a#1")
    H.truthy(res.success and res.status == "prompt", "目标段对白挂起: " .. tostring(res.message))
    H.eq("pid_b#1", res.prompt.prompt_id, "prompt_id 用新段 id")
    H.eq("pid_b", ctx.state.runtime.segment_id, "story_runtime.segment_id 换新段")
    H.eq("pid_a", ctx.state.story.last_story_id,
        "挂起期 last_story_id=源段（SegmentExited 只标被跳出段，StoryService.cs:72-76）")
    local fin = story_engine.reply(ctx, "pid_b#1")
    H.eq("completed", fin.status, "目标段随后完成")
    H.eq("pid_b", ctx.state.story.last_story_id, "目标段退出后 last=目标段")
end)

H.test("[jump⑨] branch 子帧内 jump：整帧栈替换，源段后续步骤不执行", function()
    local c = content(
        seg("bj_a", {
            cmd("set_flag", "bj_flag"),
            { kind = "branch",
              cases = { { when = pred("has_flag", "bj_flag"),
                          steps = { jump("bj_b") } } },
              fallback = {} },
            d("旁白", "NEVER_AFTER_BRANCH"),
        }),
        seg("bj_b", { d("旁白", "B1") }))
    local ctx = new_ctx(c)
    local counts = collect_completed_events(ctx.state)
    local res = story_engine.start(ctx, "bj_a")
    H.eq("bj_b#1", res.prompt.prompt_id, "子帧内 jump 冒泡换段：目标段根帧提示")
    H.eq("B1", res.prompt.text, "提示为目标段文本")
    H.eq("bj_b", ctx.state.runtime.segment_id, "segment_id 换新段")
    H.truthy(ctx.state.story.completed["bj_a"] == true, "源段标 completed")
    H.eq(1, counts["bj_a"] or 0, "源段事件恰一次")
    H.eq(1, #ctx.state.runtime.frames, "整帧栈替换为单根帧（子帧无残留）")
    local fin = story_engine.reply(ctx, res.prompt.prompt_id)
    H.eq("completed", fin.status, "目标段完成")
    H.truthy(ctx.state.story.completed["bj_b"] == true, "目标段 completed")
    -- 源段 branch 后步骤（NEVER_AFTER_BRANCH）从未执行：jump 时整栈替换（上方已断言
    -- 根帧即目标段单帧），完成后无任何来自源段尾步的提示。
end)

H.test("[jump⑩] choice 子帧内 jump：整帧栈替换，choice 后续与其它选项不执行", function()
    local c = content(
        seg("cj_a", {
            d("旁白", "A1"),
            { kind = "choice",
              prompt = { speaker = "旁白", text = "跳吗？" },
              options = {
                  { text = "跳", steps = { jump("cj_b") } },
                  { text = "不跳", steps = { d("旁白", "STAY") } },
              } },
            d("旁白", "NEVER_AFTER_CHOICE"),
        }),
        seg("cj_b", { cmd("set_flag", "cj_flag") }))
    local ctx = new_ctx(c)
    story_engine.start(ctx, "cj_a")
    local choice = story_engine.reply(ctx, "cj_a#1")
    H.eq("cj_a#2", choice.prompt.prompt_id, "choice 挂起")
    local fin = story_engine.reply(ctx, choice.prompt.prompt_id, 1)
    H.truthy(fin.success and fin.status == "completed", "跳过选项 1 → 目标段命令直完: "
        .. tostring(fin.status))
    H.eq("cj_b", fin.segment_id, "完成段为目标段")
    H.truthy(ctx.state.story.completed["cj_a"] == true, "源段标 completed")
    H.truthy(ctx.state.story.completed["cj_b"] == true, "目标段标 completed")
    H.truthy(ctx.state.story.variables["cj_flag"] == true, "目标段命令已执行")
end)

H.test("[jump⑪] 双段链 A→B→C：各段均 completed 且 last_story_id=末段、每段事件恰一次", function()
    local c = content(
        seg("chain_a", { d("旁白", "A"), jump("chain_b") }),
        seg("chain_b", { d("旁白", "B"), jump("chain_c") }),
        seg("chain_c", { cmd("set_flag", "chain_flag") }))
    local ctx = new_ctx(c)
    local counts = collect_completed_events(ctx.state)
    local r1 = story_engine.start(ctx, "chain_a")
    local r2 = story_engine.reply(ctx, r1.prompt.prompt_id)
    H.eq("chain_b#1", r2.prompt.prompt_id, "A→B 换段")
    local fin = story_engine.reply(ctx, r2.prompt.prompt_id)
    H.eq("completed", fin.status, "B→C 后 C 直完")
    H.eq("chain_c", fin.segment_id, "完成段=末段")
    H.truthy(ctx.state.story.completed["chain_a"] == true, "A completed")
    H.truthy(ctx.state.story.completed["chain_b"] == true, "B completed")
    H.truthy(ctx.state.story.completed["chain_c"] == true, "C completed")
    H.eq("chain_c", ctx.state.story.last_story_id, "last_story_id=末段")
    H.eq(1, counts["chain_a"] or 0, "A 事件恰一次")
    H.eq(1, counts["chain_b"] or 0, "B 事件恰一次")
    H.eq(1, counts["chain_c"] or 0, "C 事件恰一次")
end)

H.test("[jump⑫] 缺段：invalid_argument 含源/目标段 id，状态不被污染（先防御后标记）", function()
    local c = content(seg("ms_seg", { d("旁白", "A1"), jump("ghost_seg") }))
    local ctx = new_ctx(c)
    story_engine.start(ctx, "ms_seg")
    local err = H.expect_error_code("invalid_argument", story_engine.reply, ctx, "ms_seg#1")
    H.contains({ err.message }, "ms_seg", "消息含源段 id")
    H.contains({ err.message }, "ghost_seg", "消息含目标段 id")
    H.falsy(ctx.state.story.completed["ms_seg"] == true,
        "缺段中断先于 mark_segment_completed，源段不标完成")
    H.truthy(ctx.state.runtime ~= nil, "运行时保留（仍忙，可诊断）")
    H.eq("ms_seg", ctx.state.runtime.segment_id, "segment_id 未换段")
    H.eq(nil, ctx.state.story.last_story_id, "last_story_id 未写入")
end)

H.test("[jump⑬] 运行期防御：target 为空串 invalid_argument（加载期校验缺失时的兜底）", function()
    local c = content(seg("et_seg", { { kind = "jump", target = "" } }))
    local ctx = new_ctx(c)
    local err = H.expect_error_code("invalid_argument", story_engine.start, ctx, "et_seg")
    H.contains({ err.message }, "非空字符串", "空 target 兜底文案")
end)

H.test("[jump⑭] allow_busy 存档→restore（segment_id=目标段）→原 prompt_id 回应至完成", function()
    local c = content(
        seg("r_a", { d("旁白", "A1"), jump("r_b") }),
        seg("r_b", { d("旁白", "B1"), d("旁白", "B2") }))
    local ctx = new_ctx(c)
    story_engine.start(ctx, "r_a")
    story_engine.reply(ctx, "r_a#1")                    -- → jump → r_b#1 挂起
    local record = save_service.export(ctx.state)
    H.eq("r_b", record.story_runtime.segment_id, "存档 segment_id=目标段")
    H.eq("r_b#1", record.story_runtime.pending.prompt_id, "存档 pending=新段提示")
    H.eq(1, #record.story_runtime.cursor, "游标为单根帧（整栈替换后）")

    local restored = save_service.restore(record, c)
    H.eq("r_b", restored.runtime.segment_id, "恢复后 segment_id=目标段")
    H.eq("r_b#1", restored.runtime.pending.prompt_id, "恢复后 pending 一致")
    H.truthy(restored.story.completed["r_a"] == true, "源段完成态随档恢复")
    local ctx2 = { state = restored, content = c, placeholders = {} }
    local p1 = story_engine.reply(ctx2, "r_b#1")        -- 用原 prompt_id 回应
    H.truthy(p1.success and p1.status == "prompt", "原 prompt_id 回应成功: "
        .. tostring(p1.message))
    H.eq("r_b#2", p1.prompt.prompt_id, "推进到目标段第二步")
    local fin = story_engine.reply(ctx2, "r_b#2")
    H.truthy(fin.success and fin.status == "completed", "回应至完成")
    H.eq("r_b", fin.segment_id, "完成段=目标段")
    H.truthy(ctx2.state.story.completed["r_b"] == true, "目标段 completed")
end)

------------------------------------------------------------------
-- 步数预算
------------------------------------------------------------------

H.test("[预算⑮] step_budget=N：第 N 步仍成功执行、第 N+1 步执行前抛 story_budget_exceeded", function()
    local seg_b = seg("b_seg", {
        cmd("set_flag", "b_f1"),   -- 步 1
        d("旁白", "S2"),           -- 步 2（挂起）
        cmd("set_flag", "b_f2"),   -- 步 3（=预算 N）
        d("旁白", "S4"),           -- 步 4（第 N+1 步：执行前中断）
    })
    local ctx = new_ctx(content(seg_b), 3)
    local r1 = story_engine.start(ctx, "b_seg")
    H.eq("S2", r1.prompt.text, "步 1..2 执行，步 2 挂起")
    H.truthy(ctx.state.story.variables["b_f1"] == true, "步 1 副作用已发生")
    local err = H.expect_error_code("story_budget_exceeded", story_engine.reply, ctx, "b_seg#2")
    H.contains({ err.message }, "预算", "超限消息含预算信息")
    -- 执行前检查顺序：第 N 步（步 3）已成功，第 N+1 步（步 4）未执行。
    H.truthy(ctx.state.story.variables["b_f2"] == true, "第 N 步（步 3）仍成功执行")
    H.truthy(ctx.state.runtime ~= nil, "中断不吞运行时")
    H.eq(nil, ctx.state.runtime.pending, "步 4 的提示未产生（执行前中断）")
end)

H.test("[预算⑯] 恢复后预算重置：同预算从 0 重新计数（对照：未恢复继续同点失败）", function()
    local seg_r = seg("rs_seg", { d("旁白", "D1"), d("旁白", "D2"), d("旁白", "D3") })
    local c = content(seg_r)
    -- 对照组：预算 2，从 D1 挂起点继续 → 第 3 步执行前失败。
    local ctx0 = new_ctx(c, 2)
    story_engine.start(ctx0, "rs_seg")
    story_engine.reply(ctx0, "rs_seg#1")
    H.expect_error_code("story_budget_exceeded", story_engine.reply, ctx0, "rs_seg#2")
    -- 实验组：D1 挂起时出档 → 恢复（预算不入档）→ 同预算 2 完成剩余三步。
    local ctx = new_ctx(c, 2)
    story_engine.start(ctx, "rs_seg")
    local record = save_service.export(ctx.state)   -- D1 挂起（已执行 1 步，不入档）
    local restored = save_service.restore(record, c)
    local ctx2 = { state = restored, content = c, placeholders = {}, step_budget = 2 }
    local p1 = story_engine.reply(ctx2, "rs_seg#1")
    H.eq("D2", p1.prompt.text, "恢复后步 1 成功（计数已重置）")
    local p2 = story_engine.reply(ctx2, "rs_seg#2")
    H.eq("D3", p2.prompt.text, "恢复后步 2 成功")
    local fin = story_engine.reply(ctx2, "rs_seg#3")
    H.truthy(fin.success and fin.status == "completed",
        "恢复后同预算 2 走完全部三步（栈空即完成，无第 4 步检查）: " .. tostring(fin.status))
end)

H.test("[预算⑰] A→B→A jump 循环被预算截断（step_budget=7：第 8 次 jump 执行前中断）", function()
    local c = content(
        seg("loop_a", { jump("loop_b") }),
        seg("loop_b", { jump("loop_a") }))
    local ctx = new_ctx(c, 7)
    local counts = collect_completed_events(ctx.state)
    local err = H.expect_error_code("story_budget_exceeded", story_engine.start, ctx, "loop_a")
    H.contains({ err.message }, "预算", "循环截断消息")
    H.truthy(ctx.state.runtime ~= nil, "截断后运行时保留")
    H.truthy(ctx.state.story.completed["loop_a"] == true, "循环中被跳出的段已标完成")
    H.truthy(ctx.state.story.completed["loop_b"] == true, "另一段同样被标完成")
    H.truthy((counts["loop_a"] or 0) >= 1, "循环内完成事件随跳出发生")
end)

H.test("[预算⑱] 默认预算 100000 生效：A→B→A 循环在第 100001 次 jump 执行前截断", function()
    local c = content(
        seg("dfl_a", { jump("dfl_b") }),
        seg("dfl_b", { jump("dfl_a") }))
    H.eq(100000, story_engine.MAX_EXECUTED_STEPS, "M.MAX_EXECUTED_STEPS 默认 100000")
    local ctx = new_ctx(c)   -- 不设 step_budget → 默认预算
    local err = H.expect_error_code("story_budget_exceeded", story_engine.start, ctx, "dfl_a")
    H.truthy(ctx.state.runtime ~= nil, "截断后运行时保留")
end)

H.test("[预算⑲] step_budget 非法值 invalid_argument（0 / 非整数）", function()
    local c = content(seg("v_seg", { d("旁白", "X") }))
    local ctx = new_ctx(c, 0)
    H.expect_error_code("invalid_argument", story_engine.start, ctx, "v_seg")
    local ctx2 = new_ctx(c, 1.5)
    H.expect_error_code("invalid_argument", story_engine.start, ctx2, "v_seg")
end)

return H
