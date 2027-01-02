-- kernel/multi/world_events.lua -- 可选世界事件引擎能力（合同 .zcode/world-events-contract.md
-- §3.2-§3.6/§6/§7，任务 B；C# 语义冻结源 EventEngineService.cs/EventDefinitions.cs/
-- WorldEventJsonLoader.cs）。多游戏类型通用、不默认绑定时钟/MUD/剧情：name="world_events"、
-- version=1、requires={}（可独立运行）；装配即开关（§1.1），无独立 worldview 开关层。
--
-- 事件池装配期固定（§1.2）：setup 期从 ctx.content.world_events 读包按 §1.10 全矩阵
-- 校验入池（任一违规 fail("invalid_argument")），此后只读；nil → 空池（空池也可存读）。
-- 内容包字段（Lua snake_case，对齐合同 §2.2/§2.3 命名：set_attributes/event_seen_any）：
--   包级   { format="world_events.v1", version=1, events={事件...} }（键白名单恰此三项）
--   事件级 id/name/description/trigger（非空白必填，去首尾空白；C# RequireTrimmed :297-305）
--          weight（缺省 100，非负整数；JSON 缺省 :331）/once（缺省 false，布尔）
--          cooldown/max_occurrences（缺省 0，非负整数；§1.4 概念名）
--          category/post_description/source_id（字符串或 nil，空白归一 nil；C# TrimToNull）
--          condition={required_flag/min_age/max_age}（资格条件，§1.4；全 nil 等价无条件）
--          include/exclude（复合条件表达式）/branches={ {when=表达式, target_event_id=串} }
--          effects={set_attributes={键=非零整数delta}}（效果最小集，§2.2）
--          未知键一律 fail（装配期严格性；接受面即上列全部 C# 字段的 Lua 化）。
--   表达式 type（NormalizeToken :310-313：去空白/去 _-/小写）归一后取
--          always/never/all/any/not/attribute/event_seen_any（§1.5 除 traitany 全保留；
--          traitany 为 C# LifeOrigin 专有不迁移，落入未知类型拒绝）。attribute 比较对象
--          =引擎私有 attributes（get_attribute 缺省 0，§2.3），op 按 C# :260-274 全别名
--          （lt/lte/gt/gte/eq/ne 及 < <= > >= == = != <> ne neq）。
--
-- 会话态：只存私有节 "world_events"（session_state.section_data 的节机制，§3.3）——
--   内存态 {seed, total, action_seq, now, seen={id=true}, counts, last_days, attributes}。
--   模块级零可变共享状态；池/随机源均为 setup 闭包私有。require 白名单（§3.2/§6.1 冻结）
--   恰 {kernel.util, kernel.multi.world_random}，不含 session_state——节取用与发布循环按
--   session_state.lua:25-29/32-40 同语义内联实现（懒建节 + 同步直调监听器，零抑制开关）。
--
-- 随机源（§1.8/§3.1）：经 options.random 可选注入（缺省 world_random.system_random()），
--   仅用于播种（setup 期 ensure_seed 恰一次，seed 0=未播种、1 起步）与读档兜底
--   （load_data 期 restore_seed）；掷点本身走确定性哈希 world_random.hash（不经随机源）：
--   try_trigger 在 RecordAndApply 之前以 (seed, action_seq, total) 掷 bound=Σweight
--   （EventEngineService.cs:43 在 :62 之前），按累计权重线性选区（roll<accum）。
--   同一存档 + 同一计数器状态必现同一序列（§6.5 重放确定性）。
--
-- now 为引擎私有计数器（§2.4）：set_now 显式推进，作冷却基数（§1.4 last_days 比较）；
--   零 require、零订阅时钟能力与其变更事件，无 clock 会话可运行（宿主自行同步）。
--
-- 发布最小集（§2.5）：每次 RecordAndApply 恰发一次 "world_event_triggered"
--   {event_id, trigger, name, description, via_branch}（分支级联每级各一次；先变更后发布，
--   对齐 C# :152-163）；查询面/save/validate/load 零发布。
--
-- handle 冻结面（§3.2）：try_trigger/trigger_required/has_seen/trigger_count/
--   total_triggered/get_attribute/set_now/now/save_data/validate/load_data；点/冒号调用
--   均支持（clock.lua:124-136 先例；save_sections 以点号调 save_data/validate/load_data）。
--   try_trigger/trigger_required 命中返回 {event={id,name,description,trigger,category,
--   post_description}, attributes={键=新值}}——attributes 仅根事件 effects 变更的键
--   （分支级联的属性变更经 get_attribute/事件订阅观察）；无变更即空表。
-- 错误模型（§3.6）：invalid_argument（宿主/内容用错）、unknown_event（未注册事件，
--   含防御性分支目标缺失）；save_invalid 经 validate 消息串由 save_sections.lua:220-226
--   转换；运行期错误原样冒泡，不 pcall 不转译。
--
-- 有界性补齐批（2026-11-22，探针实证后修复；详见 WORLD-EVENTS-BOUNDS-HANDOFF.md）：
--   ① 分支链工作预算 MAX_CHAIN_EVENTS=64（缺省即生效）：非 once 互环/自环不再爆栈，
--      第 65 帧入口精确 fail(invalid_argument) 并携带链路径；once&&seen 终止环行为不变。
--   ② 条件表达式装配期深度上限 MAX_EXPR_DEPTH=64（对齐 kernel/expr 缺省）：超深嵌套
--      不再 setup 期爆栈；运行期 eval 递归深度被构建期同一上限约束。
--   ③ 数值精确域 ±(2^53-1)、NaN/±Inf 显式拒绝（world_random.lua:28-40 与
--      resources/{wallet,chest,inventory} MAX_SAFE 同一仓库契约）：weight/cooldown/
--      max_occurrences/min_age/max_age/delta/attribute.value/context.age/set_now/
--      存档 validate 全闸口对齐；Σweight 与属性累计结果在累计点设闸。
--      例外：total/action_seq/counts 纯计数器（恒 +1，越域物理不可达）不设运行期上限。
--   ④ 失败可见性：链预算/累计域失败均明示「已应用事件不回滚（链非原子），计数器与
--      随机序列已按已应用前缀推进」；监听器重入（回调内 try_trigger/trigger_required）
--      计数与随机状态保持一致（每帧 RecordAndApply 自洽自增）；监听器↔引擎无限互重入
--      以 Lua 栈溢出响亮失败，不吞不转译。
--
-- 重入预算批（2026-11-22，详见 WORLD-EVENTS-REENTRY-HANDOFF.md）：④遗留的「监听器↔
--   引擎无限互重入以栈溢出失败」不合通用核心要求（每层重入各自重置 64 帧链预算，
--   界不解全局工作总量与栈深），本批补会话级守卫：
--   ⑤ 重入深度预算 MAX_REENTRY_DEPTH=8（会话内同时进行中的顶层调用层数，含最外层）
--     与最外层调用共享总预算 MAX_CALL_EVENTS=64×8=512（单次最外层调用全树——含全部
--     监听器重入子链——允许应用的 RecordAndApply 总帧数）。两个顶层入口共用同一守卫
--     计数，trigger_required/try_trigger 互调混用不可绕过；计数器为 setup 闭包私有，
--     跨会话天然隔离；守卫经 pcall 包裹仅为全出口（正常/预算失败/监听器抛错）复位
--     计数，错误对象 error(err, 0) 原样重抛（零吞零转译零改写，§3.6 语义保持；
--     该 pcall 为引擎全库唯一）。超限一律精确 fail(invalid_argument)（消息含层数/
--     帧数、上限、当前链路径与非原子边界明示），绝不触栈溢出、不用计时判断。
--     栈深结构性上界 ≈8×64 嵌套帧 + 常数 ≈610 帧，lupa Lua 5.1 纯 Lua 递归上限
--     实测 16383（探针二分），余量 ~27×（标定见 HANDOFF）。
--   ⑥ set_attributes 多键两遍式：先全量预检全部键的累计域再统一写入——任一键越域
--     则本事件全部属性不写入（修复前 pairs 先序键可能已写入，部分改写随 pairs 顺序
--     不定）。链级计数失败语义不变：已应用前缀不回滚，被拒帧不计入任何预算。

local util = require("kernel.util")
local world_random = require("kernel.multi.world_random")

local M = {}

local CAP_NAME = "world_events"
local PACKAGE_FORMAT = "world_events.v1"

------------------------------------------------------------------
-- 通用小工具
------------------------------------------------------------------

-- 实际值文本（save_sections.lua:30-32 同型）。
local function actual(value)
    return type(value) == "string" and string.format("「%s」", value) or tostring(value)
end

local function is_blank(value)
    return type(value) ~= "string" or string.match(value, "^%s*$") ~= nil
end

-- 链路径文本（预算错误消息共用）：祖先链路径 + 本帧 id（空链 = 仅本帧 id）。
local function chain_path_text(chain_path, event_id)
    local path = event_id
    for i = #chain_path, 1, -1 do
        path = chain_path[i] .. " → " .. path
    end
    return path
end

------------------------------------------------------------------
-- 数值契约（有界性补齐批 2026-11-22；对齐既有先例，非新架构）
------------------------------------------------------------------
-- NaN/±Inf 显式排除（kernel/multi/world_random.lua:28-40 同口径：math.floor 对
--   inf 恒等返回，单靠 floor 判定会漏；NaN 由 v==v 自反性排除）。
-- 整数精确域 = [-(2^53-1), 2^53-1]（wallet.lua:31/chest.lua:76/inventory.lua:53
--   同一仓库契约：Defold/Lua 5.1 数值为 double，2^53-1 内加减精确，越界静默失真）。
--   拒绝时机＝各入参闸口（装配/调用/存档 validate），消息含字段名、域界与实际值。
-- 不设上限的例外：total/action_seq/counts 三个纯计数器每触发恒 +1，越 2^53-1 需
--   2^52 量级连续触发（物理不可达），不做运行期上限（world_random.hash 对超域输入
--   仍确定截断 mod 2^32，world_random.lua:90-91 已冻结该语义）。
local MAX_SAFE = 2^53 - 1

-- ±(2^53-1) 内精确整数（含负；NaN/±Inf 恒假）。
local function is_exact_integer(v)
    return type(v) == "number" and v == v
        and v ~= math.huge and v ~= -math.huge
        and math.floor(v) == v and -MAX_SAFE <= v and v <= MAX_SAFE
end

-- [0, 2^53-1] 内非负整数（NaN/±Inf 恒假）。
local function is_nonneg_integer(v)
    return is_exact_integer(v) and v >= 0
end

------------------------------------------------------------------
-- 工作预算（有界性补齐批 2026-11-22；缺省即生效，不设 options 覆写——§3.2 冻结
-- def options 仅接受 random 键）：
--   MAX_CHAIN_EVENTS：单次顶层调用（try_trigger/trigger_required）内分支级联允许
--     应用的 RecordAndApply 总帧数。非 once 互环/自环（A→B→A、A→A）在第 65 帧入口
--     精确 fail(invalid_argument)，绝不触栈溢出；once&&seen 终止环不受影响（探针③
--     基线 total=2 保持）。取值对齐仓库先例 kernel/common/expr/evaluator.lua DEFAULT_MAX_DEPTH
--     =64。错误消息携带完整链路径；已应用事件不回滚（链非原子，见错误消息与 HANDOFF）。
--   MAX_EXPR_DEPTH：条件表达式装配期嵌套深度上限（build_expr 递归；对齐 evaluator
--     缺省 64）。装配期精确 fail，运行期 eval_expr 递归深度被构建期同一上限约束。
-- 监听器↔引擎互相无限重入（回调里再触发→再发布→再触发…）不再以栈溢出失败（重入
--   预算批 2026-11-22 改为会话级守卫，见 MAX_REENTRY_DEPTH/MAX_CALL_EVENTS 与文件头⑤）。
local MAX_CHAIN_EVENTS = 64
local MAX_EXPR_DEPTH = 64

-- 重入预算（重入预算批 2026-11-22；缺省即生效，不设 options 覆写——§3.2 冻结 def
-- options 仅接受 random 键。取值对齐 MAX_CHAIN_EVENTS=64 与仓库先例 evaluator 缺省 64）：
--   MAX_REENTRY_DEPTH：会话内同时进行中的顶层调用层数上限（含最外层）。监听器回调内
--     同步重入（try_trigger/trigger_required）每层 +1，出口 -1；第 9 层入口精确
--     fail(invalid_argument)。8 层 = 有界良性重入（既有探针⑩b 深度 3、⑩c 深度 1）
--     的充分余量；直接约束 Lua 栈深（≤8×64 嵌套帧 + 常数，探针标定余量 ~27×）。
--   MAX_CALL_EVENTS：单次最外层调用全树共享总预算 = 64×8（链预算×深度预算的精确
--     乘积，恰容纳最坏全嵌套树 8 链×64 帧）。跨全部重入子链同计一账：总帧数在第
--     513 帧入口精确 fail——监听器每帧重触发子链的「链预算逐层重置」绕过路径被
--     封死（修复前该形状工作总量无界且栈深无界）。已有有限重入探针⑩c（外链 64 +
--     重入链 64 = 128 帧）在预算内原样保持。
local MAX_REENTRY_DEPTH = 8
local MAX_CALL_EVENTS = MAX_CHAIN_EVENTS * MAX_REENTRY_DEPTH -- 512

-- 键数组（字节序；table.sort 的字符串 < 即字节序，save_sections.lua:51 先例）。
local function sorted_keys(tbl)
    local keys = {}
    for key in pairs(tbl) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    return keys
end

-- 未知键拒绝（clock.lua:84-103 同口径：字节序扫描报告首个）。
local function reject_unknown_keys(raw, allowed, owner)
    for _, key in ipairs(sorted_keys(raw)) do
        if not allowed[key] then
            util.fail("invalid_argument", owner .. " 含未知键：" .. actual(key) .. "。")
        end
    end
end

-- RequireTrimmed（WorldEventJsonLoader.cs:297-305）：非空白必填，返回去首尾空白值。
local function trim_nonblank(value, owner, field)
    if is_blank(value) then
        util.fail("invalid_argument",
            owner .. " 的 " .. field .. " 必须是非空白字符串，实际 " .. actual(value) .. "。")
    end
    return string.match(value, "^%s*(.-)%s*$")
end

-- TrimToNull（:307-308）：字符串去首尾空白，空白/缺失归一 nil。
local function trim_to_null(value, owner, field)
    if value == nil then
        return nil
    end
    if type(value) ~= "string" then
        util.fail("invalid_argument",
            owner .. " 的 " .. field .. " 必须是字符串或 nil，实际 " .. actual(value) .. "。")
    end
    local trimmed = string.match(value, "^%s*(.-)%s*$")
    if trimmed == "" then
        return nil
    end
    return trimmed
end

------------------------------------------------------------------
-- 内容包校验与入池（§1.10 全矩阵；WorldEventJsonLoader.cs 对应行号见各注）
------------------------------------------------------------------

local PACKAGE_KEY_WHITELIST = { format = true, version = true, events = true }

local EVENT_KEY_WHITELIST = {
    id = true, name = true, description = true, trigger = true,
    weight = true, once = true, cooldown = true, max_occurrences = true,
    category = true, post_description = true, source_id = true,
    condition = true, include = true, exclude = true, branches = true, effects = true,
}

local CONDITION_KEY_WHITELIST = { required_flag = true, min_age = true, max_age = true }
local BRANCH_KEY_WHITELIST = { when = true, target_event_id = true }
-- resources 键为资源效果桥的透传面（world-events-effects-contract.md §2/§3.1）：
-- 引擎只登记白名单并原样带入 event.effects，零解释零应用（§6.3 零直写保持）；
-- 形状校验与应用归 world_events_resources 桥自校验。
local EFFECT_KEY_WHITELIST = { set_attributes = true, resources = true }

-- NormalizeToken（:310-313）：去首尾空白、去 _ 与 -、小写。
local function normalize_token(value)
    local out = string.match(value, "^%s*(.-)%s*$")
    out = string.gsub(out, "[_%-]", "")
    return string.lower(out)
end

-- 条件类型归一名（§1.5 除 traitany；"eventseenany" 为 NormalizeToken 产物）。
local TYPE_CANONICAL = {
    always = "always", never = "never", all = "all", any = "any",
    ["not"] = "not", attribute = "attribute", eventseenany = "event_seen_any",
}

local EXPR_KEY_WHITELIST = {
    always = { type = true },
    never = { type = true },
    all = { type = true, conditions = true },
    any = { type = true, conditions = true },
    ["not"] = { type = true, condition = true },
    attribute = { type = true, attribute_id = true, op = true, value = true },
    event_seen_any = { type = true, event_ids = true },
}

-- 比较算符全别名（ParseComparisonOperator :260-274；归一后六算符 lt/lte/gt/gte/eq/ne）。
local CONDITION_OP_ALIASES = {
    ["<"] = "lt", lt = "lt",
    ["<="] = "lte", lte = "lte", le = "lte",
    [">"] = "gt", gt = "gt",
    [">="] = "gte", gte = "gte", ge = "gte",
    ["=="] = "eq", ["="] = "eq", eq = "eq",
    ["!="] = "ne", ["<>"] = "ne", ne = "ne", neq = "ne",
}

-- 复合条件表达式递归构建（BuildCondition :183-216 / BuildConditionList :218-235 /
-- BuildStringList :237-258）。required=子条件/分支 when 必填（:176/:191-196）。
-- depth：嵌套深度（顶层 1；每层复合体 +1），超 MAX_EXPR_DEPTH 装配期精确拒绝
-- （有界性补齐：否则超深嵌套在 setup 期递归爆栈——修复前探针④实证 30000 层
-- not → world_events.lua 递归 stack overflow string 错误）。
local function build_expr(raw, owner, required, depth)
    depth = depth or 1
    if depth > MAX_EXPR_DEPTH then
        util.fail("invalid_argument", owner .. " 的条件嵌套深度超限：预期 ≤"
            .. MAX_EXPR_DEPTH .. "，实际 " .. depth .. "。")
    end
    if raw == nil then
        if required then
            util.fail("invalid_argument", owner .. " 的条件缺失（必填）。")
        end
        return nil
    end
    if not util.is_table(raw) then
        util.fail("invalid_argument", owner .. " 的条件必须是表，实际 " .. actual(raw) .. "。")
    end
    if is_blank(raw.type) then
        util.fail("invalid_argument", owner .. " 的条件 type 必须是非空白字符串，实际 "
            .. actual(raw.type) .. "。")
    end
    local canonical = TYPE_CANONICAL[normalize_token(raw.type)]
    if canonical == nil then
        util.fail("invalid_argument",
            owner .. " 的条件 type 不受支持：" .. actual(raw.type) .. "。")
    end
    reject_unknown_keys(raw, EXPR_KEY_WHITELIST[canonical], owner)

    local expr = { kind = canonical }
    if canonical == "all" or canonical == "any" then
        local children_raw = raw.conditions
        if not util.is_array(children_raw) or #children_raw == 0 then
            util.fail("invalid_argument", owner .. " 的 conditions 必须是至少一个子条件的数组，实际 "
                .. actual(children_raw) .. "。")
        end
        local children = {}
        for i, child in ipairs(children_raw) do
            children[i] = build_expr(child, owner .. ".conditions[" .. i .. "]", true, depth + 1)
        end
        expr.conditions = children
    elseif canonical == "not" then
        expr.condition = build_expr(raw.condition, owner .. ".condition", true, depth + 1)
    elseif canonical == "attribute" then
        expr.attribute_id = trim_nonblank(raw.attribute_id, owner, "attribute_id")
        local op_raw = trim_nonblank(raw.op, owner, "op")
        local op = CONDITION_OP_ALIASES[string.lower(op_raw)]
        if op == nil then
            util.fail("invalid_argument", owner .. " 的 op 不受支持：" .. actual(op_raw) .. "。")
        end
        expr.op = op
        if not is_exact_integer(raw.value) then
            util.fail("invalid_argument", owner .. " 的 value 必须是 [-" .. MAX_SAFE
                .. ", " .. MAX_SAFE .. "] 内整数，实际 " .. actual(raw.value) .. "。")
        end
        expr.value = raw.value
    elseif canonical == "event_seen_any" then
        local ids_raw = raw.event_ids
        if not util.is_array(ids_raw) or #ids_raw == 0 then
            util.fail("invalid_argument", owner .. " 的 event_ids 必须是至少一个元素的数组，实际 "
                .. actual(ids_raw) .. "。")
        end
        local ids, seen_id = {}, {}
        for i, entry in ipairs(ids_raw) do
            local id = trim_nonblank(entry, owner .. ".event_ids[" .. i .. "]", "条目")
            if seen_id[id] then
                util.fail("invalid_argument",
                    owner .. " 的 event_ids 含重复值：" .. actual(id) .. "。")
            end
            seen_id[id] = true
            ids[i] = id
        end
        expr.event_ids = ids
    end
    return expr
end

-- 非负整数（缺省补默认值；weight 缺省 100、cooldown/max_occurrences 缺省 0）。
-- 域 [0, 2^53-1]（修复前 math.huge 漏过 util.is_integer 的 floor 判定，运行期才在
-- world_random.hash 以误导性消息炸出——探针⑤实证；NaN 由 floor 自反性恒假排除）。
local function build_nonneg_int(value, default, owner, field)
    local v = value == nil and default or value
    if not is_nonneg_integer(v) then
        util.fail("invalid_argument", owner .. " 的 " .. field
            .. " 必须是 [0, " .. MAX_SAFE .. "] 内非负整数，实际 " .. actual(value) .. "。")
    end
    return v
end

-- delta 映射（BuildDeltaMap :132-157）：键非空白（去空白）、delta 非零整数；
-- Lua 表键天然去重，JSON「键重复」在表输入下不可表达，仅需非空白。
local function build_delta_map(raw, owner)
    if raw == nil then
        return nil
    end
    if not util.is_table(raw) then
        util.fail("invalid_argument", owner .. " 必须是表，实际 " .. actual(raw) .. "。")
    end
    local out = {}
    for key, value in pairs(raw) do
        local trimmed = trim_nonblank(key, owner, "键")
        if not is_exact_integer(value) or value == 0 then
            util.fail("invalid_argument", owner .. "." .. trimmed
                .. " 的 delta 必须是 [-" .. MAX_SAFE .. ", " .. MAX_SAFE
                .. "] 内非零整数，实际 " .. actual(value) .. "。")
        end
        out[trimmed] = value
    end
    if next(out) == nil then
        return nil
    end
    return out
end

-- 事件定义构建（LoadFromJson :21-43 逐字段；缺省值对齐 JSON 记录缺省）。
local function build_event(raw, index)
    local owner = "world_events 内容包 events[" .. index .. "]"
    if not util.is_table(raw) then
        util.fail("invalid_argument", owner .. " 必须是表，实际 " .. actual(raw) .. "。")
    end
    reject_unknown_keys(raw, EVENT_KEY_WHITELIST, owner)
    local id = trim_nonblank(raw.id, owner, "id")
    local owner_id = "world_events 内容包事件「" .. id .. "」"

    local event = {
        id = id,
        name = trim_nonblank(raw.name, owner_id, "name"),
        description = trim_nonblank(raw.description, owner_id, "description"),
        trigger = trim_nonblank(raw.trigger, owner_id, "trigger"),
        weight = build_nonneg_int(raw.weight, 100, owner_id, "weight"),
        once = false,
        cooldown = build_nonneg_int(raw.cooldown, 0, owner_id, "cooldown"),
        max_occurrences = build_nonneg_int(raw.max_occurrences, 0, owner_id, "max_occurrences"),
        category = trim_to_null(raw.category, owner_id, "category"),
        post_description = trim_to_null(raw.post_description, owner_id, "post_description"),
        source_id = trim_to_null(raw.source_id, owner_id, "source_id"),
    }
    if raw.once ~= nil then
        if type(raw.once) ~= "boolean" then
            util.fail("invalid_argument", owner_id .. " 的 once 必须是布尔值或 nil，实际 "
                .. actual(raw.once) .. "。")
        end
        event.once = raw.once
    end

    -- 资格条件（§1.4：required_flag/min_age/max_age；全 nil 等价无条件）。
    if raw.condition ~= nil then
        if not util.is_table(raw.condition) then
            util.fail("invalid_argument", owner_id .. " 的 condition 必须是表或 nil，实际 "
                .. actual(raw.condition) .. "。")
        end
        reject_unknown_keys(raw.condition, CONDITION_KEY_WHITELIST, owner_id .. " 的 condition")
        local condition = {}
        if raw.condition.required_flag ~= nil then
            if type(raw.condition.required_flag) ~= "string" or raw.condition.required_flag == "" then
                util.fail("invalid_argument", owner_id .. " 的 condition.required_flag"
                    .. " 必须是非空字符串或 nil，实际 " .. actual(raw.condition.required_flag) .. "。")
            end
            condition.required_flag = raw.condition.required_flag
        end
        for _, field in ipairs({ "min_age", "max_age" }) do
            local v = raw.condition[field]
            if v ~= nil then
                if not is_nonneg_integer(v) then
                    util.fail("invalid_argument", owner_id .. " 的 condition." .. field
                        .. " 必须是 [0, " .. MAX_SAFE .. "] 内非负整数或 nil，实际 "
                        .. actual(v) .. "。")
                end
                condition[field] = v
            end
        end
        if next(condition) ~= nil then
            event.condition = condition
        end
    end

    event.include = build_expr(raw.include, owner_id .. " 的 include", false)
    event.exclude = build_expr(raw.exclude, owner_id .. " 的 exclude", false)

    -- 分支（BuildBranches :159-181）：when 必填、target_event_id 非空白；空数组=无分支。
    if raw.branches ~= nil then
        if not util.is_array(raw.branches) then
            util.fail("invalid_argument", owner_id .. " 的 branches 必须是数组或 nil，实际 "
                .. actual(raw.branches) .. "。")
        end
        if #raw.branches > 0 then
            local branches = {}
            for i, branch_raw in ipairs(raw.branches) do
                local branch_owner = owner_id .. " 的 branches[" .. i .. "]"
                if not util.is_table(branch_raw) then
                    util.fail("invalid_argument", branch_owner .. " 必须是表，实际 "
                        .. actual(branch_raw) .. "。")
                end
                reject_unknown_keys(branch_raw, BRANCH_KEY_WHITELIST, branch_owner)
                branches[i] = {
                    when = build_expr(branch_raw.when, branch_owner .. " 的 when", true),
                    target_event_id = trim_nonblank(branch_raw.target_event_id,
                        branch_owner, "target_event_id"),
                }
            end
            event.branches = branches
        end
    end

    -- 效果（BuildEffect :96-130）：最小集 set_attributes（§2.2）；全空等价无效果。
    if raw.effects ~= nil then
        if not util.is_table(raw.effects) then
            util.fail("invalid_argument", owner_id .. " 的 effects 必须是表或 nil，实际 "
                .. actual(raw.effects) .. "。")
        end
        reject_unknown_keys(raw.effects, EFFECT_KEY_WHITELIST, owner_id .. " 的 effects")
        local set_attributes = build_delta_map(raw.effects.set_attributes,
            owner_id .. " 的 effects.set_attributes")
        if set_attributes ~= nil then
            event.effects = { set_attributes = set_attributes }
        end
        -- resources 键原样透传（world-events-effects-contract.md §2/§3.1）：只做
        -- 表形状检查，零解释零应用；桥 world_events_resources 自校验并消费。
        if raw.effects.resources ~= nil then
            if not util.is_table(raw.effects.resources) then
                util.fail("invalid_argument", owner_id .. " 的 effects.resources 必须是表，实际 "
                    .. actual(raw.effects.resources) .. "。")
            end
            event.effects = event.effects or {}
            event.effects.resources = raw.effects.resources
        end
    end
    return event
end

-- 内容包 → 池（ValidatePackage :49-67 + 重复 id :24-26 + 分支目标全量存在性 :276-295）。
local function build_pool(raw_package)
    if not util.is_table(raw_package) then
        util.fail("invalid_argument", "world_events 内容包必须是表，实际 "
            .. actual(raw_package) .. "。")
    end
    reject_unknown_keys(raw_package, PACKAGE_KEY_WHITELIST, "world_events 内容包")
    if raw_package.format ~= PACKAGE_FORMAT then
        util.fail("invalid_argument", "world_events 内容包 format 必须是「" .. PACKAGE_FORMAT
            .. "」，实际 " .. actual(raw_package.format) .. "。")
    end
    if not util.is_integer(raw_package.version) or raw_package.version ~= 1 then
        util.fail("invalid_argument", "world_events 内容包 version 必须是 1，实际 "
            .. actual(raw_package.version) .. "。")
    end
    if not util.is_array(raw_package.events) or #raw_package.events == 0 then
        util.fail("invalid_argument", "world_events 内容包 events 必须是非空数组，实际 "
            .. actual(raw_package.events) .. "。")
    end

    local pool, by_id = {}, {}
    for index, raw_event in ipairs(raw_package.events) do
        local event = build_event(raw_event, index)
        if by_id[event.id] ~= nil then
            util.fail("invalid_argument", "world_events 内容包事件 id 重复：" .. actual(event.id) .. "。")
        end
        by_id[event.id] = event
        pool[#pool + 1] = event
    end
    for _, event in ipairs(pool) do
        if event.branches ~= nil then
            for _, branch in ipairs(event.branches) do
                if by_id[branch.target_event_id] == nil then
                    util.fail("invalid_argument", "world_events 内容包事件「" .. event.id
                        .. "」的分支引用未定义事件：" .. actual(branch.target_event_id) .. "。")
                end
            end
        end
    end
    return pool, by_id
end

------------------------------------------------------------------
-- 节与发布（session_state.lua:25-29/32-40 同语义内联；白名单恰两项，§3.2）
------------------------------------------------------------------

local function section_of(state)
    util.expect(util.is_table(state), "world_events：会话状态必须是表。")
    local section = state.sections[CAP_NAME]
    if section == nil then
        section = {}
        state.sections[CAP_NAME] = section
    end
    return section
end

local function fresh_section(state)
    local section = section_of(state)
    section.seed = 0        -- 0=未播种（§1.8；ensure_seed 后 1 起步）
    section.total = 0       -- 累计触发次数（TotalEventsTriggered）
    section.action_seq = 0  -- 动作序（ActionSequence）
    section.now = 0         -- 引擎私有天数计数（§2.4，冷却基数）
    section.seen = {}
    section.counts = {}
    section.last_days = {}
    section.attributes = {}
    return section
end

-- 同步直调监听器（session_state.publish 同语义；零抑制开关）。
local function publish(state, event, payload)
    for _, fn in ipairs(state.listeners) do
        fn(event, payload)
    end
end

------------------------------------------------------------------
-- setup(ctx) -> handle（§3.2）
------------------------------------------------------------------

local function setup(ctx, random_option)
    util.expect(util.is_table(ctx), "world_events setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "world_events setup：ctx.state 应为会话状态表。")
    local state = ctx.state

    -- 内容包（§1.2/§1.10）：nil → 空池；非 nil → 全矩阵校验入池，此后只读。
    local raw_package = nil
    if ctx.content ~= nil then
        if not util.is_table(ctx.content) then
            util.fail("invalid_argument", "world_events setup：ctx.content 必须是表或 nil，实际 "
                .. type(ctx.content) .. "。")
        end
        raw_package = ctx.content.world_events
    end
    local pool, by_id = {}, {}
    if raw_package ~= nil then
        pool, by_id = build_pool(raw_package)
    end

    -- 随机源（§3.2）：options.random 注入或系统缺省源；仅播种/读档兜底，不入掷点路径。
    local random = random_option or world_random.system_random()
    local section = fresh_section(state)
    world_random.ensure_seed(section, random) -- 新游戏播种恰一次（§1.8；1 起步）

    ------------------------------------------------------------------
    -- 条件求值（EvaluateEventCondition :199-212 / EvaluateLifeAttributeCondition :214-228）
    ------------------------------------------------------------------

    local function compare_values(current, op, value)
        if op == "lt" then return current < value end
        if op == "lte" then return current <= value end
        if op == "gt" then return current > value end
        if op == "gte" then return current >= value end
        if op == "eq" then return current == value end
        if op == "ne" then return current ~= value end
        -- 不可达（装配期白名单校验 op）；防御性保持未知算符显式失败。
        util.fail("invalid_argument", "未知比较算符：" .. actual(op) .. "。")
    end

    local function eval_expr(expr)
        local kind = expr.kind
        if kind == "always" then
            return true
        elseif kind == "never" then
            return false
        elseif kind == "all" then
            for _, child in ipairs(expr.conditions) do
                if not eval_expr(child) then
                    return false
                end
            end
            return true
        elseif kind == "any" then
            for _, child in ipairs(expr.conditions) do
                if eval_expr(child) then
                    return true
                end
            end
            return false
        elseif kind == "not" then
            return not eval_expr(expr.condition)
        elseif kind == "attribute" then
            local current = section_of(state).attributes[expr.attribute_id] or 0 -- 缺省 0（§2.3）
            return compare_values(current, expr.op, expr.value)
        elseif kind == "event_seen_any" then
            local seen = section_of(state).seen
            for _, id in ipairs(expr.event_ids) do
                if seen[id] then
                    return true
                end
            end
            return false
        end
        -- 不可达（装配期白名单校验 type）。
        util.fail("invalid_argument", "未知条件类型：" .. actual(kind) .. "。")
    end

    -- 资格四闸 + 复合条件（IsEligible :84-127 / IsEligibleForEventConditions :129-144；
    -- age 缺省 0/999 对齐 :116-121 逐字语义）。
    local function is_eligible(event, flag, age)
        local sec = section_of(state)
        if event.once and sec.seen[event.id] then
            return false
        end
        if event.cooldown > 0 and sec.last_days[event.id] ~= nil
            and (sec.now - sec.last_days[event.id]) < event.cooldown then
            return false
        end
        if event.max_occurrences > 0 and (sec.counts[event.id] or 0) >= event.max_occurrences then
            return false
        end
        if event.condition ~= nil then
            if event.condition.required_flag ~= nil and flag ~= event.condition.required_flag then
                return false
            end
            if event.condition.min_age ~= nil and (age or 0) < event.condition.min_age then
                return false
            end
            if event.condition.max_age ~= nil and (age or 999) > event.condition.max_age then
                return false
            end
        end
        if event.include ~= nil and not eval_expr(event.include) then
            return false
        end
        if event.exclude ~= nil and eval_expr(event.exclude) then
            return false
        end
        return true
    end

    ------------------------------------------------------------------
    -- 重入守卫（重入预算批 2026-11-22）
    ------------------------------------------------------------------

    -- 监听器同步重入守卫：两个 setup 闭包私有计数器（不入节数据、不入存档——
    -- §3.3 冻结的 8 键形状不变；闭包私有 ⇒ 跨会话天然隔离）。
    --   guard_depth：进行中顶层调用层数（0=空闲；≥2 即监听器内同步重入）。
    --   guard_total：当前最外层调用已应用的 RecordAndApply 总帧数（含全部重入子链；
    --     try_trigger/trigger_required 任何入口混用同计一账，不可绕过）。
    -- 上界（模块级 MAX_REENTRY_DEPTH/MAX_CALL_EVENTS）双闸：深度直接约束栈深
    -- （≤8×64 嵌套帧 + 常数，lupa Lua 5.1 纯 Lua 递归上限实测 16383，余量 ~27×），
    -- 总量约束最外层调用全树工作规模（封死「每层链预算各自重置」的绕过路径）。
    -- 超限一律精确 fail(invalid_argument)，绝不触栈溢出、不用计时判断。
    -- 出口复位：run_top_level 的 pcall 仅为守卫复位而设（引擎全库唯一 pcall）——
    --   全部出口（正常返回/预算失败/监听器抛错）计数归零无粘滞；错误对象经
    --   error(err, 0) 原样重抛（level 0 不追加位置、不改写值）：零吞、零转译，
    --   §3.6「原样冒泡」语义保持。
    local guard_depth = 0
    local guard_total = 0

    local function run_top_level(fn)
        if guard_depth >= MAX_REENTRY_DEPTH then
            util.fail("invalid_argument", "world_events 监听器重入深度超限：会话内已有 "
                .. guard_depth .. " 层顶层调用进行中（上限 " .. MAX_REENTRY_DEPTH
                .. "，含最外层）。已应用事件不回滚（链非原子），计数器与随机序列"
                .. "已按已应用前缀推进。")
        end
        if guard_depth == 0 then
            guard_total = 0 -- 最外层入口防御性重置（不变式：出口复位后必为 0）
        end
        guard_depth = guard_depth + 1
        local ok, result = pcall(fn)
        guard_depth = guard_depth - 1
        if guard_depth == 0 then
            guard_total = 0 -- 最外层出口（含异常）复位共享总预算
        end
        if not ok then
            error(result, 0) -- 原样重抛（零吞零转译零改写）
        end
        return result
    end

    ------------------------------------------------------------------
    -- 触发登记与效果（RecordAndApply :146-169 / ResolveBranchTarget :171-197）
    ------------------------------------------------------------------

    -- 触发登记与效果（RecordAndApply :146-169 / ResolveBranchTarget :171-197）。
    -- chain_path（有界性补齐）：本帧路径表，顶层调用传 {}，递归共享；预算在每帧入口
    -- 检查（未应用第 65 帧即精确 fail），消息含已应用链路径，已应用事件不回滚（链非
    -- 原子：seen/counts/total/action_seq/last_days/attributes 已按前缀推进，随机序列
    -- 同步推进）。两个 return 出口都先回退本帧路径再返回（无共享残留状态）。
    -- guard_total（重入预算批）：每帧入口在链预算之后检查最外层调用共享总预算，通过
    -- 即入账（含后续中途失败的帧——计数器已登记的帧同规入账，语义对齐「已应用前缀」）。
    local function record_and_apply(event, via_branch, chain_path)
        if #chain_path + 1 > MAX_CHAIN_EVENTS then
            util.fail("invalid_argument", "world_events 分支链工作预算超限：本次触发沿链已应用 "
                .. #chain_path .. " 个事件（上限 " .. MAX_CHAIN_EVENTS .. "），链路径 "
                .. chain_path_text(chain_path, event.id)
                .. "。已应用事件不回滚（链非原子），计数器与随机序列已按已应用前缀推进。")
        end
        if guard_total + 1 > MAX_CALL_EVENTS then
            util.fail("invalid_argument", "world_events 最外层调用共享总预算超限：本次最外层调用"
                .. "（含全部监听器重入子链）已应用 " .. guard_total .. " 个事件（上限 "
                .. MAX_CALL_EVENTS .. "），当前链路径 " .. chain_path_text(chain_path, event.id)
                .. "。已应用事件不回滚（链非原子），计数器与随机序列已按已应用前缀推进。")
        end
        guard_total = guard_total + 1
        chain_path[#chain_path + 1] = event.id
        local sec = section_of(state)
        -- 触发登记（EventDefinitions.cs:147-156；:149 以当前天数覆盖 RecordEvent 的 0）
        sec.seen[event.id] = true
        sec.counts[event.id] = (sec.counts[event.id] or 0) + 1
        sec.total = sec.total + 1
        sec.action_seq = sec.action_seq + 1
        sec.last_days[event.id] = sec.now
        -- 效果最小集：set_attributes（§2.2；属性增量累加）。累计结果越 [-2^53+1,
        -- 2^53-1] 即刻精确 fail（写入前拦截；修复前静默失真——探针⑧实证 delta 2^53
        -- 后 +1 结果停在 2^53）。域内结果必精确（两域内精确整数之和若越界必 ≥2^53
        -- 量级，被本检查捕获；域内则 double 可精确表示）。
        local changed = {}
        if event.effects ~= nil then
            -- 两遍式（重入预算批 2026-11-22）：先全量预检全部键的累计域，再统一写入。
            -- 修复前单遍边检边写：pairs 先序键已写入后次键越域 → 部分属性改写，且改写
            -- 集合随 pairs 顺序不定。现语义：任一键越域即本事件全部属性不写入（事件内
            -- 属性写入原子化；链级计数失败语义不变——计数器已登记、已应用前缀不回滚）。
            -- set_attributes 为桥透传面（world-events-effects-contract.md §2）可能缺席
            -- （事件只带 resources 键）——缺席时引擎零属性写入，其余语义不变。
            local set_attributes_map = event.effects.set_attributes
            if util.is_table(set_attributes_map) then
                local updates = {}
                for key, delta in pairs(set_attributes_map) do
                    local updated = (sec.attributes[key] or 0) + delta
                    if updated > MAX_SAFE or updated < -MAX_SAFE then
                        chain_path[#chain_path] = nil
                        util.fail("invalid_argument", "world_events 事件「" .. event.id
                            .. "」的属性「" .. key .. "」累计结果 " .. tostring(updated)
                            .. " 超出 [-" .. MAX_SAFE .. ", " .. MAX_SAFE
                            .. "] 精确整数域。本事件计数器已登记、本事件全部属性未写入"
                            .. "（先全量预检后统一写入，无部分改写）；链非原子不回滚。")
                    end
                    updates[key] = updated
                end
                for key, updated in pairs(updates) do
                    sec.attributes[key] = updated
                    changed[key] = updated
                end
            end
        end
        -- 恰一次发布（§2.5；先变更后发布，对齐 C# :152-163 顺序）
        publish(state, "world_event_triggered", {
            event_id = event.id,
            trigger = event.trigger,
            name = event.name,
            description = event.description,
            via_branch = via_branch,
        })
        -- 分支链：按序首个条件通过的 branch 递归 RecordAndApply（:165-197）。
        if event.branches ~= nil then
            local target = nil
            for _, branch in ipairs(event.branches) do
                if eval_expr(branch.when) then
                    local resolved = by_id[branch.target_event_id]
                    if resolved == nil then
                        -- 装配期已全量校验；防御性保持（对齐 C# :186-187 运行期异常）。
                        chain_path[#chain_path] = nil
                        util.fail("unknown_event", "事件「" .. event.id .. "」的分支引用未注册事件："
                            .. actual(branch.target_event_id) .. "。")
                    end
                    if resolved.once and sec.seen[resolved.id] then
                        chain_path[#chain_path] = nil
                        return changed -- 目标 once&&seen：链条终止不报错（:188-191）
                    end
                    target = resolved
                    break
                end
            end
            if target ~= nil then
                record_and_apply(target, true, chain_path)
            end
        end
        chain_path[#chain_path] = nil
        return changed
    end

    local function event_view(event)
        return {
            id = event.id,
            name = event.name,
            description = event.description,
            trigger = event.trigger,
            category = event.category,
            post_description = event.post_description,
        }
    end

    ------------------------------------------------------------------
    -- handle（冻结面 §3.2；点/冒号调用均支持）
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

    -- context=nil 或 {flag=串或nil, age=整数或nil}（§3.2）；未知键/类型错 fail。
    local function parse_context(context)
        if context == nil then
            return nil, nil
        end
        if not util.is_table(context) then
            util.fail("invalid_argument", "try_trigger 的 context 必须是表或 nil，实际 "
                .. type(context) .. "。")
        end
        for key in pairs(context) do
            if key ~= "flag" and key ~= "age" then
                util.fail("invalid_argument", "try_trigger 的 context 含未知键："
                    .. actual(key) .. "。")
            end
        end
        local flag = context.flag
        if flag ~= nil and type(flag) ~= "string" then
            util.fail("invalid_argument", "context.flag 必须是字符串或 nil，实际 "
                .. actual(flag) .. "。")
        end
        local age = context.age
        if age ~= nil and not is_exact_integer(age) then
            util.fail("invalid_argument", "context.age 必须是 [-" .. MAX_SAFE .. ", "
                .. MAX_SAFE .. "] 内整数或 nil，实际 " .. actual(age) .. "。")
        end
        return flag, age
    end

    -- 抽取（TryTriggerResult :29-66）：trigger 匹配 → weight>0 → IsEligible →
    -- Σweight → 确定性掷点（RecordAndApply 之前）→ 累计权重线性选区。无合格 → nil。
    -- 重入守卫（重入预算批）：入参预检（纯校验，零状态）在守卫外；触发路径整体经
    -- run_top_level——深度/总预算双闸 + 全出口复位。两入口共用同一守卫，互调不绕过。
    function handle.try_trigger(first, second, third)
        local trigger, context = arg2(first, second, third)
        if is_blank(trigger) then
            util.fail("invalid_argument", "try_trigger 需要 trigger 非空白字符串，实际 "
                .. actual(trigger) .. "。")
        end
        local flag, age = parse_context(context)
        return run_top_level(function()
            local sec = section_of(state)
            local eligible = {}
            for _, event in ipairs(pool) do
                if event.trigger == trigger and event.weight > 0
                    and is_eligible(event, flag, age) then
                    eligible[#eligible + 1] = event
                end
            end
            if #eligible == 0 then
                return nil
            end
            local total_weight = 0
            for _, event in ipairs(eligible) do
                total_weight = total_weight + event.weight
            end
            -- 累计权重精确域闸（有界性补齐）：单项 weight 已在装配期限 [0,2^53-1]，此处拦
            -- Σweight 越域（修复前两条 weight=2^53 事件 Σ=2^54 → roll 恒 <2^32 <2^53，
            -- 首事件 100% 吞掉等权对手——探针⑨实证的静默失真）。域内序列逐值不变。
            if total_weight > MAX_SAFE then
                util.fail("invalid_argument", "world_events trigger「" .. actual(trigger)
                    .. "」合格事件累计权重 " .. tostring(total_weight) .. " 超出 [0, "
                    .. MAX_SAFE .. "] 精确整数域，拒绝掷点。")
            end
            local roll = world_random.hash(sec.seed, sec.action_seq, sec.total, total_weight)
            local accum = 0
            local picked = nil
            for _, event in ipairs(eligible) do
                accum = accum + event.weight
                if roll < accum then
                    picked = event
                    break
                end
            end
            if picked == nil then
                return nil -- 不可达（roll ∈ [0, total_weight)）；对齐 C# picked null 分支
            end
            local changed = record_and_apply(picked, false, {})
            return { event = event_view(picked), attributes = changed }
        end)
    end

    -- 直接触发（TriggerRequired :68-76）：按 id 命中即 RecordAndApply，绕过全部资格
    -- 检查（once/cooldown/max/required_flag/age/include/exclude 均不校验）；未注册 fail。
    -- 重入守卫同 try_trigger（id 查表/unknown_event 为纯校验在守卫外）。
    function handle.trigger_required(first, second)
        local id = arg1(first, second)
        if is_blank(id) then
            util.fail("invalid_argument", "trigger_required 需要事件 id 非空白字符串，实际 "
                .. actual(id) .. "。")
        end
        local event = by_id[id]
        if event == nil then
            util.fail("unknown_event", "事件未注册：" .. actual(id) .. "。")
        end
        return run_top_level(function()
            local changed = record_and_apply(event, false, {})
            return { event = event_view(event), attributes = changed }
        end)
    end

    function handle.has_seen(first, second)
        local id = arg1(first, second)
        if type(id) ~= "string" then
            util.fail("invalid_argument", "has_seen 需要字符串事件 id，实际 " .. actual(id) .. "。")
        end
        if section_of(state).seen[id] then
            return true
        end
        return false
    end

    function handle.trigger_count(first, second)
        local id = arg1(first, second)
        if type(id) ~= "string" then
            util.fail("invalid_argument", "trigger_count 需要字符串事件 id，实际 " .. actual(id) .. "。")
        end
        return section_of(state).counts[id] or 0
    end

    function handle.total_triggered()
        return section_of(state).total
    end

    function handle.get_attribute(first, second)
        local id = arg1(first, second)
        if type(id) ~= "string" then
            util.fail("invalid_argument", "get_attribute 需要字符串属性 id，实际 " .. actual(id) .. "。")
        end
        return section_of(state).attributes[id] or 0 -- 缺省 0（§3.2）
    end

    function handle.set_now(first, second)
        local value = arg1(first, second)
        if not is_nonneg_integer(value) then
            util.fail("invalid_argument", "set_now 需要是 [0, " .. MAX_SAFE
                .. "] 内非负整数，实际 " .. actual(value) .. "。")
        end
        section_of(state).now = value
    end

    function handle.now()
        return section_of(state).now
    end

    ------------------------------------------------------------------
    -- 存档回调（save_sections 冻结机制自动调用；点/冒号调用均支持；§3.3）
    ------------------------------------------------------------------

    -- 节数据拷贝：seen=字节序数组，counts/last_days/attributes 键字节序构造（§1.9）。
    function handle.save_data(first, second)
        local st = arg1(first, second) or state
        local sec = section_of(st)
        local seen_list = {}
        for id in pairs(sec.seen) do
            seen_list[#seen_list + 1] = id
        end
        table.sort(seen_list)
        local counts, last_days, attributes = {}, {}, {}
        for _, key in ipairs(sorted_keys(sec.counts)) do
            counts[key] = sec.counts[key]
        end
        for _, key in ipairs(sorted_keys(sec.last_days)) do
            last_days[key] = sec.last_days[key]
        end
        for _, key in ipairs(sorted_keys(sec.attributes)) do
            attributes[key] = sec.attributes[key]
        end
        return {
            seed = sec.seed,
            total = sec.total,
            action_seq = sec.action_seq,
            now = sec.now,
            seen = seen_list,
            counts = counts,
            last_days = last_days,
            attributes = attributes,
        }
    end

    local SAVE_KEY_WHITELIST = {
        seed = true, total = true, action_seq = true, now = true,
        seen = true, counts = true, last_days = true, attributes = true,
    }

    -- 存档校验的数值域与运行期入参闸同一精确域（有界性补齐）：修复前 validate 对
    -- ±Inf/2^53 域外值放行（探针⑥⑦实证 inf 属性/now 均通过），读回后运行期才炸。
    local function check_nonneg(value)
        if not is_nonneg_integer(value) then
            return "必须是 [0, " .. MAX_SAFE .. "] 内非负整数，实际 " .. actual(value) .. "。"
        end
        return nil
    end

    local function check_int(value)
        if not is_exact_integer(value) then
            return "必须是 [-" .. MAX_SAFE .. ", " .. MAX_SAFE .. "] 内整数，实际 "
                .. actual(value) .. "。"
        end
        return nil
    end

    -- 映射字段逐键校验（键按字节序扫描，确定性报告首个坏键）。
    local function check_map(map, field, check_value)
        if not util.is_table(map) then
            return string.format("world_events.%s 必须是表，实际 %s。", field, type(map))
        end
        for _, key in ipairs(sorted_keys(map)) do
            if type(key) ~= "string" or key == "" then
                return string.format("world_events.%s 的键必须是非空字符串，实际 %s。",
                    field, actual(key))
            end
            local err = check_value(map[key])
            if err ~= nil then
                return string.format("world_events.%s[%s] %s", field, actual(key), err)
            end
        end
        return nil
    end

    -- 逐条坏档消息（缺字段/类型错/负数/seen 非数组/键重复；消息含字段名与实际值；
    -- 风格对齐 save_sections.lua:29-32。无迁移链，字段缺失即拒）。
    local function validate_message(data)
        if not util.is_table(data) then
            return string.format("world_events 存档 data 必须是表，实际 %s。", type(data))
        end
        for _, key in ipairs(sorted_keys(data)) do
            if not SAVE_KEY_WHITELIST[key] then
                return "world_events 存档含未知键：" .. actual(key) .. "。"
            end
        end
        for _, field in ipairs({ "seed", "total", "action_seq", "now" }) do
            local err = check_nonneg(data[field])
            if err ~= nil then
                return "world_events." .. field .. " " .. err
            end
        end
        local seen = data.seen
        if not util.is_array(seen) then
            return "world_events.seen 必须是字符串数组，实际 " .. type(seen) .. "。"
        end
        local seen_set = {}
        for i, id in ipairs(seen) do
            if type(id) ~= "string" or id == "" then
                return string.format("world_events.seen[%d] 必须是非空字符串，实际 %s。",
                    i, actual(id))
            end
            if seen_set[id] then
                return "world_events.seen 含重复条目：" .. actual(id) .. "。"
            end
            seen_set[id] = true
        end
        local err = check_map(data.counts, "counts", check_nonneg)
        if err ~= nil then
            return err
        end
        err = check_map(data.last_days, "last_days", check_nonneg)
        if err ~= nil then
            return err
        end
        err = check_map(data.attributes, "attributes", check_int)
        if err ~= nil then
            return err
        end
        return nil
    end

    function handle.validate(first, second)
        local data = arg1(first, second)
        return validate_message(data)
    end

    -- 纯回填（零发布零副作用，optional-time §7.6 口径）：先清节再逐字段回填，整体替换。
    -- seed 兜底（§1.8，对齐 EventDefinitions.cs:136-138：非正整数 → 视同未播种 0 →
    -- world_random.restore_seed 经随机源兜底；正整数种子精确保留）。
    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        st = st or state
        local section = section_of(st)
        for key in pairs(section) do
            section[key] = nil
        end
        section.seed = data.seed
        section.total = data.total
        section.action_seq = data.action_seq
        section.now = data.now
        section.seen = {}
        if util.is_array(data.seen) then
            for _, id in ipairs(data.seen) do
                section.seen[id] = true
            end
        end
        section.counts = {}
        if util.is_table(data.counts) then
            for key, value in pairs(data.counts) do
                section.counts[key] = value
            end
        end
        section.last_days = {}
        if util.is_table(data.last_days) then
            for key, value in pairs(data.last_days) do
                section.last_days[key] = value
            end
        end
        section.attributes = {}
        if util.is_table(data.attributes) then
            for key, value in pairs(data.attributes) do
                section.attributes[key] = value
            end
        end
        if not (is_exact_integer(section.seed) and section.seed > 0) then
            -- 精确域闸（有界性补齐）：±Inf/越域种子同视未播种走兜底（对齐
            -- world_random.is_positive_integer 的 NaN/±Inf 显式排除口径）。
            section.seed = 0
            world_random.restore_seed(section, random)
        end
    end

    return handle
end

------------------------------------------------------------------
-- def 工厂（§3.2：options=nil 或仅含 random 键（表或 nil）；其他键 fail invalid_argument）
------------------------------------------------------------------

function M.def(options)
    local random_option = nil
    if options ~= nil then
        if type(options) ~= "table" then
            util.fail("invalid_argument", "world_events def 的 options 必须是表或 nil，实际 "
                .. type(options) .. "。")
        end
        for key in pairs(options) do
            if key ~= "random" then
                util.fail("invalid_argument", "world_events def 的 options 仅接受 random 键，"
                    .. "遇到未知键：" .. actual(key) .. "。")
            end
        end
        random_option = options.random
        if random_option ~= nil and type(random_option) ~= "table" then
            util.fail("invalid_argument", "world_events def 的 options.random 必须是表或 nil，实际 "
                .. type(random_option) .. "。")
        end
    end
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            return setup(ctx, random_option)
        end,
    }
end

return M
