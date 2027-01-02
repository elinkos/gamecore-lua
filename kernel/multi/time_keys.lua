-- kernel/multi/time_keys.lua -- 可选限时剧情 time_keys 能力（合同 .zcode/optional-time-contract.md §4/§5/§6.2/§7）。
-- 能力形状：def(options) -> { name="time_keys", version=1, requires={"clock"}, setup }。
-- requires={"clock"} 显式依赖（ask 硬要求）：缺注册即 unknown_capability（capability.lua:93-95）；
-- setup 经 ctx.capability("clock") 取时钟 handle 并闭包捕获（setup_order 保证 clock 先行，
-- capability.lua:128-175；存档回填序同理 save_sections.lua:65-109）。
--
-- 运行态/清扫/确认/存档转换语义逐条对齐 kernel/time_keys.lua（反分叉：对齐而非重写变体）：
--   kernel/time_keys.lua:80-102  set（started_at=时钟快照；deadline=快照独立副本整日推进、
--                                时辰不变；同 key 整体替换；自身不发事件）
--   kernel/time_keys.lua:104-117 remove/has（布尔返回，不发事件）
--   kernel/time_keys.lua:126-163 check_expired（current 总时辰数严格 > deadline；先 deadline
--                                总时辰数升序再 key 字节序；空白 target 就地删除、有目标键只
--                                返回可重复；删过 ≥1 键恰发一次 story_state_changed {cleared=…}）
--   kernel/time_keys.lua:168-191 acknowledge（key 存在 + target 逐字节相等 + deadline_at
--                                四字段全等 → 删除并发布 {time_key,set=false}；重设同 key 后旧确认失效）
--   kernel/time_keys.lua:219-240 entries_view（key 字节序数组）
--   kernel/time_keys.lua:246-287 validate/load_data 转换规则（nil→空映射兼容；逐条校验含
--                                条目下标与字段路径；不重算 deadline——存档字段信任，C# Restore 同径）
-- 时钟运算【全部】经 clock 能力冻结面（合同 §3.2：snapshot/from_record/advance_days_copy/
-- absolute_slots），本文件不 require kernel.common.calendar/kernel.clock/kernel.time_keys（§4.4）。
-- target 的内容存在性校验归 story 桥命令层（timekeys-contract §0.2；合同 §8.2），本能力不做。
--
-- 分层（timekeys-contract §0.2/§2；合同 §6.2）：set/remove/has 自身不发事件；
-- check_expired/acknowledge 删除时经 session_state.publish 发布 "story_state_changed"。
-- validate/load_data 零发布零副作用（§7.6：publish 为同步直调无抑制开关，恢复期间
-- 监听器不得被提前触发）。
--
-- 存档（合同 §5）：节名=能力名 "time_keys"，节持 key→entry 映射，entry 形状=time_keys.lua:93-99
-- （key/started_at/limit_days/deadline_at/target_story_id；started_at/deadline_at 为四字段记录）。
-- save_data 产出 entries_view 同型数组（key 字节序）；restore 先整节深拷贝替换再回调
-- load_data 重建映射（save_sections.lua:246-254），本能力不别名持有入参外对象（§5.3）。
--
-- require 白名单（§4.4 冻结）：kernel.util、kernel.multi.session_state。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "time_keys"

local M = {}

------------------------------------------------------------------
-- 内部工具（对齐 kernel/time_keys.lua:35-72）
------------------------------------------------------------------

-- C# string.IsNullOrWhiteSpace 等价（无目标键判定：空白 target 一律就地删除）。
local function is_blank(value)
    if value == nil then
        return true
    end
    if type(value) ~= "string" then
        return false
    end
    return string.match(value, "^%s*$") ~= nil
end

-- 错误消息中的实际值展示（字符串加引号，保证空串可见）。
local function show(value)
    if type(value) == "string" then
        return string.format("%q", value)
    end
    return tostring(value)
end

local function check_key(key)
    if not util.is_nonempty_string(key) then
        util.fail("invalid_argument", "time key 必须是非空字符串，实际 " .. show(key) .. "。")
    end
end

-- 四字段记录拷贝（恰四字段，规范化多余键；对齐 clock_mod.record 拷贝语义）。
-- 数据搬运而非算术——日历算术全部经 clock 能力冻结面（§3.2/§4.3）。
local function copy_record(record)
    return {
        year = record.year,
        month = record.month,
        day = record.day,
        time_slot = record.time_slot,
    }
end

------------------------------------------------------------------
-- 存档校验（对齐 kernel/time_keys.lua:198-216 与 :246-287，错误以消息串返回，
-- 由 save_sections 转 save_invalid——save_sections.lua:220-226；story.lua validate 先例）
------------------------------------------------------------------

-- 时钟字段范围与 clock 能力 from_record 同规则（clock.lua:42-56；合同 §3.2）。
-- 消息带条目下标与字段路径（逐字对齐 time_keys.lua:198-205）。
local function check_clock_field(value, path, min, max)
    if not util.is_integer(value) or value < min or value > max then
        local range = max == math.huge and string.format("≥%d", min)
            or string.format("%d..%d", min, max)
        return string.format("%s 必须是 %s 的整数，实际 %s。", path, range, show(value))
    end
    return nil
end

-- 范围边界字面量：既有冻结日历常量（clock.lua:9-12 的 12 时辰/日、30 日/月、12 月/年）。
-- §4.4 禁 require calendar/clock，此处仅承载校验边界字面量——非算术复制（总时辰数、
-- 整日推进等算术全部经 clock 能力面）。
local MONTHS_PER_YEAR = 12
local DAYS_PER_MONTH = 30
local TIME_SLOTS_PER_DAY = 12

local function check_clock_record(record, index, field)
    local base = string.format("story.time_keys[%d].%s", index, field)
    if type(record) ~= "table" then
        return string.format("%s 必须是表，实际 %s。", base, show(record))
    end
    return check_clock_field(record.year, base .. ".year", 1, math.huge)
        or check_clock_field(record.month, base .. ".month", 1, MONTHS_PER_YEAR)
        or check_clock_field(record.day, base .. ".day", 1, DAYS_PER_MONTH)
        or check_clock_field(record.time_slot, base .. ".time_slot", 0, TIME_SLOTS_PER_DAY - 1)
end

-- entries_from_record 规则（time_keys.lua:246-287）逐条对齐，首个违规即返回消息：
-- nil→合法（空映射兼容，:247-249 的 `?? []` 语义）；非数组/条目非表/key 非空串/
-- limit_days 整数≥1/started_at·deadline_at 四字段范围/target_story_id 字符串（可空串）/
-- key 重复；不重算 deadline（:244-245，信任存档字段）。
local function check_entries(list)
    if list == nil then
        return nil
    end
    if type(list) ~= "table" or not util.is_array(list) then
        return string.format("story.time_keys 必须是数组，实际 %s。", type(list))
    end
    local seen = {}
    for index, item in ipairs(list) do
        if type(item) ~= "table" then
            return string.format("story.time_keys[%d] 必须是表，实际 %s。", index, show(item))
        end
        if not util.is_nonempty_string(item.key) then
            return string.format("story.time_keys[%d].key 必须是非空字符串，实际 %s。", index, show(item.key))
        end
        if not util.is_integer(item.limit_days) or item.limit_days < 1 then
            return string.format("story.time_keys[%d].limit_days 必须是 ≥1 的整数，实际 %s。",
                index, show(item.limit_days))
        end
        local message = check_clock_record(item.started_at, index, "started_at")
            or check_clock_record(item.deadline_at, index, "deadline_at")
        if message ~= nil then
            return message
        end
        if type(item.target_story_id) ~= "string" then
            return string.format("story.time_keys[%d].target_story_id 必须是字符串（可空串），实际 %s。",
                index, show(item.target_story_id))
        end
        if seen[item.key] ~= nil then
            return string.format("story.time_keys[%d].key 重复：%s。", index, show(item.key))
        end
        seen[item.key] = true
    end
    return nil
end

-- §1.2 数组 → key→entry 映射（仅对已通过 check_entries 的数据调用）；
-- 记录逐字段重建，不别名持有入参对象（§5.3），不重算 deadline。
local function map_from_record(list)
    if list == nil then
        return {} -- nil→空映射兼容（time_keys.lua:247-249）
    end
    local map = {}
    for _, item in ipairs(list) do
        map[item.key] = {
            key = item.key,
            started_at = copy_record(item.started_at),
            limit_days = item.limit_days,
            deadline_at = copy_record(item.deadline_at),
            target_story_id = item.target_story_id,
        }
    end
    return map
end

-- key→entry 映射 → key 字节序数组（entries_to_record 同型，time_keys.lua:219-240）。
-- 记录逐字段深拷贝，导出自持（save_sections.lua:126-131 深拷贝兜底之外的本层保证）。
local function entries_view_from(map)
    local keys = {}
    for key, _ in pairs(map) do
        keys[#keys + 1] = key
    end
    table.sort(keys) -- Lua 字符串 < 即字节序（对齐 time_keys.lua:142/227）
    local list = {}
    for _, key in ipairs(keys) do
        local entry = map[key]
        list[#list + 1] = {
            key = entry.key,
            started_at = copy_record(entry.started_at),
            limit_days = entry.limit_days,
            deadline_at = copy_record(entry.deadline_at),
            target_story_id = entry.target_story_id,
        }
    end
    return list
end

------------------------------------------------------------------
-- def 与 setup
------------------------------------------------------------------

-- 前向声明：setup 在 M.def 之后定义（def 返回的闭包捕获本局部，story.lua:108-110 先例）。
local setup

-- def(options)：options 仅接受 nil 或空表（合同 §4.1，同 §3.1 口径）——本能力无内容依赖
-- （target 存在性校验归 story 桥），故无任何配置项。
function M.def(options)
    if options ~= nil and (type(options) ~= "table" or next(options) ~= nil) then
        util.fail("invalid_argument",
            "time_keys.def options 仅接受 nil 或空表（本批不支持任何配置；"
                .. "target 内容存在性校验归 story 桥命令层）。")
    end

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "clock" }, -- 显式依赖：缺注册即 unknown_capability（capability.lua:93-95）
        setup = function(ctx)
            return setup(ctx)
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx) -> handle
------------------------------------------------------------------

function setup(ctx)
    util.expect(util.is_table(ctx), "time_keys setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "time_keys setup：ctx.state 应为会话状态表。")
    -- clock handle 闭包捕获（setup_order 保证 clock 先行；缺注册/未完成 setup 时
    -- ctx.capability 抛 unknown_capability——game.lua:105-111）。
    local clock = ctx.capability("clock")
    local session = ctx.state

    -- 能力私有节：key→entry 映射（节本身即映射）。每次访问经 section_data 现取，
    -- 不闭包捕获节表——save_sections.restore 会整节替换表（save_sections.lua:246-254），
    -- story.lua:475 先例同径。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    local function map_data(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    local function publish(event, payload)
        session_state.publish(session, event, payload)
    end

    ------------------------------------------------------------------
    -- handle（调用约定归一：冒号/点号均支持，story.lua:497-511 先例）
    ------------------------------------------------------------------

    local handle = {}

    local function arg1(first, second)
        if first == handle then
            return second
        end
        return first
    end

    ------------------------------------------------------------------
    -- 运行态（对齐 kernel/time_keys.lua:80-117；错误码 invalid_argument）
    ------------------------------------------------------------------

    -- set(key, limit_days, target_story_id)：started_at=时钟快照；deadline=快照独立副本
    -- 经 advance_days_copy 整日推进（时辰不变，对齐 time_keys.lua:90-92 经 clock 面）；
    -- 同 key 整体替换；自身不发事件（timekeys-contract §0.2/§2；合同 §6.2）。
    -- 返回 entry 深拷贝（值对齐 time_keys.lua:101 的返回；不外借内部可变状态）。
    function handle.set(first, second, third, fourth)
        local key, limit_days, target_story_id
        if first == handle then
            key, limit_days, target_story_id = second, third, fourth
        else
            key, limit_days, target_story_id = first, second, third
        end
        check_key(key)
        if not util.is_integer(limit_days) or limit_days < 1 then
            util.fail("invalid_argument", "limit_days 必须是 ≥1 的整数，实际 " .. show(limit_days) .. "。")
        end
        if type(target_story_id) ~= "string" then
            target_story_id = "" -- 合同 §2：非字符串按空串处理（time_keys.lua:85-87）
        end
        local map = map_data()
        local started_at = clock.snapshot()
        local deadline_at = clock.advance_days_copy(clock.from_record(started_at), limit_days)
        local entry = {
            key = key,
            started_at = started_at,
            limit_days = limit_days,
            deadline_at = deadline_at,
            target_story_id = target_story_id,
        }
        map[key] = entry -- 同 key 整体替换（time_keys.lua:100）
        return util.deepcopy(entry)
    end

    function handle.remove(first, second)
        local key = arg1(first, second)
        check_key(key)
        local map = map_data()
        if map[key] == nil then
            return false
        end
        map[key] = nil
        return true
    end

    function handle.has(first, second)
        local key = arg1(first, second)
        check_key(key)
        return map_data()[key] ~= nil
    end

    ------------------------------------------------------------------
    -- 清扫与确认（对齐 kernel/time_keys.lua:126-191；时钟比较只经 clock 面）
    ------------------------------------------------------------------

    -- current 总时辰数严格 > deadline（time_keys.lua:132）；排序先 deadline 总时辰数
    -- 升序再 key 字节序（:136-143）；空白 target（is_blank）就地删除，有目标条目返回
    -- {key, target_story_id, deadline_at=记录} 数组（可重复返回，:144-157）；删过 ≥1 键
    -- 恰发一次 "story_state_changed" {cleared=key 字节序数组}（:158-161）。
    function handle.check_expired()
        local map = map_data()
        local current_slots = clock.absolute_slots(clock.snapshot())
        local expired = {}
        for _, entry in pairs(map) do
            if current_slots > clock.absolute_slots(entry.deadline_at) then
                expired[#expired + 1] = entry
            end
        end
        table.sort(expired, function(a, b)
            local da = clock.absolute_slots(a.deadline_at)
            local db = clock.absolute_slots(b.deadline_at)
            if da ~= db then
                return da < db
            end
            return a.key < b.key -- Lua 字符串 < 即字节序（对齐 Ordinal，time_keys.lua:142）
        end)
        local results = {}
        local cleared = {}
        for _, entry in ipairs(expired) do
            if is_blank(entry.target_story_id) then
                map[entry.key] = nil -- 空白 target 就地删除（time_keys.lua:147-150）
                cleared[#cleared + 1] = entry.key
            else
                results[#results + 1] = {
                    key = entry.key,
                    target_story_id = entry.target_story_id,
                    deadline_at = copy_record(entry.deadline_at),
                }
            end
        end
        if #cleared > 0 then
            table.sort(cleared) -- cleared 按 key 字节序（合同 §2）
            publish("story_state_changed", { cleared = cleared })
        end
        return results
    end

    -- expired 为 check_expired 返回的条目表：key 存在 + target 逐字节相等 + deadline_at
    -- 四字段全等 → 删除并发布 {time_key=key, set=false}，返回 true；否则 false 不动状态。
    -- 重设同 key 新期限后旧确认失效（time_keys.lua:167 注释语义）。
    function handle.acknowledge(first, second)
        local expired = arg1(first, second)
        local map = map_data()
        if type(expired) ~= "table" then
            return false
        end
        local current = map[expired.key]
        if current == nil then
            return false
        end
        if current.target_story_id ~= expired.target_story_id then
            return false
        end
        local deadline = expired.deadline_at
        if type(deadline) ~= "table"
            or current.deadline_at.year ~= deadline.year
            or current.deadline_at.month ~= deadline.month
            or current.deadline_at.day ~= deadline.day
            or current.deadline_at.time_slot ~= deadline.time_slot then
            return false
        end
        map[expired.key] = nil
        publish("story_state_changed", { time_key = expired.key, set = false })
        return true
    end

    ------------------------------------------------------------------
    -- 视图与存档回调（save_sections 冻结机制自动调用；点/冒号调用均支持）
    ------------------------------------------------------------------

    -- entries_view()：key 字节序数组（entries_to_record 同型，time_keys.lua:219-240）。
    function handle.entries_view()
        return entries_view_from(map_data())
    end

    -- 导出：entries_view 同型数组（合同 §4.3/§5.1；save_sections.lua:127 dot 调用传 state）。
    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        return entries_view_from(map_data(st))
    end

    -- 存档数据校验（逐条返回消息串；save_sections 转 save_invalid——save_sections.lua:220-226；
    -- 合法返回 nil）。规则=entries_from_record（不重算 deadline）；nil→合法（空映射兼容，
    -- 空映射语义由 load_data 承担，合同 §4.3）。content 无用（无内容依赖，§4.1）。
    function handle.validate(first, second)
        local data = arg1(first, second)
        return check_entries(data)
    end

    -- 对账重建（save_sections.lua:253 dot 调用传 (state, data)——冻结口径；game.lua:280-284
    -- 保证 data 为独立深拷贝）：按 entries_from_record 同规则重建映射并整体替换节内容。
    -- 【零发布零副作用】（合同 §6.2/§7.6）：不 advance、不发事件、不触 clock 面；
    -- 校验不过抛 save_invalid（消息同 validate），由 save_sections 整体回滚重抛。
    -- 调用归一：点号 load_data(state, data) 显式 state；冒号 load_data(data)/load_data()
    -- 回落 setup 捕获的 session（story.lua load_data 点/冒号同径先例）。
    function handle.load_data(first, second)
        local st = session
        local data = second
        if first ~= handle then
            st = first or session -- 点号调用：首参为显式 state
        end
        local message = check_entries(data)
        if message ~= nil then
            util.fail("save_invalid", message)
        end
        local current = session_state.section_data(st, CAP_NAME)
        local map = map_from_record(data)
        for key in pairs(current) do
            current[key] = nil
        end
        for key, entry in pairs(map) do
            current[key] = entry
        end
    end

    return handle
end

return M
