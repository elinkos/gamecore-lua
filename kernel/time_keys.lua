-- kernel/time_keys.lua -- 限时剧情 time_keys：运行态、清扫确认、存档转换。
--
-- 对齐原工程（行号为本轮实读核对）：
--   src/Game.Core/Model/StoryState.cs:70-91      SetTimeKey：started_at=当前时钟快照；
--                                                deadline=快照副本 AdvanceDays（整日推进、时辰不变）；
--                                                同 key 整体替换（:89）
--   src/Game.Core/Model/StoryState.cs:93-103     RemoveTimeKey / HasTimeKey（布尔返回）
--   src/Game.Core/Model/StoryState.cs:124-137    ToRecord：导出按 Key Ordinal 排序
--   src/Game.Core/Model/StoryState.cs:40         Restore 对缺省 TimeKeys 的 `?? []` 兼容（nil→空映射）
--   src/Game.Application/StoryTimeKeyExpirationService.cs:22-53  CheckExpired：current 严格 > deadline
--                                                （总时辰数比较，:70-71）；先 deadline 总时辰数再 Key
--                                                Ordinal 排序（:27-28）；无目标键就地删除、有目标键
--                                                只返回可重复；删过 ≥1 键恰发一次事件（:48-51）
--   src/Game.Application/StoryTimeKeyExpirationService.cs:55-68  Acknowledge：key 存在 + target 逐字节
--                                                相等 + DeadlineAt 四字段全等 → 删除 + 发事件
--   src/Game.Application/StoryTimeKeyExpirationService.cs:73-85  GetTotalTimeSlots（total_days*12+时辰）
--   src/Game.Core/Model/ClockState.cs:54-63      AdvanceDays（只加整日、时辰保留）
--   src/Game.Core/Persistence/StoryStateRecord.cs:11-16  StoryTimeKeyRecord（存档条目字段）
--
-- 分层（合同 lua-rpg/.zcode/timekeys-contract.md §0.2/§2/§4）：set/remove/has 自身不发事件；
-- check_expired/acknowledge 删除时发布 "story_state_changed"。target 的内容存在性校验属
-- 命令执行层（story_engine，任务 C）与恢复校验层（save_service，任务 B），本模块不做。

local util = require("kernel.util")
local clock_mod = require("kernel.clock")
local state_mod = require("kernel.state")

local M = {}

------------------------------------------------------------------
-- 内部工具
------------------------------------------------------------------

-- C# string.IsNullOrWhiteSpace 等价（§0.5 无目标键判定：空白 target 一律就地删除）。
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

local function get_clock(state)
    if type(state) ~= "table" or type(state.clock) ~= "table" then
        util.fail("invalid_argument", "state.clock 必须是表。")
    end
    return state.clock
end

local function get_time_keys_map(state)
    if type(state) ~= "table" or type(state.story) ~= "table"
        or type(state.story.time_keys) ~= "table" then
        util.fail("invalid_argument", "state.story.time_keys 必须是表。")
    end
    return state.story.time_keys
end

local function check_key(key)
    if not util.is_nonempty_string(key) then
        util.fail("invalid_argument", "time key 必须是非空字符串，实际 " .. show(key) .. "。")
    end
end

------------------------------------------------------------------
-- 运行态操作（对齐 StoryState.cs:70-103；错误码 invalid_argument）
------------------------------------------------------------------

-- deadline 在快照副本上整日推进（对齐 C# ClockState.Restore(startedAt)+AdvanceDays），
-- 不改动活时钟；同 key 整体替换；自身不发事件（事件由命令层发，合同 §3.1）。
function M.set(state, key, limit_days, target_story_id)
    check_key(key)
    if not util.is_integer(limit_days) or limit_days < 1 then
        util.fail("invalid_argument", "limit_days 必须是 ≥1 的整数，实际 " .. show(limit_days) .. "。")
    end
    if type(target_story_id) ~= "string" then
        target_story_id = "" -- 合同 §2：非字符串按空串处理
    end
    local clock = get_clock(state)
    local map = get_time_keys_map(state)
    local started_at = clock_mod.record(clock)
    local deadline_at = clock_mod.from_record(started_at) -- 独立副本表
    clock_mod.advance_days(deadline_at, limit_days)
    local entry = {
        key = key,
        started_at = started_at,
        limit_days = limit_days,
        deadline_at = deadline_at,
        target_story_id = target_story_id,
    }
    map[key] = entry -- 同 key 整体替换（StoryState.cs:89）
    return entry
end

function M.remove(state, key)
    check_key(key)
    local map = get_time_keys_map(state)
    if map[key] == nil then
        return false
    end
    map[key] = nil
    return true
end

function M.has(state, key)
    check_key(key)
    return get_time_keys_map(state)[key] ~= nil
end

------------------------------------------------------------------
-- 清扫与确认（对齐 StoryTimeKeyExpirationService.cs:22-68）
------------------------------------------------------------------

-- 过期判定：current 总时辰数严格 > deadline（clock_mod.absolute_slots 同型公式）。
-- 排序先 deadline 总时辰数升序、再 key 字节序；无目标键就地删除，有目标键只入返回
-- 数组（可重复返回）。删过 ≥1 键恰发一次 "story_state_changed" {cleared={key 字节序}}。
function M.check_expired(state)
    local clock = get_clock(state)
    local map = get_time_keys_map(state)
    local current_slots = clock_mod.absolute_slots(clock)
    local expired = {}
    for _, entry in pairs(map) do
        if current_slots > clock_mod.absolute_slots(entry.deadline_at) then
            expired[#expired + 1] = entry
        end
    end
    table.sort(expired, function(a, b)
        local da = clock_mod.absolute_slots(a.deadline_at)
        local db = clock_mod.absolute_slots(b.deadline_at)
        if da ~= db then
            return da < db
        end
        return a.key < b.key -- Lua 字符串 < 即字节序（对齐 Ordinal）
    end)
    local results = {}
    local cleared = {}
    for _, entry in ipairs(expired) do
        if is_blank(entry.target_story_id) then
            map[entry.key] = nil
            cleared[#cleared + 1] = entry.key
        else
            results[#results + 1] = {
                key = entry.key,
                target_story_id = entry.target_story_id,
                deadline_at = clock_mod.record(entry.deadline_at),
            }
        end
    end
    if #cleared > 0 then
        table.sort(cleared) -- cleared 按 key 字节序（合同 §2）
        state_mod.publish(state, "story_state_changed", { cleared = cleared })
    end
    return results
end

-- expired 为 check_expired 返回的条目表：key 存在 + target 逐字节相等 + deadline_at
-- 四字段全等 → 删除并发布 {time_key=key, set=false}，返回 true；否则 false 不动状态。
-- 重设同 key 新期限后旧确认失效（StoryServiceTests.cs:543-558）。
function M.acknowledge(state, expired)
    local map = get_time_keys_map(state)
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
    state_mod.publish(state, "story_state_changed", { time_key = expired.key, set = false })
    return true
end

------------------------------------------------------------------
-- 存档转换（供任务 B 调用；错误码 save_invalid，消息含条目下标与字段名）
------------------------------------------------------------------

-- 时钟字段范围与 clock_mod.from_record 同规则（合同 §1.2）；消息带条目下标与字段路径。
local function check_clock_field(value, path, min, max)
    if not util.is_integer(value) or value < min or value > max then
        local range = max == math.huge and string.format("≥%d", min)
            or string.format("%d..%d", min, max)
        util.fail("save_invalid",
            string.format("%s 必须是 %s 的整数，实际 %s。", path, range, show(value)))
    end
end

local function validate_clock_record(record, index, field)
    local base = string.format("story.time_keys[%d].%s", index, field)
    if type(record) ~= "table" then
        util.fail("save_invalid", string.format("%s 必须是表，实际 %s。", base, show(record)))
    end
    check_clock_field(record.year, base .. ".year", 1, math.huge)
    check_clock_field(record.month, base .. ".month", 1, clock_mod.MONTHS_PER_YEAR)
    check_clock_field(record.day, base .. ".day", 1, clock_mod.DAYS_PER_MONTH)
    check_clock_field(record.time_slot, base .. ".time_slot", 0, clock_mod.TIME_SLOTS_PER_DAY - 1)
end

-- §1.1 映射 → §1.2 数组，按 key 字节序排序（对齐 StoryState.cs:134-137 Ordinal）。
function M.entries_to_record(time_keys_map)
    if type(time_keys_map) ~= "table" then
        util.fail("invalid_argument", "time_keys_map 必须是表，实际 " .. type(time_keys_map) .. "。")
    end
    local keys = {}
    for key, _ in pairs(time_keys_map) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    local list = {}
    for _, key in ipairs(keys) do
        local entry = time_keys_map[key]
        list[#list + 1] = {
            key = entry.key,
            started_at = clock_mod.record(entry.started_at),
            limit_days = entry.limit_days,
            deadline_at = clock_mod.record(entry.deadline_at),
            target_story_id = entry.target_story_id,
        }
    end
    return list
end

-- §1.2 数组 → §1.1 映射。list 为 nil → 空映射（可选字段兼容，StoryState.cs:40 `?? []`）。
-- 逐条校验：key 非空字符串、limit_days 整数≥1、started_at/deadline_at 四字段范围、
-- target_story_id 必须是字符串（可空串）、key 重复拒绝；不重算 deadline（C# Restore
-- 信任存档字段，StoryState.cs:171-183）。
function M.entries_from_record(list)
    if list == nil then
        return {}
    end
    if type(list) ~= "table" or not util.is_array(list) then
        util.fail("save_invalid", "story.time_keys 必须是数组，实际 " .. type(list) .. "。")
    end
    local map = {}
    for index, item in ipairs(list) do
        if type(item) ~= "table" then
            util.fail("save_invalid", string.format(
                "story.time_keys[%d] 必须是表，实际 %s。", index, show(item)))
        end
        if not util.is_nonempty_string(item.key) then
            util.fail("save_invalid", string.format(
                "story.time_keys[%d].key 必须是非空字符串，实际 %s。", index, show(item.key)))
        end
        if not util.is_integer(item.limit_days) or item.limit_days < 1 then
            util.fail("save_invalid", string.format(
                "story.time_keys[%d].limit_days 必须是 ≥1 的整数，实际 %s。", index, show(item.limit_days)))
        end
        validate_clock_record(item.started_at, index, "started_at")
        validate_clock_record(item.deadline_at, index, "deadline_at")
        if type(item.target_story_id) ~= "string" then
            util.fail("save_invalid", string.format(
                "story.time_keys[%d].target_story_id 必须是字符串（可空串），实际 %s。",
                index, show(item.target_story_id)))
        end
        if map[item.key] ~= nil then
            util.fail("save_invalid", string.format(
                "story.time_keys[%d].key 重复：%s。", index, show(item.key)))
        end
        map[item.key] = {
            key = item.key,
            started_at = clock_mod.record(item.started_at),
            limit_days = item.limit_days,
            deadline_at = clock_mod.record(item.deadline_at),
            target_story_id = item.target_story_id,
        }
    end
    return map
end

return M
