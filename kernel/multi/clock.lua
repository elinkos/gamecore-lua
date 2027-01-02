-- kernel/multi/clock.lua -- 可选 clock 能力（合同 .zcode/optional-time-contract.md §3/§5.1/§6.1/§7）。
-- 把逻辑时钟接入 kernel/multi 通用底座为可选能力：name="clock"、version=1、requires={}
-- （可单独运行，无 story/MUD/resources）。日历结构（12 时辰/日、30 日/月、12 月/年）与
-- 起始时刻（1年1月1日·辰时）为既有冻结语义（kernel/clock.lua:9-12/32-39），def 拒绝
-- 一切 options——宿主需非默认起点时在 setup 后显式调 advance_years/advance_days
-- （会发布事件，§3.1）。
--
-- 会话态：私有节 "clock"（session_state.section_data）持活时钟四字段记录
-- {year,month,day,time_slot}，setup 时置 calendar 默认；模块级零可变共享状态
-- （会话态只在节内）。日历算术全部委托 kernel/common/calendar.lua（§2 单源），本文件
-- 零算术复制、不 require kernel.clock。
--
-- handle 冻结面（§3.2；任务 B time_keys 只许消费此面，§9）：
--   纯离线零事件：snapshot（四字段深拷贝）/view（clock.lua:119-130 同型展示视图）/
--     from_record（逐字段范围同 clock.lua:42-56，违规 fail save_invalid；独立拷贝）/
--     advance_days_copy（副本上整日推进、时辰不变，供 time_keys 期限计算——
--     time_keys.lua:90-92 对应面） / absolute_slots（clock.lua:63-65 公式）。
--     record 入参与 from_record 同规则校验（防垃圾期限入档）。
--   活时钟变更（仅此三入口）：advance_days/advance_time_slots/advance_years——
--     校验 amount（整数≥0，消息对齐 clock.lua:82-107）→ 经 calendar 变更节内活时钟
--     → 每次成功调用恰发布一次 "clock_changed" {}（载荷空表，amount=0 亦发布一次，
--     对齐 mud_engine.lua:420 效果层口径：先变更后发布）。
--   存档（save_sections 组包，节名=能力名、节 version=1，§5.1）：
--     save_data(state) → 四字段记录拷贝；validate(data, content) → 非表/缺字段/
--     范围违规/含未知键 → 返回坏档消息串（save_sections.lua:220-226 转 save_invalid），
--     合法返回 nil；load_data(state, data) → 以 data 深拷贝整体替换节内容。
--     【validate/load_data 零发布零副作用零 advance——§7.6：publish 为同步直调无
--     抑制开关（session_state.lua:25-29），恢复期间监听器不得被提前触发】。
--   签名口径：save_sections 以 handle.save_data(state)/handle.validate(data,content)/
--     handle.load_data(state,data) 点号调用（save_sections.lua:127/221/253；
--     game.lua:279-284 对 load_data 另传深拷贝）；冒号调用同支持（story.lua:499-511
--     先例）。
--
-- require 白名单（§3.3 冻结）：kernel.util、kernel.multi.session_state、kernel.common.calendar
-- （§2 授权新纯库，先例 kernel.common.expr——story.lua:12-13）。禁止 require kernel.clock 与
-- 其余 legacy 模块（十键守卫 test_multi_game_integration.lua:31-36 不变）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local calendar = require("kernel.common.calendar")

local CAP_NAME = "clock"

local NO_OPTIONS_MESSAGE = "本批不支持任何配置（日历结构与起始时刻为既有冻结语义）。"

-- 存档四字段白名单（validate 未知键拒绝）。from_record 不拒多余键——clock.lua:42-56
-- 只拷贝四字段，多余键拒绝仅属存档严格面（§3.2）。
local SAVE_FIELDS = { year = true, month = true, day = true, time_slot = true }

local M = {}

------------------------------------------------------------------
-- 记录校验（消息对齐 clock.lua:27-29 风格；from_record/离线面/存档 validate 共用）
------------------------------------------------------------------

-- 实际值文本（save_sections.lua:30-32 同型）。
local function actual(value)
    return type(value) == "string" and string.format("「%s」", value) or tostring(value)
end

-- 四字段范围校验，返回坏档消息（nil=合法）。字段顺序与 clock.lua:46-49 同序
-- （year/month/day/time_slot）；缺字段以「实际 nil」呈现在范围消息内；不拒多余键。
-- year 上界同 clock.lua:46（math.huge，消息渲染同 legacy）。
local function record_message(record)
    if type(record) ~= "table" then
        return "clock 记录必须是表。"
    end
    local fields = {
        { name = "year", value = record.year, min = 1, max = math.huge },
        { name = "month", value = record.month, min = 1, max = calendar.MONTHS_PER_YEAR },
        { name = "day", value = record.day, min = 1, max = calendar.DAYS_PER_MONTH },
        { name = "time_slot", value = record.time_slot,
          min = 0, max = calendar.TIME_SLOTS_PER_DAY - 1 },
    }
    for _, field in ipairs(fields) do
        if not util.is_integer(field.value) or field.value < field.min or field.value > field.max then
            local range = field.max == math.huge and string.format("≥%d", field.min)
                or string.format("%d..%d", field.min, field.max)
            return string.format("clock.%s 必须是 %s 的整数，实际 %s。",
                field.name, range, tostring(field.value))
        end
    end
    return nil
end

-- 存档未知键检查：键按（类型名, tostring）字节序扫描，报告首个未知键（确定性）。
local function unknown_key_message(data)
    local keys = {}
    for key in pairs(data) do
        keys[#keys + 1] = key
    end
    table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        if ta ~= tb then
            return ta < tb
        end
        return tostring(a) < tostring(b)
    end)
    for _, key in ipairs(keys) do
        if not SAVE_FIELDS[key] then
            return string.format("clock 存档含未知键：%s。", actual(key))
        end
    end
    return nil
end

------------------------------------------------------------------
-- setup(ctx) -> handle
------------------------------------------------------------------

local function setup(ctx)
    util.expect(util.is_table(ctx), "clock setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "clock setup：ctx.state 应为会话状态表。")
    local state = ctx.state

    -- 节 "clock" 持活时钟四字段记录；setup 置 calendar 默认（clock.lua:32-39 等价）。
    local section = session_state.section_data(state, CAP_NAME)
    section.year = 1
    section.month = 1
    section.day = 1
    section.time_slot = calendar.DEFAULT_START_SLOT

    local handle = {}

    -- 调用约定归一：冒号/点号均支持（story.lua:499-511 先例；save_sections 为点号）。
    local function arg1(first, second)
        if first == handle then
            return second
        end
        return first
    end

    local function arg2(first, second, third)
        if first == handle then
            return second, third
        end
        return first, second
    end

    ------------------------------------------------------------------
    -- 纯离线面（零事件；§6.1）
    ------------------------------------------------------------------

    -- 活时钟四字段记录深拷贝（clock.lua:109-116 record 同型；宿主只读）。
    function handle.snapshot()
        local section = session_state.section_data(state, CAP_NAME)
        return {
            year = section.year,
            month = section.month,
            day = section.day,
            time_slot = section.time_slot,
        }
    end

    -- 展示视图（clock.lua:119-130 同型，含 slot 名与 total/absolute；深拷贝）。
    function handle.view()
        local section = session_state.section_data(state, CAP_NAME)
        return {
            year = section.year,
            month = section.month,
            day = section.day,
            time_slot = section.time_slot,
            time_slot_name = calendar.slot_name(section),
            time_slot_name_cn = calendar.slot_name_cn(section),
            total_days = calendar.total_days(section),
            absolute_slots = calendar.absolute_slots(section),
        }
    end

    -- 校验并返回独立记录拷贝（四字段范围同 clock.lua:42-56，违规 fail save_invalid，
    -- 消息对齐 clock.lua:27-29 风格）。纯离线构造，不发布事件、不触活时钟。
    function handle.from_record(first, second)
        local record = arg1(first, second)
        local message = record_message(record)
        if message ~= nil then
            util.fail("save_invalid", message)
        end
        return {
            year = record.year,
            month = record.month,
            day = record.day,
            time_slot = record.time_slot,
        }
    end

    -- 副本整日推进（时辰不变，clock.lua:82-87 语义；time_keys.lua:90-92 对应面）。
    -- 入参不改、不发布事件；amount 非法 fail invalid_argument（消息与 legacy
    -- advance_days 面一致）；record 与 from_record 同规则校验（save_invalid）。
    function handle.advance_days_copy(first, second, third)
        local record, amount = arg2(first, second, third)
        if not util.is_integer(amount) or amount < 0 then
            util.fail("invalid_argument", "advance_days 需要非负整数。")
        end
        local message = record_message(record)
        if message ~= nil then
            util.fail("save_invalid", message)
        end
        local copy = {
            year = record.year,
            month = record.month,
            day = record.day,
            time_slot = record.time_slot,
        }
        calendar.advance_days(copy, amount)
        return copy
    end

    -- 绝对时辰序号（clock.lua:63-65 公式）。纯离线数值，零事件。
    function handle.absolute_slots(first, second)
        local record = arg1(first, second)
        local message = record_message(record)
        if message ~= nil then
            util.fail("save_invalid", message)
        end
        return calendar.absolute_slots(record)
    end

    ------------------------------------------------------------------
    -- 活时钟变更（仅此三入口；每次成功恰发布一次 "clock_changed" {}，§6.1）
    ------------------------------------------------------------------

    local function advance_live(name, calendar_fn, amount)
        if not util.is_integer(amount) or amount < 0 then
            util.fail("invalid_argument", name .. " 需要非负整数。")
        end
        local section = session_state.section_data(state, CAP_NAME)
        calendar_fn(section, amount)
        session_state.publish(state, "clock_changed", {})
    end

    function handle.advance_days(first, second)
        advance_live("advance_days", calendar.advance_days, arg1(first, second))
    end

    function handle.advance_time_slots(first, second)
        advance_live("advance_time_slots", calendar.advance_time_slots, arg1(first, second))
    end

    function handle.advance_years(first, second)
        advance_live("advance_years", calendar.advance_years, arg1(first, second))
    end

    ------------------------------------------------------------------
    -- 存档回调（save_sections 冻结机制自动调用；点/冒号调用均支持）
    ------------------------------------------------------------------

    -- 四字段记录拷贝（save_sections.lua:131 另做深拷贝兜底）。
    function handle.save_data(first, second)
        local st = arg1(first, second) or state
        local section = session_state.section_data(st, CAP_NAME)
        return {
            year = section.year,
            month = section.month,
            day = section.day,
            time_slot = section.time_slot,
        }
    end

    -- 存档校验（§7.6 零发布零副作用）：非表 → 含未知键 → 缺字段/范围违规，
    -- 逐条返回坏档消息（save_sections 转 save_invalid），合法返回 nil。
    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return string.format("clock 存档 data 必须是表，实际 %s。", type(data))
        end
        local unknown = unknown_key_message(data)
        if unknown ~= nil then
            return unknown
        end
        return record_message(data)
    end

    -- 以 data 深拷贝整体替换节内容（§7.6 零发布零副作用零 advance）。四字段全为
    -- 标量，逐字段拷贝即深拷贝；先清节再回填保证"整体替换"（不留恢复前旧键）。
    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        st = st or state
        local fresh = util.deepcopy(data)
        local section = session_state.section_data(st, CAP_NAME)
        for key in pairs(section) do
            section[key] = nil
        end
        section.year = fresh.year
        section.month = fresh.month
        section.day = fresh.day
        section.time_slot = fresh.time_slot
    end

    return handle
end

------------------------------------------------------------------
-- def 工厂（§3.1：options 仅接受 nil 或空表）
------------------------------------------------------------------

function M.def(options)
    if options ~= nil and (type(options) ~= "table" or next(options) ~= nil) then
        util.fail("invalid_argument", NO_OPTIONS_MESSAGE)
    end
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = setup,
    }
end

return M
