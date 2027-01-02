-- kernel/clock.lua -- 逻辑时钟。
-- 12 时辰/日、30 日/月、12 月/年，起始于 江湖一年一月一日·辰时（chen）。
-- 行为对齐原工程 src/Game.Core/Model/ClockState.cs：AdvanceTimeSlots 的跨日进位算法一致。
--
-- 2026-11-22 委托化改造（optional-time-contract.md §2.3，行为零变化）：常量与算术
-- 单源委托 kernel/common/calendar.lua（反分叉，§2）；本文件保留公共函数集合、逐字段校验
-- 与全部错误消息（save_invalid/invalid_argument）逐字不变，legacy 消费方（state/
-- time_keys/mud_engine/init/save_service/content_loader）零改动。

local util = require("kernel.util")
local calendar = require("kernel.common.calendar")

local M = {}

-- 常量与时辰名数据单源 calendar（clock.lua:9-23 → calendar §2.2 冻结面；只读共享）。
M.TIME_SLOTS_PER_DAY = calendar.TIME_SLOTS_PER_DAY
M.DAYS_PER_MONTH = calendar.DAYS_PER_MONTH
M.MONTHS_PER_YEAR = calendar.MONTHS_PER_YEAR
M.DAYS_PER_YEAR = calendar.DAYS_PER_YEAR

-- 时辰名称（索引 = 时辰序号 + 1）
M.SLOT_NAMES = calendar.SLOT_NAMES
M.SLOT_NAMES_CN = calendar.SLOT_NAMES_CN
M.SLOT_INDEX = calendar.SLOT_INDEX

local DEFAULT_START_SLOT = calendar.DEFAULT_START_SLOT -- C# ClockState 默认 TimeSlot.Chen

local function check_int_range(value, name, min, max)
    if not util.is_integer(value) or value < min or value > max then
        local range = max == math.huge and string.format("≥%d", min)
            or string.format("%d..%d", min, max)
        util.fail("save_invalid", string.format("clock.%s 必须是 %s 的整数，实际 %s。",
            name, range, tostring(value)))
    end
end

function M.new()
    return {
        year = 1,
        month = 1,
        day = 1,
        time_slot = DEFAULT_START_SLOT,
    }
end

-- 从存档记录恢复，逐字段范围校验（对齐 ClockState.Restore 的参数校验）。
function M.from_record(record)
    if type(record) ~= "table" then
        util.fail("save_invalid", "clock 记录必须是表。")
    end
    check_int_range(record.year, "year", 1, math.huge)
    check_int_range(record.month, "month", 1, M.MONTHS_PER_YEAR)
    check_int_range(record.day, "day", 1, M.DAYS_PER_MONTH)
    check_int_range(record.time_slot, "time_slot", 0, M.TIME_SLOTS_PER_DAY - 1)
    return {
        year = record.year,
        month = record.month,
        day = record.day,
        time_slot = record.time_slot,
    }
end

function M.total_days(clock)
    return calendar.total_days(clock)
end

-- 绝对时辰序号：生命周期冷却比较用（对齐 InteractionLifecycleService.ToAbsoluteSlot）。
function M.absolute_slots(clock)
    return calendar.absolute_slots(clock)
end

function M.slot_name(clock)
    return calendar.slot_name(clock)
end

function M.slot_name_cn(clock)
    return calendar.slot_name_cn(clock)
end

function M.advance_days(clock, amount)
    if not util.is_integer(amount) or amount < 0 then
        util.fail("invalid_argument", "advance_days 需要非负整数。")
    end
    calendar.advance_days(clock, amount)
end

-- 对齐 C#：AdvanceTimeSlots(slot+amount)，跨日进位后再 AdvanceDays。
function M.advance_time_slots(clock, amount)
    if not util.is_integer(amount) or amount < 0 then
        util.fail("invalid_argument", "advance_time_slots 需要非负整数。")
    end
    calendar.advance_time_slots(clock, amount)
end

function M.advance_years(clock, amount)
    if not util.is_integer(amount) or amount < 0 then
        util.fail("invalid_argument", "advance_years 需要非负整数。")
    end
    calendar.advance_years(clock, amount)
end

function M.record(clock)
    return {
        year = clock.year,
        month = clock.month,
        day = clock.day,
        time_slot = clock.time_slot,
    }
end

-- 展示用视图（不参与存档）。
function M.view(clock)
    return {
        year = clock.year,
        month = clock.month,
        day = clock.day,
        time_slot = clock.time_slot,
        time_slot_name = M.slot_name(clock),
        time_slot_name_cn = M.slot_name_cn(clock),
        total_days = M.total_days(clock),
        absolute_slots = M.absolute_slots(clock),
    }
end

return M
