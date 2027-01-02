-- tests/test_expr_evaluator.lua -- 表达式求值器专测（expression-contract.md 任务 B）。
-- 输入全部按合同 §4 AST 字面量自建（手工构造节点表，不经解析器文件）；只依赖
-- kernel.common.expr.evaluator 与 tests.helpers。
-- 覆盖：§8 静态守卫（evaluator.lua 源码扫描）/ 严格三型 / and-or 短路（右节点访问数=0
-- 双证：max_eval_steps 边界 + 右谓词零调用）/ ==/!= 跨型抛错 / 序比较仅 number /
-- 谓词恒布尔 / 未知变量·谓词·arity / 步数与深度限制 / NaN-Inf 求值前与每步拒绝 /
-- env·options 形态与 AST 形态非法 / 宿主回调异常保留 / location·source / 组合场景。
-- 独立定向运行（不接入 run_tests.lua：ask 限定不改公共入口，接线归集成者；尾守卫同族
-- 先例 tests/test_inventory_bounds.lua）：
--   python -I scripts/run_tests.py 之外可单独经 lupa lua51 dofile 本文件。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local evaluator = require("kernel.common.expr.evaluator")

H.current_file = "tests/test_expr_evaluator.lua"

------------------------------------------------------------------
-- §4 AST 字面量构造助手（冻结形状；不经解析器）
------------------------------------------------------------------

local function P(line, col, offset)
    return { line = line, col = col, offset = offset or 0 }
end

local function lit(value, line, col)
    return { kind = "literal", value = value, pos = P(line or 1, col or 1) }
end

local function varn(name, line, col, offset)
    return { kind = "var", name = name, pos = P(line or 1, col or 1, offset) }
end

local function calln(name, args, line, col)
    return { kind = "call", name = name, args = args or {}, pos = P(line or 1, col or 1) }
end

local function notn(operand, line, col)
    return { kind = "unary", op = "not", operand = operand, pos = P(line or 1, col or 1) }
end

local function bin(op, left, right, line, col)
    return { kind = "binary", op = op, left = left, right = right, pos = P(line or 1, col or 1) }
end

-- n 层 not 嵌套包裹（深度用例）
local function wrap_not(n, node)
    for _ = 1, n do
        node = notn(node)
    end
    return node
end

------------------------------------------------------------------
-- 断言助手：§7 要求 code 与 location 字段同时核对
------------------------------------------------------------------

local function expr_fail(code, fn, ...)
    local err = H.expect_error_code(code, fn, ...)
    H.truthy(type(err.location) == "table",
        "错误应含 location 表（合同 §7）：code=" .. code .. " message=" .. tostring(err.message))
    H.truthy(type(err.location.source) == "string", "location.source 应为字符串")
    H.eq("number", type(err.location.line), "location.line 应为 number")
    H.eq("number", type(err.location.col), "location.col 应为 number")
    H.eq("number", type(err.location.offset), "location.offset 应为 number")
    H.truthy(type(err.message) == "string" and #err.message > 0, "message 应为非空字符串")
    return err
end

local function msg_has(err, substr, where)
    H.truthy(string.find(err.message, substr, 1, true) ~= nil,
        (where or "message") .. " 应含「" .. substr .. "」：" .. err.message)
end

------------------------------------------------------------------
-- ① §8 静态守卫：evaluator.lua 源码不含动态执行通道标识
--    （集成端 test_expr_integration.lua 会对三文件做同类扫描，此处先行自查本任务产物）
------------------------------------------------------------------

H.test("§8 静态守卫：evaluator.lua 源码不含动态执行通道标识", function()
    local file = io.open(ROOT .. "/kernel/common/expr/evaluator.lua", "r")
    H.truthy(file ~= nil, "应能读取 kernel/common/expr/evaluator.lua")
    local text = file:read("*a")
    file:close()
    H.truthy(#text > 0, "evaluator.lua 不应为空")
    for _, token in ipairs({ "loadstring", "load(", "dofile", "require" }) do
        H.truthy(string.find(text, token, 1, true) == nil,
            "evaluator.lua 不应包含标识「" .. token .. "」（合同 §8）")
    end
end)

------------------------------------------------------------------
-- ② 冒烟：字面量 / not / 同型 ==、!= / 序比较，返回恒 boolean
------------------------------------------------------------------

H.test("冒烟：字面量/not/同型==/!=/序比较与 boolean 返回类型", function()
    H.eq(true, evaluator.evaluate(lit(true)), "lit true")
    H.eq(false, evaluator.evaluate(lit(false)), "lit false")
    H.eq(true, evaluator.evaluate(notn(lit(false))), "not false")
    H.eq(false, evaluator.evaluate(notn(notn(lit(false)))), "not not false")
    H.eq(true, evaluator.evaluate(bin("==", lit(1), lit(1))), "1==1")
    H.eq(true, evaluator.evaluate(bin("==", lit(1), lit(1.0))), "1==1.0")
    H.eq(false, evaluator.evaluate(bin("==", lit("a"), lit("b"))), "a==b")
    H.eq(true, evaluator.evaluate(bin("!=", lit("a"), lit("b"))), "a!=b")
    H.eq(true, evaluator.evaluate(bin("!=", lit(false), lit(true))), "false!=true")
    H.eq(true, evaluator.evaluate(bin("==", lit(true), lit(true))), "true==true")
    H.eq(true, evaluator.evaluate(bin(">", lit(2), lit(1))), "2>1")
    H.eq(false, evaluator.evaluate(bin("<", lit(2), lit(1))), "2<1")
    H.eq(true, evaluator.evaluate(bin(">=", lit(2), lit(2))), "2>=2")
    H.eq(true, evaluator.evaluate(bin("<=", lit(1.5), lit(2))), "1.5<=2")
    H.eq("boolean", type(evaluator.evaluate(bin("and", lit(true), lit(false)))),
        "返回类型恒 boolean")
end)

------------------------------------------------------------------
-- ③ 严格三型：0/空串/nil 不再「为真」，操作数非布尔即 TYPE_MISMATCH
------------------------------------------------------------------

H.test("严格三型：0/空串/nil 不再「为真」，操作数非布尔即 TYPE_MISMATCH", function()
    -- and/or/not 操作数必须 boolean（对齐 StoryRunner.cs:224-243 RequireBoolean）
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("and", lit(1), lit(true)))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("and", lit(""), lit(true)))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("and", lit(true), lit(0)))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("and", lit(true), lit("")))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("or", lit(0), lit(true)))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, notn(lit(0)))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, notn(lit("")))
    -- 短路前先校验左操作数类型（合同 §9.4 / C# :237 同序）：
    -- 左为 0 时右子树根本不该被访问（未知变量错误不得抢先）
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("and", lit(0), varn("missing")))
    -- nil 一律按未知变量处理（§6）：不落 Lua falsy 语义
    expr_fail("EXPRT_VAR_UNKNOWN", evaluator.evaluate, bin("and", varn("missing"), lit(true)))
    -- 字面量 nil 非法（§4 value ∈ 三型）
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(nil))
end)

------------------------------------------------------------------
-- ④ ==/!=：跨型抛 TYPE_MISMATCH（不返 false，对齐 StoryRunner.cs:254-256）
------------------------------------------------------------------

H.test("==/!=：跨型抛 TYPE_MISMATCH（不返 false）；message 含两侧类型", function()
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("==", lit(1), lit("1")))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("!=", lit(1), lit("1")))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("==", lit("a"), lit(true)))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("!=", lit(true), lit(1)))
    local err = expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("==", lit(1), lit("x")))
    msg_has(err, "number", "message 含左类型")
    msg_has(err, "string", "message 含右类型")
end)

------------------------------------------------------------------
-- ⑤ 序比较：仅 number（对齐 StoryRunner.cs:266-268）
------------------------------------------------------------------

H.test("序比较：仅 number 支持，字符串/布尔/混型抛 TYPE_MISMATCH", function()
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin(">", lit("a"), lit("b")))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("<", lit(true), lit(false)))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin(">=", lit(false), lit(false)))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin("<=", lit(1), lit("2")))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, bin(">", lit("a"), lit(1)))
end)

------------------------------------------------------------------
-- ⑥ 谓词恒布尔（对齐 StoryRunner.cs:222 FromBoolean）
------------------------------------------------------------------

H.test("谓词恒布尔：返回非 boolean 抛 TYPE_MISMATCH；boolean 返回按值生效", function()
    local env = { predicates = {
        yes = function() return true end,
        no = function() return false end,
        ret1 = function() return 1 end,
        retnil = function() return nil end,
        retstr = function() return "x" end,
        rettable = function() return {} end,
    } }
    H.eq(true, evaluator.evaluate(calln("yes"), env), "谓词 true")
    H.eq(false, evaluator.evaluate(calln("no"), env), "谓词 false")
    H.eq(true, evaluator.evaluate(notn(calln("no")), env), "not 谓词 false")
    H.eq(false, evaluator.evaluate(bin("and", calln("yes"), calln("no")), env),
        "and 中谓词 false 生效")
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, calln("ret1"), env)
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, calln("retnil"), env)
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, calln("retstr"), env)
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, calln("rettable"), env)
    local err = expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, calln("ret1"), env)
    msg_has(err, "ret1", "message 含谓词名")
    msg_has(err, "number", "message 含实际类型")
end)

------------------------------------------------------------------
-- ⑦ 谓词实参：按序求值、全表达式、序列表传参；首参出错即停且谓词不调用
------------------------------------------------------------------

H.test("谓词实参：按序求值、全表达式、序列表传参；首参出错即停且谓词不调用", function()
    local seen = {}
    local env = {
        predicates = {
            f = function(args) seen[#seen + 1] = args; return true end,
            spy = function() seen[#seen + 1] = "spy"; return true end,
        },
    }
    -- 实参为全表达式：==(1,1) 求值为 boolean true 传入（运行时语义超集，合同 §6）
    H.eq(true, evaluator.evaluate(calln("f", { bin("==", lit(1), lit(1)) }), env),
        "全表达式实参")
    H.eq(1, #seen, "谓词调用一次")
    H.eq(1, #seen[1], "实参个数")
    H.eq(true, seen[1][1], "实参值（boolean）")
    -- 多实参按序、三型齐备
    evaluator.evaluate(calln("f", { lit(1), lit("a"), lit(true) }), env)
    H.eq(3, #seen[2], "三实参")
    H.eq(1, seen[2][1], "实参1")
    H.eq("a", seen[2][2], "实参2")
    H.eq(true, seen[2][3], "实参3")
    -- 首参出错（未知变量）即停：第二参谓词不调用
    local err = expr_fail("EXPRT_VAR_UNKNOWN", evaluator.evaluate,
        calln("f", { varn("missing"), calln("spy") }), env)
    msg_has(err, "missing", "message 含变量名")
    H.eq(2, #seen, "出错后无新谓词调用（spy 未被调用）")
end)

------------------------------------------------------------------
-- ⑧ 变量：表/函数两形态；未知（nil/缺失）→ EXPRT_VAR_UNKNOWN；getter 收到变量名
------------------------------------------------------------------

H.test("变量：表/函数两形态取值；未知（nil/缺失）→ EXPRT_VAR_UNKNOWN；getter 收到名字", function()
    local env_table = { variables = { flag = true, hp = 3, name = "x" } }
    H.eq(true, evaluator.evaluate(varn("flag"), env_table), "表形态 boolean（false 亦可作顶层）")
    H.eq(true, evaluator.evaluate(bin("==", varn("hp"), lit(3)), env_table), "表形态 number")
    H.eq(true, evaluator.evaluate(bin("==", varn("name"), lit("x")), env_table), "表形态 string")
    H.eq(false, evaluator.evaluate(varn("flag2"),
        { variables = { flag2 = false } }), "false 值非 nil：合法 boolean 顶层")
    local names = {}
    local env_fn = { variables = function(n) names[#names + 1] = n; return 3 end }
    H.eq(true, evaluator.evaluate(bin("==", varn("hp"), lit(3)), env_fn), "函数形态 number")
    H.eq("hp", names[1], "getter 收到变量名字符串")
    expr_fail("EXPRT_VAR_UNKNOWN", evaluator.evaluate, varn("nope"), env_table)
    expr_fail("EXPRT_VAR_UNKNOWN", evaluator.evaluate, varn("nope"),
        { variables = function() return nil end })
    local err = expr_fail("EXPRT_VAR_UNKNOWN", evaluator.evaluate, varn("nope"), env_table)
    msg_has(err, "nope", "message 含变量名")
end)

------------------------------------------------------------------
-- ⑨ 谓词：未知名 → EXPRT_PRED_UNKNOWN；注册值非函数 → EXPRT_VALUE_INVALID
------------------------------------------------------------------

H.test("谓词：未知名 → EXPRT_PRED_UNKNOWN；注册值非函数 → EXPRT_VALUE_INVALID", function()
    expr_fail("EXPRT_PRED_UNKNOWN", evaluator.evaluate, calln("f"), { predicates = {} })
    local err = expr_fail("EXPRT_PRED_UNKNOWN", evaluator.evaluate, calln("f"))
    msg_has(err, "f", "message 含谓词名")
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, calln("f"),
        { predicates = { f = 42 } })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, calln("f"),
        { predicates = { f = "notfn" } })
end)

------------------------------------------------------------------
-- ⑩ arity：提供 arity 表时个数不符 → EXPRT_ARITY；恰等/零参通过；未提供不查；
--    arity 校验先于实参求值（对齐 C# 编译期 ValidateInvocation 先于运行时）
------------------------------------------------------------------

H.test("arity：个数不符 → EXPRT_ARITY；恰等/零参通过；未提供不查；先于实参求值", function()
    local env = { predicates = { f = function() return true end }, arity = { f = 2 } }
    expr_fail("EXPRT_ARITY", evaluator.evaluate, calln("f", { lit(1) }), env)
    expr_fail("EXPRT_ARITY", evaluator.evaluate, calln("f", { lit(1), lit(2), lit(3) }), env)
    H.eq(true, evaluator.evaluate(calln("f", { lit(1), lit(2) }), env), "恰等 arity 通过")
    local err = expr_fail("EXPRT_ARITY", evaluator.evaluate, calln("f", { lit(1) }), env)
    msg_has(err, "预期 2", "message 含预期个数")
    msg_has(err, "实际 1", "message 含实际个数")
    local env0 = { predicates = { z = function() return true end }, arity = { z = 0 } }
    H.eq(true, evaluator.evaluate(calln("z"), env0), "零参谓词 arity=0 通过")
    expr_fail("EXPRT_ARITY", evaluator.evaluate, calln("z", { lit(1) }), env0)
    H.eq(true, evaluator.evaluate(calln("f", { lit(1), lit(2), lit(3), lit(4) }),
        { predicates = { f = function() return true end } }), "无 arity 表不查个数")
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, calln("f", { lit(1) }),
        { predicates = { f = function() return true end }, arity = { f = "2" } })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, calln("f", { lit(1) }),
        { predicates = { f = function() return true end }, arity = { f = -1 } })
    expr_fail("EXPRT_ARITY", evaluator.evaluate,
        calln("f", { varn("missing") }), env)
end)

------------------------------------------------------------------
-- ⑪ 短路（对齐 StoryRunner.cs:237-238）：and 左假 / or 左真不评右。
--    右节点访问数=0 双证：
--    (a) 右谓词零调用；(b) dead 右子树 41 节点（40 层 not + 字面量，整树 43 节点），
--        max_eval_steps=2 只容 and 节点与左字面量两次访问 → 通过即证右子树访问数恰为 0
--        （若右子树任一节点被访问，步数 ≥3 必超限）；对照 max_eval_steps=1 → 超限，
--        证明左链确实被计步 2 次。
------------------------------------------------------------------

H.test("短路：and 左假 / or 左真不评右——右谓词零调用 + max_eval_steps=2 计测访问数=0", function()
    local calls = 0
    local env = { predicates = { spy = function() calls = calls + 1; return true end } }
    H.eq(false, evaluator.evaluate(bin("and", lit(false), calln("spy")), env), "and 左假短路")
    H.eq(true, evaluator.evaluate(bin("or", lit(true), calln("spy")), env), "or 左真短路")
    H.eq(0, calls, "右谓词零调用")
    H.eq(false, evaluator.evaluate(bin("and", lit(false), varn("missing")), env),
        "and 短路不取右变量（无 VAR_UNKNOWN）")
    H.eq(true, evaluator.evaluate(bin("or", lit(true), varn("missing")), env),
        "or 短路不取右变量（无 VAR_UNKNOWN）")
    local dead = wrap_not(40, lit(true))
    local ast = bin("and", lit(false), dead)
    H.eq(false, evaluator.evaluate(ast, env, { max_eval_steps = 2 }),
        "max_eval_steps=2：仅左链 2 步，右子树 41 节点零访问")
    expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, ast, env, { max_eval_steps = 1 })
end)

------------------------------------------------------------------
-- ⑫ 步数限制：全访树步数=节点数精确计测；超限 message 指明项与实际值
------------------------------------------------------------------

H.test("步数限制：全访树步数=节点数精确计测；超限 message 指明步数与实际值", function()
    -- 5 节点全访树：==(1) → and(2) → true(3) → true(4) → true(5)，无短路
    local ast = bin("==", bin("and", lit(true), lit(true)), lit(true))
    H.eq(true, evaluator.evaluate(ast, nil, { max_eval_steps = 5 }), "步数恰等 5 通过")
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, ast, nil,
        { max_eval_steps = 4 })
    msg_has(err, "步数", "message 指明步数项")
    msg_has(err, "实际 5", "message 含实际步数")
    msg_has(err, "预期 ≤4", "message 含上限")
end)

------------------------------------------------------------------
-- ⑬ 深度限制：缺省 64 边界（63 层 not 链=深度 64 通过 / 65 拒绝），location 为越限节点
------------------------------------------------------------------

H.test("深度限制：缺省 64 边界（63 层链通过 / 65 层拒绝），location 为越限节点", function()
    local ok_ast = wrap_not(63, lit(true, 1, 1))
    H.eq(false, evaluator.evaluate(ok_ast), "深度 64 恰等通过（not^63(true)=false）")
    local over_ast = wrap_not(64, lit(true, 9, 9))
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, over_ast)
    msg_has(err, "深度", "message 指明深度项")
    msg_has(err, "预期 ≤64", "message 含上限")
    msg_has(err, "实际 65", "message 含实际深度")
    H.eq(9, err.location.line, "location 为越限节点 line")
    H.eq(9, err.location.col, "location 为越限节点 col")
end)

------------------------------------------------------------------
-- ⑭ NaN/Inf 求值前拒绝：数字字面量逐一校验，死分支亦拒（静态值不依赖求值路径）
------------------------------------------------------------------

H.test("NaN/Inf 求值前拒绝：数字字面量逐一校验，死分支亦拒", function()
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(0 / 0))
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(math.huge))
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(-math.huge))
    local err = expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(0 / 0, 4, 5))
    msg_has(err, "有限数", "message 指明须有限数")
    msg_has(err, "NaN", "message 含实际值 NaN")
    H.eq(4, err.location.line, "location 为字面量节点 line")
    H.eq(5, err.location.col, "location 为字面量节点 col")
    -- 死分支：and 左假使右 NaN 字面量不可达，仍在求值前拒绝
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate,
        bin("and", lit(false), lit(0 / 0)))
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate,
        bin("or", lit(true), lit(math.huge)))
end)

------------------------------------------------------------------
-- ⑮ NaN/Inf 每步边界：变量注入值逐一校验（含经谓词实参通道）
------------------------------------------------------------------

H.test("NaN/Inf 每步边界：变量注入值逐一校验，谓词实参通道亦拒", function()
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"),
        { variables = { x = 0 / 0 } })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"),
        { variables = { x = math.huge } })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"),
        { variables = { x = -math.huge } })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"),
        { variables = function() return math.huge end })
    local calls = 0
    local env = {
        variables = { x = math.huge },
        predicates = { f = function() calls = calls + 1; return true end },
    }
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, calln("f", { varn("x") }), env)
    H.eq(0, calls, "非法实参下谓词零调用")
end)

------------------------------------------------------------------
-- ⑯ 非法注入与非法 AST 形态：env/variables/predicates/arity 形态、变量值类型、
--    §4 形状违规 → EXPRT_VALUE_INVALID
------------------------------------------------------------------

H.test("非法注入与非法 AST 形态：env/变量值/arity/AST 形状违规 → EXPRT_VALUE_INVALID", function()
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), "not-a-table")
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"), { variables = 42 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"), { variables = "s" })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"), { variables = true })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, calln("f"), { predicates = "s" })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, calln("f"),
        { arity = 5, predicates = { f = function() return true end } })
    -- 变量值类型面检：table/function/thread（userdata 纯 Lua 无法构造，未测）
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"), { variables = { x = {} } })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"), { variables = { x = print } })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"),
        { variables = { x = coroutine.create(function() end) } })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, varn("x"),
        { variables = function() return {} end })
    -- §4 形状违规：未知 kind / 非法 op / 字段缺失
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, { kind = "bogus", pos = P(1, 1) })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, { kind = "var", name = 42, pos = P(1, 1) })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate,
        { kind = "call", name = "f", args = "x", pos = P(1, 1) })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate,
        { kind = "unary", op = "neg", operand = lit(true), pos = P(1, 1) })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, bin("xor", lit(1), lit(2)))
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate,
        { kind = "binary", op = "and", right = lit(true), pos = P(1, 1) })
end)

------------------------------------------------------------------
-- ⑰ options 形态：非表 / limit 非正整数 / source 非字符串 → EXPRT_VALUE_INVALID
------------------------------------------------------------------

H.test("options 形态：非表 / limit 非正整数 / source 非字符串 → EXPRT_VALUE_INVALID", function()
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, "x")
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, { max_eval_steps = 0 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, { max_eval_steps = -1 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, { max_eval_steps = 1.5 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, { max_eval_steps = "x" })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, { max_depth = 0 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, { max_nodes = 1.5 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, { max_source_length = 0 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), nil, { source = 42 })
    H.eq(true, evaluator.evaluate(lit(true), nil,
        { source = "s", max_eval_steps = 10, max_depth = 5, max_nodes = 5 }),
        "全合法 options 通过")
end)

------------------------------------------------------------------
-- ⑱ 顶层非布尔 → EXPRT_TYPE_MISMATCH（location 为根节点，§5）
------------------------------------------------------------------

H.test("顶层非布尔 → EXPRT_TYPE_MISMATCH（location 为根节点）", function()
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, lit("x"))
    expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, varn("s"),
        { variables = { s = "str" } })
    local err = expr_fail("EXPRT_TYPE_MISMATCH", evaluator.evaluate, lit(1, 7, 3))
    msg_has(err, "顶层", "message 指明顶层")
    msg_has(err, "boolean", "message 含预期类型")
    H.eq(7, err.location.line, "location 为根节点 line")
    H.eq(3, err.location.col, "location 为根节点 col")
    H.eq(false, evaluator.evaluate(bin("==", lit(1), lit(2))), "顶层 boolean 比较通过")
end)

------------------------------------------------------------------
-- ⑲ location/source：options.source 透传，缺省 expr，line/col/offset 对应节点 pos
------------------------------------------------------------------

H.test("location/source：options.source 透传，缺省 expr，line/col/offset 对应节点 pos", function()
    local ast = varn("missing", 3, 7, 20)
    local err = expr_fail("EXPRT_VAR_UNKNOWN", evaluator.evaluate, ast, nil,
        { source = "story#1" })
    H.eq("story#1", err.location.source, "options.source 透传")
    H.eq(3, err.location.line, "line 取节点 pos")
    H.eq(7, err.location.col, "col 取节点 pos")
    H.eq(20, err.location.offset, "offset 取节点 pos")
    local err2 = expr_fail("EXPRT_VAR_UNKNOWN", evaluator.evaluate, ast)
    H.eq("expr", err2.location.source, "缺省 source 为 expr")
end)

------------------------------------------------------------------
-- ⑳ 宿主回调异常保留：谓词与 variables 函数抛错原样传播（不吞不包装）
------------------------------------------------------------------

H.test("宿主回调异常保留：谓词与 variables 函数抛错原样传播（不吞不包装）", function()
    local ok, e = pcall(evaluator.evaluate, calln("boom"),
        { predicates = { boom = function() error("host-boom") end } })
    H.falsy(ok, "谓词抛错应传播")
    H.eq("string", type(e), "异常原样（字符串，非包装表）")
    H.truthy(string.find(tostring(e), "host-boom", 1, true) ~= nil,
        "异常内容保留：" .. tostring(e))
    local ok2, e2 = pcall(evaluator.evaluate, varn("v"),
        { variables = function() error("var-boom") end })
    H.falsy(ok2, "variables 函数抛错应传播")
    H.truthy(string.find(tostring(e2), "var-boom", 1, true) ~= nil,
        "异常内容保留：" .. tostring(e2))
end)

------------------------------------------------------------------
-- ㉑ env 缺省：nil env → variables/predicates 缺省空表语义
------------------------------------------------------------------

H.test("env 缺省：nil env → variables/predicates 缺省空（未知即错）", function()
    expr_fail("EXPRT_VAR_UNKNOWN", evaluator.evaluate, varn("x"))
    expr_fail("EXPRT_PRED_UNKNOWN", evaluator.evaluate, calln("f"))
    H.eq(true, evaluator.evaluate(lit(true)), "缺省 env 纯字面量可用")
    expr_fail("EXPRT_PRED_UNKNOWN", evaluator.evaluate, calln("f"),
        { variables = { x = 1 } })
end)

------------------------------------------------------------------
-- ㉒ 组合场景：嵌套 and/or/==/谓词/变量短路组合真值
------------------------------------------------------------------

H.test("组合场景：嵌套 and/or/==/谓词/变量短路组合真值", function()
    local calls = 0
    local function env_with(a, b)
        return {
            variables = { a = a, b = b },
            predicates = { p = function() calls = calls + 1; return true end },
        }
    end
    local ast = bin("and",
        bin("or", varn("a"), calln("p")),
        bin("==", varn("b"), lit("x")))
    calls = 0
    H.eq(true, evaluator.evaluate(ast, env_with(true, "x")), "or 左真短路 + and 全真")
    H.eq(0, calls, "or 短路下 p 零调用")
    calls = 0
    H.eq(false, evaluator.evaluate(ast, env_with(false, "y")), "or 调 p 补真、== 假")
    H.eq(1, calls, "p 恰调用一次")
    calls = 0
    H.eq(false, evaluator.evaluate(ast, env_with(true, "y")), "or 短路、== 假")
    H.eq(0, calls, "p 零调用")
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-EXPR-EVALUATOR PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
