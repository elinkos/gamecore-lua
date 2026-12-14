-- tests/test_resources_wallet.lua -- R1 钱包能力独占单测（合同 .zcode/resources-contract.md）。
-- 覆盖：§3.1 def 工厂 / §3.2 content.wallet 切片自校验 / §3.3 handle 冻结 API 全分支 /
-- §2.10 查询返回值严格性（type 断言、未知 → 0/false 而非表）/ §3.6 存档回调与
-- multi.new_game/restore 存档往返 / §4 共同硬约束（package.loaded 无 legacy 十模块键）。
-- 独占约束（§4 R2 修订）：只测本任务模块 kernel.multi.resources.wallet；不 require 其他
-- 资源模块源码或其单测（跨模块语义归集成 tests/test_resources.lua）；不接入 run_tests.lua
-- （集成者统一只增接线）；测试不重置共享统计（H.results 由 helpers 持有）。
-- 测试币名用通用词（copper/gem），不引入任何游戏专名（§2.1）。

-- package.path 前置（同 run_tests.lua:8-12）：从本文件位置推导项目根，不依赖 CWD，
-- 使本文件可独立运行自验（任意 Lua 5.1 解释器直接 dofile）。
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local wallet = require("kernel.multi.resources.wallet")

local MAX_SAFE = 2^53 - 1 -- 整数安全上限（合同 §2.3）

-- legacy 十模块名单（multi-game-contract §3.4 / resources-contract §4①）。
local LEGACY_MODULES = {
    "kernel.init",
    "kernel.state",
    "kernel.content_loader",
    "kernel.save_service",
    "kernel.mud_engine",
    "kernel.mud_conditions",
    "kernel.story_engine",
    "kernel.story_predicates",
    "kernel.clock",
    "kernel.time_keys",
}

local function assert_no_legacy(where)
    for _, name in ipairs(LEGACY_MODULES) do
        H.falsy(package.loaded[name],
            string.format("%s：legacy 模块被意外加载：%s", where, name))
    end
end

------------------------------------------------------------------
-- 本文件局部断言辅助（不改动 helpers 共享统计）
------------------------------------------------------------------

local function deep_eq(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then
        return a == b
    end
    for k, v in pairs(a) do
        if not deep_eq(v, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

local function to_text(value)
    if type(value) ~= "table" then
        return tostring(value)
    end
    local parts = {}
    for k, v in pairs(value) do
        parts[#parts + 1] = string.format("%s=%s", tostring(k), to_text(v))
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

local function assert_deep_eq(expected, actual, msg)
    if not deep_eq(expected, actual) then
        H.fail(string.format("%s\n    期望: %s\n    实际: %s",
            msg or "表不相等", to_text(expected), to_text(actual)))
    end
end

local function key_count(t)
    local n = 0
    for _ in pairs(t) do
        n = n + 1
    end
    return n
end

local function assert_blocked(res, code, msg)
    H.truthy(type(res) == "table", msg or "应返回 result 表（而非抛错）")
    H.falsy(res.success, msg or "blocked result success 应为 false")
    H.eq("blocked", res.outcome)
    H.eq(code, res.code)
    H.truthy(type(res.message) == "string" and res.message ~= "", "blocked result 应有消息")
end

------------------------------------------------------------------
-- 会话辅助：只注册 wallet 的最小会话（§5.2/§5.7 复用面）
------------------------------------------------------------------

local function currencies(copper, gem)
    local t = {}
    if copper ~= nil then
        t.copper = copper
    end
    if gem ~= nil then
        t.gem = gem
    end
    return { wallet = { currencies = t } }
end

-- 新建 wallet-only 会话并挂事件记录器；content 传 nil 即切片缺失。
local function new_wallet_game(content, game_id)
    local events = {}
    local game = require("kernel.multi.game").new_game{
        game_id = game_id or "wallet-test",
        capabilities = { wallet.def() },
        content = content,
        listeners = { function(event, payload)
            events[#events + 1] = { name = event, payload = payload }
        end },
    }
    return game, events
end

-- multi.restore 包装：capabilities 只含 wallet def（game_id 显式传入便于隔离测试）。
local function multi_restore(record, game_id)
    return require("kernel.multi.game").restore(record, {
        capabilities = { wallet.def() },
        game_id = game_id,
    })
end

------------------------------------------------------------------
-- §4① 真独立性 + §3.1 def 工厂
-- 接线理由（集成者修正）：本文件接入 run_tests.lua 后与既有 legacy 测试（test_clock.lua
-- 等）在同一 Lua 状态串行 dofile，package.loaded 为暖态——被禁键可能已被更早文件合法
-- 载入，裸断言"无 legacy 键"会把先行文件的合法加载误判为 wallet 失职。故采用清缓存
-- 重载法（对齐 test_multi_game_integration.lua:95-99 与 test_resources_inventory.lua /
-- test_resources_transact.lua 同位先例）：先移除 legacy 十键与本模块键，重新 require 后
-- 断言被禁键仍为 nil——只可能因 wallet 自身 require 链拉起 legacy 而失败。
------------------------------------------------------------------

H.test("§4① require wallet 模块后 package.loaded 无 legacy 十模块键（清缓存重载）", function()
    for _, name in ipairs(LEGACY_MODULES) do
        package.loaded[name] = nil
    end
    package.loaded["kernel.multi.resources.wallet"] = nil
    local fresh = require("kernel.multi.resources.wallet")
    H.truthy(type(fresh) == "table" and type(fresh.def) == "function",
        "重新 require 应返回带 def 的模块表")
    assert_no_legacy("wallet 模块加载后")
end)

H.test("§3.1 def 工厂：M.def() -> {name=wallet, version=1, requires={}, setup}", function()
    local def = wallet.def()
    H.eq("wallet", def.name)
    H.eq(1, def.version)
    H.truthy(type(def.requires) == "table" and #def.requires == 0,
        "requires 应为空数组（wallet 无依赖）")
    H.eq("function", type(def.setup))
    H.truthy(def ~= wallet.def(), "def() 每次应返回新表")
end)

------------------------------------------------------------------
-- §3.2 内容切片自校验（content_invalid，消息含字段名与实际值）
------------------------------------------------------------------

H.test("§3.2 content.wallet 非表 → content_invalid（消息含字段名）", function()
    local err = H.expect_error_code("content_invalid", function()
        new_wallet_game({ wallet = "junk" })
    end)
    H.truthy(string.find(err.message, "content.wallet", 1, true) ~= nil,
        "消息应含字段名 content.wallet：" .. err.message)
end)

H.test("§3.2 content.wallet.currencies 缺失/非表 → content_invalid", function()
    local err = H.expect_error_code("content_invalid", function()
        new_wallet_game({ wallet = {} })
    end)
    H.truthy(string.find(err.message, "currencies", 1, true) ~= nil,
        "消息应含字段名 currencies：" .. err.message)
    H.expect_error_code("content_invalid", function()
        new_wallet_game({ wallet = { currencies = 3 } })
    end)
end)

H.test("§3.2 币名键非法（非串/空串）与初始余额非法（负数/非整数）→ content_invalid", function()
    H.expect_error_code("content_invalid", function()
        new_wallet_game({ wallet = { currencies = { [1] = 5 } } })
    end)
    H.expect_error_code("content_invalid", function()
        new_wallet_game({ wallet = { currencies = { [""] = 5 } } })
    end)
    H.expect_error_code("content_invalid", function()
        new_wallet_game({ wallet = { currencies = { copper = -1 } } })
    end)
    H.expect_error_code("content_invalid", function()
        new_wallet_game({ wallet = { currencies = { copper = 1.5 } } })
    end)
    local err = H.expect_error_code("content_invalid", function()
        new_wallet_game({ wallet = { currencies = { copper = "10" } } })
    end)
    H.truthy(string.find(err.message, "currencies", 1, true) ~= nil,
        "消息应含字段名 currencies：" .. err.message)
    H.truthy(string.find(err.message, "copper", 1, true) ~= nil,
        "消息应含实际币名：" .. err.message)
end)

H.test("§2.8 setup 即深拷贝快照：宿主事后改 content 不影响已 setup 会话", function()
    local content = currencies(10, 2)
    local game = new_wallet_game(content)
    content.wallet.currencies.copper = 999
    content.wallet.currencies.gem = 999
    local h = game:capability("wallet")
    H.eq(10, h:balance("copper"))
    H.eq(2, h:balance("gem"))
end)

H.test("§3.2 切片缺失 → 空钱包：查询 0/false、变更 blocked unknown_currency", function()
    local game, events = new_wallet_game(nil)
    local h = game:capability("wallet")
    H.eq("number", type(h:balance("copper")))
    H.eq(0, h:balance("copper"))
    H.eq(0, key_count(h:balances_view()))
    H.eq(false, h:can_spend("copper", 0))
    assert_blocked(h:grant("copper", 5), "unknown_currency")
    assert_blocked(h:spend("copper", 1), "unknown_currency")
    H.eq(0, key_count(h:balances_view()))
    H.eq(0, #events)
    -- content 表存在但无 wallet 键同理
    local game2 = new_wallet_game({ other = { x = 1 } })
    local h2 = game2:capability("wallet")
    H.eq("unknown_currency", h2:grant("copper", 1).code)
end)

H.test("§3.2 初始余额快照；0 余额币种已声明（花 1 → insufficient 而非 unknown）", function()
    local game = new_wallet_game(currencies(10, 0))
    local h = game:capability("wallet")
    H.eq(10, h:balance("copper"))
    H.eq(0, h:balance("gem"))
    H.eq(true, h:can_spend("gem", 0))
    H.eq(false, h:can_spend("gem", 1))
    assert_blocked(h:spend("gem", 1), "insufficient_wallet", "已声明但余额不足")
    H.truthy(h:spend("gem", 0).success, "已声明 0 余额可花 0")
end)

------------------------------------------------------------------
-- §2.10 查询严格性（type 断言）+ §3.3 判定次序
------------------------------------------------------------------

H.test("§2.10 balance 严格 number：未声明 → 0；形状非法 → invalid_argument", function()
    local game = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    H.eq("number", type(h:balance("copper")))
    H.eq(10, h:balance("copper"))
    H.eq("number", type(h:balance("no_such_currency")))
    H.eq(0, h:balance("no_such_currency"))
    H.expect_error_code("invalid_argument", function() h:balance(123) end)
    H.expect_error_code("invalid_argument", function() h:balance("") end)
    H.expect_error_code("invalid_argument", function() h:balance(nil) end)
    H.expect_error_code("invalid_argument", function() h:balance({}) end)
end)

H.test("§2.10 can_spend 严格 boolean：未声明 → false 字面量（非 blocked 真值表）", function()
    local game = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    local yes = h:can_spend("copper", 10)
    H.eq("boolean", type(yes))
    H.eq(true, yes)
    local no = h:can_spend("copper", 11)
    H.eq("boolean", type(no))
    H.eq(false, no)
    H.eq(true, h:can_spend("copper", 0))
    local unknown = h:can_spend("no_such_currency", 1)
    H.eq("boolean", type(unknown))
    H.eq(false, unknown)
    H.falsy(unknown, "未知币名不得返回真值")
    -- 超出安全上限的金额走量词（余额<金额 → false），镜像 spend 的 insufficient_wallet
    local huge = h:can_spend("copper", 2^60)
    H.eq("boolean", type(huge))
    H.eq(false, huge)
end)

H.test("§2.10 can_spend 形状非法 → invalid_argument", function()
    local game = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    H.expect_error_code("invalid_argument", function() h:can_spend("copper", -1) end)
    H.expect_error_code("invalid_argument", function() h:can_spend("copper", 1.5) end)
    H.expect_error_code("invalid_argument", function() h:can_spend("copper", "3") end)
    H.expect_error_code("invalid_argument", function() h:can_spend(9, 1) end)
    H.expect_error_code("invalid_argument", function() h:can_spend("", 1) end)
    H.expect_error_code("invalid_argument", function() h:can_spend(nil, 1) end)
end)

H.test("§2.10 判定次序冻结：形状 → 未知 → 量词", function()
    local game = new_wallet_game(currencies(3, nil))
    local h = game:capability("wallet")
    -- 形状先于未知：未声明币名 + 非法金额 → invalid_argument（非 unknown_currency）
    H.expect_error_code("invalid_argument", function() h:grant("no_such_currency", -1) end)
    H.expect_error_code("invalid_argument", function() h:spend("no_such_currency", 1.5) end)
    H.expect_error_code("invalid_argument", function() h:can_spend("no_such_currency", 0.5) end)
    -- 未知先于量词：未声明币名 + 超上限金额 → unknown_currency（非 wallet_overflow）
    assert_blocked(h:grant("no_such_currency", 2^60), "unknown_currency")
    -- 量词：已声明 + 超上限发放 → wallet_overflow；已声明 + 超上限消耗 → insufficient_wallet
    assert_blocked(h:grant("copper", 2^60), "wallet_overflow")
    assert_blocked(h:spend("copper", 2^60), "insufficient_wallet")
end)

------------------------------------------------------------------
-- §3.3 grant/spend 全分支：成功提交、blocked 零改动、事件 payload
------------------------------------------------------------------

H.test("§3.3 grant 成功：提交、result 形状、wallet_changed payload（delta=+amount）", function()
    local game, events = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    local res = h:grant("copper", 5)
    H.truthy(res.success == true)
    H.eq("granted", res.outcome)
    H.truthy(type(res.message) == "string" and res.message ~= "", "成功 result 应有消息")
    H.truthy(type(res.lines) == "table", "result 应带 lines")
    H.eq(15, h:balance("copper"))
    H.eq(1, #events)
    H.eq("wallet_changed", events[1].name)
    assert_deep_eq({ currency = "copper", delta = 5, balance = 15 }, events[1].payload,
        "事件 payload 形状冻结")
end)

H.test("§3.3 grant blocked：unknown_currency / wallet_overflow，零改动且无事件", function()
    local game, events = new_wallet_game(currencies(MAX_SAFE, nil))
    local h = game:capability("wallet")
    local before = h:balances_view()
    assert_blocked(h:grant("no_such_currency", 5), "unknown_currency")
    assert_deep_eq(before, h:balances_view(), "blocked 后状态零变化")
    H.eq(0, #events)
    assert_blocked(h:grant("copper", 1), "wallet_overflow", "余额已在上限，再发即溢出")
    H.eq(MAX_SAFE, h:balance("copper"))
    assert_deep_eq(before, h:balances_view(), "溢出拒绝后零改动")
    H.eq(0, #events)
end)

H.test("§3.3 溢出边界：余额+amount == 上限成功，再 +1 → wallet_overflow", function()
    local game = new_wallet_game(currencies(MAX_SAFE - 2, nil))
    local h = game:capability("wallet")
    H.truthy(h:grant("copper", 2).success)
    H.eq(MAX_SAFE, h:balance("copper"))
    assert_blocked(h:grant("copper", 1), "wallet_overflow")
    H.eq(MAX_SAFE, h:balance("copper"))
end)

H.test("§3.3 grant 形状非法 → invalid_argument 且零改动", function()
    local game, events = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    local before = h:balances_view()
    H.expect_error_code("invalid_argument", function() h:grant("copper", -1) end)
    H.expect_error_code("invalid_argument", function() h:grant("copper", 0.5) end)
    H.expect_error_code("invalid_argument", function() h:grant("copper", "2") end)
    H.expect_error_code("invalid_argument", function() h:grant("", 1) end)
    H.expect_error_code("invalid_argument", function() h:grant(nil, 1) end)
    H.expect_error_code("invalid_argument", function() h:grant("copper", nil) end)
    H.expect_error_code("invalid_argument", function() h:grant({}) end)
    assert_deep_eq(before, h:balances_view(), "形状非法后零改动")
    H.eq(0, #events)
end)

H.test("§3.3 grant 0：delta 0 亦发（操作成功可观察）", function()
    local game, events = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    local res = h:grant("copper", 0)
    H.truthy(res.success)
    H.eq(10, h:balance("copper"))
    H.eq(1, #events)
    assert_deep_eq({ currency = "copper", delta = 0, balance = 10 }, events[1].payload)
end)

H.test("§3.3 spend 成功：delta=-amount、事件、花光归零（键保留仍已声明）", function()
    local game, events = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    local res = h:spend("copper", 10)
    H.truthy(res.success == true)
    H.eq("spent", res.outcome)
    H.eq(0, h:balance("copper"))
    H.eq(1, #events)
    assert_deep_eq({ currency = "copper", delta = -10, balance = 0 }, events[1].payload)
    -- 归零后键保留（仍已声明）：can_spend(0)=true；再花 → insufficient 而非 unknown
    H.eq(true, h:can_spend("copper", 0))
    assert_blocked(h:spend("copper", 1), "insufficient_wallet")
    -- 部分花费：delta 为负、余额递减
    H.truthy(h:grant("copper", 3).success)
    H.truthy(h:spend("copper", 2).success)
    H.eq(1, h:balance("copper"))
    assert_deep_eq({ currency = "copper", delta = -2, balance = 1 }, events[#events].payload)
end)

H.test("§3.3 spend blocked：unknown_currency / insufficient_wallet，零改动且无事件", function()
    local game, events = new_wallet_game(currencies(3, nil))
    local h = game:capability("wallet")
    local before = h:balances_view()
    assert_blocked(h:spend("no_such_currency", 1), "unknown_currency")
    assert_blocked(h:spend("copper", 4), "insufficient_wallet")
    assert_deep_eq(before, h:balances_view(), "blocked 后状态零变化")
    H.eq(0, #events)
end)

H.test("§3.3 spend 形状非法 → invalid_argument 且零改动；spend 0 delta 0 亦发", function()
    local game, events = new_wallet_game(currencies(3, nil))
    local h = game:capability("wallet")
    local before = h:balances_view()
    H.expect_error_code("invalid_argument", function() h:spend("copper", -1) end)
    H.expect_error_code("invalid_argument", function() h:spend("copper", 1.5) end)
    H.expect_error_code("invalid_argument", function() h:spend("copper", "1") end)
    H.expect_error_code("invalid_argument", function() h:spend("", 1) end)
    H.expect_error_code("invalid_argument", function() h:spend(nil, 1) end)
    assert_deep_eq(before, h:balances_view(), "形状非法后零改动")
    H.eq(0, #events)
    local res = h:spend("copper", 0)
    H.truthy(res.success)
    H.eq(3, h:balance("copper"))
    H.eq(1, #events)
    assert_deep_eq({ currency = "copper", delta = 0, balance = 3 }, events[1].payload)
end)

H.test("§3.3 balances_view 深拷贝：改视图不影响状态，两次视图互不同表", function()
    local game = new_wallet_game(currencies(10, 2))
    local h = game:capability("wallet")
    local v1 = h:balances_view()
    assert_deep_eq({ copper = 10, gem = 2 }, v1)
    local v2 = h:balances_view()
    H.truthy(v1 ~= v2, "两次视图应为不同表（deepcopy 无别名）")
    v1.copper = 999
    v1.injected = 1
    H.eq(10, h:balance("copper"))
    H.eq(0, key_count(h:balances_view()) - 2, "视图注入不应进入状态")
    assert_deep_eq({ copper = 10, gem = 2 }, h:balances_view())
end)

H.test("调用约定：冒号（合同 §3.3 冻结）与点号（fixture 先例）均可用", function()
    local game = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    H.eq(10, h.balance("copper"))
    H.eq(true, h.can_spend("copper", 1))
    H.truthy(h.grant("copper", 1).success)
    H.eq(11, h:balance("copper"))
    H.truthy(h:spend("copper", 1).success)
    H.eq(10, h:balance("copper"))
end)

------------------------------------------------------------------
-- §3.6 存档：save_data / validate / load_data（经底座 restore）与存档往返
------------------------------------------------------------------

H.test("§3.6 save_data -> deepcopy{balances=...}；game:save 组包 version=1；无别名泄漏", function()
    local game = new_wallet_game(currencies(10, 0))
    local h = game:capability("wallet")
    local data = h:save_data()
    assert_deep_eq({ balances = { copper = 10, gem = 0 } }, data)
    data.balances.copper = 999
    H.eq(10, h:balance("copper"), "改 save_data 返回值不影响 live")
    local record = game:save()
    H.eq(1, record.sections.wallet.version)
    assert_deep_eq({ balances = { copper = 10, gem = 0 } }, record.sections.wallet.data)
    record.sections.wallet.data.balances.copper = 999
    H.eq(10, h:balance("copper"), "改 record 不影响 live")
end)

H.test("§3.6 multi.restore 存档往返：余额一致、restore 后可继续变更与再存档", function()
    local game = new_wallet_game(currencies(10, 2), "roundtrip-game")
    local h = game:capability("wallet")
    H.truthy(h:grant("copper", 5).success) -- copper 15
    H.truthy(h:spend("gem", 1).success)    -- gem 1
    local record = game:save()
    local game2 = multi_restore(record, "roundtrip-game")
    local h2 = game2:capability("wallet")
    H.eq(15, h2:balance("copper"))
    H.eq(1, h2:balance("gem"))
    local events2 = {}
    game2:on_event(function(event, payload)
        events2[#events2 + 1] = { name = event, payload = payload }
    end)
    H.truthy(h2:grant("gem", 4).success)
    H.eq(5, h2:balance("gem"))
    H.eq(1, #events2)
    assert_deep_eq({ currency = "gem", delta = 4, balance = 5 }, events2[1].payload)
    local record2 = game2:save()
    H.eq(1, record2.sections.wallet.version)
    assert_deep_eq({ balances = { copper = 15, gem = 5 } }, record2.sections.wallet.data)
end)

H.test("§3.6 load_data 清-重填：存档无的币种键不残留（未声明），存档值覆盖初始值", function()
    local record = {
        format = "multi-game",
        version = 1,
        game_id = "wallet-replace",
        sections = {
            wallet = { version = 1, data = { balances = { copper = 7 } } },
        },
    }
    -- content 声明 copper=100/gem=50，但 restore 以档为准：清-重填而非合并
    local game = require("kernel.multi.game").restore(record, {
        capabilities = { wallet.def() },
        content = { wallet = { currencies = { copper = 100, gem = 50 } } },
    })
    local h = game:capability("wallet")
    H.eq(7, h:balance("copper"))
    H.eq(0, h:balance("gem"))
    H.eq(false, h:can_spend("gem", 0))
    assert_blocked(h:grant("gem", 1), "unknown_currency", "档外币种不残留")
    assert_blocked(h:spend("gem", 1), "unknown_currency")
end)

H.test("§3.6 validate：好档 nil；坏档逐分支消息含字段名与实际值", function()
    local game = new_wallet_game(currencies(10, nil))
    local h = game:capability("wallet")
    H.falsy(h:validate({ balances = { copper = 10, gem = 0 } }), "好档应通过（返回 nil）")
    H.falsy(h:validate({ balances = {} }), "空 balances 应通过")
    H.falsy(h.validate({ balances = { copper = 1 } }), "点号调用约定亦应通过")
    H.truthy(h:validate("junk") ~= nil, "data 非表应拒")
    H.truthy(h:validate(nil) ~= nil, "data 缺失应拒")
    H.truthy(h:validate({}) ~= nil, "balances 缺失应拒")
    local cases = {
        { balances = "junk" },       -- balances 非表
        { balances = { [1] = 5 } },  -- 键非字符串
        { balances = { [""] = 5 } }, -- 键空串
        { balances = { copper = -1 } },  -- 负余额
        { balances = { copper = 1.5 } }, -- 非整数
        { balances = { copper = "10" } },-- 非数值
    }
    for _, data in ipairs(cases) do
        local message = h:validate(data)
        H.truthy(type(message) == "string" and message ~= "",
            "坏档应返回消息：" .. to_text(data))
        H.truthy(string.find(message, "balances", 1, true) ~= nil,
            "消息应含字段名 balances：" .. message)
    end
    local neg = h:validate({ balances = { copper = -1 } })
    H.truthy(string.find(neg, "copper", 1, true) ~= nil,
        "消息应含实际币名：" .. neg)
end)

H.test("§3.6 坏档经底座 restore → save_invalid（能力不重复实现拦截）", function()
    local function make_record(balances, version)
        return {
            format = "multi-game",
            version = 1,
            game_id = "wallet-bad",
            sections = { wallet = { version = version or 1, data = { balances = balances } } },
        }
    end
    local err = H.expect_error_code("save_invalid", function()
        multi_restore(make_record({ copper = -1 }), "wallet-bad")
    end)
    H.truthy(string.find(err.message, "balances", 1, true) ~= nil,
        "save_invalid 消息应含字段名：" .. err.message)
    H.expect_error_code("save_invalid", function()
        multi_restore(make_record("junk"), "wallet-bad")
    end)
    H.expect_error_code("save_invalid", function()
        multi_restore(make_record({ [2] = 7 }), "wallet-bad")
    end)
    H.expect_error_code("save_invalid", function()
        multi_restore(make_record({ copper = 0.5 }), "wallet-bad")
    end)
    H.expect_error_code("save_invalid", function()
        multi_restore(make_record({ copper = 1 }, 2), "wallet-bad")
    end)
end)

H.test("§3.6 跨 game_id 隔离：异名 game_id 读档被拒（底座 save_invalid）", function()
    local game = new_wallet_game(currencies(10, nil), "wallet-isolation")
    local record = game:save()
    H.expect_error_code("save_invalid", function()
        multi_restore(record, "another-game")
    end)
end)

------------------------------------------------------------------
-- §4① 终检：全部依赖（含 kernel.multi.game）经清缓存重载真链路后仍无 legacy 键
-- （接线理由同上：暖态下被禁键可由先行文件合法在场，须先清缓存再走
-- new_game/publish/save/restore 全链路复断言，对齐 inventory 单测同位先例）
------------------------------------------------------------------

H.test("§4① 单测全部依赖加载后 package.loaded 仍无 legacy 十模块键（清缓存重载）", function()
    for _, name in ipairs(LEGACY_MODULES) do
        package.loaded[name] = nil
    end
    for _, name in ipairs({
        "kernel.util",
        "kernel.multi.capability", "kernel.multi.game",
        "kernel.multi.save_sections", "kernel.multi.session_state",
        "kernel.multi.resources.wallet",
    }) do
        package.loaded[name] = nil
    end
    local fresh = require("kernel.multi.resources.wallet")
    local fresh_multi = require("kernel.multi.game")
    assert_no_legacy("wallet 及其全部依赖重载后")
    -- 全链路复断言（setup/publish/save/restore 均经底座）
    local game = fresh_multi.new_game({
        game_id = "wallet-isolation",
        capabilities = { fresh.def() },
        content = { wallet = { currencies = { copper = 5 } } },
        listeners = { function(event, payload) end },
    })
    H.truthy(game:capability("wallet"):grant("copper", 1).success == true,
        "全链路前应可发放（会话可用性对照）")
    local record = game:save()
    game:shutdown()
    local game2 = fresh_multi.restore(record, {
        capabilities = { fresh.def() },
        content = { wallet = { currencies = { copper = 5 } } },
    })
    H.truthy(game2:capability("wallet"):spend("copper", 2).success == true,
        "restore 后应可继续消耗")
    game2:shutdown()
    assert_no_legacy("wallet 全链路后")
end)
