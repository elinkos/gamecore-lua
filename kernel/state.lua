-- kernel/state.lua -- 会话运行状态。
-- 每个引擎实例持有一份；不与内容仓储互相持有（内容只读，状态可变）。
-- 对齐原工程 GameState 的相关子集：Clock / Story(variables+completed+last+time_keys) /
-- MudSession / InteractionState / Journal；output 缓冲对齐 MudSession.AppendOutput /
-- ClearOutput（不参与存档）。

local clock_mod = require("kernel.clock")

local M = {}

M.OUTPUT_CAP = 400 -- 输出缓冲上限，超出时丢弃最旧行（防止长会话无界增长）

function M.new(elapsed_years)
    local clock = clock_mod.new()
    if elapsed_years and elapsed_years > 0 then
        clock_mod.advance_years(clock, elapsed_years)
    end
    local state = {
        clock = clock,
        story = {
            variables = {},      -- name -> boolean | number | string（set_flag 置 boolean true）
            completed = {},      -- segment_id -> true
            last_story_id = nil,
            time_keys = {},      -- time_key -> 条目表（key/started_at/limit_days/deadline_at/target_story_id）
        },
        mud = {
            current_room_id = nil,
            interactions = {},   -- "mud:room|interactable" -> 执行次数
            cooldowns = {},      -- action_key -> 下次可用绝对时辰
        },
        journal = {},            -- {year,month,day,time_slot,text}
        output = {},             -- 显示输出缓冲（不参与存档）
        runtime = nil,           -- 剧情运行时（story_engine 管理），非 nil 即忙
        listeners = {},          -- function(event, payload)
    }
    return state
end

function M.on_event(state, fn)
    state.listeners[#state.listeners + 1] = fn
end

function M.publish(state, event, payload)
    for _, fn in ipairs(state.listeners) do
        fn(event, payload)
    end
end

function M.append_output(state, lines)
    for _, line in ipairs(lines) do
        state.output[#state.output + 1] = line
    end
    while #state.output > M.OUTPUT_CAP do
        table.remove(state.output, 1)
    end
end

function M.clear_output(state)
    for i = #state.output, 1, -1 do
        state.output[i] = nil
    end
end

-- 日志条目携带发生时刻快照（对齐 C# Journal.Append(clock, text)）。
function M.add_journal(state, text)
    local rec = clock_mod.record(state.clock)
    local entry = {
        year = rec.year,
        month = rec.month,
        day = rec.day,
        time_slot = rec.time_slot,
        text = text,
    }
    state.journal[#state.journal + 1] = entry
    M.publish(state, "journal_changed", { entry = entry })
    return entry
end

-- 剧情标记语义对齐 MudActionRuleService.HasStoryFlag：
-- 非布尔值视为真；布尔值必须为 true。
function M.has_flag(state, flag_id)
    local value = state.story.variables[flag_id]
    if value == nil then
        return false
    end
    if type(value) == "boolean" then
        return value
    end
    return true
end

function M.set_flag(state, flag_id)
    state.story.variables[flag_id] = true
    M.publish(state, "story_state_changed", { flag = flag_id, set = true })
end

function M.clear_flag(state, flag_id)
    if state.story.variables[flag_id] ~= nil then
        state.story.variables[flag_id] = nil
        M.publish(state, "story_state_changed", { flag = flag_id, set = false })
        return true
    end
    return false
end

function M.mark_segment_completed(state, segment_id)
    state.story.completed[segment_id] = true
    state.story.last_story_id = segment_id
    M.publish(state, "story_state_changed", { segment_completed = segment_id })
end

return M
