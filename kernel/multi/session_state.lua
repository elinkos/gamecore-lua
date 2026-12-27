-- kernel/multi/session_state.lua -- 多游戏通用分节会话状态（合同 multi-game-contract.md §3.3）。
-- 与 kernel/state.lua 的单体 RPG 状态并列的通用底座：只承载能力分节 sections、
-- 通用输出缓冲 output 与事件监听 listeners；不携带 clock/journal/flag/story 等 RPG 语义。
-- sections：能力名 -> 能力私有数据表（section_data 懒建）。分节本身不直接存档——
-- 存档数据由各能力 save_data 产出、经 save_sections.export 组包（缺 save_data 时回退为节的深拷贝）。

local util = require("kernel.util")

local M = {}

M.OUTPUT_CAP = 400 -- 通用输出缓冲上限，超出时丢弃最旧行（对齐 kernel/state.lua:11 的 400 行先例）

function M.new()
    return {
        sections = {},  -- 能力名 -> 能力私有数据表（section_data 懒建）
        output = {},    -- 通用显示输出缓冲（不参与存档）
        listeners = {}, -- function(event, payload)
    }
end

function M.on_event(state, fn)
    util.expect(type(fn) == "function", "on_event: 监听器必须是函数。")
    state.listeners[#state.listeners + 1] = fn
    local active = true
    return function()
        if not active then
            return false
        end
        active = false
        for i = #state.listeners, 1, -1 do
            if state.listeners[i] == fn then
                table.remove(state.listeners, i)
                return true
            end
        end
        return false
    end
end

function M.publish(state, event, payload)
    local count = #state.listeners
    if count == 0 then
        return
    end
    local snapshot = {}
    for i = 1, count do
        snapshot[i] = state.listeners[i]
    end
    for i = 1, count do
        snapshot[i](event, payload)
    end
end

-- 取能力私有节数据表：懒建（首次调用建空表，此后返回同一张表），能力独享。
function M.section_data(state, cap_name)
    util.expect(util.is_nonempty_string(cap_name), "section_data: 能力名必须是非空字符串。")
    local data = state.sections[cap_name]
    if data == nil then
        data = {}
        state.sections[cap_name] = data
    end
    return data
end

-- 追加通用输出行，超出 OUTPUT_CAP 丢弃最旧行（对齐 kernel/state.lua:49-56）；不参与存档。
function M.append_output(state, lines)
    for _, line in ipairs(lines) do
        state.output[#state.output + 1] = line
    end
    while #state.output > M.OUTPUT_CAP do
        table.remove(state.output, 1)
    end
end

return M
