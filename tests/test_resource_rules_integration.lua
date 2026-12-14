-- tests/test_resource_rules_integration.lua -- 资源规则集成端到端批（2026-11-22 第三批新增）。
-- 合同：.zcode/resource-rules-contract.md（2026-11-22）+ .zcode/resources-contract.md；
-- 本批为"接线与集成验收"批：前两批专项（tests/test_inventory_bounds.lua、
-- tests/test_resource_rules.lua）在本批接入 tests/run_tests.lua，本文件为本批新增的
-- 无RPG宿主集成端到端（验收编排 .zcode/verify_resource_rules.py 的专项分段之一）。
-- 约定（沿 resource-rules-contract.md §4 与 helpers.lua）：驱动真实公共 multi API——
-- 真实 wallet/inventory/transact/rules def 经 multi.new_game / multi.restore 装配、
-- 真实 content 切片、真实事件（on_event）、真实 game:save/restore；不用桩 def；
-- 不 require 其他测试文件；package.path 前置与 run_tests.lua:12 同法，独立可运行自验；
-- 纯内存驱动，不落盘、不与并行任务共享写文件。
-- 覆盖映射（本批 ask）：
--   无RPG宿主闭环（条件→交易→存读→继续规则→再存读）…… 用例①
--   失败无副作用（条件失败/业务 blocked/形状违规逐类，零状态零事件、门闩复位）…… 用例②
--   通知异常完整提交（原值冒泡、已提交态跨存读持久、门闩复位）…… 用例③
--   规则/数量（rule 形状、conditions 阈值边界、大数阈值不误判）…… 用例④
--   未知定义（未声明 → 严格 false / blocked 零改动零事件）…… 用例⑤
--   缺依赖（注册期 unknown_capability 三分支 + restore 同面）…… 用例⑥
--   库存安全上限（经 rules 层恰 2^53-1 / 越上限 blocked）…… 用例⑦
--   坏档拒绝（rules 节非空 / inventory 越上限 / 超已知 stack_limit；好档不受坏档尝试影响）… 用例⑧
--   全程 legacy 十模块零加载（无RPG宿主收尾断言）…… 用例⑨
-- 不接入 legacy 剧情/MUD（桥接为可选后批，见 RESOURCE-RULES-HANDOFF.md §4）。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local wallet_mod = require("kernel.multi.resources.wallet")
local inventory_mod = require("kernel.multi.resources.inventory")
local transact_mod = require("kernel.multi.resources.transact")
local rules_mod = require("kernel.multi.resources.rules")

H.current_file = "tests/test_resource_rules_integration.lua"

-- 本文件分段计数基线（helpers 结果跨文件共享：run_tests.lua 全套与独立运行均按差值打印）。
local PASSED0, FAILED0 = H.results.passed, H.results.failed

local MAX_SAFE = 9007199254740991 -- 2^53-1（resources-contract.md §2.3 整数安全上限）

-- legacy 十模块确切键名（package.loaded 键 = require 名，对齐 test_resource_rules.lua:25-29）。
local LEGACY_KEYS = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

------------------------------------------------------------------
-- 本地辅助（测试私有；helpers.lua 无深比较）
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
    H.truthy(type(res.message) == "string", msg or "blocked result message 应为字符串")
end

local function recorder()
    local rec = { events = {} }
    rec.fn = function(event, payload)
        rec.events[#rec.events + 1] = { event = event, payload = util.deepcopy(payload) }
    end
    return rec
end

------------------------------------------------------------------
-- 会话装配（真实公共 multi API；词表零专名零 RPG 语义：coin/ore/part/free/capped
-- 为宿主 content 声明名，非 RPG 语义词表）
------------------------------------------------------------------

local function make_content(balances, items)
    return {
        wallet = { currencies = balances },
        inventory = { items = items },
    }
end

local function all_caps()
    return {
        wallet_mod.def(),
        inventory_mod.def(),
        transact_mod.def(),
        rules_mod.def(),
    }
end

local function new_session(game_id, balances, items, listeners)
    return multi.new_game({
        game_id = game_id,
        capabilities = all_caps(),
        content = make_content(balances, items),
        listeners = listeners,
    })
end

local function restore_session(record, balances, items)
    return multi.restore(record, {
        capabilities = all_caps(),
        content = make_content(balances, items),
    })
end

------------------------------------------------------------------
-- ① 无RPG宿主闭环：条件 → 交易 → 存读 → 继续规则 → 再存读（三会话单调无损）
------------------------------------------------------------------

H.test("无RPG宿主闭环：条件→交易→存读→继续规则→再存读再继续（三会话状态无损、以档为准）", function()
    -- 会话 1：条件查询（恰达）→ 交易（charge 换料）→ save
    local g1 = new_session("loop-s1", { coin = 10 },
        { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 5 } })
    local r1 = g1:capability("rules")
    H.eq(true, r1:check({ min_balances = { coin = 10 } }), "闭环·条件：恰达阈值 → true")
    local buy = r1:apply({ effects = { charge = { coin = 10 }, grant_items = { ore = 2 } } })
    H.truthy(type(buy) == "table" and buy.success == true, "闭环·交易：apply 扣款换料 executed")
    H.eq(0, g1:capability("wallet"):balance("coin"), "交易后余额 10-10")
    H.eq(2, g1:capability("inventory"):count("ore"), "交易后材料 2")
    local rec1 = g1:save()
    assert_eq_table({ version = 1, data = {} }, rec1.sections.rules,
        "rules 节最小化（协调者无状态）")
    assert_eq_table({ { id = "ore", count = 2 } }, rec1.sections.inventory.data.entries,
        "inventory 节按 id 字节序")

    -- 会话 2：restore（content 初始余额故意给 999，证明恢复以档为准）→ 以恢复态为条件
    -- 继续规则（条件门 + 生产）→ save
    local g2 = restore_session(rec1, { coin = 999 },
        { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 5 } })
    local r2 = g2:capability("rules")
    H.eq(0, g2:capability("wallet"):balance("coin"), "存读：余额以档为准（非 content 初始 999）")
    H.eq(2, g2:capability("inventory"):count("ore"), "存读：库存以档为准")
    H.eq(true, r2:check({ min_items = { ore = 2 } }), "继续规则·条件（恰达恢复态）")
    H.eq(false, r2:check({ min_balances = { coin = 1 } }), "继续规则·条件（不足 → false）")
    local make = r2:apply({
        conditions = { min_items = { ore = 1 }, min_balances = { coin = 0 } },
        effects = { grant_items = { part = 1 } },
    })
    H.truthy(type(make) == "table" and make.success == true, "继续规则·交易：条件门通过后生产")
    H.eq(1, g2:capability("inventory"):count("part"), "生产后部件 1")
    local rec2 = g2:save()

    -- 会话 3：再存读后闭环继续：条件查询、增发、再交易、门关
    local g3 = restore_session(rec2, { coin = 0 },
        { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 5 } })
    local r3 = g3:capability("rules")
    H.eq(2, g3:capability("inventory"):count("ore"), "二轮存读：材料保持")
    H.eq(1, g3:capability("inventory"):count("part"), "二轮存读：部件保持")
    H.truthy(r3:apply({ effects = { grant_currencies = { coin = 5 } } }).success,
        "闭环继续：增发货币 executed")
    H.eq(5, g3:capability("wallet"):balance("coin"), "增发后余额 5")
    H.truthy(r3:apply({ effects = { charge = { coin = 5 }, grant_items = { ore = 1 } } }).success,
        "闭环继续：再交易 executed")
    H.eq(3, g3:capability("inventory"):count("ore"), "材料累计 2+1=3")
    assert_blocked(r3:apply({
        conditions = { min_balances = { coin = 1 } },
        effects = { charge = { coin = 1 } },
    }), "condition_failed", "闭环门关：余额不足 → condition_failed")
    H.eq(0, g3:capability("wallet"):balance("coin"), "门关零状态")
    H.eq(3, g3:capability("inventory"):count("ore"), "门关零库存变化")
end)

------------------------------------------------------------------
-- ② 失败无副作用：条件失败 / 业务 blocked / 形状违规逐类，零状态零事件、门闩复位
------------------------------------------------------------------

H.test("失败无副作用：条件失败+业务 blocked+形状违规逐类后零状态零事件，后续 apply 与直接变更即时可用",
function()
    local rec = recorder()
    local game = new_session("no-side-effect", { coin = 30 },
        { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 2 } }, { rec.fn })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")

    -- 条件失败（transact 未被触达）
    assert_blocked(r:apply({
        conditions = { min_balances = { coin = 999 } },
        effects = { charge = { coin = 1 } },
    }), "condition_failed", "条件失败")
    -- 业务 blocked 逐类（透传 transact 同码）
    assert_blocked(r:apply({ effects = { charge = { coin = 999 } } }),
        "insufficient_wallet", "余额不足")
    assert_blocked(r:apply({ effects = { charge = { ghost = 1 } } }),
        "unknown_currency", "未知币种")
    assert_blocked(r:apply({ effects = { grant_items = { ghost = 1 } } }),
        "unknown_item", "未知物品")
    assert_blocked(r:apply({ effects = { grant_items = { part = 3 } } }),
        "stack_limit", "超堆叠上限")
    assert_blocked(r:apply({ effects = { grant_currencies = { coin = 2^53 - 1 } } }),
        "wallet_overflow", "钱包溢出（数额形状合法、余额+数额越上限）")
    -- 形状违规（抛错通道 invalid_argument）
    H.expect_error_code("invalid_argument", function() r:apply({ effects = {} }) end)
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { bogus = { coin = 1 } } })
    end)
    H.expect_error_code("invalid_argument", function() r:apply("not-a-rule") end)

    -- 无副作用：状态零变化、零事件
    H.eq(30, wallet:balance("coin"), "全部失败后余额零变化")
    assert_eq_table({}, inventory:items_view(), "全部失败后库存零变化")
    H.eq(0, #rec.events, "全部失败零事件")
    -- 门闩复位：失败后成功 apply 与直接变更即时可用
    H.truthy(r:apply({ effects = { grant_items = { part = 2 } } }).success,
        "失败后 apply 即时可用")
    H.eq(2, inventory:count("part"), "发物生效（恰堆叠上限 2）")
    H.truthy(wallet:grant("coin", 1).success, "失败后直接变更即时可用")
    H.eq(31, wallet:balance("coin"), "直接变更生效")
    H.eq(3, #rec.events, "成功路径事件恢复送达（2 + 1）")
end)

------------------------------------------------------------------
-- ③ 通知异常完整提交：原值冒泡、已提交态跨存读持久、门闩复位
------------------------------------------------------------------

H.test("通知异常完整提交：监听器抛错原值冒泡、状态完整提交、异常后存档恢复=已提交态、门闩复位",
function()
    local rec = recorder()
    local game = new_session("notify-err-commit", { coin = 100 }, { ore = { name = "Ore" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")
    local thrown = false
    game:on_event(function()
        if not thrown then
            thrown = true
            error("boom-commit") -- 原始字符串异常
        end
    end)
    game:on_event(rec.fn)

    local ok, err = pcall(r.apply, r, {
        effects = { charge = { coin = 60 }, grant_items = { ore = 3 } },
    })
    H.falsy(ok, "通知监听器异常使 apply 中止")
    H.eq("string", type(err), "异常原值应为原始字符串（非任何 result 形状）")
    H.truthy(string.find(err, "boom-commit", 1, true) ~= nil, "异常原值保留宿主消息")
    -- R3 原子语义：通知异常不回滚——状态完整已提交
    H.eq(40, wallet:balance("coin"), "扣款已完整提交")
    H.eq(3, inventory:count("ore"), "发物已完整提交")
    H.eq(0, #rec.events, "通知流首异常中止：缓冲事件不再送达")
    -- 门闩复位（原会话）：直接变更即时可用、事件恢复送达
    H.truthy(wallet:grant("coin", 5).success, "异常后门闩复位：直接变更即时可用")
    H.eq(45, wallet:balance("coin"), "直接变更生效 40+5")
    H.eq(1, #rec.events, "异常后事件恢复送达")
    -- 异常后 save：档即已提交态；restore 后仍为已提交态（跨存读持久）
    local record = game:save()
    local g2 = restore_session(record, { coin = 100 }, { ore = { name = "Ore" } })
    H.eq(45, g2:capability("wallet"):balance("coin"), "异常后存档恢复=已提交态（余额）")
    H.eq(3, g2:capability("inventory"):count("ore"), "异常后存档恢复=已提交态（库存）")
    -- 门闩复位（恢复会话）：继续 apply 正常（异常不遗留跨会话卡死）
    local res = g2:capability("rules"):apply({ effects = { charge = { coin = 1 } } })
    H.truthy(type(res) == "table" and res.success == true, "恢复会话内继续 apply 正常")
    H.eq(44, g2:capability("wallet"):balance("coin"), "恢复后扣款 45-1")
end)

------------------------------------------------------------------
-- ④ 规则/数量：rule 形状、conditions 阈值边界、大数阈值不误判
------------------------------------------------------------------

H.test("规则/数量：rule 与 conditions 形状违规 invalid_argument；阈值 0/负/分数边界与大数阈值",
function()
    local game = new_session("shape-quantity", { coin = 50 }, { ore = { name = "Ore" } })
    local r = game:capability("rules")
    local wallet = game:capability("wallet")
    -- rule 形状（判定次序第一环）
    H.expect_error_code("invalid_argument", function() r:apply(nil) end)
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { charge = { coin = 1 } }, bogus = 1 })
    end)
    H.expect_error_code("invalid_argument", function()
        r:preview({ conditions = { min_balances = { coin = 1 } } })
    end)
    H.expect_error_code("invalid_argument", function() r:preview("x") end)
    -- effects 数量形状（transact 冻结：charge/grant_currencies 整数 ≥0、grant_items ≥1）
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { charge = { coin = -1 } } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { charge = { coin = 0.5 } } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:apply({ effects = { grant_items = { ore = 0 } } })
    end)
    -- conditions 阈值边界（min_items ≥1、min_balances ≥0、整数）
    H.expect_error_code("invalid_argument", function() r:check({ min_items = { ore = 0 } }) end)
    H.expect_error_code("invalid_argument", function() r:check({ min_items = { ore = 1.5 } }) end)
    H.expect_error_code("invalid_argument", function()
        r:check({ min_balances = { coin = -1 } })
    end)
    H.expect_error_code("invalid_argument", function()
        r:check({ min_balances = { coin = 0.5 } })
    end)
    -- 大数阈值不误判：越余额大数阈值 → 严格 false；恰零阈值（已声明币）→ true
    H.eq("boolean", type(r:check({ min_balances = { coin = MAX_SAFE } })), "大数阈值返回 boolean")
    H.falsy(r:check({ min_balances = { coin = MAX_SAFE } }), "越余额大数阈值 → 严格 false")
    H.truthy(r:check({ min_balances = { coin = 0 } }), "阈值 0（已声明币）→ true")
    H.eq(50, wallet:balance("coin"), "形状/边界检查全程零状态")
end)

------------------------------------------------------------------
-- ⑤ 未知定义：条件查询未声明 → 严格 false；效果未声明 → blocked 零改动零事件
------------------------------------------------------------------

H.test("未知定义：条件查询未声明严格 false 字面量；rule 条件门/效果未声明 → 零改动零事件", function()
    local rec = recorder()
    local game = new_session("unknown-defs", { coin = 10 }, { ore = { name = "Ore" } },
        { rec.fn })
    local r = game:capability("rules")
    local v1 = r:check({ min_items = { ghost = 1 } })
    H.eq("boolean", type(v1), "未声明物品查询类型严格 boolean")
    H.falsy(v1, "未声明物品 → false 字面量（绝不返回 blocked 表冒充真值）")
    local v2 = r:check({ min_balances = { ghost = 0 } })
    H.eq("boolean", type(v2), "未声明币种查询类型严格 boolean")
    H.falsy(v2, "未声明币种 → false 字面量")
    -- 未声明物品作 rule 条件门 → condition_failed（消息含首个未满足键）
    local res = r:apply({
        conditions = { min_items = { ghost = 1 } },
        effects = { grant_items = { ore = 1 } },
    })
    assert_blocked(res, "condition_failed", "未声明物品条件门 → condition_failed")
    H.truthy(string.find(res.message, "ghost", 1, true) ~= nil, "消息含未声明键 ghost")
    -- 效果引用未声明定义 → transact blocked 透传，零改动零事件
    assert_blocked(r:apply({ effects = { grant_items = { ghost = 1 } } }),
        "unknown_item", "发未声明物品")
    assert_blocked(r:apply({ effects = { charge = { ghost = 1 } } }),
        "unknown_currency", "扣未声明币种")
    assert_blocked(r:apply({ effects = { grant_currencies = { ghost = 1 } } }),
        "unknown_currency", "增发未声明币种")
    H.eq(0, #rec.events, "未知定义全部分支零事件")
    H.eq(10, game:capability("wallet"):balance("coin"), "零余额变化")
    H.eq(0, #game:capability("inventory"):items_view(), "零库存变化")
end)

------------------------------------------------------------------
-- ⑥ 缺依赖：注册期显式失败三分支 + restore 同面
------------------------------------------------------------------

H.test("缺依赖注册期显式失败：仅 rules / 缺 transact / rules 先于依赖 / restore 缺依赖 → unknown_capability",
function()
    H.expect_error_code("unknown_capability", function()
        multi.new_game({ game_id = "dep-1", capabilities = { rules_mod.def() }, content = {} })
    end)
    H.expect_error_code("unknown_capability", function()
        multi.new_game({
            game_id = "dep-2",
            capabilities = { wallet_mod.def(), inventory_mod.def(), rules_mod.def() },
            content = {},
        })
    end)
    H.expect_error_code("unknown_capability", function()
        multi.new_game({
            game_id = "dep-3",
            capabilities = {
                rules_mod.def(), wallet_mod.def(), inventory_mod.def(), transact_mod.def(),
            },
            content = {},
        })
    end)
    -- restore 同面（restore 亦走注册期校验）
    local game = new_session("dep-ok", { coin = 1 }, { ore = { name = "Ore" } })
    local record = game:save()
    H.expect_error_code("unknown_capability", function()
        multi.restore(record, {
            capabilities = { wallet_mod.def(), inventory_mod.def(), rules_mod.def() },
            content = make_content({ coin = 1 }, { ore = { name = "Ore" } }),
        })
    end)
    -- 正常四能力 restore 可用（对照）
    local g2 = restore_session(record, { coin = 1 }, { ore = { name = "Ore" } })
    H.truthy(g2:capability("rules"):check({ min_balances = { coin = 1 } }),
        "四能力齐备 restore 后 rules 可用")
end)

------------------------------------------------------------------
-- ⑦ 库存安全上限：经 rules 层恰 2^53-1 / 越上限 blocked 零改动
------------------------------------------------------------------

H.test("库存安全上限：经 rules grant_items 恰 2^53-1 executed；越上限 blocked 零改动；恰堆叠上限封顶",
function()
    local rec = recorder()
    local game = new_session("inv-cap", { coin = 0 },
        { free = { name = "Free" }, capped = { name = "Capped", stack_limit = 3 } })
    local r = game:capability("rules")
    local inventory = game:capability("inventory")
    game:on_event(rec.fn)

    local res = r:apply({ effects = { grant_items = { free = MAX_SAFE } } })
    H.truthy(type(res) == "table" and res.success == true,
        "无上限物品经 rules 一次发到恰 2^53-1 executed")
    assert_eq_table({ granted_items = { free = MAX_SAFE } }, res.applied,
        "applied 形状冻结（恰上限数量无损）")
    H.eq(MAX_SAFE, inventory:count("free"), "恰上限提交精确无精度损失")
    assert_blocked(r:apply({ effects = { grant_items = { free = 1 } } }),
        "inventory_overflow", "恰上限后再发 1 → blocked inventory_overflow")
    H.eq(MAX_SAFE, inventory:count("free"), "溢出拒绝零改动")
    -- 大数条件阈值经冻结原语不误判
    H.truthy(r:check({ min_items = { free = MAX_SAFE } }), "恰上限大数阈值 → true")
    H.falsy(r:check({ min_items = { free = MAX_SAFE + 1 } }), "越上限大数阈值 → false")
    -- 已声明堆叠上限：恰满后再加 blocked stack_limit
    H.truthy(r:apply({ effects = { grant_items = { capped = 3 } } }).success, "发到恰堆叠上限 3")
    assert_blocked(r:apply({ effects = { grant_items = { capped = 1 } } }),
        "stack_limit", "恰堆叠上限后再发 → blocked stack_limit")
    H.eq(3, inventory:count("capped"), "拒绝零改动")
    H.eq(4, #rec.events, "两次成功 apply 各 2 事件、三次失败零事件（4=2+2+0+0+0）")
end)

------------------------------------------------------------------
-- ⑧ 坏档拒绝：rules 节非空 / inventory 越上限 / 超已知 stack_limit；好档不受坏档尝试影响
------------------------------------------------------------------

H.test("坏档拒绝：rules 节非空 / inventory count 越上限 / 超已知 stack_limit 均 save_invalid；好档不受影响",
function()
    local game = new_session("bad-save", { coin = 5 },
        { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 2 } })
    local r = game:capability("rules")
    H.truthy(r:apply({ effects = { charge = { coin = 1 }, grant_items = { ore = 1 } } }).success,
        "先产生已提交态")
    local record = game:save()

    -- ① rules 节 data 非空（协调者无状态，任何键都属坏档；消息点名 rules 节）
    local bad1 = util.deepcopy(record)
    bad1.sections.rules.data = { stale = 1 }
    local e1 = H.expect_error_code("save_invalid", multi.restore, bad1, {
        capabilities = all_caps(),
        content = make_content({ coin = 4 },
            { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 2 } }),
    })
    H.truthy(string.find(e1.message, "rules", 1, true) ~= nil, "① 消息点名 rules 节")

    -- ② inventory 条目 count 越安全上限（与 content 无关；消息含字段名与 [1, 2^53-1]）
    local bad2 = util.deepcopy(record)
    bad2.sections.inventory.data.entries[1].count = MAX_SAFE + 1
    local e2 = H.expect_error_code("save_invalid", multi.restore, bad2, {
        capabilities = all_caps(),
        content = make_content({ coin = 4 },
            { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 2 } }),
    })
    H.truthy(string.find(e2.message, "count", 1, true) ~= nil, "② 消息含字段名 count")
    H.truthy(string.find(e2.message, "9007199254740991", 1, true) ~= nil,
        "② 消息含合法范围 2^53-1")

    -- ③ 已知定义超 stack_limit（part 上限 2，count 3 → 坏档，不静默截断）
    local bad3 = util.deepcopy(record)
    bad3.sections.inventory.data.entries[1].id = "part"
    bad3.sections.inventory.data.entries[1].count = 3
    local e3 = H.expect_error_code("save_invalid", multi.restore, bad3, {
        capabilities = all_caps(),
        content = make_content({ coin = 4 },
            { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 2 } }),
    })
    H.truthy(string.find(e3.message, "stack_limit", 1, true) ~= nil,
        "③ 消息含字段名 stack_limit")
    H.truthy(string.find(e3.message, "9007199254740991", 1, true) == nil,
        "③ 超堆叠分支非范围分支（两类越界消息可区分）")

    -- 坏档尝试对好档零影响：原 record（深拷贝隔离）仍可恢复为已提交态
    local g2 = restore_session(record, { coin = 4 },
        { ore = { name = "Ore" }, part = { name = "Part", stack_limit = 2 } })
    H.eq(4, g2:capability("wallet"):balance("coin"), "好档恢复：余额=已提交态")
    H.eq(1, g2:capability("inventory"):count("ore"), "好档恢复：库存=已提交态")
end)

------------------------------------------------------------------
-- ⑨ 全程 legacy 十模块零加载（无RPG宿主收尾断言，覆盖本文件全部用例生命周期）
------------------------------------------------------------------

H.test("全程 legacy 十模块零加载：本文件全部用例后 package.loaded 无任何 legacy 模块", function()
    for _, name in ipairs(LEGACY_KEYS) do
        H.truthy(package.loaded[name] == nil,
            "package.loaded 不应含 legacy 模块 " .. name)
    end
    H.truthy(package.loaded["kernel.multi.game"] ~= nil, "multi 底座应已加载")
    H.truthy(package.loaded["kernel.multi.resources.rules"] ~= nil, "rules 模块应已加载")
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；此处按文件差值打印分段计数）
------------------------------------------------------------------

io.write(string.format("TESTS-RULES-INTEGRATION PASS %d FAIL %d\n",
    H.results.passed - PASSED0, H.results.failed - FAILED0))
