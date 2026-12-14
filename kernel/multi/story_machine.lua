-- kernel/multi/story_machine.lua -- 剧情 step 状态机（提取自 kernel/story_engine.lua，本批合同
-- .zcode/optional-story-contract.md §4.1，任务 A）。
--
-- 定位：把 legacy 剧情（对白/选择/分支/jump/挂起恢复）的可复用执行内核提取为 multi 侧
-- 纯机器，供 kernel/multi/story.lua（独立无 mud/clock/time_keys/resources 会话）与
-- kernel/story_engine.lua（legacy 端口适配器）两侧单源复用——提取而非复制（本批 ask 明令）。
--
-- 机器体自 story_engine.lua verbatim 迁入（合同 §1 行号：interpolate :34-46、frames_to_cursor
-- :53-59、prompt_id_for :62-72、frames_from_cursor :75-142、exec_step :159-279、advance
-- :282-324、start :331-346、reply :350-385、预算 :299-312），行为零变更；本文件仅 require
-- kernel.util。RPG 触点收敛为 5 注入端口（senv 机器原样透传，不读不写其内部）：
--   evaluate_when(when, senv) -> boolean   pred 形式分派；未知谓词由端口 fail invalid_argument
--   eval_expr(ast, senv)      -> boolean|nil  nil = 本引擎不支持表达式 when（机器即
--                             fail invalid_argument）；legacy 适配器复刻原语义返回 false
--   exec_command(name, args, senv)          机器只拦 "log" 走 on_log，其余整支交端口；
--                                           未知命令端口 fail invalid_argument
--   mark_completed(segment_id, senv)        jump 跳出段（:272）与栈空完成（:321）
--   on_log(text, senv)                      log 命令（文本插值后交端口；事件发布归端口实现）
-- 机器自身零事件零状态写入：唯一写入面是 ectx.runtime（机器独占读写的帧栈运行时）。
-- ectx = { runtime=rt, content=表, placeholders=表|nil, ports=ports, senv=任意, step_budget=整数|nil }；
-- rt = { segment_id, frames, pending, executed_steps }。机器对 ectx.runtime 赋 nil/新表
-- （start 与完成时），适配方调用后同步回自有存储（legacy：state.runtime；multi：私有节）——
-- 赋值语义是适配同步点，不得改为返回值传递（合同 §A：否则 jump 换段/完成清栈语义漂移）。

local util = require("kernel.util")

local M = {}

-- 步数预算默认值（对齐 C# StoryRunRequest.MaxExecutedSteps = 100_000，StoryRunner.cs:18）。
-- ectx.step_budget（可选整数 ≥1）可覆盖，仅供宿主/测试调小。
M.MAX_EXECUTED_STEPS = 100000

------------------------------------------------------------------
-- 文本插值（对齐 C# StoryTextInterpolator：未知占位符保持原文）
------------------------------------------------------------------

function M.interpolate(text, placeholders)
    local out = tostring(text or "")
    if type(placeholders) ~= "table" then
        return out
    end
    for name, value in pairs(placeholders) do
        -- 字面替换：模式与替换串都需转义魔法字符（$ 在 Lua 模式中是锚点）。
        local pattern = string.format("$%s$", name):gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
        local replacement = tostring(value):gsub("%%", "%%%%")
        out = string.gsub(out, pattern, replacement)
    end
    return out
end

------------------------------------------------------------------
-- 运行时构造与游标
------------------------------------------------------------------

-- 游标编码（存档用）：{{index=..., via=...}, ...}；根帧 via 为 nil。
function M.frames_to_cursor(frames)
    local cursor = {}
    for i, frame in ipairs(frames) do
        cursor[i] = { index = frame.index, via = frame.via }
    end
    return cursor
end

-- 由帧栈计算当前提示的确定性 prompt_id：segment#根索引.递归via.递归索引...
function M.prompt_id_for(segment_id, frames)
    local parts = {}
    for i, frame in ipairs(frames) do
        if i == 1 then
            parts[#parts + 1] = tostring(frame.index)
        else
            parts[#parts + 1] = tostring(frame.via) .. "." .. tostring(frame.index)
        end
    end
    return segment_id .. "#" .. table.concat(parts, ".")
end

-- 按存档游标重建帧栈并逐层校验；返回 frames。
function M.frames_from_cursor(content, segment_id, cursor)
    local segment = content.story_segments[segment_id]
    if not segment then
        util.fail("save_invalid", string.format("存档引用的剧情段「%s」不存在。", tostring(segment_id)))
    end
    if type(cursor) ~= "table" or not util.is_array(cursor) or #cursor == 0 then
        util.fail("save_invalid", "story_runtime.cursor 必须是非空数组。")
    end
    local frames = {}
    for i = 1, #cursor do
        local entry = cursor[i]
        if type(entry) ~= "table" or not util.is_integer(entry.index) then
            util.fail("save_invalid", string.format("story_runtime.cursor[%d] 必须是 {index, via} 表。", i))
        end
        if i == 1 then
            frames[1] = { steps = segment.steps, index = entry.index, via = nil }
        else
            local parent = frames[#frames]
            -- 父帧 index 在子帧入栈前已自增，派生子帧的 choice/branch 位于 index-1。
            local spawn_index = parent.index - 1
            if spawn_index < 1 or spawn_index > #parent.steps then
                util.fail("save_invalid", string.format(
                    "story_runtime.cursor[%d] 的父步骤索引越界。", i - 1))
            end
            local parent_step = parent.steps[spawn_index]
            local child_steps
            if parent_step.kind == "choice" then
                if not util.is_integer(entry.via) or entry.via < 1 or entry.via > #parent_step.options then
                    util.fail("save_invalid", string.format(
                        "story_runtime.cursor[%d].via 超出选项范围。", i))
                end
                child_steps = parent_step.options[entry.via].steps
            elseif parent_step.kind == "branch" then
                if entry.via == 0 then
                    child_steps = parent_step.fallback
                    if not child_steps then
                        util.fail("save_invalid", string.format(
                            "story_runtime.cursor[%d].via=0 但该 branch 无 fallback。", i))
                    end
                elseif util.is_integer(entry.via) and entry.via >= 1 and entry.via <= #parent_step.cases then
                    child_steps = parent_step.cases[entry.via].steps
                else
                    util.fail("save_invalid", string.format(
                        "story_runtime.cursor[%d].via 超出分支范围。", i))
                end
            else
                util.fail("save_invalid", string.format(
                    "story_runtime.cursor[%d] 的父步骤不是 choice/branch，无法下降。", i))
            end
            frames[#frames + 1] = { steps = child_steps, index = entry.index, via = entry.via }
        end
        local frame = frames[#frames]
        if i < #cursor then
            -- 祖先帧：入栈前已自增，必须越过派生步骤（≥2），最多到 steps+1。
            if frame.index < 2 or frame.index > #frame.steps + 1 then
                util.fail("save_invalid", string.format(
                    "story_runtime.cursor[%d].index 越界（2..%d）。", i, #frame.steps + 1))
            end
        else
            -- 末端帧：必须指向待回应的合法步骤。
            if frame.index < 1 or frame.index > #frame.steps then
                util.fail("save_invalid", string.format(
                    "story_runtime.cursor[%d].index 越界（1..%d）。", i, #frame.steps))
            end
        end
    end
    return frames
end

------------------------------------------------------------------
-- 端口校验
------------------------------------------------------------------

local PORT_NAMES = { "evaluate_when", "eval_expr", "exec_command", "mark_completed", "on_log" }

-- ports 五端口缺一 fail invalid_argument（合同 §4.1）。
local function check_ports(ports, where)
    if type(ports) ~= "table" then
        util.fail("invalid_argument", where .. " 需要 ports 表。")
    end
    for _, name in ipairs(PORT_NAMES) do
        if type(ports[name]) ~= "function" then
            util.fail("invalid_argument",
                where .. " 缺少端口函数 " .. tostring(name) .. "（五端口缺一不可）。")
        end
    end
    return ports
end

------------------------------------------------------------------
-- when 分派
------------------------------------------------------------------

-- when 分派（合同 §4.1）：nil/非表→false（parity story_predicates.lua:33-36）；
-- kind="pred"→evaluate_when 端口；kind="expr"→eval_expr 端口（返回 nil=本引擎不支持
-- 表达式 when → fail invalid_argument）；其余→false。端口抛出的错误原样冒泡。
local function dispatch_when(ectx, when)
    if type(when) ~= "table" then
        return false
    end
    if when.kind == "pred" then
        return ectx.ports.evaluate_when(when, ectx.senv)
    elseif when.kind == "expr" then
        local value = ectx.ports.eval_expr(when.ast, ectx.senv)
        if value == nil then
            util.fail("invalid_argument", "本引擎不支持表达式 when（eval_expr 端口返回 nil）。")
        end
        return value
    end
    return false
end

------------------------------------------------------------------
-- 推进：从当前帧栈位置同步执行，直到 prompt / 完成
------------------------------------------------------------------

-- 前向声明
local advance

-- 处理当前步骤；返回挂起描述或 nil（nil 表示已处理完这一步，可继续）。
local function exec_step(ectx, frames)
    local ports = ectx.ports
    local senv = ectx.senv
    local content = ectx.content
    local runtime = ectx.runtime
    local frame = frames[#frames]
    local step = frame.steps[frame.index]
    local segment_id = runtime.segment_id

    if step.kind == "dialogue" then
        local prompt_id = M.prompt_id_for(segment_id, frames)
        runtime.pending = {
            prompt_id = prompt_id,
            kind = "dialogue",
        }
        return {
            status = "prompt",
            prompt = {
                prompt_id = prompt_id,
                kind = "dialogue",
                speaker = M.interpolate(step.speaker, ectx.placeholders),
                text = M.interpolate(step.text, ectx.placeholders),
            },
        }
    elseif step.kind == "choice" then
        local prompt_id = M.prompt_id_for(segment_id, frames)
        runtime.pending = {
            prompt_id = prompt_id,
            kind = "choice",
        }
        local options = {}
        for i, option in ipairs(step.options) do
            options[i] = M.interpolate(option.text, ectx.placeholders)
        end
        return {
            status = "prompt",
            prompt = {
                prompt_id = prompt_id,
                kind = "choice",
                speaker = M.interpolate(step.prompt.speaker, ectx.placeholders),
                text = M.interpolate(step.prompt.text, ectx.placeholders),
                options = options,
            },
        }
    elseif step.kind == "command" then
        local name = step.name
        if runtime.applied_command == true then
            -- 恢复标记消费（2026-11-22 剧情命令恢复批，提交握手）：命令效果已提交但
            -- 事务通知中断时，story 适配层在 runtime 置 applied_command=true（可持久化
            -- 恢复点，随游标一并入档/校验/恢复）——恢复推进（resume）到此命令步时消费
            -- 标记并【跳过重执行】，扣款/领奖恰一次；标记清空后正常执行后续命令。
            -- legacy 适配器 runtime（kernel/story_engine.lua）恒无此键 → 分支不可达，
            -- legacy 行为零变化（共享执行器唯一改动点，ask 授权项）。
            runtime.applied_command = nil
        elseif name == "log" then
            -- 机器只拦 "log"：文本插值后交 on_log 端口（落盘/事件发布归端口实现）。
            ports.on_log(M.interpolate(step.args[1], ectx.placeholders), senv)
        else
            -- 其余命令整支交端口（set_flag/clear_flag/set_time_key/clear_time_key 与
            -- 宿主桥命令；未知命令由端口 fail invalid_argument——加载期已拒绝未知命令，
            -- 到达此处属于内核缺陷或端口装配缺陷）。
            ports.exec_command(name, step.args, senv)
        end
        frame.index = frame.index + 1
        return nil
    elseif step.kind == "branch" then
        local selected_steps, via
        for i, case in ipairs(step.cases) do
            if dispatch_when(ectx, case.when) then
                selected_steps = case.steps
                via = i
                break
            end
        end
        if not selected_steps then
            selected_steps = step.fallback
            via = 0
        end
        frame.index = frame.index + 1
        if selected_steps and #selected_steps > 0 then
            frames[#frames + 1] = { steps = selected_steps, index = 1, via = via }
        end
        return nil
    elseif step.kind == "jump" then
        -- jump 步骤（对齐 C# StoryRunner.cs:164-166 JumpStep 冒泡 + :96-101 换段）。
        -- 加载期校验 target 非空且段存在（content_loader/story_content）；此处为运行期
        -- 防御复查：C# 世界载入 ValidateJumpTargets=false（StoryContentDocumentLoader.cs:14），
        -- 缺段延至运行期失败，这里以 invalid_argument 中断且先于任何状态写入（fail-fast，
        -- 不标记源段完成）。
        local target = step.target
        if not util.is_nonempty_string(target) then
            util.fail("invalid_argument",
                "jump 步骤的 target 必须是非空字符串（内容被篡改或加载器校验缺失）。")
        end
        if not content.story_segments[target] then
            util.fail("invalid_argument", string.format(
                "剧情段「%s」的 jump 目标段「%s」不存在。", tostring(segment_id), tostring(target)))
        end
        -- 跳出段标完成（对齐 SegmentExitedEvent → MarkCompleted + SetLastStory，
        -- StoryService.cs:72-76），随后整帧栈替换进入目标段；后续 prompt_id 与
        -- runtime.segment_id 均为新段 id（存档侧按段校验，零改动）。advance 每轮重取
        -- frames，替换立即生效。
        ports.mark_completed(segment_id, senv)
        runtime.segment_id = target
        runtime.frames = { { steps = content.story_segments[target].steps, index = 1, via = nil } }
        return nil
    end
    -- 未知 kind 在加载期已拒绝。
    util.fail("invalid_argument", "未知剧情步骤类型：" .. tostring(step.kind))
end

-- 同步推进直到挂起或完成；返回 {status="prompt", prompt=...} | {status="completed"}。
advance = function(ectx)
    while true do
        -- 每轮重取 runtime/frames：jump 步骤会在 exec_step 内整栈替换 frames。
        local runtime = ectx.runtime
        if runtime == nil or #runtime.frames == 0 then
            break
        end
        local frames = runtime.frames
        local frame = frames[#frames]
        if frame.index > #frame.steps then
            frames[#frames] = nil -- 帧耗尽，弹栈（不计数：C# foreach 结束返回即弹，无 TryStart）
        else
            -- 步数预算：每步【执行前】检查并计数（对齐 StoryRunner.cs:278-287 TryStart
            -- 先查 >=budget 再自增、:115 每步调用、:18 默认 100_000 的顺序）。
            -- 分支/choice 子帧步骤同样每步一计（C# ExecuteStepsAsync 递归同径）。
            -- 预算不入档：恢复后从 0 重新计数；jump 链 A→B→A 的循环由预算截断
            -- （StoryRunner.cs:92-95 超限中断）。
            local budget = M.MAX_EXECUTED_STEPS
            if ectx.step_budget ~= nil then
                if not util.is_integer(ectx.step_budget) or ectx.step_budget < 1 then
                    util.fail("invalid_argument",
                        "ectx.step_budget 必须是不小于 1 的整数。")
                end
                budget = ectx.step_budget
            end
            if (runtime.executed_steps or 0) >= budget then
                util.fail("story_budget_exceeded", string.format(
                    "剧情步数预算耗尽：预算 %d 步，第 %d 步执行前中断（疑似 jump 循环或内容过长）。",
                    budget, (runtime.executed_steps or 0) + 1))
            end
            runtime.executed_steps = (runtime.executed_steps or 0) + 1
            local suspended = exec_step(ectx, frames)
            if suspended then
                return suspended
            end
        end
    end
    -- 栈空：segment 完成（对齐 C# SegmentExitedEvent → MarkCompleted + SetLastStory）。
    local segment_id = ectx.runtime.segment_id
    ectx.ports.mark_completed(segment_id, ectx.senv)
    ectx.runtime = nil
    return { status = "completed", segment_id = segment_id }
end

------------------------------------------------------------------
-- 对外入口
------------------------------------------------------------------

-- 启动剧情段。返回 {status=..., prompt=...}；段不存在抛 invalid_argument（宿主责任）。
function M.start(ectx, segment_id)
    check_ports(ectx and ectx.ports or nil, "story_machine.start")
    local segment = ectx.content.story_segments[segment_id]
    if not segment then
        util.fail("invalid_argument", string.format("剧情段「%s」不存在。", tostring(segment_id)))
    end
    if ectx.runtime ~= nil then
        -- 忙状态下不应再启动；宿主层已拦截时此处兜底。
        return { status = "blocked", code = "story_busy" }
    end
    ectx.runtime = {
        segment_id = segment_id,
        frames = { { steps = segment.steps, index = 1, via = nil } },
        pending = nil,
    }
    return advance(ectx)
end

-- 回应当前提示。返回 {status=..., prompt=...} 或游戏内拒绝 result。
--   payload: dialogue → nil；choice → 1-based 选项序号。
function M.reply(ectx, prompt_id, payload)
    check_ports(ectx and ectx.ports or nil, "story_machine.reply")
    local runtime = ectx.runtime
    if runtime == nil or runtime.pending == nil then
        return { success = false, code = "not_waiting",
            message = "当前没有待回应的剧情提示。" }
    end
    if type(prompt_id) ~= "string" or prompt_id ~= runtime.pending.prompt_id then
        return { success = false, code = "stale_prompt",
            message = "提示已过期或不匹配（当前待回应提示 ID 不同）。" }
    end
    local frame = runtime.frames[#runtime.frames]
    local step = frame.steps[frame.index]

    if runtime.pending.kind == "choice" then
        local choice_index = payload
        if type(choice_index) ~= "number" or not util.is_integer(choice_index)
            or choice_index < 1 or choice_index > #step.options then
            return { success = false, code = "invalid_choice",
                message = string.format("选项序号无效，应为 1..%d 的整数。", #step.options) }
        end
        local option = step.options[choice_index]
        frame.index = frame.index + 1
        if #option.steps > 0 then
            runtime.frames[#runtime.frames + 1] = { steps = option.steps, index = 1, via = choice_index }
        end
    else
        frame.index = frame.index + 1
    end

    runtime.pending = nil
    local outcome = advance(ectx)
    if outcome.status == "completed" then
        return { success = true, status = "completed", segment_id = outcome.segment_id }
    end
    return { success = true, status = "prompt", prompt = outcome.prompt }
end

-- 推进（供宿主自行组装 ectx 后调用；engine 方法即本函数的转发）。
function M.advance(ectx)
    check_ports(ectx and ectx.ports or nil, "story_machine.advance")
    return advance(ectx)
end

-- machine.new(ports) -> engine：装配五端口并返回携带 advance/start/reply 方法的引擎。
-- 端口经 ectx.ports 分派（合同 §4.1 ectx 枚举含 ports）：适配方把同一 ports 表同时
-- 放入 engine 与 ectx 即可；per-call ectx.ports 也被支持（story.lua 每调用装配端口）。
function M.new(ports)
    check_ports(ports, "story_machine.new")
    local engine = { ports = ports }
    engine.advance = M.advance
    engine.start = M.start
    engine.reply = M.reply
    return engine
end

return M
