-- kernel/common/expr/evaluator.lua -- 表达式树求值器（纯 Lua 5.1；.zcode/expression-contract.md §4/§5/§6/§7）。
-- 语法集 = C# 实际全集（StoryCompiler.cs:359-369：var/pred/not/and/or/==/!=/>/>=/</<=，无算术）。
-- 求值语义逐条对证 StoryRunner.cs:209-252：谓词返回恒布尔（:222）、not/and/or 操作数
-- RequireBoolean（:224-243）、and 左假不评右 / or 左真不评右（:237-238）、==/!= 跨型抛
-- （:254-256）、序比较仅 number（:266-268）；顶层条件须布尔（:180 RequireBoolean）。
--
-- 本文件不含任何动态执行通道（无字符串编解码执行、无外部模块加载）；求值只吃 §4 冻结 AST，
-- 解析归解析器文件。模块依赖为零：错误表直接 error() 抛出（合同 §7 明文豁免 util.fail
-- 无位置参数），kernel/common/expr/*.lua 允许的 kernel.util 依赖亦不使用。
--
-- Lua 语义取舍（合同 §9，本文件相关项）：
--   1) 三型严格 boolean/number/string：nil/0/"" 不再"为真"，对齐 RequireBoolean。
--   2) Lua 5.1 number 即 double；NaN/Inf 于求值前与每步边界拒绝（§6），有限判定为
--      (math.floor(x)~=x 且 x~=x) 或 math.abs(x)==math.huge，因此 C#
--      double.Equals(NaN,NaN)==true 角落不可达；字符串化仅用于 message。
--   3) ==/!= 跨型抛错不返 false；and/or 短路前先校验左操作数类型（C# :237 同序）。
--   4) 谓词实参为全表达式运行时语义（超集）；旧剧情 ["pred",…] 编译期限制仍在
--      content_loader，不属本库。
--   5) 顶层结果仅 boolean（§9.7）；比较不结合、无算术（§9.6）。
--   6) 限制缺省沿用 C# 级别（§9.8）：max_depth=64、max_eval_steps=1024；宿主覆写必须
--      正整数。分工：max_depth/max_eval_steps 由本文件执行；max_nodes/max_source_length
--      属解析侧（求值器无源文本、不建树），本文件只校验其正整数形状、不执行。
--      2026-11-22 预扫预算批新增 max_scan_steps（预扫独立工作预算，缺省 4096；调用方
--      显式传入正整数 max_nodes 时缺省放大为 4×max_nodes+8，保证 ≤max_nodes 的常规树
--      一次预扫必在预算内——旧调用兼容）。求值步数语义不变：仍按实际访问计步，预扫
--      不计入、不缓存宿主回调结果。
--
-- 计量约定：深度=AST 嵌套层（根=1，解析与求值同计）；步数=求值期访问节点次数（求值入口
-- 即计步；短路右子树零访问、预扫不计步）。求值前静态预扫（scan_ast，2026-11-22 重写）：
--   旧实现按“根→叶路径”逐条枚举子树（无 visited 集）：共享子树 DAG 被按路径重复枚举，
--   K 层菱形共享产生 2^K 条路径（本仓小构造实探：21 节点 d=20 → 1.03s、23 节点 d=22 →
--   4.06s，每加深 2 层 ≈4 倍；且预扫不受 max_eval_steps 约束，该参数对预扫形同虚设）。
--   重写后三要点（§4 冻结 AST 由解析器产出必为无环树；外部直接传入的结构按防御处理）：
--   1) 记忆化：每唯一节点只校验一次形状/有限字面量。局部校验均为节点自身属性、与到达
--      路径无关，记忆化不丢任何校验；死分支节点同样被遍历校验（静态值不依赖求值路径）。
--      记账用侧表（state/f），不改写 AST 节点（重复求值无污染）。
--   2) 精确最大路径深度：f[n]=1+max(f[子])（后序、显式栈、父帧累计最大子值），共享节点
--      按“最深到达路径”精确计量——不因共享跳过更深路径校验。f(root)>max_depth 时沿
--      最大 f 子链下行定位深度恰为 max_depth+1 的越限节点（与旧实现链形 AST 的报错
--      位置/实际值一致）。
--   3) 路径环检测：灰/黑双色标记，子边回指当前路径（灰）→ 环 → EXPRT_LIMIT_EXCEEDED
--      （沿前批交接锁定：环按深度上限类错误有界终止，EXPRESSION-HANDOFF.md §7.2）。
--   独立工作预算：预扫计费单位 = 节点首次访问 +1 / 子边检视 +1 / 节点收尾计深 +1 /
--   深度定位回走子边检视 +1；任一单位使累计超过 max_scan_steps → EXPRT_LIMIT_EXCEEDED
--   （预扫工作量超限）。全部循环按计费单位推进，预扫总工作量有确定上界（常规树 N 节点
--   计费 2N+E-1=3N-1），不依赖超时兜底。预扫不访问 env。
--
-- 职责边界：无 IO、无时钟、无随机、不写 env/state；宿主回调（variables 函数、谓词函数）
-- 抛出的异常原样保留向上传播（不捕获不吞掉），其返回值不作可信类型假设、逐一面检。
--
-- 错误模型（§7）：error({ code, message, location={source,line,col,offset} })；location.source
-- 取 options.source，缺省 "expr"；节点 pos 缺省宽容（1/1/0）。位置选取约定：值来源错误
-- （字面量/变量/注入值/NaN）用产出节点 pos；类型要求失败（not/and/or 操作数、==/!= 跨型、
-- 序比较、谓词返回、顶层）用施加要求的节点 pos。
--
-- 注意：宿主覆写 max_depth 超过解释器递归上限（数千层）时求值递归可能触栈；缺省 64 安全。

local M = {}

local DEFAULT_MAX_DEPTH = 64
local DEFAULT_MAX_STEPS = 1024
-- 预扫独立工作预算缺省（与 max_eval_steps 互相独立）：常规树 N 节点预扫计费 3N-1，
-- 4096 覆盖合同默认解析上限（max_nodes=256 → 计费 ≤767）的 5 倍余量。
local DEFAULT_MAX_SCAN_STEPS = 4096

-- 二元运算符全集（StoryCompiler.cs:359-369，冻结）。
local BINARY_OPS = {
    ["and"] = true, ["or"] = true, ["=="] = true, ["!="] = true,
    [">"] = true, [">="] = true, ["<"] = true, ["<="] = true,
}

-- 抛 §7 结构化错误（合同 §7 豁免：util.fail 无位置参数，expr 模块直接 error()）。
local function fail(code, message, location)
    error({ code = code, message = message, location = location })
end

-- 无节点上下文的错误位置（options/env 形态错误用）。
local function default_location(source_name)
    return { source = source_name or "expr", line = 1, col = 1, offset = 0 }
end

-- location 组装：节点 pos 缺省宽容（1/1/0）；source 取 options.source（缺省 "expr"）。
local function location_of(st, pos)
    local p = pos
    if type(p) ~= "table" then p = {} end
    return {
        source = st.source,
        line = p.line or 1,
        col = p.col or 1,
        offset = p.offset or 0,
    }
end

-- 有限数判定（§6）：NaN（math.floor(x)~=x 且 x~=x）或 |x| 趋 inf → 非有限。
local function is_finite_number(x)
    return not ((math.floor(x) ~= x and x ~= x) or math.abs(x) == math.huge)
end

local function nonfinite_name(x)
    if x ~= x then return "NaN" end
    if x > 0 then return "Inf" end
    return "-Inf"
end

-- 限制项校验（§9.8：宿主覆写必须正整数）。
local function check_limit(options, key, source_name)
    local v = options[key]
    if v == nil then return nil end
    if type(v) ~= "number" or math.floor(v) ~= v or v < 1 then
        fail("EXPRT_VALUE_INVALID",
            "选项 " .. key .. " 须为正整数，实际为 " .. tostring(v),
            default_location(source_name))
    end
    return v
end

-- options 校验（§5）：可省；source 为字符串或 nil；五项 limit 均校验正整数形状，
-- 其中 max_depth/max_eval_steps/max_scan_steps 生效，max_nodes/max_source_length 属
-- 解析侧不在此执行（max_nodes 仅参与 max_scan_steps 缺省量级推导）。
local function parse_options(options)
    if options == nil then
        return { source = "expr", max_depth = DEFAULT_MAX_DEPTH, max_steps = DEFAULT_MAX_STEPS,
                 max_scan_steps = DEFAULT_MAX_SCAN_STEPS }
    end
    if type(options) ~= "table" then
        fail("EXPRT_VALUE_INVALID",
            "options 须为表或 nil，实际为 " .. type(options), default_location("expr"))
    end
    local source = options.source
    if source ~= nil and type(source) ~= "string" then
        fail("EXPRT_VALUE_INVALID",
            "options.source 须为字符串或 nil，实际为 " .. type(source),
            default_location("expr"))
    end
    local source_name = source or "expr"
    local max_depth = check_limit(options, "max_depth", source_name) or DEFAULT_MAX_DEPTH
    local max_steps = check_limit(options, "max_eval_steps", source_name) or DEFAULT_MAX_STEPS
    local max_nodes = check_limit(options, "max_nodes", source_name)
    check_limit(options, "max_source_length", source_name)
    -- 预扫独立预算：显式 max_scan_steps 优先；缺省 4096，调用方显式传入正整数
    -- max_nodes 时放大为 4×max_nodes+8（≥ 任何 ≤max_nodes 节点常规树的预扫计费
    -- 3N-1 加回走余量），保证“解析侧放宽 max_nodes 后求值同一树”的旧调用兼容。
    local max_scan = check_limit(options, "max_scan_steps", source_name)
    if max_scan == nil then
        max_scan = DEFAULT_MAX_SCAN_STEPS
        if max_nodes ~= nil and 4 * max_nodes + 8 > max_scan then
            max_scan = 4 * max_nodes + 8
        end
    end
    return { source = source_name, max_depth = max_depth, max_steps = max_steps,
             max_scan_steps = max_scan }
end

-- env 校验（§5）：可省；variables=表|函数，predicates=表，arity=表（可选）。形态不符即拒。
local function parse_env(env, source_name)
    if env == nil then
        return { variables = {}, predicates = {}, arity = nil }
    end
    if type(env) ~= "table" then
        fail("EXPRT_VALUE_INVALID",
            "env 须为表或 nil，实际为 " .. type(env), default_location(source_name))
    end
    local variables = env.variables
    if variables == nil then variables = {} end
    local tv = type(variables)
    if tv ~= "table" and tv ~= "function" then
        fail("EXPRT_VALUE_INVALID",
            "env.variables 须为表或函数，实际为 " .. tv, default_location(source_name))
    end
    local predicates = env.predicates
    if predicates == nil then predicates = {} end
    if type(predicates) ~= "table" then
        fail("EXPRT_VALUE_INVALID",
            "env.predicates 须为表，实际为 " .. type(predicates),
            default_location(source_name))
    end
    local arity = env.arity
    if arity ~= nil and type(arity) ~= "table" then
        fail("EXPRT_VALUE_INVALID",
            "env.arity 须为表或 nil，实际为 " .. type(arity), default_location(source_name))
    end
    return { variables = variables, predicates = predicates, arity = arity }
end

-- 预扫工作量越限（确定性工作上界；实际值=已计费单位数，含触发本错误的单位）。
local function scan_budget_fail(node, st)
    fail("EXPRT_LIMIT_EXCEEDED",
        string.format("预扫工作量超限：预期 ≤%d，实际 %d", st.max_scan_steps, st.scan_steps),
        location_of(st, node.pos))
end

-- 环检测（灰节点=当前 DFS 路径中节点）：路径深度计量无界 → 按深度上限类错误
-- 有界终止（EXPRT-HANDOFF §7.2 锁定口径，code 保持 EXPRT_LIMIT_EXCEEDED）。
local function scan_cycle_fail(child, st)
    fail("EXPRT_LIMIT_EXCEEDED",
        "AST 存在环：沿子边回到当前路径中节点（kind=" .. tostring(child.kind)
        .. "），路径深度计量无界",
        location_of(st, child.pos))
end

-- 子边检视（计费 +1/边）：非节点表 → §4 形状错（消息与旧实现逐字一致）；回指当前
-- 路径（灰）→ 环；已完成（黑）→ 记忆化：子树已整体校验且 f 已精确，直接并入父帧
-- 最大子深度（不重入——共享节点不重复枚举路径）；未访问（白）→ 压栈延后（同父多条
-- 边指向同一未访问子节点会压入重复帧，由收尾/重复帧分支保证每条边恰一次贡献）。
-- pidx = 父帧在栈中位置（父帧收尾前其下方位置不移动，索引稳定）。
local function scan_edge(parent, child, label, pidx, stack, state, f, st)
    st.scan_steps = st.scan_steps + 1
    if st.scan_steps > st.max_scan_steps then
        scan_budget_fail(parent, st)
    end
    if type(child) ~= "table" then
        fail("EXPRT_VALUE_INVALID",
            label .. " 须为 AST 节点表，实际为 " .. type(child),
            location_of(st, parent.pos))
    end
    local s = state[child]
    if s == 1 then
        scan_cycle_fail(child, st)
    end
    if s == 2 then
        if f[child] > stack[pidx].best then
            stack[pidx].best = f[child]
        end
        return
    end
    stack[#stack + 1] = { node = child, best = 0, parent = pidx }
end

-- 深度定位回走：f(root) > max_depth 时沿最大 f 子链下行到深度恰为 max_depth+1 的
-- 节点（与旧实现链形 AST 的报错位置/实际值一致）；f(cur)=max子f+1 保证 argmax 子
-- 必存在直至目标深度；每条子边检视同样计费，工作量受同一预算约束。
local function scan_depth_locate(root, st, f)
    local target = st.max_depth + 1
    local cur = root
    for _ = 2, target do
        local best_child, best_f = nil, -1
        local kind = cur.kind
        if kind == "call" then
            for i = 1, #cur.args do
                st.scan_steps = st.scan_steps + 1
                if st.scan_steps > st.max_scan_steps then
                    scan_budget_fail(cur, st)
                end
                local fc = f[cur.args[i]]
                if fc > best_f then
                    best_f = fc
                    best_child = cur.args[i]
                end
            end
        elseif kind == "unary" then
            st.scan_steps = st.scan_steps + 1
            if st.scan_steps > st.max_scan_steps then
                scan_budget_fail(cur, st)
            end
            best_child = cur.operand
        elseif kind == "binary" then
            st.scan_steps = st.scan_steps + 1
            if st.scan_steps > st.max_scan_steps then
                scan_budget_fail(cur, st)
            end
            best_child = cur.left
            best_f = f[cur.left]
            st.scan_steps = st.scan_steps + 1
            if st.scan_steps > st.max_scan_steps then
                scan_budget_fail(cur, st)
            end
            if f[cur.right] > best_f then
                best_child = cur.right
            end
        end
        cur = best_child
    end
    fail("EXPRT_LIMIT_EXCEEDED",
        string.format("AST 深度超限：预期 ≤%d，实际 %d", st.max_depth, target),
        location_of(st, cur.pos))
end

-- 求值前静态校验（§6"求值前"；2026-11-22 重写为 DAG 安全版，见文件头计量约定）：
--   - 显式栈 + 灰/黑双色记忆化：每唯一节点访问一次（形状/字段/有限字面量校验，
--     死分支同样覆盖）；子边回指灰节点 → 环（EXPRT_LIMIT_EXCEEDED）；
--   - 后序精确最大路径深度 f[n]=1+max(f[子])，f(root)>max_depth → 回走定位
--     EXPRT_LIMIT_EXCEEDED（共享节点按最深到达路径计量，不跳过更深路径校验）；
--   - 计费单位（节点访问/子边检视/收尾计深/回走子边）逐单位校验 max_scan_steps，
--     预扫工作量确定有界，与 max_eval_steps 无关；不访问 env、不计求值步数。
--   记账全部用侧表（state/f/栈帧），不改写 AST 节点。
local function scan_ast(root, st)
    if type(root) ~= "table" then
        fail("EXPRT_VALUE_INVALID",
            "ast 须为 §4 AST 根节点表，实际为 " .. type(root), default_location(st.source))
    end
    local state = {} -- 唯一节点 → 1=当前路径中（灰）/ 2=已完成（黑）
    local f = {}     -- 唯一节点 → 自该节点沿子边的最长路径节点数（后序记忆化）
    local stack = { { node = root, best = 0, parent = nil } }
    while #stack > 0 do
        local frame = stack[#stack]
        local node = frame.node
        if state[node] == nil then
            -- 首次访问（计费 +1）：本地校验 + 子边检视
            st.scan_steps = st.scan_steps + 1
            if st.scan_steps > st.max_scan_steps then
                scan_budget_fail(node, st)
            end
            state[node] = 1
            local pidx = #stack
            local kind = node.kind
            if kind == "literal" then
                local value = node.value
                local tv = type(value)
                if tv ~= "string" and tv ~= "number" and tv ~= "boolean" then
                    fail("EXPRT_VALUE_INVALID",
                        "literal.value 须为 string|number|boolean，实际为 " .. tv,
                        location_of(st, node.pos))
                end
                if tv == "number" and not is_finite_number(value) then
                    fail("EXPRT_VALUE_INVALID",
                        "数字字面量须为有限数，实际为 " .. nonfinite_name(value),
                        location_of(st, node.pos))
                end
            elseif kind == "var" then
                if type(node.name) ~= "string" then
                    fail("EXPRT_VALUE_INVALID",
                        "var.name 须为字符串，实际为 " .. type(node.name),
                        location_of(st, node.pos))
                end
            elseif kind == "call" then
                if type(node.name) ~= "string" then
                    fail("EXPRT_VALUE_INVALID",
                        "call.name 须为字符串，实际为 " .. type(node.name),
                        location_of(st, node.pos))
                end
                if type(node.args) ~= "table" then
                    fail("EXPRT_VALUE_INVALID",
                        "call.args 须为参数表，实际为 " .. type(node.args),
                        location_of(st, node.pos))
                end
                for i = 1, #node.args do
                    scan_edge(node, node.args[i], "call.args[" .. i .. "]", pidx,
                        stack, state, f, st)
                end
            elseif kind == "unary" then
                if node.op ~= "not" then
                    fail("EXPRT_VALUE_INVALID",
                        "unary.op 仅支持 not，实际为 " .. tostring(node.op),
                        location_of(st, node.pos))
                end
                scan_edge(node, node.operand, "unary.operand", pidx, stack, state, f, st)
            elseif kind == "binary" then
                if not BINARY_OPS[node.op] then
                    fail("EXPRT_VALUE_INVALID",
                        "binary.op 须为 and/or/==/!=/>/>=/</<= 之一，实际为 " .. tostring(node.op),
                        location_of(st, node.pos))
                end
                scan_edge(node, node.left, "binary.left", pidx, stack, state, f, st)
                scan_edge(node, node.right, "binary.right", pidx, stack, state, f, st)
            else
                fail("EXPRT_VALUE_INVALID",
                    "未知节点 kind，须为 literal/var/call/unary/binary，实际为 " .. tostring(kind),
                    location_of(st, node.pos))
            end
        elseif state[node] == 1 then
            -- 收尾（计费 +1）：全部子树已收尾，f = 最大子深度 + 1；并入父帧
            stack[#stack] = nil
            st.scan_steps = st.scan_steps + 1
            if st.scan_steps > st.max_scan_steps then
                scan_budget_fail(node, st)
            end
            f[node] = frame.best + 1
            state[node] = 2
            if frame.parent ~= nil then
                local pf = stack[frame.parent]
                if f[node] > pf.best then
                    pf.best = f[node]
                end
            end
        else
            -- 重复帧/防御分支：同节点已被处理（黑，f 已定）。父帧在其展开期检视
            -- 子边时子节点尚未访问（白）→ 同一子节点被压入多个帧（菱形共享/跨父
            -- 重复引用）；实际子树仅由首个出栈帧处理一次，其余帧弹出并向各自父帧
            -- 并入 f 值——保证每条 (父,子) 边恰一次贡献（max 累积幂等）。
            stack[#stack] = nil
            if frame.parent ~= nil and f[node] ~= nil then
                local pf = stack[frame.parent]
                if f[node] > pf.best then
                    pf.best = f[node]
                end
            end
        end
    end
    if f[root] > st.max_depth then
        scan_depth_locate(root, st, f)
    end
end

-- 变量取值（§6）：nil 一律未知；注入值严格三型面检（宿主回调不作可信类型假设）。
local function fetch_variable(node, st)
    local name = node.name
    local getter = st.variables
    local value
    if type(getter) == "function" then
        value = getter(name) -- 宿主回调异常原样传播（不捕获不吞掉）
    else
        value = getter[name]
    end
    if value == nil then
        fail("EXPRT_VAR_UNKNOWN",
            "未知变量：" .. name .. "（env 未提供）", location_of(st, node.pos))
    end
    local t = type(value)
    if t == "number" then
        if not is_finite_number(value) then
            fail("EXPRT_VALUE_INVALID",
                "变量 " .. name .. " 注入值须为有限数，实际为 " .. nonfinite_name(value),
                location_of(st, node.pos))
        end
        return value
    elseif t == "boolean" or t == "string" then
        return value
    end
    fail("EXPRT_VALUE_INVALID",
        "变量 " .. name .. " 注入值须为 string|number|boolean，实际为 " .. t,
        location_of(st, node.pos))
end

local eval_node -- 前向声明（谓词实参与二元操作数递归引用）

-- 谓词调用（§6）：未知名 → EXPRT_PRED_UNKNOWN；注册值非函数 → EXPRT_VALUE_INVALID；
-- arity 表提供该名且个数不符 → EXPRT_ARITY（先于实参求值，对齐 C# 编译期 ValidateInvocation
-- 先于运行时）；实参按序求值并逐一有限校验后以序列表传入；返回非 boolean →
-- EXPRT_TYPE_MISMATCH（恒布尔，StoryRunner.cs:222）。
local function call_predicate(node, depth, st)
    local name = node.name
    local entry = st.predicates[name]
    if entry == nil then
        fail("EXPRT_PRED_UNKNOWN",
            "未知谓词：" .. name, location_of(st, node.pos))
    end
    if type(entry) ~= "function" then
        fail("EXPRT_VALUE_INVALID",
            "谓词 " .. name .. " 注册值须为函数，实际为 " .. type(entry),
            location_of(st, node.pos))
    end
    if st.arity ~= nil then
        local want = st.arity[name]
        if want ~= nil then
            if type(want) ~= "number" or math.floor(want) ~= want or want < 0 then
                fail("EXPRT_VALUE_INVALID",
                    "env.arity[" .. name .. "] 须为非负整数，实际为 " .. tostring(want),
                    location_of(st, node.pos))
            end
            local got = #node.args
            if got ~= want then
                fail("EXPRT_ARITY",
                    "谓词 " .. name .. " 参数个数不符：预期 " .. want .. "，实际 " .. got,
                    location_of(st, node.pos))
            end
        end
    end
    local args = {}
    for i = 1, #node.args do
        local value = eval_node(node.args[i], depth + 1, st)
        if type(value) == "number" and not is_finite_number(value) then
            fail("EXPRT_VALUE_INVALID",
                "谓词 " .. name .. " 实参须为有限数，实际为 " .. nonfinite_name(value),
                location_of(st, node.args[i].pos))
        end
        args[i] = value
    end
    local result = entry(args) -- 宿主回调异常原样传播
    if type(result) ~= "boolean" then
        fail("EXPRT_TYPE_MISMATCH",
            "谓词 " .. name .. " 返回须为 boolean，实际为 " .. type(result),
            location_of(st, node.pos))
    end
    return result
end

-- 二元求值（§6 逐条对证 StoryRunner.cs:236-268）：and/or 先校验左操作数 boolean 再短路
-- （右节点零访问、右谓词零调用）；==/!= 同型比较、跨型抛；序比较仅 number。
local function eval_binary(node, depth, st)
    local op = node.op
    local left = eval_node(node.left, depth + 1, st)
    if op == "and" or op == "or" then
        if type(left) ~= "boolean" then
            fail("EXPRT_TYPE_MISMATCH",
                op .. " 左操作数须为 boolean，实际为 " .. type(left),
                location_of(st, node.pos))
        end
        if op == "and" and left == false then
            return false -- 短路：右子树零访问
        end
        if op == "or" and left == true then
            return true -- 短路：右子树零访问
        end
        local right = eval_node(node.right, depth + 1, st)
        if type(right) ~= "boolean" then
            fail("EXPRT_TYPE_MISMATCH",
                op .. " 右操作数须为 boolean，实际为 " .. type(right),
                location_of(st, node.pos))
        end
        return right
    end
    local right = eval_node(node.right, depth + 1, st)
    if op == "==" or op == "!=" then
        local lt = type(left)
        local rt = type(right)
        if lt ~= rt then
            fail("EXPRT_TYPE_MISMATCH",
                op .. " 操作数须同型，实际左为 " .. lt .. "、右为 " .. rt,
                location_of(st, node.pos))
        end
        local equal = left == right -- 同型且 NaN 已于来源拒收：与 C# Equal 一致（序数字符串）
        if op == "==" then return equal end
        return not equal
    end
    local lt = type(left)
    local rt = type(right)
    if lt ~= "number" or rt ~= "number" then
        fail("EXPRT_TYPE_MISMATCH",
            op .. " 操作数须为 number，实际左为 " .. lt .. "、右为 " .. rt,
            location_of(st, node.pos))
    end
    if op == ">" then return left > right end
    if op == ">=" then return left >= right end
    if op == "<" then return left < right end
    if op == "<=" then return left <= right end
    -- 预扫保证 op ∈ 全集；防御分支
    fail("EXPRT_VALUE_INVALID",
        "未知二元运算符：" .. tostring(op), location_of(st, node.pos))
end

-- 节点求值：入口即计步（步数=求值期访问节点次数），随后深度兜底校验（解析与求值同计）。
function eval_node(node, depth, st)
    st.steps = st.steps + 1
    if st.steps > st.max_steps then
        fail("EXPRT_LIMIT_EXCEEDED",
            string.format("求值步数超限：预期 ≤%d，实际 %d", st.max_steps, st.steps),
            location_of(st, node.pos))
    end
    if depth > st.max_depth then
        fail("EXPRT_LIMIT_EXCEEDED",
            string.format("AST 深度超限：预期 ≤%d，实际 %d", st.max_depth, depth),
            location_of(st, node.pos))
    end
    local kind = node.kind
    if kind == "literal" then
        local value = node.value
        if type(value) == "number" and not is_finite_number(value) then
            fail("EXPRT_VALUE_INVALID",
                "数字字面量须为有限数，实际为 " .. nonfinite_name(value),
                location_of(st, node.pos))
        end
        return value
    elseif kind == "var" then
        return fetch_variable(node, st)
    elseif kind == "call" then
        return call_predicate(node, depth, st)
    elseif kind == "unary" then
        local operand = eval_node(node.operand, depth + 1, st)
        if type(operand) ~= "boolean" then
            fail("EXPRT_TYPE_MISMATCH",
                "not 操作数须为 boolean，实际为 " .. type(operand),
                location_of(st, node.pos))
        end
        return not operand
    elseif kind == "binary" then
        return eval_binary(node, depth, st)
    end
    fail("EXPRT_VALUE_INVALID",
        "未知节点 kind，须为 literal/var/call/unary/binary，实际为 " .. tostring(kind),
        location_of(st, node.pos))
end

-- evaluate(ast, env, options) → boolean（§5 冻结签名）。
-- 顺序：options/env 形态校验 → 求值前静态预扫（DAG 安全、独立预算）→ 递归求值
-- （按实际访问计步，预扫不计入、宿主回调结果不缓存）→ 顶层 boolean 校验。
function M.evaluate(ast, env, options)
    local opts = parse_options(options)
    local envd = parse_env(env, opts.source)
    local st = {
        source = opts.source,
        max_depth = opts.max_depth,
        max_steps = opts.max_steps,
        max_scan_steps = opts.max_scan_steps,
        variables = envd.variables,
        predicates = envd.predicates,
        arity = envd.arity,
        steps = 0,
        scan_steps = 0,
    }
    scan_ast(ast, st) -- 求值前：形状 / 有限字面量 / 环 / 精确最大路径深度 / 独立预算
    local result = eval_node(ast, 1, st)
    if type(result) ~= "boolean" then
        fail("EXPRT_TYPE_MISMATCH",
            "顶层结果须为 boolean，实际为 " .. type(result),
            location_of(st, ast.pos))
    end
    return result
end

return M
