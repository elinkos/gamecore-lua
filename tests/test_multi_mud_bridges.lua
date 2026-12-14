-- tests/test_multi_mud_bridges.lua -- 三桥组合验收（合同 .zcode/optional-mud-contract.md §12）。
-- 五组验收：①mud_story 桥 ②mud_clock 桥 ③mud_resources 桥 ④双会话隔离与 kit 耗材守卫
-- ⑤三桥齐全组合端到端。回归与静态守卫由 tests/test_multi_mud.lua（①b）与
-- .zcode/verify_optional_mud.py 编排承担。
-- 装配约定：每会话每桥恰一只 wire() kit，同一 kit 同时传 mud.def 与桥 def（kit 惰性
-- 解析跨深拷贝存活——分叉两只 kit 会使 mud 端口闭包解析到未绑定 kit）。

local H = require("tests.helpers")
local util = require("kernel.util")
local F = require("tests.fixtures.multi_mud")
local multi = require("kernel.multi.game")
local mud_cap = require("kernel.multi.mud")
local mud_story = require("kernel.multi.mud_story")
local mud_clock = require("kernel.multi.mud_clock")
local mud_resources = require("kernel.multi.mud_resources")
local story_cap = require("kernel.multi.story")
local clock_cap = require("kernel.multi.clock")
local wallet_cap = require("kernel.multi.resources.wallet")
local inventory_cap = require("kernel.multi.resources.inventory")
local transact_cap = require("kernel.multi.resources.transact")
local rules_cap = require("kernel.multi.resources.rules")

------------------------------------------------------------------
-- 会话装配助手（每会话每桥一只 kit；restore 重新 wire）
------------------------------------------------------------------

local function new_story_combo(game_id, rooms, doc, opts)
    opts = opts or {}
    local kit = mud_story.wire()
    local game = multi.new_game({
        game_id = game_id,
        capabilities = {
            story_cap.def({}),
            mud_cap.def({ story_kit = kit, initial_room_id = opts.initial_room_id }),
            mud_story.def({ kit = kit }),
        },
        content = F.content_story(rooms, doc),
    })
    return game, kit
end

local function new_clock_combo(game_id, rooms, opts)
    opts = opts or {}
    local kit = mud_clock.wire()
    local game = multi.new_game({
        game_id = game_id,
        capabilities = {
            clock_cap.def({}),
            mud_cap.def({ clock_kit = kit, initial_room_id = opts.initial_room_id }),
            mud_clock.def({ kit = kit }),
        },
        content = F.content(rooms),
    })
    return game, kit
end

-- 资源组合（transact 桥 effects=true；coin 初始余额）。
local function new_res_combo(game_id, rooms, coin, listeners)
    local kit = mud_resources.wire({ effects = true })
    local game = multi.new_game({
        game_id = game_id,
        capabilities = {
            wallet_cap.def(),
            inventory_cap.def(),
            transact_cap.def(),
            rules_cap.def(),
            mud_cap.def({ resources_kit = kit, initial_room_id = "hall" }),
            mud_resources.def({ kit = kit, effects = true }),
        },
        content = F.content_res(rooms, coin),
        listeners = listeners,
    })
    return game, kit
end

-- 三桥齐全组合（全 content 切片）。
local function new_full_combo(game_id, listeners)
    local story_kit = mud_story.wire()
    local clock_kit = mud_clock.wire()
    local res_kit = mud_resources.wire({ effects = true })
    local game = multi.new_game({
        game_id = game_id,
        capabilities = {
            story_cap.def({}),
            clock_cap.def({}),
            wallet_cap.def(),
            inventory_cap.def(),
            transact_cap.def(),
            rules_cap.def(),
            mud_cap.def({ story_kit = story_kit, clock_kit = clock_kit,
                resources_kit = res_kit, initial_room_id = "hall" }),
            mud_story.def({ kit = story_kit }),
            mud_clock.def({ kit = clock_kit }),
            mud_resources.def({ kit = res_kit, effects = true }),
        },
        content = {
            mud_rooms = F.rooms_all(),
            story_segments = F.DOC_SHRINE,
            wallet = { currencies = { coin = 5 } },
            inventory = { items = { key = { name = "铜钥匙" } } },
        },
        listeners = listeners,
    })
    return game
end

-- restore 用重装配（kit 重新 wire；每桥恰一只 kit 同传 mud.def 与桥 def——分叉 kit
-- 会使 mud 端口闭包解析到未绑定 kit）。
local function restore_full_combo(record)
    local story_kit = mud_story.wire()
    local clock_kit = mud_clock.wire()
    local res_kit = mud_resources.wire({ effects = true })
    return multi.restore(record, {
        capabilities = {
            story_cap.def({}),
            clock_cap.def({}),
            wallet_cap.def(),
            inventory_cap.def(),
            transact_cap.def(),
            rules_cap.def(),
            mud_cap.def({ story_kit = story_kit, clock_kit = clock_kit,
                resources_kit = res_kit, initial_room_id = "hall" }),
            mud_story.def({ kit = story_kit }),
            mud_clock.def({ kit = clock_kit }),
            mud_resources.def({ kit = res_kit, effects = true }),
        },
        content = {
            mud_rooms = F.rooms_all(),
            story_segments = F.DOC_SHRINE,
            wallet = { currencies = { coin = 999 } },
            inventory = { items = { key = { name = "铜钥匙" } } },
        },
    })
end

------------------------------------------------------------------
-- ① mud_story 桥
------------------------------------------------------------------

H.test("①a story 桥 flow 启动（completed 全语义）：res.story/剧情完成行/镜像旗标落 mud 节", function()
    local game = new_story_combo("mud-story-a", F.rooms_flow(), F.DOC_SHRINE,
        { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    mud:execute("go east")
    local events = {}
    game:on_event(function(ev, payload) events[#events + 1] = { ev, payload } end)
    local res = mud:execute("pray altar")
    H.truthy(res.success, "祭坛 flow 应成功: " .. tostring(res.message))
    H.eq("action_dispatched", res.outcome, "结果类型")
    H.truthy(res.story ~= nil and res.story.segment_id == "shrine_seg"
        and res.story.status == "completed", "res.story {segment_id, status=completed}")
    H.contains(res.lines, "剧情完成：shrine_seg", "completed 行（mud_engine.lua:454 parity）")
    H.truthy(story:flags_view().shrine_blessed == true, "story 节旗标 shrine_blessed")
    H.eq("shrine_seg", story:last_story_id(), "story 完成段")
    -- 镜像：story set_flag 命令步 → mud 节 flags → 镜像门（读 mud flags）可用
    res = mud:execute("mirror mirror")
    H.truthy(res.success, "镜像门应开（story→mud 旗标镜像可见）: " .. tostring(res.message))
    H.contains(res.lines, "镜像门应声而开。", "镜像门文案")
    H.truthy(#events >= 1, "flow 启动产生 story 事件（story_state_changed set_flag）")
end)

H.test("①b story 桥 flow 启动（挂起）：story_prompt 发布/忙态四入口 story_busy/只读不受限", function()
    local game = new_story_combo("mud-story-b", F.rooms_flow(), F.DOC_GATE,
        { initial_room_id = "hall" })
    local mud = game:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    mud:execute("go east")
    local view = mud:build_room_view("vault")
    local found = false
    for _, action in ipairs(view.actions) do
        if action.id == "interact:pray:shrine" then
            found = true
            H.contains(action.preview_lines, "执行剧情：shrine_seg", "视图 flow 预览行")
        end
    end
    H.truthy(found, "视图含祭坛行动")
    local res = mud:execute("pray altar")
    H.truthy(res.success, "祭坛 flow 应成功（挂起）")
    H.truthy(res.story ~= nil and res.story.status == "prompt"
        and res.story.prompt ~= nil, "res.story {status=prompt, prompt}")
    H.truthy(game:capability("story"):is_busy(), "story 挂起中")
    res = mud:execute("look")
    H.falsy(res.success, "忙态 execute 应拒绝")
    H.eq("story_busy", res.code, "错误码")
    H.contains(res.lines, "剧情正在进行，请先回应当前提示。", "忙态文案")
    res = mud:execute_action("look")
    H.falsy(res.success, "忙态 execute_action 应拒绝")
    H.eq("story_busy", res.code, "错误码")
    res = mud:enter_room("hall")
    H.falsy(res.success, "忙态 enter_room 应拒绝")
    H.eq("story_busy", res.code, "错误码")
    res = mud:ensure_initial_room()
    H.falsy(res.success, "忙态 ensure_initial_room 应拒绝")
    H.eq("story_busy", res.code, "错误码")
    H.truthy(mud:build_room_view("vault") ~= nil, "忙态只读视图不受限")
    local story_h = game:capability("story")
    for i = 1, 3 do
        if not story_h:is_busy() then break end
        local prompt = story_h:pending_prompt()
        H.truthy(prompt ~= nil, "busy 应有 pending 提示")
        local payload = prompt.kind == "choice" and 1 or nil
        local reply = story_h:reply(prompt.prompt_id, payload)
        H.truthy(reply.success, "回应应成功: " .. tostring(reply.message))
    end
    H.falsy(story_h:is_busy(), "回应完毕后空闲")
    res = mud:execute("look")
    H.truthy(res.success, "空闲后 execute 恢复")
end)

H.test("①c 镜像双向性：story→mud 落旗标；mud set_story_flag 效果回写 story 节（v2 共享根修订）", function()
    local game = new_story_combo("mud-story-c", F.rooms_flow(), F.DOC_SHRINE,
        { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    mud:execute("go east")
    -- 镜像门初始 blocked（祝福未降）
    local res = mud:execute("mirror mirror")
    H.falsy(res.success, "镜像门初始应拦截")
    H.contains(res.lines, "祭坛的祝福尚未降临。", "镜像门条件文案")
    -- story 侧显式启动（能力加载/桥接不自动执行内容——ask 明令）
    local start = story:start("shrine_seg")
    H.truthy(start.status == "completed", "祭坛段同步完成")
    -- 镜像落 mud：镜像门可用
    res = mud:execute("mirror mirror")
    H.truthy(res.success, "story→mud 镜像生效: " .. tostring(res.message))
    -- mud→story 双向可见（v2 共享根，合同 §4.4 v2 修订；原「不回写 story 节」单向
    -- 边界断言按新契约精确更新——OPTIONAL-MUD-HANDOFF.md 修订节登记）
    res = mud:execute("go west")
    res = mud:execute("pull 杆")
    H.truthy(res.success, "拉杆应成功")
    H.truthy(story:flags_view().lever_pulled == true,
        "mud set_story_flag 回写 story 节（v2 双向一致）")
    -- mud 侧旗标条件面生效：机关门（has_story_flag lever_pulled）可用
    res = mud:execute("open 机关")
    H.truthy(res.success, "mud 旗标条件面生效（机关门可用）")
end)

H.test("①d 未注册 story → unknown_capability（注册期，capability.lua:93-96）", function()
    local kit = mud_story.wire()
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "mud-story-nodep",
        capabilities = { mud_cap.def({ story_kit = kit }), mud_story.def({ kit = kit }) },
        content = F.content(F.rooms_base()),
    })
end)

H.test("①e 桥 def 形状：缺 kit/非 wire 产物/未知键/模式不一致 → invalid_argument", function()
    H.expect_error_code("invalid_argument", mud_story.def, {})
    H.expect_error_code("invalid_argument", mud_story.def, { kit = { nope = 1 } })
    H.expect_error_code("invalid_argument", mud_story.def, { kit = mud_story.wire(), extra = 1 })
    H.expect_error_code("invalid_argument", mud_clock.def, {})
    H.expect_error_code("invalid_argument", mud_clock.def, { kit = { nope = 1 } })
    H.expect_error_code("invalid_argument", mud_resources.def, {})
    H.expect_error_code("invalid_argument", mud_resources.def, { kit = { nope = 1 } })
    H.expect_error_code("invalid_argument", mud_resources.def,
        { kit = mud_resources.wire({ effects = true }) })
    H.expect_error_code("invalid_argument", mud_resources.def,
        { kit = mud_resources.wire({ effects = true }), effects = false })
end)

------------------------------------------------------------------
-- ② mud_clock 桥
------------------------------------------------------------------

H.test("②a time_slot 条件：缺省时辰（chen=4）命中/推进后拦截/默认文案逐字", function()
    local game = new_clock_combo("mud-clock-a", F.rooms_clock(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    mud:execute("go east")
    local res = mud:execute("knock hour")
    H.truthy(res.success, "缺省时辰命中: " .. tostring(res.message))
    H.contains(res.lines, "门上时辰吻合。", "时辰门文案")
    res = mud:execute("flip glass")
    H.truthy(res.success, "沙漏应成功")
    res = mud:execute("knock hour")
    H.falsy(res.success, "时辰不符应拦截")
    H.eq("condition_not_met", res.code, "错误码")
    H.contains(res.lines, "当前时辰必须为：mao/chen。", "默认文案逐字（mud_conditions.lua:41）")
end)

H.test("②b 冷却数学：absolute_slots+cooldown 截止/独立 cooldownBehavior=show/解除恢复/自定义文案", function()
    local game = new_clock_combo("mud-clock-b", F.rooms_clock(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    local clock = game:capability("clock")
    mud:execute("go east")
    local abs0 = clock:absolute_slots(clock:snapshot())
    local res = mud:execute("cool cool")
    H.truthy(res.success, "冷却闸首次应成功")
    H.contains(res.lines, "冷却闸缓缓开启。", "冷却闸文案")
    local rec = game:save()
    H.truthy(rec.sections.mud.data.cooldowns["mud:vault|cool_lever"] == abs0 + 3,
        "冷却截止数学（record_execution parity）")
    res = mud:execute("cool cool")
    H.falsy(res.success, "冷却中应拦截")
    H.eq("cooldown", res.code, "错误码")
    H.contains(res.lines, "闸门还在咬合。", "自定义冷却文案")
    local view = mud:build_room_view("vault")
    local visible = false
    for _, action in ipairs(view.actions) do
        if action.id == "interact:cool:cool_lever" then
            visible = true
            H.falsy(action.is_available, "冷却期行动不可用")
            H.eq("cooldown", action.blocked_code, "行动 blocked_code")
        end
    end
    H.truthy(visible, "cooldownBehavior=show 冷却期可见")
    clock:advance_time_slots(3)
    res = mud:execute("cool cool")
    H.truthy(res.success, "冷却解除后再用应成功")
    local abs1 = clock:absolute_slots(clock:snapshot())
    local rec2 = game:save()
    H.truthy(rec2.sections.mud.data.cooldowns["mud:vault|cool_lever"] == abs1 + 3,
        "二次冷却截止数学")
end)

H.test("②c cooldownBehavior=hide：冷却期 look/视图不可见，解除后恢复", function()
    local game = new_clock_combo("mud-clock-c", F.rooms_clock(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    local clock = game:capability("clock")
    mud:execute("go east")
    local res = mud:execute("cool hidden_cool")
    H.truthy(res.success, "隐蔽闸首次应成功")
    local look_res = mud:execute("look")
    H.not_contains(look_res.lines, "隐蔽闸", "冷却 hide 后 look 不列")
    H.truthy(mud:build_room_view("vault") ~= nil, "视图可构建")
    clock:advance_time_slots(2)
    res = mud:execute("cool hidden_cool")
    H.truthy(res.success, "冷却解除后应可用")
end)

H.test("②d advance_time：consumed 数学/clock_changed 事件数（ts=2 一次；ts+dd 两次 diverge）", function()
    local game = new_clock_combo("mud-clock-d", F.rooms_clock(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    local clock = game:capability("clock")
    local clock_events = 0
    game:on_event(function(ev) if ev == "clock_changed" then clock_events = clock_events + 1 end end)
    mud:execute("go east")
    local snap0 = clock:snapshot()
    local res = mud:execute("flip glass") -- timeSlots=2
    H.truthy(res.success, "沙漏应成功")
    H.eq(2, res.consumed_time_slots, "consumed_time_slots=2")
    local snap1 = clock:snapshot()
    H.truthy((snap1.year * 10000 + snap1.month * 100 + snap1.day) * 100 + snap1.time_slot
        == ((snap0.year * 10000 + snap0.month * 100 + snap0.day) * 100 + snap0.time_slot + 2),
        "活时钟推进恰 2 时辰（clock 能力冻结面）")
    H.eq(1, clock_events, "ts-only → 恰一次 clock_changed（multi/clock §3.2）")
    local events_before = clock_events
    res = mud:execute("turn dial") -- timeSlots=1, days=1
    H.truthy(res.success, "日晷应成功")
    H.eq(13, res.consumed_time_slots, "consumed = 1 + 1*12 = 13")
    H.eq(events_before + 2, clock_events, "ts 与 dd 均正 → 两次 clock_changed（有意 diverge §A）")
end)

H.test("②e clock-only 组合：mud+mud_clock+clock（无 story/resources）独立可跑+存读往返", function()
    local kit = mud_clock.wire()
    local game = multi.new_game({
        game_id = "mud-clock-e",
        capabilities = {
            clock_cap.def({}),
            mud_cap.def({ clock_kit = kit, initial_room_id = "hall" }),
            mud_clock.def({ kit = kit }),
        },
        content = F.content(F.rooms_clock()),
    })
    local mud = game:capability("mud")
    local res = mud:ensure_initial_room()
    H.truthy(res.success, "clock-only 组合初始化应成功")
    res = mud:execute("go east")
    H.truthy(res.success, "移动应成功")
    res = mud:execute("flip glass")
    H.truthy(res.success, "advance_time 应成功")
    mud:execute("cool cool")
    local rec = game:save()
    H.truthy(next(rec.sections.mud.data.cooldowns) ~= nil, "cooldowns 入档")
    -- restore 重新 wire kit（耗材不可复用）
    local kit2 = mud_clock.wire()
    local game2 = multi.restore(rec, {
        capabilities = {
            clock_cap.def({}),
            mud_cap.def({ clock_kit = kit2, initial_room_id = "hall" }),
            mud_clock.def({ kit = kit2 }),
        },
        content = F.content(F.rooms_clock()),
    })
    local mud2 = game2:capability("mud")
    H.eq("vault", mud2:current_room_id(), "恢复房间")
    local res2 = mud2:execute("cool cool")
    H.falsy(res2.success, "恢复后冷却仍生效（cooldowns 以档为准）")
    H.eq("cooldown", res2.code, "错误码")
end)

------------------------------------------------------------------
-- ③ mud_resources 桥
------------------------------------------------------------------

H.test("③a transact blocked：零资源改动/整个 interact blocked 携带原码/被拒不计数/后行文本不应用", function()
    local game = new_res_combo("mud-res-a", F.rooms_res(), 1, {})
    local mud = game:capability("mud")
    mud:ensure_initial_room()
    mud:execute("go east")
    local res = mud:execute("pay pay") -- min_balances coin=2，余额 1 → rule 条件门 blocked
    H.falsy(res.success, "资源不足应 blocked")
    H.eq("blocked", res.outcome, "outcome=blocked")
    H.eq("condition_failed", res.code, "携带原 result 码（rules.lua:309 条件门）")
    H.truthy(type(res.rule_result) == "table" and res.rule_result.code == "condition_failed",
        "blocked 携带原 result")
    H.eq(1, game:capability("wallet"):balance("coin"), "余额零改动")
    H.eq(0, game:capability("inventory"):count("key"), "库存零改动")
    local rec = game:save()
    for key, _ in pairs(rec.sections.mud.data.interactions) do
        H.fail("transact blocked 应零计数: " .. tostring(key))
    end
    -- 余额充足但 charge 超额（无条件规则）→ transact 预检 blocked insufficient_wallet
    local rules = game:capability("rules")
    local direct = rules:apply({ effects = { charge = { coin = 99 } } })
    H.falsy(direct.success, "超额扣款应 blocked")
    H.eq("insufficient_wallet", direct.code, "insufficient_wallet 原码")
    -- 免费匣（无前置条件）：transact 成功 + record_execution
    res = mud:execute("take free_key")
    H.truthy(res.success, "免费匣应成功: " .. tostring(res.message))
    H.eq(1, game:capability("inventory"):count("key"), "免费领得钥匙")
    rec = game:save()
    H.eq(1, rec.sections.mud.data.interactions["mud:vault|free_key"], "成功计数恰 1")
end)

H.test("③b transact 成功提交：声明序（transact→text）/钱包库存落账/资源事件送达", function()
    local game = new_res_combo("mud-res-b", F.rooms_res(), 5, {})
    local mud = game:capability("mud")
    mud:ensure_initial_room()
    mud:execute("go east")
    local events = {}
    game:on_event(function(ev, payload) events[#events + 1] = ev end)
    local res = mud:execute("pay pay")
    H.truthy(res.success, "捐纳门应成功: " .. tostring(res.message))
    H.contains(res.lines, "铜门开启。", "transact 后行文本按声明序应用")
    H.eq(3, game:capability("wallet"):balance("coin"), "扣款 5-2")
    H.eq(1, game:capability("inventory"):count("key"), "得钥匙 1")
    local seen = {}
    for _, name in ipairs(events) do seen[name] = true end
    H.truthy(seen["wallet_changed"], "wallet_changed 送达")
    H.truthy(seen["inventory_changed"], "inventory_changed 送达")
    H.truthy(seen["item_acquired"], "item_acquired 送达")
    local rec = game:save()
    H.eq(1, rec.sections.mud.data.interactions["mud:vault|pay_door"], "成功计数")
    H.truthy(rec.sections.mud.data.pending_rule == nil, "成功路径无恢复标记")
end)

H.test("③c 回执恢复恰一次：通知异常原值冒泡/pending_rule 持久化/恢复跳过重执行", function()
    local thrown = nil
    local listeners = { function(ev, payload)
        if ev == "item_acquired" and thrown == nil then
            thrown = { code = "listener_boom", message = "通知监听器注入异常。" }
            error(thrown, 0)
        end
    end }
    local game = new_res_combo("mud-res-c", F.rooms_res(), 0, listeners)
    local mud = game:capability("mud")
    mud:ensure_initial_room()
    mud:execute("go east")
    local ok, err = pcall(function() return mud:execute("take free_key") end)
    H.falsy(ok, "通知监听器异常应冒泡（error，非 result）")
    H.truthy(type(err) == "table" and err.code == "listener_boom",
        "原值冒泡（不转译）: " .. tostring(type(err) == "table" and err.message or err))
    H.eq(1, game:capability("inventory"):count("key"), "已提交状态完整（不回滚）")
    local rec = game:save()
    H.truthy(rec.sections.mud.data.pending_rule ~= nil
        and rec.sections.mud.data.pending_rule.key == "mud:vault|free_key",
        "pending_rule={key} 持久化（恰一次恢复标记）")
    -- 恢复会话（kit 重新 wire）：同 key interact 命中标记 → 跳过 transact 重执行、清标记、
    -- 继续 record_execution（恰一次：钥匙不翻倍、计数恰 1）
    local kit = mud_resources.wire({ effects = true })
    local game2 = multi.restore(rec, {
        capabilities = {
            wallet_cap.def(),
            inventory_cap.def(),
            transact_cap.def(),
            rules_cap.def(),
            mud_cap.def({ resources_kit = kit, initial_room_id = "hall" }),
            mud_resources.def({ kit = kit, effects = true }),
        },
        content = F.content_res(F.rooms_res(), 0),
    })
    local mud2 = game2:capability("mud")
    H.eq("vault", mud2:current_room_id(), "恢复房间")
    local res = mud2:execute("take free_key")
    H.truthy(res.success, "恢复后同 key 交互应成功（跳过已提交 transact）")
    H.eq(1, game2:capability("inventory"):count("key"), "恰一次：钥匙不重发")
    local rec2 = game2:save()
    H.eq(1, rec2.sections.mud.data.interactions["mud:vault|free_key"], "恢复后计数恰 1")
    H.truthy(rec2.sections.mud.data.pending_rule == nil, "恢复标记已清除")
    -- 未提交（blocked）不置标记：成功路径无 pending_rule（blocked 后重试属重执行语义）
    local game3 = new_res_combo("mud-res-c3", F.rooms_res(), 1, {})
    local mud3 = game3:capability("mud")
    mud3:ensure_initial_room()
    mud3:execute("go east")
    local res3 = mud3:execute("pay pay")
    H.falsy(res3.success, "资源不足 blocked（未提交）")
    local rec3 = game3:save()
    H.truthy(rec3.sections.mud.data.pending_rule == nil,
        "未提交（committed=false）不置恢复标记——恢复重执行不悄悄跳过")
end)

H.test("③d save_in_transaction：事务通知窗口内导出存档明确拒绝（story_resources.lua:401-409 范式）", function()
    local save_err = nil
    local thrown = nil
    local game_handle -- 前置声明：监听器闭包捕获本局部（后置赋值）
    local listeners = { function(ev, payload)
        if ev == "item_acquired" and thrown == nil then
            thrown = true
            local ok, err = pcall(function() return game_handle:save() end)
            if not ok and type(err) == "table" and err.code == "save_in_transaction" then
                save_err = err
            end
            error({ code = "listener_boom2", message = "注入异常。" }, 0)
        end
    end }
    game_handle = new_res_combo("mud-res-d", F.rooms_res(), 0, listeners)
    local mud = game_handle:capability("mud")
    mud:ensure_initial_room()
    mud:execute("go east")
    local ok, err = pcall(function() return mud:execute("take free_key") end)
    H.falsy(ok, "通知异常冒泡")
    H.truthy(save_err ~= nil, "事务窗口内 game:save() → save_in_transaction")
end)

H.test("③e 未声明 id 响亮拒绝 + 查询面：transact 引用未声明物品 → unknown_item；effects=false 仅查询面", function()
    local game = new_res_combo("mud-res-e", F.rooms_res(), 5, {})
    local mud = game:capability("mud")
    local rules = game:capability("rules")
    mud:ensure_initial_room()
    mud:execute("go east")
    local blocked_res = rules:apply({ effects = { grant_items = { ghost = 1 } } })
    H.falsy(blocked_res.success, "未声明物品应 blocked")
    H.eq("unknown_item", blocked_res.code, "unknown_item 响亮拒绝（inventory.lua:302 探针）")
    H.eq(0, game:capability("inventory"):count("ghost"), "未声明物品零入库")
    -- wire 模式面：effects=true 产 rules 端口；effects=false 仅查询面（rules_port=nil）
    local port_kit = mud_resources.wire({ effects = true })
    H.truthy(port_kit.rules_port ~= nil and type(port_kit.rules_port.apply) == "function"
        and type(port_kit.rules_port.receipt) == "function", "effects=true 产 rules 端口+回执面")
    local query_kit = mud_resources.wire()
    H.truthy(query_kit.rules_port == nil, "effects=false 仅查询面（rules_port=nil）")
end)

------------------------------------------------------------------
-- ④ 双会话隔离与 kit 耗材守卫
------------------------------------------------------------------

H.test("④a kit 耗材守卫：同一 kit 绑定第二会话 → invalid_argument（三桥逐一）；各自 wire 可装配", function()
    local story_kit = mud_story.wire()
    multi.new_game({
        game_id = "mud-iso-kit-a",
        capabilities = { story_cap.def({}), mud_cap.def({ story_kit = story_kit }),
            mud_story.def({ kit = story_kit }) },
        content = F.content_story(F.rooms_base(), F.DOC_SHRINE),
    })
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "mud-iso-kit-a2",
        capabilities = { story_cap.def({}), mud_cap.def({ story_kit = story_kit }),
            mud_story.def({ kit = story_kit }) },
        content = F.content_story(F.rooms_base(), F.DOC_SHRINE),
    })
    local clock_kit = mud_clock.wire()
    multi.new_game({
        game_id = "mud-iso-kit-b",
        capabilities = { clock_cap.def({}), mud_cap.def({ clock_kit = clock_kit }),
            mud_clock.def({ kit = clock_kit }) },
        content = F.content(F.rooms_base()),
    })
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "mud-iso-kit-b2",
        capabilities = { clock_cap.def({}), mud_cap.def({ clock_kit = clock_kit }),
            mud_clock.def({ kit = clock_kit }) },
        content = F.content(F.rooms_base()),
    })
    local res_kit = mud_resources.wire({ effects = true })
    multi.new_game({
        game_id = "mud-iso-kit-c",
        capabilities = { wallet_cap.def(), inventory_cap.def(), transact_cap.def(),
            rules_cap.def(), mud_cap.def({ resources_kit = res_kit }),
            mud_resources.def({ kit = res_kit, effects = true }) },
        content = F.content_res(F.rooms_base(), 0),
    })
    H.expect_error_code("invalid_argument", multi.new_game, {
        game_id = "mud-iso-kit-c2",
        capabilities = { wallet_cap.def(), inventory_cap.def(), transact_cap.def(),
            rules_cap.def(), mud_cap.def({ resources_kit = res_kit }),
            mud_resources.def({ kit = res_kit, effects = true }) },
        content = F.content_res(F.rooms_base(), 0),
    })
    -- 各自 wire 的 kit 可装配独立会话
    for i = 1, 2 do
        local kit = mud_story.wire()
        multi.new_game({
            game_id = "mud-iso-kit-d" .. i,
            capabilities = { story_cap.def({}), mud_cap.def({ story_kit = kit }),
                mud_story.def({ kit = kit }) },
            content = F.content_story(F.rooms_base(), F.DOC_SHRINE),
        })
    end
    H.truthy(true, "各自 wire 的 kit 可装配独立会话")
end)

H.test("④b 双会话隔离：独立 kit/def——状态、事件、存档互不串", function()
    local events_a, events_b = {}, {}
    local clock_kit_a, clock_kit_b = mud_clock.wire(), mud_clock.wire()
    local game_a = multi.new_game({
        game_id = "mud-iso-x",
        capabilities = { clock_cap.def({}), mud_cap.def({ clock_kit = clock_kit_a,
            initial_room_id = "hall" }), mud_clock.def({ kit = clock_kit_a }) },
        content = F.content(F.rooms_clock()),
        listeners = { function(ev) events_a[#events_a + 1] = ev end },
    })
    local game_b = multi.new_game({
        game_id = "mud-iso-x",
        capabilities = { clock_cap.def({}), mud_cap.def({ clock_kit = clock_kit_b,
            initial_room_id = "hall" }), mud_clock.def({ kit = clock_kit_b }) },
        content = F.content(F.rooms_clock()),
        listeners = { function(ev) events_b[#events_b + 1] = ev end },
    })
    local mud_a = game_a:capability("mud")
    local mud_b = game_b:capability("mud")
    H.truthy(mud_a:ensure_initial_room().success, "A 初始化应成功")
    H.truthy(mud_b:ensure_initial_room().success, "B 初始化应成功")
    mud_a:execute("go east")
    mud_a:execute("flip glass") -- A：时钟推进（clock_changed），零冷却
    mud_b:execute("go east")
    mud_b:execute("cool cool")  -- B：冷却入档，零时钟事件
    H.eq("vault", mud_a:current_room_id(), "A 房间独立推进")
    H.eq("vault", mud_b:current_room_id(), "B 房间独立推进")
    local rec_a = game_a:save()
    local rec_b = game_b:save()
    H.truthy(next(rec_a.sections.mud.data.cooldowns) == nil, "A 无冷却入档")
    H.truthy(rec_b.sections.mud.data.cooldowns["mud:vault|cool_lever"] ~= nil, "B 冷却入档")
    local clock_events_a, clock_events_b = 0, 0
    for _, name in ipairs(events_a) do
        if name == "clock_changed" then clock_events_a = clock_events_a + 1 end
    end
    for _, name in ipairs(events_b) do
        if name == "clock_changed" then clock_events_b = clock_events_b + 1 end
    end
    H.eq(1, clock_events_a, "A 时钟事件恰 1")
    H.eq(0, clock_events_b, "B 零时钟事件（隔离）")
end)

------------------------------------------------------------------
-- ⑤ 三桥齐全组合端到端
------------------------------------------------------------------

H.test("⑤ 三桥齐全端到端：时辰/冷却/advance/flow 镜像/transact/存读往返继续", function()
    local game = new_full_combo("mud-all-full", {})
    local mud = game:capability("mud")
    local wallet = game:capability("wallet")
    local inventory = game:capability("inventory")
    local res = mud:ensure_initial_room()
    H.truthy(res.success, "初始化应成功")
    mud:execute("go east")
    res = mud:execute("knock hour") -- 缺省 chen=4 命中
    H.truthy(res.success, "时辰门命中")
    res = mud:execute("flip glass")
    H.truthy(res.success, "沙漏推进")
    H.eq(2, res.consumed_time_slots, "consumed=2")
    res = mud:execute("cool cool")
    H.truthy(res.success, "冷却闸首次")
    res = mud:execute("cool cool")
    H.eq("cooldown", res.code, "冷却中拦截")
    res = mud:execute("pay pay")
    H.truthy(res.success, "捐纳门应成功")
    H.eq(3, wallet:balance("coin"), "扣款后余额")
    H.eq(1, inventory:count("key"), "得钥匙")
    res = mud:execute("pray altar")
    H.truthy(res.success, "祭坛 flow 应成功")
    res = mud:execute("mirror mirror")
    H.truthy(res.success, "镜像门应开（镜像旗标消费）")
    -- 存读往返：冷却/计数/旗标/时钟/资源全恢复后继续
    local rec = game:save()
    H.truthy(rec.sections.mud ~= nil and rec.sections.clock ~= nil
        and rec.sections.story ~= nil, "mud/clock/story 节齐备")
    local game2 = restore_full_combo(rec)
    local mud2 = game2:capability("mud")
    H.eq("vault", mud2:current_room_id(), "恢复房间")
    local res2 = mud2:execute("cool cool")
    H.eq("cooldown", res2.code, "恢复后冷却仍生效")
    H.eq(3, game2:capability("wallet"):balance("coin"), "余额以档为准（非 content 999）")
    H.eq(1, game2:capability("inventory"):count("key"), "库存以档为准")
    res2 = mud2:execute("mirror mirror")
    H.truthy(res2.success, "恢复后镜像门仍开（flags 以档为准）")
    game2:capability("clock"):advance_time_slots(3)
    res2 = mud2:execute("cool cool")
    H.truthy(res2.success, "冷却解除后恢复会话继续")
end)

return H
