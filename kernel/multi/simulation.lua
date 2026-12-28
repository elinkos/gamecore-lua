-- kernel/multi/simulation.lua -- 跨品类通用定步长仿真调度能力（Lua 5.1..5.5 / LuaJIT）。
-- 提供确定性固定步长累积器（防死亡螺旋 max_substeps 钳制）、倍速/暂停控制、
-- 按 (due_tick, -priority, task_id) 确定性排序的一次性与周期定时器，以及完整分节存档。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "simulation"
local DEF_OPT_KEYS = { step_dt = true, max_substeps = true }
local DEFAULT_STEP_DT = 1 / 60
local DEFAULT_MAX_SUBSTEPS = 8

local setup
local M = {}

local function is_finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local MAX_SAFE_INT = 9007199254740991

local function is_finite_int(n)
    return is_finite(n) and math.floor(n) == n and math.abs(n) <= MAX_SAFE_INT
end

local function normalize_opts(options)
    local step_dt = DEFAULT_STEP_DT
    local max_substeps = DEFAULT_MAX_SUBSTEPS
    if options ~= nil then
        if type(options) ~= "table" then
            util.fail("invalid_argument", "simulation.def 需要 options 表或 nil。")
        end
        for k in pairs(options) do
            if not DEF_OPT_KEYS[k] then
                util.fail("invalid_argument", "simulation.def 含未知键：" .. tostring(k))
            end
        end
        if options.step_dt ~= nil then
            if not is_finite(options.step_dt) or options.step_dt <= 0 then
                util.fail("invalid_argument", "simulation options.step_dt 必须是有限正数。")
            end
            step_dt = options.step_dt
        end
        if options.max_substeps ~= nil then
            if not is_finite_int(options.max_substeps) or options.max_substeps < 1 then
                util.fail("invalid_argument", "simulation options.max_substeps 必须是 ≥1 的整数。")
            end
            max_substeps = options.max_substeps
        end
    end
    return { step_dt = step_dt, max_substeps = max_substeps }
end

function M.def(options)
    local opts = normalize_opts(options)
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            return setup(ctx, opts)
        end,
    }
end

setup = function(ctx, opts)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "simulation setup 需要 ctx.state 表。")
    local session = ctx.state

    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end
    sec.tick = 0
    sec.accumulator = 0.0
    sec.time_scale = 1.0
    sec.paused = false
    sec.tasks = {}

    local function data_tbl(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    local handle = {}

    local function arg1(first, second)
        if first == handle then return second end
        return first
    end

    local function arg2(first, second, third)
        if first == handle then return second, third end
        return first, second
    end

    local function arg3(first, second, third, fourth)
        if first == handle then return second, third, fourth end
        return first, second, third
    end

    local function arg4(first, second, third, fourth, fifth)
        if first == handle then return second, third, fourth, fifth end
        return first, second, third, fourth
    end

    function handle.set_time_scale(first, second)
        local scale = arg1(first, second)
        if not is_finite(scale) or scale < 0 then
            util.fail("invalid_argument", "simulation:set_time_scale 需要有限非负数。")
        end
        data_tbl().time_scale = scale
    end

    function handle.set_paused(first, second)
        local paused = arg1(first, second)
        if type(paused) ~= "boolean" then
            util.fail("invalid_argument", "simulation:set_paused 需要 boolean。")
        end
        data_tbl().paused = paused
    end

    local function upsert_task(task_id, delay_ticks, interval_ticks, priority)
        if not util.is_nonempty_string(task_id) then
            util.fail("invalid_argument", "simulation task_id 必须是非空字符串。")
        end
        if not is_finite_int(delay_ticks) or delay_ticks < 0 then
            util.fail("invalid_argument", "simulation delay_ticks 必须是非负整数。")
        end
        if not is_finite_int(interval_ticks) or interval_ticks < 0 then
            util.fail("invalid_argument", "simulation interval_ticks 必须是非负整数。")
        end
        local prio = priority == nil and 0 or priority
        if not is_finite_int(prio) then
            util.fail("invalid_argument", "simulation priority 必须是有限整数。")
        end
        local s = data_tbl()
        s.tasks[task_id] = {
            id = task_id,
            due_tick = s.tick + delay_ticks,
            interval_ticks = interval_ticks,
            priority = prio,
        }
    end

    function handle.schedule_after(first, second, third, fourth)
        local task_id, delay_ticks, prio = arg3(first, second, third, fourth)
        upsert_task(task_id, delay_ticks, 0, prio)
    end

    function handle.schedule_every(first, second, third, fourth, fifth)
        local task_id, delay_ticks, interval_ticks, prio = arg4(first, second, third, fourth, fifth)
        if not is_finite_int(interval_ticks) or interval_ticks < 1 then
            util.fail("invalid_argument", "simulation:schedule_every interval_ticks 必须是 ≥1 的整数。")
        end
        upsert_task(task_id, delay_ticks, interval_ticks, prio)
    end

    function handle.cancel(first, second)
        local task_id = arg1(first, second)
        if not util.is_nonempty_string(task_id) then
            util.fail("invalid_argument", "simulation:cancel task_id 必须是非空字符串。")
        end
        local s = data_tbl()
        local existed = s.tasks[task_id] ~= nil
        s.tasks[task_id] = nil
        return existed
    end

    function handle.step(first, second)
        local dt = arg1(first, second)
        if not is_finite(dt) or dt < 0 then
            util.fail("invalid_argument", "simulation:step(dt) 需要有限非负数。")
        end
        local s = data_tbl()
        if s.paused or s.time_scale == 0 or dt == 0 then
            return { executed_ticks = 0, tick = s.tick, clamped = false, fired_tasks = {} }
        end

        local scaled = dt * s.time_scale
        if not is_finite(scaled) or not is_finite(s.accumulator + scaled) then
            s.accumulator = 0.0
            return { executed_ticks = 0, tick = s.tick, clamped = true, fired_tasks = {} }
        end
        s.accumulator = s.accumulator + scaled
        local executed = 0
        local clamped = false
        local fired_all = {}
        local step_dt = opts.step_dt
        local eps = math.min(1e-12, step_dt * 1e-9)

        while not s.paused and s.time_scale ~= 0 and s.accumulator + eps >= step_dt do
            if executed >= opts.max_substeps then
                s.accumulator = s.accumulator % step_dt
                clamped = true
                break
            end
            s.accumulator = math.max(0.0, s.accumulator - step_dt)
            s.tick = s.tick + 1
            executed = executed + 1
            session_state.publish(session, "simulation_tick", { tick = s.tick })

            if next(s.tasks) ~= nil then
                local due = nil
                for _, task in pairs(s.tasks) do
                    if task.due_tick <= s.tick then
                        if due == nil then due = {} end
                        due[#due + 1] = task
                    end
                end
                if due ~= nil then
                    if #due > 1 then
                        table.sort(due, function(a, b)
                            if a.due_tick ~= b.due_tick then return a.due_tick < b.due_tick end
                            if a.priority ~= b.priority then return a.priority > b.priority end
                            return a.id < b.id
                        end)
                    end
                    for _, task in ipairs(due) do
                        -- 重入保护：回调中若已取消或重排同 ID 任务，跳过旧快照条目
                        if s.tasks[task.id] == task then
                            if task.interval_ticks > 0 then
                                task.due_tick = s.tick + task.interval_ticks
                            else
                                s.tasks[task.id] = nil
                            end
                            fired_all[#fired_all + 1] = { id = task.id, tick = s.tick }
                            session_state.publish(session, "simulation_timer_fired", { task_id = task.id, tick = s.tick })
                        end
                    end
                end
            end
        end

        return {
            executed_ticks = executed,
            tick = s.tick,
            clamped = clamped,
            fired_tasks = fired_all,
        }
    end

    function handle.snapshot()
        local s = data_tbl()
        local list = {}
        for _, task in pairs(s.tasks) do
            list[#list + 1] = {
                id = task.id,
                due_tick = task.due_tick,
                interval_ticks = task.interval_ticks,
                priority = task.priority,
            }
        end
        table.sort(list, function(a, b)
            if a.due_tick ~= b.due_tick then return a.due_tick < b.due_tick end
            return a.id < b.id
        end)
        return {
            tick = s.tick,
            accumulator = s.accumulator,
            time_scale = s.time_scale,
            paused = s.paused,
            step_dt = opts.step_dt,
            max_substeps = opts.max_substeps,
            tasks = list,
        }
    end

    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local s = data_tbl(st)
        local tasks = {}
        for _, task in pairs(s.tasks) do
            tasks[#tasks + 1] = {
                id = task.id,
                due_tick = task.due_tick,
                interval_ticks = task.interval_ticks,
                priority = task.priority,
            }
        end
        table.sort(tasks, function(a, b)
            if a.due_tick ~= b.due_tick then return a.due_tick < b.due_tick end
            return a.id < b.id
        end)
        return {
            tick = s.tick,
            accumulator = s.accumulator,
            time_scale = s.time_scale,
            paused = s.paused,
            tasks = tasks,
        }
    end

    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return "simulation 存档 data 必须是表，实际 " .. type(data) .. "。"
        end
        for k in pairs(data) do
            if k ~= "tick" and k ~= "accumulator" and k ~= "time_scale" and k ~= "paused" and k ~= "tasks" then
                return "simulation 存档含未知键：" .. tostring(k) .. "。"
            end
        end
        if not is_finite_int(data.tick) or data.tick < 0 then
            return "simulation.tick 必须是非负整数。"
        end
        if not is_finite(data.accumulator) or data.accumulator < 0 then
            return "simulation.accumulator 必须是非负有限数。"
        end
        if not is_finite(data.time_scale) or data.time_scale < 0 then
            return "simulation.time_scale 必须是非负有限数。"
        end
        if type(data.paused) ~= "boolean" then
            return "simulation.paused 必须是 boolean。"
        end
        if not util.is_array(data.tasks) then
            return "simulation.tasks 必须是数组。"
        end
        local seen = {}
        for i, item in ipairs(data.tasks) do
            if not util.is_table(item) or not util.is_nonempty_string(item.id) then
                return string.format("simulation.tasks[%d].id 必须是非空字符串。", i)
            end
            for tk in pairs(item) do
                if tk ~= "id" and tk ~= "due_tick" and tk ~= "interval_ticks" and tk ~= "priority" then
                    return string.format("simulation.tasks[%d] 含未知键：%s。", i, tostring(tk))
                end
            end
            if seen[item.id] then
                return string.format("simulation.tasks[%d].id 重复：%s。", i, item.id)
            end
            seen[item.id] = true
            if not is_finite_int(item.due_tick) or item.due_tick < 0
                or not is_finite_int(item.interval_ticks) or item.interval_ticks < 0
                or not is_finite_int(item.priority) then
                return string.format("simulation.tasks[%d] 数值字段非法。", i)
            end
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        st = st or session
        local err = handle.validate(data)
        if err ~= nil then
            util.fail("save_invalid", err)
        end
        local current = data_tbl(st)
        for k in pairs(current) do current[k] = nil end
        current.tick = data.tick
        current.accumulator = data.accumulator
        current.time_scale = data.time_scale
        current.paused = data.paused
        current.tasks = {}
        for _, item in ipairs(data.tasks) do
            current.tasks[item.id] = {
                id = item.id,
                due_tick = item.due_tick,
                interval_ticks = item.interval_ticks,
                priority = item.priority,
            }
        end
    end

    return handle
end

return M
