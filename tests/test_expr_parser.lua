-- tests/test_expr_parser.lua -- 表达式解析器专测（expression-contract 任务 A）。
-- 依据：合同 .zcode/expression-contract.md §3 词法/文法、§4 AST 冻结形状、§5 接口与限制、
--   §7 错误模型（断言须同时核对 code 与 location）、§8 静态守卫（本文件级）。
-- 范围（不重复完整套件）：仅 parser.parse——合法语法/AST 形状/词法与语法错误/限制触发
--   （源长、深度、节点）/options 形状/pos 字节语义/纯度；求值语义（短路/类型/步数）归任务 B
--   专测；三文件静态守卫全集归集成端到端（本文件仅守 parser 自身）。
-- 独立定向运行（不接入 run_tests.lua：ask 限定不改公共入口，接线归集成者；尾守卫同族先例
--   test_inventory_bounds.lua）：用 lupa lua51 dofile 本文件（同 scripts/run_tests.py 宿主适配）。
-- 断言纪律（§7）：每个错误用例同时核对 code 与 location.source/line/col/offset。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local parser = require("kernel.common.expr.parser")

H.current_file = "tests/test_expr_parser.lua"

------------------------------------------------------------------
-- 辅助
------------------------------------------------------------------

-- 深比较（AST 断言用；被比较树无环）。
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

-- 合同 §4：五节点字段集精确（键名按字母序与 sorted_keys 对齐）。
local SHAPE_KEYS = {
    literal = { "kind", "pos", "value" },
    var = { "kind", "name", "pos" },
    call = { "args", "kind", "name", "pos" },
    unary = { "kind", "op", "operand", "pos" },
    binary = { "kind", "left", "op", "pos", "right" },
}

local function sorted_keys(t)
    local keys = {}
    for k in pairs(t) do
        keys[#keys + 1] = tostring(k)
    end
    table.sort(keys)
    return table.concat(keys, ",")
end

local function assert_pos(pos, where)
    H.truthy(type(pos) == "table", where .. "：pos 应为 table")
    H.truthy(type(pos.line) == "number" and pos.line >= 1 and math.floor(pos.line) == pos.line,
        where .. "：pos.line 应为 ≥1 整数")
    H.truthy(type(pos.col) == "number" and pos.col >= 1 and math.floor(pos.col) == pos.col,
        where .. "：pos.col 应为 ≥1 整数")
    H.truthy(type(pos.offset) == "number" and pos.offset >= 0 and math.floor(pos.offset) == pos.offset,
        where .. "：pos.offset 应为 ≥0 整数")
end

-- 遍历整棵 AST：逐节点核对字段集（无多余/缺失字段、无未知 kind）与 pos 形状；返回节点数。
local function assert_ast(root, where)
    H.truthy(type(root) == "table", where .. "：AST 根应为 table")
    local stack = { root }
    local count = 0
    while #stack > 0 do
        local node = table.remove(stack)
        count = count + 1
        local expected = SHAPE_KEYS[node.kind]
        H.truthy(expected ~= nil, where .. "：未知 kind '" .. tostring(node.kind) .. "'（§4 无其它 kind）")
        H.eq(node.kind .. ":" .. table.concat(SHAPE_KEYS[node.kind], ","),
            node.kind .. ":" .. sorted_keys(node),
            where .. "：kind='" .. node.kind .. "' 字段集应精确匹配")
        assert_pos(node.pos, where .. "（kind=" .. node.kind .. "）")
        if node.kind == "unary" then
            H.eq("not", node.op, where .. "：unary.op 应为 not")
            stack[#stack + 1] = node.operand
        elseif node.kind == "binary" then
            stack[#stack + 1] = node.left
            stack[#stack + 1] = node.right
        elseif node.kind == "call" then
            H.truthy(type(node.name) == "string" and node.name ~= "", where .. "：call.name 应为非空字符串")
            H.truthy(type(node.args) == "table", where .. "：call.args 应为 table")
            for _, arg in ipairs(node.args) do
                stack[#stack + 1] = arg
            end
        elseif node.kind == "var" then
            H.truthy(type(node.name) == "string" and node.name ~= "", where .. "：var.name 应为非空字符串")
        elseif node.kind == "literal" then
            local tv = type(node.value)
            H.truthy(tv == "string" or tv == "number" or tv == "boolean",
                where .. "：literal.value 应为严格三型，实际 " .. tv)
        end
    end
    return count
end

local function parse_ok(src, opts, where)
    local ok, result = pcall(parser.parse, src, opts)
    H.truthy(ok, (where or "parse") .. "：应解析成功 '" .. tostring(src) .. "'，实际错误：" .. tostring(result))
    return result
end

-- 预期解析失败：核对 code + message + location 形状（§7 断言纪律），可附精确 pos。
local function expect_expr_error(code, src, opts, pos_check)
    local ok, err = pcall(parser.parse, src, opts)
    H.falsy(ok, "应解析失败：'" .. tostring(src) .. "'（opts=" .. tostring(opts) .. "）")
    H.truthy(type(err) == "table", "错误应为 table，实际：" .. tostring(err))
    H.eq(code, err.code, "错误码（源：" .. tostring(src) .. "）")
    H.truthy(type(err.message) == "string" and err.message ~= "", "message 应为非空字符串")
    H.truthy(type(err.location) == "table", "location 应为 table（§7）")
    local loc = err.location
    H.truthy(type(loc.source) == "string", "location.source 应为字符串")
    H.truthy(type(loc.line) == "number" and loc.line >= 1, "location.line 应 ≥1")
    H.truthy(type(loc.col) == "number" and loc.col >= 1, "location.col 应 ≥1")
    H.truthy(type(loc.offset) == "number" and loc.offset >= 0, "location.offset 应 ≥0")
    if pos_check then
        H.eq(pos_check.line, loc.line, "location.line（源：" .. tostring(src) .. "）")
        H.eq(pos_check.col, loc.col, "location.col（源：" .. tostring(src) .. "）")
        H.eq(pos_check.offset, loc.offset, "location.offset（源：" .. tostring(src) .. "）")
    end
    return err
end

local function read_file(rel)
    local file = io.open(ROOT .. "/" .. rel, "r")
    H.truthy(file ~= nil, "应能读取 " .. rel)
    local text = file:read("*a")
    file:close()
    return text
end

------------------------------------------------------------------
-- ① 合法语法与 AST 冻结形状（§4）
------------------------------------------------------------------

H.test("字面量：true/false/数字/字符串节点形状与 pos（§4）", function()
    local t = parse_ok("true")
    H.eq("literal", t.kind)
    H.eq(true, t.value)
    H.eq(1, t.pos.line)
    H.eq(1, t.pos.col)
    H.eq(0, t.pos.offset)
    H.eq(1, assert_ast(t, "true"))
    local f = parse_ok("false")
    H.falsy(f.value, "false 值")
    H.eq("literal", f.kind)
    local n = parse_ok("42")
    H.eq("number", type(n.value))
    H.eq(42, n.value)
    local s = parse_ok("'hi'")
    H.eq("string", type(s.value))
    H.eq("hi", s.value)
    H.eq(1, assert_ast(s, "'hi'"))
end)

H.test("数字字面量合法全集：0/多位/小数/负号/指数（含大写 E 与显式正号）", function()
    for _, case in ipairs({
        { src = "0", value = 0 },
        { src = "7", value = 7 },
        { src = "12", value = 12 },
        { src = "0.5", value = 0.5 },
        { src = "-0.5", value = -0.5 },
        { src = "-7", value = -7 },
        { src = "-0", value = 0 },
        { src = "1E2", value = 100 },
        { src = "1e+2", value = 100 },
        { src = "1e-2", value = 0.01 },
        { src = "0.25e1", value = 2.5 },
        { src = "0e0", value = 0 },
    }) do
        local node = parse_ok(case.src)
        H.eq("literal", node.kind, case.src .. "：kind")
        H.truthy(node.value == case.value,
            case.src .. "：值应为 " .. tostring(case.value) .. "，实际 " .. tostring(node.value))
        H.eq("number", type(node.value), case.src .. "：值类型")
    end
end)

H.test("字符串：两种引号、五种转义逐一映射、空串、UTF-8 字节透传（§3）", function()
    H.eq("a\nb", parse_ok("'a\\nb'").value, "\\n 映射")
    H.eq("a\tb", parse_ok("'a\\tb'").value, "\\t 映射")
    H.eq("a\rb", parse_ok("'a\\rb'").value, "\\r 映射")
    H.eq("a\\b", parse_ok("'a\\\\b'").value, "\\\\ 映射")
    H.eq("a'b", parse_ok("'a\\'b'").value, "\\' 映射")
    H.eq('a"b', parse_ok('"a\\"b"').value, "\\\" 映射")
    H.eq("x", parse_ok('"x"').value, "双引号")
    H.eq("x", parse_ok("'x'").value, "单引号")
    H.eq("", parse_ok("''").value, "空字符串")
    H.eq("北", parse_ok("'北'").value, "UTF-8 字节透传")
    H.eq("say 'hi'", parse_ok("\"say 'hi'\"").value, "单引号内嵌于双引号")
end)

H.test("var 与关键字边界：关键字精确匹配，超集仍是标识符（§3）", function()
    local v = parse_ok("hp")
    H.eq("var", v.kind)
    H.eq("hp", v.name)
    H.eq(1, assert_ast(v, "hp"))
    H.eq("truey", parse_ok("truey").name, "truey 是标识符")
    H.eq("and1", parse_ok("and1").name, "and1 是标识符")
    H.eq("notx", parse_ok("notx").name, "notx 是标识符")
    H.eq("iffy", parse_ok("iffy").name, "iffy 是标识符")
    H.eq("hp10", parse_ok("hp10").name, "标识符可含数字")
    H.eq("_x1", parse_ok("_x1").name, "下划线开头")
end)

H.test("谓词调用：零参/多参/call.pos/名字与括号间空白/嵌套调用（§3 primary）", function()
    local zero = parse_ok("check()")
    H.eq("call", zero.kind)
    H.eq("check", zero.name)
    H.eq(0, #zero.args, "零参调用允许（§3）")
    H.eq(1, assert_ast(zero, "check()"))
    local two = parse_ok("check(hp, 10)")
    H.eq(2, #two.args)
    H.eq("var", two.args[1].kind)
    H.eq("hp", two.args[1].name)
    H.eq("literal", two.args[2].kind)
    H.eq(10, two.args[2].value)
    H.eq(0, two.pos.offset, "call.pos 取函数名起始")
    local ws = parse_ok("check (hp)")
    H.eq("call", ws.kind, "名字与 '(' 之间的空白不影响调用文法（token 层）")
    H.eq(1, #ws.args)
    local nested = parse_ok("outer(inner(1), 2)")
    H.eq(2, #nested.args)
    H.eq("call", nested.args[1].kind)
    H.eq("inner", nested.args[1].name)
    H.eq(1, nested.args[1].args[1].value)
end)

H.test("调用参数为完整表达式（or/not/比较/嵌套调用皆可为实参，§3 args=expr）", function()
    local ast = parse_ok("check(a or b, not c, d == 1, f(g()))")
    H.eq(4, #ast.args)
    H.eq("binary", ast.args[1].kind)
    H.eq("or", ast.args[1].op)
    H.eq("unary", ast.args[2].kind)
    H.eq("binary", ast.args[3].kind)
    H.eq("==", ast.args[3].op)
    H.eq("call", ast.args[4].kind)
    H.eq("call", ast.args[4].args[1].kind)
    assert_ast(ast, "check(...)")
end)

H.test("not 与优先级：not > 比较 > and > or；连续 not（§3）", function()
    local nn = parse_ok("not not a")
    H.eq("unary", nn.kind)
    H.eq(0, nn.pos.offset, "unary.pos 取 not 起始")
    H.eq("unary", nn.operand.kind)
    H.eq("var", nn.operand.operand.kind)
    local mixed = parse_ok("not a == b")
    H.eq("binary", mixed.kind, "not a == b → ==(not a, b)：not 先结合")
    H.eq("==", mixed.op)
    H.eq(6, mixed.pos.offset, "binary.pos 取比较符起始")
    H.eq("unary", mixed.left.kind)
    H.eq("var", mixed.right.kind)
    local prec = parse_ok("a or b and c")
    H.eq("or", prec.op, "or 优先级最低：a or (b and c)")
    H.eq("var", prec.left.kind)
    H.eq("and", prec.right.op)
    local prec2 = parse_ok("a and b or c")
    H.eq("or", prec2.op, "and 高于 or：a and b or c → or(and(a,b), c)")
    H.eq("and", prec2.left.op)
    local prec3 = parse_ok("a == b and c != d")
    H.eq("and", prec3.op, "比较高于 and")
    H.eq("==", prec3.left.op)
    H.eq("!=", prec3.right.op)
end)

H.test("同级左结合：a or b or c → or(or(a,b),c)；and 链同型（§3）", function()
    local e = parse_ok("a or b or c")
    H.eq("or", e.op)
    H.eq("or", e.left.op, "左结合：左子树先折叠")
    H.eq("var", e.left.left.kind)
    H.eq("var", e.left.right.kind)
    H.eq("var", e.right.kind)
    local e2 = parse_ok("a and b and c and d")
    H.eq("and", e2.op)
    H.eq("and", e2.left.op, "4 元链：左子树为 3 元链")
    H.eq("and", e2.left.left.op)
    H.eq("var", e2.left.left.left.kind)
    H.eq("var", e2.left.left.right.kind)
    H.eq("var", e2.left.right.kind)
    H.eq("var", e2.right.kind)
    assert_ast(e2, "a and b and c and d")
end)

H.test("比较不结合：六种链式比较 → EXPRT_SYNTAX_INVALID，位置在第二个比较符（§3）", function()
    for _, case in ipairs({
        { src = "a < b < c", col = 7, offset = 6 },
        { src = "a > b > c", col = 7, offset = 6 },
        { src = "a == b == c", col = 8, offset = 7 },
        { src = "a != b != c", col = 8, offset = 7 },
        { src = "a >= b >= c", col = 8, offset = 7 },
        { src = "a <= b <= c", col = 8, offset = 7 },
    }) do
        expect_expr_error("EXPRT_SYNTAX_INVALID", case.src, nil,
            { line = 1, col = case.col, offset = case.offset })
    end
    local ok = parse_ok("(a < b) < c")
    H.eq("binary", ok.kind, "括号显式分组即合法（语义类型校验归求值器）")
    H.eq("<", ok.op)
    H.eq("<", ok.left.op)
end)

H.test("括号：只分组不产生节点不计层；(a or b) 作 not 操作数（§A 取舍）", function()
    local p = parse_ok("((hp))")
    H.eq("var", p.kind)
    H.eq("hp", p.name)
    H.eq(2, p.pos.offset, "var.pos 取标识符位置而非括号")
    H.eq(1, assert_ast(p, "((hp))"), "括号不产生节点")
    local g = parse_ok("not (a or b)")
    H.eq("unary", g.kind)
    H.eq("or", g.operand.op, "操作数即 or 节点（无括号节点）")
    H.truthy(parse_ok("((((a))))", { max_depth = 1 }) ~= nil, "括号不计嵌套层：深度仍 1")
end)

H.test("冻结 AST 整树深比较（剥 pos）：字段名不得偏离、无其它 kind（§4）", function()
    local ast = parse_ok("hp >= 10 and not dead or flag == 'on'")
    local function strip_pos(node)
        local out = {}
        for k, v in pairs(node) do
            if k ~= "pos" then
                if k == "args" then
                    local arr = {}
                    for i, arg in ipairs(v) do
                        arr[i] = strip_pos(arg)
                    end
                    out.args = arr
                elseif type(v) == "table" and v.kind ~= nil then
                    out[k] = strip_pos(v)
                else
                    out[k] = v
                end
            end
        end
        return out
    end
    local expected = {
        kind = "binary", op = "or",
        left = {
            kind = "binary", op = "and",
            left = {
                kind = "binary", op = ">=",
                left = { kind = "var", name = "hp" },
                right = { kind = "literal", value = 10 },
            },
            right = { kind = "unary", op = "not", operand = { kind = "var", name = "dead" } },
        },
        right = {
            kind = "binary", op = "==",
            left = { kind = "var", name = "flag" },
            right = { kind = "literal", value = "on" },
        },
    }
    H.truthy(deep_eq(strip_pos(expected), strip_pos(ast)), "剥 pos 后整树应精确相等")
    H.eq(10, assert_ast(ast, "hp >= 10 and not dead or flag == 'on'"), "节点总数")
    H.eq(0, ast.left.left.left.pos.offset, "var hp offset")
    H.eq(3, ast.left.left.pos.offset, "binary.pos=运算符 >=")
    H.eq(9, ast.left.pos.offset, "binary.pos=运算符 and")
    H.eq(13, ast.left.right.pos.offset, "unary.pos=not")
    H.eq(22, ast.pos.offset, "binary.pos=运算符 or")
    H.eq(33, ast.right.right.pos.offset, "literal 'on' offset")
end)

------------------------------------------------------------------
-- ② 词法错误（EXPRT_LEX_INVALID / EXPRT_VALUE_INVALID）
------------------------------------------------------------------

H.test("词法符号错误：单独 = / 单独 ! / 非法字符 → EXPRT_LEX_INVALID + location（§3）", function()
    expect_expr_error("EXPRT_LEX_INVALID", "a = 1", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_LEX_INVALID", "a != b = c", nil, { line = 1, col = 8, offset = 7 })
    expect_expr_error("EXPRT_LEX_INVALID", "a ! b", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_LEX_INVALID", "@", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "a & b", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_LEX_INVALID", ".5", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "1 . 5", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_LEX_INVALID", "北 == 1", nil, { line = 1, col = 1, offset = 0 },
        "UTF-8 非法标识符字节（位置在首字节）")
end)

H.test("数字格式错误：前导零/1./1e/123abc/负号后非数字 → EXPRT_LEX_INVALID（§3）", function()
    expect_expr_error("EXPRT_LEX_INVALID", "01", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "00.5", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "1.", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "1e", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "1e+", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "123abc", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "-0.5x", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "- x", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_LEX_INVALID", "a - 1", nil, { line = 1, col = 3, offset = 2 },
        "负号属数字字面量：a 后的 '- ' 不能成数字 → 词法错（无算术）")
end)

H.test("字符串错误：未闭合/裸换行（含 \\r）/未知转义 → EXPRT_LEX_INVALID，位置在出错字符（§3）", function()
    expect_expr_error("EXPRT_LEX_INVALID", "'abc", nil, { line = 1, col = 5, offset = 4 }, "未闭合：EOF 处")
    expect_expr_error("EXPRT_LEX_INVALID", "'ab\ncd'", nil, { line = 1, col = 4, offset = 3 }, "裸换行")
    expect_expr_error("EXPRT_LEX_INVALID", "'ab\rcd'", nil, { line = 1, col = 4, offset = 3 }, "\\r 同拒")
    expect_expr_error("EXPRT_LEX_INVALID", "'a\\qb'", nil, { line = 1, col = 3, offset = 2 }, "未知转义")
    expect_expr_error("EXPRT_LEX_INVALID", "'a\\", nil, { line = 1, col = 3, offset = 2 }, "转义后 EOF")
end)

H.test("数字字面量必须有限：上溢 inf → EXPRT_VALUE_INVALID（§3/§9.3）", function()
    H.truthy(tonumber("1e999") == math.huge, "前置：宿主 tonumber('1e999') 应为 inf")
    local err = expect_expr_error("EXPRT_VALUE_INVALID", "1e999", nil, { line = 1, col = 1, offset = 0 })
    H.truthy(string.find(err.message, "1e999", 1, true) ~= nil, "消息应含字面量原文：" .. err.message)
    H.truthy(parse_ok("1e-999") ~= nil, "下溢为 0 仍为有限数，可用")
    H.eq(0, parse_ok("1e-999").value, "下溢值")
end)

H.test("pos 以 UTF-8 字节计：字符串字面量与 col/offset 的字节一致性（§4/§A 取舍）", function()
    local node = parse_ok("s == '北'")
    H.eq("literal", node.right.kind)
    H.eq(5, node.right.pos.offset, "'北' 起始为第 5 字节（引号前 5 字节）")
    H.eq(6, node.right.pos.col)
    H.eq("北", node.right.value, "字节串原样保留")
end)

------------------------------------------------------------------
-- ③ 语法错误（EXPRT_SYNTAX_INVALID）
------------------------------------------------------------------

H.test("表达式完整后多余内容 → EXPRT_SYNTAX_INVALID，位置在多余 token（§3）", function()
    expect_expr_error("EXPRT_SYNTAX_INVALID", "a b", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "a )", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "f(1)(2)", nil, { line = 1, col = 5, offset = 4 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "(f)(1)", nil, { line = 1, col = 4, offset = 3 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "true(x)", nil, { line = 1, col = 5, offset = 4 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "1 2", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "'a''b'", nil, { line = 1, col = 4, offset = 3 })
end)

H.test("空源与意外结束 → EXPRT_SYNTAX_INVALID（EOF 位置）", function()
    expect_expr_error("EXPRT_SYNTAX_INVALID", "", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "   ", nil, { line = 1, col = 4, offset = 3 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "\t\t", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "a and", nil, { line = 1, col = 6, offset = 5 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "not", nil, { line = 1, col = 4, offset = 3 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "f(", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "f(1,", nil, { line = 1, col = 5, offset = 4 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "(a", nil, { line = 1, col = 3, offset = 2 })
end)

H.test("调用与括号的位置错误及关键字起点 → EXPRT_SYNTAX_INVALID", function()
    expect_expr_error("EXPRT_SYNTAX_INVALID", "(a, b)", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "f(,)", nil, { line = 1, col = 3, offset = 2 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "f(a,)", nil, { line = 1, col = 5, offset = 4 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "and a", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "or a", nil, { line = 1, col = 1, offset = 0 })
    expect_expr_error("EXPRT_SYNTAX_INVALID", "not )", nil, { line = 1, col = 5, offset = 4 })
end)

H.test("多行 pos：仅 \\n 计行号，\\r 只作空白；col/offset 字节连续（§3/§A）", function()
    local node = parse_ok("a and\n  b")
    H.eq("binary", node.kind)
    H.eq("and", node.op)
    H.eq(1, node.pos.line)
    H.eq(3, node.pos.col)
    H.eq(2, node.pos.offset)
    H.eq("var", node.right.kind)
    H.eq(2, node.right.pos.line, "换行后行号 +1")
    H.eq(3, node.right.pos.col)
    H.eq(8, node.right.pos.offset)
    local cr = parse_ok("a\r\nand b")
    H.eq("binary", cr.kind)
    H.eq(2, cr.pos.line, "\\r 不计行号，\\n 计行号")
    H.eq(1, cr.pos.col)
    H.eq(3, cr.pos.offset)
end)

------------------------------------------------------------------
-- ④ 限制触发（EXPRT_SOURCE_LENGTH / EXPRT_LIMIT_EXCEEDED）
------------------------------------------------------------------

H.test("源长限制：超限 → EXPRT_SOURCE_LENGTH（先于词法），恰上限可用；默认 4096（§5）", function()
    expect_expr_error("EXPRT_SOURCE_LENGTH", "a and abc", { max_source_length = 8 },
        { line = 1, col = 1, offset = 0 })
    H.truthy(parse_ok("a and a", { max_source_length = 8 }) ~= nil, "恰 8 字节可用")
    expect_expr_error("EXPRT_SOURCE_LENGTH", "@@@@@@@@@", { max_source_length = 8 }, nil,
        "源长先于词法：非法字符源也报源长")
    local ok_src = "true" .. string.rep(" ", 4092)
    H.eq(4096, #ok_src, "构造默认上限源")
    H.truthy(parse_ok(ok_src) ~= nil, "默认上限恰 4096 字节可用")
    local bad_src = ok_src .. " "
    H.eq(4097, #bad_src)
    local err = expect_expr_error("EXPRT_SOURCE_LENGTH", bad_src)
    H.truthy(string.find(err.message, "4097", 1, true) ~= nil, "消息应含实际长度 4097：" .. err.message)
    H.truthy(string.find(err.message, "4096", 1, true) ~= nil, "消息应含上限 4096：" .. err.message)
end)

H.test("深度限制：AST 嵌套层计数，默认上限 64；63 个 not 恰可用、64 个超限（§5/§9.8）", function()
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", "not not a", { max_depth = 2 },
        { line = 1, col = 9, offset = 8 }, "超限节点为最深层的变量 a")
    local ok_chain = string.rep("not ", 63) .. "a"
    local bad_chain = string.rep("not ", 64) .. "a"
    H.truthy(parse_ok(ok_chain) ~= nil, "63 个 not → 深度 64 恰等于上限，可用")
    local err = expect_expr_error("EXPRT_LIMIT_EXCEEDED", bad_chain)
    H.truthy(string.find(err.message, "65", 1, true) ~= nil, "消息应含实际深度 65：" .. err.message)
    H.truthy(string.find(err.message, "64", 1, true) ~= nil, "消息应含上限 64：" .. err.message)
    H.eq(256, err.location.offset, "超限节点为最深层的变量 a（offset 256）")
end)

H.test("节点限制：AST 节点总数计数，默认上限 256；255 恰可用、257 超限（§5/§9.8）", function()
    expect_expr_error("EXPRT_LIMIT_EXCEEDED", "a and b and c", { max_nodes = 3 },
        { line = 1, col = 13, offset = 12 }, "第 4 个节点是 var c")
    H.truthy(parse_ok("a and b", { max_nodes = 3 }) ~= nil, "恰 3 节点可用")
    -- 边界须用平衡树构造：左结合链深度=叶子数，128 叶链必先触深度上限 64（§A 取舍 4）。
    local function balanced_and(leaves)
        local level = {}
        for i = 1, leaves do
            level[i] = "a"
        end
        while #level > 1 do
            local next_level = {}
            for i = 1, #level - 1, 2 do
                next_level[#next_level + 1] = "(" .. level[i] .. " and " .. level[i + 1] .. ")"
            end
            if #level % 2 == 1 then
                next_level[#next_level] = "(" .. level[#level] .. " and " .. next_level[#next_level] .. ")"
            end
            level = next_level
        end
        return level[1]
    end
    local ok_src = balanced_and(128) -- 128 叶 + 127 binary = 255 节点，深度 8
    H.truthy(#ok_src < 4096, "边界源仍在默认源长内")
    H.truthy(parse_ok(ok_src) ~= nil, "平衡树 255 节点恰可用")
    local bad_src = ok_src .. " and true" -- +1 literal +1 binary = 257 节点
    local err = expect_expr_error("EXPRT_LIMIT_EXCEEDED", bad_src)
    H.truthy(string.find(err.message, "257", 1, true) ~= nil, "消息应含实际节点数 257：" .. err.message)
    H.truthy(string.find(err.message, "256", 1, true) ~= nil, "消息应含上限 256：" .. err.message)
end)

H.test("限制优先序：同时超节点与深度时报节点（解析构造序先到先报，§A 取舍）", function()
    local err = expect_expr_error("EXPRT_LIMIT_EXCEEDED", string.rep("a and ", 128) .. "a")
    H.truthy(string.find(err.message, "节点数", 1, true) ~= nil, "应报节点数：" .. err.message)
end)

------------------------------------------------------------------
-- ⑤ options 形状与 location.source（§5/§7）
------------------------------------------------------------------

H.test("options 形状：非 table / 限制非正整数 / source 非字符串 → EXPRT_VALUE_INVALID（§5/§9.8）", function()
    expect_expr_error("EXPRT_VALUE_INVALID", "a", { max_depth = 0 })
    expect_expr_error("EXPRT_VALUE_INVALID", "a", { max_depth = 1.5 })
    expect_expr_error("EXPRT_VALUE_INVALID", "a", { max_depth = "x" })
    expect_expr_error("EXPRT_VALUE_INVALID", "a", { max_nodes = 0 })
    expect_expr_error("EXPRT_VALUE_INVALID", "a", { max_source_length = 0 })
    expect_expr_error("EXPRT_VALUE_INVALID", "a", { max_eval_steps = 0 })
    expect_expr_error("EXPRT_VALUE_INVALID", "a", { max_eval_steps = 2.5 })
    expect_expr_error("EXPRT_VALUE_INVALID", "a", "not-a-table")
    expect_expr_error("EXPRT_VALUE_INVALID", "a", { source = 42 })
    expect_expr_error("EXPRT_VALUE_INVALID", 42)
    expect_expr_error("EXPRT_VALUE_INVALID", nil)
    H.truthy(parse_ok("a") ~= nil, "options 缺省可省（§5）")
end)

H.test("location.source：缺省 'expr'，options.source 覆写（§7）", function()
    local e1 = expect_expr_error("EXPRT_LEX_INVALID", "=")
    H.eq("expr", e1.location.source, "缺省源标识")
    local e2 = expect_expr_error("EXPRT_LEX_INVALID", "=", { source = "story-1" })
    H.eq("story-1", e2.location.source, "覆写源标识")
    local e3 = expect_expr_error("EXPRT_LEX_INVALID", "=", { source = "" })
    H.eq("", e3.location.source, "空字符串源标识原样保留（合同未禁止）")
end)

H.test("纯度：parse 不改写 options、两次解析节点独立、未知 options 键忽略（§5 不写状态）", function()
    local opts = { source = "purity", max_nodes = 16 }
    local before = "source=" .. tostring(opts.source) .. ",max_nodes=" .. tostring(opts.max_nodes)
    local a1 = parse_ok("a and b", opts)
    local a2 = parse_ok("a and b", opts)
    H.eq(before, "source=" .. tostring(opts.source) .. ",max_nodes=" .. tostring(opts.max_nodes),
        "options 不被改写")
    H.truthy(a1 ~= a2, "两次解析返回不同根表")
    H.truthy(a1.left ~= a2.left, "子节点亦独立")
    H.truthy(parse_ok("a", { future_key = true }) ~= nil, "未知 options 键忽略不报错（§A 取舍）")
end)

------------------------------------------------------------------
-- ⑥ §8 静态守卫（本文件级：parser 自身；三文件全集归集成端到端）
------------------------------------------------------------------

H.test("§8 静态守卫：parser.lua 不含字符串编译执行/文件执行标识；外部模块依赖仅允许 kernel.util", function()
    local src = read_file("kernel/common/expr/parser.lua")
    for _, banned in ipairs({ "loadstring", "load(", "dofile" }) do
        H.truthy(string.find(src, banned, 1, true) == nil,
            "parser.lua 不应含标识 '" .. banned .. "'（合同 §8）")
    end
    local at = 1
    while true do
        local s, e = string.find(src, "require", at, true)
        if s == nil then
            break
        end
        local seg = src:sub(e + 1, e + 40)
        H.truthy(string.find(seg, '"kernel%.util"', 1, false) ~= nil
            or string.find(seg, "'kernel%.util'", 1, false) ~= nil,
            "parser.lua 的外部模块依赖仅允许 kernel.util（合同 §10）")
        at = e + 1
    end
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-EXPR-PARSER PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
