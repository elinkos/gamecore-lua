-- tests/test_expr_integration.lua -- 表达式库集成端到端批（合同 .zcode/expression-contract.md）。
-- 覆盖映射（合同 §10.3 + 集成批 ask）：
--   facade 三签名端到端（parse/evaluate/eval §5 冻结签名；两步 API 与 AST 复用）……用例①-⑦
--   求值语义（严格三型/== != 序比较/短路/优先级/比较不结合，§6）……用例⑧-⑰
--   env 注入形态（variables 表|函数、predicates、arity；宿主回调不可信类型值，§5/§6）…用例⑱-㉖
--   词法/语法错误经 facade 精选复验（§3；完整词法覆盖归 tests/test_expr_parser.lua）…用例㉗-㊳
--   §8 静态守卫：读 parser/evaluator/init 三文件源码断言无 loadstring/load(/dofile、
--       require 仅限白名单（kernel.util + 两兄弟模块）+ 守卫自检……守卫组（未编号）
--   限制触发（源长/深度/节点/步数，默认值与覆写，§5）……限制组 8 例
--   NaN/Inf 注入拒绝（字面量/变量值/谓词实参，§6）……NaN 组 5 例
-- 约定：只依赖合同冻结接口（§4 AST 形状、§5 签名、§6 语义、§7 错误模型），不依赖 A/B
--   实现内部细节；错误断言统一核对 code 与 location 字段（§7 末行要求）；合同未冻结
--   的行为（如非法 opts 覆写的错误码）不测不猜；本文件自身不用 load/loadstring/dofile
--   执行表达式样例（§8 末行），不重置 H.results 公共统计；不 require 其他测试文件；
--   package.path 前置与 run_tests.lua:12 同法，独立可运行自验。
-- 接线说明：本文件接入 tests/run_tests.lua 由外层最终串行集成者统一追加（集成批 ask 的
--   接线职责按主控指示移交，本批不改 run_tests.lua）；在 A/B 交付（kernel/common/expr/parser.lua、
--   kernel/common/expr/evaluator.lua）落盘前，本文件加载会因缺模块失败——属预期，联调归最终集成者。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local expr = require("kernel.common.expr")

H.current_file = "tests/test_expr_integration.lua"

local inf = math.huge
local nan = 0 / 0

------------------------------------------------------------------
-- 断言辅助
------------------------------------------------------------------

-- 统一错误断言：核对 code（§7 码集）+ message + location 字段存在（§7 末行强制）。
-- 注意：本函数透传 ... 给 fn，不得夹带额外消息参数（fn 签名按 §5 冻结）。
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

local function count_keys(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

------------------------------------------------------------------
-- ①-⑦ facade 三签名与 AST 形状（§4/§5）
------------------------------------------------------------------

H.test("①eval 布尔字面量端到端且返回严格 boolean", function()
    local v1 = expr.eval("true", {})
    local v2 = expr.eval("false", {})
    H.truthy(v1 == true and v2 == false, "true/false 求值不符")
    H.eq("boolean", type(v1), "顶层结果须严格 boolean（§5）")
end)

H.test("②parse literal 节点形状与 pos（§4）", function()
    local ast = expr.parse("true")
    H.eq("literal", ast.kind)
    H.eq(true, ast.value)
    H.truthy(type(ast.pos) == "table", "缺少 pos")
    H.truthy(ast.pos.line >= 1 and ast.pos.col >= 1, "pos.line/col 须 ≥1")
    H.truthy(type(ast.pos.offset) == "number" and ast.pos.offset >= 0, "pos.offset 须 ≥0")
end)

H.test("③parse var/call/unary/binary 节点形状（§4）", function()
    local v = expr.parse("gold")
    H.eq("var", v.kind)
    H.eq("gold", v.name)

    local c = expr.parse("check(1, 'a', true)")
    H.eq("call", c.kind)
    H.eq("check", c.name)
    H.truthy(type(c.args) == "table", "call 缺 args")
    H.eq(3, #c.args, "call 参数个数")
    H.eq(1, c.args[1].value)
    H.eq("a", c.args[2].value)
    H.truthy(c.args[3].value == true)

    local u = expr.parse("not true")
    H.eq("unary", u.kind)
    H.eq("not", u.op)
    H.eq("literal", u.operand.kind)

    local b = expr.parse("gold >= 10")
    H.eq("binary", b.kind)
    H.eq(">=", b.op)
    H.eq("var", b.left.kind)
    H.eq("gold", b.left.name)
    H.eq("literal", b.right.kind)
    H.eq(10, b.right.value)
end)

H.test("④比较不结合：1 < 2 < 3 → EXPRT_SYNTAX_INVALID（§3）", function()
    expect_expr_error("EXPRT_SYNTAX_INVALID", expr.parse, "1 < 2 < 3")
end)

H.test("⑤两步 API：parse 后 evaluate，同 AST 复用结果稳定（无状态）", function()
    local ast = expr.parse("gold == 10")
    H.truthy(expr.evaluate(ast, { variables = { gold = 10 } }) == true, "首次求值")
    H.truthy(expr.evaluate(ast, { variables = { gold = 10 } }) == true, "复用求值一致")
    H.falsy(expr.evaluate(ast, { variables = { gold = 11 } }), "不同 env 结果不同")
end)

H.test("⑥evaluate 顶层非布尔 → EXPRT_TYPE_MISMATCH（§5）", function()
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.evaluate, expr.parse("5"), {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.evaluate, expr.parse("'x'"), {})
end)

H.test("⑦eval options.source 写入错误 location.source（§5/§7）", function()
    local err = expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "1 == 'x'", {},
        { source = "整合测试源" })
    H.eq("整合测试源", err.location.source, "options.source 应透传为 location.source")
    local err2 = expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "1 == 'x'", {})
    H.truthy(#err2.location.source > 0, "缺省 source 应为源文本或 'expr'（§7）")
end)

------------------------------------------------------------------
-- ⑧-⑰ 求值语义（§6 逐条）
------------------------------------------------------------------

H.test("⑧string 同型 == 与 !=（两式引号与转义）", function()
    H.truthy(expr.eval("'a' == \"a\"", {}) == true, "单引号与双引号同值")
    H.truthy(expr.eval("'a' != 'b'", {}) == true, "不同字符串不等")
    H.truthy(expr.eval("'a\\n\\t' == \"a\\n\\t\"", {}) == true, "转义处理后同值")
    H.falsy(expr.eval("'a' == 'b'", {}), "不同字符串相等应为 false")
end)

H.test("⑨number 序比较与相等（负号属字面量、小数、科学计数）", function()
    H.truthy(expr.eval("gold > 5", { variables = { gold = 10 } }) == true, ">")
    H.truthy(expr.eval("gold >= 10", { variables = { gold = 10 } }) == true, ">= 恰界")
    H.falsy(expr.eval("gold < 10", { variables = { gold = 10 } }), "< 恰界为假")
    H.falsy(expr.eval("gold <= 9", { variables = { gold = 10 } }), "<=")
    H.truthy(expr.eval("-5 < 0", {}) == true, "负号属数字字面量（§3）")
    H.truthy(expr.eval("-1 != -2", {}) == true, "负数不等")
    H.truthy(expr.eval("0.5 == 0.5", {}) == true, "小数")
    H.truthy(expr.eval("1e2 == 100", {}) == true, "科学计数")
end)

H.test("⑩==/!= 跨型 → EXPRT_TYPE_MISMATCH（§6，对齐 C# 抛异常而非 false）", function()
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "1 == '1'", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "true == 1", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "true != 1", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "'x' != true", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "gold == 'x'",
        { variables = { gold = 1 } })
end)

H.test("⑪序比较仅 number：string/boolean → EXPRT_TYPE_MISMATCH（§6）", function()
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "'a' < 'b'", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "'a' > 'b'", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "true <= false", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "gold >= 1",
        { variables = { gold = true } })
end)

H.test("⑫not 严格 boolean 操作数（§6）", function()
    H.falsy(expr.eval("not true", {}), "not true")
    H.truthy(expr.eval("not false", {}) == true, "not false")
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "not 1", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "not 'x'", {})
end)

H.test("⑬优先级：or < and < not（§3，同级左结合）", function()
    H.truthy(expr.eval("true or false and false", {}) == true, "and 先于 or")
    H.truthy(expr.eval("false and true or true", {}) == true, "左结合")
    H.falsy(expr.eval("not false and false", {}), "not 先于 and")
    H.falsy(expr.eval("(false or true) and false", {}), "括号覆盖")
    H.truthy(expr.eval("(false or true) and true", {}) == true, "括号覆盖为真")
end)

H.test("⑭and/or 短路：右节点不求值（未知变量不报 VAR_UNKNOWN，§6）", function()
    H.falsy(expr.eval("false and gold == 1", {}), "and 左假短路")
    H.truthy(expr.eval("true or gold == 1", {}) == true, "or 左真短路")
    expect_expr_error("EXPRT_VAR_UNKNOWN", expr.eval, "true and gold == 1", {})
    expect_expr_error("EXPRT_VAR_UNKNOWN", expr.eval, "false or gold == 1", {})
end)

H.test("⑮短路前先校验左操作数类型；右操作数短路时不校验（§9.4）", function()
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "5 and true", {})
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "'x' or true", {})
    H.falsy(expr.eval("false and 5", {}), "左假短路：右侧字面量不评不报型错")
    H.truthy(expr.eval("true or 5", {}) == true, "左真短路：右侧字面量不评不报型错")
end)

H.test("⑯短路步数计测：右谓词零调用（右节点访问数=0 断言，§10.3）", function()
    local calls = 0
    local e = { predicates = { ping = function()
        calls = calls + 1
        return true
    end } }
    H.falsy(expr.eval("false and ping()", e), "and 左假应短路为 false")
    H.eq(0, calls, "and 左假时右谓词不得调用")
    H.truthy(expr.eval("true or ping()", e), "or 左真应短路为 true")
    H.eq(0, calls, "or 左真时右谓词不得调用")
    H.truthy(expr.eval("true and ping()", e), "非短路 and 应调用右谓词")
    H.eq(1, calls, "非短路时右谓词恰调用一次")
end)

H.test("⑰求值不写 env（§5 无写通道；变量/谓词表键数与值不变）", function()
    local vars = { gold = 10, flag = true }
    local preds = { ping = function() return true end }
    local e = { variables = vars, predicates = preds }
    local before_v, before_p = count_keys(vars), count_keys(preds)
    H.truthy(expr.eval("flag and ping() and gold > 5", e) == true, "组合求值")
    H.eq(before_v, count_keys(vars), "variables 键数不变")
    H.eq(before_p, count_keys(preds), "predicates 键数不变")
    H.eq(10, vars.gold, "变量值不被改写")
    H.truthy(vars.flag == true, "布尔变量不被改写")
end)

------------------------------------------------------------------
-- ⑱-㉖ env 注入形态（§5 形状校验 + §6 三型/宿主回调不可信）
------------------------------------------------------------------

H.test("⑱variables 表形态：未知变量 → EXPRT_VAR_UNKNOWN（§6）", function()
    expect_expr_error("EXPRT_VAR_UNKNOWN", expr.eval, "gold == 1", {})
    expect_expr_error("EXPRT_VAR_UNKNOWN", expr.eval, "flag == true",
        { variables = { gold = 1 } })
end)

H.test("⑲variables 函数形态：按名取值、nil=未知（§5）", function()
    local e = { variables = function(name)
        if name == "gold" then return 10 end
        return nil
    end }
    H.truthy(expr.eval("gold > 5", e) == true, "函数形态取值")
    expect_expr_error("EXPRT_VAR_UNKNOWN", expr.eval, "flag == true", e)
end)

H.test("⑳变量值非法类型注入 → EXPRT_VALUE_INVALID（§6：table/function 非三型）", function()
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "gold > 0",
        { variables = { gold = {} } })
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "gold > 0",
        { variables = { gold = function() return 1 end } })
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "gold > 0", { variables = function(name)
        if name == "gold" then return {} end
        return nil
    end })
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "gold > 0", { variables = function()
        return function() return 1 end
    end })
end)

H.test("㉑env 形状非法 → EXPRT_VALUE_INVALID（§5：variables/predicates 只能表|函数）", function()
    local ast = expr.parse("true")
    expect_expr_error("EXPRT_VALUE_INVALID", expr.evaluate, ast, { variables = "oops" })
    expect_expr_error("EXPRT_VALUE_INVALID", expr.evaluate, ast, { predicates = 42 })
end)

H.test("㉒谓词未知名 → EXPRT_PRED_UNKNOWN（§6）", function()
    expect_expr_error("EXPRT_PRED_UNKNOWN", expr.eval, "nope()", {})
    expect_expr_error("EXPRT_PRED_UNKNOWN", expr.eval, "nope(1)",
        { predicates = { other = function() return true end } })
end)

H.test("㉓谓词参数按序求值后传入（全表达式实参，§6/§9.5）", function()
    local seen
    local e = { variables = { gold = 10 }, predicates = { check = function(args)
        seen = args
        return true
    end } }
    H.truthy(expr.eval("check('a', 2, true)", e) == true, "多参调用")
    H.truthy(type(seen) == "table", "谓词应收到参数表")
    H.eq(3, #seen, "参数个数")
    H.eq("a", seen[1], "参数按序一")
    H.eq(2, seen[2], "参数按序二")
    H.truthy(seen[3] == true, "参数按序三")
    H.truthy(expr.eval("check()", e) == true, "零参调用允许（§3）")
    H.eq(0, #seen, "零参应收到空参数表")
    H.truthy(expr.eval("check(gold > 5)", e) == true, "实参可为全表达式（运行时语义）")
    H.truthy(seen[1] == true, "全表达式实参求值结果传入")
end)

H.test("㉔arity 表：个数不符 → EXPRT_ARITY；缺省不查个数（§5/§6）", function()
    local e = { predicates = { check = function() return true end }, arity = { check = 2 } }
    expect_expr_error("EXPRT_ARITY", expr.eval, "check(1)", e)
    expect_expr_error("EXPRT_ARITY", expr.eval, "check(1, 2, 3)", e)
    H.truthy(expr.eval("check(1, 2)", e) == true, "恰符 arity 放行")
    local e2 = { predicates = { check = function() return true end } }
    H.truthy(expr.eval("check(1, 2, 3, 4)", e2) == true, "无 arity 表不查个数")
end)

H.test("㉕谓词返回非 boolean → EXPRT_TYPE_MISMATCH（§6，宿主回调不可信类型值）", function()
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "f()",
        { predicates = { f = function() return 1 end } })
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "f()",
        { predicates = { f = function() return "x" end } })
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "f()",
        { predicates = { f = function() return nil end } })
    expect_expr_error("EXPRT_TYPE_MISMATCH", expr.eval, "f()",
        { predicates = { f = function() return {} end } })
end)

H.test("㉖谓词实参 NaN 边界拒绝且谓词零调用（§6 每步边界校验）", function()
    local calls = 0
    local e = { variables = { gold = nan }, predicates = { check = function()
        calls = calls + 1
        return true
    end } }
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "check(gold)", e)
    H.eq(0, calls, "实参非有限数时谓词不得调用")
end)

------------------------------------------------------------------
-- ㉗-㊳ 词法/语法错误经 facade 精选复验（§3；全量覆盖归 test_expr_parser.lua）
------------------------------------------------------------------

H.test("㉗无算术：+ 不在符号集 → EXPRT_LEX_INVALID（§3/§9.6）", function()
    expect_expr_error("EXPRT_LEX_INVALID", expr.eval, "1 + 1", {})
end)

H.test("㉘非法数字形状：1. 与 .5 → EXPRT_LEX_INVALID（§3）", function()
    expect_expr_error("EXPRT_LEX_INVALID", expr.eval, "1.", {})
    expect_expr_error("EXPRT_LEX_INVALID", expr.eval, ".5 == 0.5", {})
    H.truthy(expr.eval("0.5 == 0.5", {}) == true, "0.5 合法（对照组）")
end)

H.test("㉙单独 = → EXPRT_LEX_INVALID（§3）", function()
    expect_expr_error("EXPRT_LEX_INVALID", expr.eval, "true = false", {})
end)

H.test("㊱字符串词法：未知转义/裸换行/未闭合 → EXPRT_LEX_INVALID（§3）", function()
    expect_expr_error("EXPRT_LEX_INVALID", expr.eval, "'a\\q'", {})
    expect_expr_error("EXPRT_LEX_INVALID", expr.eval, "'ab\ncd'", {})
    expect_expr_error("EXPRT_LEX_INVALID", expr.eval, "'ab", {})
end)

H.test("㊲语法错误精选：未闭合括号/空参括号/悬挂 not/多余尾 token/悬挂比较符（§3）", function()
    expect_expr_error("EXPRT_SYNTAX_INVALID", expr.parse, "(true")
    expect_expr_error("EXPRT_SYNTAX_INVALID", expr.parse, "()")
    expect_expr_error("EXPRT_SYNTAX_INVALID", expr.parse, "not")
    expect_expr_error("EXPRT_SYNTAX_INVALID", expr.parse, "true )")
    expect_expr_error("EXPRT_SYNTAX_INVALID", expr.parse, "1 <")
end)

H.test("㊳注释不支持：-- 不可词法化（§3 空白仅空格/制表/换行/回车）", function()
    -- 行首 "--" 处词法即失败（- 后非数字、又非符号集成员），确定报 EXPRT_LEX_INVALID。
    expect_expr_error("EXPRT_LEX_INVALID", expr.eval, "-- x\ntrue", {})
end)

------------------------------------------------------------------
-- §8 静态守卫：三文件禁用执行通道 + require 白名单（合同 §8/§10）
------------------------------------------------------------------

local EXPR_FILES = {
    "kernel/common/expr/parser.lua",
    "kernel/common/expr/evaluator.lua",
    "kernel/common/expr/init.lua",
}

local FORBIDDEN_TOKENS = { "loadstring", "dofile", "load(" }

-- require 白名单：kernel.util（§10 唯一 kernel 依赖）+ expr 内两兄弟模块（facade 组合所需）。
local ALLOWED_REQUIRES = {
    ["kernel.util"] = true,
    ["kernel.common.expr.parser"] = true,
    ["kernel.common.expr.evaluator"] = true,
}

-- 去 Lua 注释（-- 行注释与 --[[…]] 块注释）与字符串字面量内容（含转义，整体消费）：
-- 禁用标识扫描只看真实代码 token，避免注释/错误消息文本误报；require 白名单走独立的
-- 单遍扫描器 scan_requires（串内提及不得误报、动态参数判越权）。
-- 长括号字符串 [[…]] 未特判（仓库风格不使用；如 A/B 引入将按普通代码扫描，属保守方向）。
local function strip_lua(src)
    local out = {}
    local i, n = 1, #src
    while i <= n do
        local two = src:sub(i, i + 1)
        local c = src:sub(i, i)
        if two == "--" then
            local eq = src:match("^%-%-%[(=*)%[", i)
            if eq then
                local close = "]" .. eq .. "]"
                local ce = src:find(close, i + #two + #eq + 1, true)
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

local function read_expr_file(rel)
    local file = io.open(ROOT .. "/" .. rel, "r")
    if not file then
        H.fail("缺少表达式库文件（A/B 交付缺失或路径错误）: " .. rel)
    end
    local text = file:read("*a")
    file:close()
    return text
end

for _, rel in ipairs(EXPR_FILES) do
    H.test("§8静态守卫:" .. rel .. " 代码无 loadstring/dofile/load(", function()
        local code = strip_lua(read_expr_file(rel))
        for _, token in ipairs(FORBIDDEN_TOKENS) do
            if code:find(token, 1, true) then
                H.fail("发现禁用执行通道标识（§8）: " .. token)
            end
        end
    end)
end

-- 单遍扫描 require 调用：跳过注释与字符串字面量（串内提及不得误报）；
-- 代码中的 require（词边界精确匹配）必须紧跟字符串字面量模块名，动态/拼接参数
-- 视为"require 环境外注入"判越权（§8）。返回 模块名数组, 越权原因(nil=无)。
local function scan_requires(src)
    local modules = {}
    local i, n = 1, #src
    while i <= n do
        local two = src:sub(i, i + 1)
        local c = src:sub(i, i)
        if two == "--" then
            local eq = src:match("^%-%-%[(=*)%[", i)
            if eq then
                local close = "]" .. eq .. "]"
                local ce = src:find(close, i + 2 + #eq + 1, true)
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
        elseif src:sub(i, i + 6) == "require" then
            local prev = i > 1 and src:sub(i - 1, i - 1) or ""
            local after = i + 7
            local nxt = src:sub(after, after) or ""
            if not prev:match("[%w_]") and not nxt:match("[%w_]") then
                local k = after
                while k <= n and src:sub(k, k):match("^%s$") do k = k + 1 end
                local paren = false
                if src:sub(k, k) == "(" then
                    paren = true
                    k = k + 1
                    while k <= n and src:sub(k, k):match("^%s$") do k = k + 1 end
                end
                local q = src:sub(k, k)
                if q ~= '"' and q ~= "'" then
                    return modules, "require 参数非字符串字面量（疑似环境外注入）"
                end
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
                    return modules, "require 参数字符串未闭合"
                end
                if paren then
                    local k2 = j
                    while k2 <= n and src:sub(k2, k2):match("^%s$") do k2 = k2 + 1 end
                    if src:sub(k2, k2) ~= ")" then
                        return modules, "require 参数非单一字符串字面量（拼接/表达式注入）"
                    end
                    j = k2 + 1
                end
                modules[#modules + 1] = table.concat(name)
                i = j
            else
                i = after
            end
        else
            i = i + 1
        end
    end
    return modules, nil
end

H.test("§8静态守卫:三文件 require 仅限白名单（kernel.util + expr 兄弟模块，动态注入判越权）", function()
    for _, rel in ipairs(EXPR_FILES) do
        local mods, bad = scan_requires(read_expr_file(rel))
        if bad then
            H.fail(rel .. " 出现越权 require 用法: " .. bad)
        end
        for _, mod in ipairs(mods) do
            if not ALLOWED_REQUIRES[mod] then
                H.fail(rel .. " 出现越权 require: " .. mod)
            end
        end
    end
end)

H.test("§8静态守卫:守卫自身对污染/干净样例双向自检（防守卫失效或误报）", function()
    -- 污染样例（真实代码出现三种禁用通道）必须全部检出。
    local poisoned = "local f = loadstring('return 1')\n"
        .. "local g = dofile('x')\n"
        .. "local h = load('return 2')"
    local code = strip_lua(poisoned)
    H.truthy(code:find("loadstring", 1, true) ~= nil, "污染样例应检出 loadstring")
    H.truthy(code:find("dofile", 1, true) ~= nil, "污染样例应检出 dofile")
    H.truthy(code:find("load(", 1, true) ~= nil, "污染样例应检出 load(")
    -- 干净样例（仅注释/字符串文本提及）不得误报。
    local clean = "-- 只有注释提及 loadstring 与 dofile\n"
        .. 'local s = "消息文本 load( 不算"'
    local stripped = strip_lua(clean)
    for _, token in ipairs(FORBIDDEN_TOKENS) do
        H.truthy(stripped:find(token, 1, true) == nil,
            "注释/字符串中的提及不应触发判定: " .. token)
    end
    -- require 扫描：串内提及不提取；代码 require 提取；动态参数判越权。
    local mods, bad = scan_requires('local hint = "请勿 require \'evil.mod\'"\n'
        .. 'local u = require("kernel.util")\n'
        .. "local v = require 'kernel.common.expr.parser'")
    H.falsy(bad, "合法 require 不得判越权")
    H.eq(2, #mods, "串内提及不得计入，代码 require 应提取")
    H.eq("kernel.util", mods[1])
    H.eq("kernel.common.expr.parser", mods[2])
    local _, bad2 = scan_requires("local m = req_var; local r = my_require('x')")
    H.falsy(bad2, "标识符含 require 词素不得触发（词边界）")
    local _, bad3 = scan_requires("local r = require(dyn)")
    H.truthy(bad3 ~= nil, "动态 require 参数应判越权")
    local _, bad4 = scan_requires('local r = require("a" .. "b")')
    H.truthy(bad4 ~= nil, "拼接 require 参数应判越权")
    local mods5, bad5 = scan_requires("-- require('comment.mod') 注释\n"
        .. [[local r = require("kernel.util") -- 尾注释 require('x')]])
    H.falsy(bad5, "注释中的 require 不得计入")
    H.eq(1, #mods5, "注释 require 不提取")
    H.eq("kernel.util", mods5[1])
end)

------------------------------------------------------------------
-- 限制触发（§5：源长/深度/节点/步数；源长独立码 EXPRT_SOURCE_LENGTH，
-- 其余 EXPRT_LIMIT_EXCEEDED；message 须指明哪项与实际值）
------------------------------------------------------------------

H.test("限制一：默认源长 4096 超限 → EXPRT_SOURCE_LENGTH", function()
    expect_expr_error("EXPRT_SOURCE_LENGTH", expr.eval, string.rep(" ", 4097) .. "true", {})
end)

H.test("限制二：覆写源长 max_source_length=3 → EXPRT_SOURCE_LENGTH", function()
    expect_expr_error("EXPRT_SOURCE_LENGTH", expr.eval, "true", {}, { max_source_length = 3 })
end)

H.test("限制三：覆写深度 max_depth=2，not not true 深度 3 → EXPRT_LIMIT_EXCEEDED", function()
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", expr.eval, "not not true", {}, { max_depth = 2 })
end)

H.test("限制四：默认深度 64，70 层 not 链 → EXPRT_LIMIT_EXCEEDED", function()
    -- 节点数 71 ≤ 256、源长 284 ≤ 4096，仅深度超限，保证触发项唯一。
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", expr.eval, string.rep("not ", 70) .. "true", {})
end)

H.test("限制五：覆写节点 max_nodes=2，true and true 共 3 节点 → EXPRT_LIMIT_EXCEEDED", function()
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", expr.eval, "true and true", {}, { max_nodes = 2 })
end)

H.test("限制六：默认节点 256，平衡 or 树 511 节点（深度 9）→ EXPRT_LIMIT_EXCEEDED", function()
    -- 平衡构造避免深度先触发：节点数 2^(k+1)-1、深度 k+1；k=8 → 511 节点、深度 9、
    -- 源长约 3k 字符 < 4096，仅节点数超限，保证触发项唯一。
    local function ors(k)
        if k == 0 then return "true" end
        return "(" .. ors(k - 1) .. " or " .. ors(k - 1) .. ")"
    end
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", expr.eval, ors(8), {})
end)

H.test("限制七：覆写步数 max_eval_steps=1，true and true → EXPRT_LIMIT_EXCEEDED", function()
    -- 求值须访问根与两操作数 ≥3 节点（§5 步数=求值期访问节点次数），步数 1 必超。
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", expr.eval, "true and true", {},
        { max_eval_steps = 1 })
end)

H.test("限制八：恰上限放行（3 节点 max_nodes=3，步数预算内）→ true", function()
    H.truthy(expr.eval("true and true", {}, { max_nodes = 3, max_eval_steps = 8 }) == true,
        "不超限应正常求值")
end)

------------------------------------------------------------------
-- NaN/Inf 注入拒绝（§6：数字字面量、变量值、谓词实参逐一校验）
------------------------------------------------------------------

H.test("NaN一：字面量 1e999 溢出为 inf → EXPRT_VALUE_INVALID（§3 解析须有限数）", function()
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "1e999 > 0", {})
end)

H.test("NaN二：变量值 inf 注入 → EXPRT_VALUE_INVALID（§6 每步边界）", function()
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "gold > 0", { variables = { gold = inf } })
end)

H.test("NaN三：变量值 NaN 注入 → EXPRT_VALUE_INVALID（§6 每步边界）", function()
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "gold > 0", { variables = { gold = nan } })
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "gold == 1", { variables = { gold = nan } })
end)

H.test("NaN四：谓词实参 inf 注入且谓词零调用（§6 谓词实参逐一校验）", function()
    local calls = 0
    local e = { variables = { gold = inf }, predicates = { check = function()
        calls = calls + 1
        return true
    end } }
    expect_expr_error("EXPRT_VALUE_INVALID", expr.eval, "check(gold)", e)
    H.eq(0, calls, "实参非有限数时谓词不得调用")
end)

H.test("NaN五：有限小数正常通过（边界对照组）", function()
    -- 对照组意图：有限小数通过 NaN/Inf 校验、序比较按 > 语义正常求值（不误拒为
    -- EXPRT_VALUE_INVALID）。原断言"gold=0.5 时 gold > 0.5 == true"误置预期（> 恰界
    -- 应为假），2026-11-22 集成联调修正为两侧断言：严格小数为真、恰界为假。
    H.truthy(expr.eval("gold > 0.5", { variables = { gold = 0.6 } }) == true,
        "有限小数序比较为真（不误拒）")
    H.falsy(expr.eval("gold > 0.5", { variables = { gold = 0.5 } }),
        "恰界 > 应为假（不误拒为 VALUE_INVALID）")
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-EXPR-INTEGRATION PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
