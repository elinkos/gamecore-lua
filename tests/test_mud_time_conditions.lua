-- tests/test_mud_time_conditions.lua -- 可选 MUD has_time_key/not_has_time_key 条件验收
-- （合同 .zcode/mud-time-conditions-contract.md §6）。
-- 专项不接 run_tests.lua（接线归集成者；只追加不删旧条目由集成者处理）。
--
-- 覆盖（合同 §6 用例清单）：
--   ①  静态守卫（require 白名单：新桥恰 {kernel.util, kernel.multi.session_state}，
--      mud/mud_content/mud_machine 白名单零变；FORBIDDEN_LEGACY 十键清缓存隔离全链路）
--   ②  wire/def 形状（opts 拒绝/缺 kit/坏 kit/未知键）+ mud.def time_keys_kit 形状
--      （泛化校验）+ 机器端口 conditions 校验 + requires 缺注册 unknown_capability
--      + kit 耗材守卫（双会话）
--   ③  正负条件（缺省文案与自定义 message）+ 三入口一致（build_room_view / go /
--      execute_action 同径；全走 evaluate_conditions）
--   ④  未装（纯 mud 装载 content_invalid、legacy content_loader 既有文案零变证据、
--      kit 传 mud.def 而桥未注册 → 运行期 invalid_argument、桥注册缺 time_keys
--      → unknown_capability）
--   ⑤  形状非法（缺/坏 targetId、target_id 别名、未知字段警告、扩展注册形状非法、
--      内建词表冲突、未使能扩展 → 「需组合 mud_time_keys 桥」）
--   ⑥  存读往返（restore 重 wire kit、恢复态评估、桥节恒空、restore 零事件）
--   ⑦  无隐式清扫（时钟推过期限条件仍按键存在判真；显式 check_expired 才清扫并恰发
--      一次 story_state_changed {cleared=…}）
--   ⑧  只读零事件零写入（条件评估不发布通知不触发剧情）
--   ⑨  双会话隔离；⑩ 纯 mud 隔离零变
--
-- 运行方式同 tests/test_multi_time_keys.lua（两种宿主）：公共入口 tests/run_tests.lua
-- 注入 READER 后 dofile（集成者接线后），逐用例失败由入口 H.results 统计；独立 dofile
-- 自建 READER，失败>0 时于文件末尾 error 上报（不吞失败）；统计只取相对入口基线的
-- 增量差值，不重置、不篡改共享统计表。

-- 宿主适配：独立运行时（无 run_tests.lua 的 READER）自建读取器。
local STANDALONE = READER == nil
if STANDALONE then
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path
    function _file_exists(path)
        local file = io.open(path, "r")
        if file == nil then
            return false
        end
        file:close()
        return true
    end
    READER = {}
    function READER.read(path)
        local abs = ROOT .. "/" .. path
        if not _file_exists(abs) then
            error("测试读取源码失败：找不到 " .. abs)
        end
        local file = io.open(abs, "r")
        local text = file:read("*a")
        file:close()
        return text
    end
end

local H = require("tests.helpers")
local multi = require("kernel.multi.game")
local mud_machine = require("kernel.multi.mud_machine")
local clock_cap = require("kernel.multi.clock")
local time_keys_cap = require("kernel.multi.time_keys")
local mud_cap = require("kernel.multi.mud")
local mud_time_keys = require("kernel.multi.mud_time_keys")
local mud_content = require("kernel.multi.mud_content")
local F = require("tests.fixtures.multi_mud")

H.current_file = "tests/test_mud_time_conditions.lua"

io.write("== tests/test_mud_time_conditions.lua（宿主: " .. _VERSION .. "）==\n")
io.write("项目根: " .. tostring(ROOT) .. "\n")

-- 本模块增量统计基线（公共入口下取进入时点的共享统计快照）。
local base_passed = H.results.passed
local base_failed = H.results.failed
local base_failures = #H.results.failures

------------------------------------------------------------------
-- 常量与探针（被禁 legacy 十键 = test_multi_game_integration.lua:32-36 同清单）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
local MUD_MODULES = {
    "kernel.multi.mud_machine", "kernel.multi.mud_content", "kernel.multi.mud",
    "kernel.multi.mud_story", "kernel.multi.mud_clock", "kernel.multi.mud_resources",
    "kernel.multi.mud_time_keys", "tests.fixtures.multi_mud",
}
local MULTI_TIME_MODULES = {
    "kernel.multi.clock", "kernel.multi.time_keys",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(MUD_MODULES) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_TIME_MODULES) do package.loaded[name] = nil end
end

local function assert_absent(names, where)
    for _, name in ipairs(names) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁模块 " .. name)
        end
    end
end

-- 静态扫描 require 白名单（test_multi_mud.lua:48-61 同径）。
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

-- 事件收集器（test_multi_time_keys.lua make_collector 同径）。
local function make_collector()
    local events = {}
    return events, function(event, payload)
        events[#events + 1] = { event, payload }
    end
end

------------------------------------------------------------------
-- 房间 fixture：基座 + 限时条件出口/交互对象
------------------------------------------------------------------

-- hall 出口 eastgate→closet 带 has_time_key（缺省文案）；vault 键匣 not_has_time_key
-- （自定义 message）+ 封存符文 has_time_key（缺省文案）。基座房每次深拷贝新鲜产出。
local function rooms_time()
    local rooms = F.rooms_base()
    table.insert(rooms[1].exits, {
        direction = "eastgate", targetRoomId = "closet", label = "限时门", aliases = {},
        conditions = { { type = "has_time_key", targetId = "gate_key" } },
    })
    table.insert(rooms[2].interactables, {
        id = "key_box", name = "键匣", command = "claim", aliases = {},
        conditions = { { type = "not_has_time_key", targetId = "box_lock",
                         message = "键匣已被封存。" } },
        effects = { { type = "text", text = "匣中之物已归你。" } },
    })
    table.insert(rooms[2].interactables, {
        id = "sealed_rune", name = "封存符文", command = "touch", aliases = {},
        conditions = { { type = "has_time_key", targetId = "gate_key" } },
        effects = { { type = "text", text = "符文感应到限时印记。" } },
    })
    return rooms
end

------------------------------------------------------------------
-- 会话装配助手（每会话每桥一只 kit；restore 重新 wire；external_kit 仅供耗材守卫用例）
------------------------------------------------------------------

local function new_time_combo(game_id, rooms, listeners, external_kit)
    local kit = external_kit or mud_time_keys.wire()
    local game = multi.new_game({
        game_id = game_id,
        capabilities = {
            clock_cap.def({}),
            time_keys_cap.def({}),
            mud_cap.def({ time_keys_kit = kit, initial_room_id = "hall" }),
            mud_time_keys.def({ kit = kit }),
        },
        content = { mud_rooms = rooms or rooms_time() },
        listeners = listeners,
    })
    return game, kit
end

local function restore_time_combo(record, listeners)
    local kit = mud_time_keys.wire()
    return multi.restore(record, {
        capabilities = {
            clock_cap.def({}),
            time_keys_cap.def({}),
            mud_cap.def({ time_keys_kit = kit, initial_room_id = "hall" }),
            mud_time_keys.def({ kit = kit }),
        },
        content = { mud_rooms = rooms_time() },
        listeners = listeners,
    })
end

local function ready(game)
    local res = game:capability("mud"):ensure_initial_room()
    H.truthy(res.success, "就绪会话初始化应成功: " .. tostring(res.message))
    return game
end

-- 视图中按 action id 找行动。
local function find_action(view, action_id)
    for _, action in ipairs(view.actions) do
        if action.id == action_id then
            return action
        end
    end
    return nil
end

------------------------------------------------------------------
-- ① 静态守卫
------------------------------------------------------------------

H.test("①a 静态守卫：新桥 require 白名单恰 {util, session_state}；三处改动文件白名单零变",
    function()
        scan_requires(READER.read("kernel/multi/mud_time_keys.lua"),
            { "kernel.util", "kernel.multi.session_state" }, "mud_time_keys")
        -- 扩展注册端口最小改（合同 §2）：mud_content/mud_machine/mud require 白名单零变
        -- （mud.lua 以 kit 值注入桥面，不 require 桥文件——test_multi_mud ①b 守卫零改）。
        scan_requires(READER.read("kernel/multi/mud_machine.lua"),
            { "kernel.util" }, "mud_machine")
        scan_requires(READER.read("kernel/multi/mud_content.lua"),
            { "kernel.util", "kernel.multi.story_content" }, "mud_content")
        scan_requires(READER.read("kernel/multi/mud.lua"),
            { "kernel.util", "kernel.multi.session_state",
                "kernel.multi.mud_machine", "kernel.multi.mud_content" }, "mud")
    end)

H.test("①b 隔离：清缓存加载组合会话全链路，FORBIDDEN_LEGACY 十键全程 nil", function()
    clear_cache()
    assert_absent(FORBIDDEN_LEGACY, "加载前")
    local game = new_time_combo("mtc-iso-a", rooms_time())
    ready(game)
    local mud = game:capability("mud")
    local tk = game:capability("time_keys")
    tk:set("gate_key", 1)
    H.truthy(mud:execute("go eastgate").success, "限时门条件面应放行")
    local rec = game:save()
    local game2 = restore_time_combo(rec)
    H.eq("closet", game2:capability("mud"):current_room_id(), "恢复后房间保持")
    assert_absent(FORBIDDEN_LEGACY, "全链路后")
end)

------------------------------------------------------------------
-- ② wire/def 形状 + 机器端口校验 + kit 耗材 + 依赖缺注册
------------------------------------------------------------------

H.test("②a wire/def 形状：opts 拒绝/缺 kit/坏 kit/未知键 → invalid_argument", function()
    H.expect_error_code("invalid_argument", mud_time_keys.wire, { nope = 1 })
    H.expect_error_code("invalid_argument", mud_time_keys.def, nil)
    H.expect_error_code("invalid_argument", mud_time_keys.def, {})
    H.expect_error_code("invalid_argument", mud_time_keys.def, { kit = {} })
    H.expect_error_code("invalid_argument", mud_time_keys.def, "x")
    local kit = mud_time_keys.wire()
    H.expect_error_code("invalid_argument", mud_time_keys.def, { kit = kit, extra = 1 })
    -- wire 产物两面形状冻结（合同 §3.1）：装载注册面 + 运行钩子面。
    H.truthy(kit.condition_registrations.has_time_key ~= nil
        and kit.condition_registrations.not_has_time_key ~= nil, "注册面两类型在场")
    H.eq("mud_time_keys", kit.condition_registrations.has_time_key.bridge, "桥名注册")
    H.truthy(type(kit.condition_registrations.has_time_key.load) == "function",
        "注册面 load 为函数")
    H.truthy(type(kit.condition_hooks.has_time_key) == "function"
        and type(kit.condition_hooks.not_has_time_key) == "function", "钩子面两函数在场")
end)

H.test("②b mud.def time_keys_kit 形状（泛化校验）+ 机器端口 conditions 校验", function()
    H.expect_error_code("invalid_argument", mud_cap.def, { time_keys_kit = {} })
    H.expect_error_code("invalid_argument", mud_cap.def, { time_keys_kit = "x" })
    local bad_reg = mud_time_keys.wire()
    bad_reg.condition_registrations.has_time_key = { bridge = "mud_time_keys" }
    H.expect_error_code("invalid_argument", mud_cap.def, { time_keys_kit = bad_reg })
    local bad_hook = mud_time_keys.wire()
    bad_hook.condition_hooks.not_has_time_key = nil
    H.expect_error_code("invalid_argument", mud_cap.def, { time_keys_kit = bad_hook })
    -- 机器端口（合同 §3.3）：可选表 + 值全函数；合法注册装配通过（后续用例全程覆盖）。
    local function fake_ports(conditions)
        return {
            append_output = function() end,
            publish = function() end,
            flags = { has = function() return false end, set = function() end,
                clear = function() end },
            journal = { add = function() end },
            conditions = conditions,
        }
    end
    H.truthy(mud_machine.new(fake_ports(
        { has_time_key = function() return nil end })) ~= nil, "合法注册端口装配通过")
    H.expect_error_code("invalid_argument", mud_machine.new, fake_ports("x"))
    H.expect_error_code("invalid_argument", mud_machine.new, fake_ports({ bad = "x" }))
end)

H.test("②c requires 缺注册 → unknown_capability；kit 耗材守卫（双会话）", function()
    local kit = mud_time_keys.wire()
    -- 缺 time_keys：注册期 unknown_capability（capability.lua:93-96）。
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "mtc-no-tk",
        capabilities = {
            clock_cap.def({}),
            mud_cap.def({ time_keys_kit = kit, initial_room_id = "hall" }),
            mud_time_keys.def({ kit = kit }),
        },
        content = { mud_rooms = rooms_time() },
    })
    -- 缺 mud：同径。
    local kit2 = mud_time_keys.wire()
    H.expect_error_code("unknown_capability", multi.new_game, {
        game_id = "mtc-no-mud",
        capabilities = {
            clock_cap.def({}),
            time_keys_cap.def({}),
            mud_time_keys.def({ kit = kit2 }),
        },
        content = { mud_rooms = rooms_time() },
    })
    -- kit 耗材：同 kit 绑定第二会话 → bridge setup invalid_argument；首会话不受影响。
    local game, kit3 = new_time_combo("mtc-kit-a", rooms_time())
    ready(game)
    H.expect_error_code("invalid_argument", new_time_combo, "mtc-kit-b", rooms_time(),
        nil, kit3)
    H.truthy(game:capability("mud"):build_room_view("hall") ~= nil,
        "首会话在失败装配尝试后不受影响")
end)

------------------------------------------------------------------
-- ③ 正负条件 + 三入口一致
------------------------------------------------------------------

H.test("③a has_time_key 负（缺省文案）→ 正（置键放行）；视图/go/execute_action 三入口同径",
    function()
        local game = ready(new_time_combo("mtc-cond-a", rooms_time()))
        local mud = game:capability("mud")
        local tk = game:capability("time_keys")
        local view = mud:build_room_view("hall")
        local action = find_action(view, "go:eastgate")
        H.truthy(action ~= nil, "视图含限时门行动")
        H.falsy(action.is_available, "无键 → 视图不可用")
        H.eq("condition_not_met", action.blocked_code, "视图拦截码")
        H.eq("需要限时键：gate_key。", action.blocked_reason, "缺省文案（合同 §1）")
        local res = mud:execute("go eastgate")
        H.falsy(res.success, "无键 → go 拒绝")
        H.eq("blocked", res.outcome, "go 结果类型")
        H.eq("condition_not_met", res.code, "go 拦截码")
        H.eq("需要限时键：gate_key。", res.message, "go 同径文案")
        res = mud:execute_action("go:eastgate")
        H.falsy(res.success, "无键 → execute_action 拒绝")
        H.eq("condition_not_met", res.code, "execute_action 拦截码")
        H.eq("需要限时键：gate_key。", res.message, "execute_action 同径文案")
        -- 置键（宿主经 time_keys 冻结面；set 自身零事件）→ 三入口一致放行。
        tk:set("gate_key", 1)
        view = mud:build_room_view("hall")
        action = find_action(view, "go:eastgate")
        H.truthy(action ~= nil and action.is_available, "置键 → 视图可用")
        res = mud:execute("go eastgate")
        H.truthy(res.success, "置键 → go 放行: " .. tostring(res.message))
        H.eq("room_changed", res.outcome, "go 结果类型")
        H.eq("closet", mud:current_room_id(), "已进入目标房")
    end)

H.test("③b not_has_time_key 正（无键）→ 负（置键拦截，自定义 message 优先）→ 移键恢复",
    function()
        local game = ready(new_time_combo("mtc-cond-b", rooms_time()))
        local mud = game:capability("mud")
        local tk = game:capability("time_keys")
        H.truthy(mud:execute("go east").success, "进入密室")
        local action_id = "interact:claim:key_box"
        local view = mud:build_room_view("vault")
        local action = find_action(view, action_id)
        H.truthy(action ~= nil and action.is_available, "无锁键 → 键匣视图可用")
        local res = mud:execute("claim key_box")
        H.truthy(res.success, "无锁键 → 交互放行: " .. tostring(res.message))
        H.contains(res.lines, "匣中之物已归你。", "效果文案")
        -- 置锁键 → not_has_time_key 转负：自定义 message 优先（合同 §1）。
        tk:set("box_lock", 1)
        view = mud:build_room_view("vault")
        action = find_action(view, action_id)
        H.falsy(action.is_available, "置锁键 → 视图拦截")
        H.eq("condition_not_met", action.blocked_code, "视图拦截码")
        H.eq("键匣已被封存。", action.blocked_reason, "自定义 message 优先")
        res = mud:execute("claim key_box")
        H.falsy(res.success, "置锁键 → interact 拒绝")
        H.eq("condition_not_met", res.code, "interact 拦截码")
        H.eq("键匣已被封存。", res.message, "interact 同径文案")
        res = mud:execute_action(action_id)
        H.falsy(res.success, "置锁键 → execute_action 拒绝")
        H.eq("键匣已被封存。", res.message, "execute_action 同径文案")
        -- 移键 → 恢复（remove 存在才删；has() 布尔零事件）。
        H.truthy(tk:remove("box_lock"), "remove 存在键返回 true")
        view = mud:build_room_view("vault")
        H.truthy(find_action(view, action_id).is_available, "移键 → 视图恢复")
        H.truthy(mud:execute("claim key_box").success, "移键 → 交互恢复")
    end)

H.test("③c has_time_key 出口与交互对象共用同径（封存符文缺省文案）", function()
    local game = ready(new_time_combo("mtc-cond-c", rooms_time()))
    local mud = game:capability("mud")
    local tk = game:capability("time_keys")
    H.truthy(mud:execute("go east").success, "进入密室")
    local action_id = "interact:touch:sealed_rune"
    local view = mud:build_room_view("vault")
    local action = find_action(view, action_id)
    H.truthy(action ~= nil, "视图含封存符文")
    H.eq("需要限时键：gate_key。", action.blocked_reason, "缺省文案（同出口条件）")
    H.falsy(mud:execute("touch sealed_rune").success, "无键交互拒绝")
    tk:set("gate_key", 2)
    local res = mud:execute("touch sealed_rune")
    H.truthy(res.success, "置键交互放行")
    H.contains(res.lines, "符文感应到限时印记。", "效果文案")
end)

------------------------------------------------------------------
-- ④ 未装（显式拒绝路径）
------------------------------------------------------------------

H.test("④a 纯 mud 未装桥引用新类型 → 装载期 content_invalid（既有「不支持」文案）",
    function()
        local err = H.expect_error_code("content_invalid", multi.new_game, {
            game_id = "mtc-pure-reject",
            capabilities = { mud_cap.def({ initial_room_id = "hall" }) },
            content = { mud_rooms = rooms_time() },
        })
        local msg = tostring(err.message)
        H.truthy(msg:find("has_time_key", 1, true) ~= nil
            and msg:find("不支持的行动条件类型", 1, true) ~= nil,
            "拒绝消息含类型名与既有「不支持」文案（合同 §A：扩展词表随 kit 注入）")
    end)

H.test("④b legacy content_loader 引用新类型 → 既有文案零变（扩展端口未传 → 行为零变）",
    function()
        local content_loader = require("kernel.content_loader")
        local err = H.expect_error_code("content_invalid", content_loader.load,
            { mud_rooms = rooms_time() })
        local msg = tostring(err.message)
        H.truthy(msg:find("不支持的行动条件类型「has_time_key」", 1, true) ~= nil,
            "legacy 错误文案逐字保留（合同 §2 禁改 legacy）")
    end)

H.test("④c kit 传 mud.def 而桥 def 未注册 → 装载过、运行期触达 invalid_argument", function()
    local kit = mud_time_keys.wire()
    local game = multi.new_game({
        game_id = "mtc-kit-no-bridge",
        capabilities = {
            clock_cap.def({}),
            time_keys_cap.def({}),
            mud_cap.def({ time_keys_kit = kit, initial_room_id = "hall" }),
        },
        content = { mud_rooms = rooms_time() },
    })
    local mud = game:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功（装载期纯形状校验不触桥）")
    H.expect_error_code("invalid_argument", mud.build_room_view, mud, "hall")
    H.expect_error_code("invalid_argument", mud.execute, mud, "go eastgate")
end)

------------------------------------------------------------------
-- ⑤ 形状非法与扩展注册端口（直接单元级驱动 mud_content.load）
------------------------------------------------------------------

local function unit_load(rooms, opts)
    return mud_content.load(rooms, opts)
end

-- 单元级装载词表：与 mud.lua setup 同形（基座条件/效果恒使能 + 扩展类型使能）——
-- 基座类型在 CONDITION_BRIDGES/EFFECT_BRIDGES 无桥名注册（base vocab 由宿主恒使能，
-- 该 latent 行为不在本批核定面），单元调用省略任一基座词表会触发既有 format 缺参
-- 崩溃，故按真实宿主形状传参。
local function unit_vocab(with_extension)
    local kit = mud_time_keys.wire()
    local conditions = { has_story_flag = true, missing_story_flag = true }
    if with_extension then
        conditions.has_time_key = true
        conditions.not_has_time_key = true
    end
    return {
        conditions = conditions,
        effects = { text = true, set_story_flag = true, clear_story_flag = true,
            journal = true },
        extension_conditions = with_extension and kit.condition_registrations or nil,
    }
end

H.test("⑤a 形状非法：缺/空/非串 targetId → content_invalid；target_id 别名接受", function()
    local base = unit_vocab(true)
    local function rooms_with(cond)
        local rooms = F.rooms_base()
        table.insert(rooms[2].interactables, {
            id = "shape_probe", name = "形状探针", command = "probe", aliases = {},
            conditions = { cond },
            effects = { { type = "text", text = "x" } },
        })
        return rooms
    end
    local err = H.expect_error_code("content_invalid", unit_load,
        rooms_with({ type = "has_time_key" }), base)
    H.truthy(tostring(err.message):find("targetId", 1, true) ~= nil,
        "缺 targetId 消息含字段路径")
    H.expect_error_code("content_invalid", unit_load,
        rooms_with({ type = "has_time_key", targetId = "" }), base)
    H.expect_error_code("content_invalid", unit_load,
        rooms_with({ type = "has_time_key", targetId = 3 }), base)
    H.expect_error_code("content_invalid", unit_load,
        rooms_with({ type = "not_has_time_key", targetId = "x", message = 5 }), base)
    -- target_id 别名：与内建 has_story_flag 分支冻结行为逐字一致（require_string 先对
    -- targetId 记错误，别名不豁免——probe 实证内建分支别名单独使用即 content_invalid）。
    local alias_err = H.expect_error_code("content_invalid", unit_load,
        rooms_with({ type = "has_time_key", target_id = "gate_key" }), base)
    H.truthy(tostring(alias_err.message):find("targetId", 1, true) ~= nil,
        "别名单独使用与内建分支同径拒绝（冻结行为零分叉）")
end)

H.test("⑤b 扩展注册端口：形状非法/内建冲突/未使能 → invalid_argument 或需组合桥文案",
    function()
        local kit = mud_time_keys.wire()
        local rooms = rooms_time()
        H.expect_error_code("invalid_argument", unit_load, rooms,
            { extension_conditions = "x" })
        H.expect_error_code("invalid_argument", unit_load, rooms,
            { extension_conditions = { has_time_key = { bridge = "mud_time_keys" } } })
        H.expect_error_code("invalid_argument", unit_load, rooms,
            { extension_conditions = { has_time_key = { bridge = "",
                load = function() end } } })
        H.expect_error_code("invalid_argument", unit_load, rooms,
            { extension_conditions = { has_story_flag = { bridge = "x",
                load = function() end } } })
        -- 注册了扩展类型但词表未使能 → 「需组合 mud_time_keys 桥」（端口面支持宿主
        -- 注册而不使能的组合；mud.lua 按 kit 门控，纯 mud 走既有「不支持」文案 §A）。
        -- 词表按真实宿主形状传参（基座条件/效果使能、扩展类型不使能——见 unit_vocab 注释）。
        local without_ext = unit_vocab(false)
        local err = H.expect_error_code("content_invalid", unit_load, rooms,
            { conditions = without_ext.conditions,
              effects = without_ext.effects,
              extension_conditions = mud_time_keys.wire().condition_registrations })
        H.truthy(tostring(err.message):find("需组合 mud_time_keys 桥", 1, true) ~= nil,
            "未使能扩展类型报需组合桥")
        -- 未知字段 → 既有 unknown_keys 警告路径（不拒绝）。
        local probe = F.rooms_base()
        table.insert(probe[2].interactables, {
            id = "warn_probe", name = "警告探针", command = "probe", aliases = {},
            conditions = { { type = "has_time_key", targetId = "gate_key",
                             extra_field = 1 } },
            effects = { { type = "text", text = "x" } },
        })
        local loaded = unit_load(probe, unit_vocab(true))
        local warned = false
        for _, warning in ipairs(loaded.warnings) do
            if warning:find("忽略未知字段", 1, true) ~= nil
                and warning:find("extra_field", 1, true) ~= nil then
                warned = true
            end
        end
        H.truthy(warned, "未知字段走既有警告路径")
    end)

------------------------------------------------------------------
-- ⑥ 存读往返 + 桥节恒空 + restore 零事件
------------------------------------------------------------------

H.test("⑥ 存读往返：restore 重 wire kit 后条件按恢复态评估；桥节恒空；restore 零事件",
    function()
        local game = ready(new_time_combo("mtc-save-a", rooms_time()))
        local mud = game:capability("mud")
        local tk = game:capability("time_keys")
        tk:set("gate_key", 1)
        tk:set("box_lock", 2)
        H.truthy(mud:execute("go east").success, "进入密室")
        H.falsy(mud:execute("claim key_box").success,
            "已置锁键 → 键匣拦截（not_has_time_key 负）")
        local rec = game:save()
        H.truthy(type(rec.sections.mud_time_keys) == "table"
            and type(rec.sections.mud_time_keys.data) == "table"
            and next(rec.sections.mud_time_keys.data) == nil,
            "桥节 mud_time_keys 恒空（键在 time_keys 节；section={version,data} 包裹）")
        H.truthy(type(rec.sections.time_keys) == "table"
            and type(rec.sections.time_keys.data) == "table"
            and rec.sections.time_keys.data[1] ~= nil, "键随 time_keys 节持久化")
        local events, listener = make_collector()
        local game2 = restore_time_combo(rec, { listener })
        H.eq(0, #events, "restore 回填零事件（load_data 零发布）")
        local mud2 = game2:capability("mud")
        H.eq("vault", mud2:current_room_id(), "恢复后房间保持")
        local view = mud2:build_room_view("hall")
        H.truthy(find_action(view, "go:eastgate").is_available,
            "恢复态 gate_key → 出口条件放行")
        view = mud2:build_room_view("vault")
        H.falsy(find_action(view, "interact:claim:key_box").is_available,
            "恢复态 box_lock → not_has_time_key 拦截")
        H.truthy(mud2:execute("touch sealed_rune").success, "恢复态 rune 交互放行")
    end)

------------------------------------------------------------------
-- ⑦ 无隐式清扫（存在性而非期限语义）
------------------------------------------------------------------

H.test("⑦ 期限已过而未清扫 → 条件仍按键存在判真；显式 check_expired 才清扫恰发一次通知",
    function()
        local game = ready(new_time_combo("mtc-sweep-a", rooms_time()))
        local mud = game:capability("mud")
        local tk = game:capability("time_keys")
        local clock = game:capability("clock")
        -- 空白 target 键：check_expired 就地删除（time_keys.lua:345-347 语义）。
        tk:set("gate_key", 1, "")
        local view = mud:build_room_view("hall")
        H.truthy(find_action(view, "go:eastgate").is_available, "置键后出口放行")
        -- 推时钟过期限（limit_days=1 → 推 2 日）：time_keys 不自订阅 clock_changed、
        -- 条件面不触清扫 → 键仍存在（合同 §1：清扫只归 time_keys 面）。
        local events, listener = make_collector()
        game:on_event(listener)
        clock:advance_days(2)
        H.eq(1, #events, "推时钟恰发一次 clock_changed（time_keys 不自订阅、无清扫）")
        local after_clock = #events
        H.truthy(tk:has("gate_key"), "期限已过而未清扫 → 键仍在（无隐式清扫）")
        view = mud:build_room_view("hall")
        H.truthy(find_action(view, "go:eastgate").is_available,
            "视图按存在性判真（非期限语义）")
        H.eq(after_clock, #events, "视图评估零事件")
        local res = mud:execute_action("go:eastgate") -- 放行 → 执行 go → 移房
        H.truthy(res.success, "execute_action 同径放行")
        H.eq("closet", mud:current_room_id(), "已进入目标房")
        H.truthy(tk:has("gate_key"), "评估/执行后键仍未被隐式清扫")
        -- 显式清扫（宿主驱动）：空白 target 就地删除 + 恰发一次 cleared 通知。
        local sweep_events, sweep_listener = make_collector()
        game:on_event(sweep_listener)
        local expired = tk:check_expired()
        H.eq(0, #expired, "空白 target 键就地删除、不进返回")
        H.truthy(tk:has("gate_key") == false, "显式清扫后键已删")
        H.eq(1, #sweep_events, "清扫恰发一次通知")
        H.eq("story_state_changed", sweep_events[1][1], "通知事件名")
        H.truthy(sweep_events[1][2].cleared ~= nil
            and sweep_events[1][2].cleared[1] == "gate_key", "cleared 含键")
        H.falsy(find_action(mud:build_room_view("hall"), "go:eastgate").is_available,
            "清扫后出口条件转负")
    end)

------------------------------------------------------------------
-- ⑧ 只读零事件零写入
------------------------------------------------------------------

H.test("⑧ 条件评估只读：视图/go 拦截/execute_action 拦截零事件零写入（无 story 能力）",
    function()
        local game = ready(new_time_combo("mtc-readonly-a", rooms_time()))
        local mud = game:capability("mud")
        local tk = game:capability("time_keys")
        local events, listener = make_collector()
        game:on_event(listener)
        mud:build_room_view("hall")
        mud:execute("go eastgate")
        mud:execute_action("go:eastgate")
        mud:execute_action("look")
        H.eq(0, #events, "条件评估三入口零事件（不触发剧情不发布通知）")
        H.truthy(tk:has("gate_key") == false, "评估不写键（无键仍无键）")
        local res = mud:execute("read note_board")
        H.truthy(res.success, "纯文本交互不受条件面影响")
        H.eq(0, #events, "只读评估与纯文本交互全程零事件（text 效果不发布）")
    end)

------------------------------------------------------------------
-- ⑨ 双会话隔离
------------------------------------------------------------------

H.test("⑨ 双会话隔离：键与条件互不串；事件互不串", function()
    local ga = ready(new_time_combo("mtc-iso-a2", rooms_time()))
    local gb = ready(new_time_combo("mtc-iso-b2", rooms_time()))
    local events_a, listener_a = make_collector()
    ga:on_event(listener_a)
    local events_b, listener_b = make_collector()
    gb:on_event(listener_b)
    ga:capability("time_keys"):set("gate_key", 1)
    H.truthy(find_action(ga:capability("mud"):build_room_view("hall"),
        "go:eastgate").is_available, "A 置键 → A 出口放行")
    H.falsy(find_action(gb:capability("mud"):build_room_view("hall"),
        "go:eastgate").is_available, "B 无键 → B 出口拦截")
    H.truthy(gb:capability("time_keys"):has("gate_key") == false, "B 无键（节互不串）")
    H.eq(0, #events_b, "B 零事件（A 的置键与评估不外溢）")
    H.eq(0, #events_a, "A 置键零事件（set/remove/has 自身不发事件）")
end)

------------------------------------------------------------------
-- ⑩ 纯 mud 隔离零变
------------------------------------------------------------------

H.test("⑩ 纯 mud 隔离：无 kit 会话行为零变；multi 时间面模块不进 package.loaded", function()
    clear_cache()
    assert_absent(FORBIDDEN_LEGACY, "加载前")
    assert_absent(MULTI_TIME_MODULES, "加载前")
    local game = multi.new_game({
        game_id = "mtc-pure-mud",
        capabilities = { mud_cap.def({ initial_room_id = "hall" }) },
        content = F.content(F.rooms_base()),
    })
    local mud = game:capability("mud")
    ready(game)
    H.truthy(mud:execute("pull 杆").success, "基座谜题拉杆")
    H.truthy(mud:execute("open 机关").success, "基座旗标条件面可用")
    H.truthy(mud:execute("go east").success, "基座移动可用")
    assert_absent(FORBIDDEN_LEGACY, "全链路后")
    assert_absent(MULTI_TIME_MODULES, "全链路后（纯 mud 不拉起 time_keys/clock 桥面）")
end)

------------------------------------------------------------------

-- 本模块增量统计：只取相对入口基线的差值，公共入口下前序模块的通过/失败不进入本汇总。
local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== mud_time_keys 条件测试结果（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failures then
    io.write("失败明细:\n")
    for i = base_failures + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end

-- 失败处置按宿主契约分流（同 test_multi_time_keys.lua）：独立宿主于文件末尾 error 上报
-- （不吞）；公共入口 run_tests.lua 已逐用例统计本模块失败，此处不再 error。
if mod_failed > 0 and STANDALONE then
    error("mud time conditions tests failed")
end
