-- kernel/multi/mud_machine.lua -- 提取的房间引擎内核（合同 .zcode/optional-mud-contract.md
-- §4.1，任务 A）。
--
-- 定位：kernel/mud_engine.lua 引擎体（含 kernel/mud_conditions.lua:20-59 条件评估）的
-- verbatim 提取单源（提取而非复制，ask 明令）：tokenize/parse 与 ALIAS_COMMANDS
-- （mud_engine.lua:22-91）、result/blocked/failed（:97-118）、get_room/action_key/is_hide
-- （:124-137）、evaluate_lifecycle（:141-177）、record_execution（:179-188）、
-- find_exit/matches_interactable/find_interactable（:199-234）、build_action/block_action/
-- build_interactable_action（:240-311）、build_room_view（:313-351）、room_lines
-- （:357-382）、enter_room（:388-402）、apply_effects（:408-434 + transact 新词表 §7）、
-- interact（:459-522）、look/look_at/go/explore（:528-601）、execute（:607-663）、
-- execute_action（:669-695）、ensure_initial_room（:701-716）、enter_room 公开（:718-726）。
-- 返回值/错误码/中文文案零变；RPG 触点收敛为注入端口。
--
-- 端口（ports，M.new 校验）：append_output(lines)/publish(event,payload)/
-- flags.has(id)->boolean/flags.set(id)/flags.clear(id)/journal.add(text) 必须为函数；
-- clock/story/rules 三键可 nil（未组合桥）——nil 时运行期触达防御 fail("mud_port_missing")
-- （主门在装载期 mud_content 使能词表）；clear_output() 可选（"clear" 命令触达而缺失
-- → fail("mud_port_missing")；两侧适配器均提供）。clock 端口形状（mud_clock 适配）：
-- { slots_per_day=正整数, slot_names=slots_per_day 长度名称数组（time_slot 条件默认
-- 文案需要，逐字保留 mud_conditions.lua:37-41），time_slot()->0..slots_per_day-1 整数,
-- absolute_slots()->数值, advance(delta_slots, delta_days)->consumed_slots }；
-- story 端口形状（mud_story 适配）：{ is_busy()->boolean, segment_exists(id)->boolean,
-- flow_start(flow, res)->failure_result|nil }（flow_start 实现 mud_engine.lua:440-457
-- 全部语义：blocked→blocked 结果、res.story 字段、story_prompt 发布、completed 行）；
-- rules 端口形状（mud_resources 适配）：{ apply(rule)->result, receipt()->回执|nil }
-- （receipt 仅服务 §7 transact 回执咨询；未提交=committed=false，已提交未通知完成=
-- committed=true,notified=false）。
-- conditions 端口（可选，扩展条件注册端口——合同
-- .zcode/mud-time-conditions-contract.md §3.3，2026-11-22）：{ [type]=fn(ectx,cond)->
-- reason|nil }。内建条件分支原样优先；未命中内建 → 查本注册表；未命中/未传端口 →
-- 既有未知类型防御兜底文案零变。现役唯一消费者=mud_time_keys 桥 condition_hooks
-- （has_time_key/not_has_time_key）；未传端口行为零变（legacy 适配器零知悉）。
--
-- 机器函数（返回值/错误码/中文文案零变）：M.execute(ectx,line)、M.execute_action(ectx,
-- action_id)、M.build_room_view(ectx,room_id)、M.room_lines(ectx,room)、M.ensure_initial_room
-- (ectx)、M.enter_room(ectx,room_id)、M.condition_reason(ectx,conditions)（=mud_conditions.
-- evaluate_all）。ectx={ state=能力私有节, content=规范化内容表, ports=ports, options=
-- {initial_room_id} }。旗标宽松语义归适配器 flags.has（legacy=kernel.state has_flag；
-- multi=节内 boolean）。冷却数学 slots_per_day 取端口常量；advance_time 的 clock_changed
-- 发布归端口实现（legacy 适配器 mud_engine.lua:414-421 原样：advance+publish 一次；multi
-- 由 clock 能力入口每次发布）；机器自身除 append_output/publish 转发外零存储零直接发布。
--
-- require 白名单（合同 §4.1 冻结）：恰 kernel.util。禁止 require 任何其它模块
-- （FORBIDDEN_LEGACY 十键与 calendar 皆不在此列——时辰名经 clock 端口 slot_names 注入）。

local util = require("kernel.util")

local M = {}

------------------------------------------------------------------
-- 端口校验（M.new）
------------------------------------------------------------------

local function expect_port_fn(value, what)
    if type(value) ~= "function" then
        util.fail("invalid_argument", string.format("mud_machine ports.%s 必须是函数。", what))
    end
end

local function expect_port_table(value, what)
    if type(value) ~= "table" then
        util.fail("invalid_argument", string.format("mud_machine ports.%s 必须是表。", what))
    end
end

------------------------------------------------------------------
-- 命令解析（对齐 MudCommandParser；mud_engine.lua:22-91 verbatim）
------------------------------------------------------------------

local ALIAS_COMMANDS = {
    l = "look",
    move = "go",
    walk = "go",
    travel = "go",
    search = "explore",
}

-- 分词：空白分隔，支持单/双引号包裹与反斜杠转义。
local function tokenize(line)
    local tokens = {}
    local current = {}
    local quote = nil
    local i, n = 1, #line
    local flush = function()
        if #current > 0 then
            tokens[#tokens + 1] = table.concat(current)
            for k = 1, #current do current[k] = nil end
        end
    end
    while i <= n do
        local ch = line:sub(i, i)
        if quote then
            if ch == "\\" then
                -- 反斜杠转义：吞掉下一个字符（对齐 C# 仅在引号内处理）
                if i < n then
                    i = i + 1
                    current[#current + 1] = line:sub(i, i)
                end
            elseif ch == quote then
                quote = nil
                flush()
            else
                current[#current + 1] = ch
            end
        elseif ch == '"' or ch == "'" then
            quote = ch
        elseif ch == " " or ch == "\t" or ch == "\r" or ch == "\n" then
            flush()
        else
            current[#current + 1] = ch
        end
        i = i + 1
    end
    flush()
    return tokens
end

local function parse(line)
    if type(line) ~= "string" then
        return nil
    end
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" then
        return nil
    end
    local tokens = tokenize(trimmed)
    if #tokens == 0 then
        return nil
    end
    local name = tokens[1]:lower()
    if ALIAS_COMMANDS[name] then
        name = ALIAS_COMMANDS[name]
    end
    local rest = {}
    for i = 2, #tokens do
        rest[#rest + 1] = tokens[i]
    end
    return { name = name, argument = table.concat(rest, " "), tokens = tokens }
end

------------------------------------------------------------------
-- 结果构造（mud_engine.lua:97-118 verbatim）
------------------------------------------------------------------

local function result(success, outcome, message, extra)
    local res = {
        success = success,
        outcome = outcome,
        message = message,
        lines = { message },
    }
    if extra then
        for k, v in pairs(extra) do
            res[k] = v
        end
    end
    return res
end

local function blocked(code, message, extra)
    return result(false, "blocked", message, extra or { code = code })
end

local function failed(code, message, extra)
    return result(false, "failed", message, extra or { code = code })
end

------------------------------------------------------------------
-- 房间查找与视图（mud_engine.lua:124-234 verbatim，触点改端口）
------------------------------------------------------------------

local function get_room(content, room_id)
    if room_id == nil then
        return nil
    end
    return content.mud_rooms[room_id]
end

local function action_key(room_id, interactable_id)
    return string.format("mud:%s|%s", room_id, interactable_id)
end

local function is_hide(behavior)
    return behavior == "hide"
end

-- nil clock 端口防御（合同 §4.1）：冷却字段为 0 时不触达端口；>0 而端口未组合
-- → fail("mud_port_missing")（装载期主门已拒绝，此处为防御兜底）。
local function cooldown_total_of(execution, ports)
    local time_slots = execution.cooldown_time_slots or 0
    local days = execution.cooldown_days or 0
    if time_slots + days <= 0 then
        return 0
    end
    if ports.clock == nil then
        util.fail("mud_port_missing", "冷却触达但 clock 端口未组合（mud_port_missing）。")
    end
    return time_slots + days * ports.clock.slots_per_day
end

-- 生命周期评估（对齐 InteractionLifecycleService.Evaluate；mud_engine.lua:141-177
-- verbatim）：耗尽期可见性用 exhaustedBehavior（:59），冷却期用独立的 cooldownBehavior
-- （:73，nil 视为 "show"）。
local function evaluate_lifecycle(state, ports, key, execution, display_id)
    local out = { visible = true, available = true, lines = {} }
    local count = state.interactions[key] or 0
    if execution == nil then
        return out
    end
    if execution.max_executions > 0 then
        out.lines[#out.lines + 1] = string.format("可用次数：%d/%d",
            math.min(count, execution.max_executions), execution.max_executions)
        if count >= execution.max_executions then
            out.available = false
            out.reason = execution.exhausted_message
                or string.format("行动「%s」已耗尽。", display_id or key)
            out.reason_code = "exhausted"
            out.visible = not is_hide(execution.exhausted_behavior)
            return out
        end
    end
    local cooldown_total = cooldown_total_of(execution, ports)
    if cooldown_total > 0 then
        local next_at = state.cooldowns[key]
        if next_at and next_at > ports.clock.absolute_slots() then
            out.available = false
            out.reason = execution.cooldown_message
                or string.format("行动「%s」冷却中，还需 %d 个时辰。", key,
                    next_at - ports.clock.absolute_slots())
            out.reason_code = "cooldown"
            -- 冷却期可见性用独立 cooldownBehavior（InteractionLifecycleService.cs:73），
            -- 与耗尽期的 exhaustedBehavior（:59）无关；is_hide 只认 "hide"，
            -- "disable"/"show"（及缺省）均可见。
            out.visible = not is_hide(execution.cooldown_behavior)
            out.next_available_at = next_at
            return out
        end
    end
    return out
end

local function record_execution(state, ports, key, execution)
    state.interactions[key] = (state.interactions[key] or 0) + 1
    if execution then
        local cooldown_total = cooldown_total_of(execution, ports)
        if cooldown_total > 0 then
            state.cooldowns[key] = ports.clock.absolute_slots() + cooldown_total
        end
    end
end

-- 条件评估（mud_conditions.lua:20-59 verbatim 提取，触点改端口；出口与交互对象共用）。
local function evaluate_condition(ectx, cond)
    local ports = ectx.ports
    if cond.type == "has_story_flag" then
        if ports.flags.has(cond.target_id) then
            return nil
        end
        return cond.message or string.format("需要剧情标记：%s。", cond.target_id)
    elseif cond.type == "missing_story_flag" then
        if not ports.flags.has(cond.target_id) then
            return nil
        end
        return cond.message or string.format("剧情标记「%s」已设置，条件不满足。", cond.target_id)
    elseif cond.type == "time_slot" then
        if ports.clock == nil then
            util.fail("mud_port_missing",
                "time_slot 条件触达但 clock 端口未组合（mud_port_missing）。")
        end
        local current = ports.clock.time_slot()
        for _, slot in ipairs(cond.time_slots) do
            if slot == current then
                return nil
            end
        end
        local names = {}
        for _, slot in ipairs(cond.time_slots) do
            names[#names + 1] = ports.clock.slot_names[slot + 1]
        end
        return cond.message or string.format("当前时辰必须为：%s。", table.concat(names, "/"))
    end
    -- 扩展条件注册端口（合同 §3.3）：内建分支未命中 → 查注册表（钩子返回 reason|nil；
    -- 注册形状由 M.new 校验，内建分支原样优先——扩展类型不可覆盖内建语义）。
    local hook = type(ports.conditions) == "table" and ports.conditions[cond.type] or nil
    if hook ~= nil then
        return hook(ectx, cond)
    end
    -- 未知条件类型在加载期已拒绝。
    return string.format("未知条件类型：%s。", tostring(cond.type))
end

-- 按序评估一组条件：全满足或 conditions 为空表/nil → nil；否则返回首个失败 reason。
local function evaluate_conditions(ectx, conditions)
    if conditions == nil then
        return nil
    end
    for _, cond in ipairs(conditions) do
        local reason = evaluate_condition(ectx, cond)
        if reason then
            return reason
        end
    end
    return nil
end

-- 交互对象是否可见（look 行行列表用；exhausted/cooldown 阶段按各自 behavior 隐藏）。
local function is_interactable_visible(state, ports, room_id, interactable)
    local key = action_key(room_id, interactable.id)
    local lifecycle = evaluate_lifecycle(state, ports, key, interactable.execution)
    return lifecycle.visible
end

local function find_exit(room, value)
    for _, exit in ipairs(room.exits) do
        if util.ieq(exit.direction, value) or util.ieq(exit.target_room_id, value)
            or (exit.label ~= "" and util.ieq(exit.label, value)) then
            return exit
        end
        for _, alias in ipairs(exit.aliases) do
            if util.ieq(alias, value) then
                return exit
            end
        end
    end
    return nil
end

local function matches_interactable(interactable, target)
    return util.ieq(interactable.id, target) or util.ieq(interactable.name, target)
        or (function()
            for _, alias in ipairs(interactable.aliases) do
                if util.ieq(alias, target) then
                    return true
                end
            end
            return false
        end)()
end

local function find_interactable(room, target, require_visible, state, ports, room_id)
    for _, interactable in ipairs(room.interactables) do
        local visible = not require_visible
            or is_interactable_visible(state, ports, room_id, interactable)
        if visible and matches_interactable(interactable, target) then
            return interactable
        end
    end
    return nil
end

------------------------------------------------------------------
-- 房间视图（对齐 MudCommandService.BuildRoomView；mud_engine.lua:240-351 verbatim）
------------------------------------------------------------------

local function build_action(id, name, kind, command_line, extra)
    local action = {
        id = id,
        name = name,
        kind = kind,
        command_line = command_line,
        description = "",
        target_id = nil,
        flow_type = nil,
        flow_target_id = nil,
        consumed_time_slots = 0,
        preview_lines = {},
        is_available = true,
        blocked_reason = nil,
        blocked_code = nil,
    }
    for k, v in pairs(extra or {}) do
        action[k] = v
    end
    return action
end

local function block_action(action, code, reason)
    action.is_available = false
    action.blocked_code = code
    action.blocked_reason = reason
    action.preview_lines[#action.preview_lines + 1] = "不可用：" .. reason
    return action
end

-- 交互行动构建：生命周期 + 条件 + flow 可用性。
local function build_interactable_action(ectx, room_id, interactable)
    local state = ectx.state
    local ports = ectx.ports
    local command = interactable.command or "interact"
    local action = build_action(
        string.format("interact:%s:%s", command, interactable.id),
        interactable.name,
        interactable.flow and ("story") or "interact",
        string.format("%s %s", command, interactable.id),
        {
            description = interactable.description,
            target_id = interactable.id,
            flow_type = interactable.flow and interactable.flow.type or nil,
            flow_target_id = interactable.flow and interactable.flow.target_id or nil,
        })

    local lifecycle = evaluate_lifecycle(state, ports, action_key(room_id, interactable.id),
        interactable.execution, interactable.id)
    for _, line in ipairs(lifecycle.lines) do
        action.preview_lines[#action.preview_lines + 1] = line
    end
    if not lifecycle.available then
        return block_action(action, lifecycle.reason_code, lifecycle.reason), lifecycle.visible
    end

    local cond_reason = evaluate_conditions(ectx, interactable.conditions)
    if cond_reason then
        return block_action(action, "condition_not_met", cond_reason), true
    end

    -- flow 目标存在性在加载期已校验；此处防御性复查（缺失即不可用，不默默成功）。
    if interactable.flow then
        if ports.story == nil then
            util.fail("mud_port_missing",
                "flow 触达但 story 端口未组合（mud_port_missing）。")
        end
        if interactable.flow.type == "story"
            and not ports.story.segment_exists(interactable.flow.target_id) then
            return block_action(action, "flow_target_missing",
                string.format("剧情段「%s」不存在。", interactable.flow.target_id)), true
        end
        action.preview_lines[#action.preview_lines + 1] = string.format("执行剧情：%s",
            interactable.flow.target_id)
    end

    -- 无 flow 无 effects 的交互对象在加载期已拒绝。
    return action, true
end

local function build_room_view(ectx, room_id)
    local state = ectx.state
    local ports = ectx.ports
    local room = get_room(ectx.content, room_id)
    if not room then
        return nil
    end
    local actions = {
        build_action("look", "查看此地", "look", "look", { description = "查看当前位置、出口与附近对象。" }),
        build_action("explore", "探查周围", "explore", "explore", { description = "搜索周围是否有异常事件。" }),
    }
    for _, exit in ipairs(room.exits) do
        local label = exit.label ~= "" and exit.label or exit.target_room_id
        local action = build_action(string.format("go:%s", exit.direction), label, "travel",
            string.format("go %s", exit.direction),
            { description = string.format("前往「%s」。", label), target_id = exit.target_room_id })
        -- 出口条件（MudRoomDefinition.cs:43 出口带 Conditions）；视图行动先条件后
        -- 目标房间存在性（对齐 MudCommandService.cs:449-461）。
        local cond_reason = evaluate_conditions(ectx, exit.conditions)
        if cond_reason then
            block_action(action, "condition_not_met", cond_reason)
        elseif not ectx.content.mud_rooms[exit.target_room_id] then
            block_action(action, "room_not_found",
                string.format("目标房间「%s」不存在。", exit.target_room_id))
        end
        actions[#actions + 1] = action
    end
    for _, interactable in ipairs(room.interactables) do
        local action, visible = build_interactable_action(ectx, room_id, interactable)
        if visible then
            actions[#actions + 1] = action
        end
    end
    return {
        id = room.id,
        name = room.name,
        description = room.description,
        is_current = state.current_room_id == room.id,
        actions = actions,
    }
end

------------------------------------------------------------------
-- 房间文本（对齐 BuildRoomLines；mud_engine.lua:357-382 verbatim）
------------------------------------------------------------------

local function room_lines(ectx, room)
    local state = ectx.state
    local ports = ectx.ports
    local lines = { "地点：" .. room.name }
    if room.description ~= "" then
        lines[#lines + 1] = room.description
    end
    if #room.exits == 0 then
        lines[#lines + 1] = "出口：无"
    else
        local dirs = {}
        for _, exit in ipairs(room.exits) do
            dirs[#dirs + 1] = exit.direction
        end
        lines[#lines + 1] = "出口：" .. table.concat(dirs, "、")
    end
    local here = {}
    for _, interactable in ipairs(room.interactables) do
        if is_interactable_visible(state, ports, room.id, interactable) then
            here[#here + 1] = string.format("%s (%s %s)",
                interactable.name, interactable.command, interactable.id)
        end
    end
    if #here > 0 then
        lines[#lines + 1] = "此处：" .. table.concat(here, "、")
    end
    return lines
end

------------------------------------------------------------------
-- 移动（mud_engine.lua:388-402 verbatim）
------------------------------------------------------------------

local function enter_room(ectx, room_id)
    local state = ectx.state
    local ports = ectx.ports
    local room = get_room(ectx.content, room_id)
    if not room then
        return failed("room_not_found", string.format("地点「%s」不存在。", tostring(room_id)))
    end
    state.current_room_id = room.id
    local lines = room_lines(ectx, room)
    ports.append_output(lines)
    ports.publish("room_changed", { room_id = room.id })
    local res = result(true, "room_changed", lines[1], { room_id = room.id })
    res.lines = lines
    return res
end

------------------------------------------------------------------
-- 效果应用（对齐 MudActionRuleService.Apply 的子集；mud_engine.lua:408-434 verbatim
-- + transact 新词表 §7）
------------------------------------------------------------------

-- transact 效果（合同 §7，新词表仅 multi）：rules:apply success=false（业务 blocked）
-- → 返回携带原 result 码的 blocked（此前纯效果已应用为既定语义，§A 登记）；success=true
-- 继续。异常路径回执咨询（恰一次恢复）：committed=true 且 notified~=true → mud 节置
-- pending_rule={key}（下次同 key interact 命中标记 → 跳过重执行、清除标记、继续
-- record_execution）；committed=false → 不置标记（恢复重执行，不悄悄跳过）。
-- pcall 仅服务于回执显式查询（不凭异常类型猜测）；原值冒泡不改形。
local function apply_transact(ectx, interactable, key, effect)
    local state = ectx.state
    local ports = ectx.ports
    if ports.rules == nil or type(ports.rules.apply) ~= "function" then
        util.fail("mud_port_missing",
            "transact 效果触达但 rules 端口未组合（mud_port_missing）。")
    end
    local pending = state.pending_rule
    if pending ~= nil and pending.key == key then
        -- 恰一次恢复：跳过该 transact 效果重执行、清除标记（record_execution 照常继续）。
        state.pending_rule = nil
        return nil
    end
    local ok, rule_result = pcall(ports.rules.apply, effect.rule)
    if not ok then
        if type(ports.rules.receipt) == "function" then
            local receipt_ok, receipt = pcall(ports.rules.receipt)
            if receipt_ok and type(receipt) == "table"
                and receipt.committed == true and receipt.notified ~= true then
                state.pending_rule = { key = key }
            end
        end
        error(rule_result, 0) -- 原始异常值原样冒泡（不转译不包装）
    end
    if type(rule_result) ~= "table" or rule_result.success ~= true then
        local code = type(rule_result) == "table" and tostring(rule_result.code) or "blocked"
        local message = (type(rule_result) == "table" and rule_result.message)
            or string.format("交互对象「%s」的资源规则未执行。", tostring(interactable.id))
        -- 携带原 result 码与原 result（blocked 默认 extra={code} 需显式带上 rule_result）。
        return blocked(code, message, { code = code, rule_result = rule_result })
    end
    return nil
end

local function apply_effects(ectx, interactable, res, key)
    local state = ectx.state
    local ports = ectx.ports
    local consumed_slots = 0
    for _, effect in ipairs(interactable.effects) do
        if effect.type == "text" then
            res.lines[#res.lines + 1] = effect.text
        elseif effect.type == "advance_time" then
            if ports.clock == nil then
                util.fail("mud_port_missing",
                    "advance_time 效果触达但 clock 端口未组合（mud_port_missing）。")
            end
            ports.clock.advance(effect.time_slots, effect.days or 0)
            consumed_slots = consumed_slots + effect.time_slots
                + (effect.days or 0) * ports.clock.slots_per_day
            res.lines[#res.lines + 1] = string.format("时间推进：%d 时辰。",
                effect.time_slots + (effect.days or 0) * ports.clock.slots_per_day)
        elseif effect.type == "set_story_flag" then
            ports.flags.set(effect.target_id)
            res.lines[#res.lines + 1] = string.format("标记设置：%s", effect.target_id)
        elseif effect.type == "clear_story_flag" then
            ports.flags.clear(effect.target_id)
            res.lines[#res.lines + 1] = string.format("标记清除：%s", effect.target_id)
        elseif effect.type == "journal" then
            ports.journal.add(effect.text)
            res.lines[#res.lines + 1] = string.format("日志：%s", effect.text)
        elseif effect.type == "transact" then
            local failure = apply_transact(ectx, interactable, key, effect)
            if failure then
                return failure
            end
        end
    end
    res.consumed_time_slots = consumed_slots
    return nil
end

------------------------------------------------------------------
-- 交互（对齐 MudCommandService.Interact；mud_engine.lua:459-522 verbatim；
-- run_story_flow :440-457 全语义归 story 端口 flow_start）
------------------------------------------------------------------

local function interact(ectx, room, command, target)
    local state = ectx.state
    local ports = ectx.ports

    local candidates = {}
    for _, interactable in ipairs(room.interactables) do
        if util.ieq(command, "interact") or util.ieq(interactable.command, command) then
            candidates[#candidates + 1] = interactable
        end
    end
    if #candidates == 0 then
        return blocked("command_unavailable", string.format("此命令在这里不可用：「%s」。", command))
    end

    local interactable
    for _, candidate in ipairs(candidates) do
        if matches_interactable(candidate, target) then
            interactable = candidate
            break
        end
    end
    if not interactable then
        return blocked("target_not_found",
            string.format("这里没有可用于「%s」的「%s」。", command, target))
    end

    local key = action_key(room.id, interactable.id)
    local lifecycle = evaluate_lifecycle(state, ports, key, interactable.execution)
    if not lifecycle.available then
        return blocked(lifecycle.reason_code, lifecycle.reason or
            string.format("交互对象「%s」不可用。", interactable.id))
    end

    local cond_reason = evaluate_conditions(ectx, interactable.conditions)
    if cond_reason then
        return blocked("condition_not_met", cond_reason)
    end

    if interactable.flow then
        if ports.story == nil then
            util.fail("mud_port_missing",
                "flow 触达但 story 端口未组合（mud_port_missing）。")
        end
        if not ports.story.segment_exists(interactable.flow.target_id) then
            -- 防御性检查：加载期已保证；缺失时显式失败。
            return blocked("flow_target_missing",
                string.format("剧情段「%s」不存在。", interactable.flow.target_id))
        end
    end

    local res = result(true, "action_dispatched", interactable.name, { room_id = room.id })
    local effects_failure = apply_effects(ectx, interactable, res, key)
    if effects_failure then
        return effects_failure
    end

    if interactable.flow then
        local failure = ports.story.flow_start(interactable.flow, res)
        if failure then
            return failure
        end
        -- 有 flow 时：剧情已启动，记录一次性执行（对齐 C#：actionResult.Success 时记录）。
        record_execution(state, ports, key, interactable.execution)
        res.message = res.lines[1] or interactable.name
        ports.append_output(res.lines)
        return res
    end

    record_execution(state, ports, key, interactable.execution)
    res.message = res.lines[1] or interactable.name
    ports.append_output(res.lines)
    return res
end

------------------------------------------------------------------
-- look / go / explore（mud_engine.lua:528-601 verbatim）
------------------------------------------------------------------

local function look(ectx, room)
    local ports = ectx.ports
    local lines = room_lines(ectx, room)
    ports.append_output(lines)
    local res = result(true, "displayed", lines[1], { room_id = room.id })
    res.lines = lines
    return res
end

local function look_at(ectx, room, target)
    local state = ectx.state
    local ports = ectx.ports
    local lines = {}
    if util.ieq(target, "exits") or util.ieq(target, "exit") then
        if #room.exits == 0 then
            lines[#lines + 1] = "出口：无"
        else
            for _, exit in ipairs(room.exits) do
                local label = exit.label ~= "" and exit.label or exit.target_room_id
                lines[#lines + 1] = string.format("%s：%s", exit.direction, label)
            end
        end
        ports.append_output(lines)
        local res = result(true, "displayed", lines[1], { room_id = room.id })
        res.lines = lines
        return res
    end

    local interactable = find_interactable(room, target, true, state, ports, room.id)
    if interactable then
        lines[#lines + 1] = interactable.name
        if interactable.description ~= "" then
            lines[#lines + 1] = interactable.description
        end
        ports.append_output(lines)
        local res = result(true, "displayed", lines[1], { room_id = room.id })
        res.lines = lines
        return res
    end

    local exit = find_exit(room, target)
    if exit then
        local label = exit.label ~= "" and exit.label or exit.target_room_id
        lines[#lines + 1] = string.format("%s：%s", exit.direction, label)
        ports.append_output(lines)
        local res = result(true, "displayed", lines[1], { room_id = room.id })
        res.lines = lines
        return res
    end

    return blocked("look_not_found", string.format("这里没有「%s」。", target))
end

local function go(ectx, room, direction)
    local exit = find_exit(room, direction)
    if not exit then
        return blocked("no_exit", string.format("这里无法前往「%s」。", direction))
    end
    -- 出口条件不满足即 Blocked（对齐 MudCommandService.cs:763-771）；单词出口别名
    -- 快路径经本函数自动生效。
    local cond_reason = evaluate_conditions(ectx, exit.conditions)
    if cond_reason then
        return blocked("condition_not_met", cond_reason)
    end
    return enter_room(ectx, exit.target_room_id)
end

local function explore(ectx, room)
    -- 世界事件引擎不在第一阶段范围（见 PLAN §9）。
    local ports = ectx.ports
    local lines = { string.format("你探查了%s，没有发生任何异常。", room.name) }
    ports.append_output(lines)
    local res = result(true, "displayed", lines[1], { room_id = room.id })
    res.lines = lines
    return res
end

------------------------------------------------------------------
-- 命令入口（对齐 MudCommandService.Execute；mud_engine.lua:607-663 verbatim）
------------------------------------------------------------------

local function story_busy_gate(ectx)
    local ports = ectx.ports
    return ports.story ~= nil and ports.story.is_busy()
end

local function execute(ectx, raw_line)
    local state = ectx.state
    local ports = ectx.ports
    if story_busy_gate(ectx) then
        return blocked("story_busy", "剧情正在进行，请先回应当前提示。")
    end

    local parsed = parse(raw_line)
    if parsed == nil then
        return failed("empty_command", "请输入命令。")
    end

    local command = parsed.name
    local argument = parsed.argument

    if command == "clear" then
        if ports.clear_output == nil then
            util.fail("mud_port_missing",
                "clear 命令触达但 clear_output 端口未提供（mud_port_missing）。")
        end
        ports.clear_output()
        return result(true, "displayed", "输出已清空。")
    end

    local state_room_id = state.current_room_id
    if state_room_id == nil or state_room_id == "" then
        return blocked("no_room", "没有活动地点。请先初始化初始房间。")
    end
    local room = get_room(ectx.content, state_room_id)
    if not room then
        return failed("room_not_found",
            string.format("当前地点「%s」不存在。", tostring(state_room_id)))
    end

    if command == "look" then
        if argument == "" then
            return look(ectx, room)
        end
        return look_at(ectx, room, argument)
    elseif command == "go" then
        if argument == "" then
            return blocked("missing_direction", "请选择方向。")
        end
        return go(ectx, room, argument)
    elseif command == "explore" then
        return explore(ectx, room)
    end

    -- 单词即出口别名 → 直接移动（对齐 C# TryFindExit 快路径）。
    if #parsed.tokens == 1 then
        local exit = find_exit(room, command)
        if exit then
            return go(ectx, room, command)
        end
    end

    if argument == "" then
        return blocked("missing_target", string.format("命令「%s」需要一个目标。", command))
    end

    return interact(ectx, room, command, argument)
end

------------------------------------------------------------------
-- 按 action id 执行（对齐 MudCommandService.ExecuteAction；:669-695 verbatim）
------------------------------------------------------------------

local function execute_action(ectx, action_id)
    local state = ectx.state
    if type(action_id) ~= "string" or action_id:gsub("^%s+", ""):gsub("%s+$", "") == "" then
        return failed("invalid_argument", "请选择一个行动。")
    end
    if story_busy_gate(ectx) then
        return blocked("story_busy", "剧情正在进行，请先回应当前提示。")
    end
    local room_id = state.current_room_id
    if room_id == nil or room_id == "" then
        return blocked("no_room", "没有活动地点。请先初始化初始房间。")
    end
    local view = build_room_view(ectx, room_id)
    if not view then
        return failed("room_not_found", string.format("当前地点「%s」不存在。", tostring(room_id)))
    end
    for _, action in ipairs(view.actions) do
        if action.id == action_id then
            if not action.is_available then
                return blocked(action.blocked_code or "action_blocked",
                    action.blocked_reason or string.format("行动「%s」被拦截。", action.name))
            end
            return execute(ectx, action.command_line)
        end
    end
    return blocked("action_not_available", string.format("行动「%s」在这里不可用。", action_id))
end

------------------------------------------------------------------
-- 初始房间（对齐 MudCommandService.EnsureInitialRoom / InitializeInitialRoom；
-- :701-716 verbatim，初始房间取 options.initial_room_id——多游戏 mud 内容不读
-- game_config，合同 §A）
------------------------------------------------------------------

local function ensure_initial_room(ectx)
    local state = ectx.state
    if story_busy_gate(ectx) then
        return blocked("story_busy", "剧情正在进行，请先回应当前提示。")
    end
    if state.current_room_id ~= nil and state.current_room_id ~= "" then
        local res = result(true, "displayed", "文本地点已初始化。")
        res.room_id = state.current_room_id
        return res
    end
    local options = ectx.options or {}
    local initial = options.initial_room_id
    if initial == nil or initial == "" then
        return blocked("no_initial_room", "未配置初始地点。")
    end
    return enter_room(ectx, initial)
end

local function enter_room_public(ectx, room_id)
    if story_busy_gate(ectx) then
        return blocked("story_busy", "剧情正在进行，请先回应当前提示。")
    end
    if type(room_id) ~= "string" or room_id == "" then
        return failed("invalid_argument", "enter_room 需要房间 id。")
    end
    return enter_room(ectx, room_id)
end

------------------------------------------------------------------
-- 装配入口：M.new(ports) -> machine（端口形状校验；机器方法经 ectx.ports 取端口）
------------------------------------------------------------------

local machine_methods = {
    execute = execute,
    execute_action = execute_action,
    build_room_view = build_room_view,
    room_lines = room_lines,
    ensure_initial_room = ensure_initial_room,
    enter_room = enter_room_public,
    condition_reason = function(ectx, conditions)
        return evaluate_conditions(ectx, conditions)
    end,
}

function M.new(ports)
    if type(ports) ~= "table" then
        util.fail("invalid_argument", "mud_machine.new 需要 ports 表。")
    end
    expect_port_fn(ports.append_output, "append_output")
    expect_port_fn(ports.publish, "publish")
    expect_port_table(ports.flags, "flags")
    expect_port_fn(ports.flags.has, "flags.has")
    expect_port_fn(ports.flags.set, "flags.set")
    expect_port_fn(ports.flags.clear, "flags.clear")
    expect_port_table(ports.journal, "journal")
    expect_port_fn(ports.journal.add, "journal.add")
    if ports.clock ~= nil then
        expect_port_table(ports.clock, "clock")
        if not util.is_integer(ports.clock.slots_per_day) or ports.clock.slots_per_day < 1 then
            util.fail("invalid_argument",
                "mud_machine ports.clock.slots_per_day 必须是正整数。")
        end
        if not util.is_array(ports.clock.slot_names)
            or #ports.clock.slot_names ~= ports.clock.slots_per_day then
            util.fail("invalid_argument",
                "mud_machine ports.clock.slot_names 必须是与 slots_per_day 等长的时辰名数组。")
        end
        expect_port_fn(ports.clock.time_slot, "clock.time_slot")
        expect_port_fn(ports.clock.absolute_slots, "clock.absolute_slots")
        expect_port_fn(ports.clock.advance, "clock.advance")
    end
    if ports.story ~= nil then
        expect_port_table(ports.story, "story")
        expect_port_fn(ports.story.is_busy, "story.is_busy")
        expect_port_fn(ports.story.segment_exists, "story.segment_exists")
        expect_port_fn(ports.story.flow_start, "story.flow_start")
    end
    if ports.rules ~= nil then
        expect_port_table(ports.rules, "rules")
        expect_port_fn(ports.rules.apply, "rules.apply")
        if ports.rules.receipt ~= nil then
            expect_port_fn(ports.rules.receipt, "rules.receipt")
        end
    end
    if ports.clear_output ~= nil then
        expect_port_fn(ports.clear_output, "clear_output")
    end
    if ports.conditions ~= nil then
        expect_port_table(ports.conditions, "conditions")
        for ctype, hook in pairs(ports.conditions) do
            if type(hook) ~= "function" then
                util.fail("invalid_argument", string.format(
                    "mud_machine ports.conditions[%s] 必须是函数。", tostring(ctype)))
            end
        end
    end

    -- 机器零存储：返回方法表（ectx.ports 为运行期唯一端口来源；ports 校验即 M.new
    -- 的职责，适配器将同一 ports 表放入 ectx）。
    local machine = { ports = ports }
    for name, fn in pairs(machine_methods) do
        machine[name] = fn
    end
    return machine
end

return M
