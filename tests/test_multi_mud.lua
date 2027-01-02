-- tests/test_multi_mud.lua -- 可选 mud 能力验收（合同 .zcode/optional-mud-contract.md §12）。
-- 六组验收：①独立性+复用证据静态扫描 ②纯谜题端到端 ③生命周期全支 ④词表拒绝逐条
-- ⑤存读往返+坏档逐条 ⑥mud_reentry/mud_port_missing + 机器端口契约单元。
-- 三桥组合端到端在 tests/test_multi_mud_bridges.lua（本文件只装基座会话）。
--
-- 共享 Lua 状态说明（同 test_multi_game_integration.lua §5.1 口径）：既有 legacy 测试已把
-- 被禁模块载入 package.loaded，隔离断言采用"清缓存 → 重新加载新入口 → 断言被禁键仍为 nil"。

local H = require("tests.helpers")
local util = require("kernel.util")
local F = require("tests.fixtures.multi_mud")
local multi = require("kernel.multi.game")
local mud_cap = require("kernel.multi.mud")
local mud_machine = require("kernel.multi.mud_machine")
local mud_content = require("kernel.multi.mud_content")
local content_loader = require("kernel.content_loader")

------------------------------------------------------------------
-- 常量与探针
------------------------------------------------------------------

-- 被禁 legacy 十键（test_multi_game_integration.lua:32-36 同清单）。
local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
local MUD_MODULES = {
    "kernel.multi.mud_machine", "kernel.multi.mud_content", "kernel.multi.mud",
    "kernel.multi.mud_story", "kernel.multi.mud_clock", "kernel.multi.mud_resources",
    "tests.fixtures.multi_mud",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(MUD_MODULES) do package.loaded[name] = nil end
end

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

-- 静态扫描 require 白名单（复用证据 + 无 legacy 依赖的源级保证）。
local function scan_requires(src, whitelist, where)
    for mod in src:gmatch("require%(%s*\"([%w%.]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then
                ok = true
                break
            end
        end
        if not ok then
            H.fail(where .. "：require 白名单外模块 " .. mod)
        end
    end
end

------------------------------------------------------------------
-- 会话装配助手
------------------------------------------------------------------

local function new_mud(game_id, rooms, def_opts, listeners)
    return multi.new_game({
        game_id = game_id,
        capabilities = { mud_cap.def(def_opts) },
        content = F.content(rooms),
        listeners = listeners,
    })
end

-- 就绪会话：创建后显式 ensure_initial_room（能力加载不自动执行内容——ask 明令）。
local function new_ready(game_id, rooms, def_opts, listeners)
    local game = new_mud(game_id, rooms, def_opts, listeners)
    local res = game:capability("mud"):ensure_initial_room()
    if not res.success then
        H.fail("就绪会话初始化失败: " .. tostring(res.message))
    end
    return game
end

------------------------------------------------------------------
-- ① 独立性 + 复用证据（静态）
------------------------------------------------------------------

H.test("①a 独立性：清缓存加载 mud-only 会话全链路，FORBIDDEN_LEGACY 十键全程 nil", function()
    clear_cache()
    assert_forbidden_absent("加载前")
    local game = new_mud("mud-iso", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local res = mud:ensure_initial_room()
    H.truthy(res.success, "初始化应成功: " .. tostring(res.message))
    res = mud:execute("look")
    H.truthy(res.success, "look 应成功")
    res = mud:execute("go east")
    H.truthy(res.success, "移动应成功")
    res = mud:execute("go west")
    H.truthy(res.success, "回程应成功")
    local rec = game:save()
    local game2 = multi.restore(rec, {
        capabilities = { mud_cap.def({ initial_room_id = "hall" }) },
        content = F.content(F.rooms_base()),
    })
    H.eq("hall", game2:capability("mud"):current_room_id(), "恢复后房间保持")
    assert_forbidden_absent("全链路后")
end)

H.test("①b 复用证据（静态）：六新文件 require 白名单 + 委托转调在场", function()
    local src_machine = READER.read("kernel/multi/mud_machine.lua")
    scan_requires(src_machine, { "kernel.util" }, "mud_machine")
    local src_content = READER.read("kernel/multi/mud_content.lua")
    scan_requires(src_content, { "kernel.util", "kernel.multi.story_content" }, "mud_content")
    local src_mud = READER.read("kernel/multi/mud.lua")
    scan_requires(src_mud, { "kernel.util", "kernel.multi.session_state",
        "kernel.multi.mud_machine", "kernel.multi.mud_content" }, "mud")
    local src_story_bridge = READER.read("kernel/multi/mud_story.lua")
    scan_requires(src_story_bridge, { "kernel.util", "kernel.multi.session_state" }, "mud_story")
    local src_clock_bridge = READER.read("kernel/multi/mud_clock.lua")
    scan_requires(src_clock_bridge, { "kernel.util", "kernel.multi.session_state",
        "kernel.common.calendar" }, "mud_clock")
    local src_res_bridge = READER.read("kernel/multi/mud_resources.lua")
    scan_requires(src_res_bridge, { "kernel.util", "kernel.multi.session_state",
        "kernel.multi.resources.txn_gate" }, "mud_resources")
    -- 提取而非复制（ask 明令）：legacy 三委托转调新实现。
    local src_engine = READER.read("kernel/mud_engine.lua")
    H.truthy(src_engine:find("mud_machine.new", 1, true) ~= nil, "mud_engine 转调机器")
    H.truthy(src_engine:find("build_ports", 1, true) ~= nil, "mud_engine 端口适配器在场")
    local src_conditions = READER.read("kernel/mud_conditions.lua")
    H.truthy(src_conditions:find("condition_reason", 1, true) ~= nil,
        "mud_conditions 转调机器条件面")
    local src_loader = READER.read("kernel/content_loader.lua")
    H.truthy(src_loader:find("mud_content.load", 1, true) ~= nil, "content_loader 委托 mud_content")
    -- legacy 词表常量零变（不含 transact）；全集常量含 transact。
    H.truthy(content_loader.EFFECT_TYPES.transact == nil, "legacy 词表不含 transact")
    H.truthy(mud_content.ALL_EFFECT_TYPES.transact == true, "全集含 transact（仅 multi 使能）")
    H.eq(content_loader.EXHAUSTED_BEHAVIORS, mud_content.EXHAUSTED_BEHAVIORS,
        "EXHAUSTED_BEHAVIORS 单源委托")
    -- 公共面冻结：legacy mud_engine 五函数 + mud_conditions 两函数签名保持。
    for _, name in ipairs({ "execute", "execute_action", "build_room_view",
        "ensure_initial_room", "enter_room" }) do
        H.truthy(type(require("kernel.mud_engine")[name]) == "function",
            "mud_engine." .. name .. " 在场")
    end
    for _, name in ipairs({ "evaluate", "evaluate_all" }) do
        H.truthy(type(require("kernel.mud_conditions")[name]) == "function",
            "mud_conditions." .. name .. " 在场")
    end
end)

H.test("①c def 形状校验：未知键/坏 initial_room_id/坏 kit → invalid_argument", function()
    H.expect_error_code("invalid_argument", mud_cap.def, { unknown_key = 1 })
    H.expect_error_code("invalid_argument", mud_cap.def, { initial_room_id = "" })
    H.expect_error_code("invalid_argument", mud_cap.def, { initial_room_id = 3 })
    H.expect_error_code("invalid_argument", mud_cap.def, { story_kit = { nope = 1 } })
    H.expect_error_code("invalid_argument", mud_cap.def, { clock_kit = "x" })
    H.expect_error_code("invalid_argument", mud_cap.def, { resources_kit = {} })
end)

------------------------------------------------------------------
-- ② 纯谜题端到端
------------------------------------------------------------------

H.test("②a ensure_initial_room：初始房间进入/幂等/无配置拒绝", function()
    local game = new_mud("mud-init", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local res = mud:ensure_initial_room()
    H.truthy(res.success, "初始化应成功")
    H.eq("room_changed", res.outcome, "结果类型")
    H.eq("hall", mud:current_room_id(), "当前房间")
    H.contains(res.lines, "地点：石厅", "输出含房间名")
    H.contains(res.lines, "east、north", "输出含出口方向")
    local again = mud:ensure_initial_room()
    H.truthy(again.success, "幂等初始化应成功")
    H.eq("displayed", again.outcome, "幂等结果为 displayed")
    H.eq("hall", mud:current_room_id(), "房间不变")
    -- 无配置：blocked no_initial_room
    local game2 = new_mud("mud-init2", F.rooms_base(), {})
    local res2 = game2:capability("mud"):ensure_initial_room()
    H.falsy(res2.success, "无配置应拒绝")
    H.eq("no_initial_room", res2.code, "错误码")
end)

H.test("②b no_room 门：未初始化 execute → blocked no_room；enter_room 坏 id → room_not_found", function()
    local game = new_mud("mud-noroom", F.rooms_base(), {})
    local mud = game:capability("mud")
    local res = mud:execute("look")
    H.falsy(res.success, "未初始化应拒绝")
    H.eq("no_room", res.code, "错误码")
    local noarg = mud:enter_room()
    H.falsy(noarg.success, "缺房间 id 应拒绝（failed 结果，legacy :722-724 parity）")
    H.eq("invalid_argument", noarg.code, "错误码")
    local res2 = mud:enter_room("hall")
    H.truthy(res2.success, "显式 enter_room 应成功")
    local res3 = mud:enter_room("no_such")
    H.falsy(res3.success, "坏房间应拒绝")
    H.eq("room_not_found", res3.code, "错误码")
end)

H.test("②c look/look_at：房间/出口/对象/描述/未知目标/出口清单", function()
    local game = new_ready("mud-look", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local res = mud:execute("look")
    H.truthy(res.success, "look 应成功")
    H.contains(res.lines, "地点：石厅", "房间名")
    H.contains(res.lines, "一间昏暗的石厅。", "房间描述")
    H.contains(res.lines, "east、north", "出口方向")
    H.contains(res.lines, "告示板 (read note_board)", "交互对象列表")
    local res2 = mud:execute("look note_board")
    H.truthy(res2.success, "look 对象应成功")
    H.contains(res2.lines, "告示板", "对象名")
    H.contains(res2.lines, "一块字迹斑驳的告示板。", "对象描述")
    local res3 = mud:execute("look exits")
    H.truthy(res3.success, "look exits 应成功")
    H.contains(res3.lines, "east：石门", "出口标签")
    local res4 = mud:execute("look 不存在的东西")
    H.falsy(res4.success, "未知目标应拒绝")
    H.eq("look_not_found", res4.code, "错误码")
    -- 无出口房间：出口：无
    mud:execute("go north")
    local res5 = mud:execute("look")
    H.contains(res5.lines, "出口：无", "无出口文案")
end)

H.test("②d go/别名/单词出口快路径/missing_direction/no_exit/room_not_found 视图拦截", function()
    local game = new_ready("mud-go", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local res = mud:execute("go east")
    H.truthy(res.success, "go east 应成功")
    H.eq("vault", mud:current_room_id(), "密室")
    H.eq("room_changed", res.outcome, "结果类型")
    res = mud:execute("go west")
    H.truthy(res.success, "回程方向应成功")
    H.eq("hall", mud:current_room_id(), "石厅")
    res = mud:execute("east") -- 单词即出口方向快路径
    H.truthy(res.success, "单词 east 应直接移动")
    H.eq("vault", mud:current_room_id(), "密室")
    res = mud:execute("west") -- 单词快路径（vault 无别名也按方向命中）
    H.truthy(res.success, "单词 west 应直接移动")
    H.eq("hall", mud:current_room_id(), "石厅")
    res = mud:execute("go 门") -- 出口别名（石厅 east 的中文别名）
    H.truthy(res.success, "别名应成功: " .. tostring(res.message))
    H.eq("vault", mud:current_room_id(), "密室")
    res = mud:execute("go west")
    H.truthy(res.success, "回程应成功")
    res = mud:execute("go 洞口") -- 石厅 north 的中文别名
    H.truthy(res.success, "north 别名应成功")
    H.eq("closet", mud:current_room_id(), "壁龛")
    res = mud:execute("go nowhere")
    H.falsy(res.success, "未知方向应拒绝")
    H.eq("no_exit", res.code, "错误码")
    H.eq("closet", mud:current_room_id(), "拒绝零移动（房间未变）")
    res = mud:execute("go")
    H.falsy(res.success, "缺方向应拒绝")
    H.eq("missing_direction", res.code, "错误码")
end)

H.test("②e 别名归一与分词：l→look、search→explore、引号转义、explore stub、clear", function()
    local game = new_ready("mud-alias", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local res = mud:execute("l")
    H.truthy(res.success, "l 应归一 look")
    H.contains(res.lines, "地点：石厅", "look 输出")
    res = mud:execute("search")
    H.truthy(res.success, "search 应归一 explore")
    H.contains(res.lines, "你探查了石厅，没有发生任何异常。", "explore stub 文案")
    res = mud:execute('read "note_board"')
    H.truthy(res.success, "引号包裹目标应成功: " .. tostring(res.message))
    H.contains(res.lines, "板上写着：先扳拉杆，再开石门。", "文本效果")
    res = mud:execute("")
    H.falsy(res.success, "空命令应拒绝")
    H.eq("empty_command", res.code, "错误码")
    res = mud:execute("zap")
    H.falsy(res.success, "未知单词命令应拒绝")
    H.eq("missing_target", res.code, "错误码")
    res = mud:execute("zap 不存在")
    H.falsy(res.success, "未知命令应拒绝")
    H.eq("command_unavailable", res.code, "错误码")
    -- clear：通用输出缓冲清空（零事件）
    local events = {}
    local game2 = new_mud("mud-clear", F.rooms_base(), { initial_room_id = "hall" },
        { function(ev) events[#events + 1] = ev end })
    local mud2 = game2:capability("mud")
    mud2:ensure_initial_room()
    H.truthy(#game2._state.output > 0, "输出缓冲非空")
    res = mud2:execute("clear")
    H.truthy(res.success, "clear 应成功")
    H.eq(0, #game2._state.output, "输出缓冲已清空")
    H.eq(1, #events, "clear 零事件（仅初始化的 room_changed）")
    H.eq("room_changed", events[1], "首事件为 room_changed")
end)

H.test("②f 交互与条件：命令+id/别名目标、flag 效果事件、条件门视图一致性、execute_action", function()
    local game = new_ready("mud-interact", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local events = {}
    game:on_event(function(ev, payload) events[#events + 1] = { ev, payload } end)
    -- 条件未满足：机关门 blocked condition_not_met（自定义 message）
    local res = mud:execute("open 机关")
    H.falsy(res.success, "条件未满足应拒绝")
    H.eq("condition_not_met", res.code, "错误码")
    H.contains(res.lines, "拉杆尚未扳下。", "条件自定义文案")
    -- missing_story_flag：封印门可用（旗标未置）
    res = mud:execute("unseal seal")
    H.truthy(res.success, "封印门应可用")
    H.contains(res.lines, "封印完好无损。", "封印文案")
    -- 拉杆：set_story_flag 效果 + 事件
    res = mud:execute("pull 杆")
    H.truthy(res.success, "拉杆应成功")
    H.contains(res.lines, "标记设置：lever_pulled", "标记文案")
    H.contains(res.lines, "拉杆扳下，机关咔哒作响。", "文本效果按声明序")
    -- 条件满足后：机关门可用；封印门被 missing 旗标拦截
    res = mud:execute("open 机关")
    H.truthy(res.success, "条件满足后机关门应可用")
    H.contains(res.lines, "石门发出低沉的摩擦声，缓缓打开。", "机关门文案")
    res = mud:execute("unseal seal")
    H.falsy(res.success, "旗标已置后封印门应拦截")
    H.eq("condition_not_met", res.code, "错误码")
    -- 事件序：set_story_flag 发布 story_state_changed（state.lua:94 parity）
    local flag_events = {}
    for _, item in ipairs(events) do
        if item[1] == "story_state_changed" then
            flag_events[#flag_events + 1] = item[2]
        end
    end
    H.eq(1, #flag_events, "set/clear_story_flag 效果恰各一次 story_state_changed（pull 一次）")
    H.truthy(flag_events[1].flag == "lever_pulled" and flag_events[1].set == true,
        "story_state_changed payload {flag, set=true}")
    -- clear_story_flag：复位后封印门恢复可用
    res = mud:execute("release release")
    H.truthy(res.success, "复位应成功")
    res = mud:execute("unseal seal")
    H.truthy(res.success, "复位后封印门应可用")
    -- execute_action 视图一致性：视图内行动同径执行
    res = mud:execute_action("interact:pull:lever")
    H.truthy(res.success, "execute_action 拉杆应成功")
    -- 视图外行动：action_not_available
    res = mud:execute_action("interact:pray:shrine")
    H.falsy(res.success, "视图外行动应拒绝")
    H.eq("action_not_available", res.code, "错误码")
    res = mud:execute_action("  ")
    H.falsy(res.success, "空白 action_id 应拒绝")
    H.eq("invalid_argument", res.code, "错误码")
    -- build_room_view 深拷只读：行动表独立
    local view = mud:build_room_view("hall")
    H.truthy(view ~= nil and view.id == "hall", "视图 id")
    H.truthy(view.is_current, "is_current")
    view.actions[#view.actions] = nil
    local view2 = mud:build_room_view("hall")
    H.truthy(#view2.actions > 0, "深拷只读（改动不影响后续视图）")
    H.truthy(mud:build_room_view("no_such") == nil, "未知房视图 nil")
end)

H.test("②g journal 效果与事件（diverge：multi 无 clock 戳）", function()
    local game = new_ready("mud-journal", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local journal_events = {}
    game:on_event(function(ev, payload)
        if ev == "journal_changed" then journal_events[#journal_events + 1] = payload end
    end)
    local res = mud:execute("carve stone")
    H.truthy(res.success, "刻石应成功")
    H.contains(res.lines, "日志：在刻石上记下一笔。", "日志文案")
    H.eq(1, #journal_events, "journal_changed 恰一次")
    H.truthy(type(journal_events[1].entry) == "table"
        and journal_events[1].entry.text == "在刻石上记下一笔。",
        "payload {entry={text}}（无 clock 四字段）")
    local rec = game:save()
    H.truthy(rec.sections.mud.data.journal[1] ~= nil
        and rec.sections.mud.data.journal[1].text == "在刻石上记下一笔。",
        "journal 入档（{text} 单字段）")
end)

------------------------------------------------------------------
-- ③ 生命周期全支（次数/耗尽 show-hide-disable/被拒不计数）
------------------------------------------------------------------

H.test("③a 次数与耗尽：可用次数行、exhausted 拦截、被拒不计数、耗尽后不重复记录", function()
    local game = new_ready("mud-life", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    -- 视图含可用次数行（max_executions>0）
    local view = mud:build_room_view("hall")
    local box_action
    for _, action in ipairs(view.actions) do
        if action.id == "interact:open:old_box" then box_action = action end
    end
    H.truthy(box_action ~= nil and box_action.is_available, "旧匣可用")
    H.contains(box_action.preview_lines, "可用次数：0/1", "可用次数行")
    local res = mud:execute("open box")
    H.truthy(res.success, "第一次应成功")
    H.contains(res.lines, "匣中有一枚铜钥匙。", "效果文本")
    res = mud:execute("open box")
    H.falsy(res.success, "耗尽应拦截")
    H.eq("exhausted", res.code, "错误码")
    H.contains(res.lines, "旧匣已经空了。", "自定义耗尽文案")
    -- 存档确认恰一次计数（耗尽重试不重复记录）
    local rec = game:save()
    H.eq(1, rec.sections.mud.data.interactions["mud:hall|old_box"], "执行计数恰 1")
end)

H.test("③b exhaustedBehavior=hide：耗尽后 look/视图不可见，execute_action action_not_available", function()
    local game = new_ready("mud-hide", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local res = mud:execute("probe niche")
    H.truthy(res.success, "暗格首次应成功")
    H.contains(res.lines, "日志：摸到了一个暗格。", "日志效果")
    local look_res = mud:execute("look")
    H.not_contains(look_res.lines, "暗格", "耗尽 hide 后 look 不列暗格")
    H.truthy(mud:build_room_view("hall").actions and true or false, "视图仍可构建")
    local view = mud:build_room_view("hall")
    for _, action in ipairs(view.actions) do
        H.neq("interact:probe:hidden_niche", action.id, "耗尽 hide 后视图无暗格行动")
    end
    res = mud:execute_action("interact:probe:hidden_niche")
    H.falsy(res.success, "视图外行动应拒绝")
    H.eq("action_not_available", res.code, "错误码")
    res = mud:execute("probe niche")
    H.falsy(res.success, "耗尽后直接交互仍拦截")
    H.eq("exhausted", res.code, "错误码")
end)

H.test("③c exhaustedBehavior=disable：耗尽后可见但不可用（look 在列、行动 blocked）", function()
    local game = new_ready("mud-disable", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local res = mud:execute("tap switch")
    H.truthy(res.success, "坏开关首次应成功")
    local look_res = mud:execute("look")
    H.contains(look_res.lines, "坏开关 (tap broken_switch)", "耗尽 disable 后 look 仍列出")
    local view = mud:build_room_view("hall")
    local found = false
    for _, action in ipairs(view.actions) do
        if action.id == "interact:tap:broken_switch" then
            found = true
            H.falsy(action.is_available, "disable 行动不可用")
            H.eq("exhausted", action.blocked_code, "行动 blocked_code")
            H.contains(action.preview_lines, "不可用：", "preview 不可用行")
        end
    end
    H.truthy(found, "视图含坏开关行动")
    res = mud:execute_action("interact:tap:broken_switch")
    H.falsy(res.success, "disable execute_action 应拦截")
    H.eq("exhausted", res.code, "错误码")
end)

H.test("③d 被拒不计数：条件拦截/目标缺失/命令缺失均零计数（test_mud_lifecycle.lua:119 语义）", function()
    local game = new_ready("mud-reject", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    mud:execute("open 机关") -- 条件拦截
    mud:execute("read 不存在") -- 目标缺失
    mud:execute("tap 不存在") -- 候选存在但目标缺失
    mud:execute("zzz 不存在") -- 命令不可用
    local rec = game:save()
    for key, _ in pairs(rec.sections.mud.data.interactions) do
        H.fail("被拒不计数：出现计数键 " .. tostring(key))
    end
    -- 成功一次后计数恰 1
    mud:execute("read board")
    rec = game:save()
    H.eq(1, rec.sections.mud.data.interactions["mud:hall|note_board"], "成功计数恰 1")
end)

------------------------------------------------------------------
-- ④ 词表拒绝逐条（使能门：未组合桥 → content_invalid 含「需组合 X 桥」）
------------------------------------------------------------------

H.test("④a 未组合 clock 桥：time_slot/advance_time/cooldown → content_invalid 含「需组合 mud_clock 桥」", function()
    local cases = {
        { F.BAD_TIME_SLOT(), "time_slot" },
        { F.BAD_ADVANCE_TIME(), "advance_time" },
        { F.BAD_COOLDOWN(), "cooldown" },
    }
    for _, case in ipairs(cases) do
        local err = H.expect_error_code("content_invalid", new_mud,
            "mud-gate-clock", case[1], {})
        H.contains({ err.message }, "需组合 mud_clock 桥", case[2] .. " 使能门文案")
        H.contains({ err.message }, "mud_rooms[2].interactables[2]", "消息含路径")
    end
end)

H.test("④b 未组合 story/resources 桥：flow/transact → content_invalid 含桥名；全集外类型 → 既有文案", function()
    local err = H.expect_error_code("content_invalid", new_mud, "mud-gate-story", F.BAD_FLOW(), {})
    H.contains({ err.message }, "需组合 mud_story 桥", "flow 使能门文案")
    err = H.expect_error_code("content_invalid", new_mud, "mud-gate-res", F.BAD_TRANSACT(), {})
    H.contains({ err.message }, "需组合 mud_resources 桥", "transact 使能门文案")
    err = H.expect_error_code("content_invalid", new_mud, "mud-gate-eff", F.BAD_UNKNOWN_EFFECT(), {})
    H.contains({ err.message }, "不支持的行动效果类型「add_item」", "全集外既有文案")
    err = H.expect_error_code("content_invalid", new_mud, "mud-gate-cond", F.BAD_UNKNOWN_CONDITION(), {})
    H.contains({ err.message }, "不支持的行动条件类型「has_silver」", "全集外既有文案")
    err = H.expect_error_code("content_invalid", new_mud, "mud-gate-flow", F.BAD_UNKNOWN_FLOW(), {})
    H.contains({ err.message }, "不支持的交互流类型「shop」", "全集外既有文案")
    err = H.expect_error_code("content_invalid", new_mud, "mud-gate-empty", F.BAD_EMPTY_INTERACTABLE(), {})
    H.contains({ err.message }, "交互对象必须声明 flow 或 effects（至少其一）。", "既有文案")
    -- 结构门需 transact 已使能（resources kit 传入 mud.def 即拓词表；kit 未绑定会话
    -- 不影响装载期）。
    local res_bridge = require("kernel.multi.mud_resources")
    local err3 = H.expect_error_code("content_invalid", function()
        return multi.new_game({
            game_id = "mud-gate-shape",
            capabilities = { mud_cap.def({
                resources_kit = res_bridge.wire({ effects = true }) }) },
            content = F.content(F.BAD_TRANSACT_SHAPE()),
        })
    end)
    H.contains({ err3.message }, "transact 效果必须提供 rule 对象", "transact 结构门")
end)

H.test("④c 引用解析（multi 侧）：出口目标房间不存在 / flow 目标段不存在（story kit 在场）", function()
    local err = H.expect_error_code("content_invalid", new_mud, "mud-ref-exit", F.BAD_EXIT_TARGET(), {})
    H.contains({ err.message }, "目标房间「no_such_room」不存在。", "出口引用文案")
    -- flow 目标缺失：需要 story kit（否则先撞使能门）；story_segments 文档缺目标段。
    local story_bridge = require("kernel.multi.mud_story")
    local err2 = H.expect_error_code("content_invalid", function()
        return multi.new_game({
            game_id = "mud-ref-flow",
            capabilities = { mud_cap.def({ story_kit = story_bridge.wire() }) },
            content = F.content_story(F.BAD_FLOW_TARGET(), F.DOC_SHRINE),
        })
    end)
    H.contains({ err2.message }, "剧情段「no_such_seg」不存在。", "flow 引用文案")
end)

-- ④d 助手：把时辰门的 timeSlots 换成当前缺省时辰（chen=4，clock 缺省起点）。
-- 深拷贝后变异（with_vault 已深拷，但 BAD 场景的二次变异仍须隔离）。
local function with_hour(rooms)
    rooms = util.deepcopy(rooms)
    local hour = rooms[2].interactables[2]
    if hour ~= nil and hour.id == "hour_door" then
        hour.conditions[1].timeSlots = { 4 }
    end
    return rooms
end

H.test("④d 时辰解析（clock kit 数据面）：合法时辰装载通过；越界/坏名 → content_invalid", function()
    local clock_bridge = require("kernel.multi.mud_clock")
    local clock_cap = require("kernel.multi.clock")
    local kit = clock_bridge.wire()
    -- 合法：数字 + 名称混排
    local ok_rooms = with_hour(F.rooms_clock())
    ok_rooms[2].interactables[2].conditions[1].timeSlots = { 4, "chen", "mao" }
    local game = multi.new_game({
        game_id = "mud-slot-ok",
        capabilities = { mud_cap.def({ clock_kit = kit }), clock_cap.def({}),
            clock_bridge.def({ kit = kit }) },
        content = F.content(ok_rooms),
    })
    H.truthy(game ~= nil, "合法时辰装载通过")
    -- 越界
    local bad_rooms = with_hour(F.rooms_clock())
    bad_rooms[2].interactables[2].conditions[1].timeSlots = { 12 }
    H.expect_error_code("content_invalid", function()
        return multi.new_game({
            game_id = "mud-slot-bad",
            capabilities = { mud_cap.def({ clock_kit = clock_bridge.wire() }), clock_cap.def({}),
                clock_bridge.def({ kit = clock_bridge.wire() }) },
            content = F.content(bad_rooms),
        })
    end)
    -- 坏名
    local bad_name = with_hour(F.rooms_clock())
    bad_name[2].interactables[2].conditions[1].timeSlots = { "nope" }
    local err = H.expect_error_code("content_invalid", function()
        return multi.new_game({
            game_id = "mud-slot-badname",
            capabilities = { mud_cap.def({ clock_kit = clock_bridge.wire() }), clock_cap.def({}),
                clock_bridge.def({ kit = clock_bridge.wire() }) },
            content = F.content(bad_name),
        })
    end)
    H.contains({ err.message }, "时辰必须是 0..11 整数或 zi/chou/.../hai 名称。", "既有时辰文案")
end)

------------------------------------------------------------------
-- ⑤ 存读往返 + 坏档逐条
------------------------------------------------------------------

H.test("⑤a 存读往返：房间/计数/旗标/日志以档为准，恢复零事件，计数继续", function()
    local restore_events = {}
    local game = new_mud("mud-save", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    mud:ensure_initial_room()
    mud:execute("pull 杆")
    mud:execute("carve stone")
    mud:execute("open box")
    mud:execute("go east")
    mud:execute("step back") -- 密室交互对象（纯文本效果；记录 vault 侧计数）
    mud:execute("go west")
    local rec = game:save()
    local data = rec.sections.mud.data
    H.eq("hall", data.current_room_id, "导出形状：current_room_id")
    H.eq(1, data.interactions["mud:hall|lever"], "导出形状：interactions")
    H.eq(1, data.interactions["mud:hall|old_box"], "导出形状：interactions（旧匣）")
    H.truthy(data.flags.lever_pulled == true, "导出形状：flags")
    H.truthy(data.journal[1] ~= nil, "导出形状：journal")
    H.eq(1, rec.sections.mud.version, "节 version=1")
    -- 恢复（content 初始计数故意不同，证明以档为准）：零事件
    local game2 = multi.restore(rec, {
        capabilities = { mud_cap.def({ initial_room_id = "closet" }) },
        content = F.content(F.rooms_base()),
        listeners = { function(ev) restore_events[#restore_events + 1] = ev end },
    })
    H.eq(0, #restore_events, "恢复期零事件（load_data 零发布零副作用）")
    local mud2 = game2:capability("mud")
    H.eq("hall", mud2:current_room_id(), "房间以档为准")
    local res = mud2:execute("open box")
    H.falsy(res.success, "恢复后旧匣仍耗尽（计数以档为准）")
    H.eq("exhausted", res.code, "错误码")
    res = mud2:execute("open 机关")
    H.truthy(res.success, "恢复后旗标以档为准（机关门可用）")
    -- 计数继续：lever 再 +1
    res = mud2:execute("pull 杆")
    H.truthy(res.success, "恢复后交互应成功")
    local rec2 = game2:save()
    H.eq(2, rec2.sections.mud.data.interactions["mud:hall|lever"], "恢复后计数继续累加")
end)

H.test("⑤b 坏档逐条：键格式/未知房/未知对象/计数/cooldown 无时钟非空/flags/journal/pending_rule/未知键", function()
    -- 校验次序 current_room_id → interactions → cooldowns → flags → journal → pending_rule；
    -- 各坏档用例补齐前序合法字段，确保命中目标分支。
    local function bad_data(overrides)
        local base = { interactions = {}, cooldowns = {}, flags = {}, journal = {} }
        for k, v in pairs(overrides or {}) do base[k] = v end
        return base
    end
    local function restore_with(data)
        local game = new_mud("mud-bad-src", F.rooms_base(), { initial_room_id = "hall" })
        local rec = game:save()
        rec.sections.mud.data = data
        return multi.restore(rec, {
            capabilities = { mud_cap.def({ initial_room_id = "hall" }) },
            content = F.content(F.rooms_base()),
        })
    end
    local function expect_bad(data, needle)
        local err = H.expect_error_code("save_invalid", restore_with, data)
        if needle then
            H.contains({ err.message }, needle, "坏档消息")
        end
    end
    expect_bad(bad_data({ interactions = { ["mud:hall"] = 1 } }),
        "不符合 mud:<room>|<interactable> 格式")
    expect_bad(bad_data({ interactions = { ["mud:nope|note_board"] = 1 } }),
        "引用的房间「nope」在当前内容中不存在")
    expect_bad(bad_data({ interactions = { ["mud:hall|nope"] = 1 } }),
        "引用的交互对象「nope」在房间「hall」中不存在")
    expect_bad(bad_data({ interactions = { ["mud:hall|note_board"] = -1 } }), "必须是非负整数")
    expect_bad(bad_data({ interactions = { ["mud:hall|note_board"] = 1.5 } }), "必须是非负整数")
    expect_bad(bad_data({ interactions = "x" }), "mud.interactions 必须是对象。")
    expect_bad(bad_data({ cooldowns = { ["mud:hall|note_board"] = 3 } }),
        "非空但本会话未组合 mud_clock 桥")
    expect_bad(bad_data({ cooldowns = { ["mud:hall|note_board"] = -0.5 } }), "必须是非负数")
    expect_bad(bad_data({ flags = { lever_pulled = 1 } }), "必须为 boolean true")
    expect_bad(bad_data({ flags = { [""] = true } }), "mud.flags 键必须是非空字符串。")
    expect_bad(bad_data({ journal = { { text = "" } } }), "必须是 {text=非空字符串}")
    expect_bad(bad_data({ journal = { "x" } }), "必须是 {text=非空字符串}")
    expect_bad(bad_data({ journal = "x" }), "mud.journal 必须是数组。")
    expect_bad(bad_data({ current_room_id = "nope" }), "mud.current_room_id「nope」在当前内容中不存在")
    expect_bad(bad_data({ current_room_id = 123 }), "必须是非空字符串或 null")
    expect_bad(bad_data({ pending_rule = { key = "mud:hall|nope" } }), "引用的交互对象「nope」")
    expect_bad(bad_data({ pending_rule = { key = "mud:hall" } }),
        "不符合 mud:<room>|<interactable> 格式")
    expect_bad(bad_data({ pending_rule = "x" }), "mud.pending_rule 必须是对象或 null。")
    expect_bad(bad_data({ stowaway = 1 }), "存档含未知键：stowaway。")
    -- 好 pad（pending_rule 合法键）通过
    local game = new_mud("mud-bad-ok", F.rooms_base(), { initial_room_id = "hall" })
    local rec = game:save()
    rec.sections.mud.data.pending_rule = { key = "mud:hall|note_board" }
    local restored = multi.restore(rec, {
        capabilities = { mud_cap.def({ initial_room_id = "hall" }) },
        content = F.content(F.rooms_base()),
    })
    H.truthy(restored ~= nil, "合法 pending_rule 通过")
end)

------------------------------------------------------------------
-- ⑥ mud_reentry / mud_port_missing
------------------------------------------------------------------

H.test("⑥a mud_reentry：room_changed 通知回调栈内再入 execute → fail；只读不受限；跨会话互不误拦；异常路径门闩复位", function()
    local game = new_mud("mud-reentry", F.rooms_base(), { initial_room_id = "hall" })
    local mud = game:capability("mud")
    local other = new_ready("mud-reentry-other", F.rooms_base(), { initial_room_id = "hall" })
    local seen = {}
    game:on_event(function(ev, payload)
        if ev == "room_changed" and seen[ev] == nil then
            seen[ev] = true
            -- 只读查询不受限（推进在途）
            local view = mud:build_room_view("hall")
            H.truthy(view ~= nil, "只读视图不受门闩限制")
            H.eq("hall", mud:current_room_id(), "只读 current_room_id 不受限")
            -- 跨会话互不误拦
            local other_res = other:capability("mud"):execute("look")
            H.truthy(other_res.success, "跨会话推进不受门闩限制")
            -- 再入推进 → mud_reentry
            local ok, err = pcall(function() return mud:execute("look") end)
            H.falsy(ok, "通知回调栈内再入应拒绝")
            H.truthy(type(err) == "table" and err.code == "mud_reentry",
                "错误码 mud_reentry: " .. tostring(err and err.message))
            local ok2, err2 = pcall(function() return mud:execute_action("look") end)
            H.falsy(ok2, "execute_action 再入同拦")
            H.truthy(type(err2) == "table" and err2.code == "mud_reentry", "execute_action 错误码")
        end
    end)
    mud:ensure_initial_room() -- room_changed 触发监听器内的重入探针
    -- 门闩已复位（正常路径同点清除）：后续推进正常
    local res = mud:execute("go east")
    H.truthy(res.success, "门闩复位后推进正常")
end)

H.test("⑥b mud_port_missing（防御面）：机器端口可 nil；nil 触达冷却/时辰/advance/flow/transact/clear → fail", function()
    -- 手搭规范化内容（绕过装载期使能门，专测机器 nil 端口防御兜底）
    local function unit_ectx(interactables, exits, clock, story, rules, clear)
        local out, events, flags, journal = {}, {}, {}, {}
        local ports = {
            append_output = function(lines) for _, l in ipairs(lines) do out[#out + 1] = l end end,
            publish = function(ev, payload) events[#events + 1] = { ev, payload } end,
            clear_output = clear,
            flags = {
                has = function(id) return flags[id] == true end,
                set = function(id) flags[id] = true end,
                clear = function(id) flags[id] = nil end,
            },
            journal = { add = function(text) journal[#journal + 1] = { text = text } end },
            clock = clock,
            story = story,
            rules = rules,
        }
        local machine = mud_machine.new(ports)
        local ectx = {
            state = { current_room_id = "hall", interactions = {}, cooldowns = {},
                flags = {}, journal = {} },
            content = { mud_rooms = { hall = {
                id = "hall", name = "石厅", description = "",
                exits = exits or {}, interactables = interactables } } },
            ports = ports,
            options = { initial_room_id = "hall" },
        }
        return machine, ectx, out, events, flags, journal
    end

    -- nil clock 端口：冷却>0 触达 → mud_port_missing（手搭内容须用 snake_case 归一形状）
    local machine, ectx = unit_ectx({ {
        id = "x", name = "X", command = "hit", aliases = {},
        execution = { max_executions = 0, cooldown_time_slots = 1 },
        effects = { { type = "text", text = "x" } } } })
    local ok, err = pcall(machine.build_room_view, ectx, "hall")
    H.falsy(ok, "nil clock 冷却触达应 fail")
    H.truthy(type(err) == "table" and err.code == "mud_port_missing", "冷却防御错误码")

    -- nil clock 端口：time_slot 条件触达 → mud_port_missing
    machine, ectx = unit_ectx({ {
        id = "x", name = "X", command = "hit", aliases = {},
        conditions = { { type = "time_slot", timeSlots = { 3 } } },
        effects = { { type = "text", text = "x" } } } })
    ok, err = pcall(machine.build_room_view, ectx, "hall")
    H.falsy(ok, "nil clock time_slot 触达应 fail")
    H.truthy(type(err) == "table" and err.code == "mud_port_missing", "time_slot 防御错误码")

    -- nil clock 端口：advance_time 效果触达 → mud_port_missing
    machine, ectx = unit_ectx({ {
        id = "x", name = "X", command = "hit", aliases = {},
        effects = { { type = "advance_time", timeSlots = 1 } } } })
    ok, err = pcall(machine.execute, ectx, "hit x")
    H.falsy(ok, "nil clock advance_time 触达应 fail")
    H.truthy(type(err) == "table" and err.code == "mud_port_missing", "advance_time 防御错误码")

    -- nil story 端口：flow 触达 → mud_port_missing
    machine, ectx = unit_ectx({ {
        id = "x", name = "X", command = "hit", aliases = {},
        flow = { type = "story", target_id = "seg" } } })
    ok, err = pcall(machine.execute, ectx, "hit x")
    H.falsy(ok, "nil story flow 触达应 fail")
    H.truthy(type(err) == "table" and err.code == "mud_port_missing", "flow 防御错误码")

    -- nil rules 端口：transact 效果触达 → mud_port_missing
    machine, ectx = unit_ectx({ {
        id = "x", name = "X", command = "hit", aliases = {},
        effects = { { type = "transact", rule = { effects = {} } } } } })
    ok, err = pcall(machine.execute, ectx, "hit x")
    H.falsy(ok, "nil rules transact 触达应 fail")
    H.truthy(type(err) == "table" and err.code == "mud_port_missing", "transact 防御错误码")

    -- nil clear_output：clear 命令触达 → mud_port_missing
    machine, ectx = unit_ectx({}, nil, nil, nil, nil, nil)
    ok, err = pcall(machine.execute, ectx, "clear")
    H.falsy(ok, "nil clear_output clear 触达应 fail")
    H.truthy(type(err) == "table" and err.code == "mud_port_missing", "clear 防御错误码")

    -- 正面：clear_output 在场 → 清空缓冲（legacy parity 结果）
    local cleared = false
    machine, ectx = unit_ectx({}, nil, nil, nil, nil, function() cleared = true end)
    local res = machine.execute(ectx, "clear")
    H.truthy(res.success and res.outcome == "displayed", "clear 结果")
    H.eq("输出已清空。", res.message, "clear 文案零变")
    H.truthy(cleared, "clear_output 端口被调")
end)

H.test("⑥c mud_machine.new 端口形状校验：非表/缺必选端口/坏 clock/story/rules 形状 → invalid_argument", function()
    H.expect_error_code("invalid_argument", mud_machine.new, nil)
    H.expect_error_code("invalid_argument", mud_machine.new, "x")
    local function full_ports()
        return {
            append_output = function() end,
            publish = function() end,
            flags = { has = function() return false end, set = function() end,
                clear = function() end },
            journal = { add = function() end },
        }
    end
    H.truthy(type(mud_machine.new(full_ports()).execute) == "function", "必选端口齐全可装配")
    for _, key in ipairs({ "append_output", "publish" }) do
        local broken = full_ports()
        broken[key] = nil
        H.expect_error_code("invalid_argument", mud_machine.new, broken)
    end
    local broken = full_ports()
    broken.flags.has = nil
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
    broken = full_ports()
    broken.journal.add = "x"
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
    -- clock 端口形状
    broken = full_ports()
    broken.clock = { slots_per_day = 0, slot_names = {}, time_slot = function() end,
        absolute_slots = function() end, advance = function() end }
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
    broken = full_ports()
    broken.clock = { slots_per_day = 12, slot_names = {}, time_slot = function() end,
        absolute_slots = function() end, advance = function() end }
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
    broken = full_ports()
    broken.clock = { slots_per_day = 12, slot_names = { "a" }, time_slot = function() end,
        absolute_slots = function() end, advance = function() end }
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
    -- story 端口形状
    broken = full_ports()
    broken.story = { is_busy = function() end, segment_exists = function() end }
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
    -- rules 端口形状
    broken = full_ports()
    broken.rules = { apply = "x" }
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
    broken = full_ports()
    broken.rules = { apply = function() end, receipt = "x" }
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
    -- clear_output 可选但须函数
    broken = full_ports()
    broken.clear_output = "x"
    H.expect_error_code("invalid_argument", mud_machine.new, broken)
end)

return H
