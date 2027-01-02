-- tests/test_expr_scan_budget.lua -- 预扫预算批专项（2026-11-22：scan_ast DAG 安全重写的
-- 工作上界与语义分工锁定；合同 .zcode/expression-contract.md §C 修订记录）。
--
-- 定位（本批缺陷与修法，证据均为本会话实跑）：
--   缺陷：旧 scan_ast 按"根→叶路径"逐条枚举子树（无 visited 集），共享子树 DAG 按路径
--   重复枚举——K 层菱形共享产生 2^K 条路径；且预扫不受 max_eval_steps 约束。修复前
--   小构造实探（lupa Lua 5.1，evaluator.lua 旧版，max_eval_steps=1 完全不设防）：
--     21 节点 d=20（2^20 条路径）→ 1.030s；23 节点 d=22 → 4.061s（每加深 2 层 ≈4 倍，
--   指数确认）；d=24 按此外推为数十秒、缺省深度 64 量级为 2^64（挂起）。
--   修法：记忆化（每唯一节点一次局部校验，侧表记账不改写 AST）+ 灰/黑路径环检测
--   （环 → EXPRT_LIMIT_EXCEEDED，沿前批恶意 AST 交接锁定口径）+ 后序精确最大路径
--   深度 f[n]=1+max(f[子])（共享节点按最深到达路径计量）+ 独立预扫预算 max_scan_steps。
--   求值语义零改动：仍按实际访问计步、宿主回调结果不缓存（本文件锁定）。
--
-- 工作上界证明法（ask：用计数/可控探针，不以超时或微基准作断言）：
--   预扫计费单位 = 节点首次访问 +1 / 子边检视 +1 / 节点收尾计深 +1（深度定位回走的
--   子边检视亦计费）。成功路径总计费 W = 2U + E（U=唯一节点数，E=子边总数，对常规树
--   E=U-1 → W=3U-1）。本文件对每个构造断言 max_scan_steps = W 恰过 / = W-1 恰拒，
--   即实测预扫计费恰为 W——线性于唯一结构规模，与路径数 2^K 无关（精确计数证明，
--   非超时断言）；os.clock 仅作 <1s 软界佐证，硬界是计费边界。
--
-- 覆盖映射（ask 专项清单）：深共享 DAG 快速有界④⑤ / 环⑦ / 重复节点不同深度⑧ /
-- 死分支非法字面量⑨ / 低扫描预算④ / 恰预算②③④⑩⑭ / 求值预算④⑥⑩⑫ /
-- 宿主回调计数不缓存⑫ / 正常 parse 树兼容⑮ / 畸形 args⑪ / 巨大数组·超宽⑩ /
-- max_nodes 缺省放大⑭ / options 形状⑬ / AST 无污染⑯。
-- 独立定向运行（尾守卫同族先例；不依赖 runner 全局 READER 以外状态）：
--   python -I scripts/run_tests.py 之外可单独经 lupa lua51 dofile 本文件。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local evaluator = require("kernel.common.expr.evaluator")
local expr = require("kernel.common.expr")

H.current_file = "tests/test_expr_scan_budget.lua"

------------------------------------------------------------------
-- §4 AST 字面量构造助手（同 test_expr_evaluator.lua 冻结形状，不经解析器构造 DAG）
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

-- n 层 not 包裹
local function wrap_not(n, node)
    for _ = 1, n do
        node = notn(node)
    end
    return node
end

-- K 层菱形共享 DAG：n_K = and(n_{K-1}, n_{K-1})，n_0 = leaf（同一表共享引用）。
-- 唯一节点 U=K+1、子边 E=2K → 预扫计费 W=4K+2；旧算法路径枚举访问次数为 2^(K+1)-1。
local function diamond(k, leaf_value, op)
    local node = lit(leaf_value == nil and true or leaf_value)
    for _ = 1, k do
        node = bin(op or "and", node, node)
    end
    return node
end

-- 平衡 or 树（K 层）：节点 2^(K+1)-1、深度 K+1（解析器侧等价构造见 test_expr_integration
-- 限制六；此处手工建树以绕过解析 max_nodes，专测求值侧预算）。
local function ors(k)
    if k == 0 then
        return lit(true)
    end
    return bin("or", ors(k - 1), ors(k - 1))
end

------------------------------------------------------------------
-- 断言助手（§7：code 与 location 同时核对；message 子串核对）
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

local function msg_not_has(err, substr, where)
    H.truthy(string.find(err.message, substr, 1, true) == nil,
        (where or "message") .. " 不应含「" .. substr .. "」：" .. err.message)
end

------------------------------------------------------------------
-- ① §8 自足守卫：evaluator.lua 原文不含动态执行通道标识（本文件独立运行时先行自查）
------------------------------------------------------------------

H.test("§8 自足守卫：evaluator.lua 原文不含 loadstring/load(/dofile/require 标识", function()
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
-- ②③ 恰预算（精确计数证明的基础两档）：W = 2U + E
--   单节点 lit：U=1,E=0 → W=2；3 节点树：U=3,E=2 → W=8。
------------------------------------------------------------------

H.test("恰预算：单节点 W=2（max_scan_steps=1 拒 / =2 过），message 指明预扫项与实际值", function()
    expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, lit(true), {},
        { max_scan_steps = 1 })
    H.eq(true, evaluator.evaluate(lit(true), {}, { max_scan_steps = 2 }), "恰等 W=2 通过")
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, lit(true), {},
        { max_scan_steps = 1 })
    msg_has(err, "预扫", "message 指明预扫项")
    msg_has(err, "预期 ≤1", "message 含上限")
    msg_has(err, "实际 2", "message 含实际计费")
    msg_not_has(err, "求值步数", "预扫超限不应误报为求值步数")
end)

H.test("恰预算：3 节点树 W=2U+E=8（=7 拒 / =8 过）——子边检视与收尾计深逐单位计费", function()
    local ast = bin("and", lit(true), lit(true))
    expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, ast, {}, { max_scan_steps = 7 })
    H.eq(true, evaluator.evaluate(ast, {}, { max_scan_steps = 8 }), "恰等 W=8 通过")
end)

------------------------------------------------------------------
-- ④ 菱形共享 DAG 三档预算：k=20（U=21,E=40 → W=82；旧算法 2^21≈2M 次路径访问）
--   低预算（=10）快速拒 / 恰预算（=82）过、W-1（=81）拒 / 缺省 4096 放行；
--   eval 预算独立精确（短路左链实际访问 21 步：=20 拒 "实际 21" / =21 过）。
--   leaf=false 使求值沿左链短路（每层右子树零访问），求值线性、结果恒 false。
------------------------------------------------------------------

H.test("菱形 DAG k=20：低预算=10 快速拒 / 恰预算 W=82 过 / W-1=81 拒 / 缺省放行", function()
    local dag = diamond(20, false, "and")
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, dag, {},
        { max_scan_steps = 10 })
    msg_has(err, "预扫", "低预算拒时指明预扫项")
    expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, dag, {},
        { max_scan_steps = 81 })
    H.eq(false, evaluator.evaluate(dag, {}, { max_scan_steps = 82, max_eval_steps = 21 }),
        "恰等 W=82 通过（求值短路左链 21 步）")
    local err2 = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, dag, {},
        { max_scan_steps = 82, max_eval_steps = 20 })
    msg_has(err2, "求值步数", "求值超限指明步数项")
    msg_has(err2, "实际 21", "实际=左链访问数（共享右引用零访问）")
    msg_not_has(err2, "预扫", "求值步数超限不应误报为预扫")
    H.eq(false, evaluator.evaluate(dag, {}, {}),
        "缺省预算（预扫 4096 / 步数 1024）放行，结果 false")
end)

------------------------------------------------------------------
-- ⑤ 深共享 DAG 快速有界：k=30（2^30≈10.7 亿条路径；U=31,E=60 → W=122，
--   旧算法该规模为 2^31 次帧访问——不运行旧版复现挂起，以恰预算计数证明）。
------------------------------------------------------------------

H.test("深共享 DAG k=30：缺省预算毫秒级返回 false（os.clock<1s 软界；硬界=④⑭计费恰界）", function()
    local dag = diamond(30, false, "and")
    local t0 = os.clock()
    local v = evaluator.evaluate(dag, {}, {})
    local dt = os.clock() - t0
    H.eq(false, v, "短路左链求值结果 false")
    H.truthy(dt < 1.0, "深共享 DAG 应快速有界返回，实耗 " .. string.format("%.3f", dt) .. "s")
end)

------------------------------------------------------------------
-- ⑥ max_eval_steps=1 语义分工锁定（ask 缺陷原话）：预扫由自身预算约束（缺省 4096
--   放行 W=82），随后求值第 2 步被步数拦下——预扫不再因 max_eval_steps 小而豁免工作量
--   上界，也不因它小而误拒：两预算各管各段。
------------------------------------------------------------------

H.test("max_eval_steps=1：深共享 DAG 预扫放行（自身预算管预扫）、求值步数第 2 步拦下", function()
    local dag = diamond(20, false, "and")
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, dag, {},
        { max_eval_steps = 1 })
    msg_has(err, "求值步数", "失败应来自求值步数而非预扫")
    msg_has(err, "预期 ≤1", "message 含求值步数上限")
    msg_has(err, "实际 2", "实际=根+左孩子两次访问")
    msg_not_has(err, "预扫", "预扫已由自身预算放行，不应误报")
    -- 对照：缺省预扫预算下 max_eval_steps=1 的总工作量确定有界（82 计费 + 2 步）。
    -- 再对照：显式 max_scan_steps=1 时同一 DAG 在预扫即拒（两预算互不代替）。
    local err2 = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, dag, {},
        { max_eval_steps = 1, max_scan_steps = 1 })
    msg_has(err2, "预扫", "显式低扫描预算在预扫段即拒")
end)

------------------------------------------------------------------
-- ⑦ 环（五种形态 + max_depth 覆写）：灰节点回指 → EXPRT_LIMIT_EXCEEDED，
--   message 指明环；有界终止于第二次访问（不挂起、不指数）。code 沿前批
--   EXPRESSION-HANDOFF.md §7.2 恶意 AST 交接锁定口径（EXPRT_LIMIT_EXCEEDED）。
------------------------------------------------------------------

H.test("环：unary/binary 左右自引用 / 跨节点回边 / call args 自引用 / max_depth 覆写 → LIMIT(环)", function()
    local cyc = notn(lit(true))
    cyc.operand = cyc -- unary 自引用
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, cyc, {})
    msg_has(err, "环", "message 指明环")
    local cycL = bin("and", lit(true), lit(true))
    cycL.left = cycL -- binary 左自引用
    expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, cycL, {})
    local cycR = bin("or", lit(true), lit(true))
    cycR.right = cycR -- binary 右自引用
    expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, cycR, {})
    local a = bin("and", lit(true), lit(true))
    local b = notn(a) -- 跨节点回边：a → b → a
    a.left = b
    expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, a, {})
    local c = calln("f")
    c.args = { c } -- call args 自引用
    local calls = 0
    local errc = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, c,
        { predicates = { f = function()
            calls = calls + 1
            return true
        end } })
    msg_has(errc, "环", "call 环 message 指明环")
    H.eq(0, calls, "环在预扫即拒：谓词零调用（不进入求值段）")
    local cyc4 = notn(lit(true))
    cyc4.operand = cyc4
    local err4 = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, cyc4, {},
        { max_depth = 4 })
    msg_has(err4, "环", "覆写 max_depth 时环仍按环有界终止")
end)

------------------------------------------------------------------
-- ⑧ 重复节点在不同深度：共享子树按最深到达路径计量——不得因共享跳过更深路径校验。
--   X = not^3(true)（f=4）；跨父：root = and(X, not^58(X)) → f=1+max(4,62)=63：
--   max_depth=63 过（X 沿浅路径无碍） / =62 拒 "实际 63"（深路径仍被校验）。
--   同父双引用：and(X,X) → f=5：=5 过 / =4 拒 "实际 5"。
--   对照（防"记忆化即跳过"误修）：若共享节点被整体跳过，f(root)=5/浅值 → =62 档会漏拒。
------------------------------------------------------------------

H.test("重复节点不同深度：共享 X 浅引用+深引用，f 按最深路径计量（63/62 恰界拒过）", function()
    local x = wrap_not(3, lit(true)) -- f(X)=4，求值 false
    local root = bin("and", x, wrap_not(58, x)) -- 深路径 1+58+4=63
    H.eq(false, evaluator.evaluate(root, {}, { max_depth = 63 }),
        "max_depth=63 恰等通过（X=false 短路左链，结果 false）")
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, root, {},
        { max_depth = 62 })
    msg_has(err, "深度", "message 指明深度项")
    msg_has(err, "预期 ≤62", "message 含上限")
    msg_has(err, "实际 63", "实际=最深到达路径（共享 X 的深引用计入）")
    local root2 = bin("and", x, x) -- 同父双引用同一子节点
    H.eq(false, evaluator.evaluate(root2, {}, { max_depth = 5 }), "同父双引用 f=5 恰等通过")
    local err2 = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, root2, {},
        { max_depth = 4 })
    msg_has(err2, "实际 5", "同父双引用按最深路径计量")
end)

------------------------------------------------------------------
-- ⑨ 死分支非法字面量（共享形态）：NaN 字面量被两个死分支共享引用，求值路径不可达
--   仍必须在预扫拒（静态值不依赖求值路径；共享不跳过静态校验）。
------------------------------------------------------------------

H.test("死分支共享 NaN 字面量：两死分支引用同一 NaN 节点仍 → EXPRT_VALUE_INVALID", function()
    local nanlit = lit(0 / 0, 4, 5)
    local ast = bin("or",
        bin("and", lit(false), nanlit),
        bin("and", lit(false), nanlit))
    local err = expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, ast, {})
    msg_has(err, "有限数", "message 指明须有限数")
    msg_has(err, "NaN", "message 含实际值 NaN")
    H.eq(4, err.location.line, "location 为共享 NaN 节点 line")
    H.eq(5, err.location.col, "location 为共享 NaN 节点 col")
    -- Inf 同理（共享 + or 左真死分支）
    local inflit = lit(math.huge)
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate,
        bin("or", lit(true), inflit), {})
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate,
        bin("or", bin("and", lit(true), inflit), inflit), {})
end)

------------------------------------------------------------------
-- ⑩ 巨大数组/超宽结构：call 5000 实参（U=5001,E=5000 → W=15002）。
--   缺省预算：第 4097 个计费单位即拒（"预期 ≤4096，实际 4097"——确定性上界，
--   与数组总长无关的快速失败）；显式预算+步数放行：宿主收全 5000 实参；
--   求值恰步数 5001（=5000 拒 "实际 5001"、谓词零调用）。
------------------------------------------------------------------

H.test("巨大数组：call 5000 实参缺省预算快速拒（实际 4097）/ 显式预算放行传全参 / 求值恰步数", function()
    local args = {}
    for i = 1, 5000 do
        args[i] = lit(i)
    end
    local ast = calln("big", args)
    local seen = nil
    local calls = 0
    local env = { predicates = { big = function(a)
        calls = calls + 1
        seen = a
        return true
    end } }
    local t0 = os.clock()
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, ast, env, {})
    local dt = os.clock() - t0
    msg_has(err, "预扫", "超宽结构缺省预算在预扫拒")
    msg_has(err, "预期 ≤4096", "message 含缺省上限")
    msg_has(err, "实际 4097", "实际=第 4097 个计费单位（确定上界）")
    H.truthy(dt < 1.0, "缺省预算下超宽结构应快速失败，实耗 " .. string.format("%.3f", dt) .. "s")
    H.eq(0, calls, "预扫拒后谓词零调用")
    H.eq(true, evaluator.evaluate(ast, env,
        { max_scan_steps = 15002, max_eval_steps = 5001 }), "显式预算+步数放行")
    H.eq(1, calls, "谓词恰调用一次")
    H.eq(5000, #seen, "宿主收全 5000 实参")
    H.eq(5000, seen[5000], "末位实参按序")
    local err2 = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, ast, env,
        { max_scan_steps = 15002, max_eval_steps = 5000 })
    msg_has(err2, "求值步数", "求值恰步数边界")
    msg_has(err2, "实际 5001", "实际=call+5000 实参访问")
    H.eq(1, calls, "步数拒时谓词不被再调用（此前的调用计数不受影响）")
end)

------------------------------------------------------------------
-- ⑪ 畸形 args：共享合法节点夹非节点表 → 按位置报 §4 形状错（消息与旧实现一致）。
------------------------------------------------------------------

H.test("畸形 args：共享合法节点夹非节点表 → call.args[2] 形状错", function()
    local good = lit(true)
    local ast = calln("f", { good, "garbage", good })
    local err = expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, ast,
        { predicates = { f = function() return true end } })
    msg_has(err, "call.args[2]", "message 指明出错位置")
    msg_has(err, "须为 AST 节点表", "message 指明形状要求")
end)

------------------------------------------------------------------
-- ⑫ 宿主回调按实际访问计步且不缓存：共享 call 节点两次访问 → 谓词调用两次、
--   步数恰 3（=3 过 / =2 拒 "实际 3" / =1 拒 "实际 2"，各档谓词调用数逐一核对）；
--   共享 var 节点两处引用 → getter 两次调用（不缓存）。
------------------------------------------------------------------

H.test("宿主回调不缓存：共享 call 两次访问谓词两次调用；共享 var 两处引用 getter 两次", function()
    local calls = 0
    local env = { predicates = { p = function()
        calls = calls + 1
        return true
    end } }
    local x = calln("p")
    local ast = bin("and", x, x) -- 共享 call 节点
    H.eq(true, evaluator.evaluate(ast, env,
        { max_scan_steps = 64, max_eval_steps = 3 }), "步数恰 3（root+两次 call 访问）")
    H.eq(2, calls, "谓词按实际访问调用两次（不缓存）")
    calls = 0
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, ast, env,
        { max_scan_steps = 64, max_eval_steps = 2 })
    msg_has(err, "实际 3", "左+右两次访问计入步数")
    H.eq(1, calls, "预算 2 时谓词仅左访问一次")
    calls = 0
    local err2 = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, ast, env,
        { max_scan_steps = 64, max_eval_steps = 1 })
    msg_has(err2, "实际 2", "预算 1 在左孩子访问即拒")
    H.eq(0, calls, "预算 1 时谓词零调用")
    -- 共享 var 节点：两处引用 getter 两次（or 两支均求值：g=0 使左支为假）
    local getter_calls = 0
    local env2 = { variables = function(name)
        getter_calls = getter_calls + 1
        if name == "g" then
            return 0
        end
        return nil
    end }
    local g = varn("g")
    local astv = bin("or", bin("==", g, lit(1)), bin("==", g, lit(2)))
    H.eq(false, evaluator.evaluate(astv, env2, { max_eval_steps = 7 }),
        "or 两支均求值（左假右假）")
    H.eq(2, getter_calls, "getter 按实际访问调用两次（不缓存）")
    expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, astv, env2,
        { max_eval_steps = 6 })
end)

------------------------------------------------------------------
-- ⑬ max_scan_steps 形状校验（新参数与既有 limit 同纪律：覆写必须正整数）。
------------------------------------------------------------------

H.test("max_scan_steps 形状：0/-1/1.5/非数 → EXPRT_VALUE_INVALID；合法大值放行", function()
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), {}, { max_scan_steps = 0 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), {}, { max_scan_steps = -1 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), {}, { max_scan_steps = 1.5 })
    expr_fail("EXPRT_VALUE_INVALID", evaluator.evaluate, lit(true), {}, { max_scan_steps = "x" })
    H.eq(true, evaluator.evaluate(lit(true), {}, { max_scan_steps = 100 }), "合法覆写放行")
end)

------------------------------------------------------------------
-- ⑭ max_nodes 缺省放大与大规模恰界：平衡 or 树 2047 节点（U=2047,E=2046 → W=6140）。
--   缺省（4096）拒 "实际 4097" / 显式 max_nodes=2047 → 缺省预算放大 4×2047+8=8196 放行
--   （兼容"解析侧放宽 max_nodes 后求值同一树"的旧调用）/ 显式 max_scan_steps=6140 恰过、
--   =6139 恰拒 "实际 6140"（大规模精确计数证明）。
------------------------------------------------------------------

H.test("max_nodes 缺省放大：2047 节点树缺省拒 / max_nodes 放行 / 显式预算 6140 恰界", function()
    local tree = ors(10) -- 2047 节点、深度 11、全 true
    local err = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, tree, {}, {})
    msg_has(err, "预扫", "缺省预算对超大规模树拒")
    msg_has(err, "预期 ≤4096", "message 含缺省上限")
    msg_has(err, "实际 4097", "实际=第 4097 个计费单位")
    H.eq(true, evaluator.evaluate(tree, {}, { max_nodes = 2047, max_eval_steps = 64 }),
        "max_nodes=2047 缺省预算放大为 8196 → 放行（or 左真短路 11 步）")
    H.eq(true, evaluator.evaluate(tree, {}, { max_scan_steps = 6140, max_eval_steps = 64 }),
        "显式 max_scan_steps=W 恰过")
    local err2 = expr_fail("EXPRT_LIMIT_EXCEEDED", evaluator.evaluate, tree, {},
        { max_scan_steps = 6139, max_eval_steps = 64 })
    msg_has(err2, "预扫", "W-1 恰拒")
    msg_has(err2, "实际 6140", "实际=精确计费 W=2U+E（线性于节点数，非超时断言）")
end)

------------------------------------------------------------------
-- ⑮ 正常 parse 树兼容：facade 混合表达式 + 近解析上限 255 节点 or 树缺省预算通过 +
--   解析树上手工共享节点（解析树 → DAG 混合形态）求值语义不变、getter 按访问调用。
------------------------------------------------------------------

H.test("正常 parse 树兼容：facade 语义不变 / 255 节点近上限缺省通过 / 解析树共享节点求值如常", function()
    local env = { variables = { door_open = false, has_key = true, torch_lit = true } }
    H.eq(true, expr.eval("door_open or has_key and torch_lit", env), "facade 优先级语义不变")
    H.eq(true, expr.eval("not (a == 1) and b != 'x'", { variables = { a = 2, b = "y" } }),
        "facade 比较语义不变")
    H.eq(false, expr.eval("gold > 5", { variables = { gold = 3 } }), "序比较语义不变")
    -- 近解析上限：255 节点平衡 or 树（parser max_nodes=256 内）缺省预算通过、重复求值一致
    local function src_ors(k)
        if k == 0 then
            return "true"
        end
        return "(" .. src_ors(k - 1) .. " or " .. src_ors(k - 1) .. ")"
    end
    local ast255 = expr.parse(src_ors(7))
    H.eq(true, expr.evaluate(ast255, {}), "255 节点树缺省预算通过（W=764 ≤ 4096）")
    H.eq(true, expr.evaluate(ast255, {}), "重复求值一致（扫描侧表按次新建）")
    -- 解析树上手工共享：root.right = root.left（解析树 → 共享 DAG 混合形态）
    local getter_calls = 0
    local ast2 = expr.parse("flag and flag")
    ast2.right = ast2.left -- 手工共享同一 var 节点
    local env2 = { variables = function(name)
        getter_calls = getter_calls + 1
        if name == "flag" then
            return true
        end
        return nil
    end }
    H.eq(true, expr.evaluate(ast2, env2, { max_eval_steps = 3 }), "共享后求值 true（恰 3 步）")
    H.eq(2, getter_calls, "getter 按实际访问调用两次（不缓存）")
    expr_fail("EXPRT_LIMIT_EXCEEDED", expr.evaluate, ast2, env2, { max_eval_steps = 2 })
end)

------------------------------------------------------------------
-- ⑯ AST 无污染：共享 DAG 求值（含预扫记账）不改写节点——每唯一节点键集快照前后一致
--   （本批记账全用侧表 state/f/栈帧，禁改写节点是重复求值无污染的前提）。
------------------------------------------------------------------

H.test("AST 无污染：共享 DAG 每唯一节点键集快照在两次求值前后逐节点一致", function()
    local dag = diamond(6, false, "and")
    local function snapshot(node)
        local seen = {}
        local out = {}
        local stack = { node }
        while #stack > 0 do
            local n = table.remove(stack)
            if not seen[n] then
                seen[n] = true
                local keys = {}
                for k in pairs(n) do
                    keys[#keys + 1] = k
                end
                table.sort(keys)
                out[#out + 1] = n.kind .. ":" .. table.concat(keys, ",")
                if n.left then
                    stack[#stack + 1] = n.left
                end
                if n.right then
                    stack[#stack + 1] = n.right
                end
            end
        end
        table.sort(out)
        return out
    end
    local before = snapshot(dag)
    H.eq(false, evaluator.evaluate(dag, {}, {}), "首次求值 false")
    H.eq(false, evaluator.evaluate(dag, {}, { max_scan_steps = 200, max_eval_steps = 32 }),
        "带覆写预算二次求值 false")
    H.eq(7, #before, "唯一节点数=K+1=7（菱形共享记账口径）")
    local after = snapshot(dag)
    H.eq(#before, #after, "快照条目数一致")
    for i = 1, #before do
        H.eq(before[i], after[i], "节点 " .. i .. " 键集不变（无注水字段）")
    end
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-EXPR-SCAN-BUDGET PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
