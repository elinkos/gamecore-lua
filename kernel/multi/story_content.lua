-- kernel/multi/story_content.lua -- story 文档装载 + 注入式注册表（本批合同
-- .zcode/optional-story-contract.md §4.2，任务 B）。
--
-- 定位：从 kernel/content_loader.lua 提取 story 子集（Checker :49-134、load_when :412-442、
-- load_step(s) :444-583、load_story :585-616、check_jump_targets :667-688）为唯一装载实现，
-- 供两侧单源复用：kernel/multi/story.lua（multi 侧，注入缺省+桥注册表、allow_expr=true）与
-- kernel/content_loader.lua（legacy 委托，注入 story_predicates.REGISTRY / M.STORY_COMMANDS、
-- allow_expr=false——旧三文档装载行为零变）。提取而非复制（本批 ask 明令）。
--
-- opts（注入，缺一不可）：
--   preds          谓词注册表：名称 -> 参数个数（数字形式=legacy parity，恒检查 args[1]
--                  非空字符串）或 { arity=正整数, string_args=boolean|nil }（string_args=
--                  false 允许宿主谓词携带非字符串实参）。
--   preds_text     未知谓词错误的支持清单文本（原文案逐字节保留：表遍历无序，无法从注册表
--                  推导声明序）。
--   commands       命令注册表：名称 -> 描述表 { arity={min,max}|nil, check=fn(checker,name,
--                  args,path)|nil }。有 check 走命令自带校验（legacy 逐字节文案），否则按
--                  arity 泛化计数校验，两者皆缺省则不校验参数（宿主桥声明性放行）。
--   commands_text  未知命令错误的支持清单文本（同 preds_text）。
--   allow_expr     boolean：true 时字符串 when 经 kernel.common.expr.parse 归一 {kind="expr",
--                  ast=AST}（AST 仅存内存，不入档）；false 时字符串 when 落入既有"非数组"
--                  拒绝路径（行为零变）。
--   checker        可选：外部校验收集器（content_loader 委托时传入，story 错误/警告汇入同一
--                  聚合；此时本函数不 fail，由委托方统一聚合 fail）。缺省内部新建并在校验
--                  失败时聚合 fail("content_invalid")（行为=content_loader.lua:742-746）。
--
-- when 双格式（合同 §5）：旧 ["pred", name, args…] 归一/校验路径全同现状；新 expr 形式仅在
-- allow_expr=true 时启用，解析失败折叠为 checker:error(path, "expr 解析失败："..message..location)。
-- expr 预算沿用冻结缺省（4096/64/256/1024/4096），本侧不放宽不覆写。

local util = require("kernel.util")
local expr = require("kernel.common.expr")

local M = {}

------------------------------------------------------------------
-- 校验收集器（自 content_loader.lua :49-134 verbatim 提取；经 M.Checker 供委托方复用）
------------------------------------------------------------------

local Checker = {}
Checker.__index = Checker
M.Checker = Checker

function Checker.new()
    return setmetatable({ errors = {}, warnings = {} }, Checker)
end

function Checker:error(path, reason)
    self.errors[#self.errors + 1] = string.format("%s: %s", path, reason)
end

function Checker:warn(path, reason)
    self.warnings[#self.warnings + 1] = string.format("%s: %s", path, reason)
end

function Checker:require_string(tbl, key, path)
    local value = tbl[key]
    if type(value) ~= "string" or value == "" then
        self:error(path .. "." .. key, "必须是非空字符串。")
        return nil
    end
    return value
end

function Checker:optional_string(tbl, key, path, default)
    local value = tbl[key]
    if value == nil then
        return default
    end
    if type(value) ~= "string" then
        self:error(path .. "." .. key, "必须是字符串。")
        return default
    end
    return value
end

function Checker:optional_int(tbl, key, path, default, min, max)
    local value = tbl[key]
    if value == nil then
        return default
    end
    if not util.is_integer(value) then
        self:error(path .. "." .. key, "必须是整数。")
        return default
    end
    if min and value < min then
        self:error(path .. "." .. key, "不能小于 " .. min .. "。")
        return default
    end
    if max and value > max then
        self:error(path .. "." .. key, "不能大于 " .. max .. "。")
        return default
    end
    return value
end

-- 序列字段：缺失/空 -> 返回空表；非序列 -> 错误。
function Checker:array(tbl, key, path)
    local value = tbl[key]
    if value == nil then
        return {}
    end
    if not util.is_array(value) then
        self:error(path .. "." .. key, "必须是数组。")
        return {}
    end
    return value
end

function Checker:require_array(tbl, key, path)
    local value = tbl[key]
    if not util.is_array(value) then
        self:error(path .. "." .. key, "必须是数组。")
        return {}
    end
    return value
end

-- 未知键警告：只检查一层（已知键列表外的一律忽略并记录）。
function Checker:unknown_keys(tbl, known, path)
    for k, _ in pairs(tbl) do
        if not known[k] then
            self:warn(path, string.format("忽略未知字段「%s」。", tostring(k)))
        end
    end
end

------------------------------------------------------------------
-- when 装载（双格式）
------------------------------------------------------------------

local function load_when(checker, raw, path, opts)
    if opts.allow_expr and type(raw) == "string" then
        -- 新形式：表达式 when（显式开关）。解析失败折叠为 checker 错误 → content_invalid；
        -- 成功归一 {kind="expr", ast=AST}（AST 仅存内存，不入档）。expr 预算沿用冻结缺省。
        local ok, ast_or_err = pcall(expr.parse, raw, { source = "story_when" })
        if not ok then
            local err = ast_or_err
            local message = type(err) == "table" and tostring(err.message) or tostring(err)
            local location = ""
            if type(err) == "table" and type(err.location) == "table" then
                local loc = err.location
                location = string.format("（%s:%s:%s）",
                    tostring(loc.source), tostring(loc.line), tostring(loc.col))
            end
            checker:error(path, "expr 解析失败：" .. message .. location)
            return nil
        end
        return { kind = "expr", ast = ast_or_err }
    end
    -- 旧 pred 形式（自 content_loader.lua :412-442 verbatim；opts.preds 决定接受面）。
    if not util.is_array(raw) then
        checker:error(path, "when 必须是谓词数组。")
        return nil
    end
    if raw[1] ~= "pred" then
        checker:error(path, "when 的第一个元素必须是 \"pred\"（本阶段不支持其它表达式形式）。")
        return nil
    end
    local pred_name = raw[2]
    if type(pred_name) ~= "string" or not opts.preds[pred_name] then
        checker:error(path .. "[2]", string.format(
            "不支持的谓词「%s」。支持：%s。", tostring(pred_name), opts.preds_text))
        return nil
    end
    local entry = opts.preds[pred_name]
    local expected_args = type(entry) == "table" and entry.arity or entry
    local args = {}
    for i = 3, #raw do
        args[#args + 1] = raw[i]
    end
    if #args ~= expected_args then
        checker:error(path, string.format("谓词 %s 需要 %d 个参数，实际 %d 个。", pred_name, expected_args, #args))
        return nil
    end
    -- 数字形式（legacy registry）与 string_args~=false 的描述表：args[1] 必须非空字符串。
    local string_args = type(entry) ~= "table" or entry.string_args ~= false
    if string_args then
        if type(args[1]) ~= "string" or args[1] == "" then
            checker:error(path .. "[3]", "谓词参数必须是非空字符串。")
            return nil
        end
    end
    return { kind = "pred", name = pred_name, args = args }
end

------------------------------------------------------------------
-- step 装载
------------------------------------------------------------------

-- 前向声明：load_steps 与 load_step 相互递归（choice/branch 内嵌 steps）；opts 随调用线传递。
local load_step, load_steps

load_steps = function(checker, raw, path, opts)
    -- steps 数组的公共装载入口；kind 分派在 load_step。
    if not util.is_array(raw) then
        checker:error(path, "steps 必须是数组。")
        return {}
    end
    local steps = {}
    for i, step_raw in ipairs(raw) do
        local spath = string.format("%s[%d]", path, i)
        if type(step_raw) ~= "table" then
            checker:error(spath, "step 必须是对象。")
        else
            local step = load_step(checker, step_raw, spath, opts)
            if step then
                steps[#steps + 1] = step
            end
        end
    end
    return steps
end

load_step = function(checker, raw, path, opts)
    local kind = raw.kind
    if kind == "dialogue" then
        local speaker = checker:require_string(raw, "speaker", path)
        local text = checker:require_string(raw, "text", path)
        checker:unknown_keys(raw, { kind = true, speaker = true, text = true }, path)
        return { kind = "dialogue", speaker = speaker, text = text }
    elseif kind == "choice" then
        if type(raw.prompt) ~= "table" then
            checker:error(path .. ".prompt", "choice 必须提供 prompt 对象。")
            return nil
        end
        local prompt = {
            speaker = checker:require_string(raw.prompt, "speaker", path .. ".prompt"),
            text = checker:require_string(raw.prompt, "text", path .. ".prompt"),
        }
        checker:unknown_keys(raw.prompt, { speaker = true, text = true }, path .. ".prompt")
        local options = {}
        local raw_options = checker:require_array(raw, "options", path)
        if #raw_options == 0 then
            checker:error(path .. ".options", "choice 至少需要一个选项。")
        end
        for i, opt_raw in ipairs(raw_options) do
            local opath = string.format("%s.options[%d]", path, i)
            if type(opt_raw) ~= "table" then
                checker:error(opath, "选项必须是对象。")
            else
                local option = {
                    text = checker:require_string(opt_raw, "text", opath),
                    steps = load_steps(checker, opt_raw.steps, opath .. ".steps", opts),
                }
                checker:unknown_keys(opt_raw, { text = true, steps = true }, opath)
                options[#options + 1] = option
            end
        end
        checker:unknown_keys(raw, { kind = true, prompt = true, options = true }, path)
        return { kind = "choice", prompt = prompt, options = options }
    elseif kind == "command" then
        local name = checker:require_string(raw, "name", path)
        local args = checker:require_array(raw, "args", path)
        local desc = type(name) == "string" and opts.commands[name] or nil
        if type(name) == "string" and desc == nil then
            checker:error(path .. ".name", string.format(
                "不支持的剧情命令「%s」。支持：%s。", tostring(name), opts.commands_text))
        elseif desc ~= nil then
            if type(desc.check) == "function" then
                desc.check(checker, name, args, path)
            elseif desc.arity ~= nil then
                -- 泛化元数校验（宿主桥命令；文案为新面，无 legacy parity 约束）。
                local min = desc.arity[1] or 0
                local max = desc.arity[2] or min
                if #args < min or #args > max then
                    checker:error(path .. ".args", string.format(
                        "命令 %s 需要 %d..%d 个参数，实际 %d 个。", name, min, max, #args))
                end
            end
        end
        checker:unknown_keys(raw, { kind = true, name = true, args = true }, path)
        return { kind = "command", name = name, args = args }
    elseif kind == "branch" then
        local cases = {}
        local raw_cases = checker:require_array(raw, "cases", path)
        for i, case_raw in ipairs(raw_cases) do
            local cpath = string.format("%s.cases[%d]", path, i)
            if type(case_raw) ~= "table" then
                checker:error(cpath, "分支必须是对象。")
            else
                local case = {
                    when = load_when(checker, case_raw.when, cpath .. ".when", opts),
                    steps = load_steps(checker, case_raw.steps, cpath .. ".steps", opts),
                }
                checker:unknown_keys(case_raw, { when = true, steps = true }, cpath)
                cases[#cases + 1] = case
            end
        end
        local fallback = checker:array(raw, "fallback", path)
        if raw.fallback ~= nil and not util.is_array(raw.fallback) then
            checker:error(path .. ".fallback", "fallback 必须是数组。")
        end
        checker:unknown_keys(raw, { kind = true, cases = true, fallback = true }, path)
        return { kind = "branch", cases = cases, fallback = fallback }
    elseif kind == "jump" then
        -- jump 步骤（对齐 StoryCompiler.cs:184-188 的 target 非空串约束）。
        -- 目标段存在性在 M.load 的第二遍统一校验（check_jump_targets）。
        local target = checker:require_string(raw, "target", path)
        checker:unknown_keys(raw, { kind = true, target = true }, path)
        return { kind = "jump", target = target }
    end
    checker:error(path .. ".kind", string.format(
        "不支持的剧情步骤类型「%s」。支持：dialogue / choice / command / branch / jump。", tostring(kind)))
    return nil
end

------------------------------------------------------------------
-- story 装载（自 content_loader.lua :585-616 verbatim）
------------------------------------------------------------------

local function load_story(checker, raw, content, opts)
    if type(raw) ~= "table" then
        checker:error("story_segments", "剧情内容必须是对象。")
        return
    end
    local version = raw.version
    if version ~= 1 then
        checker:error("story_segments.version",
            string.format("剧情内容 version 必须是 1，实际 %s。", tostring(version)))
    end
    local segments = checker:require_array(raw, "segments", "story_segments")
    for i, seg_raw in ipairs(segments) do
        local path = string.format("story_segments.segments[%d]", i)
        if type(seg_raw) ~= "table" then
            checker:error(path, "segment 必须是对象。")
        else
            local id = checker:require_string(seg_raw, "name", path)
            local steps = load_steps(checker, seg_raw.steps, path .. ".steps", opts)
            if util.is_array(seg_raw.steps) and #seg_raw.steps == 0 then
                checker:error(path .. ".steps", "segment 至少需要一个步骤。")
            end
            checker:unknown_keys(seg_raw, { name = true, steps = true }, path)
            if id then
                if content.story_segments[id] then
                    checker:error(path, string.format("剧情段 id「%s」重复。", id))
                else
                    content.story_segments[id] = { id = id, steps = steps }
                end
            end
        end
    end
end

------------------------------------------------------------------
-- 引用解析（第二遍）：jump 目标段存在（自 content_loader.lua :664-688 verbatim）
------------------------------------------------------------------

-- 递归校验 steps 内 jump 目标段存在：根帧 steps、choice options[].steps、
-- branch cases[].steps 与 fallback 均可能内嵌 jump。target 缺失（load_step 已报错）跳过，
-- 避免同因双报。
local function check_jump_targets(checker, steps, base_path, content)
    for i, step in ipairs(steps) do
        local spath = string.format("%s.steps[%d]", base_path, i)
        if step.kind == "jump" then
            if step.target ~= nil and not content.story_segments[step.target] then
                checker:error(spath .. ".target",
                    string.format("jump 目标段「%s」不存在。", tostring(step.target)))
            end
        elseif step.kind == "choice" then
            for j, option in ipairs(step.options) do
                check_jump_targets(checker, option.steps,
                    string.format("%s.options[%d]", spath, j), content)
            end
        elseif step.kind == "branch" then
            for j, case in ipairs(step.cases) do
                check_jump_targets(checker, case.steps,
                    string.format("%s.cases[%d]", spath, j), content)
            end
            check_jump_targets(checker, step.fallback, spath .. ".fallback", content)
        end
    end
end

------------------------------------------------------------------
-- 唯一入口
------------------------------------------------------------------

-- raw_story_doc: { version=1, segments=[…] }（content_loader 的 raw.story_segments 同形）。
-- 返回 { story_segments={[id]={id,steps}}, warnings={…} }；校验失败聚合全部错误后
-- fail("content_invalid")（外部 checker 注入时不 fail，由委托方统一聚合）。
function M.load(raw_story_doc, opts)
    if type(opts) ~= "table" then
        util.fail("invalid_argument", "story_content.load 需要 opts 表。")
    end
    if type(opts.preds) ~= "table" or type(opts.preds_text) ~= "string" or opts.preds_text == "" then
        util.fail("invalid_argument",
            "story_content.load opts 需要 preds（谓词注册表）与 preds_text（支持清单文本）。")
    end
    if type(opts.commands) ~= "table" or type(opts.commands_text) ~= "string" or opts.commands_text == "" then
        util.fail("invalid_argument",
            "story_content.load opts 需要 commands（命令注册表）与 commands_text（支持清单文本）。")
    end
    if type(opts.allow_expr) ~= "boolean" then
        util.fail("invalid_argument",
            "story_content.load opts.allow_expr 必须是 boolean（注入开关，无缺省）。")
    end
    local external = opts.checker
    if external ~= nil and (type(external) ~= "table"
        or type(external.error) ~= "function" or type(external.warn) ~= "function") then
        util.fail("invalid_argument",
            "story_content.load opts.checker 必须是 Checker（含 error/warn 方法）。")
    end
    local checker = external or Checker.new()

    local content = { story_segments = {} }
    load_story(checker, raw_story_doc, content, opts)
    -- 第二遍：jump 目标段存在性（原 content_loader.resolve_references 的 story 子集；
    -- 随提取随迁至此，委托方不再重复校验）。
    for seg_id, segment in pairs(content.story_segments) do
        check_jump_targets(checker, segment.steps,
            string.format("story_segments[%s]", seg_id), content)
    end

    if external == nil and #checker.errors > 0 then
        util.fail("content_invalid",
            "内容校验失败，共 " .. #checker.errors .. " 处：\n  - " ..
            table.concat(checker.errors, "\n  - "))
    end

    return { story_segments = content.story_segments, warnings = checker.warnings }
end

return M
