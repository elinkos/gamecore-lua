-- kernel/story_engine.lua -- 剧情 step 状态机（legacy 端口适配器）。
--
-- 本批合同 .zcode/optional-story-contract.md §4.1/§4.4：机器体 verbatim 提取至
-- kernel/multi/story_machine.lua（仅依赖 kernel.util，RPG 触点收敛为 5 注入端口），
-- 本文件降为 legacy 端口适配器——公共面冻结，签名与语义零变：
--   M.MAX_EXECUTED_STEPS / M.interpolate / M.frames_to_cursor / M.prompt_id_for /
--   M.frames_from_cursor / M.start(engine_ctx, segment_id) / M.reply(engine_ctx, prompt_id, payload)
-- 消费方 kernel/init.lua:223,268-275,364、kernel/save_service.lua:83,255,268、
-- kernel/mud_engine.lua:441 与 606 测试零改动即兼容。
--
-- 适配要点：
--   - engine_ctx.state.runtime 与机器 ectx.runtime 是同一张表（机器独占读写的帧栈/挂起/
--     步数就地变更立即对 legacy 状态可见）；机器对 ectx.runtime 的【赋值】（start 建新表、
--     完成置 nil）由适配器调用后同步回 state.runtime（合同 §A 适配同步点）。
--   - 五端口（senv=engine_ctx.state 原样透传）：evaluate_when=story_predicates.evaluate；
--     eval_expr 返回 false（复刻原 story_predicates.evaluate 对非 pred when 一律为假的
--     语义——legacy 不支持表达式 when，行为零变）；exec_command=原 :201-233 五支
--     （set_flag/clear_flag/log/set_time_key/clear_time_key，log 由机器拦截后实际不可达，
--     分支保留仅为完整复刻）；on_log=state_mod.add_journal(插值后文本)；
--     mark_completed=state_mod.mark_segment_completed。事件仍经 state_mod.publish。
--   - 预算语义原样（每步执行前检查计数、超限 story_budget_exceeded、不入档）。

local util = require("kernel.util")
local state_mod = require("kernel.state")
local time_keys = require("kernel.time_keys")
local story_predicates = require("kernel.story_predicates")
local story_machine = require("kernel.multi.story_machine")

local M = {}

-- 步数预算默认值（对齐 C# StoryRunRequest.MaxExecutedSteps = 100_000，StoryRunner.cs:18）。
-- engine_ctx.step_budget（可选整数 ≥1）可覆盖，仅供宿主/测试调小；init.lua 不注入。
M.MAX_EXECUTED_STEPS = story_machine.MAX_EXECUTED_STEPS

-- 纯函数面直接转发提取机器（interpolate/frames_to_cursor/prompt_id_for/frames_from_cursor
-- 行为逐字节同原实现；错误码与消息原样保留）。
M.interpolate = story_machine.interpolate
M.frames_to_cursor = story_machine.frames_to_cursor
M.prompt_id_for = story_machine.prompt_id_for
M.frames_from_cursor = story_machine.frames_from_cursor

------------------------------------------------------------------
-- legacy 五端口（每次调用装配：set_time_key 分支需闭包 content 做目标段校验）
------------------------------------------------------------------

local function legacy_ports(engine_ctx)
    local content = engine_ctx.content
    local placeholders = engine_ctx.placeholders
    return {
        evaluate_when = function(when, senv)
            -- 分派移入 kernel/story_predicates.lua：has_flag/not_has_flag 严格（仅 boolean
            -- true，StoryStatePredicates.cs:40-47），has_time_key/not_has_time_key 经
            -- time_keys；未知谓词 invalid_argument。MUD 条件不受影响（宽松 state_mod.has_flag）。
            return story_predicates.evaluate(when, senv)
        end,
        eval_expr = function()
            -- legacy 不支持表达式 when：复刻原 story_predicates.evaluate 对
            -- kind~="pred" 一律为假的语义（返回 false 而非 nil——nil 会被机器判为
            -- "不支持"并转 invalid_argument，与原行为不符）。
            return false
        end,
        exec_command = function(name, args, senv)
            -- 原 story_engine.lua:201-233 五支逐字复刻（arg=args[1]）。
            local arg = args[1]
            if name == "set_flag" then
                state_mod.set_flag(senv, arg)
            elseif name == "clear_flag" then
                state_mod.clear_flag(senv, arg)
            elseif name == "log" then
                -- 机器已拦 log 走 on_log 端口；本分支经端口路径不可达，仅为原五支完整复刻保留。
                state_mod.add_journal(senv, story_machine.interpolate(arg, placeholders))
            elseif name == "set_time_key" then
                -- 对齐 C# StoryStateCommands.cs:189-200：先校验 target 段存在（命令层职责，
                -- 模型层不校验），失败即故事运行中断、不写键；通过后写键并【无条件】发布事件。
                -- 期限清扫由宿主驱动（clock_changed/读档），命令收尾不夹带 check_expired（§0.7）。
                local target = args[3] or ""
                if target ~= "" and not content.story_segments[target] then
                    util.fail("invalid_argument", string.format(
                        "set_time_key 的目标剧情段「%s」不存在。", tostring(target)))
                end
                time_keys.set(senv, args[1], args[2], target)
                state_mod.publish(senv, "story_state_changed",
                    { time_key = args[1], set = true })
            elseif name == "clear_time_key" then
                -- 对齐 C# StoryStateCommands.cs:241-250：存在且删除才发事件；不存在无事件、不报错。
                if time_keys.remove(senv, arg) then
                    state_mod.publish(senv, "story_state_changed",
                        { time_key = arg, set = false })
                end
            else
                -- 加载期已拒绝未知命令；到达此处属于内核缺陷。
                util.fail("invalid_argument", "未知剧情命令：" .. tostring(name))
            end
        end,
        mark_completed = function(segment_id, senv)
            state_mod.mark_segment_completed(senv, segment_id)
        end,
        on_log = function(text, senv)
            state_mod.add_journal(senv, text)
        end,
    }
end

-- legacy engine_ctx -> 机器 ectx（runtime 与 state.runtime 同引用；适配器只对【赋值】同步）。
local function legacy_ectx(engine_ctx)
    return {
        runtime = engine_ctx.state.runtime,
        content = engine_ctx.content,
        placeholders = engine_ctx.placeholders,
        ports = legacy_ports(engine_ctx),
        senv = engine_ctx.state,
        step_budget = engine_ctx.step_budget,
    }
end

------------------------------------------------------------------
-- 对外入口（签名与语义零变）
------------------------------------------------------------------

-- 机器调用 + runtime 同步 + 原样重抛。同步必须覆盖【错误路径】：原实现 start 在
-- advance 之前就把 runtime 表写入 state.runtime（"中断不吞运行时"，606 [预算⑰]/[预算⑱]
-- 钉定 story_budget_exceeded 中断后 ctx.state.runtime 非 nil）——机器把新表赋在
-- ectx.runtime 上，适配器经 pcall 保证赋值在重抛前同步回 state.runtime。
-- 错误对象为 {code,message} 表，error(outcome, 0) 原值重抛（零转译零包装）。
local function machine_call(machine_fn, engine_ctx, ...)
    local ectx = legacy_ectx(engine_ctx)
    local ok, outcome = pcall(machine_fn, ectx, ...)
    engine_ctx.state.runtime = ectx.runtime
    if not ok then
        error(outcome, 0)
    end
    return outcome
end

-- 启动剧情段。返回 {status=..., prompt=...}；段不存在抛 invalid_argument（宿主责任）。
function M.start(engine_ctx, segment_id)
    return machine_call(story_machine.start, engine_ctx, segment_id)
end

-- 回应当前提示。返回 {status=..., prompt=...} 或游戏内拒绝 result。
--   payload: dialogue → nil；choice → 1-based 选项序号。
function M.reply(engine_ctx, prompt_id, payload)
    return machine_call(story_machine.reply, engine_ctx, prompt_id, payload)
end

return M
