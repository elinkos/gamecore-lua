-- kernel/init.lua -- 纯 Lua RPG 内核公开入口。
--
-- 约束：本目录内所有代码不依赖任何引擎 API（go/gui/msg/sys/http/render/ffi/OS IO）。
-- 一切宿主能力通过 new_session 的 options 注入（PLAN §0/§2）。
--
-- 用法：
--   local rpg = require("kernel.init")
--   local engine = rpg.new_session{ content = {...}, json = {...}, log = {...},
--                                   placeholders = {...}, elapsed_years = 0 }
--   engine:ensure_initial_room() / engine:execute("go east") / engine:story_reply(id, 1)
--   local record = engine:save()
--   local engine2 = rpg.restore(record, { content = {...}, log = {...} })
--
-- 会话是普通对象：可同时存在多个实例，彼此状态完全独立（对齐 C# GameSession 非单例约定）。

local util = require("kernel.util")
local clock_mod = require("kernel.clock")
local content_loader = require("kernel.content_loader")
local state_mod = require("kernel.state")
local mud_engine = require("kernel.mud_engine")
local story_engine = require("kernel.story_engine")
local save_service = require("kernel.save_service")
local time_keys = require("kernel.time_keys")

local M = {}

M._VERSION = "lua-rpg kernel 0.1.0"

------------------------------------------------------------------
-- 引擎实例
------------------------------------------------------------------

local Engine = {}
Engine.__index = Engine

local function build_engine_ctx(state, content, log, placeholders)
    return {
        state = state,
        content = content,
        log = log,
        placeholders = placeholders,
    }
end

local function noop() end

------------------------------------------------------------------
-- 限时剧情驱动（合同 lua-rpg/.zcode/timekeys-contract.md §5；对齐 C# TimedStoryCoordinator）
------------------------------------------------------------------

-- 清扫 + 入队（对齐 TimedStoryCoordinator.cs:66-81 EnqueueExpiredStories）：
-- time_keys.check_expired 就地删除无目标键（≥1 删除恰发一次 cleared 事件），有目标条目
-- 按（deadline 总时辰数、key 字节序）返回；此处按序并入引擎待处理队列，同 key 去重
-- （对齐 C# _pendingStorySet）。返回本次过期报告（不启动故事）。
local function collect_expired(engine)
    local expired_list = time_keys.check_expired(engine._ctx.state)
    for _, entry in ipairs(expired_list) do
        if not engine._pending_timed_set[entry.key] then
            engine._pending_timed_set[entry.key] = true
            engine._pending_timed[#engine._pending_timed + 1] = entry
        end
    end
    return expired_list
end

-- 订阅 "clock_changed"（既有发源点 mud_engine.lua:438，无需改动）并在引擎就绪
-- （新会话 / M.restore 读档完成）时初始清扫一次，对齐 C# TimedStoryCoordinator
-- 订阅 ClockChangedEvent（:28,57）与 SaveLoadedEvent（:29,59-64）+ Bind 初始清扫（:22,30）。
-- 与 C# 的唯一职责差异（本仓集成约束）：事件内只做"清扫 + 入队"通知，不自动排空
-- 启动故事（C# 为 CallDeferred(StartDraining)）——不强行自动抢剧情，排空由宿主
-- 显式调用 Engine:drain_expired_story_keys。
local function attach_timed_story_driver(engine)
    state_mod.on_event(engine._ctx.state, function(event, _payload)
        if event == "clock_changed" then
            collect_expired(engine)
        end
    end)
    collect_expired(engine) -- Bind/读档初始清扫（新会话 time_keys 为空，天然无操作）
end

function M.new_session(options)
    if type(options) ~= "table" then
        util.fail("invalid_argument", "new_session 需要 options 表。")
    end
    local content_raw = options.content
    if type(content_raw) ~= "table" then
        util.fail("invalid_argument", "new_session 需要 options.content 表（已解码的 JSON 内容）。")
    end

    local log = options.log or { info = noop, warn = noop, error = noop }
    for _, level in ipairs({ "info", "warn", "error" }) do
        if type(log[level]) ~= "function" then
            log[level] = noop
        end
    end
    if options.json ~= nil and type(options.json.decode) ~= "function" then
        util.fail("invalid_argument", "options.json.decode 必须是函数（内核不做 JSON 解码）。")
    end

    -- 内容装配（校验失败抛 content_invalid）
    local content = content_loader.load(content_raw)
    for _, warning in ipairs(content.warnings or {}) do
        log.warn("content: " .. warning)
    end

    -- 占位符：显式注入优先，其次内容配置 textPlaceholders
    local placeholders = {}
    for name, value in pairs(content.config.text_placeholders or {}) do
        placeholders[name] = value
    end
    for name, value in pairs(options.placeholders or {}) do
        placeholders[name] = value
    end

    local elapsed_years = options.elapsed_years
    if elapsed_years == nil then
        elapsed_years = content.config.post_story_sandbox_elapsed_years or 0
    end
    if not util.is_integer(elapsed_years) or elapsed_years < 0 then
        util.fail("invalid_argument", "elapsed_years 必须是非负整数。")
    end

    local state = state_mod.new(elapsed_years)
    for _, fn in ipairs(options.listeners or {}) do
        state_mod.on_event(state, fn)
    end

    local engine = setmetatable({
        _ctx = build_engine_ctx(state, content, log, placeholders),
        _game_id = content.config.game_id or "default",
        _content = content,
        _pending_timed = {},     -- 待处理限时剧情队列（check_expired 条目，按序）
        _pending_timed_set = {}, -- 同 key 去重（对齐 C# _pendingStorySet）
    }, Engine)
    attach_timed_story_driver(engine)

    return engine
end

function M.restore(record, options)
    if type(options) ~= "table" then
        util.fail("invalid_argument", "restore 需要 options 表。")
    end
    local content_raw = options.content
    if type(content_raw) ~= "table" then
        util.fail("invalid_argument", "restore 需要 options.content 表（已解码的 JSON 内容）。")
    end
    local log = options.log or { info = noop, warn = noop, error = noop }
    for _, level in ipairs({ "info", "warn", "error" }) do
        if type(log[level]) ~= "function" then
            log[level] = noop
        end
    end

    local content = content_loader.load(content_raw)
    for _, warning in ipairs(content.warnings or {}) do
        log.warn("content: " .. warning)
    end

    local placeholders = {}
    for name, value in pairs(content.config.text_placeholders or {}) do
        placeholders[name] = value
    end
    for name, value in pairs(options.placeholders or {}) do
        placeholders[name] = value
    end

    local state = save_service.restore(record, content, content.config.game_id or "default")
    for _, fn in ipairs(options.listeners or {}) do
        state_mod.on_event(state, fn)
    end

    local engine = setmetatable({
        _ctx = build_engine_ctx(state, content, log, placeholders),
        _game_id = content.config.game_id or "default",
        _content = content,
        _pending_timed = {},     -- 读档队列从零开始（对齐 C# OnSaveLoaded 先清空再清扫）
        _pending_timed_set = {},
    }, Engine)
    attach_timed_story_driver(engine) -- 读档通知：初始清扫（合同 §5「M.restore 之后」）

    return engine
end

------------------------------------------------------------------
-- Engine 方法（MUD）
------------------------------------------------------------------

function Engine:ensure_initial_room()
    return mud_engine.ensure_initial_room(self._ctx)
end

function Engine:enter_room(room_id)
    return mud_engine.enter_room(self._ctx, room_id)
end

function Engine:execute(command_line)
    if type(command_line) ~= "string" then
        util.fail("invalid_argument", "execute 需要字符串命令行。")
    end
    return mud_engine.execute(self._ctx, command_line)
end

function Engine:execute_action(action_id)
    return mud_engine.execute_action(self._ctx, action_id)
end

function Engine:get_room_view(room_id)
    local target = room_id or self._ctx.state.mud.current_room_id
    return mud_engine.build_room_view(self._ctx.state, self._content, target)
end

------------------------------------------------------------------
-- Engine 方法（剧情）
------------------------------------------------------------------

function Engine:story_reply(prompt_id, payload)
    if self._ctx.state.runtime == nil then
        return { success = false, code = "not_waiting",
            message = "当前没有待回应的剧情提示。" }
    end
    local segment_id_before = self._ctx.state.runtime.segment_id
    local outcome = story_engine.reply(self._ctx, prompt_id, payload)
    if not outcome.success then
        return {
            success = false,
            outcome = "blocked",
            message = outcome.message,
            code = outcome.code,
        }
    end
    local completed = outcome.status == "completed"
    return {
        success = true,
        outcome = completed and "story_completed" or "story_advanced",
        message = completed
            and string.format("剧情完成：%s", outcome.segment_id)
            or "剧情已推进到下一个提示。",
        story = {
            segment_id = completed and outcome.segment_id or segment_id_before,
            status = outcome.status,
            prompt = outcome.prompt,
        },
    }
end

function Engine:is_busy()
    return self._ctx.state.runtime ~= nil
end

function Engine:get_pending_prompt()
    local runtime = self._ctx.state.runtime
    if runtime == nil or runtime.pending == nil then
        return nil
    end
    -- 从当前步骤重建完整提示视图（含插值），保证恢复后同样可取。
    local frame = runtime.frames[#runtime.frames]
    local step = frame.steps[frame.index]
    local placeholders = self._ctx.placeholders
    if step == nil then
        return nil
    end
    local prompt = {
        prompt_id = runtime.pending.prompt_id,
        kind = runtime.pending.kind,
    }
    if step.kind == "dialogue" then
        prompt.speaker = story_engine.interpolate(step.speaker, placeholders)
        prompt.text = story_engine.interpolate(step.text, placeholders)
    elseif step.kind == "choice" then
        prompt.speaker = story_engine.interpolate(step.prompt.speaker, placeholders)
        prompt.text = story_engine.interpolate(step.prompt.text, placeholders)
        prompt.options = {}
        for i, option in ipairs(step.options) do
            prompt.options[i] = story_engine.interpolate(option.text, placeholders)
        end
    end
    return prompt
end

------------------------------------------------------------------
-- Engine 方法（状态视图）
------------------------------------------------------------------

function Engine:get_clock()
    return clock_mod.view(self._ctx.state.clock)
end

function Engine:get_journal()
    local out = {}
    for _, entry in ipairs(self._ctx.state.journal) do
        out[#out + 1] = {
            year = entry.year, month = entry.month, day = entry.day,
            time_slot = entry.time_slot, text = entry.text,
        }
    end
    return out
end

function Engine:get_flags()
    local out = {}
    for name, value in pairs(self._ctx.state.story.variables) do
        out[name] = value
    end
    return out
end

function Engine:is_segment_completed(segment_id)
    return self._ctx.state.story.completed[segment_id] == true
end

function Engine:get_last_story_id()
    return self._ctx.state.story.last_story_id
end

function Engine:get_current_room_id()
    return self._ctx.state.mud.current_room_id
end

function Engine:get_output()
    local out = {}
    for _, line in ipairs(self._ctx.state.output) do
        out[#out + 1] = line
    end
    return out
end

function Engine:on_event(fn)
    state_mod.on_event(self._ctx.state, fn)
end

------------------------------------------------------------------
-- Engine 方法（限时剧情：宿主驱动，对齐 C# TimedStoryCoordinator/StoryTimeKeyExpirationService）
------------------------------------------------------------------

-- 宿主 API（对齐 StoryTimeKeyExpirationService.CheckExpired）：清扫无目标键、把有目标
-- 条目并入待处理队列，返回本次过期报告（{key,target_story_id,deadline_at} 数组，
-- 先 deadline 总时辰数再 key 字节序）。不启动故事。
function Engine:check_expired_story_keys()
    return collect_expired(self)
end

-- 排空待处理限时剧情（对齐 TimedStoryCoordinator.cs:84-123 DrainAsync；宿主显式触发，
-- 见 attach_timed_story_driver 处的职责差异说明）。按序启动故事段（story_engine.start
-- 语义）：同步完成 → acknowledge（成功才确认，:108-109）；挂起在提示 → 保留键、
-- 交宿主回应（不自动抢答）；执行失败 → 记录错误、键保留（下次 clock_changed/读档/
-- 本方法重新清扫返回即可重试）；忙 → 不抢当前剧情立即停止（对齐
-- WaitForExternalStoryAsync）。返回 { ran=..., pending=... }。
function Engine:drain_expired_story_keys()
    collect_expired(self)
    local ran = {}
    while #self._pending_timed > 0 do
        if self._ctx.state.runtime ~= nil then
            break -- 忙：不抢当前剧情，剩余条目留待下次排空
        end
        local expired = table.remove(self._pending_timed, 1)
        self._pending_timed_set[expired.key] = nil
        local item = {
            key = expired.key,
            target_story_id = expired.target_story_id,
            expired = expired, -- 宿主回应完挂起剧情后传回 acknowledge_story_key
            acknowledged = false,
        }
        local ok, outcome = pcall(story_engine.start, self._ctx, expired.target_story_id)
        if not ok then
            item.status = "failed" -- 故事执行中断；键保留（对齐 :110-117 仅报错不确认）
            item.error = outcome
        elseif outcome.status == "completed" then
            item.status = "completed"
            item.acknowledged = time_keys.acknowledge(self._ctx.state, expired)
        else
            item.status = outcome.status -- "prompt"（挂起等待宿主回应）或 "blocked"
            item.prompt = outcome.prompt
            ran[#ran + 1] = item
            break -- 引擎已忙于该剧情，停止排空（键保留）
        end
        ran[#ran + 1] = item
    end
    return { ran = ran, pending = #self._pending_timed }
end

-- 确认一条过期条目（对齐 StoryTimeKeyExpirationService.Acknowledge :55-68）。
-- expired 为 check_expired_story_keys / drain_expired_story_keys 返回的条目表；
-- 限时剧情挂起在提示时，宿主回应完成剧情后调用本方法确认（成功才删键）。
function Engine:acknowledge_story_key(expired)
    return time_keys.acknowledge(self._ctx.state, expired)
end

-- 视图：当前 time_keys 条目（合同 §1.2 形状、按 key 字节序；合同 §5 可选项）。
function Engine:get_time_keys()
    return time_keys.entries_to_record(self._ctx.state.story.time_keys)
end

------------------------------------------------------------------
-- Engine 方法（存档）
------------------------------------------------------------------

-- 导出存档。剧情进行中（busy）默认拒绝（抛 {code="story_busy"}）：
-- 防止宿主在半对话状态下随手存档；确需挂起恢复的宿主须显式 save{allow_busy=true}。
function Engine:save(options)
    options = options or {}
    if self._ctx.state.runtime ~= nil and not options.allow_busy then
        util.fail("story_busy",
            "剧情进行中禁止存档（默认）。确需挂起恢复请显式 save{allow_busy=true}。")
    end
    local record = save_service.export(self._ctx.state)
    record.game_id = self._game_id
    return record
end

M.restore_state = save_service.restore -- 低层 API：仅恢复状态表（正常路径用 M.restore）

return M
