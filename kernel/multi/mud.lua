-- kernel/multi/mud.lua -- 可选 mud 能力（房间/出口/交互作为 multi 可选能力，2026-11-22）。
-- 合同：.zcode/optional-mud-contract.md §4.3/§5/§7/§8/§9/§10（任务 C）。
--
-- 定位：把 legacy MUD（kernel/mud_engine.lua 引擎体 + kernel/content_loader.lua mud
-- 子集）接入 kernel/multi 通用底座为可选能力：执行内核经 mud_machine（端口注入）、
-- 装载经 mud_content（使能词表注入）单源复用——本文件只组装，不复制任何执行/装载逻辑。
-- 房间-only 独立会话可跑（无剧情/时钟/资源）；三桥（mud_story/mud_clock/mud_resources）
-- 显式组合才解锁对应词表（§5 使能矩阵），未组合桥而内容引用 → 装载期 content_invalid
-- （消息含「需组合 X 桥」）。
--
-- require 白名单（合同 §4.3 冻结）：kernel.util + kernel.multi.session_state +
-- kernel.multi.mud_machine + kernel.multi.mud_content。禁止 require 任何 legacy 十模块
-- 与三桥/calendar/clock 源文件（桥 kit 经 def options 注入——表深拷贝快照、函数引用
-- 保留 util.lua:51-60，闭包经 kit 表惰性解析跨拷贝存活）。
--
-- 能力形状：def(options) -> { name="mud", version=1, requires={}, setup }。options：
--   initial_room_id  非空串或 nil（缺省 nil——ensure_initial_room 无配置 → blocked
--                    no_initial_room；多游戏 mud 内容不读 game_config，合同 §A）。
--   story_kit        mud_story.wire 产物（启用 story flow 词表）。
--   clock_kit        mud_clock.wire 产物（启用 time_slot/advance_time/cooldown 词表）。
--   resources_kit    mud_resources.wire 产物（effects=true 启用 transact 词表）。
--   time_keys_kit    mud_time_keys.wire 产物（扩展条件注册端口——启用
--                    kit.condition_registrations 键集条件词表，现役=
--                    has_time_key/not_has_time_key；词表/端口按 kit 泛化派生，
--                    mud_time-conditions-contract §3.4，2026-11-22）。
--   未知键 invalid_argument。kit 形状在 def 期校验（__kind + 端口面在场），函数级
--   校验由 mud_machine.new 在 setup 期完成。
--
-- handle 冻结面（§4.3；调用约定归一：冒号/点号均支持，story.lua:494-511 先例）：
--   execute(line)/execute_action(action_id)（mud_engine.lua:607-663/:669-695 parity，
--   story 忙门经 story 端口 is_busy）、build_room_view(room_id)（:313-351 parity，
--   深拷只读）、ensure_initial_room()（:701-716 parity）、enter_room(room_id)
--   （:718-726 parity）、current_room_id()（只读）。
-- 推进重入门闩（§7，story.lua:72-77 同型）：弱键按会话表；execute/execute_action/
--   enter_room/ensure_initial_room 推进在途再入 → fail("mud_reentry")（通知回调栈内
--   再入属编程错误；跨会话互不误拦；只读查询 build_room_view/current_room_id 不受限；
--   正常与错误路径同点复位）。transact 回执恢复（§7）：机器异常路径显式查询回执，
--   committed=true 且 notified~=true → mud 节 pending_rule={key}（随存档持久化），
--   下次同 key interact 命中标记 → 跳过该 transact 重执行、清除标记、继续
--   record_execution（恰一次）；committed=false 不置标记（恢复重执行不悄悄跳过）。
--
-- 存档（§8）：节 "mud"，version=1；save_data → {current_room_id, interactions,
-- cooldowns, flags, journal[, pending_rule]}（形状=save_service.lua:40-62 超集 +
-- 新增 flags/journal/pending_rule——pending_rule 为 §7 恰一次恢复标记，非 nil 才导出）；
-- validate(data,content) 逐条返回坏档消息（save_sections 转 save_invalid）：
-- current_room_id nil 或已知房；interactions/cooldowns 键 ^mud:(.+)|(.+)$ 格式且
-- 房/交互对象存在（save_service.lua:142-163 parity）、interactions 值非负整数、
-- cooldowns 值非负数且 clock 桥未组合时必须空表（防"有冷却无时钟"坏档）；flags 值
-- boolean true；journal 行 {text} 非空串；pending_rule 为 nil 或 {key=合法交互键}。
-- load_data：整节替换由 save_sections 承担 + 对账校验同 validate；零发布零副作用。
--
-- 事件（§9，经端口 publish → session_state）：room_changed {room_id}；
-- story_state_changed {flag,set}（set/clear_story_flag 效果，state.lua:94,100 parity）；
-- journal_changed {entry={text}}（diverge：legacy entry 含 clock 四字段，multi 本批
-- 无戳）；clock_changed 由 clock 能力发布（桥/机器不代发）；story_prompt 由 story
-- 能力发布；explore 零事件 stub。
--
-- 错误边界（§10）：def/setup 期 invalid_argument；装载聚合 content_invalid（含使能门
-- 拒绝）；坏档 save_invalid；运行期 {code,message} 原样冒泡（pcall 仅服务 transact
-- 回执咨询 §7）；游戏内拒绝为 result 表。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local mud_machine = require("kernel.multi.mud_machine")
local mud_content = require("kernel.multi.mud_content")

local CAP_NAME = "mud"

-- 前向声明：setup 在 M.def 之后定义（def 返回的闭包捕获本局部，story.lua:110-111 先例）。
local setup

-- 推进重入门闩（§7，story.lua:72-77 同型）：会话状态表 -> 推进在途标记，弱键（会话
-- 弃置可回收）。机器推进期间置位——通知/桥回调栈内再入推进 → fail("mud_reentry")；
-- 跨会话互不误拦（按会话表隔离）；只读查询不受限；正常与错误路径同点复位。
local advancing = setmetatable({}, { __mode = "k" })

local M = {}

------------------------------------------------------------------
-- 词表矩阵（§5）：基座 ∪ {kit 存在所拓}
------------------------------------------------------------------

-- 基座（无桥）：独立谜题旗标自持（读 mud 节 flags）；flow 禁；cooldown 禁。
local BASE_CONDITIONS = { has_story_flag = true, missing_story_flag = true }
local BASE_EFFECTS = { text = true, set_story_flag = true, clear_story_flag = true, journal = true }

------------------------------------------------------------------
-- kit 形状校验（def 期；__kind + 端口面在场——函数级校验归 mud_machine.new）
------------------------------------------------------------------

local function check_story_kit(kit)
    if not util.is_table(kit) or kit.__kind ~= "mud_story"
        or not util.is_table(kit.story_port)
        or type(kit.story_port.is_busy) ~= "function"
        or type(kit.story_port.segment_exists) ~= "function"
        or type(kit.story_port.flow_start) ~= "function" then
        util.fail("invalid_argument",
            "mud.def options.story_kit 必须是 mud_story.wire 的产物表。")
    end
end

local function check_clock_kit(kit)
    if not util.is_table(kit) or kit.__kind ~= "mud_clock"
        or not util.is_table(kit.clock_port)
        or not util.is_table(kit.slot_data) then
        util.fail("invalid_argument",
            "mud.def options.clock_kit 必须是 mud_clock.wire 的产物表。")
    end
end

local function check_resources_kit(kit)
    if not util.is_table(kit) or kit.__kind ~= "mud_resources" then
        util.fail("invalid_argument",
            "mud.def options.resources_kit 必须是 mud_resources.wire 的产物表。")
    end
    if kit.rules_port ~= nil and (not util.is_table(kit.rules_port)
        or type(kit.rules_port.apply) ~= "function") then
        util.fail("invalid_argument",
            "mud.def options.resources_kit 的 rules_port 形状非法"
                .. "（effects=true 时须含 apply 函数）。")
    end
end

-- 扩展条件 kit（mud_time_keys.wire 产物）形状校验（合同 §3.4）：泛化按注册表键集
-- 校验（不写死类型名——类型知识全部在桥文件）；装载注册须含 {bridge=非空串, load=
-- 函数}，运行钩子须覆盖全部注册键（否则装载过而运行期落未知兜底——装配期显式拒绝）。
local function check_time_keys_kit(kit)
    if not util.is_table(kit) or kit.__kind ~= "mud_time_keys"
        or not util.is_table(kit.condition_registrations)
        or not util.is_table(kit.condition_hooks) then
        util.fail("invalid_argument",
            "mud.def options.time_keys_kit 必须是 mud_time_keys.wire 的产物表。")
    end
    for ctype, entry in pairs(kit.condition_registrations) do
        if type(ctype) ~= "string" or type(entry) ~= "table"
            or not util.is_nonempty_string(entry.bridge)
            or type(entry.load) ~= "function" then
            util.fail("invalid_argument", string.format(
                "mud.def options.time_keys_kit 的 condition_registrations[%s] 形状非法"
                    .. "（须为 {bridge=非空字符串, load=函数}）。", tostring(ctype)))
        end
        if type(kit.condition_hooks[ctype]) ~= "function" then
            util.fail("invalid_argument", string.format(
                "mud.def options.time_keys_kit 的 condition_hooks 缺注册类型「%s」的钩子"
                    .. "函数。", tostring(ctype)))
        end
    end
    for ctype, hook in pairs(kit.condition_hooks) do
        if type(ctype) ~= "string" or type(hook) ~= "function" then
            util.fail("invalid_argument",
                "mud.def options.time_keys_kit 的 condition_hooks 形状非法"
                    .. "（须为 {[条件类型]=函数}）。")
        end
    end
end

------------------------------------------------------------------
-- 目标段存在性（story_time_keys.lua:66-91 同径）：multi story 文档 {version=1,
-- segments=[…]} 按段名扫描；legacy name→segment 映射形状兼容直查。
------------------------------------------------------------------

local function segment_exists_in(content, target)
    if type(content) ~= "table" or type(content.story_segments) ~= "table" then
        return false
    end
    local doc = content.story_segments
    local segments = type(doc.segments) == "table" and doc.segments or nil
    if segments ~= nil then
        for _, seg in ipairs(segments) do
            if type(seg) == "table" and seg.name == target then
                return true
            end
        end
        return false
    end
    return doc[target] ~= nil
end

------------------------------------------------------------------
-- def 工厂（options 形状校验 + 快照）
------------------------------------------------------------------

local DEF_OPT_KEYS = { initial_room_id = true, story_kit = true, clock_kit = true,
    resources_kit = true, time_keys_kit = true }

function M.def(options)
    if options ~= nil and type(options) ~= "table" then
        util.fail("invalid_argument",
            "mud.def 需要 options 表或 nil，实际 " .. type(options) .. "。")
    end
    local opts = {}
    if options ~= nil then
        for key in pairs(options) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "mud.def options 含未知键 %s（冻结键：initial_room_id/story_kit/"
                        .. "clock_kit/resources_kit/time_keys_kit）。", tostring(key)))
            end
        end
        if options.initial_room_id ~= nil then
            if not util.is_nonempty_string(options.initial_room_id) then
                util.fail("invalid_argument",
                    "mud.def options.initial_room_id 必须是非空字符串或 nil。")
            end
            opts.initial_room_id = options.initial_room_id
        end
        if options.story_kit ~= nil then
            check_story_kit(options.story_kit)
            opts.story_kit = util.deepcopy(options.story_kit)
        end
        if options.clock_kit ~= nil then
            check_clock_kit(options.clock_kit)
            opts.clock_kit = util.deepcopy(options.clock_kit)
        end
        if options.resources_kit ~= nil then
            check_resources_kit(options.resources_kit)
            opts.resources_kit = util.deepcopy(options.resources_kit)
        end
        if options.time_keys_kit ~= nil then
            check_time_keys_kit(options.time_keys_kit)
            opts.time_keys_kit = util.deepcopy(options.time_keys_kit)
        end
    end

    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            return setup(ctx, opts)
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "mud setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "mud setup：ctx.state 应为会话状态表。")
    if type(ctx.content) ~= "table" or not util.is_array(ctx.content.mud_rooms) then
        util.fail("invalid_argument",
            "mud 能力需要 content.mud_rooms（房间数组，story.lua:262-264 同径）。")
    end
    local session = ctx.state
    local clock_kit = opts.clock_kit
    local story_kit = opts.story_kit
    local resources_kit = opts.resources_kit
    local time_keys_kit = opts.time_keys_kit

    -- 使能词表（§5）：基座 ∪ {kit 存在所拓}。未组合桥而内容引用 → 装载期
    -- content_invalid（消息含「需组合 X 桥」），不默认偷偷注册、不静默降级。
    -- 扩展条件词表按 time_keys_kit 注册键集泛化派生（不写死类型名——类型知识全部在
    -- 桥文件；与内建词表冲突的注册由 mud_content 入口校验 invalid_argument 拒绝，
    -- mud_time-conditions-contract §3.4）。
    local conditions = { has_story_flag = true, missing_story_flag = true }
    local effects = {
        text = true, set_story_flag = true, clear_story_flag = true, journal = true,
    }
    local flows = {}
    if clock_kit ~= nil then
        conditions.time_slot = true
        effects.advance_time = true
    end
    if story_kit ~= nil then
        flows.story = true
    end
    if resources_kit ~= nil and resources_kit.rules_port ~= nil then
        effects.transact = true
    end
    if time_keys_kit ~= nil then
        for ctype in pairs(time_keys_kit.condition_registrations) do
            conditions[ctype] = true
        end
    end

    -- 装载（content_invalid 原样冒泡：game.lua setup 失败即逆序回滚）。词表=基座∪
    -- {kit 所拓}；allow_cooldown=clock kit 在场；时辰数据面经 clock kit 注入。
    local loaded = mud_content.load(ctx.content.mud_rooms, {
        conditions = conditions,
        effects = effects,
        flows = flows,
        allow_cooldown = clock_kit ~= nil,
        clock = clock_kit ~= nil and clock_kit.slot_data or nil,
        extension_conditions = time_keys_kit ~= nil
            and time_keys_kit.condition_registrations or nil,
        flow_target_exists = function(target)
            return segment_exists_in(ctx.content, target)
        end,
    })
    if type(ctx.log) == "table" and type(ctx.log.warn) == "function" then
        for _, warning in ipairs(loaded.warnings) do
            ctx.log.warn(warning)
        end
    end

    -- 能力私有节（§4.3 形状冻结）：{ current_room_id, interactions, cooldowns,
    -- flags, journal }（pending_rule 缺省 nil——§7 恰一次恢复标记）。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end
    section.current_room_id = nil
    section.interactions = {}
    section.cooldowns = {}
    section.flags = {}
    section.journal = {}

    ------------------------------------------------------------------
    -- 机器端口（§4.1 形状；闭包每次现取节——restore 整节替换后节表身份变化，
    -- save_sections.lua:249-251）
    ------------------------------------------------------------------

    local ports = {
        append_output = function(lines)
            session_state.append_output(session, lines)
        end,
        publish = function(event, payload)
            session_state.publish(session, event, payload)
        end,
        clear_output = function()
            -- 通用输出缓冲就地清空（session_state 无 clear_output 面，行为对齐
            -- kernel/state.lua:58-62——清缓冲零事件）。
            for i = #session.output, 1, -1 do
                session.output[i] = nil
            end
        end,
        flags = {
            has = function(id)
                local current = session_state.section_data(session, CAP_NAME)
                return current.flags[id] == true
            end,
            set = function(id)
                local current = session_state.section_data(session, CAP_NAME)
                current.flags[id] = true
                session_state.publish(session, "story_state_changed", { flag = id, set = true })
            end,
            clear = function(id)
                local current = session_state.section_data(session, CAP_NAME)
                if current.flags[id] ~= nil then
                    current.flags[id] = nil
                    session_state.publish(session, "story_state_changed",
                        { flag = id, set = false })
                end
            end,
        },
        journal = {
            add = function(text)
                local current = session_state.section_data(session, CAP_NAME)
                current.journal[#current.journal + 1] = { text = text }
                -- journal_changed {entry={text}}（§9 diverge：无 clock 戳）。
                session_state.publish(session, "journal_changed", { entry = { text = text } })
            end,
        },
        -- 三桥端口可 nil（未组合桥）：nil 时运行期触达由机器防御 fail mud_port_missing
        -- （主门在装载期使能词表）。
        clock = clock_kit ~= nil and clock_kit.clock_port or nil,
        story = story_kit ~= nil and story_kit.story_port or nil,
        rules = (resources_kit ~= nil and resources_kit.rules_port ~= nil)
            and resources_kit.rules_port or nil,
        -- 扩展条件注册端口（mud_time-conditions-contract §3.3/§3.4）：可 nil（未组合
        -- time_keys kit——运行期未命中内建分支落既有未知兜底文案，行为零变）。
        conditions = time_keys_kit ~= nil and time_keys_kit.condition_hooks or nil,
    }
    local machine = mud_machine.new(ports)

    ------------------------------------------------------------------
    -- ectx 装配 + 推进门闩（story.lua:474-491 同型）
    ------------------------------------------------------------------

    local function build_ectx()
        return {
            state = session_state.section_data(session, CAP_NAME),
            content = loaded,
            ports = ports,
            options = { initial_room_id = opts.initial_room_id },
        }
    end

    local function machine_call(fn, ...)
        if advancing[session] then
            util.fail("mud_reentry", string.format(
                "mud 推进重入：本会话 mud 同步推进栈内（通知/桥回调）禁止再次调用"
                    .. " execute/execute_action/enter_room/ensure_initial_room。"))
        end
        advancing[session] = true
        local ok, outcome = pcall(fn, build_ectx(), ...)
        advancing[session] = nil -- 门闩复位：正常与错误路径同点清除
        if not ok then
            error(outcome, 0)
        end
        return outcome
    end

    ------------------------------------------------------------------
    -- handle（调用约定归一：冒号/点号均支持，story.lua:499-511 先例）
    ------------------------------------------------------------------

    local handle = {}

    local function arg1(first, second)
        if first == handle then
            return second
        end
        return first
    end

    -- explore 判定（world-events-effects-contract.md §2/§3.2）：动词 explore/search
    -- 或动作 kind/id=="explore"。机器结果无命令身份（displayed outcome 由 look/清屏
    -- 共享），判据由包装层补足；机器零改动零发布。
    local function line_is_explore(raw)
        local verb = type(raw) == "string" and string.match(raw, "^%s*([^%s]+)") or nil
        if verb == nil then
            return false
        end
        verb = string.lower(verb)
        return verb == "explore" or verb == "search"
    end

    local function action_is_explore(action)
        if action == "explore" then
            return true
        end
        return type(action) == "table"
            and (action.kind == "explore" or action.id == "explore")
    end

    local function publish_explored_if_success(res)
        if res ~= nil and res.success == true and type(res.room_id) == "string" then
            -- 成功 explore 恰发一次 mud_explored{room_id}（能力层发布，mud_reentry
            -- 同径；探查已发生，发布异常原样冒泡不回滚——battle_started 同径）。
            session_state.publish(session, "mud_explored", { room_id = res.room_id })
        end
    end

    function handle.execute(first, second)
        local res = machine_call(machine.execute, arg1(first, second))
        if line_is_explore(arg1(first, second)) then
            publish_explored_if_success(res)
        end
        return res
    end

    function handle.execute_action(first, second)
        local input = arg1(first, second)
        local res = machine_call(machine.execute_action, input)
        if action_is_explore(input) then
            publish_explored_if_success(res)
        end
        return res
    end

    -- 只读查询不受限（§7）：视图构建零状态写入。
    function handle.build_room_view(first, second)
        local view = machine.build_room_view(build_ectx(), arg1(first, second))
        if view == nil then
            return nil
        end
        return util.deepcopy(view) -- 深拷只读（§4.3）
    end

    function handle.ensure_initial_room()
        return machine_call(machine.ensure_initial_room)
    end

    function handle.enter_room(first, second)
        return machine_call(machine.enter_room, arg1(first, second))
    end

    function handle.current_room_id()
        local current = session_state.section_data(session, CAP_NAME)
        return current.current_room_id
    end

    ------------------------------------------------------------------
    -- 存档回调（save_sections 冻结机制自动调用；点/冒号调用均支持）
    ------------------------------------------------------------------

    -- 导出（§8；形状=save_service.lua:40-62 超集 + flags/journal + pending_rule）。
    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local current = session_state.section_data(st, CAP_NAME)
        local data = {
            current_room_id = current.current_room_id,
            interactions = util.deepcopy(current.interactions),
            cooldowns = util.deepcopy(current.cooldowns),
            flags = util.deepcopy(current.flags),
            journal = util.deepcopy(current.journal),
        }
        if current.pending_rule ~= nil then
            data.pending_rule = util.deepcopy(current.pending_rule) -- §7 恰一次恢复标记
        end
        return data
    end

    -- 交互键引用完整性校验（save_service.lua:142-159 parity）：解析 room+interactable
    -- 并确认均存在于当前内容。返回坏档消息（nil=合法）。
    local function interaction_key_message(key)
        local room_id, inter_id = string.match(key, "^mud:(.+)|(.+)$")
        if not room_id or room_id == "" or not inter_id or inter_id == "" then
            return string.format("mud 键「%s」不符合 mud:<room>|<interactable> 格式。",
                tostring(key))
        end
        local room = loaded.mud_rooms[room_id]
        if not room then
            return string.format("mud 键「%s」引用的房间「%s」在当前内容中不存在。",
                tostring(key), room_id)
        end
        for _, interactable in ipairs(room.interactables) do
            if interactable.id == inter_id then
                return nil
            end
        end
        return string.format("mud 键「%s」引用的交互对象「%s」在房间「%s」中不存在。",
            tostring(key), inter_id, room_id)
    end

    local SAVE_KEYS = { current_room_id = true, interactions = true, cooldowns = true,
        flags = true, journal = true, pending_rule = true }

    -- 存档数据校验（§8 逐条返回消息；save_sections 转 save_invalid）：合法返回 nil。
    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return string.format("mud 存档 data 必须是表，实际 %s。", type(data))
        end
        for key in pairs(data) do
            if not SAVE_KEYS[key] then
                return string.format("mud 存档含未知键：%s。", tostring(key))
            end
        end
        if data.current_room_id ~= nil then
            if type(data.current_room_id) ~= "string" or data.current_room_id == "" then
                return string.format(
                    "mud.current_room_id 必须是非空字符串或 null，实际 %s。",
                    tostring(data.current_room_id))
            end
            if loaded.mud_rooms[data.current_room_id] == nil then
                return string.format("mud.current_room_id「%s」在当前内容中不存在。",
                    data.current_room_id)
            end
        end
        if type(data.interactions) ~= "table" then
            return "mud.interactions 必须是对象。"
        end
        for key, count in pairs(data.interactions) do
            if type(key) ~= "string" then
                return string.format("mud.interactions 键必须是字符串，实际 %s。", tostring(key))
            end
            local key_message = interaction_key_message(key)
            if key_message ~= nil then
                return key_message
            end
            if not util.is_integer(count) or count < 0 then
                return string.format("mud.interactions[\"%s\"] 必须是非负整数，实际 %s。",
                    key, tostring(count))
            end
        end
        if type(data.cooldowns) ~= "table" then
            return "mud.cooldowns 必须是对象。"
        end
        local cooldown_count = 0
        for key, at in pairs(data.cooldowns) do
            cooldown_count = cooldown_count + 1
            if type(key) ~= "string" then
                return string.format("mud.cooldowns 键必须是字符串，实际 %s。", tostring(key))
            end
            local key_message = interaction_key_message(key)
            if key_message ~= nil then
                return key_message
            end
            if type(at) ~= "number" or at < 0 then
                return string.format("mud.cooldowns[\"%s\"] 必须是非负数，实际 %s。",
                    key, tostring(at))
            end
        end
        if clock_kit == nil and cooldown_count > 0 then
            return "mud.cooldowns 非空但本会话未组合 mud_clock 桥（防「有冷却无时钟」坏档）。"
        end
        if type(data.flags) ~= "table" then
            return "mud.flags 必须是对象。"
        end
        for name, value in pairs(data.flags) do
            if type(name) ~= "string" or name == "" then
                return "mud.flags 键必须是非空字符串。"
            end
            if value ~= true then
                return string.format("mud.flags[\"%s\"] 必须为 boolean true。", tostring(name))
            end
        end
        if type(data.journal) ~= "table" or not util.is_array(data.journal) then
            return "mud.journal 必须是数组。"
        end
        for i, entry in ipairs(data.journal) do
            if type(entry) ~= "table" or type(entry.text) ~= "string" or entry.text == "" then
                return string.format("mud.journal[%d] 必须是 {text=非空字符串}。", i)
            end
        end
        if data.pending_rule ~= nil then
            if type(data.pending_rule) ~= "table" then
                return "mud.pending_rule 必须是对象或 null。"
            end
            if type(data.pending_rule.key) ~= "string" then
                return "mud.pending_rule.key 必须是字符串。"
            end
            local key_message = interaction_key_message(data.pending_rule.key)
            if key_message ~= nil then
                return key_message
            end
        end
        return nil
    end

    -- 对账（§8）：整节替换已由 save_sections 承担（save_sections.lua:249-251）；本节
    -- 全为纯数据、无帧栈重建（story 节的同型步骤不适用）；对账校验同 validate。
    -- 零发布零副作用。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "mud load_data 需要 state 表。")
        local message = handle.validate(data)
        if message ~= nil then
            util.fail("save_invalid", message)
        end
    end

    return handle
end

return M
