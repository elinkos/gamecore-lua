-- tests/test_expression_integration.lua -- 表达式库最终集成端到端批（合同 .zcode/expression-contract.md）。
-- 定位：不重复 tests/test_expr_integration.lua 已覆盖面（facade 三签名/求值语义/词法语法
--   精选/§8 三文件静态守卫/限制触发/NaN-Inf 拒绝）；本文件补齐 ask 验收清单的剩余项：
--   1) 两个注入上下文（RPG 解谜变量条件、经营余额条件）——纯 kernel.common.expr facade 注入，
--      env 由纯表/纯函数构造，不 require 任何资源/legacy 模块硬绑定（用例组「上下文一/二」）；
--   2) 会话上下文隔离（同一 AST 跨会话求值互不影响；求值不写会话 env——「隔离」组）；
--   3) AST 重复求值无污染（深快照含 pos 前后一致，覆盖成功/失败/异常路径——「无污染」组）；
--   4) 恶意 AST 防御经 facade（自引用环深度有界终止、根非表、args 非节点、未知 kind、
--      恶意 pos 仍产出合法 location——字段形态归 B 专测，此处补环与非表面输入）；
--   5) 外部回调副作用边界明确（谓词副作用属宿主、库无写通道无回滚：失败求值中已执行
--      的谓词副作用保留不撤销——「副作用」组；§5「谓词副作用属宿主，库不提供写通道」）。
-- 断言纪律（§7）：错误用例同时核对 code 与 location.source/line/col/offset；本文件自身
--   不用 load/loadstring/dofile 执行表达式样例（§8 末行）；require 白名单自扫见「绑定」组。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local expr = require("kernel.common.expr")

H.current_file = "tests/test_expression_integration.lua"

------------------------------------------------------------------
-- 断言与工具辅助（错误断言同 test_expr_integration.lua 纪律：code + location 全字段）
------------------------------------------------------------------

local function expect_expr_error(expected_code, fn, ...)
    local err = H.expect_error_code(expected_code, fn, ...)
    H.truthy(type(err.message) == "string" and #err.message > 0,
        "错误缺少 message（§7）: " .. expected_code)
    H.truthy(type(err.location) == "table", "错误缺少 location 表（§7）: " .. expected_code)
    H.truthy(type(err.location.source) == "string" and #err.location.source > 0,
        "location.source 缺失或非字符串")
    H.truthy(type(err.location.line) == "number" and err.location.line >= 1,
        "location.line 非法（须 ≥1）")
    H.truthy(type(err.location.col) == "number" and err.location.col >= 1,
        "location.col 非法（须 ≥1）")
    H.truthy(type(err.location.offset) == "number" and err.location.offset >= 0,
        "location.offset 非法（须 ≥0）")
    return err
end

-- 深比较与深拷贝（AST/会话快照用；被比较结构无环、仅表/标量）。
local function deep_eq(a, b)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    local seen = {}
    for k in pairs(a) do
        seen[k] = true
    end
    for k in pairs(b) do
        if not seen[k] then
            return false
        end
    end
    for k in pairs(a) do
        if not deep_eq(a[k], b[k]) then
            return false
        end
    end
    return true
end

local function deep_copy(v)
    if type(v) ~= "table" then
        return v
    end
    local out = {}
    for k, val in pairs(v) do
        out[k] = deep_copy(val)
    end
    return out
end

-- 会话表快照（键 → 值深拷贝映射；隔离断言用）。
local function snapshot(t)
    local out = {}
    for k, v in pairs(t) do
        out[k] = deep_copy(v)
    end
    return out
end

local function count_keys(t)
    local n = 0
    for _ in pairs(t) do
        n = n + 1
    end
    return n
end

-- 单遍扫描 require：跳过注释；字符串字面量整体消费（串内提及不误报）；require 词边界
-- 精确匹配（标识符词素不触发）；仅提取紧跟字符串字面量的模块名，动态/拼接参数判越权。
-- 返回 mods（模块名数组）, bad（越权原因或 nil）。与 test_expr_integration.lua 守卫同准则
-- （该文件守卫已冻结三文件面；本文件自扫用同准则以支持独立运行）。
local function scan_requires(src)
    local mods, bad = {}, nil
    local i, n = 1, #src
    while i <= n do
        local two = src:sub(i, i + 1)
        local c = src:sub(i, i)
        if two == "--" then
            local eq = src:match("^%-%-%[(=*)%[", i)
            if eq then
                local close = "]" .. eq .. "]"
                local ce = src:find(close, i + 2 + #eq, true)
                i = (ce and ce + #close) or (n + 1)
            else
                local nl = src:find("\n", i, true)
                i = (nl and nl) or (n + 1)
            end
        elseif c == '"' or c == "'" then
            local j = i + 1
            while j <= n do
                local ch = src:sub(j, j)
                if ch == "\\" then
                    j = j + 2
                elseif ch == c then
                    j = j + 1
                    break
                else
                    j = j + 1
                end
            end
            i = j
        elseif src:sub(i, i + 6) == "require"
            and not (i > 1 and src:sub(i - 1, i - 1):match("[%w_]"))
            and not (src:sub(i + 7, i + 7) or ""):match("[%w_]") then
            local k = i + 7
            while k <= n and src:sub(k, k):match("^%s$") do
                k = k + 1
            end
            local paren = false
            if src:sub(k, k) == "(" then -- 兼容 require("mod") 括号形态（init.lua 实况）
                paren = true
                k = k + 1
                while k <= n and src:sub(k, k):match("^%s$") do
                    k = k + 1
                end
            end
            local q = src:sub(k, k)
            if q ~= '"' and q ~= "'" then
                bad = "require 参数非字符串字面量（动态/拼接注入判越权）"
                i = i + 7
            else
                local name = {}
                local j = k + 1
                local closed = false
                while j <= n do
                    local ch = src:sub(j, j)
                    if ch == "\\" then
                        name[#name + 1] = src:sub(j + 1, j + 1)
                        j = j + 2
                    elseif ch == q then
                        closed = true
                        j = j + 1
                        break
                    else
                        name[#name + 1] = ch
                        j = j + 1
                    end
                end
                if not closed then
                    bad = "require 参数字符串未闭合"
                    break
                end
                if paren then -- 括号形态须闭合为单字符串实参（拼接/表达式判越权）
                    local k2 = j
                    while k2 <= n and src:sub(k2, k2):match("^%s$") do
                        k2 = k2 + 1
                    end
                    if src:sub(k2, k2) ~= ")" then
                        bad = "require 参数非单一字符串字面量（拼接/表达式注入）"
                        break
                    end
                    j = k2 + 1
                end
                mods[#mods + 1] = table.concat(name)
                i = j
            end
        else
            i = i + 1
        end
    end
    return mods, bad
end

-- 去注释与字符串字面量内容（禁用名自扫防自指误报：样例名本身是字符串/注释）。
local function strip_code(src)
    local out = {}
    local i, n = 1, #src
    while i <= n do
        local two = src:sub(i, i + 1)
        local c = src:sub(i, i)
        if two == "--" then
            local eq = src:match("^%-%-%[(=*)%[", i)
            if eq then
                local close = "]" .. eq .. "]"
                local ce = src:find(close, i + 2 + #eq, true)
                i = (ce and ce + #close) or (n + 1)
            else
                local nl = src:find("\n", i, true)
                i = (nl and nl) or (n + 1)
            end
        elseif c == '"' or c == "'" then
            local j = i + 1
            while j <= n do
                local ch = src:sub(j, j)
                if ch == "\\" then
                    j = j + 2
                elseif ch == c then
                    j = j + 1
                    break
                else
                    j = j + 1
                end
            end
            i = j
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

local function read_repo_file(rel)
    local file = io.open(ROOT .. "/" .. rel, "r")
    H.truthy(file ~= nil, "应能读取文件（缺失或路径错误）: " .. rel)
    local text = file:read("*a")
    file:close()
    return text
end

------------------------------------------------------------------
-- 上下文一：RPG 解谜变量条件（纯注入；env 由会话表构造，无资源模块）
------------------------------------------------------------------

-- 解谜会话状态：门开与否、钥匙/火把、尝试次数、门代码串。
-- 变量走函数形态（getter 按名查会话表，nil=未知）；谓词读会话表纯函数。
local function puzzle_session(state)
    return {
        variables = function(name)
            return state[name] -- nil 即未知变量（§6）
        end,
        predicates = {
            door_open = function()
                return state.door_open == true
            end,
        },
    }
end

H.test("上下文一（RPG解谜）：变量函数形态 + 谓词读会话，门条件两路判定", function()
    local ast = expr.parse("door_open or has_key and torch_lit or tries > 2")
    -- 优先级：(door_open or (has_key and torch_lit)) or (tries > 2)；比较仅 number。
    H.truthy(expr.evaluate(ast, puzzle_session(
        { door_open = true, has_key = false, torch_lit = false, tries = 0 })) == true,
        "门已开 → 真（or 左真短路）")
    H.truthy(expr.evaluate(ast, puzzle_session(
        { door_open = false, has_key = true, torch_lit = true, tries = 0 })) == true,
        "钥匙且火把 → 真")
    H.falsy(expr.evaluate(ast, puzzle_session(
        { door_open = false, has_key = true, torch_lit = false, tries = 1 })),
        "有钥匙无火把且尝试不足 → 假")
    H.truthy(expr.evaluate(ast, puzzle_session(
        { door_open = false, has_key = false, torch_lit = false, tries = 3 })) == true,
        "尝试耗尽 → 真")
    -- 代码串比较（string 同型 ==）。
    local code_ast = expr.parse("code == '7391'")
    H.truthy(expr.evaluate(code_ast, puzzle_session({ code = "7391" })) == true, "代码串相等")
    H.falsy(expr.evaluate(code_ast, puzzle_session({ code = "0000" })), "代码串不等")
end)

H.test("上下文一（RPG解谜）：短路使右侧解谜谓词零调用（宿主状态零变更）", function()
    local calls = 0
    local state = {}
    local e = {
        variables = { has_key = false },
        predicates = {
            hint = function()
                calls = calls + 1
                state.hints_used = (state.hints_used or 0) + 1
                return true
            end,
        },
    }
    -- and 左假短路：右侧 hint() 不调用，宿主状态零变更。
    H.falsy(expr.eval("has_key and hint()", e), "and 左假短路为假")
    H.eq(0, calls, "短路下解谜谓词零调用")
    H.eq(nil, state.hints_used, "短路下宿主状态零变更")
    -- or 左真短路：右侧同样零调用。
    local calls2 = 0
    H.truthy(expr.eval("door_open_check() or hint()", {
        variables = { has_key = false },
        predicates = {
            door_open_check = function()
                return true
            end,
            hint = function()
                calls2 = calls2 + 1
                return true
            end,
        },
    }) == true, "or 左真短路为真")
    H.eq(0, calls2, "or 短路下右侧谓词零调用")
end)

------------------------------------------------------------------
-- 上下文二：经营余额条件（纯注入；算术在宿主谓词侧——表达式无算术，§9.6）
------------------------------------------------------------------

-- 经营会话状态：余额、冻结标志、交易日志。withdraw 谓词带宿主副作用（扣款+记账）。
local function biz_session(balance, frozen)
    local state = { balance = balance, frozen = frozen == true, ledger = {} }
    local env = {
        variables = {
            balance = state.balance,
            frozen = state.frozen,
        },
        predicates = {
            -- 宿主侧做算术（余额 ≥ 阈值），表达式层只出现比较与布尔（无算术，§9.6）。
            can_afford = function(args)
                return state.balance >= args[1]
            end,
            -- 带副作用谓词：扣款并记账（副作用属宿主，§5；库无写通道）。
            withdraw = function(args)
                state.balance = state.balance - args[1]
                state.ledger[#state.ledger + 1] = args[1]
                return true
            end,
        },
    }
    return state, env
end

H.test("上下文二（经营余额）：can_afford 谓词 + 余额序比较 + 实参按序传入", function()
    local state, env = biz_session(1000.5, false)
    H.truthy(expr.eval("can_afford(300) and not frozen", env) == true, "余额充足且未冻结")
    H.falsy(expr.eval("can_afford(2000) or balance > 5000", env), "两路均不满足 → 假")
    H.truthy(expr.eval("balance >= 1000", env) == true, "序比较下界为真")
    H.falsy(expr.eval("balance < 1000.5", env), "序比较恰界为假")
    -- 谓词实参按序传入（宿主可读：串/数值/布尔）。
    local seen
    local env2 = {
        variables = env.variables,
        predicates = {
            audit = function(args)
                seen = args
                return true
            end,
        },
    }
    H.truthy(expr.eval("audit('balance-check', balance, frozen)", env2) == true, "审计谓词调用")
    H.eq("balance-check", seen[1], "实参一：字符串")
    H.eq(1000.5, seen[2], "实参二：余额数值按序传入")
    H.truthy(seen[3] == false, "实参三：布尔按序传入")
    H.eq(1000.5, state.balance, "只读谓词不改余额")
end)

H.test("上下文二（经营余额）：false and withdraw(999) → 短路下扣款零发生", function()
    local state, env = biz_session(500, false)
    H.falsy(expr.eval("frozen and withdraw(999)", env), "and 左假短路为假")
    H.eq(500, state.balance, "短路下余额不变")
    H.eq(0, #state.ledger, "短路下账本零记录")
end)

H.test("副作用边界：失败求值中已执行谓词的副作用保留（库无回滚通道，宿主自理）", function()
    -- §5「谓词副作用属宿主，库不提供写通道」：求值中途失败（右侧未知变量）时，
    -- 已执行谓词的宿主副作用不会被库撤销——回滚/补偿是宿主事务职责（如 resources 批
    -- 独立机制），不属本库。本用例锁定该边界，防止误以为库提供回滚。
    local state, env = biz_session(500, false)
    expect_expr_error("EXPRT_VAR_UNKNOWN", expr.eval, "withdraw(200) and audited == true", env)
    H.eq(300, state.balance, "已执行谓词的扣款保留（库无回滚通道）")
    H.eq(1, #state.ledger, "已执行谓词的记账保留")
    -- 对照：非短路全执行路径下副作用按序完整发生。
    local state2, env2 = biz_session(500, false)
    H.truthy(expr.eval("withdraw(100) and withdraw(50)", env2) == true, "全真路径两谓词执行")
    H.eq(350, state2.balance, "两次扣款按序生效")
    H.eq(2, #state2.ledger, "两笔记账按序")
end)

------------------------------------------------------------------
-- 会话上下文隔离（同一 AST 跨会话互不影响；求值不写会话 env）
------------------------------------------------------------------

H.test("隔离：同一 AST 两会话独立求值互不影响（交错求值结果稳定）", function()
    local ast = expr.parse("door_open or has_key and torch_lit or tries > 2")
    local sA = { door_open = false, has_key = true, torch_lit = true, tries = 0 }
    local sB = { door_open = false, has_key = false, torch_lit = false, tries = 0 }
    local eA, eB = puzzle_session(sA), puzzle_session(sB)
    -- 交错求值：A 真、B 假；B 宿主状态演化后 A 结果不受影响。
    H.truthy(expr.evaluate(ast, eA) == true, "会话 A 首判为真")
    H.falsy(expr.evaluate(ast, eB), "会话 B 首判为假")
    sB.tries = 3 -- 宿主演化 B 会话
    H.truthy(expr.evaluate(ast, eB) == true, "B 演化后按新状态判真")
    sB.tries = 0
    H.falsy(expr.evaluate(ast, eB), "B 回退后判假")
    H.truthy(expr.evaluate(ast, eA) == true, "B 多轮演化不影响 A（隔离）")
    -- 同名变量不同值的两会话（表形态）同样隔离。
    local ast2 = expr.parse("gold == 10")
    local t1 = expr.evaluate(ast2, { variables = { gold = 10 } })
    local t2 = expr.evaluate(ast2, { variables = { gold = 99 } })
    local t3 = expr.evaluate(ast2, { variables = { gold = 10 } })
    H.truthy(t1 == true and t2 == false and t3 == true, "表形态两会话交错结果各自稳定")
end)

H.test("隔离：求值不写会话 env（快照前后一致；getter 仅收到表达式变量名）", function()
    -- 表形态：会话表与 env.variables 快照（键集与值深拷贝）求值前后一致。
    local state, env = biz_session(1000, false)
    local before = snapshot(state)
    local before_env = snapshot(env.variables)
    H.truthy(expr.eval("can_afford(100) and not frozen and balance > 0", env) == true, "组合求值")
    H.truthy(deep_eq(before, state), "会话表零变更（只读谓词不写宿主状态）")
    H.truthy(deep_eq(before_env, env.variables), "env.variables 零变更（§5 不写 env/state）")
    -- 函数形态：getter 收到的名字恰为表达式中出现的变量名（库不越面查询）。
    local queried = {}
    local e = {
        variables = function(name)
            queried[name] = true
            if name == "gold" then
                return 5
            end
            return nil
        end,
    }
    H.truthy(expr.eval("gold > 1", e) == true, "函数形态求值")
    H.eq(1, count_keys(queried), "getter 恰收到一个查询名")
    H.truthy(queried.gold == true, "查询名恰为表达式变量 gold")
end)

------------------------------------------------------------------
-- AST 重复求值无污染（深快照含 pos；成功/失败/异常路径）
------------------------------------------------------------------

H.test("无污染：AST 经成功/失败/异常路径多次求值后深快照逐字段一致；同 env 结果稳定", function()
    local ast = expr.parse("door_open or has_key and torch_lit or tries > 2")
    local before = deep_copy(ast)
    -- 成功路径（两会话、两结果）。
    expr.evaluate(ast, puzzle_session({ door_open = true }))
    expr.evaluate(ast, puzzle_session({ door_open = false, has_key = false, tries = 3 }))
    -- 失败路径一：缺变量（VAR_UNKNOWN）。
    expect_expr_error("EXPRT_VAR_UNKNOWN", expr.evaluate, ast, puzzle_session({}))
    -- 失败路径二：类型错（or 左操作数 number → TYPE_MISMATCH，短路前先查左型）。
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.evaluate, ast,
        puzzle_session({ door_open = 1, has_key = true, torch_lit = true }))
    -- 异常路径：宿主 getter 抛错原样传播（异常保留归 B 专测；此处证 AST 不受损）。
    -- 断言法同 B 专测（test_expr_evaluator.lua:473-485）：error() 默认级会前置位置信息，
    -- 故核对「原样字符串 + 内容保留」，不做全等。
    local boom = {
        variables = function()
            error("宿主回调异常")
        end,
    }
    local ok, err = pcall(expr.evaluate, ast, boom)
    H.falsy(ok, "宿主异常应传播")
    H.eq("string", type(err), "异常原样（字符串，非错误表包装）")
    H.truthy(string.find(tostring(err), "宿主回调异常", 1, true) ~= nil,
        "异常内容保留: " .. tostring(err))
    -- 失败/异常后 AST 必须与首次深快照逐字段一致（含 pos；§4 冻结形状零变更）。
    H.truthy(deep_eq(before, ast), "AST 深快照在成功/失败/异常路径后一致")
    -- 同 env 重复求值结果稳定（无内部状态/缓存污染）。
    local env_fixed = puzzle_session({ door_open = false, has_key = true, torch_lit = true })
    H.truthy(expr.evaluate(ast, env_fixed) == true, "重复求值一")
    H.truthy(expr.evaluate(ast, env_fixed) == true, "重复求值二")
    -- 重解析同一文本与首解析深一致（解析器无状态，交叉验证无污染面）。
    H.truthy(deep_eq(before, expr.parse("door_open or has_key and torch_lit or tries > 2")),
        "重解析深一致")
end)

------------------------------------------------------------------
-- 恶意 AST 防御（经 facade；字段形态归 B 专测，此处补环与非表面输入）
------------------------------------------------------------------

local function node(kind, fields)
    local n = { kind = kind }
    for k, v in pairs(fields or {}) do
        n[k] = v
    end
    return n
end

H.test("恶意AST：自引用环 → EXPRT_LIMIT_EXCEEDED（深度有界终止，非挂起）", function()
    local cyc = node("unary", { op = "not", pos = { line = 1, col = 1, offset = 0 } })
    cyc.operand = cyc -- 自引用环
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", expr.evaluate, cyc, {})
    -- 二元环（left 自引用）同样深度有界终止。
    local cyc2 = node("binary", { op = "and", pos = { line = 1, col = 1, offset = 0 } })
    cyc2.left = cyc2
    cyc2.right = node("literal", { value = true, pos = { line = 1, col = 1, offset = 0 } })
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", expr.evaluate, cyc2, {})
    -- 覆写小深度上限时环同样有界终止（预扫深度单调递增，必达上限）。
    local cyc3 = node("unary", { op = "not", pos = { line = 1, col = 1, offset = 0 } })
    cyc3.operand = cyc3
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", expr.evaluate, cyc3, {}, { max_depth = 4 })
end)

H.test("恶意AST：根非表/args 元素非节点/未知 kind/未知 op → EXPRT_VALUE_INVALID", function()
    expect_expr_error("EXPRT_VALUE_INVALID", expr.evaluate, "gold == 1", {})
    expect_expr_error("EXPRT_VALUE_INVALID", expr.evaluate, 42, {})
    expect_expr_error("EXPRT_VALUE_INVALID", expr.evaluate, nil, {})
    local bad_args = node("call",
        { name = "f", args = { 42 }, pos = { line = 1, col = 1, offset = 0 } })
    expect_expr_error("EXPRT_VALUE_INVALID", expr.evaluate, bad_args, {})
    local bad_kind = node("boom", { pos = { line = 1, col = 1, offset = 0 } })
    expect_expr_error("EXPRT_VALUE_INVALID", expr.evaluate, bad_kind, {})
    local bad_op = node("binary", {
        op = "+",
        left = node("literal", { value = 1 }),
        right = node("literal", { value = 2 }),
        pos = { line = 1, col = 1, offset = 0 },
    })
    expect_expr_error("EXPRT_VALUE_INVALID", expr.evaluate, bad_op, {})
end)

H.test("恶意AST：节点 pos 非法（非表/缺字段）仍产出合法 location（pos 缺省宽容）", function()
    local bad_pos = node("var", { name = "gold", pos = "not-a-table" })
    local err = expect_expr_error("EXPRT_VAR_UNKNOWN", expr.evaluate, bad_pos,
        { variables = {} }, { source = "恶意源" })
    H.eq("恶意源", err.location.source, "source 取 options.source")
    H.truthy(err.location.line >= 1 and err.location.col >= 1 and err.location.offset >= 0,
        "pos 非法时 location 仍为合法 {line≥1,col≥1,offset≥0}（宽容缺省）")
    local nil_pos = node("literal", { value = true }) -- 无 pos
    H.truthy(expr.evaluate(nil_pos, {}) == true, "缺 pos 的 AST 求值不受阻（宽容缺省）")
end)

------------------------------------------------------------------
-- 纯注入绑定（不 require 资源模块硬绑定；§8 本文件自守）
------------------------------------------------------------------

H.test("绑定：本文件 require 白名单自扫（仅 helpers 与 facade，无资源/legacy 模块）", function()
    local src = read_repo_file("tests/test_expression_integration.lua")
    local mods, bad = scan_requires(src)
    H.falsy(bad, "本文件不得出现动态/拼接 require（§8）")
    H.eq(2, #mods, "本文件恰两处 require（helpers + facade）")
    H.eq("tests.helpers", mods[1], "其一为测试辅助")
    H.eq("kernel.common.expr", mods[2], "其二为表达式 facade（纯库入口）")
    local allowed = {
        ["tests.helpers"] = true,
        ["kernel.common.expr"] = true,
        ["kernel.common.expr.parser"] = true,
        ["kernel.common.expr.evaluator"] = true,
    }
    for _, mod in ipairs(mods) do
        H.truthy(allowed[mod] ~= nil, "越权依赖: " .. mod)
    end
    -- 去注释/字符串后真实代码不含资源/legacy 模块名（防硬绑定回归；禁用名样例本身
    -- 是字符串字面量，strip_code 去除后不得自指误报）。
    local code = strip_code(src)
    for _, banned in ipairs({ "kernel.resources", "kernel.multi", "content_loader",
        "story_predicates", "kernel.init" }) do
        H.truthy(code:find(banned, 1, true) == nil,
            "本文件真实代码不应引用资源/legacy 模块名: " .. banned)
    end
end)

H.test("绑定：kernel/expr 三文件 require 复扫仅白名单（kernel.util + 兄弟模块，§8 同准则）", function()
    local allowed = {
        ["kernel.util"] = true,
        ["kernel.common.expr.parser"] = true,
        ["kernel.common.expr.evaluator"] = true,
    }
    for _, rel in ipairs({ "kernel/common/expr/parser.lua", "kernel/common/expr/evaluator.lua", "kernel/common/expr/init.lua" }) do
        local src = read_repo_file(rel)
        local mods, bad = scan_requires(src)
        H.falsy(bad, rel .. " 不得出现动态/拼接 require（§8 判越权）")
        for _, mod in ipairs(mods) do
            H.truthy(allowed[mod] ~= nil, rel .. " 越权 require: " .. mod)
        end
    end
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-EXPR-CONTEXTS PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
