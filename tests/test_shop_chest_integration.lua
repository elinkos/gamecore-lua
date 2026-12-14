-- tests/test_shop_chest_integration.lua -- 商铺与储物箱端到端集成（合同
-- .zcode/shop-chest-contract.md §9 集成面，S3；真实装配 shop/chest/资源族实体）。
-- 不接 run_tests.lua 单文件定向运行亦兼容公共入口（接线归集成者）；文件尾输出
-- TESTS-SHOP-CHEST-INTEGRATION 汇总行（收尾协议同 test_multi_clock.lua 先例）。
--
-- 用例组：
--   ① shop+chest 同会话共存互不干扰（购买→存入→出售混合流；两侧状态独立）
--   ② 资源族+shop+chest 全存档回环（五能力一档；restore 逐节恢复 + load 期零事件）
--   ③ 注册序错误 unknown_capability 兜底（缺 transact/缺 inventory/缺 inventory 的 chest）
--   ④ 回执生命周期与披露边界（transact:run→committed/notified=true；chest 转移→
--      receipt=nil 且不重放旧通知；再跑 transact 回执恢复；blocked→committed=false）
--   ⑤ story+resources+chest 组合回归（story transact 命令→回执；chest 转移清回执；
--      存档→restore→回执机制恢复；story/chest 各节同档共存）。story 命令恢复
--      （applied_command/resume）的深度回归由套件既有 test_story_command_recovery.lua
--      与 test_story_resources.lua 承担（集成者全量回归复验零回归）。

local H = require("tests.helpers")
local util = require("kernel.util")

------------------------------------------------------------------
-- 静态守卫工具（test_shop_chest.lua 同口径）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs({
        "kernel.multi.capability", "kernel.multi.game",
        "kernel.multi.save_sections", "kernel.multi.session_state",
        "kernel.multi.resources.wallet", "kernel.multi.resources.inventory",
        "kernel.multi.resources.transact", "kernel.multi.resources.txn_gate",
        "kernel.multi.resources.shop", "kernel.multi.resources.chest",
        "kernel.multi.story", "kernel.multi.story_resources",
    }) do package.loaded[name] = nil end
end

local function count_ev(list, name)
    local n = 0
    for _, v in ipairs(list) do
        if v == name then n = n + 1 end
    end
    return n
end

clear_cache()
local multi = require("kernel.multi.game")
local inventory_cap = require("kernel.multi.resources.inventory")
local wallet_cap = require("kernel.multi.resources.wallet")
local transact_cap = require("kernel.multi.resources.transact")
local txn_gate = require("kernel.multi.resources.txn_gate")
local shop_cap = require("kernel.multi.resources.shop")
local chest_cap = require("kernel.multi.resources.chest")

------------------------------------------------------------------
-- 内容与装配（注册序 §2：inventory、wallet → transact → shop；inventory → chest）
------------------------------------------------------------------

local CONTENT = {
    wallet = { currencies = { coin = 1000, gem = 50 } },
    inventory = { items = {
        potion = { name = "药水", stack_limit = 10 },
        sword = { name = "剑" },
        relic = { name = "遗物", stack_limit = 1 },
    } },
    shop = {
        shops = {
            general = { products = {
                { item = "potion", price = { coin = 30, gem = 2 } },
                { item = "sword", price = { coin = 200 }, purchase_limit = 2 },
                { item = "relic", price = { gem = 10 } },
            } },
        },
        sell = {
            potion = { currency = "coin", unit_price = 15 },
            sword = { currency = "coin", unit_price = 90 },
            relic = { currency = "gem", unit_price = 0 },
        },
    },
    chest = { capacity = 8, excluded = { relic = true } },
}

local function new_session(game_id, content, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = {
            inventory_cap.def(),
            wallet_cap.def(),
            transact_cap.def(),
            shop_cap.def(),
            chest_cap.def(),
        },
        content = content or CONTENT,
        listeners = listeners,
    }
end

H.test("① shop+chest 同会话共存互不干扰：购买→存入→出售混合流，两侧状态独立", function()
    local game = new_session("co-exist")
    local shop = game:capability("shop")
    local chest = game:capability("chest")
    local inv = game:capability("inventory")
    local wallet = game:capability("wallet")
    -- 购买 3 药水（gem 计价 6）→ 存入 2 → 出售剩余 1。
    H.truthy(shop:buy("general", 1, 3, "gem").success == true, "buy potion ×3")
    H.truthy(chest:deposit("potion", 2).success == true, "deposit 2 入箱")
    H.truthy(shop:sell("potion", 1).success == true, "sell 剩余 1")
    -- 三方状态精确且互不串扰。
    H.eq(44, wallet:balance("gem"), "gem：50-6=44（出售走 coin 不动 gem）")
    H.eq(1015, wallet:balance("coin"), "coin：1000+15（卖 1 药水）")
    H.eq(0, inv:count("potion"), "库存 potion 清零（3-2-1）")
    H.eq(2, chest:stored_count(), "箱 potion 2（shop 计数不进箱）")
    H.eq(3, shop:offers("general").products[1].purchased,
        "shop 购买计数不受 chest 转移影响")
    H.eq(0, shop:offers("general").products[1].remaining_limit == nil and 0 or 1,
        "potion 不限购 remaining=nil")
    -- chest 转移零 shop 事件、shop 购买零 chest_changed。
    local events = {}
    local game2 = new_session("co-exist-b", nil, { function(ev) events[#events + 1] = ev end })
    local shop2 = game2:capability("shop")
    local chest2 = game2:capability("chest")
    game2:capability("inventory"):add("potion", 5)
    chest2:deposit("potion", 1)
    H.eq(1, count_ev(events, "chest_changed"),
        "deposit 恰一次 chest_changed（通知段缓冲送达）")
    shop2:buy("general", 1, 1)
    H.eq(1, count_ev(events, "chest_changed"),
        "shop buy 零 chest_changed（shop 自身零事件）")
end)

H.test("② 资源族+shop+chest 全存档回环：五能力一档逐节恢复 + load 期零事件", function()
    local game = new_session("full-loop")
    local shop = game:capability("shop")
    local chest = game:capability("chest")
    local inv = game:capability("inventory")
    local wallet = game:capability("wallet")
    shop:buy("general", 1, 2) -- potion ×2 = 60 coin
    inv:add("sword", 4)
    chest:deposit("sword", 3)
    chest:set_capacity(6)
    local record = game:save()
    -- 节齐备（五能力各一节）。
    local names = {}
    for name in pairs(record.sections) do names[#names + 1] = name end
    table.sort(names)
    H.eq("chest,inventory,shop,transact,wallet", table.concat(names, ","),
        "存档节恰五能力（字节序）")
    -- restore：load 期零事件 + 逐节恢复。
    local load_events = 0
    local game2 = multi.restore(record, {
        capabilities = {
            inventory_cap.def(), wallet_cap.def(), transact_cap.def(),
            shop_cap.def(), chest_cap.def(),
        },
        content = CONTENT,
        listeners = { function() load_events = load_events + 1 end },
    })
    H.eq(0, load_events, "load 期零事件")
    local shop2 = game2:capability("shop")
    local chest2 = game2:capability("chest")
    local inv2 = game2:capability("inventory")
    local wallet2 = game2:capability("wallet")
    H.eq(940, wallet2:balance("coin"), "恢复钱包（1000-60）")
    H.eq(2, inv2:count("potion"), "恢复库存（购买所得）")
    H.eq(1, inv2:count("sword"), "恢复库存（4-3 存箱）")
    H.eq(6, chest2:capacity(), "恢复 capacity（set_capacity 6）")
    H.eq(3, chest2:stored_count(), "恢复箱内")
    H.eq(2, shop2:offers("general").products[1].purchased, "恢复购买计数")
    -- 恢复后继续交易/转移（回环后能力活着）。
    H.truthy(chest2:withdraw("sword", 1).success == true, "恢复后可 withdraw")
    H.truthy(shop2:buy("general", 1, 1, "gem").success == true, "恢复后可 buy")
end)

H.test("③ 注册序错误 unknown_capability 兜底（capability.lua:93-96）", function()
    -- shop 缺 transact。
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "order-shop",
        capabilities = { inventory_cap.def(), wallet_cap.def(), shop_cap.def() },
        content = CONTENT,
    })
    -- chest 缺 inventory。
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "order-chest",
        capabilities = { wallet_cap.def(), chest_cap.def() },
        content = CONTENT,
    })
    -- shop 先于 inventory 注册（requires 引用未注册名）。
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "order-early",
        capabilities = { shop_cap.def(), inventory_cap.def(), wallet_cap.def(),
            transact_cap.def() },
        content = CONTENT,
    })
end)

H.test("④ 回执生命周期与披露边界：transact↔chest 交替，receipt 语义精确", function()
    local game = new_session("receipt-main")
    local chest = game:capability("chest")
    local transact = game:capability("transact")
    local inv = game:capability("inventory")
    H.falsy(txn_gate.receipt(game._state) ~= nil, "初始无回执")
    -- transact:run → committed=true, notified=true。
    H.truthy(transact:run({ charge = { coin = 10 } }).success == true, "transact run")
    local r1 = txn_gate.receipt(game._state)
    H.truthy(r1.committed == true and r1.notified == true, "回执完整完成形态")
    -- chest 转移 → begin 清回执（已披露副作用）：receipt=nil；且不重放旧通知
    -- （chest_changed 只发本转移的一次）。
    inv:add("sword", 2)
    local chest_events = 0
    game:on_event(function(ev)
        if ev == "chest_changed" then chest_events = chest_events + 1 end
    end)
    H.truthy(chest:deposit("sword", 1).success == true, "chest deposit")
    H.falsy(txn_gate.receipt(game._state) ~= nil,
        "chest 转移后 receipt=nil（txn_gate.begin 清回执，§5 披露）")
    H.eq(1, chest_events, "无重放：旧事务通知不因 chest 转移补送")
    -- 再跑 transact：回执恢复。
    H.truthy(transact:run({ grant_currencies = { coin = 5 } }).success == true,
        "再次 transact")
    local r2 = txn_gate.receipt(game._state)
    H.truthy(r2.committed == true and r2.notified == true, "回执恢复完整形态")
    -- 业务 blocked → committed=false。
    local res_blk = transact:run({ charge = { coin = 10 ^ 15 } })
    H.falsy(res_blk.success, "余额不足 blocked")
    local r3 = txn_gate.receipt(game._state)
    H.truthy(r3.committed == false, "blocked 回执 committed=false（重试语义）")
end)

H.test("⑤ story+resources+chest 组合回归：story 命令回执/chest 清回执/存档 restore 各节共存", function()
    local story_cap = require("kernel.multi.story")
    local rules_cap = require("kernel.multi.resources.rules")
    local story_resources = require("kernel.multi.story_resources")
    -- story 文档：对白 → 选择（选项1=transact 购钥匙）→ 对白。
    local DOC = { version = 1, segments = {
        {
            name = "gate",
            steps = {
                { kind = "dialogue", speaker = "守门人", text = "付 30 币可入。" },
                {
                    kind = "choice",
                    prompt = { speaker = "守门人", text = "怎么过？" },
                    options = {
                        { text = "付钱", steps = {
                            { kind = "command", name = "transact", args = { {
                                effects = { charge = { coin = 30 },
                                    grant_items = { key = 1 } },
                            } } },
                            { kind = "dialogue", speaker = "旁白", text = "钥匙到手。" },
                        } },
                        { text = "离开", steps = {
                            { kind = "dialogue", speaker = "旁白", text = "回头见。" },
                        } },
                    },
                },
            },
        },
    } }
    local CONTENT_STORY = {
        story_segments = DOC,
        wallet = { currencies = { coin = 100 } },
        inventory = { items = {
            key = { name = "钥匙" }, potion = { name = "药水", stack_limit = 10 },
        } },
        chest = { capacity = 10 },
    }
    local kit = story_resources.wire{ effects = true }
    local game = multi.new_game{
        game_id = "story-chest",
        capabilities = {
            story_cap.def{
                predicates = kit.predicates, commands = kit.commands,
                variables = kit.variables,
            },
            wallet_cap.def(),
            inventory_cap.def(),
            transact_cap.def(),
            rules_cap.def(),
            chest_cap.def(),
            story_resources.def{ kit = kit, effects = true },
        },
        content = CONTENT_STORY,
    }
    local story = game:capability("story")
    local chest = game:capability("chest")
    local wallet = game:capability("wallet")
    local inv = game:capability("inventory")
    -- story 命令（transact 效果）→ 回执完整完成。
    story:start("gate") -- 对白 prompt gate#1
    story:reply("gate#1") -- 推进至选择 prompt gate#2
    story:reply("gate#2", 1) -- 选项 1：transact 扣 30 发钥匙
    H.eq(70, wallet:balance("coin"), "story 命令扣款 30")
    H.eq(1, inv:count("key"), "story 命令发钥匙")
    local r_cmd = txn_gate.receipt(game._state)
    H.truthy(type(r_cmd) == "table" and r_cmd.committed == true and r_cmd.notified == true,
        "story 命令后回执 committed=true,notified=true")
    -- chest 转移（同会话）→ begin 清回执（披露边界）；story 状态不受影响。
    inv:add("potion", 2)
    H.truthy(chest:deposit("potion", 2).success == true, "chest deposit")
    H.falsy(txn_gate.receipt(game._state) ~= nil, "chest 转移清回执（§5 披露）")
    -- 存档 → restore（story/chest/wallet/inventory 各节同档共存，load 期零事件）。
    local record = game:save()
    local load_events = 0
    local kit2 = story_resources.wire{ effects = true }
    local game2 = multi.restore(record, {
        capabilities = {
            story_cap.def{
                predicates = kit2.predicates, commands = kit2.commands,
                variables = kit2.variables,
            },
            wallet_cap.def(),
            inventory_cap.def(),
            transact_cap.def(),
            rules_cap.def(),
            chest_cap.def(),
            story_resources.def{ kit = kit2, effects = true },
        },
        content = CONTENT_STORY,
        listeners = { function() load_events = load_events + 1 end },
    })
    H.eq(0, load_events, "load 期零事件")
    H.eq(70, game2:capability("wallet"):balance("coin"), "恢复钱包")
    H.eq(1, game2:capability("inventory"):count("key"), "恢复钥匙")
    H.eq(2, game2:capability("chest"):stored_count(), "恢复箱内")
    -- 恢复后回执机制恢复：chest 转移仍清回执、transact run 仍写回执（回归面）。
    H.falsy(txn_gate.receipt(game2._state) ~= nil, "新会话无陈旧回执")
    game2:capability("chest"):withdraw("potion", 1)
    H.falsy(txn_gate.receipt(game2._state) ~= nil, "恢复后 chest 转移仍不写回执")
    H.truthy(game2:capability("transact"):run({ charge = { coin = 1 } }).success == true,
        "恢复后 transact 可跑")
    local r_after = txn_gate.receipt(game2._state)
    H.truthy(type(r_after) == "table" and r_after.committed == true
        and r_after.notified == true, "恢复后 transact 回执恢复完整形态")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-SHOP-CHEST-INTEGRATION PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
