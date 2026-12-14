-- tests/test_mud_lifecycle.lua -- MUD 生命周期专项验收：冷却（cooldown）全套语义 +
-- 出口 conditions 装载与条件拦截（interaction-story 批 §5-C 更正，原为未知键告警）。
--
-- 需求依据（PLAN.md）：
--   §5 冷却「cooldown 未到 ⇒ blocked … 记录执行（次数 + 冷却截止绝对时辰）」（207-211 行）
--   §6 「恢复后行为连续性：… 冷却 … 全部保持」（249-250 行）
--   §3.1 未知键「忽略并记 warning」（145-146 行）；§0.5 不支持的特性绝不默默当成功（18-19 行）
--   §3.2 execution 0=不限（161 行）；出口子集无 conditions 字段（152-157 行）
-- 冷却截止数学（对齐 kernel/mud_engine.lua record_execution 与 clock.lua absolute_slots）：
--   cooldowns[key] = 执行时绝对时辰 + cooldownTimeSlots + cooldownDays * 12

local H = require("tests.helpers")
local rpg = require("kernel.init")

------------------------------------------------------------------
-- 最小自包含内容（每个测试取全新副本，避免相互污染）
------------------------------------------------------------------

local function build_content()
    return {
        game_config = {
            version = 1,
            gameId = "lifecycle_test",
            initialMudRoomId = "hall",
        },
        mud_rooms = {
            {
                id = "hall",
                name = "钟楼大厅",
                description = "一座挂满铜钟的大厅。",
                exits = {
                    { direction = "east", targetRoomId = "hall", label = "回环门" },
                },
                interactables = {
                    {   -- cooldownTimeSlots=2 + 自定义冷却文案
                        id = "ring_bell", name = "铜钟", command = "ring",
                        description = "一口古钟。",
                        effects = { { type = "text", text = "钟声悠扬。" } },
                        execution = {
                            cooldownTimeSlots = 2,
                            cooldownMessage = "钟声未息，稍候再敲。",
                        },
                    },
                    {   -- maxExecutions=0 = 不限（PLAN §3.2:161）；每次推进 1 时辰
                        id = "hourglass", name = "沙漏", command = "flip",
                        description = "翻转沙漏。",
                        effects = { { type = "advance_time", timeSlots = 1 } },
                        execution = { maxExecutions = 0 },
                    },
                    {   -- cooldownDays=1：跨日 12 时辰冷却
                        id = "ferry_board", name = "渡牌", command = "touch",
                        description = "一块温热的渡牌。",
                        effects = { { type = "text", text = "渡牌微温。" } },
                        execution = { cooldownDays = 1 },
                    },
                    {   -- 冷却 + exhaustedBehavior=hide（cooldownBehavior 缺省 show：冷却期可见，见下方更正说明）
                        id = "veiled_statue", name = "帷幕像", command = "peek",
                        description = "帷幕低垂的塑像。",
                        effects = { { type = "text", text = "帷幕低垂。" } },
                        execution = { cooldownTimeSlots = 3, exhaustedBehavior = "hide" },
                    },
                },
            },
        },
        story_segments = {
            version = 1,
            segments = {
                { name = "lifecycle_dummy",
                  steps = { { kind = "dialogue", speaker = "老者", text = "钟楼无事。" } } },
            },
        },
    }
end

local function new_engine()
    local engine = rpg.new_session({ content = build_content() })
    local res = engine:ensure_initial_room()
    H.truthy(res.success, "初始化初始房间应成功: " .. tostring(res.message))
    return engine
end

-- 翻沙漏 n 次（maxExecutions=0 ⇒ 永不耗尽），返回绝对时辰。
local function flip_times(engine, n)
    for _ = 1, n do
        local res = engine:execute("flip hourglass")
        H.truthy(res.success, "翻沙漏应成功（maxExecutions=0 不限）: " .. tostring(res.message))
    end
    return engine:get_clock().absolute_slots
end

local function find_action(view, action_id)
    for _, action in ipairs(view.actions) do
        if action.id == action_id then
            return action
        end
    end
    return nil
end

------------------------------------------------------------------
-- 冷却：拦截 / 自定义文案 / 截止解除
------------------------------------------------------------------

H.test("冷却拦截：cooldownTimeSlots=2 内重复执行被拒（blocked code=cooldown + 自定义文案）", function()
    local engine = new_engine()
    local start_abs = engine:get_clock().absolute_slots

    local first = engine:execute("ring ring_bell")
    H.truthy(first.success, "第一次敲钟应成功: " .. tostring(first.message))
    H.eq(1, (engine:save().mud.interactions["mud:hall|ring_bell"]), "执行次数记录为 1")

    -- 冷却期内：显式拒绝，且不推进时间、不记次数
    local blocked = engine:execute("ring ring_bell")
    H.falsy(blocked.success, "冷却期内敲钟应被拒绝")
    H.eq("blocked", blocked.outcome, "结果为 blocked")
    H.eq("cooldown", blocked.code, "机器可读失败码")
    H.contains({ blocked.message }, "钟声未息，稍候再敲。", "自定义 cooldownMessage 生效")
    H.eq(start_abs, engine:get_clock().absolute_slots, "被拒不消耗时辰（冷却非时间操作）")
    H.eq(1, (engine:save().mud.interactions["mud:hall|ring_bell"]), "被拒不增加执行次数")

    -- 推进 1 时辰：仍在冷却
    local mid_abs = flip_times(engine, 1)
    H.eq(start_abs + 1, mid_abs, "沙漏推进 1 时辰")
    local still = engine:execute("ring ring_bell")
    H.falsy(still.success, "截止前 1 时辰仍被拒绝")
    H.eq("cooldown", still.code, "失败码仍为 cooldown")
    H.contains({ still.message }, "钟声未息，稍候再敲。", "自定义文案在冷却期内持续生效")
    H.not_contains({ still.message }, "还需", "自定义 cooldownMessage 完全替代默认剩余时辰模板")

    -- 再推进 1 时辰：恰达冷却截止绝对时辰 ⇒ 解除
    local end_abs = flip_times(engine, 1)
    H.eq(start_abs + 2, end_abs, "累计推进 2 时辰到达截止")
    local again = engine:execute("ring ring_bell")
    H.truthy(again.success, "冷却截止后应解除并成功: " .. tostring(again.message))
    H.eq(2, (engine:save().mud.interactions["mud:hall|ring_bell"]), "解除后次数累加为 2")
end)

H.test("行动视图冷却标记：is_available=false / blocked_code=cooldown，截止后恢复可用", function()
    local engine = new_engine()
    engine:execute("ring ring_bell")

    local view = engine:get_room_view()
    local action = find_action(view, "interact:ring:ring_bell")
    H.truthy(action ~= nil, "行动视图应包含敲钟行动")
    H.falsy(action.is_available, "冷却中行动应标记不可用")
    H.eq("cooldown", action.blocked_code, "行动视图 blocked_code")
    H.contains({ action.blocked_reason }, "钟声未息", "行动视图拦截原因（自定义文案）")
    H.truthy(#action.preview_lines >= 1, "预览行应有提示")
    H.contains(action.preview_lines, "不可用：", "预览行含不可用前缀")

    -- 按 action id 执行同样被拦截（与命令路径同一判定）
    local via_action = engine:execute_action("interact:ring:ring_bell")
    H.falsy(via_action.success, "execute_action 冷却中同样拒绝")
    H.eq("cooldown", via_action.code, "execute_action 失败码")

    -- 截止后恢复
    flip_times(engine, 2)
    local lifted = find_action(engine:get_room_view(), "interact:ring:ring_bell")
    H.truthy(lifted ~= nil, "截止后行动仍可见")
    H.truthy(lifted.is_available, "截止后行动恢复可用")
    H.eq(nil, lifted.blocked_code, "截止后无拦截码")
end)

H.test("maxExecutions=0 = 不限：advance_time 交互可无限重复（PLAN §3.2:161 未测语义）", function()
    local engine = new_engine()
    -- 连续 7 次翻沙漏：既验证 0=不限，也为后续冷却测试提供时间推进原语
    local abs = flip_times(engine, 7)
    local record = engine:save()
    H.eq(7, (record.mud.interactions["mud:hall|hourglass"]), "执行次数持续累加")
    H.falsy(record.mud.cooldowns["mud:hall|hourglass"], "无冷却配置则不入冷却档")
    H.eq(engine:get_clock().absolute_slots, abs, "时钟与推进次数一致")
end)

------------------------------------------------------------------
-- 冷却：跨日数学 / 入档公式
------------------------------------------------------------------

H.test("cooldownDays=1：跨日 12 时辰数学（第 2 日同时辰方可再执行）", function()
    local engine = new_engine()
    local clock = engine:get_clock()
    H.eq(1, clock.day, "起始第 1 日")
    local start_abs = clock.absolute_slots

    local first = engine:execute("touch ferry_board")
    H.truthy(first.success, "触碰渡牌应成功: " .. tostring(first.message))

    -- 推进 11 时辰：已跨入第 2 日（12 时辰/日）但未满 12 时辰冷却 ⇒ 仍拦截
    local abs11 = flip_times(engine, 11)
    H.eq(start_abs + 11, abs11, "绝对时辰推进 11")
    H.eq(2, engine:get_clock().day, "已跨入第 2 日")
    local still = engine:execute("touch ferry_board")
    H.falsy(still.success, "跨日但冷却未满 12 时辰仍被拒绝")
    H.eq("cooldown", still.code, "失败码")
    H.contains({ still.message }, "还需 1 个时辰", "剩余 1 时辰文案（跨日数学正确）")

    -- 第 12 时辰：恰为第 2 日同一时辰 ⇒ 解除
    local abs12 = flip_times(engine, 1)
    H.eq(start_abs + 12, abs12, "满 12 时辰（cooldownDays=1）")
    H.eq(4, engine:get_clock().time_slot, "回到与执行时相同的时辰（辰）")
    local again = engine:execute("touch ferry_board")
    H.truthy(again.success, "第 2 日同时辰解除冷却并可再执行: " .. tostring(again.message))
end)

H.test("冷却入档公式：cooldowns[key] = 执行时绝对时辰 + cooldownTimeSlots + cooldownDays*12", function()
    local engine = new_engine()
    local exec_abs = engine:get_clock().absolute_slots

    engine:execute("ring ring_bell")     -- cooldownTimeSlots=2
    engine:execute("touch ferry_board")  -- cooldownDays=1（均无时间消耗效果，执行时同刻）

    local record = engine:save()
    H.eq(exec_abs + 2, (record.mud.cooldowns["mud:hall|ring_bell"]),
        "时辰冷却：+ cooldownTimeSlots")
    H.eq(exec_abs + 1 * 12, (record.mud.cooldowns["mud:hall|ferry_board"]),
        "跨日冷却：+ cooldownDays*12")
    H.eq(1, (record.mud.interactions["mud:hall|ring_bell"]), "次数随冷却一同入档")
    H.eq(1, (record.mud.interactions["mud:hall|ferry_board"]), "次数随冷却一同入档")
end)

------------------------------------------------------------------
-- 冷却：存档/读档连续性（PLAN §6:249-250）
------------------------------------------------------------------

H.test("存档→读档后冷却仍拦截，截止后解除（恢复后行为连续性）", function()
    local engine = new_engine()
    local start_abs = engine:get_clock().absolute_slots
    engine:execute("ring ring_bell")          -- 冷却至 start_abs + 2
    local mid_abs = flip_times(engine, 1)     -- start_abs + 1，冷却中存档
    H.eq(start_abs + 1, mid_abs, "存档时刻绝对时辰")

    local record = engine:save()
    H.eq(start_abs + 2, (record.mud.cooldowns["mud:hall|ring_bell"]), "冷却截止绝对时辰入档")

    local restored = rpg.restore(record, { content = build_content() })
    H.eq(mid_abs, restored:get_clock().absolute_slots, "读档时钟一致")
    H.falsy(restored:execute("ring ring_bell").success, "读档后冷却期内仍被拒绝")
    local blocked = restored:execute("ring ring_bell")
    H.eq("cooldown", blocked.code, "读档后失败码保持 cooldown")
    H.contains({ blocked.message }, "钟声未息，稍候再敲。", "读档后自定义冷却文案保持")

    -- 在恢复的会话里推进到截止 ⇒ 解除（冷却不是被读档重置，而是连续计时）
    flip_times(restored, 1)
    local ok = restored:execute("ring ring_bell")
    H.truthy(ok.success, "读档会话推进到截止后解除: " .. tostring(ok.message))
end)

------------------------------------------------------------------
-- 冷却 + exhaustedBehavior=hide（更正：exhaustedBehavior 只约束耗尽期）
------------------------------------------------------------------
-- 更正记录（2026-11-21，契约 interaction-story-contract.md §2.5）：原测试自述钉住
-- “PLAN §3.2 无 cooldownBehavior 字段”的子集语义（冷却可见性误用 exhausted_behavior，
-- mud_engine.lua:166 原实现）。本批为该计划内后续切片：冷却期可见性改用独立的
-- execution.cooldown_behavior（缺省 "show"），对齐 InteractionLifecycleService.cs:73
-- （耗尽期仍用 exhaustedBehavior，:59；is_hide 只认 "hide"）。故 exhaustedBehavior=hide
-- 的对象冷却期间应为“可见但不可用”（blocked code=cooldown），而非隐藏。

H.test("冷却 + exhaustedBehavior=hide：hide 只约束耗尽期，冷却期可见但不可用，截止后恢复", function()
    local engine = new_engine()

    -- 未执行前：可见且可用
    local before = find_action(engine:get_room_view(), "interact:peek:veiled_statue")
    H.truthy(before ~= nil, "未执行前帷幕像可见")
    H.truthy(before.is_available, "未执行前可用")
    local look_before = engine:execute("look")
    H.contains(look_before.lines, "帷幕像", "look 列出帷幕像")

    local first = engine:execute("peek veiled_statue")
    H.truthy(first.success, "首次窥视应成功: " .. tostring(first.message))

    -- 冷却期：cooldownBehavior 缺省 ⇒ show ⇒ 可见但不可用（更正：原预期“不可见”
    -- 是钉住“无 cooldownBehavior 字段”子集语义所致，现对齐 C# :73 独立字段）
    local during = find_action(engine:get_room_view(), "interact:peek:veiled_statue")
    H.truthy(during ~= nil, "冷却期间行动仍可见（cooldownBehavior 缺省 show）")
    H.falsy(during.is_available, "冷却期间行动不可用")
    H.eq("cooldown", during.blocked_code, "冷却期间拦截码为 cooldown")
    local look_during = engine:execute("look")
    H.contains(look_during.lines, "帷幕像", "冷却期间 look 仍列出（exhaustedBehavior=hide 只作用于耗尽期）")
    local via_action = engine:execute_action("interact:peek:veiled_statue")
    H.falsy(via_action.success, "冷却期间执行仍被拒绝")
    H.eq("cooldown", via_action.code, "拒绝码为 cooldown（不再是 action_not_available）")

    -- 截止后恢复可见可用
    flip_times(engine, 3)
    local after = find_action(engine:get_room_view(), "interact:peek:veiled_statue")
    H.truthy(after ~= nil, "冷却截止后帷幕像恢复可见")
    H.truthy(after.is_available, "冷却截止后恢复可用")
end)

------------------------------------------------------------------
-- 出口 conditions 键：装载支持 + 条件拦截（更正：本键已属受支持子集）
------------------------------------------------------------------
-- 更正记录（2026-11-21，契约 interaction-story-contract.md §4.5/§5-C）：出口 conditions
-- 本批起经 load_condition 白名单装载（对齐 MudRoomDefinition.cs:43 出口带 Conditions），
-- 不再走未知键告警路径；原“运行行为不变（照常通行）”断言改为“条件不满足时拦截”
-- （Go 条件不满足即 Blocked，MudCommandService.cs:763-771）。旗标置后放行与视图
-- execute_action 拦截的正例见 tests/test_story_mud_batch.lua [出口①] 与
-- tests/test_mud_exit_cooldown.lua（B 侧专项）。

H.test("出口带 conditions：加载成功且无未知键告警，条件不满足时 go 被拦截", function()
    local content = build_content()
    content.mud_rooms[1].exits[1].conditions = {
        { type = "has_story_flag", targetId = "future_flag", message = "需要旗标。" },
    }
    local warnings = {}
    local engine = rpg.new_session({
        content = content,
        log = { warn = function(msg) warnings[#warnings + 1] = tostring(msg) end },
    })
    H.truthy(engine ~= nil, "出口 conditions 属受支持子集 ⇒ 照常装载而非告警")
    for _, msg in ipairs(warnings) do
        H.truthy(msg:find("conditions", 1, true) == nil,
            "conditions 已白名单，不应产生未知键告警: " .. msg)
    end

    -- 条件不满足时拦截（future_flag 在本内容中无置旗途径，恒不满足）
    local res = engine:ensure_initial_room()
    H.truthy(res.success, "初始化应成功")
    local go = engine:execute("go east")
    H.falsy(go.success, "出口条件不满足时 go 应被拦截")
    H.eq("blocked", go.outcome, "outcome=blocked")
    H.eq("condition_not_met", go.code, "拦截码 condition_not_met")
    H.contains({ go.message }, "需要旗标。", "自定义条件文案生效")

    -- 房间视图同一判定（先条件后房间存在性，MudCommandService.cs:449-461）
    local action
    for _, a in ipairs(engine:get_room_view().actions) do
        if a.id == "go:east" then action = a end
    end
    H.truthy(action ~= nil, "视图含受条件拦截的出口行动")
    H.falsy(action.is_available, "视图行动不可用")
    H.eq("condition_not_met", action.blocked_code, "视图拦截码")
end)

H.test("对照：出口真正未知键同样告警（证明告警来自未知键路径而非白名单放行）", function()
    local content = build_content()
    content.mud_rooms[1].exits[1].futureKey = "whatever"
    local warnings = {}
    rpg.new_session({
        content = content,
        log = { warn = function(msg) warnings[#warnings + 1] = tostring(msg) end },
    })
    local found
    for _, msg in ipairs(warnings) do
        if msg:find("futureKey", 1, true) then
            found = msg
        end
    end
    H.truthy(found, "真正未知键应告警，实际: " .. table.concat(warnings, " | "))
end)

return H
