-- kernel/multi/story.lua -- 可选 story 能力（对白/选择/分支/jump/旗标/挂起恢复）。
-- 本批合同 .zcode/optional-story-contract.md §4.3/§5/§6/§7/§8/§9/§10（任务 C）。
--
-- 定位：把 legacy 剧情（kernel/story_engine.lua + kernel/story_predicates.lua +
-- kernel/content_loader.lua 的 story 子集）接入 kernel/multi 通用底座为可选能力，
-- 支持独立无 mud/clock/time_keys/resources 会话（内容仅 story 文档）。执行内核经
-- story_machine（5 注入端口）、装载经 story_content（注入式注册表）单源复用——本文件
-- 只组装，不复制任何执行/装载逻辑。
--
-- require 白名单（合同 §4.3 冻结）：kernel.util + kernel.multi.session_state +
-- kernel.multi.story_machine + kernel.multi.story_content + kernel.common.expr。禁止 require
-- 任何 legacy 十模块与资源族源文件（kernel.common.expr 为零依赖纯库，不在禁列——
-- kernel/multi/resources/expression.lua:12-14 已确立该先例）。
--
-- 能力形状：def(options) -> { name="story", version=1, requires={}, setup }。
-- options（均可选，def() 期形状校验，表入参深拷贝快照、函数引用保留）：
--   step_budget      ≥1 整数；缺省 MAX_EXECUTED_STEPS=100000；不入档（恢复重计）。
--   placeholders     只读表 name→string（文本插值）。
--   variables        只读基础变量：表 name→boolean|number|string 或 fn(name)->值
--                    （仅经表达式 when 的变量通道可读；节内 flags 优先）。
--   predicates       宿主谓词桥 {[name]={arity=正整数, fn=function(args)->boolean}}
--                    （资源/time_keys 条件仅经此桥注入；未注入而内容使用 → 装载期
--                    content_invalid——声明性探针，对齐 expression.lua 硬约束 5）。
--   commands         宿主命令桥 {[name]={arity={min,max}|nil, fn=function(args)}}。
--   allow_expr_when  boolean，缺省 true（字符串 when 的表达式形式开关）。
-- 内建谓词仅 has_flag/not_has_flag（严格 boolean true，语义=story_predicates.lua:26-28，
-- 读节内 variables）；内建命令仅 set_flag/clear_flag/log。宿主桥与内建同名 → def()
-- 期 invalid_argument（内建语义冻结，不被静默覆盖）。
--
-- 存档（§7）：节 "story"，save_data={variables,completed,last_story_id,runtime=
-- {segment_id,cursor,pending[,applied_command]}}（形状=save_service.lua:81-87 +
-- 2026-11-22 提交握手恢复标记可选键；executed_steps 剔除）。
-- validate(data,content) 逐条返回消息（save_sections 转 save_invalid）：变量/completed
-- boolean true、completed/last_story_id/runtime.segment_id 已知段、坏游标经
-- frames_from_cursor 全分支复用重建、pending kind/与游标末端步骤一致/prompt_id 重算一致。
-- load_data 做对账重建：恢复形态 runtime（游标）重建为帧栈形态（executed_steps 置空
-- → 恢复后从 0 重计）——save_sections 已整节替换节表，游标→帧栈这一步底座不做，
-- 能力必须自建（合同 §4.3"load_data 不需要"以本对账回调实现，登记 §A diverge）。
-- 挂起存档默认允许（busy 时 runtime 一并入档）；"busy 默认拒存"是 legacy 引擎层策略
-- （kernel/init.lua:400-405），不进本能力——宿主自检 is_busy()（有意 diverge，合同 §7）。
--
-- 事件（§9，经 session_state.publish）：set_flag/clear_flag → "story_state_changed"
-- {flag,set}；完成 → "story_state_changed" {segment_completed=id}；log → "story_log"
-- {segment_id,text}（文本同时写通用输出缓冲；无 clock 字段、不绑 clock_changed）。
--
-- 错误边界（§10）：装载聚合 content_invalid（含 expr 解析折叠）；运行期 {code,message}
-- 原样冒泡不 pcall 不转译；游戏内拒绝为 result 表（not_waiting/stale_prompt/
-- invalid_choice/story_busy）；宿主桥回调异常原样冒泡。
--
-- 提交握手（2026-11-22 剧情命令恢复批，修订 optional-story-contract §A/story-resources
-- §4 旧"无需接线修正"结论）：宿主命令桥可携带可选 receipt 回执钩子
-- （options.commands[name].receipt 函数）——命令异常后适配层 pcall 只为【显式查询提交
-- 回执】（不凭异常类型猜测），回执表明"已提交但通知未完成"（committed=true 且
-- notified~=true，由 transact/txn_gate 按段写入）时在 runtime 置可持久化恢复标记
-- applied_command=true：机器消费标记跳过重执行（story_machine exec_step），扣款/领奖
-- 恰一次；未提交（blocked/内部错误回滚）不置标记——恢复时重执行，不悄悄跳过。
-- 由此挂起存档不变量修订：pending=nil 的 mid-advance 恢复态可入档（validate 按
-- applied_command 严格校验：只允许 true、与 pending 互斥、游标末端必须为命令步）。
-- 配套面（同批）：resume() 从游标重驱机器（恢复入口）；start/reply/resume 加会话级
-- 推进重入门闩（同步命令/事务通知回调栈内再入 → fail story_reentry，跨会话互不误拦，
-- 只读查询不受限）；危险栈（事务窗口在途）内存档拒绝由 story_resources 桥承担
-- （save_in_transaction）。原样冒泡保持：pcall 仅用于回执咨询，异常值不改形。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local story_machine = require("kernel.multi.story_machine")
local story_content = require("kernel.multi.story_content")
local expr = require("kernel.common.expr")

local CAP_NAME = "story"

-- 推进重入门闩（2026-11-22 提交握手批）：会话状态表 -> 推进在途标记，弱键（会话弃置
-- 可回收）。machine_call 推进期间置位——同步命令桥回调/事务通知回调栈内再入
-- start/reply/resume → fail("story_reentry")（编程错误，与 transact_reentry 同型）；
-- 跨会话互不误拦（按会话表隔离）；只读查询（pending_prompt/is_busy/flags_view/
-- last_story_id/is_segment_completed）不受限；正常与错误路径同点复位（pcall 后必清）。
local advancing = setmetatable({}, { __mode = "k" })

local M = {}

------------------------------------------------------------------
-- 内建注册表（缺省面冻结：无 time_keys 谓词/命令、无资源条件——仅宿主桥可注入）
------------------------------------------------------------------

local DEFAULT_PRED_ARITY = { has_flag = 1, not_has_flag = 1 }
local DEFAULT_COMMAND_NAMES = { "set_flag", "clear_flag", "log" }

-- 内建命令装载校验（1 个非空字符串参数；文案对齐 legacy check_string_command）。
local function check_one_string_command(checker, name, args, path)
    for i, arg in ipairs(args) do
        if type(arg) ~= "string" then
            checker:error(string.format("%s.args[%d]", path, i), "参数必须是字符串。")
        end
    end
    if #args ~= 1 or type(args[1]) ~= "string" or args[1] == "" then
        checker:error(path .. ".args", string.format("命令 %s 需要且只需要 1 个非空字符串参数。", name))
    end
end

local DEFAULT_COMMANDS = {
    set_flag = { arity = { 1, 1 }, check = check_one_string_command },
    clear_flag = { arity = { 1, 1 }, check = check_one_string_command },
    log = { arity = { 1, 1 }, check = check_one_string_command },
}

------------------------------------------------------------------
-- def 工厂（options 形状校验 + 快照）
------------------------------------------------------------------

-- 前向声明：setup 在 M.def 之后定义（def 返回的闭包捕获本局部）。
local setup

local DEF_OPT_KEYS = {
    step_budget = true, placeholders = true, variables = true,
    predicates = true, commands = true, allow_expr_when = true,
}

function M.def(options)
    if options ~= nil and type(options) ~= "table" then
        util.fail("invalid_argument",
            "story.def 需要 options 表或 nil，实际 " .. type(options) .. "。")
    end
    local opts = { allow_expr_when = true }
    if options ~= nil then
        for key in pairs(options) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "story.def options 含未知键 %s（冻结键：step_budget/placeholders/variables/"
                        .. "predicates/commands/allow_expr_when）。", tostring(key)))
            end
        end
        if options.step_budget ~= nil then
            if not util.is_integer(options.step_budget) or options.step_budget < 1 then
                util.fail("invalid_argument",
                    "story.def options.step_budget 必须是不小于 1 的整数。")
            end
            opts.step_budget = options.step_budget
        end
        if options.placeholders ~= nil then
            if type(options.placeholders) ~= "table" then
                util.fail("invalid_argument",
                    "story.def options.placeholders 必须是表（name→string）。")
            end
            for name, value in pairs(options.placeholders) do
                if type(name) ~= "string" or name == "" or type(value) ~= "string" then
                    util.fail("invalid_argument",
                        "story.def options.placeholders 键值必须为非空字符串→字符串。")
                end
            end
            opts.placeholders = util.deepcopy(options.placeholders)
        end
        if options.variables ~= nil then
            local tv = type(options.variables)
            if tv == "table" then
                for name, value in pairs(options.variables) do
                    if type(name) ~= "string" or name == "" then
                        util.fail("invalid_argument",
                            "story.def options.variables 键必须是非空字符串。")
                    end
                    local vt = type(value)
                    if vt ~= "boolean" and vt ~= "number" and vt ~= "string" then
                        util.fail("invalid_argument", string.format(
                            "story.def options.variables[\"%s\"] 值类型必须为 boolean/number/string。",
                            tostring(name)))
                    end
                end
                opts.variables = util.deepcopy(options.variables)
            elseif tv == "function" then
                opts.variables = options.variables
            else
                util.fail("invalid_argument",
                    "story.def options.variables 必须是表（name→三型值）或函数（name→值）。")
            end
        end
        if options.predicates ~= nil then
            if type(options.predicates) ~= "table" then
                util.fail("invalid_argument",
                    "story.def options.predicates 必须是表 {[name]={arity=正整数, fn=function}}。")
            end
            for name, bridge in pairs(options.predicates) do
                if type(name) ~= "string" or name == "" then
                    util.fail("invalid_argument", "story.def options.predicates 键必须是非空字符串。")
                end
                if type(bridge) ~= "table" or not util.is_integer(bridge.arity)
                    or bridge.arity < 1 or type(bridge.fn) ~= "function" then
                    util.fail("invalid_argument", string.format(
                        "story.def options.predicates[\"%s\"] 必须是 {arity=正整数, fn=function(args)->boolean}。",
                        tostring(name)))
                end
                if DEFAULT_PRED_ARITY[name] ~= nil then
                    util.fail("invalid_argument", string.format(
                        "story.def options.predicates 与内建谓词同名：%s（内建语义冻结）。", tostring(name)))
                end
            end
            opts.predicates = util.deepcopy(options.predicates)
        end
        if options.commands ~= nil then
            if type(options.commands) ~= "table" then
                util.fail("invalid_argument",
                    "story.def options.commands 必须是表 {[name]={arity={min,max}|nil, fn=function}}。")
            end
            for name, bridge in pairs(options.commands) do
                if type(name) ~= "string" or name == "" then
                    util.fail("invalid_argument", "story.def options.commands 键必须是非空字符串。")
                end
                if type(bridge) ~= "table" or type(bridge.fn) ~= "function" then
                    util.fail("invalid_argument", string.format(
                        "story.def options.commands[\"%s\"] 必须是 {arity={min,max}|nil, fn=function(args)}。",
                        tostring(name)))
                end
                if bridge.arity ~= nil then
                    local a = bridge.arity
                    if type(a) ~= "table" or not util.is_integer(a[1]) or not util.is_integer(a[2])
                        or a[1] < 0 or a[2] < a[1] then
                        util.fail("invalid_argument", string.format(
                            "story.def options.commands[\"%s\"].arity 必须是 {min,max}（min≤max）。",
                            tostring(name)))
                    end
                end
                for _, default_name in ipairs(DEFAULT_COMMAND_NAMES) do
                    if name == default_name then
                        util.fail("invalid_argument", string.format(
                            "story.def options.commands 与内建命令同名：%s（内建语义冻结）。", tostring(name)))
                    end
                end
                -- 提交回执钩子（2026-11-22 提交握手批，可选）：命令异常后适配层显式
                -- 查询（committed/notified，见 txn_gate 回执节）；缺省 nil=无回执面
                -- （异常原样冒泡，无恢复标记语义）。
                if bridge.receipt ~= nil and type(bridge.receipt) ~= "function" then
                    util.fail("invalid_argument", string.format(
                        "story.def options.commands[\"%s\"].receipt 必须是函数或 nil"
                            .. "（提交回执钩子）。", tostring(name)))
                end
            end
            opts.commands = util.deepcopy(options.commands)
        end
        if options.allow_expr_when ~= nil then
            if type(options.allow_expr_when) ~= "boolean" then
                util.fail("invalid_argument", "story.def options.allow_expr_when 必须是 boolean。")
            end
            opts.allow_expr_when = options.allow_expr_when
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
-- setup(ctx) -> handle
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "story setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "story setup：ctx.state 应为会话状态表。")
    if type(ctx.content) ~= "table" or type(ctx.content.story_segments) ~= "table" then
        util.fail("invalid_argument",
            "story 能力需要 content.story_segments（story 文档表 {version=1, segments=[…]}）。")
    end
    local session = ctx.state

    -- 装载注册表（缺省 + 宿主桥；def() 期已拒绝同名覆盖）。支持清单文本按
    -- "内建声明序 + 宿主桥名字节序"拼装（表遍历无序，需显式排序保证确定性）。
    local preds = {
        has_flag = { arity = 1 },
        not_has_flag = { arity = 1 },
    }
    local commands = {
        set_flag = { arity = { 1, 1 }, check = check_one_string_command },
        clear_flag = { arity = { 1, 1 }, check = check_one_string_command },
        log = { arity = { 1, 1 }, check = check_one_string_command },
    }
    local host_pred_names, host_command_names = {}, {}
    for name in pairs(opts.predicates or {}) do
        host_pred_names[#host_pred_names + 1] = name
    end
    for name in pairs(opts.commands or {}) do
        host_command_names[#host_command_names + 1] = name
    end
    table.sort(host_pred_names)
    table.sort(host_command_names)
    for _, name in ipairs(host_pred_names) do
        preds[name] = { arity = opts.predicates[name].arity, string_args = false }
    end
    for _, name in ipairs(host_command_names) do
        commands[name] = { arity = opts.commands[name].arity }
    end
    local pred_text_parts = { "has_flag", "not_has_flag" }
    for _, name in ipairs(host_pred_names) do
        pred_text_parts[#pred_text_parts + 1] = name
    end
    local command_text_parts = {}
    for _, name in ipairs(DEFAULT_COMMAND_NAMES) do
        command_text_parts[#command_text_parts + 1] = name
    end
    for _, name in ipairs(host_command_names) do
        command_text_parts[#command_text_parts + 1] = name
    end

    -- 装载（content_invalid 原样冒泡：game.lua setup 失败即逆序回滚）。
    local loaded = story_content.load(ctx.content.story_segments, {
        preds = preds,
        preds_text = table.concat(pred_text_parts, " / "),
        commands = commands,
        commands_text = table.concat(command_text_parts, " / "),
        allow_expr = opts.allow_expr_when,
    })
    if type(ctx.log) == "table" and type(ctx.log.warn) == "function" then
        for _, warning in ipairs(loaded.warnings) do
            ctx.log.warn(warning)
        end
    end

    -- 能力私有节（§4.3 形状冻结）：{ variables, completed, last_story_id, runtime }。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end
    section.variables = {}
    section.completed = {}
    section.last_story_id = nil
    section.runtime = nil

    local function publish(event, payload)
        session_state.publish(session, event, payload)
    end

    ------------------------------------------------------------------
    -- 表达式 env（§5）：每次求值现建；变量/谓词只读注入，零写 API 面
    ------------------------------------------------------------------

    -- 变量通道：节内 flags（boolean）覆盖宿主只读基础变量；其余 nil → EXPRT_VAR_UNKNOWN。
    local function build_expr_env(senv)
        local host_variables = opts.variables
        local function variables(name)
            local value = senv.variables[name]
            if value ~= nil then
                return value
            end
            if type(host_variables) == "function" then
                return host_variables(name)
            elseif type(host_variables) == "table" then
                return host_variables[name]
            end
            return nil
        end
        local predicates = {
            has_flag = function(args)
                return senv.variables[args[1]] == true
            end,
            not_has_flag = function(args)
                return not (senv.variables[args[1]] == true)
            end,
        }
        local arity = { has_flag = 1, not_has_flag = 1 }
        for name, bridge in pairs(opts.predicates or {}) do
            predicates[name] = function(args)
                return bridge.fn(args)
            end
            arity[name] = bridge.arity
        end
        return { variables = variables, predicates = predicates, arity = arity }
    end

    ------------------------------------------------------------------
    -- 机器 ectx（每次调用装配：on_log 端口经闭包 ectx 读机器独占写的活 runtime，
    -- jump 换段后 segment_id 即新段；senv=节表原样透传）
    ------------------------------------------------------------------

    local function build_ectx(current)
        local ectx
        ectx = {
            runtime = current.runtime,
            content = loaded,
            placeholders = opts.placeholders,
            senv = current,
            step_budget = opts.step_budget, -- nil → 机器缺省 MAX_EXECUTED_STEPS
            ports = {
                evaluate_when = function(when, senv)
                    local name = when.name
                    if name == "has_flag" then
                        return senv.variables[when.args[1]] == true
                    elseif name == "not_has_flag" then
                        return not (senv.variables[when.args[1]] == true)
                    end
                    local bridge = opts.predicates and opts.predicates[name] or nil
                    if bridge == nil then
                        -- 装载期已拒绝未知谓词；到达此处属于内核缺陷。
                        util.fail("invalid_argument", "未知谓词：" .. tostring(name))
                    end
                    -- 谓词通道严格 boolean（§5）：非 boolean 响亮拒绝，不静默真值化。
                    local value = bridge.fn(when.args)
                    if value ~= true and value ~= false then
                        util.fail("invalid_argument", string.format(
                            "宿主谓词 %s 必须返回 boolean，实际 %s。",
                            tostring(name), tostring(value)))
                    end
                    return value
                end,
                eval_expr = function(ast, senv)
                    -- EXPRT_* 结构化错误原样冒泡；预算沿用 expr 冻结缺省。
                    return expr.evaluate(ast, build_expr_env(senv))
                end,
                exec_command = function(name, args, senv)
                    if name == "set_flag" then
                        local flag = args[1]
                        if not util.is_nonempty_string(flag) then
                            util.fail("invalid_argument", "set_flag 需要非空字符串旗标名。")
                        end
                        senv.variables[flag] = true
                        publish("story_state_changed", { flag = flag, set = true })
                    elseif name == "clear_flag" then
                        local flag = args[1]
                        if not util.is_nonempty_string(flag) then
                            util.fail("invalid_argument", "clear_flag 需要非空字符串旗标名。")
                        end
                        if senv.variables[flag] ~= nil then
                            senv.variables[flag] = nil
                            publish("story_state_changed", { flag = flag, set = false })
                        end
                    else
                        local bridge = opts.commands and opts.commands[name] or nil
                        if bridge == nil then
                            -- 装载期已拒绝未知命令；到达此处属于内核缺陷。
                            util.fail("invalid_argument", "未知剧情命令：" .. tostring(name))
                        end
                        -- 宿主命令异常原样冒泡（§10）：pcall 仅服务于异常路径的提交回执
                        -- 咨询（2026-11-22 提交握手批；明确回执，不凭异常类型猜测）——
                        -- 回执表明"已提交但通知未完成"时在 runtime 置可持久化恢复标记
                        -- applied_command（机器消费跳过重执行、存档校验据此接受 pending=
                        -- nil 恢复态）。回执钩子自身失败不掩盖原异常（原值不改形）。
                        local ok, err = pcall(bridge.fn, args)
                        if ok then
                            return
                        end
                        if type(bridge.receipt) == "function" and ectx.runtime ~= nil then
                            local rok, receipt = pcall(bridge.receipt)
                            if rok and type(receipt) == "table"
                                and receipt.committed == true and receipt.notified ~= true then
                                ectx.runtime.applied_command = true
                            end
                        end
                        error(err, 0)
                    end
                end,
                mark_completed = function(segment_id, senv)
                    senv.completed[segment_id] = true
                    senv.last_story_id = segment_id
                    publish("story_state_changed", { segment_completed = segment_id })
                end,
                on_log = function(text, senv)
                    -- 文本写通用输出缓冲（不参与存档）+ 发布 story_log（§9；无 clock 字段）。
                    session_state.append_output(session, { text })
                    local segment_id = ectx.runtime ~= nil and ectx.runtime.segment_id or nil
                    publish("story_log", { segment_id = segment_id, text = text })
                end,
            },
        }
        return ectx
    end

    -- 机器调用 + runtime 同步 + 原样重抛：机器对 ectx.runtime 的赋值（start 建新表、
    -- 完成置 nil）是适配方同步点（合同 §A）；pcall 保证【错误路径】同步不丢——
    -- 预算截断/防御失败时 runtime 保留（"中断不吞运行时"，606 [预算⑰] 同径）。
    -- 推进重入门闩（2026-11-22 提交握手批）：推进在途标记按会话置位/复位（pcall 后
    -- 同点清除=异常路径必复位）——同步命令桥回调/事务通知回调栈内再入推进 →
    -- fail("story_reentry")；build_ectx 无宿主调用点，置闩前装配零重入风险。
    local function machine_call(machine_fn, ...)
        local current = session_state.section_data(session, CAP_NAME)
        local ectx = build_ectx(current)
        if advancing[session] then
            util.fail("story_reentry", string.format(
                "story 推进重入：本会话剧情同步推进栈内（命令桥回调/事务通知回调）禁止"
                    .. "再次调用 start/reply/resume——如需恢复已提交命令，请在外层捕获"
                    .. "异常后经 resume 继续（恢复标记已在置）。"))
        end
        advancing[session] = true
        local ok, outcome = pcall(machine_fn, ectx, ...)
        current.runtime = ectx.runtime
        advancing[session] = nil -- 门闩复位：正常与错误路径同点清除
        if not ok then
            error(outcome, 0)
        end
        return outcome
    end

    ------------------------------------------------------------------
    -- handle（调用约定归一：冒号/点号均支持，multi_puzzle.lua:131-144 先例）
    ------------------------------------------------------------------

    local handle = {}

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

    -- 启动剧情段（story_engine.lua:331-346 parity）：{status="prompt",prompt}|
    -- {status="completed",segment_id}|{status="blocked",code="story_busy"}；
    -- 段不存在抛 invalid_argument（宿主责任）。
    function handle.start(first, second)
        local segment_id = arg1(first, second)
        if not util.is_nonempty_string(segment_id) then
            util.fail("invalid_argument",
                "story start 需要 segment_id（非空字符串），实际 " .. tostring(segment_id) .. "。")
        end
        return machine_call(story_machine.start, segment_id)
    end

    -- 回应当前提示（story_engine.lua:350-385 parity）：{success=true,status=…,prompt/
    -- segment_id}|{success=false,code,message}（not_waiting/stale_prompt/invalid_choice）。
    function handle.reply(first, second, third)
        local prompt_id, payload = arg2(first, second, third)
        return machine_call(story_machine.reply, prompt_id, payload)
    end

    -- 从游标重驱机器（2026-11-22 提交握手批恢复入口）：mid-advance 恢复态（pending=
    -- nil、游标停留于中断步）经 resume 继续——已提交命令（runtime.applied_command=true）
    -- 被机器消费标记跳过重执行（不重复扣款/领奖），未提交命令（blocked/内部错误回滚态，
    -- 无标记）重执行（不悄悄跳过）；分支/对白步按既有 exec_step 语义重放（只读分派/
    -- 重发提示）。返回与 start 同形：{status="prompt",prompt}|{status="completed",
    -- segment_id}；无运行时 → {success=false,code="not_waiting"}；挂起中（pending 在场）
    -- → 游标未动、原样重发当前提示（prompt_id 重算一致）。步数预算沿用 in-session
    -- 计数（restore 后从 0 重计，既有口径）。
    function handle.resume()
        local current = session_state.section_data(session, CAP_NAME)
        if current.runtime == nil then
            return { success = false, code = "not_waiting",
                message = "当前没有可继续的剧情运行时（story 未在播放中）。" }
        end
        return machine_call(story_machine.advance)
    end

    -- 当前待回应提示（插值后视图，kernel/init.lua:251-279 parity）；无挂起返回 nil。
    function handle.pending_prompt()
        local current = session_state.section_data(session, CAP_NAME)
        local runtime = current.runtime
        if runtime == nil or runtime.pending == nil then
            return nil
        end
        local frame = runtime.frames[#runtime.frames]
        local step = frame ~= nil and frame.steps[frame.index] or nil
        if step == nil then
            return nil
        end
        local placeholders = opts.placeholders
        local prompt = {
            prompt_id = runtime.pending.prompt_id,
            kind = runtime.pending.kind,
        }
        if step.kind == "dialogue" then
            prompt.speaker = story_machine.interpolate(step.speaker, placeholders)
            prompt.text = story_machine.interpolate(step.text, placeholders)
        elseif step.kind == "choice" then
            prompt.speaker = story_machine.interpolate(step.prompt.speaker, placeholders)
            prompt.text = story_machine.interpolate(step.prompt.text, placeholders)
            prompt.options = {}
            for i, option in ipairs(step.options) do
                prompt.options[i] = story_machine.interpolate(option.text, placeholders)
            end
        end
        return prompt
    end

    function handle.is_busy()
        local current = session_state.section_data(session, CAP_NAME)
        return current.runtime ~= nil
    end

    function handle.is_segment_completed(first, second)
        local segment_id = arg1(first, second)
        local current = session_state.section_data(session, CAP_NAME)
        return current.completed[segment_id] == true
    end

    function handle.last_story_id()
        local current = session_state.section_data(session, CAP_NAME)
        return current.last_story_id
    end

    -- 旗标视图（深拷贝只读；私有状态不外泄可变引用）。
    function handle.flags_view()
        local current = session_state.section_data(session, CAP_NAME)
        return util.deepcopy(current.variables)
    end

    ------------------------------------------------------------------
    -- 存档回调（save_sections 冻结机制自动调用；点/冒号调用均支持）
    ------------------------------------------------------------------

    -- 导出（形状=save_service.lua:81-87；executed_steps 剔除——恢复后从 0 重计）。
    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local current = session_state.section_data(st, CAP_NAME)
        local data = {
            variables = util.deepcopy(current.variables),
            completed = util.deepcopy(current.completed),
            last_story_id = current.last_story_id,
        }
        if current.runtime ~= nil then
            data.runtime = {
                segment_id = current.runtime.segment_id,
                cursor = story_machine.frames_to_cursor(current.runtime.frames),
                pending = current.runtime.pending and {
                    prompt_id = current.runtime.pending.prompt_id,
                    kind = current.runtime.pending.kind,
                } or nil,
                -- 提交握手恢复标记（2026-11-22）：仅 mid-advance 已提交未越步恢复态
                -- 为 true（validate 据此接受 pending=nil 并校验游标末端为命令步）；
                -- 平时缺省，旧存档形状逐字节不变。
                applied_command = current.runtime.applied_command == true or nil,
            }
        end
        return data
    end

    -- 存档数据校验（§7 逐条返回消息；save_sections 转 save_invalid）：nil 通过，
    -- 字符串即坏档消息（消息含字段名）。restore 会话 setup 必注入 content（本能力
    -- 强制），交叉校验用 setup 期装载的 segments 表（与 game:restore options.content 同源）。
    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return string.format("story 存档 data 必须是表，实际 %s。", type(data))
        end
        if type(data.variables) ~= "table" then
            return "story.variables 必须是对象。"
        end
        for name, value in pairs(data.variables) do
            if type(name) ~= "string" or name == "" then
                return "story.variables 键必须是非空字符串。"
            end
            if value ~= true then
                return string.format("story.variables[\"%s\"] 必须为 boolean true。", tostring(name))
            end
        end
        if type(data.completed) ~= "table" then
            return "story.completed 必须是对象。"
        end
        for segment_id, flag in pairs(data.completed) do
            if type(segment_id) ~= "string" or segment_id == "" then
                return "story.completed 键必须是非空字符串。"
            end
            if flag ~= true then
                return string.format("story.completed[\"%s\"] 必须为 true。", tostring(segment_id))
            end
            if loaded.story_segments[segment_id] == nil then
                return string.format(
                    "story.completed[\"%s\"] 引用的剧情段在内容中不存在。", tostring(segment_id))
            end
        end
        if data.last_story_id ~= nil then
            if type(data.last_story_id) ~= "string" or data.last_story_id == "" then
                return "story.last_story_id 必须是非空字符串或 null。"
            end
            if loaded.story_segments[data.last_story_id] == nil then
                return string.format(
                    "story.last_story_id「%s」在内容中不存在。", tostring(data.last_story_id))
            end
        end
        if data.runtime ~= nil then
            local rt = data.runtime
            if type(rt) ~= "table" then
                return "story.runtime 必须是对象或 null。"
            end
            if type(rt.segment_id) ~= "string" or rt.segment_id == "" then
                return "story.runtime.segment_id 必须是非空字符串。"
            end
            if loaded.story_segments[rt.segment_id] == nil then
                return string.format(
                    "story.runtime.segment_id「%s」在内容中不存在。", tostring(rt.segment_id))
            end
            -- 提交握手恢复标记（2026-11-22 修订挂起存档不变量）：pending=nil 的
            -- mid-advance 恢复态可入档，但 applied_command 只能为 true/缺省、与 pending
            -- 互斥、且游标末端必须为命令步（恢复=消费标记跳过该命令步）——旧不变量
            -- "挂起存档必须有 pending"由"恢复标记严格校验"取代（双重扣款防护从
            -- "不可入档"升级为"入档即带恰一次恢复语义"，原拒绝断言已按新行为精确更新）。
            if rt.applied_command ~= nil and rt.applied_command ~= true then
                return string.format(
                    "story.runtime.applied_command 必须为 true 或 null，实际 %s。",
                    tostring(rt.applied_command))
            end
            if rt.applied_command == true and rt.pending ~= nil then
                return "story.runtime.applied_command=true 与 runtime.pending 不得共存"
                    .. "（已提交未越步的恢复态没有待回应提示）。"
            end
            if rt.pending ~= nil then
                if type(rt.pending) ~= "table" then
                    return "story.runtime.pending 必须是对象或 null。"
                end
                if rt.pending.kind ~= "dialogue" and rt.pending.kind ~= "choice" then
                    return "story.runtime.pending.kind 必须是 dialogue 或 choice。"
                end
                if type(rt.pending.prompt_id) ~= "string" or rt.pending.prompt_id == "" then
                    return "story.runtime.pending.prompt_id 必须是非空字符串。"
                end
            end
            -- 游标重建（frames_from_cursor 全分支复用：非数组/空/条目非表/via 越界/
            -- 父步骤非 choice/branch/index 越界）；错误消息原样并入坏档消息。
            local ok, frames_or_err = pcall(story_machine.frames_from_cursor,
                loaded, rt.segment_id, rt.cursor)
            if not ok then
                local err = frames_or_err
                local message = type(err) == "table" and err.message or tostring(err)
                return "story.runtime.cursor 校验失败：" .. message
            end
            local frames = frames_or_err
            local frame = frames[#frames]
            local step = frame.steps[frame.index]
            if step == nil then
                return "story.runtime.cursor 末端步骤索引越界。"
            end
            if rt.pending ~= nil then
                if rt.pending.kind == "choice" and step.kind ~= "choice" then
                    return "story.runtime.pending.kind=choice 与游标指向的步骤类型不一致。"
                end
                if rt.pending.kind == "dialogue" and step.kind ~= "dialogue" then
                    return "story.runtime.pending.kind=dialogue 与游标指向的步骤类型不一致。"
                end
                local expected_id = story_machine.prompt_id_for(rt.segment_id, frames)
                if expected_id ~= rt.pending.prompt_id then
                    return string.format(
                        "story.runtime.pending.prompt_id「%s」与游标重算结果「%s」不一致。",
                        tostring(rt.pending.prompt_id), expected_id)
                end
            end
            if rt.applied_command == true and step.kind ~= "command" then
                return string.format(
                    "story.runtime.applied_command=true 与游标末端步骤类型不一致"
                        .. "（恢复标记只指向命令步，实际 %s）。", tostring(step.kind))
            end
        end
        return nil
    end

    -- 对账重建（save_sections 已整节替换节表）：恢复形态 runtime（游标）→ 帧栈形态，
    -- executed_steps 置空（恢复后从 0 重计，story_engine.lua:297 先例）。
    function handle.load_data(first, second, third)
        local st = arg1(first, second) or session
        local current = session_state.section_data(st, CAP_NAME)
        local rt = current.runtime
        if rt ~= nil then
            local frames = story_machine.frames_from_cursor(loaded, rt.segment_id, rt.cursor)
            rt.frames = frames
            rt.executed_steps = nil
            rt.cursor = nil
        end
    end

    return handle
end

return M
