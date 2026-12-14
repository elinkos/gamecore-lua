-- kernel/mud_conditions.lua -- MUD 交互对象/出口条件评估（纯读状态）。
--
-- 自 kernel/mud_engine.lua 原内联 evaluate_condition 原样迁出（MudActionRuleService
-- .EvaluateCondition 的语义子集）；拆独立模块是因为出口（MudRoomDefinition.cs:43 出口带
-- Conditions）与交互对象共用本评估路径：房间视图行动先条件后目标房间存在性
-- （MudCommandService.cs:449-461）、Go 条件不满足即 Blocked（:763-771）。
--
-- 旗标宽松语义（MudActionRuleService.cs:283-291）：非布尔值视为真、布尔必须为 true——
-- 经 kernel.state 的 has_flag 实现；严格版仅用于剧情谓词层（kernel/story_predicates.lua，
-- 契约 §2.1），MUD 侧保持宽松不动。
-- 本模块只读状态评估，不发事件、不写状态。
--
-- 2026-11-22 委托化改造（optional-mud-contract.md §4.5，行为零变化）：evaluate/
-- evaluate_all 实现随引擎体迁至 kernel/multi/mud_machine.lua 条件面（mud_conditions.lua
-- :20-59 verbatim），本文件降为 legacy 端口适配器——M.evaluate(state, cond)/
-- M.evaluate_all(state, conditions) 签名与语义零变（state 为全局 legacy 状态），评估
-- 经机器 condition_reason（端口闭包：flags.has=state_mod.has_flag 宽松语义、clock=
-- state.clock；条件面纯读，append_output/publish/journal 等必选端口以 no-op 满足
-- mud_machine.new 形状校验、不被条件评估触达），按 state 弱键缓存装配。

local clock_mod = require("kernel.clock")
local state_mod = require("kernel.state")
local mud_machine = require("kernel.multi.mud_machine")

local M = {}

-- state -> { ports, machine } 弱键缓存：每状态装配一次（条件评估纯读零副作用，
-- set/clear 端口不会被条件面触达，以真实实现挂载保持形状诚实）。
local adapter_cache = setmetatable({}, { __mode = "k" })

local function adapter_for(state)
    local adapted = adapter_cache[state]
    if adapted == nil then
        local ports = {
            append_output = function() end,
            publish = function() end,
            flags = {
                has = function(id)
                    return state_mod.has_flag(state, id)
                end,
                set = function(id)
                    state_mod.set_flag(state, id)
                end,
                clear = function(id)
                    state_mod.clear_flag(state, id)
                end,
            },
            journal = {
                add = function() end,
            },
            clock = {
                slots_per_day = clock_mod.TIME_SLOTS_PER_DAY,
                slot_names = clock_mod.SLOT_NAMES,
                time_slot = function()
                    return state.clock.time_slot
                end,
                absolute_slots = function()
                    return clock_mod.absolute_slots(state.clock)
                end,
                advance = function() end,
            },
        }
        adapted = {
            ectx = { ports = ports },
            machine = mud_machine.new(ports),
        }
        adapter_cache[state] = adapted
    end
    return adapted
end

-- 评估单个条件：满足 → nil；不满足 → 拦截理由（条件 message 优先，否则按类型给默认文案；
-- 未知类型在加载期已拒绝——此处为防御兜底）。
function M.evaluate(state, cond)
    local adapted = adapter_for(state)
    return adapted.machine.condition_reason(adapted.ectx, { cond })
end

-- 按序评估一组条件：全满足或 conditions 为空表/nil → nil；否则返回首个失败 reason。
function M.evaluate_all(state, conditions)
    local adapted = adapter_for(state)
    return adapted.machine.condition_reason(adapted.ectx, conditions)
end

return M
