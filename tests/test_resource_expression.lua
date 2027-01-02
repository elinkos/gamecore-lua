-- tests/test_resource_expression.lua -- 可选资源表达式桥接专项（2026-11-22 独占新文件）。
-- 被测：kernel/multi/resources/expression.lua（唯一新增内核文件；wallet/inventory/rules/
-- transact/expr 等既有模块零改动，本文件对其只做黑盒调用）。
-- 约定（沿 tests/test_resource_consumption_integration.lua 先例）：驱动真实公共 multi API
-- （真实 wallet/inventory/transact/rules/expression def 经 multi.new_game / multi.restore
-- 装配、真实 content 切片、真实事件 on_event、真实 game:save/restore）；短路与调用计数
-- 观测用本文件内自建桩 def（计数器 opts.counts，形状对齐资源族冻结语义）；不 require
-- 其他测试文件；package.path 前置与 run_tests.lua:12 同法，独立可运行自验；纯内存驱动；
-- 词表零专名零 RPG 语义（coin/gem/ore/rock/seal/part/deed/key/door_open/relic 均为宿主
-- content 声明名）。
-- 覆盖映射（本批 ask）：
--   桥接显式注册 / 依赖注入 / 工厂 requires 配置（不为纯查询强迫加载全部能力）……用例①②③
--   资源数量余额正确类型通道（变量=number / 谓词=严格 boolean / 不把数字当谓词）…… 用例④
--   未知变量谓词/类型错误显式拒绝（EXPRT_*；写 API 在表达式面不可达）………………… 用例⑤
--   未知物品负向查询不静默放行（声明性探针 unknown_item/unknown_currency 原样冒泡）… 用例⑥
--   坏表达式/形状违规响亮拒绝（rule/check 形状 + EXPRT_SYNTAX/LEX）……………………… 用例⑦
--   解析/扫描/求值预算透传 + 保守缺省 + source 归属（缺省 "expression"/自定义透传）… 用例⑧
--   源文本与错误位置（多行条件 line/col/offset 精确）……………………………………… 用例⑨
--   短路查询零多余调用（桩计数器：and/or 短路右子树零探针零查询）…………………… 用例⑩
--   会话隔离 / 无 AST·env 缓存（跨会话独立、状态变更即时反映）………………………… 用例⑪
--   条件 false 不触达效果（blocked condition_failed 先于 effects 形状/预检）………… 用例⑫
--   端到端经营（余额门→扣款发物品→save/restore→门关→再赚→再门→存读继续；桥接节
--   最小化）…………………………………………………………………………………………… 用例⑬
--   端到端解谜（物品门+负向门→开门→领赏→存读继续；委托预检 unknown_item 零改动）… 用例⑭
--   通知异常完整提交保留（经桥接 apply 委托链；异常后门闩复位、存读=已提交态、恢复后
--   继续）…………………………………………………………………………………………… 用例⑮
--   查询失败零改动（expr 错误/未知 id 先于效果通道；零状态零事件）…………………… 用例⑯
--   存档桥接节最小化且坏节拒绝（缺节/坏版本/坏 data/非表 data → save_invalid）……… 用例⑰
--   静态守卫：桥文件无 loadstring/dofile/load( 、require 白名单恰三项、无 legacy require
--   （禁动态 Lua 执行）……………………………………………………………………………… 用例⑱
--   全程 legacy 十模块零加载（收尾断言）……………………………………………………… 用例⑲

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local session_state = require("kernel.multi.session_state")
local wallet_mod = require("kernel.multi.resources.wallet")
local inventory_mod = require("kernel.multi.resources.inventory")
local transact_mod = require("kernel.multi.resources.transact")
local rules_mod = require("kernel.multi.resources.rules")
local expression_mod = require("kernel.multi.resources.expression")

H.current_file = "tests/test_resource_expression.lua"

-- 本文件分段计数基线（helpers 结果跨文件共享：run_tests.lua 全套与独立运行均按差值打印）。
local PASSED0, FAILED0 = H.results.passed, H.results.failed

-- legacy 十模块确切键名（package.loaded 键 = require 名，对齐
-- test_resource_consumption_integration.lua:53-57）。
local LEGACY_KEYS = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

------------------------------------------------------------------
-- 本地辅助
------------------------------------------------------------------

local function dump(value)
    if type(value) == "table" then
        local parts = {}
        for k, v in pairs(value) do
            parts[#parts + 1] = tostring(k) .. "=" .. dump(v)
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return tostring(value)
end

local function deep_eq(a, b)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    local count = 0
    for k, v in pairs(a) do
        if not deep_eq(v, b[k]) then
            return false
        end
        count = count + 1
    end
    for _ in pairs(b) do
        count = count - 1
    end
    return count == 0
end

local function assert_eq_table(expected, actual, msg)
    if not deep_eq(expected, actual) then
        H.fail(string.format("%s\n    期望: %s\n    实际: %s",
            msg or "表不相等", dump(expected), dump(actual)))
    end
end

local function assert_blocked(res, code, msg)
    H.truthy(type(res) == "table", msg or "应返回 blocked result 表")
    H.falsy(res.success, msg or "blocked result success 应为 false")
    H.eq("blocked", res.outcome, msg or "blocked result outcome 应为 blocked")
    H.eq(code, res.code, msg or "blocked result code 应为 " .. code)
    H.truthy(type(res.message) == "string" and res.message ~= "",
        "blocked result message 应为非空字符串")
end

local function recorder()
    local rec = { events = {} }
    rec.fn = function(event, payload)
        rec.events[#rec.events + 1] = { event = event, payload = util.deepcopy(payload) }
    end
    return rec
end

local function make_content(balances, items)
    return {
        wallet = { currencies = balances },
        inventory = { items = items },
    }
end

-- 真实模块会话装配（capabilities 数组中 expression 恒排其依赖之后，§3.1 注册期次序）。
local function query_caps(expression_def)
    return { wallet_mod.def(), inventory_mod.def(), expression_def }
end

local function full_caps(expression_def)
    return {
        wallet_mod.def(), inventory_mod.def(), transact_mod.def(), rules_mod.def(),
        expression_def,
    }
end

local function new_session(game_id, caps, balances, items, initial, listeners)
    local game = multi.new_game({
        game_id = game_id,
        capabilities = caps,
        content = make_content(balances, items),
    })
    local ids = {}
    for id, _ in pairs(initial or {}) do
        ids[#ids + 1] = id
    end
    table.sort(ids)
    local inv = game:capability("inventory")
    for _, id in ipairs(ids) do
        local res = inv:add(id, initial[id])
        H.truthy(res.success, "准备阶段 add " .. id .. " 应成功")
    end
    for _, fn in ipairs(listeners or {}) do
        game:on_event(fn)
    end
    return game
end

local function restore_session(record, caps, balances, items)
    return multi.restore(record, {
        capabilities = caps,
        content = make_content(balances, items),
    })
end

------------------------------------------------------------------
-- ① def 工厂形状与依赖配置：requires 冻结、effects 开关、工厂形状严格
------------------------------------------------------------------

H.test("def工厂：纯查询 requires={inventory,wallet}；effects=true 增补 rules；形状严格拒绝",
function()
    local plain = expression_mod.def()
    H.eq("expression", plain.name, "能力名冻结 expression")
    H.eq(1, plain.version, "version 冻结 1")
    assert_eq_table({ "inventory", "wallet" }, plain.requires,
        "纯查询 def.requires 冻结（不为纯查询强迫加载全部能力）")
    H.eq("function", type(plain.setup), "setup 应为函数")

    local effects = expression_mod.def({ effects = true })
    assert_eq_table({ "inventory", "wallet", "rules" }, effects.requires,
        "effects=true requires 增补 rules（依赖明确，注册期先行校验兜底）")

    -- def() 每次返回全新表（模块级零共享状态）
    local plain2 = expression_mod.def()
    H.neq(plain, plain2, "def() 每次返回新 def 表")
    H.neq(plain.setup, plain2.setup, "def() 每次返回新 setup 闭包（无跨会话共享）")

    -- 工厂形状严格：非表 / 未知键 / effects 非布尔 → invalid_argument
    H.expect_error_code("invalid_argument", function() expression_mod.def(5) end)
    H.expect_error_code("invalid_argument", function()
        expression_mod.def({ unknown = 1 })
    end)
    H.expect_error_code("invalid_argument", function()
        expression_mod.def({ effects = "yes" })
    end)
end)

------------------------------------------------------------------
-- ② 显式注册 + 纯查询最小会话（wallet+inventory+expression 即可独立工作）
------------------------------------------------------------------

H.test("显式注册与纯查询最小会话：未注册不可达；会话无 rules/transact；查询即用即求值",
function()
    -- 未注册 expression 的会话：capability 门面 unknown_capability（桥接显式注册才生效）
    local bare = new_session("expr-plain-bare",
        { wallet_mod.def(), inventory_mod.def() }, { coin = 5 }, {}, nil, {})
    H.expect_error_code("unknown_capability", function() bare:capability("expression") end)

    local expr_def = expression_mod.def()
    local game = new_session("expr-plain-query", query_caps(expr_def),
        { coin = 10 }, { ore = { name = "Ore" }, seal = { name = "Seal" } },
        { ore = 2 }, {})
    local e = game:capability("expression")
    -- 纯查询会话内 rules/transact 未注册（不为纯查询强迫加载全部能力——会话面可见）
    H.expect_error_code("unknown_capability", function() game:capability("rules") end)
    H.expect_error_code("unknown_capability", function() game:capability("transact") end)
    -- 查询即用即求值（check 严格 boolean）
    local v = e:check("balance_coin >= 10 and count_ore == 2")
    H.eq("boolean", type(v), "check 返回严格 boolean")
    H.truthy(v, "余额与数量门通过")
    H.falsy(e:check("balance_coin >= 11"), "阈值收紧 → false")
    H.truthy(e:check('has("ore", 2) and not_have("seal")'),
        "谓词与负向门组合（seal 已声明且缺席）")
end)

------------------------------------------------------------------
-- ③ effects=true 依赖先行兜底：rules 未先注册 → 注册期 unknown_capability
------------------------------------------------------------------

H.test("effects=true 注册期兜底：rules 未注册时 new_game fail unknown_capability",
function()
    H.expect_error_code("unknown_capability", function()
        multi.new_game({
            game_id = "expr-order-broken",
            capabilities = {
                wallet_mod.def(), inventory_mod.def(),
                expression_mod.def({ effects = true }), -- rules 缺席
            },
            content = make_content({ coin = 0 }, {}),
        })
    end)
end)

------------------------------------------------------------------
-- ④ 类型通道：变量=number、谓词=严格 boolean；数字不当谓词、谓词不当数量
------------------------------------------------------------------

H.test("类型通道：count_/balance_ 走 number 变量；has/not_have/can_spend 走 boolean 谓词；跨通道类型错误显式拒绝",
function()
    local game = new_session("expr-types", query_caps(expression_mod.def()),
        { coin = 10 }, { ore = { name = "Ore" }, seal = { name = "Seal" } },
        { ore = 2 }, {})
    local e = game:capability("expression")
    -- 变量通道（number 参与比较）
    H.truthy(e:check("count_ore == 2"), "数量变量相等比较")
    H.falsy(e:check("count_ore == 0"), "数量变量假分支")
    H.truthy(e:check("balance_coin >= 10"), "余额变量序比较 ≥")
    H.falsy(e:check("balance_coin >= 11"), "余额变量序比较假分支")
    H.truthy(e:check("balance_coin < 11 and count_ore >= 2"), "复合序比较")
    -- 谓词通道（严格 boolean）
    H.truthy(e:check('has("ore", 2)'), "has 恰量")
    H.falsy(e:check('has("ore", 3)'), "has 超量")
    H.truthy(e:check('not_have("seal")'), "not_have：已声明且持有 0（0 个为不持有）")
    H.falsy(e:check('not_have("ore")'), "not_have：已持有 → false")
    H.truthy(e:check('can_spend("coin", 10)'), "can_spend 恰余额")
    H.falsy(e:check('can_spend("coin", 11)'), "can_spend 超余额")
    -- 组合与优先级（and 高于 or）
    H.truthy(e:check('has("ore", 2) and balance_coin >= 10 and not_have("seal")'),
        "三通道组合")
    H.truthy(e:check('not_have("seal") or count_ore == 0'), "or 左真短路")
    H.truthy(e:check('false or has("ore", 2) and true'), "优先级：(false or (has and true))")
    -- 跨通道类型错误显式拒绝（expr 冻结语义：三型严格）
    H.expect_error_code("EXPRT_TYPE_MISMATCH", function() return e:check("count_ore") end,
        "顶层 number 不是谓词——不把数字当谓词返回")
    H.expect_error_code("EXPRT_TYPE_MISMATCH", function() return e:check("not count_ore") end,
        "not 操作数须 boolean")
    H.expect_error_code("EXPRT_TYPE_MISMATCH", function()
        return e:check('has("ore", 1) > 0')
    end, "序比较仅 number（谓词不能冒充数量）")
    H.expect_error_code("EXPRT_TYPE_MISMATCH", function()
        return e:check("balance_coin and true")
    end, "and 左操作数须 boolean")
    H.expect_error_code("EXPRT_TYPE_MISMATCH", function()
        return e:check('balance_coin == "coin"')
    end, "== 跨型抛错不返 false")
    -- 返回值类型严格性再证（通过用例返回的就是 boolean 字面量）
    H.eq(true, e:check('has("ore", 1)'), "true 字面量")
    H.eq(false, e:check('has("ore", 99)'), "false 字面量")
end)

------------------------------------------------------------------
-- ⑤ 未知变量/谓词/arity 显式拒绝；写 API 在表达式面不可达（零副作用）
------------------------------------------------------------------

H.test("未知变量谓词显式拒绝 + arity 冻结 + grant/spend 等写 API 不可达零副作用",
function()
    local game = new_session("expr-reject", query_caps(expression_mod.def()),
        { coin = 10 }, { ore = { name = "Ore" } }, { ore = 2 }, {})
    local e = game:capability("expression")
    -- arity 冻结（has=2 / not_have=1 / can_spend=2）
    H.expect_error_code("EXPRT_ARITY", function() return e:check('has("ore")') end)
    H.expect_error_code("EXPRT_ARITY", function() return e:check('has("ore", 1, 2)') end)
    H.expect_error_code("EXPRT_ARITY", function() return e:check("not_have()") end)
    H.expect_error_code("EXPRT_ARITY", function() return e:check('can_spend("coin")') end)
    -- 未知变量显式拒绝（EXPRT_VAR_UNKNOWN，绝不静默 0）
    H.expect_error_code("EXPRT_VAR_UNKNOWN", function() return e:check("mana >= 1") end)
    H.expect_error_code("EXPRT_VAR_UNKNOWN", function() return e:check("count_ >= 1") end,
        "count_ 前缀空 id → 未知变量")
    H.expect_error_code("EXPRT_VAR_UNKNOWN", function() return e:check("balance_ >= 1") end,
        "balance_ 前缀空 id → 未知变量")
    H.expect_error_code("EXPRT_VAR_UNKNOWN", function() return e:check("foo_bar") end)
    -- 未注册谓词显式拒绝：写 API（grant/spend/add/remove）在表达式面不可达
    H.expect_error_code("EXPRT_PRED_UNKNOWN", function()
        return e:check('grant("coin", 5)')
    end, "grant 不可达")
    H.expect_error_code("EXPRT_PRED_UNKNOWN", function()
        return e:check('spend("coin", 1)')
    end, "spend 不可达")
    H.expect_error_code("EXPRT_PRED_UNKNOWN", function()
        return e:check('add("ore", 1)')
    end, "add 不可达")
    H.expect_error_code("EXPRT_PRED_UNKNOWN", function()
        return e:check('remove("ore", 1)')
    end, "remove 不可达")
    -- 上述失败全部零副作用（写 API 不可达 + 拒绝零改动）
    H.eq(10, game:capability("wallet"):balance("coin"), "余额零变化")
    H.eq(2, game:capability("inventory"):count("ore"), "库存零变化")
end)

------------------------------------------------------------------
-- ⑥ 未知物品负向查询不静默放行（声明性探针：unknown_item/unknown_currency 原样冒泡）
------------------------------------------------------------------

H.test("未知id声明性探针：正/负向查询一律响亮拒绝；not has(未知) 不静默为 true；正对照已声明缺席",
function()
    local game = new_session("expr-unknown-id", query_caps(expression_mod.def()),
        { coin = 10 }, { ore = { name = "Ore" }, seal = { name = "Seal" } },
        { ore = 2 }, {})
    local e = game:capability("expression")
    -- 物品：未声明 ghost —— 正/负向一律 unknown_item（绝不静默 0/false/true）
    H.expect_error_code("unknown_item", function() return e:check('has("ghost", 1)') end)
    H.expect_error_code("unknown_item", function() return e:check('not has("ghost", 1)') end,
        "负向查询对未知物品必须响亮拒绝，绝不静默放行（对齐 rules not_have_items 冻结哲学）")
    H.expect_error_code("unknown_item", function() return e:check('not_have("ghost")') end)
    H.expect_error_code("unknown_item", function() return e:check("count_ghost == 0") end,
        "未知物品数量变量拒绝（不静默当 0）")
    -- 币种：未声明 gem —— 正/负向一律 unknown_currency
    H.expect_error_code("unknown_currency", function()
        return e:check('can_spend("gem", 1)')
    end)
    H.expect_error_code("unknown_currency", function()
        return e:check('not can_spend("gem", 1)')
    end, "负向查询对未知币种必须响亮拒绝")
    H.expect_error_code("unknown_currency", function() return e:check("balance_gem == 0") end,
        "未知币种余额变量拒绝（不静默当 0）")
    -- 正对照：已声明且缺席（seal）的负向门正常可用
    H.truthy(e:check('not_have("seal")'), "已声明且持有 0 → not_have true")
    H.falsy(e:check('has("seal", 1)'), "已声明且持有 0 → has false")
    H.truthy(e:check("balance_coin == 10"), "已声明余额正常查询")
end)

------------------------------------------------------------------
-- ⑦ 形状与坏表达式响亮拒绝（check/rule 形状 + EXPRT_SYNTAX/LEX）
------------------------------------------------------------------

H.test("形状与坏表达式：check/rule 形状 invalid_argument；语法/词法错误 EXPRT_* 带 location",
function()
    local game = new_session("expr-badshape", query_caps(expression_mod.def()),
        { coin = 10 }, { ore = { name = "Ore" } }, { ore = 2 }, {})
    local e = game:capability("expression")
    -- check 形状
    H.expect_error_code("invalid_argument", function() return e:check("") end)
    H.expect_error_code("invalid_argument", function() return e:check(nil) end)
    H.expect_error_code("invalid_argument", function() return e:check(5) end)
    H.expect_error_code("invalid_argument", function() return e:check("true", "not-a-table") end,
        "opts 非表拒绝")
    -- rule 形状（preview/apply 共用前置）
    H.expect_error_code("invalid_argument", function() return e:apply(nil) end)
    H.expect_error_code("invalid_argument", function() return e:apply({ effects = {} }) end,
        "condition 缺失")
    H.expect_error_code("invalid_argument", function()
        return e:apply({ condition = 5, effects = {} })
    end, "condition 非字符串")
    H.expect_error_code("invalid_argument", function()
        return e:apply({ condition = "true", effects = {}, note = "x" })
    end, "未知规则键拒绝（冻结键仅 condition/effects）")
    H.expect_error_code("invalid_argument", function()
        return e:preview({ condition = "", effects = {} })
    end, "preview 同形状前置")
    -- 坏表达式（语法/词法；错误带 location）
    local err1 = H.expect_error_code("EXPRT_SYNTAX_INVALID", function()
        return e:check('has("ore", 1) and')
    end)
    H.truthy(type(err1.location) == "table", "EXPRT 错误带 location")
    H.expect_error_code("EXPRT_LEX_INVALID", function() return e:check('has("ore') end,
        "字符串未闭合")
    H.expect_error_code("EXPRT_LEX_INVALID", function() return e:check("5 = 5") end,
        "单独 '=' 非法")
    H.expect_error_code("EXPRT_SYNTAX_INVALID", function() return e:check("count_ore count_ore") end,
        "表达式后多余内容")
end)

------------------------------------------------------------------
-- ⑧ 预算透传 + 保守缺省 + source 归属
------------------------------------------------------------------

H.test("预算透传：max_source_length/max_nodes/max_eval_steps/max_depth/max_scan_steps 原样生效；缺省保守可用；source 缺省 expression 且可自定义",
function()
    local game = new_session("expr-budget", query_caps(expression_mod.def()),
        { coin = 10 }, { ore = { name = "Ore" } }, { ore = 2 }, {})
    local e = game:capability("expression")
    local long_text = 'has("ore", 1) and true'
    -- max_source_length（解析侧，先于词法）
    H.expect_error_code("EXPRT_SOURCE_LENGTH", function()
        return e:check(long_text, { max_source_length = 4 })
    end)
    -- max_nodes（解析侧）
    H.expect_error_code("EXPRT_LIMIT_EXCEEDED", function()
        return e:check("true and true", { max_nodes = 2 })
    end)
    -- max_eval_steps（求值侧；同 opts 两边共用）
    H.expect_error_code("EXPRT_LIMIT_EXCEEDED", function()
        return e:check("true and true", { max_eval_steps = 1 })
    end)
    -- max_depth（求值侧；解析与求值同计）
    H.expect_error_code("EXPRT_LIMIT_EXCEEDED", function()
        return e:check("true and true", { max_depth = 1 })
    end)
    -- max_scan_steps（求值前预扫独立预算）
    H.expect_error_code("EXPRT_LIMIT_EXCEEDED", function()
        return e:check("true", { max_scan_steps = 1 })
    end)
    -- 缺省保守预算对常规条件足够（不传 opts）
    H.truthy(e:check('has("ore", 2) and (balance_coin >= 10 or not_have("ore"))'),
        "缺省预算可用")
    -- source 归属：缺省 "expression"；自定义透传
    local err_default = H.expect_error_code("EXPRT_VAR_UNKNOWN", function()
        return e:check("mana >= 1")
    end)
    H.eq("expression", err_default.location.source, "缺省 source 归属桥接")
    local err_custom = H.expect_error_code("EXPRT_VAR_UNKNOWN", function()
        return e:check("mana >= 1", { source = "story-gate" })
    end)
    H.eq("story-gate", err_custom.location.source, "自定义 source 原样透传")
end)

------------------------------------------------------------------
-- ⑨ 源文本与错误位置：多行条件的 line/col/offset 精确（expr 冻结位置语义）
------------------------------------------------------------------

H.test("源文本与错误位置：多行条件第二行语法错误 line=2 col=11 offset=23",
function()
    local game = new_session("expr-location", query_caps(expression_mod.def()),
        { coin = 10 }, { ore = { name = "Ore" } }, { ore = 1 }, {})
    local e = game:capability("expression")
    local text = 'has("ore",1)\n and (mana'
    local err = H.expect_error_code("EXPRT_SYNTAX_INVALID", function()
        return e:check(text)
    end)
    H.truthy(type(err.location) == "table", "错误带 location 表")
    H.eq(2, err.location.line, "换行计入行号（第二行）")
    H.eq(11, err.location.col, "col 为行内字节列（' and (mana' 后 eof）")
    H.eq(23, err.location.offset, "offset 为源串字节偏移")
    H.eq("expression", err.location.source, "缺省 source 归属")
    H.truthy(string.find(err.message, "括号表达式", 1, true) ~= nil,
        "消息指认未闭合括号")
end)

------------------------------------------------------------------
-- ⑩ 短路查询零多余调用（计数桩：探针/查询调用次数精确）
------------------------------------------------------------------

local function make_counting_wallet(opts)
    return {
        name = "wallet", version = 1, requires = {},
        setup = function(ctx)
            local section = session_state.section_data(ctx.state, "wallet")
            for key in pairs(section) do
                section[key] = nil
            end
            section.balances = {}
            for name, amount in pairs(opts.balances or {}) do
                section.balances[name] = amount
            end
            local handle = {}
            function handle:balance(name)
                local b = session_state.section_data(ctx.state, "wallet").balances
                return b[name] or 0
            end
            function handle:balances_view()
                opts.counts.balances_view = opts.counts.balances_view + 1
                return util.deepcopy(
                    session_state.section_data(ctx.state, "wallet").balances)
            end
            function handle:can_spend(name, amount)
                opts.counts.can_spend = opts.counts.can_spend + 1
                local b = session_state.section_data(ctx.state, "wallet").balances
                if b[name] == nil then
                    return false
                end
                return b[name] >= amount
            end
            return handle
        end,
    }
end

local function make_counting_inventory(opts)
    return {
        name = "inventory", version = 1, requires = {},
        setup = function(ctx)
            local section = session_state.section_data(ctx.state, "inventory")
            for key in pairs(section) do
                section[key] = nil
            end
            section.declared = {}
            for id, item in pairs(opts.declared or {}) do
                section.declared[id] = { name = item.name, stack_limit = item.stack_limit }
            end
            section.entries = {}
            local ids = {}
            for id in pairs(opts.held or {}) do
                ids[#ids + 1] = id
            end
            table.sort(ids)
            for _, id in ipairs(ids) do
                section.entries[#section.entries + 1] = { id = id, count = opts.held[id] }
            end
            local function find(id)
                local entries = session_state.section_data(ctx.state, "inventory").entries
                for _, entry in ipairs(entries) do
                    if entry.id == id then
                        return entry
                    end
                end
                return nil
            end
            local handle = {}
            function handle:count(id)
                opts.counts.count = opts.counts.count + 1
                local entry = find(id)
                return entry and entry.count or 0
            end
            function handle:has(id, need)
                opts.counts.has = opts.counts.has + 1
                local entry = find(id)
                if entry == nil then
                    return false
                end
                return entry.count >= need
            end
            function handle:stack_limit(id)
                opts.counts.stack_limit = opts.counts.stack_limit + 1
                local item = session_state.section_data(ctx.state, "inventory").declared[id]
                if item == nil then
                    util.fail("unknown_item",
                        string.format("物品「%s」未声明（桩）。", tostring(id)))
                end
                return item.stack_limit
            end
            return handle
        end,
    }
end

H.test("短路查询零多余调用：and 左假/or 左真右子树零探针零查询；非短路各通道恰必需次调用",
function()
    local counts = {
        balances_view = 0, can_spend = 0, count = 0, has = 0, stack_limit = 0,
    }
    local opts = {
        counts = counts,
        balances = { coin = 10 },
        declared = { ore = { name = "Ore" }, rock = { name = "Rock" } },
        held = { ore = 2 },
    }
    local game = multi.new_game({
        game_id = "expr-shortcut",
        capabilities = {
            make_counting_wallet(opts), make_counting_inventory(opts),
            expression_mod.def(),
        },
    })
    local e = game:capability("expression")
    -- and 左假：右子树零访问（探针与查询全零）
    H.falsy(e:check('false and has("ore", 1)'), "and 左假短路")
    assert_eq_table({ balances_view = 0, can_spend = 0, count = 0, has = 0,
        stack_limit = 0 }, counts, "and 左假：零多余调用")
    -- or 左真：右子树零访问
    H.truthy(e:check('true or has("rock", 1)'), "or 左真短路")
    assert_eq_table({ balances_view = 0, can_spend = 0, count = 0, has = 0,
        stack_limit = 0 }, counts, "or 左真：零多余调用")
    -- 跨通道短路：can_spend 左真 → inventory 侧零调用
    H.truthy(e:check('can_spend("coin", 1) or not_have("ore")'), "or 左真（wallet 通道）")
    assert_eq_table({ balances_view = 1, can_spend = 1, count = 0, has = 0,
        stack_limit = 0 }, counts, "or 左真：wallet 恰 1 次、inventory 零调用")
    -- 非短路：每个被访问条件恰"探针 1 + 查询 1"次
    counts.balances_view, counts.can_spend = 0, 0
    H.falsy(e:check('has("ore", 1) and has("rock", 1)'), "右条件 false")
    assert_eq_table({ balances_view = 0, can_spend = 0, count = 0, has = 2,
        stack_limit = 2 }, counts,
        "and 两侧均访问：has/探针各恰 2 次（无冗余重复查询）")
end)

------------------------------------------------------------------
-- ⑪ 会话隔离 / 无 AST·env 缓存
------------------------------------------------------------------

H.test("会话隔离与无缓存：同条件跨会话独立求值；状态变更即时反映；重复求值无污染",
function()
    local expr_a = expression_mod.def()
    local game_a = new_session("expr-iso-a", query_caps(expr_a),
        { coin = 10 }, { ore = { name = "Ore" } }, { ore = 1 }, {})
    local expr_b = expression_mod.def()
    local game_b = new_session("expr-iso-b", query_caps(expr_b),
        { coin = 0 }, { ore = { name = "Ore" } }, { ore = 5 }, {})
    local ea = game_a:capability("expression")
    local eb = game_b:capability("expression")
    local text = "balance_coin >= 5 and count_ore >= 1"
    H.truthy(ea:check(text), "A 会话门开")
    H.falsy(eb:check(text), "B 会话同文本门关（互不串扰）")
    -- A 状态变更 → 同文本结果即时翻转（无 AST/求值缓存）；B 不受影响
    H.truthy(game_a:capability("wallet"):spend("coin", 6).success, "A 扣款")
    H.falsy(ea:check(text), "A 变更后同文本门关（无缓存）")
    H.truthy(game_a:capability("wallet"):grant("coin", 6).success, "A 回补")
    H.truthy(ea:check(text), "A 再翻转（每次现解析现求值）")
    H.falsy(eb:check(text), "B 始终门关（跨会话零污染）")
    -- 同一会话重复求值同一文本稳定（无求值器状态残留）
    for _ = 1, 3 do
        H.truthy(ea:check('has("ore", 1) and balance_coin >= 5'), "重复求值稳定")
    end
end)

------------------------------------------------------------------
-- ⑫ 条件 false 不触达效果（blocked condition_failed 先于 effects 形状/预检）
------------------------------------------------------------------

H.test("条件门先于效果：false → condition_failed 且非法 effects 不被校验；true 才委托且零 pcall",
function()
    local rec = recorder()
    local game = new_session("expr-gate-order", full_caps(expression_mod.def({ effects = true })),
        { coin = 10 }, { ore = { name = "Ore" } }, { ore = 2 }, { rec.fn })
    local e = game:capability("expression")
    -- 条件 false + effects 形状非法（空 plan）→ condition_failed（非 invalid_argument：
    -- 效果形状校验未被触达）
    assert_blocked(e:apply({ condition = "balance_coin >= 999", effects = {} }),
        "condition_failed", "条件 false：非法 effects 不被校验")
    assert_blocked(e:apply({ condition = "balance_coin >= 999",
        effects = { consume_items = { ore = 1 } } }),
        "condition_failed", "条件 false：未知效果键同样不触达")
    assert_blocked(e:preview({ condition = "false", effects = {} }),
        "condition_failed", "preview 同判定次序")
    H.eq(10, game:capability("wallet"):balance("coin"), "门关零状态")
    H.eq(2, game:capability("inventory"):count("ore"), "门关零状态（物）")
    H.eq(0, #rec.events, "门关零事件")
    -- 条件 true + 效果未声明币 → 委托链预检 blocked（效果校验此时才发生）
    assert_blocked(e:apply({ condition = "true",
        effects = { charge = { ghostcoin = 1 } } }),
        "unknown_currency", "门开后效果委托 rules/transact 预检")
    H.eq(0, #rec.events, "委托预检失败零事件")
end)

------------------------------------------------------------------
-- ⑬ 端到端经营：余额门→扣款发物品→save/restore→门关→再赚→第二道门→存读继续
------------------------------------------------------------------

H.test("端到端经营：balance 门→扣款得产权→存读门关→再赚→数量门→换币→再存读继续；桥接节最小化",
function()
    local caps = full_caps(expression_mod.def({ effects = true }))
    local rec = recorder()
    local game = new_session("expr-tycoon-g1", caps, { coin = 20 },
        { deed = { name = "Deed" }, ore = { name = "Ore" } }, { ore = 4 }, { rec.fn })
    local e = game:capability("expression")
    local buy_gate = 'balance_coin >= 10 and not_have("deed")'
    -- 预检可行（只读零事件）
    local pv = e:preview({ condition = buy_gate,
        effects = { charge = { coin = 10 }, grant_items = { deed = 1 } } })
    H.truthy(type(pv) == "table" and pv.success == true and pv.outcome == "feasible",
        "经营门预检可行")
    H.eq(0, #rec.events, "预检零事件")
    -- apply：扣款 + 得产权
    local made = e:apply({ condition = buy_gate,
        effects = { charge = { coin = 10 }, grant_items = { deed = 1 } } })
    H.truthy(type(made) == "table" and made.success == true, "经营交易 executed")
    H.eq(10, game:capability("wallet"):balance("coin"), "20-10")
    H.eq(1, game:capability("inventory"):count("deed"), "产权 1")
    H.eq(3, #rec.events, "事件：spend 1 + inventory_changed 1 + item_acquired 1")
    -- 存档：桥接节最小化（协调者无状态）
    local record = game:save()
    assert_eq_table({ version = 1, data = {} }, record.sections.expression,
        "expression 节最小化")
    assert_eq_table({ version = 1, data = {} }, record.sections.rules,
        "rules 节最小化（委托链零自有状态）")
    -- restore：以档为准；原门已关（deed 已持有 → not_have false）
    local game2 = restore_session(record, caps, { coin = 999 },
        { deed = { name = "Deed" }, ore = { name = "Ore" } })
    local e2 = game2:capability("expression")
    H.eq(10, game2:capability("wallet"):balance("coin"), "存读余额以档为准（非 999）")
    H.eq(1, game2:capability("inventory"):count("deed"), "存读产权以档为准")
    local rec2 = recorder()
    game2:on_event(rec2.fn)
    assert_blocked(e2:apply({ condition = buy_gate,
        effects = { charge = { coin = 10 }, grant_items = { deed = 1 } } }),
        "condition_failed", "存读后原门已关（重复购买拒绝）")
    H.eq(0, #rec2.events, "门关零事件")
    -- 再赚 + 第二道数量门： Ore→币 → 存读 → 继续
    H.truthy(game2:capability("wallet"):grant("coin", 5).success, "再赚 5（15）")
    local sell_gate = "count_ore >= 3"
    H.truthy(e2:apply({ condition = sell_gate,
        effects = { remove_items = { ore = 3 }, grant_currencies = { coin = 15 } } }).success,
        "数量门交易 executed（15+15=30）")
    H.eq(30, game2:capability("wallet"):balance("coin"), "15+15")
    H.eq(1, game2:capability("inventory"):count("ore"), "4-3")
    local record2 = game2:save()
    local game3 = restore_session(record2, caps, { coin = 0 },
        { deed = { name = "Deed" }, ore = { name = "Ore" } })
    local e3 = game3:capability("expression")
    H.eq(30, game3:capability("wallet"):balance("coin"), "二次存读余额以档为准")
    H.eq(1, game3:capability("inventory"):count("ore"), "二次存读库存以档为准")
    H.falsy(e3:check(sell_gate), "存读后第二道门也关（ore 1 < 3）")
    H.truthy(e3:check('not_have("ore") or count_deed == 1 and balance_coin >= 30'),
        "存读会话内表达式继续可用（优先级组合正对照）")
end)

------------------------------------------------------------------
-- ⑭ 端到端解谜：物品门+负向门→开门→领赏→存读继续；委托预检 unknown_item 零改动
------------------------------------------------------------------

H.test("端到端解谜：has+not_have 门→消耗钥匙开门→领赏→存读门关→继续；未声明效果零改动",
function()
    local caps = full_caps(expression_mod.def({ effects = true }))
    local rec = recorder()
    local game = new_session("expr-puzzle-g1", caps, { coin = 0 },
        { key = { name = "Key" }, door_open = { name = "DoorOpen" },
            relic = { name = "Relic" } },
        { key = 1 }, { rec.fn })
    local e = game:capability("expression")
    local open_gate = 'has("key", 1) and not_have("door_open")'
    -- 门开但效果引用未声明物品 → 委托预检 blocked unknown_item，零改动零事件
    assert_blocked(e:apply({ condition = open_gate,
        effects = { remove_items = { ghostkey = 1 }, grant_items = { door_open = 1 } } }),
        "unknown_item", "未声明效果经委托链响亮拒绝（不静默放行）")
    H.eq(1, game:capability("inventory"):count("key"), "预检失败零改动")
    H.eq(0, #rec.events, "预检失败零事件")
    -- 正常开门：消耗钥匙 + 开门状态
    local made = e:apply({ condition = open_gate,
        effects = { remove_items = { key = 1 }, grant_items = { door_open = 1 } } })
    H.truthy(type(made) == "table" and made.success == true, "解谜开门 executed")
    H.eq(0, game:capability("inventory"):count("key"), "钥匙消耗")
    H.eq(1, game:capability("inventory"):count("door_open"), "门已开")
    -- 存读：门关（door_open 已持有 → not_have false；key 已耗 → has false）
    local record = game:save()
    local game2 = restore_session(record, caps, { coin = 0 },
        { key = { name = "Key" }, door_open = { name = "DoorOpen" },
            relic = { name = "Relic" } })
    local e2 = game2:capability("expression")
    H.falsy(e2:check(open_gate), "存读后开门门关")
    local rec2 = recorder()
    game2:on_event(rec2.fn)
    assert_blocked(e2:apply({ condition = open_gate,
        effects = { remove_items = { key = 1 }, grant_items = { door_open = 1 } } }),
        "condition_failed", "重复开门拒绝零改动")
    H.eq(0, #rec2.events, "重复开门零事件")
    -- 第二阶段：持门状态 + 未领赏 → 领赏（物品+货币双通道）
    local reward_gate = 'has("door_open", 1) and count_relic == 0'
    H.truthy(e2:apply({ condition = reward_gate,
        effects = { grant_items = { relic = 1 }, grant_currencies = { coin = 2 } } }).success,
        "领赏 executed")
    H.eq(1, game2:capability("inventory"):count("relic"), "relic 1")
    H.eq(2, game2:capability("wallet"):balance("coin"), "coin 2")
    -- 领赏后门关（count_relic == 0 为假）→ 存读 → 继续可查询
    assert_blocked(e2:apply({ condition = reward_gate,
        effects = { grant_currencies = { coin = 2 } } }),
        "condition_failed", "重复领赏拒绝")
    local record2 = game2:save()
    local game3 = restore_session(record2, caps, { coin = 0 },
        { key = { name = "Key" }, door_open = { name = "DoorOpen" },
            relic = { name = "Relic" } })
    H.eq(1, game3:capability("inventory"):count("relic"), "三会话 relic 以档为准")
    H.eq(2, game3:capability("wallet"):balance("coin"), "三会话 coin 以档为准")
    H.truthy(game3:capability("expression"):check('has("relic", 1)'), "恢复会话查询继续可用")
end)

------------------------------------------------------------------
-- ⑮ 通知异常完整提交保留（经桥接 apply 委托链；门闩复位、存读=已提交态、恢复后继续）
------------------------------------------------------------------

H.test("通知异常完整提交：桥接 apply 委托链异常原值冒泡、状态完整已提交、门闩复位、存读=已提交态、恢复后继续",
function()
    local caps = full_caps(expression_mod.def({ effects = true }))
    local rec = recorder()
    local game = new_session("expr-notify-err", caps, { coin = 10 },
        { ore = { name = "Ore" } }, { ore = 1 }, {})
    local thrown = false
    game:on_event(function()
        if not thrown then
            thrown = true
            error("expr-notify-boom") -- 原始字符串异常（监听器异常不回滚已提交状态）
        end
    end)
    game:on_event(rec.fn)
    local e = game:capability("expression")
    local ok, err = pcall(e.apply, e, {
        condition = "balance_coin >= 5",
        effects = { charge = { coin = 3 }, grant_currencies = { coin = 4 } },
    })
    H.falsy(ok, "通知监听器异常使桥接 apply 中止")
    H.eq("string", type(err), "异常原值为原始字符串（桥不加 pcall 不转译）")
    H.truthy(string.find(err, "expr-notify-boom", 1, true) ~= nil, "异常原值保留")
    -- 通知异常不回滚：状态完整已提交（10-3+4=11）
    H.eq(11, game:capability("wallet"):balance("coin"), "扣款+发币完整提交")
    H.eq(0, #rec.events, "通知流首异常中止：缓冲事件不再送达")
    -- 门闩复位：直接变更即时可用、事件恢复送达
    H.truthy(game:capability("wallet"):grant("coin", 1).success, "异常后门闩复位")
    H.eq(12, game:capability("wallet"):balance("coin"), "12")
    H.eq(1, #rec.events, "异常后事件恢复送达")
    -- 存档 = 已提交态；restore 后继续桥接规则
    local record = game:save()
    local game2 = restore_session(record, caps, { coin = 999 },
        { ore = { name = "Ore" } })
    H.eq(12, game2:capability("wallet"):balance("coin"), "存读=已提交态（以档为准）")
    local rec2 = recorder()
    game2:on_event(rec2.fn)
    H.truthy(game2:capability("expression"):apply({
        condition = "balance_coin >= 12",
        effects = { charge = { coin = 12 }, grant_items = { ore = 1 } },
    }).success, "恢复会话桥接规则继续（异常不遗留跨会话卡死）")
    H.eq(0, game2:capability("wallet"):balance("coin"), "恢复后扣尽 0")
    H.eq(2, game2:capability("inventory"):count("ore"), "恢复后 ore 1+1")
    H.eq(3, #rec2.events, "恢复会话事件正常（spend 1 + inventory_changed 1 + item_acquired 1）")
end)

------------------------------------------------------------------
-- ⑯ 查询失败零改动（expr 错误/未知 id 先于效果通道）
------------------------------------------------------------------

H.test("查询失败零改动：条件文本解析/未知变量/未知 id 失败时效果通道零触达、零状态零事件",
function()
    local rec = recorder()
    local game = new_session("expr-query-fail", full_caps(expression_mod.def({ effects = true })),
        { coin = 10 }, { ore = { name = "Ore" } }, { ore = 2 }, { rec.fn })
    local e = game:capability("expression")
    local effects = { charge = { coin = 1 }, grant_items = { ore = 1 } }
    -- 语法错误（效果合法但未被触达）
    H.expect_error_code("EXPRT_SYNTAX_INVALID", function()
        return e:apply({ condition = "balance_coin >=", effects = effects })
    end)
    -- 未知变量（同上）
    H.expect_error_code("EXPRT_VAR_UNKNOWN", function()
        return e:apply({ condition = "mana >= 1", effects = effects })
    end)
    -- 未知物品（声明性探针先于委托）
    H.expect_error_code("unknown_item", function()
        return e:apply({ condition = 'has("ghost", 1)', effects = effects })
    end)
    -- preview 同判定次序
    H.expect_error_code("EXPRT_VAR_UNKNOWN", function()
        return e:preview({ condition = "mana >= 1", effects = effects })
    end)
    -- 零状态零事件（效果通道全程未被触达）
    H.eq(10, game:capability("wallet"):balance("coin"), "余额零变化")
    H.eq(2, game:capability("inventory"):count("ore"), "库存零变化")
    H.eq(0, #rec.events, "零事件")
    -- 失败后规则接口即时可用（无状态残留）
    H.truthy(e:apply({ condition = "balance_coin >= 1", effects = effects }).success,
        "失败后 apply 即时可用")
    H.eq(9, game:capability("wallet"):balance("coin"), "10-1")
end)

------------------------------------------------------------------
-- ⑰ 存档桥接节最小化且坏节拒绝
------------------------------------------------------------------

H.test("存档坏节拒绝：缺节/坏版本/data 非表/data 非空 → save_invalid（消息点名 expression）",
function()
    local caps = query_caps(expression_mod.def())
    local game = new_session("expr-save-guard", caps, { coin = 5 },
        { ore = { name = "Ore" } }, { ore = 1 }, {})
    local record = game:save()
    assert_eq_table({ version = 1, data = {} }, record.sections.expression, "节最小化基线")
    -- data 非空（坏节：桥无状态，任何键都拒绝）
    local bad1 = util.deepcopy(record)
    bad1.sections.expression.data = { cache = "ast" }
    local ok1, err1 = pcall(multi.restore, bad1, { capabilities = caps,
        content = make_content({ coin = 5 }, { ore = { name = "Ore" } }) })
    H.falsy(ok1, "data 非空拒绝")
    H.eq("save_invalid", err1.code, "错误码 save_invalid")
    H.truthy(string.find(err1.message, "expression", 1, true) ~= nil,
        "消息点名 expression")
    -- data 非表
    local bad2 = util.deepcopy(record)
    bad2.sections.expression.data = "x"
    H.expect_error_code("save_invalid", function()
        return multi.restore(bad2, { capabilities = caps,
            content = make_content({ coin = 5 }, { ore = { name = "Ore" } }) })
    end)
    -- 节 version 不符（无迁移链整体拒绝）
    local bad3 = util.deepcopy(record)
    bad3.sections.expression.version = 2
    H.expect_error_code("save_invalid", function()
        return multi.restore(bad3, { capabilities = caps,
            content = make_content({ coin = 5 }, { ore = { name = "Ore" } }) })
    end)
    -- 缺节（已注册能力必须有节）
    local bad4 = util.deepcopy(record)
    bad4.sections.expression = nil
    H.expect_error_code("save_invalid", function()
        return multi.restore(bad4, { capabilities = caps,
            content = make_content({ coin = 5 }, { ore = { name = "Ore" } }) })
    end)
    -- 正对照：原档可恢复
    local good = restore_session(record, caps, { coin = 5 },
        { ore = { name = "Ore" } })
    H.eq(1, good:capability("inventory"):count("ore"), "原档恢复正常")
end)

------------------------------------------------------------------
-- ⑱ 静态守卫：桥文件禁动态执行通道 + require 白名单恰三项（禁 legacy）
------------------------------------------------------------------

-- 去 Lua 注释（-- 行注释与 --[[…]] 块注释；字符串内容保留——require 白名单扫描
-- 需要串内模块名；本桥消息串不含禁用 token，扫描只看真实代码+串面）。
local function strip_comments(src)
    local out = {}
    local i, n = 1, #src
    while i <= n do
        local two = src:sub(i, i + 1)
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
        else
            out[#out + 1] = src:sub(i, i)
            i = i + 1
        end
    end
    return table.concat(out)
end

local BRIDGE_FILE = "kernel/multi/resources/expression.lua"
local FORBIDDEN_TOKENS = { "loadstring", "dofile", "load(" }
local ALLOWED_REQUIRES = {
    ["kernel.util"] = true,
    ["kernel.multi.session_state"] = true,
    ["kernel.common.expr"] = true,
}

H.test("静态守卫：桥文件无 loadstring/dofile/load( ；require 白名单恰 kernel.util+session_state+kernel.common.expr；无 legacy",
function()
    local file = io.open(ROOT .. "/" .. BRIDGE_FILE, "r")
    H.truthy(file ~= nil, "桥文件应存在: " .. BRIDGE_FILE)
    local text = file:read("*a")
    file:close()
    local code = strip_comments(text)
    for _, token in ipairs(FORBIDDEN_TOKENS) do
        if code:find(token, 1, true) then
            H.fail("桥文件发现禁用执行通道标识: " .. token)
        end
    end
    -- require 白名单（代码面 require("…") 精确提取；动态 require 视为越权）
    local found = {}
    for mod in code:gmatch('require%s*%(%s*"([%w_%.]+)"%s*%)') do
        found[mod] = true
    end
    for mod in code:gmatch("require%s*%(%s*'([%w_%.]+)'%s*%)") do
        found[mod] = true
    end
    if code:match("require%s*%(%s*[^\"'%s]") then
        H.fail("发现动态/拼接 require（越权面）")
    end
    local listed = {}
    for mod in pairs(found) do
        listed[#listed + 1] = mod
        if not ALLOWED_REQUIRES[mod] then
            H.fail("require 越出白名单: " .. mod)
        end
    end
    table.sort(listed)
    assert_eq_table({ "kernel.common.expr", "kernel.multi.session_state", "kernel.util" },
        listed, "require 白名单恰三项（零 legacy 十模块）")
end)

------------------------------------------------------------------
-- ⑲ 全程 legacy 十模块零加载（收尾断言，覆盖本文件全部用例生命周期）
------------------------------------------------------------------

H.test("全程 legacy 十模块零加载：本文件全部用例后 package.loaded 无任何 legacy 模块",
function()
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil,
            "package.loaded 不应含 legacy 模块 " .. name)
    end
    H.truthy(package.loaded["kernel.multi.game"] ~= nil, "multi 底座应已加载")
    H.truthy(package.loaded["kernel.multi.resources.expression"] ~= nil,
        "expression 桥接模块应已加载")
    H.truthy(package.loaded["kernel.common.expr"] ~= nil, "expr 库应已加载（唯一跨族链接）")
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；此处按文件差值打印分段计数）
------------------------------------------------------------------

io.write(string.format("TESTS-RESOURCE-EXPRESSION PASS %d FAIL %d\n",
    H.results.passed - PASSED0, H.results.failed - FAILED0))
