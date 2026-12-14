-- kernel/save_service.lua -- 存档导出与恢复校验。
--
-- 原则（PLAN §6）：存档只含稳定 ID 与原始类型字段；不序列化引擎对象/函数/coroutine；
-- 剧情运行时只存 segment id + 游标 + pending，恢复时按内容重建帧栈并重算 prompt_id 校验。
-- 恢复失败抛 { code="save_invalid", message=... }（对齐 C# RestoreState 的异常式契约校验）。
-- 引用完整性：story.completed / story.last_story_id 的段 id、journal 快照的时钟字段
-- （year≥1、1≤month≤12、1≤day≤30、0≤time_slot≤11）与 story_runtime.segment_id 同契约，
-- 未知段/越界快照一律 save_invalid（2026-11-20 补齐，对齐 PLAN §6 恢复校验清单）。
-- time_keys（2026-11-21，合同 timekeys-contract.md §3.3）：导出为按 key 字节序的数组
-- （对齐 C# StoryState.cs:134-137 Ordinal）；恢复为可选字段——同版本缺字段恢复空集
-- （对齐 StoryState.cs:40 `?? []`），有字段则逐条全量校验（time_keys.entries_from_record），
-- 并对非空 target_story_id 补段引用完整性校验（本仓更严方向，C# Restore 不校验，
-- 先例同上文 completed/last_story_id）。

local util = require("kernel.util")
local clock_mod = require("kernel.clock")
local story_engine = require("kernel.story_engine")
local time_keys = require("kernel.time_keys")

local M = {}

-- 版本策略（合同 timekeys-contract.md §3.3，以 C# 既有规则为准）：
-- C# SaveGame.CurrentVersion=46 且 MinimumMigratableVersion=CurrentVersion、迁移链为空
-- （SaveGame.cs:44-54、SaveMigration.cs:66-107）→ 版本不等于当前即整体拒绝、无迁移；
-- TimeKeys 是 StoryStateRecord 的可选字段（StoryStateRecord.cs:9 默认 null），可选字段
-- 不触发版本变化（StoryState.cs:40 `?? []` 同版本缺字段恢复空集）。因此本仓 M.VERSION
-- 保持 1 不变：version≠1 继续整体拒绝（无迁移链），同版本缺 time_keys 字段的旧档
-- 向后兼容恢复为空集；禁止升版本拒绝旧档、禁止新增迁移、禁止版本号变化。
M.VERSION = 1

------------------------------------------------------------------
-- 导出
------------------------------------------------------------------

function M.export(state)
    local record = {
        version = M.VERSION,
        game_id = nil, -- 由 init.lua 填充（来自内容配置）
        clock = clock_mod.record(state.clock),
        mud = {
            current_room_id = state.mud.current_room_id,
            interactions = {},
            cooldowns = {},
        },
        story = {
            variables = {},
            completed = {},
            last_story_id = state.story.last_story_id,
            -- 合同 §3.3：time_keys 按 key 字节序数组导出（entries_to_record）。
            -- `or {}` 仅防御 state.story 尚无 time_keys 字段的过渡状态（state.lua 初始
            -- 表补 time_keys={} 后恒为非 nil），对正常状态与冻结写法完全等价。
            time_keys = time_keys.entries_to_record(state.story.time_keys or {}),
        },
        journal = {},
        story_runtime = nil,
    }

    for key, count in pairs(state.mud.interactions) do
        record.mud.interactions[key] = count
    end
    for key, at in pairs(state.mud.cooldowns) do
        record.mud.cooldowns[key] = at
    end
    for name, value in pairs(state.story.variables) do
        record.story.variables[name] = value
    end
    for segment_id, flag in pairs(state.story.completed) do
        if flag then
            record.story.completed[segment_id] = true
        end
    end
    for _, entry in ipairs(state.journal) do
        record.journal[#record.journal + 1] = {
            year = entry.year, month = entry.month, day = entry.day,
            time_slot = entry.time_slot, text = entry.text,
        }
    end

    if state.runtime ~= nil then
        local runtime = state.runtime
        record.story_runtime = {
            segment_id = runtime.segment_id,
            cursor = story_engine.frames_to_cursor(runtime.frames),
            pending = runtime.pending and {
                prompt_id = runtime.pending.prompt_id,
                kind = runtime.pending.kind,
            } or nil,
        }
    end

    return record
end

------------------------------------------------------------------
-- 校验工具
------------------------------------------------------------------

local function invalid(message)
    util.fail("save_invalid", message)
end

local function check_variables(variables)
    if type(variables) ~= "table" then
        invalid("story.variables 必须是对象。")
    end
    for name, value in pairs(variables) do
        if type(name) ~= "string" or name == "" then
            invalid("story.variables 键必须是非空字符串。")
        end
        local t = type(value)
        if t ~= "boolean" and t ~= "number" and t ~= "string" then
            invalid(string.format("story.variables[\"%s\"] 值类型必须为 boolean/number/string，实际 %s。",
                name, t))
        end
    end
end

-- 剧情段引用校验（对齐 2026-11-20 审查补齐，同 story_runtime.segment_id 的契约）：
-- completed 的每个键必须存在于 content.story_segments，未知段 id 拒绝。
local function check_completed(completed, content)
    if type(completed) ~= "table" then
        invalid("story.completed 必须是对象。")
    end
    for segment_id, flag in pairs(completed) do
        if type(segment_id) ~= "string" or segment_id == "" then
            invalid("story.completed 键必须是非空字符串。")
        end
        if flag ~= true then
            invalid(string.format("story.completed[\"%s\"] 必须为 true。", segment_id))
        end
        if not content.story_segments[segment_id] then
            invalid(string.format("story.completed[\"%s\"] 引用的剧情段在内容中不存在。",
                segment_id))
        end
    end
end

-- 交互键引用完整性校验（对齐 2026-11-19 审查修复）：解析 room+interactable 并确认
-- 均存在于当前内容。这不是反作弊签名——只保证键引用的房间/交互对象真实存在，
-- 合法已执行键（哪怕对应交互无 execution 策略）一律放行。
local function check_interaction_key(content, key)
    local room_id, inter_id = key:match("^mud:(.+)|(.+)$")
    if not room_id or room_id == "" or not inter_id or inter_id == "" then
        invalid(string.format("mud 键「%s」不符合 mud:<room>|<interactable> 格式。",
            tostring(key)))
    end
    local room = content.mud_rooms[room_id]
    if not room then
        invalid(string.format("mud 键「%s」引用的房间「%s」在当前内容中不存在。",
            tostring(key), room_id))
    end
    for _, interactable in ipairs(room.interactables) do
        if interactable.id == inter_id then
            return
        end
    end
    invalid(string.format("mud 键「%s」引用的交互对象「%s」在房间「%s」中不存在。",
        tostring(key), inter_id, room_id))
end

local function check_interactions(interactions, content)
    if type(interactions) ~= "table" then
        invalid("mud.interactions 必须是对象（缺失不允许，防止状态静默重置）。")
    end
    for key, count in pairs(interactions) do
        if type(key) ~= "string" or not key:match("^mud:.+|.+$") then
            invalid(string.format("mud.interactions 键「%s」不符合 mud:<room>|<interactable> 格式。",
                tostring(key)))
        end
        if not util.is_integer(count) or count < 0 then
            invalid(string.format("mud.interactions[\"%s\"] 必须是非负整数。", key))
        end
        check_interaction_key(content, key)
    end
end

local function check_cooldowns(cooldowns, content)
    if type(cooldowns) ~= "table" then
        invalid("mud.cooldowns 必须是对象（缺失不允许，防止状态静默重置）。")
    end
    for key, at in pairs(cooldowns) do
        if type(key) ~= "string" or not key:match("^mud:.+|.+$") then
            invalid(string.format("mud.cooldowns 键「%s」不符合 mud:<room>|<interactable> 格式。",
                tostring(key)))
        end
        if not util.is_integer(at) or at < 0 then
            invalid(string.format("mud.cooldowns[\"%s\"] 必须是非负整数。", key))
        end
        check_interaction_key(content, key)
    end
end

-- journal 快照时钟字段与主时钟同规则校验（对齐 clock_mod.from_record 的范围，
-- PLAN §6 恢复校验清单）：每条 entry 的 year/month/day/time_slot 必须是范围内的
-- 整数（year≥1、1≤month≤12、1≤day≤30、0≤time_slot≤11），缺失/类型错误/越界均
-- save_invalid，消息指明条目下标、字段名与实际值。快照与主时钟独立，不做跨字段
-- 日期推进校验（快照只是写入时刻的时钟取值）。
local function clock_range_text(min, max)
    if max == math.huge then
        return string.format("≥%d", min)
    end
    return string.format("%d..%d", min, max)
end

local function check_journal_clock_field(entry, index, field, min, max)
    local value = entry[field]
    if not util.is_integer(value) or value < min or value > max then
        invalid(string.format("journal[%d].%s 必须是 %s 的整数，实际 %s。",
            index, field, clock_range_text(min, max), tostring(value)))
    end
end

local function check_journal(journal)
    if type(journal) ~= "table" then
        invalid("journal 必须是数组。")
    end
    for i, entry in ipairs(journal) do
        if type(entry) ~= "table" then
            invalid(string.format("journal[%d] 必须是对象。", i))
        end
        if type(entry.text) ~= "string" or entry.text == "" then
            invalid(string.format("journal[%d].text 必须是非空字符串。", i))
        end
        check_journal_clock_field(entry, i, "year", 1, math.huge)
        check_journal_clock_field(entry, i, "month", 1, clock_mod.MONTHS_PER_YEAR)
        check_journal_clock_field(entry, i, "day", 1, clock_mod.DAYS_PER_MONTH)
        check_journal_clock_field(entry, i, "time_slot", 0, clock_mod.TIME_SLOTS_PER_DAY - 1)
    end
end

local function check_story_runtime(record, content)
    local runtime = record.story_runtime
    if runtime == nil then
        return
    end
    if type(runtime) ~= "table" then
        invalid("story_runtime 必须是对象或 null。")
    end
    if type(runtime.segment_id) ~= "string" or runtime.segment_id == "" then
        invalid("story_runtime.segment_id 必须是非空字符串。")
    end
    if not content.story_segments[runtime.segment_id] then
        invalid(string.format("story_runtime.segment_id「%s」在内容中不存在。", runtime.segment_id))
    end
    if type(runtime.pending) ~= "table" then
        invalid("story_runtime.pending 必须存在（挂起中的剧情才可入档）。")
    end
    if runtime.pending.kind ~= "dialogue" and runtime.pending.kind ~= "choice" then
        invalid("story_runtime.pending.kind 必须是 dialogue 或 choice。")
    end
    if type(runtime.pending.prompt_id) ~= "string" or runtime.pending.prompt_id == "" then
        invalid("story_runtime.pending.prompt_id 必须是非空字符串。")
    end
    -- 重建帧栈（内部含逐层越界校验）。
    local frames = story_engine.frames_from_cursor(content, runtime.segment_id, runtime.cursor)
    -- 校验 pending 与当前步骤一致，且 prompt_id 与确定性重算结果一致。
    local frame = frames[#frames]
    local step = frame.steps[frame.index]
    if step == nil then
        invalid("story_runtime.cursor 末端步骤索引越界。")
    end
    if runtime.pending.kind == "choice" and step.kind ~= "choice" then
        invalid("story_runtime.pending.kind=choice 与游标指向的步骤类型不一致。")
    end
    if runtime.pending.kind == "dialogue" and step.kind ~= "dialogue" then
        invalid("story_runtime.pending.kind=dialogue 与游标指向的步骤类型不一致。")
    end
    local expected_id = story_engine.prompt_id_for(runtime.segment_id, frames)
    if expected_id ~= runtime.pending.prompt_id then
        invalid(string.format("story_runtime.pending.prompt_id「%s」与游标重算结果「%s」不一致。",
            runtime.pending.prompt_id, expected_id))
    end
    return frames
end

------------------------------------------------------------------
-- 恢复
------------------------------------------------------------------

-- opts.game_id：内容配置的 game_id（命名空间校验）。
-- 返回 { state=..., } 或抛 save_invalid。
function M.restore(record, content, game_id)
    if type(record) ~= "table" then
        invalid("存档记录必须是表。")
    end
    if record.version ~= M.VERSION then
        invalid(string.format("存档版本不支持：期望 %d，实际 %s。", M.VERSION, tostring(record.version)))
    end
    local expected_game_id = game_id or "default"
    if (record.game_id or "default") ~= expected_game_id then
        invalid(string.format("存档 game_id「%s」与当前内容「%s」不匹配。",
            tostring(record.game_id), expected_game_id))
    end

    local state = {}
    state.clock = clock_mod.from_record(record.clock)

    -- mud（必填状态字段缺失即 save_invalid，不得静默重置——防止删字段绕过一次性交互）
    if type(record.mud) ~= "table" then
        invalid("mud 必须是对象。")
    end
    if type(record.mud.interactions) ~= "table" then
        invalid("mud.interactions 必须是对象（缺失不允许，防止一次性状态被静默重置）。")
    end
    if type(record.mud.cooldowns) ~= "table" then
        invalid("mud.cooldowns 必须是对象（缺失不允许，防止冷却状态被静默重置）。")
    end
    check_interactions(record.mud.interactions, content)
    check_cooldowns(record.mud.cooldowns, content)
    local current_room_id = record.mud.current_room_id
    if current_room_id ~= nil then
        if type(current_room_id) ~= "string" or current_room_id == "" then
            invalid("mud.current_room_id 必须是非空字符串或 null。")
        end
        if not content.mud_rooms[current_room_id] then
            invalid(string.format("存档引用的房间「%s」不存在。", current_room_id))
        end
    end
    state.mud = {
        current_room_id = current_room_id,
        interactions = {},
        cooldowns = {},
    }
    for key, count in pairs(record.mud.interactions) do
        state.mud.interactions[key] = count
    end
    for key, at in pairs(record.mud.cooldowns) do
        state.mud.cooldowns[key] = at
    end

    -- story（variables/completed 必填，缺失即拒绝，不得静默重置）
    if type(record.story) ~= "table" then
        invalid("story 必须是对象。")
    end
    if type(record.story.variables) ~= "table" then
        invalid("story.variables 必须是对象（缺失不允许，防止剧情标记被静默重置）。")
    end
    if type(record.story.completed) ~= "table" then
        invalid("story.completed 必须是对象（缺失不允许，防止完成状态被静默重置）。")
    end
    check_variables(record.story.variables)
    check_completed(record.story.completed, content)
    if record.story.last_story_id ~= nil then
        if type(record.story.last_story_id) ~= "string" or record.story.last_story_id == "" then
            invalid("story.last_story_id 必须是非空字符串或 null。")
        end
        if not content.story_segments[record.story.last_story_id] then
            invalid(string.format("story.last_story_id「%s」引用的剧情段在内容中不存在。",
                record.story.last_story_id))
        end
    end
    -- time_keys（可选字段，合同 §3.3/§0.8）：nil → 空映射兼容（对齐 C# StoryState.cs:40
    -- `?? []`：可选字段缺省不触发版本变化，同版本旧档向后兼容，故 M.VERSION 保持 1）；
    -- 非 nil → entries_from_record 逐条全量校验（key 非空字符串、limit_days 整数≥1、
    -- started_at/deadline_at 时钟范围、target_story_id 字符串、key 重复；违规 save_invalid，
    -- 消息含条目下标与字段名），不静默填空、不静默丢弃。恢复不重算 deadline（C# 信任存档字段）。
    local time_keys_map = {}
    if record.story.time_keys ~= nil then
        time_keys_map = time_keys.entries_from_record(record.story.time_keys)
        -- 引用完整性（对齐本仓 completed/last_story_id 先例 save_service.lua:114-117,330-334；
        -- C# Restore 不做此校验，属本仓更严方向，合同 §2 已标注）：非空 target 的段必须在
        -- 当前内容中存在，缺失 → save_invalid，消息含 key 与 target；空串=纯冷却键不校验。
        for key, entry in pairs(time_keys_map) do
            local target = entry.target_story_id
            if target ~= "" and not content.story_segments[target] then
                invalid(string.format(
                    "story.time_keys[\"%s\"] 的 target_story_id「%s」引用的剧情段在内容中不存在。",
                    key, target))
            end
        end
    end
    state.story = {
        variables = {},
        completed = {},
        last_story_id = record.story.last_story_id,
        time_keys = time_keys_map,
    }
    for name, value in pairs(record.story.variables) do
        state.story.variables[name] = value
    end
    for segment_id, flag in pairs(record.story.completed) do
        state.story.completed[segment_id] = flag
    end

    -- journal（必填数组）
    if not util.is_array(record.journal) then
        invalid("journal 必须是数组（缺失不允许，防止日志被静默重置）。")
    end
    check_journal(record.journal)
    state.journal = {}
    for i, entry in ipairs(record.journal) do
        state.journal[#state.journal + 1] = {
            year = entry.year, month = entry.month, day = entry.day,
            time_slot = entry.time_slot, text = entry.text,
        }
    end

    -- story_runtime（校验通过才重建）
    local frames = check_story_runtime(record, content)
    if frames then
        state.runtime = {
            segment_id = record.story_runtime.segment_id,
            frames = frames,
            pending = {
                prompt_id = record.story_runtime.pending.prompt_id,
                kind = record.story_runtime.pending.kind,
            },
        }
    end

    state.output = {}
    state.listeners = {}
    return state
end

return M
