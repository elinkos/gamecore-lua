-- kernel/common/calendar.lua -- 纯日历算术单源（逻辑时钟共用底层，零依赖纯库）。
-- 合同：.zcode/optional-time-contract.md §2（任务 A 独占；反分叉单源）。
-- 12 时辰/日、30 日/月、12 月/年；起始于 1年1月1日·辰时（chen）。
-- 行为对齐原工程 src/Game.Core/Model/ClockState.cs：AdvanceTimeSlots 的跨日进位算法一致。
--
-- 定位：kernel/clock.lua:9-107 的常量与纯算术逐行提取单源——legacy kernel/clock.lua
-- 与 kernel/multi/clock.lua 两侧统一经此模块，禁止复制两份算术长期分叉。
-- 零 require（连 kernel.util 也不 require，先例 kernel.common.expr 零依赖纯库——
-- kernel/multi/story.lua:12-13）：校验与错误消息留在各包装层（kernel/clock.lua 的
-- save_invalid/invalid_argument、kernel/multi/clock.lua 的 invalid_argument），本模块
-- 只做常量与算术——amount/字段不合法时行为未定义，调用方必须先自行校验
-- （两侧包装层入口均已校验）。
-- 时辰名 zi..hai/子..亥属传统日历数据（合同 §2.2/§7.5 允许）；游戏专名禁止进入
-- 本模块（§7.5 专名禁令全文见合同）。
--
-- 冻结导出面（§2.2，与 clock.lua 逐一同型，不新增不改型）：
--   常量 TIME_SLOTS_PER_DAY / DAYS_PER_MONTH / MONTHS_PER_YEAR / DAYS_PER_YEAR /
--        SLOT_NAMES / SLOT_NAMES_CN / SLOT_INDEX / DEFAULT_START_SLOT
--   函数   total_days / absolute_slots / set_total_days / advance_days /
--          advance_time_slots / advance_years / slot_name / slot_name_cn

local M = {}

M.TIME_SLOTS_PER_DAY = 12
M.DAYS_PER_MONTH = 30
M.MONTHS_PER_YEAR = 12
M.DAYS_PER_YEAR = M.DAYS_PER_MONTH * M.MONTHS_PER_YEAR

-- 时辰名称（索引 = 时辰序号 + 1）
M.SLOT_NAMES = { "zi", "chou", "yin", "mao", "chen", "si", "wu", "wei", "shen", "you", "xu", "hai" }
M.SLOT_NAMES_CN = { "子", "丑", "寅", "卯", "辰", "巳", "午", "未", "申", "酉", "戌", "亥" }

M.SLOT_INDEX = {}
for i, name in ipairs(M.SLOT_NAMES) do
    M.SLOT_INDEX[name] = i - 1
end

M.DEFAULT_START_SLOT = M.SLOT_INDEX.chen -- C# ClockState 默认 TimeSlot.Chen

function M.total_days(clock)
    return (clock.year - 1) * M.DAYS_PER_YEAR + (clock.month - 1) * M.DAYS_PER_MONTH + clock.day - 1
end

-- 绝对时辰序号：生命周期冷却比较用（对齐 InteractionLifecycleService.ToAbsoluteSlot）。
function M.absolute_slots(clock)
    return M.total_days(clock) * M.TIME_SLOTS_PER_DAY + clock.time_slot
end

function M.slot_name(clock)
    return M.SLOT_NAMES[clock.time_slot + 1]
end

function M.slot_name_cn(clock)
    return M.SLOT_NAMES_CN[clock.time_slot + 1]
end

-- 总天数 → 年/月/日分解（clock.lua:75-80 原局部助手升为公共单源）。
function M.set_total_days(clock, total_days)
    clock.year = math.floor(total_days / M.DAYS_PER_YEAR) + 1
    local day_of_year = total_days % M.DAYS_PER_YEAR
    clock.month = math.floor(day_of_year / M.DAYS_PER_MONTH) + 1
    clock.day = day_of_year % M.DAYS_PER_MONTH + 1
end

function M.advance_days(clock, amount)
    M.set_total_days(clock, M.total_days(clock) + amount)
end

-- 对齐 C#：AdvanceTimeSlots(slot+amount)，跨日进位后再 AdvanceDays。
-- （elapsed_days ≤ 0 时不调 advance_days——与 clock.lua:97-99 同构。）
function M.advance_time_slots(clock, amount)
    local total_slots = clock.time_slot + amount
    local elapsed_days = math.floor(total_slots / M.TIME_SLOTS_PER_DAY)
    clock.time_slot = total_slots % M.TIME_SLOTS_PER_DAY
    if elapsed_days > 0 then
        M.advance_days(clock, elapsed_days)
    end
end

function M.advance_years(clock, amount)
    M.advance_days(clock, amount * M.DAYS_PER_YEAR)
end

return M
