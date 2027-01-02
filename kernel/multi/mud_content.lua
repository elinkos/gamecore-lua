-- kernel/multi/mud_content.lua -- mud 内容子集装载 + 使能词表注入（合同
-- .zcode/optional-mud-contract.md §4.2，任务 B）。
--
-- 定位：从 kernel/content_loader.lua 提取 mud 子集（parse_time_slot_list :118-139、
-- load_condition :145-177、load_effect :179-214、load_execution :216-243、load_flow
-- :245-261、forbid_pipe :264-270、load_interactable :272-317、load_mud_rooms :319-384、
-- mud 引用解析 :433-462 的 mud 部分）为唯一装载实现，供两侧单源复用：
-- kernel/multi/mud.lua（multi 侧，按能力组合注入使能词表）与 kernel/content_loader.lua
-- （legacy 委托，词表=现全集、allow_cooldown=true）。提取而非复制（ask 明令）。
-- Checker 复用 kernel/multi/story_content.Checker（optional-story 合同 §4.2 先例），
-- 注入式共享收集器使 mud/config/story 校验错误汇入同一次聚合 fail。
--
-- 使能门（合同 §5 词表矩阵）：类型在全集但未使能 → checker:error 报
-- 「类型 X 需组合 <bridge> 桥」（消息含路径——checker:error 自动加 path 前缀——与
-- 桥名），不默认偷偷注册、不静默降级；全集外类型 → 既有"不支持"文案（逐字保留）；
-- execution 冷却>0 而 allow_cooldown=false → 报 cooldown 需 clock 桥。
--
-- opts：checker（可选注入；缺省自建并在校验失败时聚合 fail("content_invalid")，
-- 行为=content_loader.lua:492-496）、conditions/effects/flows（使能词表 {name=true}，
-- 缺省=空=全拒绝）、allow_cooldown（boolean，缺省 false）、clock（使能 time_slot 时
-- 必须提供 {slots_per_day, slot_names, slot_index}——时辰解析的数据面，multi 由
-- mud_clock kit 提供、legacy 由 kernel.clock 提供；缺失 fail invalid_argument）、
-- flow_target_exists（使能 flow 时必须提供 function(target)->boolean，目标段存在性；
-- 缺失 fail invalid_argument）。
--
-- 扩展条件注册端口（合同 .zcode/mud-time-conditions-contract.md §3.2，2026-11-22）：
-- opts.extension_conditions 可选 { [type]={bridge=非空字符串, load=fn(checker,raw,
-- path,opts)->cond|nil} }——桥注入新条件类型（现役唯一消费者=mud_time_keys 桥的
-- has_time_key/not_has_time_key）。类型全集判定=内建 M.ALL_CONDITION_TYPES ∪ 扩展键集；
-- 未使能扩展类型 → 「需组合 <bridge> 桥」；使能 → 委托 extension.load（其自带
-- unknown_keys）。注册形状非法或与内建词表冲突 → invalid_argument（装载契约缺陷，
-- 下文 clock/flow 数据面先例）。未传扩展 → 全路径行为零变（legacy 委托与纯 mud
-- 零知悉——不在冻结常量追加扩展类型，保证 legacy 错误文案零漂移）。
--
-- require 白名单（合同 §4.2 冻结）：恰 kernel.util + kernel.multi.story_content
-- （Checker 复用）。时辰数据不 require kernel.common.calendar/kernel.clock——经 opts.clock
-- 注入（机器侧经 clock 端口 slot_names，同一数据两个注入口）。

local util = require("kernel.util")
local story_content = require("kernel.multi.story_content")

local Checker = story_content.Checker

local M = {}

------------------------------------------------------------------
-- 已知全集常量（合同 §4.2：=legacy 三表全集 + transact）
------------------------------------------------------------------

-- 全集 = 校验已知类型边界（全集外 → 既有"不支持"文案）；使能词表 = 组合面
-- （全集内未使能 → 需组合 X 桥）。transact 为 multi 新词表（legacy 词表不含、
-- legacy 委托不传——legacy 内容引用 transact 时经使能门报需组合 mud_resources 桥，
-- 而非旧"不支持"文案；行为修订登记 §A）。
M.ALL_CONDITION_TYPES = {
    has_story_flag = true,
    missing_story_flag = true,
    time_slot = true,
}
M.ALL_EFFECT_TYPES = {
    text = true,
    advance_time = true,
    set_story_flag = true,
    clear_story_flag = true,
    journal = true,
    transact = true,
}
M.ALL_FLOW_TYPES = { story = true }

-- 类型 → 未使能时应组合的桥名（使能门消息用）。
local CONDITION_BRIDGES = { time_slot = "mud_clock" }
local EFFECT_BRIDGES = { advance_time = "mud_clock", transact = "mud_resources" }
local FLOW_BRIDGES = { story = "mud_story" }

-- 生命周期行为合法值集：exhaustedBehavior 与 cooldownBehavior 共用（单源，随提取
-- 迁入；content_loader.M.EXHAUSTED_BEHAVIORS/COOLDOWN_BEHAVIORS 委托引用之）。
-- "disable" 对齐 C# InteractionExecutionPolicyDefinition.cs:11,13,20-24——可见但不可用；
-- 缺省均为 "show"（与 C# 默认 "disable" 行为等价：引擎 is_hide 只认 "hide"）。
M.EXHAUSTED_BEHAVIORS = { show = true, hide = true, disable = true }
M.COOLDOWN_BEHAVIORS = M.EXHAUSTED_BEHAVIORS

------------------------------------------------------------------
-- 时辰解析（content_loader.lua:118-139 verbatim；时序数据经 opts.clock 注入）
------------------------------------------------------------------

local function parse_time_slot_list(checker, value, path, opts)
    if not util.is_array(value) or #value == 0 then
        checker:error(path, "time_slots 必须是非空数组。")
        return {}
    end
    local out = {}
    for i, raw in ipairs(value) do
        local slot
        if type(raw) == "number" and util.is_integer(raw) then
            slot = raw
        elseif type(raw) == "string" then
            slot = opts.clock.slot_index[string.lower(raw)]
        end
        if not slot or slot < 0 or slot >= opts.clock.slots_per_day then
            checker:error(path .. "[" .. i .. "]",
                "时辰必须是 0..11 整数或 zi/chou/.../hai 名称。")
        else
            out[#out + 1] = slot
        end
    end
    return out
end

------------------------------------------------------------------
-- condition / effect / execution / flow（content_loader.lua:145-261 verbatim + 使能门）
------------------------------------------------------------------

local function load_condition(checker, raw, path, opts)
    local ctype = raw.type
    -- 扩展注册端口（合同 §3.2）：内建全集外查扩展注册表（load_condition 纯局部读取，
    -- 不改冻结常量）。
    local extension = type(opts.extension_conditions) == "table"
        and opts.extension_conditions[ctype] or nil
    if type(ctype) ~= "string" or (not M.ALL_CONDITION_TYPES[ctype] and extension == nil) then
        checker:error(path .. ".type", string.format(
            "不支持的行动条件类型「%s」。支持：has_story_flag / missing_story_flag / time_slot。",
            tostring(ctype)))
        return nil
    end
    if not opts.conditions[ctype] then
        checker:error(path .. ".type", string.format(
            "条件类型「%s」需组合 %s 桥。", ctype,
            extension ~= nil and extension.bridge or CONDITION_BRIDGES[ctype]))
        return nil
    end
    local cond
    if extension ~= nil then
        -- 使能的扩展类型：形状全权委托注册装载闭包（自带 unknown_keys；返回 nil 时
        -- 上层跳过该条件——checker 已收集错误，聚合 fail 语义与内建分支一致）。
        return extension.load(checker, raw, path, opts)
    elseif ctype == "time_slot" then
        cond = {
            type = ctype,
            time_slots = parse_time_slot_list(checker, raw.timeSlots or raw.time_slots,
                path .. ".timeSlots", opts),
            message = checker:optional_string(raw, "message", path),
        }
    else
        local target = checker:require_string(raw, "targetId", path)
        if raw.targetId == nil and raw.target_id ~= nil then
            target = checker:require_string(raw, "target_id", path)
        end
        cond = {
            type = ctype,
            target_id = target,
            message = checker:optional_string(raw, "message", path),
        }
        if not cond.target_id then
            return nil
        end
    end
    checker:unknown_keys(raw, { type = true, targetId = true, target_id = true, message = true,
        timeSlots = true, time_slots = true }, path)
    return cond
end

local function load_effect(checker, raw, path, opts)
    local etype = raw.type
    if type(etype) ~= "string" or not M.ALL_EFFECT_TYPES[etype] then
        checker:error(path .. ".type", string.format(
            "不支持的行动效果类型「%s」。支持：text / advance_time / set_story_flag / clear_story_flag / journal。",
            tostring(etype)))
        return nil
    end
    if not opts.effects[etype] then
        checker:error(path .. ".type", string.format(
            "效果类型「%s」需组合 %s 桥。", etype, EFFECT_BRIDGES[etype]))
        return nil
    end
    local effect = { type = etype }
    if etype == "text" or etype == "journal" then
        local text = raw.text
        if type(text) ~= "string" or text == "" then
            checker:error(path .. ".text", etype .. " 效果必须提供非空 text。")
        else
            effect.text = text
        end
    elseif etype == "advance_time" then
        effect.time_slots = checker:optional_int(raw, "timeSlots", path, 0, 0)
        effect.days = checker:optional_int(raw, "days", path, 0, 0)
        if effect.time_slots + effect.days <= 0 then
            checker:error(path, "advance_time 必须声明正的时间消耗（timeSlots>0 或 days>0）。")
        end
    elseif etype == "set_story_flag" or etype == "clear_story_flag" then
        local target = checker:require_string(raw, "targetId", path)
        if raw.targetId == nil and raw.target_id ~= nil then
            target = checker:require_string(raw, "target_id", path)
        end
        effect.target_id = target
        if not effect.target_id then
            return nil
        end
    elseif etype == "transact" then
        -- multi 新词表（合同 §7）：{ type="transact", rule={conditions?, effects} }。
        -- 装载期仅做结构门；词表/预检/原子性/提交通知全权委托 rules:apply 冻结实现
        -- （运行期 invalid_argument/blocked/异常原样冒泡）。规则对象深拷贝规范化，
        -- 原始内容表与运行态隔离。
        local rule = raw.rule
        if type(rule) ~= "table" then
            checker:error(path .. ".rule",
                "transact 效果必须提供 rule 对象（{conditions?, effects}）。")
        else
            if rule.conditions ~= nil and type(rule.conditions) ~= "table" then
                checker:error(path .. ".rule.conditions", "必须是对象或 null。")
            end
            if type(rule.effects) ~= "table" then
                checker:error(path .. ".rule.effects", "transact 效果的 rule.effects 必须是对象。")
            end
            effect.rule = util.deepcopy(rule)
        end
    end
    local known = { type = true, text = true, targetId = true, target_id = true,
        timeSlots = true, time_slots = true, days = true, amount = true, quantity = true }
    if etype == "transact" then
        known.rule = true
    end
    checker:unknown_keys(raw, known, path)
    return effect
end

local function load_execution(checker, raw, path, opts)
    local execution = {
        max_executions = checker:optional_int(raw, "maxExecutions", path, 0, 0),
        exhausted_message = checker:optional_string(raw, "exhaustedMessage", path),
        cooldown_time_slots = checker:optional_int(raw, "cooldownTimeSlots", path, 0, 0),
        cooldown_days = checker:optional_int(raw, "cooldownDays", path, 0, 0),
        cooldown_message = checker:optional_string(raw, "cooldownMessage", path),
    }
    -- 使能门（合同 §5）：execution 冷却>0 而 allow_cooldown=false → cooldown 需 clock 桥。
    if not opts.allow_cooldown
        and (execution.cooldown_time_slots + execution.cooldown_days) > 0 then
        checker:error(path, "execution 冷却>0 需组合 mud_clock 桥。")
    end
    -- 耗尽期可见性行为（InteractionLifecycleService.cs:59）。
    local behavior = checker:optional_string(raw, "exhaustedBehavior", path, "show")
    if not M.EXHAUSTED_BEHAVIORS[behavior] then
        checker:error(path .. ".exhaustedBehavior", "必须是 show / hide / disable。")
        behavior = "show"
    end
    execution.exhausted_behavior = behavior
    -- 冷却期可见性行为：独立字段（InteractionLifecycleService.cs:73；契约 §2.5——
    -- 缺省 "show"，与耗尽期行为互不继承）。
    local cooldown_behavior = checker:optional_string(raw, "cooldownBehavior", path, "show")
    if not M.COOLDOWN_BEHAVIORS[cooldown_behavior] then
        checker:error(path .. ".cooldownBehavior", "必须是 show / hide / disable。")
        cooldown_behavior = "show"
    end
    execution.cooldown_behavior = cooldown_behavior
    checker:unknown_keys(raw, { maxExecutions = true, exhaustedMessage = true,
        exhaustedBehavior = true, cooldownTimeSlots = true, cooldownDays = true,
        cooldownMessage = true, cooldownBehavior = true }, path)
    return execution
end

local function load_flow(checker, raw, path, opts)
    local ftype = raw.type
    if type(ftype) ~= "string" or not M.ALL_FLOW_TYPES[ftype] then
        checker:error(path .. ".type", string.format(
            "不支持的交互流类型「%s」。第一阶段仅支持 story。", tostring(ftype)))
        return nil
    end
    if not opts.flows[ftype] then
        checker:error(path .. ".type", string.format(
            "交互流类型「%s」需组合 %s 桥。", ftype, FLOW_BRIDGES[ftype]))
        return nil
    end
    local target = checker:require_string(raw, "targetId", path)
    if raw.targetId == nil and raw.target_id ~= nil then
        target = checker:require_string(raw, "target_id", path)
    end
    if not target then
        return nil
    end
    checker:unknown_keys(raw, { type = true, targetId = true, target_id = true, message = true }, path)
    return { type = ftype, target_id = target }
end

-- id 禁含「|」：交互键格式为 mud:<room>|<interactable>，含竖线的 id 会破坏键解析
-- （content_loader.lua:264-270 verbatim）。
local function forbid_pipe(checker, value, path, what)
    if type(value) == "string" and value:find("|", 1, true) then
        checker:error(path, string.format("%s 的 id 不允许包含「|」（交互键分隔符）。", what))
        return false
    end
    return true
end

------------------------------------------------------------------
-- interactable / mud-rooms（content_loader.lua:272-384 verbatim，opts 透传使能词表）
------------------------------------------------------------------

local function load_interactable(checker, raw, path, opts)
    local interactable = {
        id = checker:require_string(raw, "id", path),
        name = checker:require_string(raw, "name", path),
        command = checker:optional_string(raw, "command", path, "interact"),
        description = checker:optional_string(raw, "description", path, ""),
        aliases = checker:array(raw, "aliases", path),
        conditions = {},
        effects = {},
        flow = nil,
        execution = nil,
    }
    for i, cond_raw in ipairs(checker:array(raw, "conditions", path)) do
        local cond = load_condition(checker, cond_raw, string.format("%s.conditions[%d]", path, i), opts)
        if cond then
            interactable.conditions[#interactable.conditions + 1] = cond
        end
    end
    for i, eff_raw in ipairs(checker:array(raw, "effects", path)) do
        local eff = load_effect(checker, eff_raw, string.format("%s.effects[%d]", path, i), opts)
        if eff then
            interactable.effects[#interactable.effects + 1] = eff
        end
    end
    if raw.flow ~= nil then
        if type(raw.flow) ~= "table" then
            checker:error(path .. ".flow", "必须是对象。")
        else
            interactable.flow = load_flow(checker, raw.flow, path .. ".flow", opts)
        end
    end
    if raw.execution ~= nil then
        if type(raw.execution) ~= "table" then
            checker:error(path .. ".execution", "必须是对象。")
        else
            interactable.execution = load_execution(checker, raw.execution, path .. ".execution", opts)
        end
    end
    if interactable.flow == nil and #interactable.effects == 0 then
        checker:error(path, "交互对象必须声明 flow 或 effects（至少其一）。")
    end
    forbid_pipe(checker, interactable.id, path, "交互对象")
    checker:unknown_keys(raw, { id = true, name = true, command = true, description = true,
        aliases = true, conditions = true, effects = true, flow = true, execution = true }, path)
    return interactable
end

local function load_mud_rooms(checker, raw, content, opts)
    if not util.is_array(raw) then
        checker:error("mud_rooms", "内容必须是房间数组。")
        return
    end
    for i, room_raw in ipairs(raw) do
        local path = string.format("mud_rooms[%d]", i)
        if type(room_raw) ~= "table" then
            checker:error(path, "房间必须是对象。")
        else
            local room = {
                id = checker:require_string(room_raw, "id", path),
                name = checker:require_string(room_raw, "name", path),
                description = checker:optional_string(room_raw, "description", path, ""),
                exits = {},
                interactables = {},
            }
            for j, exit_raw in ipairs(checker:array(room_raw, "exits", path)) do
                local epath = string.format("%s.exits[%d]", path, j)
                if type(exit_raw) ~= "table" then
                    checker:error(epath, "出口必须是对象。")
                else
                    local exit = {
                        direction = checker:require_string(exit_raw, "direction", epath),
                        target_room_id = checker:require_string(exit_raw, "targetRoomId", epath),
                        label = checker:optional_string(exit_raw, "label", epath, ""),
                        aliases = checker:array(exit_raw, "aliases", epath),
                        -- 出口条件（MudRoomDefinition.cs:43 出口带 Conditions）：与交互对象
                        -- 同一 load_condition 装配（契约 §4.5；元素结构一致）。
                        conditions = {},
                    }
                    for k, cond_raw in ipairs(checker:array(exit_raw, "conditions", epath)) do
                        local cond = load_condition(checker, cond_raw,
                            string.format("%s.conditions[%d]", epath, k), opts)
                        if cond then
                            exit.conditions[#exit.conditions + 1] = cond
                        end
                    end
                    checker:unknown_keys(exit_raw, { direction = true, targetRoomId = true,
                        label = true, aliases = true, conditions = true }, epath)
                    room.exits[#room.exits + 1] = exit
                end
            end
            for j, inter_raw in ipairs(checker:array(room_raw, "interactables", path)) do
                local ipath = string.format("%s.interactables[%d]", path, j)
                if type(inter_raw) ~= "table" then
                    checker:error(ipath, "交互对象必须是对象。")
                else
                    local inter = load_interactable(checker, inter_raw, ipath, opts)
                    if inter and inter.id then
                        room.interactables[#room.interactables + 1] = inter
                    end
                end
            end
            checker:unknown_keys(room_raw, { id = true, name = true, description = true,
                exits = true, interactables = true }, path)
            if room.id and forbid_pipe(checker, room.id, path, "房间") then
                if content.mud_rooms[room.id] then
                    checker:error(path, string.format("房间 id「%s」重复。", room.id))
                else
                    content.mud_rooms[room.id] = room
                end
            end
        end
    end
end

------------------------------------------------------------------
-- mud 引用解析（content_loader.lua:433-447 的 mud 部分随提取迁入；config 引用部分
-- 留在 content_loader——合同 §4.5）
------------------------------------------------------------------

local function resolve_mud_references(checker, content, opts)
    for room_id, room in pairs(content.mud_rooms) do
        for j, exit in ipairs(room.exits) do
            if exit.target_room_id and not content.mud_rooms[exit.target_room_id] then
                checker:error(string.format("mud_rooms[%s].exits[%d].targetRoomId", room_id, j),
                    string.format("目标房间「%s」不存在。", exit.target_room_id))
            end
        end
        for j, inter in ipairs(room.interactables) do
            if inter.flow and inter.flow.target_id then
                local exists = opts.flow_target_exists ~= nil
                    and opts.flow_target_exists(inter.flow.target_id) or false
                if not exists then
                    checker:error(
                        string.format("mud_rooms[%s].interactables[%d].flow.targetId", room_id, j),
                        string.format("剧情段「%s」不存在。", inter.flow.target_id))
                end
            end
        end
    end
end

------------------------------------------------------------------
-- 入口
------------------------------------------------------------------

-- raw_mud_rooms: 房间数组（JSON 解码后）；opts 见文件头。返回
-- { mud_rooms={[id]=room}, warnings }。checker 注入时不 fail（委托方统一聚合）；
-- 自建 checker 时校验失败聚合全部错误后 fail("content_invalid")
-- （行为=content_loader.lua:492-496）。
function M.load(raw_mud_rooms, opts)
    if type(opts) ~= "table" then
        util.fail("invalid_argument", "mud_content.load 需要 opts 表。")
    end
    local conditions = opts.conditions or {}
    local effects = opts.effects or {}
    local flows = opts.flows or {}
    local allow_cooldown = opts.allow_cooldown == true
    -- 使能 time_slot / flow 而缺数据面 → 装载契约缺陷（invalid_argument，非 content_invalid）。
    if conditions.time_slot and type(opts.clock) ~= "table" then
        util.fail("invalid_argument",
            "mud_content.load 使能 time_slot 条件需提供 opts.clock"
                .. "（{slots_per_day, slot_names, slot_index}）。")
    end
    if next(flows) ~= nil and type(opts.flow_target_exists) ~= "function" then
        util.fail("invalid_argument",
            "mud_content.load 使能 flow 需提供 opts.flow_target_exists（目标段存在性函数）。")
    end
    -- 扩展条件注册端口形状校验（合同 §3.2）：装载契约缺陷走 invalid_argument（非
    -- content_invalid），与上方 clock/flow 数据面同径；与内建词表冲突的注册类型拒绝
    -- （内建语义不可被扩展覆盖——运行面 mud_machine 亦同径：内建分支优先）。
    if opts.extension_conditions ~= nil then
        if type(opts.extension_conditions) ~= "table" then
            util.fail("invalid_argument",
                "mud_content.load opts.extension_conditions 必须是表"
                    .. "（{[type]={bridge=非空字符串, load=函数}}）。")
        end
        for ctype, entry in pairs(opts.extension_conditions) do
            if type(ctype) ~= "string" or not util.is_nonempty_string(ctype)
                or type(entry) ~= "table"
                or not util.is_nonempty_string(entry.bridge)
                or type(entry.load) ~= "function" then
                util.fail("invalid_argument", string.format(
                    "mud_content.load opts.extension_conditions[%s] 必须是"
                        .. " {bridge=非空字符串, load=函数}。", tostring(ctype)))
            end
            if M.ALL_CONDITION_TYPES[ctype] then
                util.fail("invalid_argument", string.format(
                    "mud_content.load opts.extension_conditions 类型「%s」与内建词表冲突。",
                    ctype))
            end
        end
    end
    local load_opts = {
        conditions = conditions,
        effects = effects,
        flows = flows,
        allow_cooldown = allow_cooldown,
        clock = opts.clock,
        flow_target_exists = opts.flow_target_exists,
        extension_conditions = opts.extension_conditions,
    }

    local checker = opts.checker
    local own_checker = checker == nil
    if own_checker then
        checker = Checker.new()
    end
    local content = { mud_rooms = {} }

    load_mud_rooms(checker, raw_mud_rooms, content, load_opts)
    resolve_mud_references(checker, content, load_opts)

    if own_checker and #checker.errors > 0 then
        util.fail("content_invalid",
            "内容校验失败，共 " .. #checker.errors .. " 处：\n  - " ..
            table.concat(checker.errors, "\n  - "))
    end

    return { mud_rooms = content.mud_rooms, warnings = checker.warnings }
end

return M
