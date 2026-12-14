-- tests/test_mud_exit_cooldown.lua -- B 侧专项验收：出口条件 + 独立 cooldownBehavior。
--
-- 手搭规范化（snake_case）mud_rooms 内容，直接驱动 kernel.mud_engine 与
-- kernel.save_service——绕过 kernel.content_loader：加载器本批尚未支持出口
-- conditions 键（现走未知键告警并丢弃）与 execution.cooldownBehavior 键，装载支持
-- 归任务 C（契约 interaction-story-contract.md §4 补丁规格 4/5）；经加载器的端到端
-- 用例由任务 C 的 test_story_mud_batch.lua 覆盖。
--
-- 需求依据（契约 §1/§2/§5-B）：
--   出口带 Conditions：MudRoomDefinition.cs:43；房间视图出口行动先条件后目标房间
--   存在性（MudCommandService.cs:449-461）；Go 条件不满足即 Blocked（:763-771）。
--   冷却可见性独立：耗尽期用 ExhaustedBehavior（InteractionLifecycleService.cs:59），
--   冷却期用 CooldownBehavior（:73）；is_hide 只认 "hide"，"disable"/"show" 均可见。
--   MUD 旗标宽松（MudActionRuleService.cs:283-291）经 kernel/state.lua has_flag 保持。

local H = require("tests.helpers")
local clock_mod = require("kernel.clock")
local state_mod = require("kernel.state")
local mud_engine = require("kernel.mud_engine")
local save_service = require("kernel.save_service")

------------------------------------------------------------------
-- 手搭规范化内容（每个测试取全新副本，避免相互污染）
------------------------------------------------------------------

-- 出口/交互对象的公共骨架（省略处均为规范化必填的最小形状）。
local function exit_to(direction, target_room_id, label, extra)
    local exit = { direction = direction, target_room_id = target_room_id,
        label = label or "", aliases = {} }
    for k, v in pairs(extra or {}) do
        exit[k] = v
    end
    return exit
end

local function simple_room(id, name, exits)
    return { id = id, name = name, description = "", exits = exits or {}, interactables = {} }
end

local function text_object(id, name, command, text, execution)
    return { id = id, name = name, command = command, description = "",
        aliases = {}, conditions = {},
        effects = { { type = "text", text = text } },
        execution = execution }
end

local function build_content()
    return {
        config = {
            version = 1,
            game_id = "exit_cooldown_test",
            initial_mud_room_id = "hall",
            post_story_sandbox_mud_room_id = "",
            post_story_sandbox_elapsed_years = 0,
            text_placeholders = {},
        },
        mud_rooms = {
            hall = {
                id = "hall",
                name = "铁门厅",
                description = "一座被封死的门厅。",
                exits = {
                    -- 无条件出口（回归基线：既有行为不变）
                    exit_to("east", "east_room", "石室"),
                    -- has_story_flag + 自定义 message；单词别名 w 走快路径同样被评估
                    exit_to("west", "west_room", "西厢", {
                        aliases = { "w" },
                        conditions = { { type = "has_story_flag", target_id = "gate_open",
                            message = "铁门紧锁，需要旗标。" } },
                    }),
                    -- missing_story_flag 无自定义 message（默认文案）
                    exit_to("north", "north_room", "北屋", {
                        conditions = { { type = "missing_story_flag", target_id = "forbidden" } },
                    }),
                    -- time_slot + 自定义 message（子时=0，起始时辰为辰=4）
                    exit_to("south", "south_room", "南屋", {
                        conditions = { { type = "time_slot", time_slots = { 0 },
                            message = "仅子时可通行。" } },
                    }),
                    -- time_slot 默认文案 + 目标房间缺失：视图/命令的先条件后 room_not_found 顺序
                    exit_to("down", "void_room", "地窖", {
                        conditions = { { type = "time_slot", time_slots = { 0 } } },
                    }),
                    -- 无条件 + 目标房间缺失：room_not_found 纯例
                    exit_to("up", "ghost_room", "阁楼"),
                },
                interactables = {
                    { id = "hourglass", name = "沙漏", command = "flip",
                        description = "翻转沙漏。", aliases = {}, conditions = {},
                        effects = { { type = "advance_time", time_slots = 1, days = 0 } },
                        execution = { max_executions = 0 } },
                    -- 2×2 矩阵：冷却期 × 缺省 show / hide（max_executions=0 不限；
                    -- 冷却可见性走 cooldownBehavior，缺省 show）
                    text_object("cd_show", "石钟", "chime", "钟声嗡鸣。", { max_executions = 0, cooldown_time_slots = 2 }),
                    text_object("cd_hide", "隐钟", "whisper", "低语散去。", { max_executions = 0, cooldown_time_slots = 2, cooldown_behavior = "hide" }),
                    -- 2×2 矩阵：耗尽期 × 缺省 show / hide
                    text_object("ex_show", "石灯", "drain", "灯油已尽。", { max_executions = 1 }),
                    text_object("ex_hide", "隐灯", "snuff", "灯芯熄灭。", { max_executions = 1, exhausted_behavior = "hide" }),
                    -- "disable" 值：冷却/耗尽两阶段均可见（is_hide 只认 "hide"）
                    text_object("cd_disable", "铁钟", "tap", "钟体冰凉。", { max_executions = 0, cooldown_time_slots = 2, cooldown_behavior = "disable" }),
                    text_object("ex_disable", "铁灯", "poke", "灯罩坚固。", { max_executions = 1, exhausted_behavior = "disable" }),
                    -- 跨日冷却：入档公式 cooldownDays*12
                    text_object("cd_days", "渡牌", "row", "渡牌微温。", { max_executions = 0, cooldown_days = 1 }),
                },
            },
            east_room = simple_room("east_room", "石室", {
                exit_to("back", "hall", "门厅"),
            }),
            west_room = simple_room("west_room", "西厢"),
            north_room = simple_room("north_room", "北屋"),
            south_room = simple_room("south_room", "南屋"),
        },
        story_segments = {},
    }
end

-- 石室里的拉杆（置旗）：单独挂到 east_room，避免污染大厅对象清单。
local function add_lever(content)
    content.mud_rooms.east_room.interactables = {
        { id = "lever", name = "门闩拉杆", command = "pull", description = "拉动拉杆。",
            aliases = {}, conditions = {},
            effects = { { type = "set_story_flag", target_id = "gate_open" },
                { type = "text", text = "门闩弹开。" } },
            execution = nil },
    }
    return content
end

------------------------------------------------------------------
-- 手搭引擎上下文（绕过 loader/kernel.init：规范化 content + 全新 state）
------------------------------------------------------------------

local NOOP_LOG = { info = function() end, warn = function() end, error = function() end }

local function new_ctx(content)
    local ctx = {
        state = state_mod.new(),
        content = content or build_content(),
        log = NOOP_LOG,
        placeholders = {},
    }
    local res = mud_engine.ensure_initial_room(ctx)
    H.truthy(res.success, "进入初始房间应成功: " .. tostring(res.message))
    return ctx
end

local function find_action(view, action_id)
    for _, action in ipairs(view.actions) do
        if action.id == action_id then
            return action
        end
    end
    return nil
end

-- 翻沙漏 n 次（maxExecutions=0 ⇒ 永不耗尽），返回绝对时辰。
local function flip_times(ctx, n)
    for _ = 1, n do
        local res = mud_engine.execute(ctx, "flip hourglass")
        H.truthy(res.success, "翻沙漏应成功（maxExecutions=0 不限）: " .. tostring(res.message))
    end
    return clock_mod.absolute_slots(ctx.state.clock)
end

------------------------------------------------------------------
-- 出口条件：拦截 / 视图行动与预览行 / execute_action
------------------------------------------------------------------

H.test("出口条件拦截 go：has_story_flag 未满足 → blocked condition_not_met + 自定义 message", function()
    local ctx = new_ctx()
    local res = mud_engine.execute(ctx, "go west")
    H.falsy(res.success, "旗标未设置时 go west 应被拦截")
    H.eq("blocked", res.outcome, "结果为 blocked")
    H.eq("condition_not_met", res.code, "机器可读失败码")
    H.contains({ res.message }, "铁门紧锁，需要旗标。", "自定义条件 message")
    H.eq("hall", ctx.state.mud.current_room_id, "房间未变")

    -- 单词出口别名快路径同样经 go() 评估条件（契约 §2.4）
    local alias = mud_engine.execute(ctx, "w")
    H.falsy(alias.success, "单词别名 w 同样被拦截")
    H.eq("condition_not_met", alias.code, "别名快路径失败码一致")
    H.eq("hall", ctx.state.mud.current_room_id, "别名被拒后房间仍未变")
end)

H.test("视图出口行动：blocked_code/blocked_reason/预览行；无条件出口照常可用", function()
    local ctx = new_ctx()
    local view = mud_engine.build_room_view(ctx.state, ctx.content, "hall")

    local west = find_action(view, "go:west")
    H.truthy(west ~= nil, "视图包含 go:west 出口行动")
    H.eq("travel", west.kind, "出口行动类型")
    H.eq("go west", west.command_line, "出口行动命令行")
    H.falsy(west.is_available, "条件出口行动标记不可用")
    H.eq("condition_not_met", west.blocked_code, "行动视图拦截码")
    H.contains({ west.blocked_reason }, "铁门紧锁，需要旗标。", "行动视图拦截原因")
    H.contains(west.preview_lines, "不可用：铁门紧锁，需要旗标。", "预览行含不可用前缀与原因")

    -- 无条件出口与既有回归一致：可用、无拦截码（契约 §5-B）
    local east = find_action(view, "go:east")
    H.truthy(east ~= nil, "视图包含 go:east 出口行动")
    H.truthy(east.is_available, "无条件出口行动可用")
    H.eq(nil, east.blocked_code, "无条件出口无拦截码")

    -- execute_action 与命令路径同一判定（视图内 blocked_code 透传）
    local via_action = mud_engine.execute_action(ctx, "go:west")
    H.falsy(via_action.success, "execute_action 对条件出口同样拦截")
    H.eq("condition_not_met", via_action.code, "execute_action 失败码")
end)

H.test("旗标置后放行：效果置旗 → go west / 单词别名 w 均放行（含 go east 回归基线）", function()
    local ctx = new_ctx(add_lever(build_content()))
    H.truthy(mud_engine.execute(ctx, "go east").success, "无条件出口 go east 放行（回归基线）")
    local pull = mud_engine.execute(ctx, "pull lever")
    H.truthy(pull.success, "拉动拉杆应成功: " .. tostring(pull.message))
    H.eq(true, ctx.state.story.variables.gate_open, "set_story_flag 效果置旗")
    H.truthy(mud_engine.execute(ctx, "go back").success, "返回门厅")

    local shortcut = mud_engine.execute(ctx, "w")
    H.truthy(shortcut.success, "单词别名 w 经条件放行: " .. tostring(shortcut.message))
    H.eq("west_room", ctx.state.mud.current_room_id, "到达西厢")
end)

------------------------------------------------------------------
-- 出口条件：missing_story_flag / time_slot（含默认文案）
------------------------------------------------------------------

H.test("missing_story_flag：未设置时放行；设置后拦截（默认文案）", function()
    local ctx = new_ctx()
    local pass = mud_engine.execute(ctx, "go north")
    H.truthy(pass.success, "forbidden 未设置时 go north 放行: " .. tostring(pass.message))
    H.eq("north_room", ctx.state.mud.current_room_id, "到达北屋")

    local ctx2 = new_ctx()
    state_mod.set_flag(ctx2.state, "forbidden")
    local deny = mud_engine.execute(ctx2, "go north")
    H.falsy(deny.success, "forbidden 已设置时 go north 被拦截")
    H.eq("condition_not_met", deny.code, "失败码")
    H.contains({ deny.message }, "剧情标记「forbidden」已设置，条件不满足。",
        "默认文案（无自定义 message）")
end)

H.test("time_slot：非指定时辰拦截（自定义 message），子时到达放行；默认文案", function()
    local ctx = new_ctx()
    H.eq(4, ctx.state.clock.time_slot, "默认起始时辰为辰")

    local deny = mud_engine.execute(ctx, "go south")
    H.falsy(deny.success, "辰时 go south 被拦截")
    H.eq("condition_not_met", deny.code, "失败码")
    H.contains({ deny.message }, "仅子时可通行。", "自定义 time_slot message")

    -- 推进 8 时辰（辰=4 → 次日子时=0）
    flip_times(ctx, 8)
    H.eq(0, ctx.state.clock.time_slot, "推进 8 时辰到达子时")
    local pass = mud_engine.execute(ctx, "go south")
    H.truthy(pass.success, "子时 go south 放行: " .. tostring(pass.message))
    H.eq("south_room", ctx.state.mud.current_room_id, "到达南屋")
end)

------------------------------------------------------------------
-- 视图/命令顺序：先条件后 room_not_found（对齐 MudCommandService.cs:449-461）
------------------------------------------------------------------

H.test("先条件后 room_not_found：条件未满足时出口行动报 condition_not_met；条件满足后目标缺失才报 room_not_found", function()
    local ctx = new_ctx()
    local view = mud_engine.build_room_view(ctx.state, ctx.content, "hall")

    -- down 出口：time_slot（子时）未满足 + 目标房间缺失 ⇒ 条件先行
    local down = find_action(view, "go:down")
    H.truthy(down ~= nil, "视图包含 go:down 出口行动")
    H.eq("condition_not_met", down.blocked_code, "未满足条件先于 room_not_found（对齐 C# :449-461）")
    H.contains({ down.blocked_reason }, "当前时辰必须为：zi。", "time_slot 默认文案（无自定义 message）")

    -- 对照：无条件 + 目标缺失 ⇒ room_not_found
    local up = find_action(view, "go:up")
    H.eq("room_not_found", up.blocked_code, "无条件出口目标缺失 = room_not_found")

    -- 命令路径同样条件先行
    local go_down = mud_engine.execute(ctx, "go down")
    H.falsy(go_down.success, "go down 被条件拦截（先于房间存在性）")
    H.eq("condition_not_met", go_down.code, "命令路径失败码")
    H.eq("hall", ctx.state.mud.current_room_id, "房间未变")

    -- 子时条件满足后，down 出口才轮到 room_not_found
    flip_times(ctx, 8)
    local view2 = mud_engine.build_room_view(ctx.state, ctx.content, "hall")
    local down2 = find_action(view2, "go:down")
    H.eq("room_not_found", down2.blocked_code, "条件满足后目标缺失现身 room_not_found")
    local go_down2 = mud_engine.execute(ctx, "go down")
    H.falsy(go_down2.success, "go down 目标房间缺失仍失败")
    H.eq("room_not_found", go_down2.code, "enter_room 的失败码")
    H.eq("failed", go_down2.outcome, "enter_room 失败类型为 failed")
end)

------------------------------------------------------------------
-- mud_conditions 模块单元：宽松旗标 / evaluate_all 首个失败 / 空表与 nil
------------------------------------------------------------------

H.test("mud_conditions：MUD 侧旗标保持宽松（number/string 为真），evaluate_all 返回首个失败", function()
    local mud_conditions = require("kernel.mud_conditions")
    local state = state_mod.new()
    state.story.variables.num_flag = 1        -- number：宽松视为真（MudActionRuleService.cs:283-291）
    state.story.variables.str_flag = "yes"    -- string：宽松视为真
    state.story.variables.false_flag = false  -- boolean false：不满足

    H.eq(nil, mud_conditions.evaluate(state,
        { type = "has_story_flag", target_id = "num_flag" }), "number 旗标宽松为真 → 满足")
    H.eq(nil, mud_conditions.evaluate(state,
        { type = "has_story_flag", target_id = "str_flag" }), "string 旗标宽松为真 → 满足")
    H.truthy(mud_conditions.evaluate(state,
        { type = "has_story_flag", target_id = "false_flag" }) ~= nil, "boolean false → 不满足")
    H.truthy(mud_conditions.evaluate(state,
        { type = "missing_story_flag", target_id = "num_flag" }) ~= nil,
        "missing_story_flag 对宽松真旗标 → 不满足")
    H.truthy(mud_conditions.evaluate(state,
        { type = "has_story_flag", target_id = "absent_flag" }) ~= nil, "未设旗标 → 不满足")

    -- evaluate_all：按序评估，返回首个失败 reason
    local first_reason = mud_conditions.evaluate_all(state, {
        { type = "has_story_flag", target_id = "num_flag" },                    -- 满足
        { type = "has_story_flag", target_id = "false_flag", message = "第一失败。" },
        { type = "has_story_flag", target_id = "absent_flag", message = "第二失败。" },
    })
    H.eq("第一失败。", first_reason, "返回首个失败 reason")
    H.eq(nil, mud_conditions.evaluate_all(state, {}), "空条件表 → nil")
    H.eq(nil, mud_conditions.evaluate_all(state, nil), "conditions 为 nil → nil（无条件出口）")
end)

------------------------------------------------------------------
-- 冷却行为 2×2 矩阵：耗尽/冷却 × 缺省 show / hide
------------------------------------------------------------------

local MATRIX = {
    { id = "cd_show", cmd = "chime", phase = "cooldown", show_name = "石钟", hide_name = "隐钟" },
    { id = "cd_hide", cmd = "whisper", phase = "cooldown" },
    { id = "ex_show", cmd = "drain", phase = "exhausted" },
    { id = "ex_hide", cmd = "snuff", phase = "exhausted" },
}

H.test("2×2 行为矩阵：视图 is_available=false 与 blocked_code（exhausted/cooldown），行动与 look 可见性由各自 behavior 决定", function()
    local ctx = new_ctx()

    -- 执行前：四个对象全部可见且可用
    local view0 = mud_engine.build_room_view(ctx.state, ctx.content, "hall")
    for _, obj in ipairs(MATRIX) do
        local action = find_action(view0, "interact:" .. obj.cmd .. ":" .. obj.id)
        H.truthy(action ~= nil, obj.id .. " 执行前可见")
        H.truthy(action.is_available, obj.id .. " 执行前可用")
    end

    -- 各执行一次（文本效果不消耗时辰，冷却对象同刻入冷却档）
    for _, obj in ipairs(MATRIX) do
        local res = mud_engine.execute(ctx, obj.cmd .. " " .. obj.id)
        H.truthy(res.success, obj.id .. " 首次执行应成功: " .. tostring(res.message))
    end

    local view = mud_engine.build_room_view(ctx.state, ctx.content, "hall")
    for _, obj in ipairs(MATRIX) do
        local action = find_action(view, "interact:" .. obj.cmd .. ":" .. obj.id)
        if obj.phase == "exhausted" then
            -- 耗尽期可见性由 exhausted_behavior 决定（InteractionLifecycleService.cs:59）
            if obj.id == "ex_hide" then
                H.falsy(action ~= nil, "ex_hide 耗尽后隐藏（exhaustedBehavior=hide）")
            else
                H.truthy(action ~= nil, "ex_show 耗尽后可见（exhaustedBehavior 缺省 show）")
                H.falsy(action.is_available, "ex_show 耗尽后不可用")
                H.eq("exhausted", action.blocked_code, "ex_show 耗尽拦截码")
            end
        else
            -- 冷却期可见性由独立的 cooldown_behavior 决定（InteractionLifecycleService.cs:73）
            if obj.id == "cd_hide" then
                H.falsy(action ~= nil, "cd_hide 冷却中隐藏（cooldownBehavior=hide）")
            else
                H.truthy(action ~= nil, "cd_show 冷却中可见（cooldownBehavior 缺省 show）")
                H.falsy(action.is_available, "cd_show 冷却中不可用")
                H.eq("cooldown", action.blocked_code, "cd_show 冷却拦截码")
            end
        end
    end

    -- look 行列表同样按各自阶段 behavior 决定可见性
    local look = mud_engine.execute(ctx, "look")
    H.contains(look.lines, "石钟", "冷却中缺省 show 的对象 look 列出")
    H.not_contains(look.lines, "隐钟", "冷却中 hide 的对象 look 不列出")
    H.contains(look.lines, "石灯", "耗尽后缺省 show 的对象 look 列出")
    H.not_contains(look.lines, "隐灯", "耗尽后 hide 的对象 look 不列出")

    -- 隐藏对象的原始命令路径（候选匹配不按可见性过滤）：直接拒绝并带各自阶段码
    local cd_hide_res = mud_engine.execute(ctx, "whisper cd_hide")
    H.falsy(cd_hide_res.success, "冷却中 hide 对象原始命令拒绝")
    H.eq("cooldown", cd_hide_res.code, "冷却期失败码")
    local ex_hide_res = mud_engine.execute(ctx, "snuff ex_hide")
    H.falsy(ex_hide_res.success, "耗尽后 hide 对象原始命令拒绝")
    H.eq("exhausted", ex_hide_res.code, "耗尽期失败码")

    -- 冷却截止后 cd_hide 恢复可见可用（hide 只作用于冷却期本身）
    flip_times(ctx, 2)
    local revived = find_action(mud_engine.build_room_view(ctx.state, ctx.content, "hall"),
        "interact:whisper:cd_hide")
    H.truthy(revived ~= nil, "冷却截止后 cd_hide 恢复可见")
    H.truthy(revived.is_available, "冷却截止后 cd_hide 恢复可用")
end)

H.test("「disable」行为值可见：冷却与耗尽两阶段均可见但不可用（is_hide 只认 hide）", function()
    local ctx = new_ctx()
    H.truthy(mud_engine.execute(ctx, "tap cd_disable").success, "铁钟首次执行成功")
    H.truthy(mud_engine.execute(ctx, "poke ex_disable").success, "铁灯首次执行成功")

    local view = mud_engine.build_room_view(ctx.state, ctx.content, "hall")
    local cd_action = find_action(view, "interact:tap:cd_disable")
    H.truthy(cd_action ~= nil, "冷却中 cooldownBehavior=disable 可见")
    H.falsy(cd_action.is_available, "冷却中 disable 不可用")
    H.eq("cooldown", cd_action.blocked_code, "冷却拦截码")
    H.contains(cd_action.preview_lines, "不可用：", "预览行含不可用前缀")

    local ex_action = find_action(view, "interact:poke:ex_disable")
    H.truthy(ex_action ~= nil, "耗尽后 exhaustedBehavior=disable 可见")
    H.falsy(ex_action.is_available, "耗尽后 disable 不可用")
    H.eq("exhausted", ex_action.blocked_code, "耗尽拦截码")

    local look = mud_engine.execute(ctx, "look")
    H.contains(look.lines, "铁钟", "冷却中 disable 的对象 look 列出")
    H.contains(look.lines, "铁灯", "耗尽后 disable 的对象 look 列出")
end)

------------------------------------------------------------------
-- 冷却入档公式与存档往返不变（PLAN §6 连续性；直接走 save_service）
------------------------------------------------------------------

H.test("冷却入档公式与存档往返不变：cooldowns[key]=执行时绝对时辰+时辰/跨日增量，读档后拦截直至截止", function()
    local ctx = new_ctx()
    local exec_abs = clock_mod.absolute_slots(ctx.state.clock)

    H.truthy(mud_engine.execute(ctx, "chime cd_show").success, "石钟执行成功")
    H.truthy(mud_engine.execute(ctx, "row cd_days").success, "渡牌执行成功")

    local record = save_service.export(ctx.state)
    H.eq(exec_abs + 2, record.mud.cooldowns["mud:hall|cd_show"], "时辰冷却：+ cooldownTimeSlots")
    H.eq(exec_abs + 1 * 12, record.mud.cooldowns["mud:hall|cd_days"], "跨日冷却：+ cooldownDays*12")
    H.eq(1, record.mud.interactions["mud:hall|cd_show"], "次数随冷却一同入档")
    H.eq(1, record.mud.interactions["mud:hall|cd_days"], "次数随冷却一同入档")

    -- 往返：save_service.restore + 手搭同构内容，恢复后行为连续
    local restored_state = save_service.restore(record, ctx.content)
    local rctx = { state = restored_state, content = ctx.content, log = NOOP_LOG, placeholders = {} }
    H.eq(exec_abs, clock_mod.absolute_slots(rctx.state.clock), "读档时钟一致（存档时未推进时辰）")
    H.eq(exec_abs + 2, rctx.state.mud.cooldowns["mud:hall|cd_show"], "恢复后冷却截止绝对时辰不变")

    local deny = mud_engine.execute(rctx, "chime cd_show")
    H.falsy(deny.success, "读档后冷却期内仍被拒绝")
    H.eq("cooldown", deny.code, "读档后失败码保持 cooldown")
    H.contains({ deny.message }, "冷却中", "默认冷却文案（剩余时辰模板）保持")

    flip_times(rctx, 2)
    local ok = mud_engine.execute(rctx, "chime cd_show")
    H.truthy(ok.success, "读档会话推进到截止后解除: " .. tostring(ok.message))
    H.eq(2, rctx.state.mud.interactions["mud:hall|cd_show"], "解除后次数累加")
end)

return H
