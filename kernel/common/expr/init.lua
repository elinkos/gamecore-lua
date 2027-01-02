-- kernel/common/expr/init.lua -- 纯 Lua 5.1 表达式库 facade（合同 .zcode/expression-contract.md，冻结）。
-- 职责：仅组合 kernel/common/expr/parser.lua（词法 + 递归下降 + AST）与 kernel/common/expr/evaluator.lua
-- （树求值）并转发调用。不复制实现、不吞异常——parser/evaluator 抛出的
-- { code, message, location } 结构化错误表原样向上传播（异常保留，不做包装降级）；
-- 宿主回调（variables/predicates 函数）不可信类型值与异常的处理归 evaluator（§5/§6）。
-- 无 IO、无时钟、无随机、不写 env/state；公共统计不存在（本模块无任何可变状态）。
-- 本文件由集成批新增；parser.lua / evaluator.lua 由并行任务 A/B 依同一合同 §4/§5
-- 冻结接口落盘（集成批只依赖冻结接口，不接管其实现）。
--
-- 接口（合同 §5 冻结签名）：
--   expr.parse(text[, opts])         → AST 根节点（§4 五节点形状）；失败 error 错误表
--   expr.evaluate(ast, env[, opts])  → boolean（顶层非布尔 → EXPRT_TYPE_MISMATCH）
--   expr.eval(text, env[, opts])     → parse 后 evaluate（同一 opts 两边共用）
--   opts = { source=源标识(nil 允许), max_source_length=4096, max_depth=64,
--            max_nodes=256, max_eval_steps=1024 }（缺省可省；覆写须正整数，校验归
--            parser/evaluator，合同未冻结非法覆写的错误码，故 facade 不预校验）
--   env  = { variables=表|函数(name)->string|number|boolean（nil=未知）,
--            predicates=表<name, function(args)->boolean>,
--            arity=表<name,int>（可选，缺省不查个数） }（variables/predicates 缺省空表）
--
-- Lua 语义取舍（合同 §9 全文记录，facade 层摘要；细节归 parser/evaluator 头注释）：
--   1) 严格三型 boolean/number/string，不用 Lua 真值泛化（nil/0/"" 不"为真"，对齐 C#
--      RequireBoolean）。
--   2) Lua 5.1 number 即 double，与 C# Number 对齐；整数不单列。
--   3) 求值前与每步边界拒绝 NaN/Inf（EXPRT_VALUE_INVALID），C# NaN 自等角不可达。
--   4) ==/!= 跨型抛错不返 false；短路前先校验左操作数类型（C# StoryRunner.cs:237 同序）。
--   5) 谓词参数为全表达式（运行时语义超集）；剧情 JSON 编译期限制仍在 content_loader，
--      不属本库（旧 ["pred",…] 剧情格式不迁移不重写）。
--   6) 比较不结合、无算术（C# 全集确证 StoryCompiler.cs:359-369）；后续追加须修订合同。
--   7) 顶层结果仅 boolean；取值/插值需求另立 API，不改本签名。
--   8) 限制默认值沿用 C# 级别（MaxDepth 64；节点/步数取保守小值），宿主可覆写。
-- 禁用执行通道（合同 §8）：本文件无 loadstring/load/dofile；require 仅限同目录
--   parser/evaluator 两兄弟模块（tests/test_expr_integration.lua 有静态守卫用例）。

local parser = require("kernel.common.expr.parser")
local evaluator = require("kernel.common.expr.evaluator")

local M = {}

-- 解析表达式文本为 AST（§4 冻结形状）。失败抛结构化错误表 {code,message,location}。
function M.parse(text, opts)
    return parser.parse(text, opts)
end

-- 求值 AST 为 boolean（§6 严格三型/短路/NaN-Inf 边界/注入查询）。失败抛错误表。
function M.evaluate(ast, env, opts)
    return evaluator.evaluate(ast, env, opts)
end

-- 一步到位：解析 + 求值。同一 opts 同时传给解析与求值（source 标识两边共用）。
function M.eval(text, env, opts)
    return evaluator.evaluate(parser.parse(text, opts), env, opts)
end

return M
