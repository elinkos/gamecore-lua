-- tests/test_resources_integration.lua -- 资源批集成端到端验收（集成者，串行最后）。
-- 依据：合同 .zcode/resources-contract.md §5.1-§5.8 + 本批集成 ask 验证清单：
--   wallet-only / inventory-only / 组合 / transact 可选；无 legacy 依赖；声明式多币种；
--   查询返回值严格性（§2.10 type 断言）；扣除不足/容量/整数上限/未知定义拒绝不改状态
--   且不发成功事件；跨资源事务先预检全部再提交；事件监听器异常/重入不造成半写或
--   重复提交；存读往返继续交易；坏节/版本/跨 game_id/会话隔离；返回视图拷贝。
--
-- 公开边界（合同 §3.5 R3 原子提交修订 2026-11-22，本文件 §5 专测）：底座
-- session_state.publish 直调监听器（session_state.lua:25-29 无 pcall），资源能力不包装
-- 通知、不转译异常。transact:run 冻结为「预检段 → 提交段 → 通知段」（txn_gate 共件）：
-- 预检业务失败零改动零成功事件；提交段先于通知全部落账（事件缓冲），首个通知回调即可
-- 见完整交易新态；提交段内部错误按快照回滚无半态；通知段首个监听器异常即中止通知流
-- （其后缓冲事件不再送达），已提交状态保持完整不回滚（宿主外部副作用不承诺回滚）。
-- 重入门闩按会话隔离：窗口在途时 transact:run 与直接 wallet/inventory 变更
-- （grant/spend/add/remove）→ transact_reentry（编程错误非 blocked），异常路径复位。
-- （R3 针对性更新记录：§5a/§5b/§5d 旧断言描述修复前"提交段中途监听器异常→后续提交
-- 步骤不再执行"的跨资源半提交边界，随原子提交修订同步更新；其余用例未削弱。）
--
-- 暖态隔离说明（对齐 test_multi_game_integration.lua:10-16）：本文件接入 run_tests.lua
-- 后位于清单末位，既有 legacy 测试可能已把被禁模块载入 package.loaded；隔离断言采用
-- "清缓存 → 重载资源模块与底座 → 断言被禁键仍为 nil"——只可能因资源模块自身 require
-- 链拉起 legacy 而失败。

-- package.path 前置（同 run_tests.lua:12 与三个专项单测先例）：可独立运行自验。
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")

------------------------------------------------------------------
-- 常量（legacy 十模块名单 = multi-game-contract §3.4 / resources-contract §4①）
------------------------------------------------------------------

local LEGACY_KEYS = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
local MULTI_MODULES = {
    "kernel.multi.capability", "kernel.multi.game",
    "kernel.multi.save_sections", "kernel.multi.session_state",
}
local RESOURCE_MODULES = {
    "kernel.multi.resources.wallet",
    "kernel.multi.resources.inventory",
    "kernel.multi.resources.transact",
}

local MAX_SAFE = 2^53 - 1 -- 整数安全上限（§2.3）

local function assert_no_legacy(where)
    for _, name in ipairs(LEGACY_KEYS) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

-- 清缓存：legacy 十键 + kernel.multi 全部 + 资源模块键（tests.helpers 不动——共享统计）。
local function clear_caches()
    for _, name in ipairs(LEGACY_KEYS) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_MODULES) do package.loaded[name] = nil end
    for _, name in ipairs(RESOURCE_MODULES) do package.loaded[name] = nil end
end

-- 加载隔离（首个用例执行清缓存重载；其余用例使用本文件级 require 的同一批模块）。
clear_caches()
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local wallet_mod = require("kernel.multi.resources.wallet")
local inventory_mod = require("kernel.multi.resources.inventory")
local transact_mod = require("kernel.multi.resources.transact")

------------------------------------------------------------------
-- 局部断言辅助（测试私有；helpers.lua 无深比较/字段断言）
------------------------------------------------------------------

local function dump(value)
    if type(value) ~= "table" then
        return tostring(value)
    end
    local parts = {}
    for k, v in pairs(value) do
        parts[#parts + 1] = tostring(k) .. "=" .. dump(v)
    end
    return "{" .. table.concat(parts, ",") .. "}"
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
    H.eq(code, res.code, msg or "blocked result code 应同源")
    H.truthy(type(res.message) == "string" and res.message ~= "",
        msg or "blocked result 应含非空 message")
end

------------------------------------------------------------------
-- 会话构造（组合默认 content：声明式多币种 + 多物品，零专名通用词）
------------------------------------------------------------------

local COMBINED_CONTENT = {
    wallet = { currencies = { copper = 100, beads = 0, crystal = 7 } },
    inventory = {
        items = {
            gear = { name = "Gear", stack_limit = 5 },
            charm = { name = "Charm", stack_limit = 1 },
            herb = { name = "Herb" }, -- 缺省无上限（§3.2）
        },
    },
}

-- 事件收集器：{ {event=, payload=}... }；probe.armed 指定下一次遇到该事件名时抛出
-- probe.throw_value（原始错误值原样冒泡专测），probe.seen_payload 捕获通知时 payload。
local function make_listener()
    local events = {}
    local probe = { armed = nil, throw_value = nil, seen_payload = nil, armed_index = nil }
    local function listener(event, payload)
        if probe.armed == event then
            probe.armed = nil
            probe.seen_payload = payload
            error(probe.throw_value or "boom", 0)
        end
        events[#events + 1] = { event = event, payload = payload }
    end
    return events, listener, probe
end

local function combined_session(game_id, listeners)
    return multi.new_game{
        game_id = game_id or "res-int-combined",
        capabilities = {
            wallet_mod.def(),
            inventory_mod.def(),
            transact_mod.def(),
        },
        content = COMBINED_CONTENT,
        listeners = listeners,
    }
end

------------------------------------------------------------------
-- §0 加载隔离 + def 形状 + 依赖注册时序（§3.1/§5.3）
------------------------------------------------------------------

H.test("§0a 清缓存重载后 package.loaded 无 legacy 十模块键（加载隔离）", function()
    assert_no_legacy("资源模块与底座重载后")
    for _, name in ipairs(MULTI_MODULES) do
        H.truthy(package.loaded[name] ~= nil, "白名单底座模块应已加载：" .. name)
    end
    for _, name in ipairs(RESOURCE_MODULES) do
        H.truthy(package.loaded[name] ~= nil, "白名单资源模块应已加载：" .. name)
    end
    H.truthy(package.loaded["kernel.util"] ~= nil, "白名单 kernel.util 应已加载")
end)

H.test("§0b def 形状冻结：name/version/requires（§3.1）", function()
    local w, i, t = wallet_mod.def(), inventory_mod.def(), transact_mod.def()
    H.eq("wallet", w.name); H.eq(1, w.version)
    H.truthy(type(w.requires) == "table" and #w.requires == 0, "wallet.requires 应为空数组")
    H.eq("inventory", i.name); H.eq(1, i.version)
    H.truthy(type(i.requires) == "table" and #i.requires == 0, "inventory.requires 应为空数组")
    H.eq("transact", t.name); H.eq(1, t.version)
    assert_eq_table({ "inventory", "wallet" }, t.requires, "transact.requires 冻结")
    H.truthy(w ~= wallet_mod.def() and i ~= inventory_mod.def() and t ~= transact_mod.def(),
        "def() 每次应返回新表")
end)

H.test("§0c 依赖注册时序：transact 先于依赖或缺任一依赖 → 注册期 unknown_capability（§5.3）", function()
    -- transact 排在依赖之前
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "res-int-order-1",
        capabilities = { transact_mod.def(), inventory_mod.def(), wallet_mod.def() },
        content = COMBINED_CONTENT,
    })
    -- 缺 inventory 依赖
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "res-int-order-2",
        capabilities = { transact_mod.def(), wallet_mod.def() },
        content = COMBINED_CONTENT,
    })
    -- 缺 wallet 依赖
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "res-int-order-3",
        capabilities = { inventory_mod.def(), transact_mod.def() },
        content = COMBINED_CONTENT,
    })
end)

------------------------------------------------------------------
-- §1 wallet-only 会话（§5.2）：声明式多币种 + 查询严格性 + blocked 零改动不发事件
------------------------------------------------------------------

H.test("§1a wallet-only：声明式多币种 grant/spend 成功、事件 payload（§3.3）", function()
    local events, listener = make_listener()
    local game = multi.new_game{
        game_id = "res-int-wallet-only",
        capabilities = { wallet_mod.def() },
        content = { wallet = { currencies = { copper = 100, beads = 0, crystal = 7 } } },
        listeners = { listener },
    }
    local w = game:capability("wallet")
    H.eq(100, w:balance("copper"), "content 声明初始余额生效")
    H.eq(0, w:balance("beads"), "0 余额币种亦已声明")
    H.truthy(w:can_spend("crystal", 7) == true, "crystal 余额恰够")
    local r1 = w:grant("beads", 3)
    H.truthy(r1.success == true, "grant 应成功")
    local r2 = w:spend("copper", 30)
    H.truthy(r2.success == true, "spend 应成功")
    H.eq(70, w:balance("copper"))
    H.eq(3, w:balance("beads"))
    assert_eq_table(
        { { event = "wallet_changed", payload = { currency = "beads", delta = 3, balance = 3 } },
          { event = "wallet_changed", payload = { currency = "copper", delta = -30, balance = 70 } } },
        events, "wallet_changed 事件序列与 payload 冻结")
    game:shutdown()
end)

H.test("§1b wallet-only：查询严格性 type 断言，未知币种 → 0/false 字面量（§2.10）", function()
    local game = multi.new_game{
        game_id = "res-int-wallet-strict",
        capabilities = { wallet_mod.def() },
        content = { wallet = { currencies = { copper = 100 } } },
    }
    local w = game:capability("wallet")
    H.eq("number", type(w:balance("copper")), "balance 严格 number")
    H.eq("number", type(w:balance("no-such")), "未声明 balance 仍严格 number")
    H.eq(0, w:balance("no-such"), "未声明币名 → 0")
    H.eq("boolean", type(w:can_spend("copper", 1)), "can_spend 严格 boolean")
    H.eq("boolean", type(w:can_spend("no-such", 1)), "未声明 can_spend 仍严格 boolean")
    H.truthy(w:can_spend("no-such", 1) == false, "未声明币名 → false 字面量")
    H.truthy(w:can_spend("no-such", 1) ~= nil and w:can_spend("no-such", 1) == false,
        "未声明不得返回 blocked 真值表冒充 false")
    local view = w:balances_view()
    H.eq("table", type(view), "balances_view 严格 table")
    assert_eq_table({ copper = 100 }, view, "balances_view 内容")
    game:shutdown()
end)

H.test("§1c wallet-only：余额不足/未知币种 blocked 零改动、零事件（§5.2）", function()
    local events, listener = make_listener()
    local game = multi.new_game{
        game_id = "res-int-wallet-blocked",
        capabilities = { wallet_mod.def() },
        content = { wallet = { currencies = { copper = 100 } } },
        listeners = { listener },
    }
    local w = game:capability("wallet")
    assert_blocked(w:spend("copper", 101), "insufficient_wallet", "余额不足 → insufficient_wallet")
    assert_blocked(w:spend("ghost", 1), "unknown_currency", "未声明币种 → unknown_currency")
    assert_blocked(w:grant("ghost", 1), "unknown_currency", "grant 未声明币种 → unknown_currency")
    H.eq(100, w:balance("copper"), "blocked 后余额零改动")
    assert_eq_table({ copper = 100 }, w:balances_view(), "blocked 后视图零改动")
    H.eq(0, #events, "blocked 拒绝不发任何成功事件")
    -- 整数上限边界（§2.3）：恰达上限成功、+1 溢出 blocked
    local game2 = multi.new_game{
        game_id = "res-int-wallet-max",
        capabilities = { wallet_mod.def() },
        content = { wallet = { currencies = { fat = MAX_SAFE } } },
        listeners = { listener },
    }
    local w2 = game2:capability("wallet")
    assert_blocked(w2:grant("fat", 1), "wallet_overflow", "余额已达上限再发放 → wallet_overflow")
    H.eq(MAX_SAFE, w2:balance("fat"), "溢出拒绝零改动")
    H.truthy(w2:grant("fat", 0).success == true, "0 发放成功（delta 0 亦发）")
    game:shutdown()
    game2:shutdown()
end)

H.test("§1d wallet-only：balances_view 深拷贝（改视图不触状态）与存读往返继续交易（§5.2）", function()
    local game = multi.new_game{
        game_id = "res-int-wallet-view",
        capabilities = { wallet_mod.def() },
        content = { wallet = { currencies = { copper = 100 } } },
    }
    local w = game:capability("wallet")
    local view = w:balances_view()
    view.copper = 999999
    view.injected = "junk"
    H.eq(100, w:balance("copper"), "改视图不影响查询")
    assert_eq_table({ copper = 100 }, w:balances_view(), "改视图不影响后续视图")
    local record = game:save()
    game:shutdown()
    local game2 = multi.restore(record, { capabilities = { wallet_mod.def() } })
    local w2 = game2:capability("wallet")
    H.eq(100, w2:balance("copper"), "restore 往返余额一致")
    H.truthy(w2:grant("copper", 5).success == true, "restore 后可继续交易")
    H.eq(105, w2:balance("copper"), "继续交易余额正确")
    game2:shutdown()
end)

------------------------------------------------------------------
-- §2 inventory-only 会话（§5.1）：查询严格性 + 容量/未知拒绝零改动 + 存读往返
------------------------------------------------------------------

H.test("§2a inventory-only：add/has/count/items_view、双事件 payload、remove 单事件（§3.4）", function()
    local events, listener = make_listener()
    local game = multi.new_game{
        game_id = "res-int-inv-only",
        capabilities = { inventory_mod.def() },
        content = { inventory = COMBINED_CONTENT.inventory },
        listeners = { listener },
    }
    local inv = game:capability("inventory")
    H.truthy(inv:add("gear", 3).success == true, "add 应成功")
    H.eq(3, inv:count("gear"))
    H.truthy(inv:has("gear", 3) == true and inv:has("gear", 4) == false, "has 量词")
    H.truthy(inv:has("herb", 1) == false, "已声明未持有 → false")
    assert_eq_table(
        { { event = "inventory_changed", payload = {} },
          { event = "item_acquired", payload = { item_id = "gear", name = "Gear", count = 3 } } },
        events, "add 成功双事件 payload 冻结")
    events[#events] = nil; events[#events] = nil -- 清空，验证 remove 单事件
    H.truthy(inv:remove("gear", 3).success == true, "remove 应成功")
    H.eq(0, inv:count("gear"), "归零删条目")
    H.truthy(inv:has("gear", 1) == false, "归零后 has false")
    assert_eq_table(
        { { event = "inventory_changed", payload = {} } },
        events, "remove 成功只发 inventory_changed（§3.4）")
    assert_eq_table({}, inv:items_view(), "移除后视图为空")
    game:shutdown()
end)

H.test("§2b inventory-only：查询严格性 type 断言（§2.10）", function()
    local game = multi.new_game{
        game_id = "res-int-inv-strict",
        capabilities = { inventory_mod.def() },
        content = COMBINED_CONTENT,
    }
    local inv = game:capability("inventory")
    H.eq("number", type(inv:count("gear")), "count 严格 number")
    H.eq(0, inv:count("gear"), "已声明未持有 → 0")
    H.eq("number", type(inv:count("no-such")), "未声明 count 仍严格 number")
    H.eq(0, inv:count("no-such"), "未声明 → 0")
    H.eq("boolean", type(inv:has("gear", 1)), "has 严格 boolean")
    H.eq("boolean", type(inv:has("no-such", 1)), "未声明 has 仍严格 boolean")
    H.truthy(inv:has("no-such", 1) == false, "未声明 → false 字面量")
    H.eq(5, inv:stack_limit("gear"), "stack_limit 声明值")
    H.truthy(inv:stack_limit("herb") == nil, "已声明无上限 → nil")
    H.eq("number", type(inv:stack_limit("gear")), "stack_limit 严格 number")
    H.expect_error_code("unknown_item", inv.stack_limit, inv, "no-such",
        "未声明 stack_limit → fail unknown_item（R2 修订：不走 blocked 表）")
    H.expect_error_code("invalid_argument", inv.has, inv, "gear", 0,
        "has count=0 → invalid_argument（count 必填整数≥1）")
    H.expect_error_code("invalid_argument", inv.has, inv, "gear",
        "has 缺 count → invalid_argument")
    local view = inv:items_view()
    H.eq("table", type(view), "items_view 严格 table")
    game:shutdown()
end)

H.test("§2c inventory-only：stack_limit/unknown/不足 blocked 零改动、零事件（§5.1）", function()
    local events, listener = make_listener()
    local game = multi.new_game{
        game_id = "res-int-inv-blocked",
        capabilities = { inventory_mod.def() },
        content = COMBINED_CONTENT,
        listeners = { listener },
    }
    local inv = game:capability("inventory")
    H.truthy(inv:add("gear", 3).success == true)
    for k in pairs(events) do events[k] = nil end -- 清掉铺垫 add 的成功事件，后续专验 blocked 零事件
    assert_blocked(inv:add("gear", 3), "stack_limit", "3+3 超上限 5 → stack_limit")
    H.eq(3, inv:count("gear"), "容量拒绝零改动")
    assert_blocked(inv:add("ghost", 1), "unknown_item", "未声明 → unknown_item")
    assert_blocked(inv:remove("ghost", 1), "unknown_item", "remove 未声明 → unknown_item")
    assert_blocked(inv:remove("herb", 1), "insufficient_stock", "remove 未持有 → insufficient_stock")
    H.eq(0, #events, "容量拒绝后无事件")
    -- 无上限物品整数上限（§2.3）：一次加到 MAX_SAFE 成功、再 +1 → inventory_overflow
    H.truthy(inv:add("herb", MAX_SAFE).success == true, "无上限物品可加至整数上限")
    assert_blocked(inv:add("herb", 1), "inventory_overflow", "越整数上限 → inventory_overflow")
    H.eq(MAX_SAFE, inv:count("herb"), "溢出拒绝零改动")
    -- items_view 字节序 + 深拷贝
    local view = inv:items_view()
    H.eq("gear", view[1].id, "items_view 按 id 字节序（gear < herb）")
    H.eq(MAX_SAFE, view[2].count, "herb 计数在视图")
    view[1].count = 999999
    H.eq(3, inv:count("gear"), "改视图条目不影响查询")
    game:shutdown()
end)

H.test("§2d inventory-only：存读往返视图一致、restore 后继续变更（§5.1）", function()
    local game = multi.new_game{
        game_id = "res-int-inv-roundtrip",
        capabilities = { inventory_mod.def() },
        content = COMBINED_CONTENT,
    }
    local inv = game:capability("inventory")
    inv:add("gear", 2)
    inv:add("charm", 1)
    local before = inv:items_view()
    local record = game:save()
    game:shutdown()
    -- 物品声明集（name/stack_limit）由宿主 content 提供：restore 携带同源 content
    -- （合同 §2.8"restore 无 content 只做结构校验，条目由 load_data 回填"——条目恢复
    -- 无需 content，add/stack_limit 变更需声明集在场）。
    local game2 = multi.restore(record, {
        capabilities = { inventory_mod.def() },
        content = COMBINED_CONTENT,
    })
    local inv2 = game2:capability("inventory")
    assert_eq_table(before, inv2:items_view(), "restore 往返视图一致")
    H.truthy(inv2:add("gear", 1).success == true, "restore 后可继续变更")
    H.eq(3, inv2:count("gear"), "继续变更计数正确")
    game2:shutdown()
end)

H.test("§2e 能力边界专测：restore 无 content 时条目查询可用、变更因声明集缺失 blocked unknown_item", function()
    -- 公开边界（合同 §3.2/§2.8/§3.6）：wallet 的声明集 = balances 键（存档回填，restore
    -- 无 content 后变更照常可用，见 §1d）；inventory 的声明集 = 物品定义（name/stack_limit，
    -- 宿主 content 提供，存档只存条目 id/count）——restore 无 content 时条目恢复、
    -- count/has 查询可用，add/remove/stack_limit 一律 unknown_item。宿主接入面：restore
    -- 携带同源 content 方可继续变更。
    local game = multi.new_game{
        game_id = "res-int-inv-nocontent",
        capabilities = { inventory_mod.def() },
        content = COMBINED_CONTENT,
    }
    game:capability("inventory"):add("gear", 2)
    local record = game:save()
    game:shutdown()
    local game2 = multi.restore(record, { capabilities = { inventory_mod.def() } })
    local inv2 = game2:capability("inventory")
    H.eq(2, inv2:count("gear"), "条目已恢复（load_data 回填，查询可用）")
    H.truthy(inv2:has("gear", 2) == true, "has 查询可用（只读条目）")
    assert_blocked(inv2:add("gear", 1), "unknown_item",
        "无 content 声明集 → add blocked unknown_item（零改动）")
    assert_blocked(inv2:remove("gear", 1), "unknown_item",
        "无 content 声明集 → remove blocked unknown_item（零改动）")
    H.expect_error_code("unknown_item", inv2.stack_limit, inv2, "gear",
        "无 content 声明集 → stack_limit fail unknown_item")
    H.eq(2, inv2:count("gear"), "边界分支全部零改动")
    game2:shutdown()
end)

------------------------------------------------------------------
-- §3 transact 可选 + 组合会话（§2.2/§5.3/§5.7）：run 成功事件序列、applied 形状
------------------------------------------------------------------

H.test("§3a transact 可选：wallet+inventory 会话无组合门照常工作（§5.7）", function()
    local game = multi.new_game{
        game_id = "res-int-no-transact",
        capabilities = { wallet_mod.def(), inventory_mod.def() },
        content = COMBINED_CONTENT,
    }
    local w = game:capability("wallet")
    local inv = game:capability("inventory")
    H.truthy(w:spend("copper", 10).success == true, "wallet 单变更可用")
    H.truthy(inv:add("gear", 1).success == true, "inventory 单变更可用")
    H.eq(90, w:balance("copper"))
    H.eq(1, inv:count("gear"))
    game:shutdown()
end)

H.test("§3b 组合会话：三 def 可与自定义 def 并存（§5.7 可并入任意 capabilities 数组）", function()
    local probe = { setup_called = false }
    local observer = {
        name = "observer", version = 1, requires = {},
        setup = function(ctx) probe.setup_called = true; return {} end,
    }
    local game = multi.new_game{
        game_id = "res-int-composable",
        capabilities = { observer, wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        content = COMBINED_CONTENT,
    }
    H.truthy(probe.setup_called, "自定义 def 与资源 def 并存 setup 正常")
    H.truthy(type(game:capability("transact").run) == "function", "transact handle 在场")
    game:shutdown()
end)

H.test("§3c 组合会话 run 成功：三组齐发事件序列=提交顺序、applied 形状（§5.3）", function()
    local events, listener = make_listener()
    local game = combined_session("res-int-run-ok", { listener })
    local tx = game:capability("transact")
    local res = tx:run{
        charge = { copper = 30 },
        grant_currencies = { beads = 3 },
        grant_items = { gear = 2 },
    }
    H.truthy(res.success == true, "run 应成功")
    H.eq("executed", res.outcome, "run 成功 outcome")
    -- 状态同步变化
    local w, inv = game:capability("wallet"), game:capability("inventory")
    H.eq(70, w:balance("copper"), "charge 后余额")
    H.eq(3, w:balance("beads"), "grant_currencies 后余额")
    H.eq(2, inv:count("gear"), "grant_items 后库存")
    -- 事件序列 = 提交顺序：charge wallet_changed → grant_currencies wallet_changed →
    -- grant_items inventory_changed + item_acquired（§3.5 次序冻结）
    assert_eq_table({
        { event = "wallet_changed", payload = { currency = "copper", delta = -30, balance = 70 } },
        { event = "wallet_changed", payload = { currency = "beads", delta = 3, balance = 3 } },
        { event = "inventory_changed", payload = {} },
        { event = "item_acquired", payload = { item_id = "gear", name = "Gear", count = 2 } },
    }, events, "事件序列冻结=提交顺序（§5.3）")
    -- applied 形状：仅含 plan 实际提供的键组
    assert_eq_table({
        charged = { copper = 30 },
        granted_currencies = { beads = 3 },
        granted_items = { gear = 2 },
    }, res.applied, "applied 三键组形状")
    game:shutdown()
end)

H.test("§3d 组合会话 run 成功：applied 仅含 plan 实际键组（charge+grant_items 无 granted_currencies）", function()
    local game = combined_session("res-int-run-shape")
    local res = game:capability("transact"):run{
        charge = { copper = 10 },
        grant_items = { herb = 1 },
    }
    H.truthy(res.success == true, "run 应成功")
    assert_eq_table({ charged = { copper = 10 }, granted_items = { herb = 1 } }, res.applied,
        "applied 只含 charged/granted_items 两键")
    H.truthy(res.applied.granted_currencies == nil, "plan 未提供 grant_currencies → applied 无该键")
    game:shutdown()
end)

------------------------------------------------------------------
-- §4 跨资源事务先预检全部再提交（§5.3 原子性）：preview/run 各分支拒绝零改动零事件
------------------------------------------------------------------

H.test("§4a preview 各 blocked 分支拒绝（code 同源）且状态零变化、纯只读零事件（§5.3）", function()
    local events, listener = make_listener()
    local game = combined_session("res-int-preview", { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    assert_blocked(tx:preview{ charge = { copper = 101 } },
        "insufficient_wallet", "preview 余额不足")
    assert_blocked(tx:preview{ charge = { ghost = 1 } },
        "unknown_currency", "preview 未声明币种")
    assert_blocked(tx:preview{ grant_currencies = { copper = MAX_SAFE } },
        "wallet_overflow", "preview 发币溢出（100+MAX_SAFE>上限）")
    assert_blocked(tx:preview{ grant_items = { ghost = 1 } },
        "unknown_item", "preview 未声明物品")
    assert_blocked(tx:preview{ grant_items = { charm = 2 } },
        "stack_limit", "preview 超堆叠上限（上限 1）")
    -- 组合超限（含合并现有堆叠后的溢出复核）：先持有 MAX_SAFE-1 再 grant 2 → 合并越上限
    H.truthy(inv:add("herb", MAX_SAFE - 1).success == true)
    for k in pairs(events) do events[k] = nil end -- 清掉铺垫 add 的事件，后续专验 preview 只读
    assert_blocked(tx:preview{ grant_items = { herb = 2 } },
        "inventory_overflow", "preview 合并现有堆叠后越整数上限")
    -- 对照：0+MAX_SAFE 恰不越上限 → preview 通过（语义边界，非漏判）
    H.truthy(inv:remove("herb", MAX_SAFE - 1).success == true)
    H.truthy(tx:preview{ grant_items = { herb = MAX_SAFE } }.success == true,
        "无上限物品加至恰好整数上限 → preview 通过")
    for k in pairs(events) do events[k] = nil end
    -- preview 全空 → invalid_argument
    H.expect_error_code("invalid_argument", tx.preview, tx, {},
        "plan 全空 → invalid_argument")
    -- preview 只读：全部拒绝后状态与事件零变化
    H.eq(100, w:balance("copper"), "preview 各分支拒绝后余额零变化")
    assert_eq_table({ copper = 100, beads = 0, crystal = 7 }, w:balances_view(),
        "preview 拒绝后钱包视图零变化")
    H.eq(0, inv:count("gear"), "preview 拒绝后库存零变化")
    H.eq(0, inv:count("herb"), "preview 拒绝后 herb 零变化（只读）")
    H.eq(0, #events, "preview 纯只读：不发任何事件")
    game:shutdown()
end)

H.test("§4b run 先预检全部再提交：第二项失败则整体拒绝、已过项零提交（§5.3）", function()
    local events, listener = make_listener()
    local game = combined_session("res-int-run-precheck", { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    -- charge 项合法、grant_items 项未知 → 整体 blocked，charge 不提交
    assert_blocked(tx:run{ charge = { copper = 10 }, grant_items = { ghost = 1 } },
        "unknown_item", "run 全量复核：后组未知拦截整体")
    H.eq(100, w:balance("copper"), "charge 项未提交（先预检全部再提交）")
    H.eq(0, inv:count("ghost"), "未知物品零改动")
    -- 全部 blocked 分支零事件
    H.eq(0, #events, "预检失败零事件（不发成功事件）")
    -- run 预检成功后正常执行（对照）
    local res = tx:run{ charge = { copper = 10 }, grant_items = { gear = 1 } }
    H.truthy(res.success == true, "预检全过后 run 提交")
    H.eq(90, w:balance("copper"))
    H.eq(1, inv:count("gear"))
    game:shutdown()
end)

H.test("§4c run 预检 blocked 分支零改动零事件（余额不足/溢出/容量，§5.3）", function()
    local events, listener = make_listener()
    local game = combined_session("res-int-run-blocked", { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    assert_blocked(tx:run{ charge = { copper = 101 } }, "insufficient_wallet", "run 余额不足")
    assert_blocked(tx:run{ grant_currencies = { copper = MAX_SAFE } }, "wallet_overflow",
        "run 发币溢出")
    assert_blocked(tx:run{ grant_items = { charm = 2 } }, "stack_limit", "run 超堆叠上限")
    assert_blocked(tx:run{ charge = { ghost = 1 } }, "unknown_currency", "run 未声明币种")
    assert_blocked(tx:run{ grant_items = { ghost = 1 } }, "unknown_item", "run 未声明物品")
    H.eq(100, w:balance("copper"), "run 各分支拒绝后余额零变化")
    H.eq(0, inv:count("gear"), "run 各分支拒绝后库存零变化")
    H.eq(0, #events, "run 预检拒绝零事件")
    game:shutdown()
end)

------------------------------------------------------------------
-- §5 事件监听器异常界定 + 重入防护（公开边界专测，§3.5/§5.4）
------------------------------------------------------------------

H.test("§5a 监听器异常原样冒泡（非 result 形状）、首通知见完整交易新态、全部提交保留、门闩复位（§5.4）", function()
    local events, listener, probe = make_listener()
    -- 首通知观测器（先于抛错监听器注册）：首个通知回调内读全部资源状态，
    -- 断言"首个通知回调就能见完整交易新态"（§3.5 R3 原子提交）。
    local game_ref, seen_state = nil, nil
    local state_reader = function(event, _payload)
        if event == "wallet_changed" and seen_state == nil then
            local g = game_ref
            seen_state = {
                copper = g:capability("wallet"):balance("copper"),
                gear = g:capability("inventory"):count("gear"),
            }
        end
    end
    local game = combined_session("res-int-listener-throw", { state_reader, listener })
    game_ref = game
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    -- 监听器在首个通知（charge 的 wallet_changed，通知段首事件）抛原始字符串错误
    probe.armed = "wallet_changed"
    probe.throw_value = "listener-boom-string"
    local ok, err = pcall(tx.run, tx, {
        charge = { copper = 10 },
        grant_items = { gear = 1 },
    })
    H.falsy(ok, "监听器抛错应使 run 异常冒泡")
    H.eq("string", type(err), "异常应为原始字符串（非 result 表形状）")
    H.eq("listener-boom-string", err, "异常值原样冒泡不转译")
    H.truthy(type(err) ~= "table" or err.code == nil, "不得转译为 blocked/invalid_argument")
    -- 原子提交：提交段先于通知全部完成——通知段异常不回滚任何已提交状态
    H.eq(90, w:balance("copper"), "全部提交保留（charge 不回滚）")
    H.eq(1, inv:count("gear"), "全部提交保留（grant_items 亦已提交，无半提交窗口）")
    assert_eq_table({ copper = 90, gear = 1 }, seen_state,
        "首个通知回调可见完整交易新态（余额与库存均已更新）")
    H.truthy(probe.seen_payload ~= nil and probe.seen_payload.balance == 90,
        "通知回调内可见已完整落账的新余额")
    -- 门闩已复位：移除武装后再次 run 正常
    probe.armed = nil
    local res2 = tx:run{ charge = { copper = 5 }, grant_items = { gear = 1 } }
    H.truthy(res2.success == true, "异常路径门闩复位后再次 run 正常")
    H.eq(85, w:balance("copper"))
    H.eq(2, inv:count("gear"))
    game:shutdown()
end)

H.test("§5b 通知段中段监听器异常：全部资源已提交保留、异常原样冒泡（边界专测，§3.5 R3）", function()
    local events, listener, probe = make_listener()
    local game = combined_session("res-int-listener-mid", { listener })
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")

    -- 监听器在 grant_items 的 item_acquired（通知流中段事件）抛表错误 {code=...}
    probe.armed = "item_acquired"
    probe.throw_value = { code = "listener-oops", message = "宿主监听器违约" }
    local ok, err = pcall(tx.run, tx, {
        charge = { copper = 10 },
        grant_currencies = { beads = 3 },
        grant_items = { gear = 2, herb = 1 },
    })
    H.falsy(ok, "监听器抛错应使 run 异常冒泡")
    H.truthy(type(err) == "table" and err.code == "listener-oops",
        "异常值原样冒泡（原始表值，非转译码）")
    H.falsy(type(err) == "table" and err.outcome == "blocked",
        "不得转译为 blocked result 形状（禁止误报 blocked）")
    -- 原子提交（R3）：提交段先于通知全部完成——中段通知异常不回滚任何已提交状态
    H.eq(90, w:balance("copper"), "charge 已提交保留")
    H.eq(3, w:balance("beads"), "grant_currencies 已提交保留")
    H.eq(2, inv:count("gear"), "grant_items gear 已提交保留")
    H.eq(1, inv:count("herb"), "grant_items herb 亦已提交保留（无半提交窗口）")
    game:shutdown()
end)

H.test("§5c 重入防护·监听器 pcall 内层：重入 run → transact_reentry、外层继续、无重复提交（§5.3）", function()
    -- 监听器违约调用 transact:run（合同 §3.5 监听器义务）；监听器自行 pcall 内层：
    -- 内层被门闩拒绝且零提交，外层事务继续完成（无重复提交）。
    local inner_attempt = { err = nil, called = false, preview_result = nil }
    local probe -- 指向 tx（监听器闭包经其调用重入 run/preview）
    local game = multi.new_game{
        game_id = "res-int-reentry-caught",
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        content = COMBINED_CONTENT,
        listeners = { function(event, payload)
            if event == "wallet_changed" and not inner_attempt.called then
                inner_attempt.called = true
                local ok, err = pcall(probe.tx.run, probe.tx, { charge = { copper = 5 } })
                inner_attempt.err = ok and "no-error" or err
                -- preview 不设门闩、可重入（§5.3）
                local pok, pres = pcall(probe.tx.preview, probe.tx, { charge = { copper = 1 } })
                inner_attempt.preview_result = pok and pres or nil
            end
        end },
    }
    local tx = game:capability("transact")
    probe = { tx = tx }
    local w, inv = game:capability("wallet"), game:capability("inventory")

    local res = tx:run{ charge = { copper = 10 }, grant_items = { gear = 1 } }
    H.truthy(res.success == true, "监听器 pcall 内层错误后外层 run 继续完成")
    H.truthy(type(inner_attempt.err) == "table"
        and inner_attempt.err.code == "transact_reentry",
        "持锁重入 run → transact_reentry（编程错误非 blocked）")
    H.truthy(inner_attempt.preview_result ~= nil
        and inner_attempt.preview_result.success == true,
        "run 执行中监听器栈内 preview 可重入")
    -- 无重复提交：charge 只执行一次（10），内层 run 未执行任何变更
    H.eq(90, w:balance("copper"), "charge 只提交一次（内层重入零提交）")
    H.eq(1, inv:count("gear"), "外层后续步骤正常执行一次")
    game:shutdown()
end)

H.test("§5d 重入防护·监听器不 pcall：重入错误原样冒泡使外层中止、全部提交保留、门闩复位（§5.3 R3）", function()
    local probe
    local game = multi.new_game{
        game_id = "res-int-reentry-raw",
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        content = COMBINED_CONTENT,
        listeners = { function(event, payload)
            if event == "wallet_changed" and not probe.thrown then
                probe.thrown = true
                -- 不 pcall：内层 transact_reentry 错误原样穿透监听器
                probe.tx.run(probe.tx, { charge = { copper = 5 } })
            end
        end },
    }
    local tx = game:capability("transact")
    probe = { tx = tx, thrown = false }
    local w, inv = game:capability("wallet"), game:capability("inventory")

    local ok, err = pcall(tx.run, tx, { charge = { copper = 10 }, grant_items = { gear = 1 } })
    H.falsy(ok, "重入错误应使外层 run 异常冒泡")
    H.truthy(type(err) == "table" and err.code == "transact_reentry",
        "外层冒泡错误为 transact_reentry（非转译码）")
    -- 原子提交（R3）：提交段先于通知全部完成，内层重入零提交、外层无重复提交
    H.eq(90, w:balance("copper"), "charge 只提交一次")
    H.eq(1, inv:count("gear"), "grant_items 已提交保留（通知段重入中断不产生半态）")
    -- 门闩已复位：后续 run 正常
    local res2 = tx:run{ charge = { copper = 5 } }
    H.truthy(res2.success == true, "异常路径门闩复位后再次 run 正常")
    H.eq(85, w:balance("copper"), "复位后正常提交")
    game:shutdown()
end)

H.test("§5e 监听器正常（不抛错）时不影响提交与事件（对照，防边界用例过度武装）", function()
    local events, listener = make_listener()
    local game = combined_session("res-int-listener-ok", { listener })
    local res = game:capability("transact"):run{ charge = { copper = 10 }, grant_items = { gear = 1 } }
    H.truthy(res.success == true, "正常监听器下 run 成功")
    -- run{charge,grant_items} 事件序列 = wallet_changed + inventory_changed + item_acquired
    H.eq(3, #events, "三事件齐发（§5.3 序列）")
    H.eq("wallet_changed", events[1].event, "事件 1 = wallet_changed（charge）")
    H.eq("inventory_changed", events[2].event, "事件 2 = inventory_changed（grant_items）")
    H.eq("item_acquired", events[3].event, "事件 3 = item_acquired（grant_items）")
    game:shutdown()
end)

------------------------------------------------------------------
-- §6 存读往返继续交易 + 坏节/版本/跨 game_id/会话隔离（§5.5）
------------------------------------------------------------------

H.test("§6a 组合会话存读往返：三节 version=1、往返一致、restore 后继续 run 交易（§5.5）", function()
    local game = combined_session("res-int-save-1")
    game:capability("transact"):run{ charge = { copper = 30 }, grant_items = { gear = 2 } }
    local record = game:save()
    -- 节形状
    H.eq("multi-game", record.format, "record.format")
    H.eq(1, record.version, "record.version")
    H.truthy(record.sections.wallet ~= nil and record.sections.wallet.version == 1,
        "wallet 节 version=1")
    H.truthy(record.sections.inventory ~= nil and record.sections.inventory.version == 1,
        "inventory 节 version=1")
    H.truthy(record.sections.transact ~= nil and record.sections.transact.version == 1,
        "transact 节 version=1")
    assert_eq_table({ balances = { copper = 70, beads = 0, crystal = 7 } },
        record.sections.wallet.data, "wallet 节 data 形状")
    assert_eq_table({ entries = { { id = "gear", count = 2 } } },
        record.sections.inventory.data, "inventory 节 data 按 id 字节序")
    assert_eq_table({}, record.sections.transact.data, "transact 节为空表（协调者无状态）")
    game:shutdown()
    -- restore 往返一致 + 继续交易（物品声明集由宿主 content 提供，restore 携带同源 content）
    local game2 = multi.restore(record, {
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        content = COMBINED_CONTENT,
    })
    local w, inv = game2:capability("wallet"), game2:capability("inventory")
    H.eq(70, w:balance("copper"), "restore 余额一致")
    H.eq(2, inv:count("gear"), "restore 库存一致")
    local res = game2:capability("transact"):run{
        charge = { copper = 10 }, grant_currencies = { beads = 4 }, grant_items = { gear = 1 },
    }
    H.truthy(res.success == true, "restore 后可继续 transact 交易")
    H.eq(60, w:balance("copper"))
    H.eq(4, w:balance("beads"))
    H.eq(3, inv:count("gear"))
    local record2 = game2:save()
    H.truthy(record2.sections.inventory.data.entries[1].id == "gear"
        and record2.sections.inventory.data.entries[1].count == 3,
        "再存档 inventory 节一致")
    game2:shutdown()
end)

H.test("§6b 坏节逐条 save_invalid（负余额/非整数/零 count/重复 id/非数组/空 transact 越界）", function()
    local game = combined_session("res-int-bad-base")
    game:capability("transact"):run{ charge = { copper = 10 }, grant_items = { gear = 2 } }
    local base = game:save()
    game:shutdown()

    local function with_section_data(mutator)
        local rec = util.deepcopy(base)
        mutator(rec)
        return rec
    end
    local cases = {
        { name = "wallet 负余额", mut = function(rec)
            rec.sections.wallet.data.balances.copper = -1 end,
          field = "copper" },
        { name = "wallet 非整数余额", mut = function(rec)
            rec.sections.wallet.data.balances.copper = 0.5 end,
          field = "copper" },
        { name = "wallet balances 非表", mut = function(rec)
            rec.sections.wallet.data.balances = "junk" end,
          field = "balances" },
        { name = "inventory 零 count", mut = function(rec)
            rec.sections.inventory.data.entries[1].count = 0 end,
          field = "count" },
        { name = "inventory 重复 id", mut = function(rec)
            rec.sections.inventory.data.entries[2] = { id = "gear", count = 1 } end,
          field = "重复" },
        { name = "inventory entries 非数组", mut = function(rec)
            rec.sections.inventory.data.entries = { gear = 2 } end,
          field = "entries" },
        { name = "transact data 非空", mut = function(rec)
            rec.sections.transact.data = { junk = true } end,
          field = "空表" },
    }
    for _, case in ipairs(cases) do
        local rec = with_section_data(case.mut)
        local err = H.expect_error_code("save_invalid", multi.restore, rec, {
            capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        }, case.name .. " 应 save_invalid")
        H.truthy(type(err.message) == "string" and err.message ~= "",
            case.name .. " 消息应非空")
        H.contains({ err.message or "" }, case.field,
            case.name .. " 消息应含字段名/关键标识")
    end
end)

H.test("§6c 版本不符与跨 game_id/未知节 → save_invalid；异构会话隔离（§5.5）", function()
    local game = combined_session("res-int-iso-a")
    game:capability("transact"):run{ charge = { copper = 10 }, grant_items = { gear = 1 } }
    local record = game:save()
    game:shutdown()

    -- 节 version 不符（无迁移链整体拒绝）
    local rec_v = util.deepcopy(record)
    rec_v.sections.wallet.version = 2
    H.expect_error_code("save_invalid", multi.restore, rec_v, {
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
    }, "节 version≠1 应 save_invalid")
    -- record 顶层 version 不符
    local rec_top = util.deepcopy(record)
    rec_top.version = 2
    H.expect_error_code("save_invalid", multi.restore, rec_top, {
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
    }, "record.version≠1 应 save_invalid")
    -- record format 不符
    local rec_fmt = util.deepcopy(record)
    rec_fmt.format = "other-format"
    H.expect_error_code("save_invalid", multi.restore, rec_fmt, {
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
    }, "record.format 不符应 save_invalid")
    -- 跨 game_id：异名会话读档被拒
    H.expect_error_code("save_invalid", multi.restore, record, {
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
        game_id = "res-int-iso-b",
    }, "异名 game_id 读档应 save_invalid")
    -- 未知节：存档含未注册能力节
    local rec_unknown = util.deepcopy(record)
    rec_unknown.sections.stranger = { version = 1, data = {} }
    H.expect_error_code("save_invalid", multi.restore, rec_unknown, {
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
    }, "存档含未注册节应 save_invalid")
    -- 会话隔离：同 content 两个会话互不影响
    local g1 = combined_session("res-int-iso-1")
    local g2 = combined_session("res-int-iso-2")
    g1:capability("transact"):run{ charge = { copper = 40 }, grant_items = { gear = 3 } }
    H.eq(60, g1:capability("wallet"):balance("copper"), "会话 1 已变更")
    H.eq(100, g2:capability("wallet"):balance("copper"), "会话 2 零影响")
    H.eq(0, g2:capability("inventory"):count("gear"), "会话 2 库存零影响")
    g1:shutdown()
    g2:shutdown()
end)

------------------------------------------------------------------
-- §7 复用证明 A（§5.6）：组合会话迭代生产-扣款闭环 + 全程无 legacy
------------------------------------------------------------------

H.test("§7 复用证明 A：run{charge,grant_items} 迭代 N 轮计数单调一致、往返一致、全程无 legacy（§5.6）", function()
    local game = combined_session("res-int-reuse-a")
    local tx = game:capability("transact")
    local w, inv = game:capability("wallet"), game:capability("inventory")
    local rounds = 5
    for i = 1, rounds do
        local res = tx:run{ charge = { copper = 10 }, grant_items = { gear = 1 } }
        H.truthy(res.success == true, "第 " .. i .. " 轮 run 成功")
        H.eq(100 - 10 * i, w:balance("copper"), "第 " .. i .. " 轮扣款单调递减")
        H.eq(i, inv:count("gear"), "第 " .. i .. " 轮产出单调递增")
    end
    local record = game:save()
    game:shutdown()
    local game2 = multi.restore(record, {
        capabilities = { wallet_mod.def(), inventory_mod.def(), transact_mod.def() },
    })
    H.eq(100 - 10 * rounds, game2:capability("wallet"):balance("copper"), "往返扣款一致")
    H.eq(rounds, game2:capability("inventory"):count("gear"), "往返产出一致")
    game2:shutdown()
    assert_no_legacy("复用证明 A 全程后")
end)

------------------------------------------------------------------
-- §8 复用证明 B（§5.7）：最小 inventory-only 会话独立可用（RPG 未来接入面）
------------------------------------------------------------------

H.test("§8 复用证明 B：只注册 inventory 的最小会话独立可用，无需 kernel/init 与 legacy state（§5.7）", function()
    local game = multi.new_game{
        game_id = "res-int-reuse-b",
        capabilities = { inventory_mod.def() },
        content = { inventory = { items = { quest_token = { name = "Quest Token" } } } },
    }
    local inv = game:capability("inventory")
    H.truthy(inv:add("quest_token", 1).success == true, "最小会话 add 可用")
    H.truthy(inv:has("quest_token", 1) == true, "最小会话 has 可用")
    local record = game:save()
    game:shutdown()
    local game2 = multi.restore(record, { capabilities = { inventory_mod.def() } })
    H.eq(1, game2:capability("inventory"):count("quest_token"), "最小会话往返一致")
    game2:shutdown()
    assert_no_legacy("复用证明 B 全程后")
end)

------------------------------------------------------------------
-- 收尾（独立运行时非零退出；接入 run_tests.lua 后由 runner 统一汇总）
------------------------------------------------------------------

io.write(string.format("TESTS-RES-INTEGRATION PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
