-- kernel/mud_engine.lua -- 房间/移动/交互/条件/效果/一次性生命周期。
--
-- 行为对齐原工程：
--   MudCommandService  命令分派、房间视图、移动、look/go/explore、交互候选匹配
--   MudActionRuleService  conditions/effects 评估与应用（条件评估在 kernel/mud_conditions.lua）
--   InteractionLifecycleService  maxExecutions / cooldown / exhaustedBehavior / cooldownBehavior
--   MudCommandParser   分词与别名归一（l→look、move/walk/travel→go、search→explore）
-- 差异：玩家可见文案为中文（见 PLAN §5）；世界区投影（world zone）不在本阶段范围。
--
-- 2026-11-22 委托化改造（optional-mud-contract.md §4.5，行为零变化）：引擎体逐行提取至
-- kernel/multi/mud_machine.lua 为唯一实现（提取而非复制），本文件降为 legacy 端口适配器
-- ——公共面冻结：M.execute/M.execute_action/M.build_room_view/M.ensure_initial_room/
-- M.enter_room 签名与语义零变（engine_ctx={state,content} 现形状），旧 728 测试零改动。
-- 内部以 §4.1 端口闭包适配（append_output/publish/clear_output/flags/journal=state_mod、
-- clock=clock_mod、story=story_engine（run_story_flow :440-457 全语义）、rules=nil——
-- legacy 无 transact 词表），每 engine_ctx 经弱键缓存装配一次。

local util = require("kernel.util")
local clock_mod = require("kernel.clock")
local state_mod = require("kernel.state")
local story_engine = require("kernel.story_engine")
local mud_machine = require("kernel.multi.mud_machine")

local M = {}

------------------------------------------------------------------
-- legacy 端口适配（mud_machine §4.1 端口形状；闭包捕获 state/content/engine_ctx）
------------------------------------------------------------------

local function build_ports(state, content, engine_ctx)
    return {
        append_output = function(lines)
            state_mod.append_output(state, lines)
        end,
        publish = function(event, payload)
            state_mod.publish(state, event, payload)
        end,
        clear_output = function()
            state_mod.clear_output(state)
        end,
        flags = {
            -- 旗标宽松语义（MudActionRuleService.cs:283-291：非布尔视为真、布尔必须
            -- 为 true）经 kernel.state has_flag 实现（合同 §4.1：宽松语义归适配器）。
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
            add = function(text)
                state_mod.add_journal(state, text)
            end,
        },
        clock = {
            slots_per_day = clock_mod.TIME_SLOTS_PER_DAY,
            -- 时辰名（time_slot 条件默认文案，mud_conditions.lua:37-41 逐字保留）。
            slot_names = clock_mod.SLOT_NAMES,
            time_slot = function()
                return state.clock.time_slot
            end,
            absolute_slots = function()
                return clock_mod.absolute_slots(state.clock)
            end,
            advance = function(delta_slots, delta_days)
                -- advance_time 效果原样（mud_engine.lua:414-421）：advance+publish 一次。
                clock_mod.advance_time_slots(state.clock, delta_slots)
                if (delta_days or 0) > 0 then
                    clock_mod.advance_days(state.clock, delta_days)
                end
                state_mod.publish(state, "clock_changed", {})
                return delta_slots + (delta_days or 0) * clock_mod.TIME_SLOTS_PER_DAY
            end,
        },
        story = {
            is_busy = function()
                return state.runtime ~= nil
            end,
            segment_exists = function(segment_id)
                return content.story_segments[segment_id] ~= nil
            end,
            flow_start = function(flow, res)
                if engine_ctx == nil then
                    -- 视图路径（M.build_room_view 无 engine_ctx）不执行剧情流；
                    -- 到达此处属内部缺陷（视图构建只查存在性，不触 flow_start）。
                    util.fail("mud_port_missing",
                        "legacy 视图路径不执行剧情流（flow_start 无 engine_ctx）。")
                end
                -- run_story_flow（mud_engine.lua:440-457 verbatim，全语义随端口迁移）。
                local outcome = story_engine.start(engine_ctx, flow.target_id)
                if outcome.status == "blocked" then
                    return {
                        success = false,
                        outcome = "blocked",
                        message = "剧情已在进行中。",
                        lines = { "剧情已在进行中。" },
                        code = outcome.code or "story_busy",
                    }
                end
                res.story = {
                    segment_id = flow.target_id,
                    status = outcome.status,
                    prompt = outcome.prompt,
                }
                if outcome.prompt then
                    state_mod.publish(state, "story_prompt", { prompt = outcome.prompt })
                end
                if outcome.status == "completed" then
                    res.lines[#res.lines + 1] = string.format("剧情完成：%s", flow.target_id)
                end
                return nil
            end,
        },
        -- legacy 无资源效果（transact 为 multi 新词表，mud_content 使能门对 legacy 不传）。
        rules = nil,
    }
end

-- engine_ctx -> { ectx, machine } 弱键缓存：每引擎装配一次（ectx.state=state.mud 节、
-- options.initial_room_id=content.config.initial_mud_room_id——机器经 options 读初始
-- 房间，语义与原 :711 一致）。会话弃置随 engine_ctx 可回收。
local adapter_cache = setmetatable({}, { __mode = "k" })

local function adapter_for(engine_ctx)
    local adapted = adapter_cache[engine_ctx]
    if adapted == nil then
        local ports = build_ports(engine_ctx.state, engine_ctx.content, engine_ctx)
        adapted = {
            ectx = {
                state = engine_ctx.state.mud,
                content = engine_ctx.content,
                ports = ports,
                options = { initial_room_id = engine_ctx.content.config.initial_mud_room_id },
            },
            machine = mud_machine.new(ports),
        }
        adapter_cache[engine_ctx] = adapted
    end
    return adapted
end

------------------------------------------------------------------
-- 公共面冻结（签名与语义零变，委托 mud_machine）
------------------------------------------------------------------

function M.execute(engine_ctx, raw_line)
    local adapted = adapter_for(engine_ctx)
    return adapted.machine.execute(adapted.ectx, raw_line)
end

function M.execute_action(engine_ctx, action_id)
    local adapted = adapter_for(engine_ctx)
    return adapted.machine.execute_action(adapted.ectx, action_id)
end

-- 冻结签名（state, content, room_id）——无 engine_ctx（init.lua:210 调用形状）：
-- 视图构建只读（条件评估/生命周期/flow 目标存在性），story 端口 flow_start 不会被
-- 触达（防御兜底见 build_ports）。
function M.build_room_view(state, content, room_id)
    local ports = build_ports(state, content, nil)
    local machine = mud_machine.new(ports)
    return machine.build_room_view({
        state = state.mud,
        content = content,
        ports = ports,
        options = { initial_room_id = content.config.initial_mud_room_id },
    }, room_id)
end

function M.ensure_initial_room(engine_ctx)
    local adapted = adapter_for(engine_ctx)
    return adapted.machine.ensure_initial_room(adapted.ectx)
end

function M.enter_room(engine_ctx, room_id)
    local adapted = adapter_for(engine_ctx)
    return adapted.machine.enter_room(adapted.ectx, room_id)
end

return M
