-- tests/test_multi_clock.lua -- 可选 clock 能力专项（合同 .zcode/optional-time-contract.md §9.1，任务 A）。
-- 不接 run_tests.lua（§8.6 接线归集成者）；独立经 lupa 单文件定向运行，文件尾输出
-- TESTS-MULTI-CLOCK 汇总行（收尾协议同 test_inventory_bounds.lua 先例）。
--
-- 用例组（§9.1 要求全覆盖）：
--   ① 静态守卫与加载隔离（require 白名单恰三项/calendar 零依赖/禁动态执行通道/无 legacy 十键）
--   ② def 拒配置（非表/含键 → invalid_argument「本批不支持任何配置…」；nil/空表通过）
--   ③ clock-only 会话 new/save/restore 往返（默认起点/三入口推进/存档形状/恢复一致/恢复后可推进）
--   ④ advance 三入口与 "clock_changed" 恰一次（amount=0 亦发一次；非法 amount 零事件零变化）
--   ⑤ 离线面零事件与语义（snapshot/view/from_record/advance_days_copy/absolute_slots）
--   ⑥ 坏档逐条（validate 消息逐条 + restore 层 save_invalid：非表/缺字段/范围/未知键/版本/缺节/未知节）
--   ⑦ load 期零事件（restore 全程 + 手工会话 load_data 直调；validate/load 零副作用）
--   ⑧ 双会话隔离（共享 def 各自 setup；状态/事件/存档互不串；跨 game_id 拒绝）
--
-- 共享 Lua 状态说明（test_multi_story.lua 同口径）：既有 legacy 测试可能已把被禁模块
-- 载入 package.loaded，隔离断言采用"清缓存 → 重新加载新入口 → 断言被禁键仍为 nil"。

local H = require("tests.helpers")
local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local multi = require("kernel.multi.game")
local clock_cap = require("kernel.multi.clock")
local calendar = require("kernel.common.calendar")

------------------------------------------------------------------
-- 环境探针（runner 环境 READER/ROOT 全局存在；独立运行时从本文件位置推导根）
------------------------------------------------------------------

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT_DIR = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."

local function read_source(rel_path)
    if type(READER) == "table" and type(READER.read) == "function" then
        return READER.read(rel_path)
    end
    local file = io.open(ROOT_DIR .. "/" .. rel_path, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. ROOT_DIR .. "/" .. rel_path)
    end
    local text = file:read("*a")
    file:close()
    return text
end

------------------------------------------------------------------
-- 静态守卫与断言工具（test_multi_story.lua:33-69 同口径）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
local MULTI_MODULES = {
    "kernel.multi.capability", "kernel.multi.game",
    "kernel.multi.save_sections", "kernel.multi.session_state",
    "kernel.multi.clock",
}
local CLOCK_REQUIRE_WHITELIST = { "kernel.util", "kernel.multi.session_state", "kernel.common.calendar" }

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_MODULES) do package.loaded[name] = nil end
    package.loaded["kernel.common.calendar"] = nil
end

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

local function scan_requires(src, whitelist, where)
    -- 捕获含下划线（[%w%._]+，session_state 先例）；test_multi_story.lua:48-61 同口径
    -- 但此处还断言白名单全覆盖（①a 的恰三项检查），故捕获须不漏。
    for mod in src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then
                ok = true
                break
            end
        end
        if not ok then
            H.fail(where .. "：require 越界 " .. mod)
        end
    end
end

local function assert_no_dynamic_exec(src, where)
    for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute" }) do
        if src:find(banned, 1, true) then
            H.fail(where .. "：源码含动态执行/IO 通道 " .. banned)
        end
    end
end

local function assert_msg(err, sub, where)
    H.truthy(type(err) == "table" and type(err.message) == "string"
        and string.find(err.message, sub, 1, true) ~= nil,
        where .. "：错误消息应含「" .. sub .. "」，实际 "
            .. tostring(type(err) == "table" and err.message or err))
end

local function assert_events_empty(events, where)
    H.eq(0, #events, where .. "：应零事件，实际 " .. tostring(#events))
end

local function count_keys(t)
    local n = 0
    for _ in pairs(t) do
        n = n + 1
    end
    return n
end

-- 手工最小会话（不经 game.lua）：直接驱动 setup 产物 handle 的点号调用约定
-- （save_sections.lua:127/221/253 同形），用于 save_data/validate/load_data 直测。
local function fresh_session()
    local state = session_state.new()
    local def = clock_cap.def{}
    local handle = def.setup({
        state = state,
        content = nil,
        log = { info = function() end, warn = function() end, error = function() end },
        capability = function()
            error({ code = "unknown_capability", message = "clock 能力无依赖，不应被调用" })
        end,
    })
    return state, handle, def
end

local function assert_record_eq(rec, year, month, day, time_slot, where)
    H.eq(year, rec.year, where .. ".year")
    H.eq(month, rec.month, where .. ".month")
    H.eq(day, rec.day, where .. ".day")
    H.eq(time_slot, rec.time_slot, where .. ".time_slot")
end

------------------------------------------------------------------
-- ① 静态守卫与加载隔离
------------------------------------------------------------------

H.test("①a 静态守卫：calendar 零 require、multi/clock require 白名单恰三项、禁动态执行", function()
    local cal_src = read_source("kernel/common/calendar.lua")
    H.eq(nil, cal_src:find("require%s*%("),
        "kernel/common/calendar.lua 不得出现任何 require 调用（§2.1 零依赖，连 util 也不 require）")
    scan_requires(cal_src, {}, "kernel/common/calendar.lua")
    assert_no_dynamic_exec(cal_src, "kernel/common/calendar.lua")

    local cap_src = read_source("kernel/multi/clock.lua")
    scan_requires(cap_src, CLOCK_REQUIRE_WHITELIST, "kernel/multi/clock.lua")
    local found = {}
    for mod in cap_src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        found[mod] = true
    end
    for _, allowed in ipairs(CLOCK_REQUIRE_WHITELIST) do
        H.truthy(found[allowed] == true, "kernel/multi/clock.lua 缺冻结依赖 " .. allowed)
    end
    H.eq(#CLOCK_REQUIRE_WHITELIST, count_keys(found),
        "require 白名单恰三项（§3.3）：util/session_state/calendar，不多不少")
    assert_no_dynamic_exec(cap_src, "kernel/multi/clock.lua")
end)

H.test("①b 清缓存重载 kernel.multi.clock：new_game/save/restore 全程无 legacy 十键", function()
    clear_cache()
    local fresh = require("kernel.multi.clock")
    H.truthy(type(fresh) == "table" and type(fresh.def) == "function",
        "require kernel.multi.clock 应返回带 def 的能力表")
    assert_forbidden_absent("加载 clock 能力之后")
    H.truthy(package.loaded["kernel.common.calendar"] ~= nil, "calendar 应随能力加载（§2 单源）")

    local fresh_multi = require("kernel.multi.game")
    local game = fresh_multi.new_game{ game_id = "iso-clock", capabilities = { fresh.def{} } }
    assert_forbidden_absent("new_game 之后")
    game:capability("clock"):advance_days(1)
    local record = game:save()
    assert_forbidden_absent("save 之后")
    local game2 = fresh_multi.restore(record, { capabilities = { fresh.def{} } })
    assert_forbidden_absent("restore 之后")
    H.eq(2, game2:capability("clock"):snapshot().day, "restore 后 day=2（advance 1 天）")
end)

------------------------------------------------------------------
-- ② def 拒配置（§3.1）
------------------------------------------------------------------

H.test("② def 拒配置：非表/含键 → invalid_argument「本批不支持任何配置…」；nil/空表通过", function()
    local err_str = H.expect_error_code("invalid_argument", clock_cap.def, "calendar-v2")
    assert_msg(err_str, "本批不支持任何配置（日历结构与起始时刻为既有冻结语义）", "def(字符串)")
    local err_num = H.expect_error_code("invalid_argument", clock_cap.def, 7)
    assert_msg(err_num, "本批不支持任何配置", "def(数字)")
    local err_bool = H.expect_error_code("invalid_argument", clock_cap.def, false)
    assert_msg(err_bool, "本批不支持任何配置", "def(boolean)")
    local err_key = H.expect_error_code("invalid_argument", clock_cap.def, { calendar = { days = 365 } })
    assert_msg(err_key, "本批不支持任何配置", "def(含键)")
    local err_key2 = H.expect_error_code("invalid_argument", clock_cap.def, { start_slot = 4 })
    assert_msg(err_key2, "本批不支持任何配置", "def(含键 2)")
    local err_empty_str = H.expect_error_code("invalid_argument", clock_cap.def, "")
    assert_msg(err_empty_str, "本批不支持任何配置", "def(空字符串)")

    local def = clock_cap.def{} -- 空表通过
    H.eq("clock", def.name, "能力名")
    H.eq(1, def.version, "版本")
    H.eq(0, #def.requires, "requires 为空（可单独运行）")
    H.truthy(type(def.setup) == "function", "setup 为函数")
    local def_nil = clock_cap.def() -- nil 通过
    H.eq("clock", def_nil.name)
    H.truthy(def ~= clock_cap.def{}, "def() 每次返回独立 def 表（多会话各用各的）")
end)

------------------------------------------------------------------
-- ③ clock-only 会话 new/save/restore 往返（§5.1）
------------------------------------------------------------------

H.test("③ clock-only 会话：默认起点/三入口推进/save 形状/restore 往返/恢复后可继续推进", function()
    local game = multi.new_game{ game_id = "clock-only-1", capabilities = { clock_cap.def{} } }
    local clk = game:capability("clock")
    local snap0 = clk:snapshot()
    assert_record_eq(snap0, 1, 1, 1, calendar.DEFAULT_START_SLOT, "setup 默认起点")
    H.eq(4, calendar.DEFAULT_START_SLOT, "默认起点为辰时（chen）")
    H.eq("chen", clk:view().time_slot_name, "默认时辰名")

    -- 推进：45 天（跨月）+ 8 时辰（跨日）+ 2 年
    clk:advance_days(45) -- total=45 → 2月16日
    assert_record_eq(clk:snapshot(), 1, 2, 16, 4, "advance_days(45) 跨月")
    clk:advance_time_slots(8) -- slot 4+8=12 → 子时 + 跨日
    assert_record_eq(clk:snapshot(), 1, 2, 17, 0, "advance_time_slots(8) 跨日进位")
    clk:advance_years(2) -- total=46+720=766 → 3年2月17日·子
    local snap2 = clk:snapshot()
    assert_record_eq(snap2, 3, 2, 17, 0, "advance_years(2)")

    local view = clk:view()
    H.eq("zi", view.time_slot_name, "视图时辰名")
    H.eq("子", view.time_slot_name_cn, "视图中文时辰名")
    H.eq(calendar.total_days(snap2), view.total_days, "视图 total_days 与公式互证")
    H.eq(calendar.absolute_slots(snap2), view.absolute_slots, "视图 absolute_slots 与公式互证")

    -- save 形状（§5.1：节名=能力名、节 version=1、data 恰四字段）
    local record = game:save()
    H.eq("multi-game", record.format, "存档 format")
    H.eq(1, count_keys(record.sections), "clock-only 会话仅 clock 节")
    local section = record.sections.clock
    H.truthy(section ~= nil, "存档含 clock 节")
    H.eq(1, section.version, "节 version=1")
    H.eq(4, count_keys(section.data), "存档 data 恰四字段")
    assert_record_eq(section.data, snap2.year, snap2.month, snap2.day, snap2.time_slot, "存档 data")
    H.falsy(section.data.time_slot_name, "存档不含展示字段")

    -- restore 往返（game_id 缺省派生自存档）
    local game2 = multi.restore(record, { capabilities = { clock_cap.def{} } })
    local snap3 = game2:capability("clock"):snapshot()
    assert_record_eq(snap3, snap2.year, snap2.month, snap2.day, snap2.time_slot, "restore 往返一致")

    -- 恢复后活时钟可继续推进并发事件
    local events = {}
    game2:on_event(function(ev, p) events[#events + 1] = { ev = ev, payload = p } end)
    game2:capability("clock"):advance_time_slots(3)
    H.eq(1, #events, "恢复后推进恰发一次 clock_changed")
    H.eq(3, game2:capability("clock"):snapshot().time_slot, "恢复后推进生效")
end)

------------------------------------------------------------------
-- ④ advance 三入口与 "clock_changed" 恰一次（§6.1）
------------------------------------------------------------------

H.test("④ advance 三入口各恰发一次 clock_changed{}（amount=0 亦发）；非法 amount 零事件零变化", function()
    local events = {}
    local game = multi.new_game{
        game_id = "clock-evt", capabilities = { clock_cap.def{} },
        listeners = { function(ev, p) events[#events + 1] = { ev = ev, payload = p } end },
    }
    local clk = game:capability("clock")
    H.eq(0, #events, "setup 期零事件")

    clk:advance_days(0)
    H.eq(1, #events, "advance_days(0) 亦恰发一次")
    clk:advance_time_slots(0)
    H.eq(2, #events, "advance_time_slots(0) 亦恰发一次")
    clk:advance_years(0)
    H.eq(3, #events, "advance_years(0) 亦恰发一次")
    for _, item in ipairs(events) do
        H.eq("clock_changed", item.ev, "事件名")
        H.truthy(type(item.payload) == "table" and next(item.payload) == nil,
            "载荷为空表（mud_engine.lua:420 口径）")
    end
    assert_record_eq(clk:snapshot(), 1, 1, 1, 4, "amount=0 不改变时钟")

    -- 正常推进仍各恰一次
    clk:advance_time_slots(5) -- slot 9
    clk:advance_days(2)
    clk:advance_years(1)
    H.eq(6, #events, "三入口各恰发一次")

    -- 非法 amount：零事件、零变化、消息与 legacy 逐字一致
    local before = clk:snapshot()
    local count = #events
    local e1 = H.expect_error_code("invalid_argument", function() clk:advance_days(-1) end)
    H.eq("advance_days 需要非负整数。", e1.message, "advance_days 消息对齐 clock.lua:84")
    local e2 = H.expect_error_code("invalid_argument", function() clk:advance_time_slots(1.5) end)
    H.eq("advance_time_slots 需要非负整数。", e2.message, "advance_time_slots 消息对齐 clock.lua:92")
    local e3 = H.expect_error_code("invalid_argument", function() clk:advance_years(-1) end)
    H.eq("advance_years 需要非负整数。", e3.message, "advance_years 消息对齐 clock.lua:104")
    H.eq(count, #events, "非法 amount 零事件")
    local after = clk:snapshot()
    assert_record_eq(after, before.year, before.month, before.day, before.time_slot, "非法 amount 零变化")
end)

------------------------------------------------------------------
-- ⑤ 离线面零事件与语义（§3.2/§6.1）
------------------------------------------------------------------

H.test("⑤ 离线面零事件与语义：snapshot/view/from_record/advance_days_copy/absolute_slots", function()
    local events = {}
    local game = multi.new_game{
        game_id = "clock-offline", capabilities = { clock_cap.def{} },
        listeners = { function(ev) events[#events + 1] = ev end },
    }
    local clk = game:capability("clock")
    clk:advance_days(1) -- 建立非默认态（day=2）；事件计数随后清零
    events = {}

    -- snapshot：独立拷贝、恰四字段
    local snap = clk:snapshot()
    assert_events_empty(events, "snapshot")
    H.eq(4, count_keys(snap), "snapshot 恰四字段（record 同型）")
    snap.year = 99
    H.eq(1, clk:snapshot().year, "snapshot 改动不回写活时钟")

    -- view：恰八字段、与 calendar 公式互证
    local view = clk:view()
    assert_events_empty(events, "view")
    H.eq(8, count_keys(view), "view 恰八字段（clock.lua:119-130 同型）")
    local rec = clk:snapshot()
    H.eq(calendar.total_days(rec), view.total_days, "view.total_days")
    H.eq(calendar.absolute_slots(rec), view.absolute_slots, "view.absolute_slots")
    H.eq(calendar.slot_name(rec), view.time_slot_name, "view.time_slot_name")
    H.eq(calendar.slot_name_cn(rec), view.time_slot_name_cn, "view.time_slot_name_cn")

    -- from_record：独立拷贝、多余键丢弃、范围校验逐字段
    local copy = clk:from_record(rec)
    assert_events_empty(events, "from_record")
    H.truthy(copy ~= rec, "from_record 返回独立表")
    H.eq(4, count_keys(copy), "from_record 恰四字段")
    copy.day = 77
    H.eq(rec.day, clk:from_record(rec).day, "副本改动不影响再拷贝")
    H.expect_error_code("save_invalid", function() clk:from_record("x") end)
    H.expect_error_code("save_invalid", function() clk:from_record(nil) end)
    H.expect_error_code("save_invalid", function() clk:from_record({ year = 0, month = 1, day = 1, time_slot = 4 }) end)
    H.expect_error_code("save_invalid", function() clk:from_record({ year = 1, month = 13, day = 1, time_slot = 4 }) end)
    H.expect_error_code("save_invalid", function() clk:from_record({ year = 1, month = 1, day = 31, time_slot = 4 }) end)
    H.expect_error_code("save_invalid", function() clk:from_record({ year = 1, month = 1, day = 1, time_slot = 12 }) end)
    H.expect_error_code("save_invalid", function() clk:from_record({ year = 1, month = 1, day = 1, time_slot = "chen" }) end)
    H.expect_error_code("save_invalid", function() clk:from_record({ year = 1, month = 1, day = 1 }) end) -- 缺字段
    local with_extra = clk:from_record({ year = 2, month = 3, day = 4, time_slot = 5, extra = true })
    H.eq(4, count_keys(with_extra), "多余键不拒绝且被丢弃（clock.lua:42-56 parity）")
    assert_record_eq(with_extra, 2, 3, 4, 5, "多余键场景四字段")
    assert_events_empty(events, "from_record 错误路径")

    -- advance_days_copy：副本推进、入参不改、整日推进时辰不变
    local base = { year = 1, month = 1, day = 30, time_slot = 7 }
    local moved = clk:advance_days_copy(base, 1)
    assert_events_empty(events, "advance_days_copy")
    H.eq(30, base.day, "入参不改（base 仍为 1月30日）")
    assert_record_eq(moved, 1, 2, 1, 7, "整日推进时辰不变")
    H.eq(calendar.total_days(base) + 1, calendar.total_days(moved), "恰推进一天")
    local far = clk:advance_days_copy(base, 365)
    assert_record_eq(far, 2, 2, 5, 7, "跨年推进")
    local e_copy = H.expect_error_code("invalid_argument", function() clk:advance_days_copy(base, -1) end)
    H.eq("advance_days 需要非负整数。", e_copy.message, "amount 消息与 legacy advance_days 面一致")
    H.expect_error_code("invalid_argument", function() clk:advance_days_copy(base, 2.5) end)
    H.expect_error_code("invalid_argument", function() clk:advance_days_copy(base, "1") end)
    H.expect_error_code("save_invalid", function() clk:advance_days_copy("x", 1) end)
    H.expect_error_code("save_invalid", function() clk:advance_days_copy({ year = 1, month = 13, day = 1, time_slot = 0 }, 1) end)
    H.eq(30, base.day, "非法调用不改入参（base 仍为 1月30日）")
    assert_events_empty(events, "advance_days_copy 错误路径")

    -- absolute_slots：公式互证 + 零事件
    H.eq(calendar.absolute_slots(base), clk:absolute_slots(base), "absolute_slots 公式")
    H.eq(calendar.absolute_slots(clk:snapshot()), clk:absolute_slots(clk:snapshot()), "absolute_slots 活时钟")
    H.expect_error_code("save_invalid", function() clk:absolute_slots("x") end)
    assert_events_empty(events, "absolute_slots")
end)

------------------------------------------------------------------
-- ⑥ 坏档逐条（§3.2 validate / §5.1 restore 层）
------------------------------------------------------------------

H.test("⑥a validate 逐条返回坏档消息（合法 nil；非表/缺字段/范围/未知键/确定性）", function()
    local state, handle = fresh_session()
    local good = handle.save_data(state)
    H.eq(nil, handle.validate(good), "合法存档返回 nil")
    H.eq(nil, handle.validate(good, nil), "content 缺省仍合法")
    H.truthy(string.find(handle.validate("x"), "clock 存档 data 必须是表", 1, true) ~= nil, "非表消息")
    H.truthy(string.find(handle.validate(42), "实际 number", 1, true) ~= nil, "非表消息含实际类型")
    H.truthy(string.find(handle.validate(nil), "实际 nil", 1, true) ~= nil, "nil 存档消息")

    local missing = { year = 1, month = 1, day = 1 }
    local msg_missing = handle.validate(missing)
    H.truthy(string.find(msg_missing, "clock.time_slot", 1, true) ~= nil, "缺字段消息含字段路径")
    H.truthy(string.find(msg_missing, "实际 nil", 1, true) ~= nil, "缺字段消息含实际 nil")
    H.truthy(string.find(handle.validate({}), "clock.year", 1, true) ~= nil, "空表报首个缺字段 year")
    H.truthy(string.find(handle.validate({ year = 0, month = 1, day = 1, time_slot = 4 }), "clock.year", 1, true) ~= nil)
    H.truthy(string.find(handle.validate({ year = 1, month = 13, day = 1, time_slot = 4 }), "clock.month", 1, true) ~= nil)
    H.truthy(string.find(handle.validate({ year = 1, month = 1, day = 31, time_slot = 4 }), "clock.day", 1, true) ~= nil)
    H.truthy(string.find(handle.validate({ year = 1, month = 1, day = 1, time_slot = 12 }), "clock.time_slot", 1, true) ~= nil)
    H.truthy(string.find(handle.validate({ year = 1.5, month = 1, day = 1, time_slot = 4 }), "clock.year", 1, true) ~= nil)
    H.truthy(string.find(handle.validate({ year = "1", month = 1, day = 1, time_slot = 4 }), "clock.year", 1, true) ~= nil)

    H.truthy(string.find(handle.validate({ year = 1, month = 1, day = 1, time_slot = 4, extra = 1 }), "未知键", 1, true) ~= nil, "未知键消息")
    local msg_multi = handle.validate({ year = 1, month = 1, day = 1, time_slot = 4, zzz = 1, aaa = 2 })
    H.truthy(string.find(msg_multi, "「aaa」", 1, true) ~= nil, "多未知键按字节序报告首个（确定性）")
    H.truthy(string.find(handle.validate({ extra = 1 }), "未知键", 1, true) ~= nil, "未知键优先于缺字段")
    H.truthy(string.find(handle.validate({ year = 1, month = 1, day = 1, time_slot = 4, extra = 1 }),
        "「extra」", 1, true) ~= nil, "未知键消息含键名")

    -- validate 零副作用：校验不改节、不发事件
    local load_events = {}
    session_state.on_event(state, function(ev) load_events[#load_events + 1] = ev end)
    local before = handle.save_data(state)
    handle.validate({ year = 0 })
    handle.validate("x")
    assert_events_empty(load_events, "validate 零事件")
    local after = handle.save_data(state)
    assert_record_eq(after, before.year, before.month, before.day, before.time_slot, "validate 零副作用")
end)

H.test("⑥b restore 坏档逐条 save_invalid（data 形状/validate 消息/节 version/缺节/未知节/game_id）", function()
    local game = multi.new_game{ game_id = "clock-bad", capabilities = { clock_cap.def{} } }
    game:capability("clock"):advance_days(3)
    local record = game:save()

    local function bad(mutate)
        local copy = util.deepcopy(record)
        mutate(copy)
        return copy
    end

    -- 对照：原档可恢复
    local ok_game = multi.restore(record, { capabilities = { clock_cap.def{} } })
    H.eq(4, ok_game:capability("clock"):snapshot().day, "未改动存档可恢复")

    -- data 非表 / data 缺失（save_sections 层）
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock.data = "x" end), { capabilities = { clock_cap.def{} } })
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock.data = nil end), { capabilities = { clock_cap.def{} } })
    -- validate 消息 → save_invalid（缺字段/范围/未知键）
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock.data.time_slot = nil end), { capabilities = { clock_cap.def{} } })
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock.data.month = 13 end), { capabilities = { clock_cap.def{} } })
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock.data.day = 31 end), { capabilities = { clock_cap.def{} } })
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock.data.time_slot = 12 end), { capabilities = { clock_cap.def{} } })
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock.data.extra = 1 end), { capabilities = { clock_cap.def{} } })
    -- 节 version 无迁移链（§5.1）
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock.version = 2 end), { capabilities = { clock_cap.def{} } })
    -- 已注册能力节缺失 / 未知节（§5.1）
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.clock = nil end), { capabilities = { clock_cap.def{} } })
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.other = { version = 1, data = {} } end),
        { capabilities = { clock_cap.def{} } })
    -- 跨 game_id 隔离（save_sections §3.5）
    H.expect_error_code("save_invalid", multi.restore, record,
        { game_id = "clock-other", capabilities = { clock_cap.def{} } })
end)

------------------------------------------------------------------
-- ⑦ load 期零事件（§7.6）
------------------------------------------------------------------

H.test("⑦ load 期零事件：restore 全程（setup+校验+回填+load_data）零事件；load_data 整体替换零副作用", function()
    -- 会话级：listeners 在 setup 前注册，setup/校验/回填/load_data 任一发布都会被捕获
    local game = multi.new_game{ game_id = "clock-load", capabilities = { clock_cap.def{} } }
    game:capability("clock"):advance_days(7)
    game:capability("clock"):advance_time_slots(2)
    local record = game:save()
    local events = {}
    local game2 = multi.restore(record, {
        capabilities = { clock_cap.def{} },
        listeners = { function(ev) events[#events + 1] = ev end },
    })
    assert_events_empty(events, "restore 全程零事件（publish 同步直调无抑制，load 期不得触发监听器）")
    assert_record_eq(game2:capability("clock"):snapshot(), 1, 1, 8, 6, "回填内容正确")

    -- 手工会话：load_data 直调（save_sections.lua:253 点号同形）零事件 + 整体替换 + 清旧键
    local state, handle = fresh_session()
    local load_events = {}
    session_state.on_event(state, function(ev) load_events[#load_events + 1] = ev end)
    state.sections.clock.extra = "stale" -- 制造恢复前旧键
    handle.load_data(state, { year = 2, month = 3, day = 4, time_slot = 5 })
    assert_events_empty(load_events, "load_data 零事件")
    local after = handle.save_data(state)
    assert_record_eq(after, 2, 3, 4, 5, "load_data 以 data 替换节内容")
    H.eq(4, count_keys(after), "load_data 后存档恰四字段")
    H.eq(nil, state.sections.clock.extra, "节内旧键已清除（整体替换）")
    H.eq(4, count_keys(state.sections.clock), "节内恰四字段")
    -- load_data 深拷贝语义：改入参不回读
    local payload = { year = 3, month = 1, day = 1, time_slot = 0 }
    handle.load_data(state, payload)
    payload.year = 999
    H.eq(3, handle.save_data(state).year, "load_data 持深拷贝（改入参不回读）")
end)

------------------------------------------------------------------
-- ⑧ 双会话隔离（共享 def 各自 setup）
------------------------------------------------------------------

H.test("⑧ 双会话隔离：共享 def 状态/事件互不串；存档各回各档；跨 game_id 拒绝", function()
    local shared_def = clock_cap.def{}
    local events_a, events_b = {}, {}
    local ga = multi.new_game{
        game_id = "clock-a", capabilities = { shared_def },
        listeners = { function(ev) events_a[#events_a + 1] = ev end },
    }
    local gb = multi.new_game{
        game_id = "clock-b", capabilities = { shared_def },
        listeners = { function(ev) events_b[#events_b + 1] = ev end },
    }
    ga:capability("clock"):advance_days(100) -- total=100 → 4月11日
    assert_record_eq(ga:capability("clock"):snapshot(), 1, 4, 11, 4, "A 推进生效")
    assert_record_eq(gb:capability("clock"):snapshot(), 1, 1, 1, 4, "B 保持默认起点")
    H.truthy(#events_a > 0, "A 会话有事件")
    H.eq(0, #events_b, "B 会话零事件（监听器互不串）")

    local ra = ga:save()
    local rb = gb:save()
    H.eq(100, calendar.total_days(ra.sections.clock.data), "A 存档含推进")
    H.eq(0, calendar.total_days(rb.sections.clock.data), "B 存档为默认")
    local ra2 = multi.restore(ra, { capabilities = { shared_def } })
    H.eq(11, ra2:capability("clock"):snapshot().day, "A 档恢复 A 态")
    local rb2 = multi.restore(rb, { capabilities = { shared_def } })
    assert_record_eq(rb2:capability("clock"):snapshot(), 1, 1, 1, 4, "B 档恢复 B 态")
    -- A 的档喂给显式 game_id=B 的会话 → save_invalid（跨游戏隔离）
    H.expect_error_code("save_invalid", multi.restore, ra,
        { game_id = "clock-b", capabilities = { shared_def } })
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；§8.6 接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-MULTI-CLOCK PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
