-- tests/test_multi_time_keys.lua -- 可选 time_keys 能力验收（合同 .zcode/optional-time-contract.md §4/§5/§6.2/§9.2）。
-- 专项不接 run_tests.lua（接线归集成者 §8.6；只追加不删旧条目由集成者处理）。
--
-- clock 依赖用内联 stub def（§9.2）：按 §3.2 冻结面实现最小四字段算术——夹具级替身
-- 非生产分叉（kernel/multi/time_keys.lua 不 require calendar/clock，全部时钟运算经
-- §3.2 面）；真实 clock 能力互证归集成者端到端（§8.6）。
--
-- 覆盖（§9.2 用例清单 + §4/§5/§6.2 硬约束）：
--   ①  def 形状与 options 拒绝 / 独立性（FORBIDDEN_LEGACY 十键 + kernel.common.calendar）/
--      静态守卫（require 白名单恰 {kernel.util, kernel.multi.session_state}、无动态执行/IO）
--   ②  set（started_at=快照、deadline 整日推进时辰不变、同 key 整体替换、返回深拷贝）/
--      set·remove·has 零事件 / 参数校验 invalid_argument / target 非串归 "" /
--      set 用快照而非活时钟
--   ③  check_expired：严格 >（= 不触发）/ 稳定排序（deadline 总时辰数升序 + key 字节序
--      平局）/ 空白 target 就地删 + 恰一次 story_state_changed {cleared=字节序} /
--      有目标可重复返回
--   ④  acknowledge 三元组（key 存在 + target 逐字节 + deadline 四字段全等）成功删除并发
--      {time_key,set=false}；失败各分支零改动零事件；重设同 key 后旧确认失效
--   ⑤  entries_view key 字节序 + 深拷贝隔离
--   ⑥  validate 坏档逐条（下标字段路径/key 重复/范围/target 字符串，不重算 deadline）/
--      nil 兼容（validate(nil) 合法、load nil→空映射）/ 存读往返（restore load 期零事件、
--      deadline 不重算证据）/ restore 坏档拒绝
--   ⑦  requires={"clock"} 缺注册即 unknown_capability / 双会话隔离
--
-- 运行方式同 tests/test_time_keys_save.lua（两种宿主）：公共入口 tests/run_tests.lua 注入
-- READER 后 dofile（集成者接线后），逐用例失败由入口 H.results 统计；独立 dofile 自建
-- READER，失败>0 时于文件末尾 error 上报（不吞失败）；统计只取相对入口基线的增量差值，
-- 不重置、不篡改共享统计表。

-- 宿主适配：独立运行时（无 run_tests.lua 的 READER）自建读取器。
local STANDALONE = READER == nil
if STANDALONE then
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path
    READER = {}
    function READER.read(path)
        local abs = ROOT .. "/" .. path
        local file = io.open(abs, "r")
        if not file then
            error("测试读取源码失败：找不到 " .. abs)
        end
        local text = file:read("*a")
        file:close()
        return text
    end
end

local H = require("tests.helpers")
local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local multi = require("kernel.multi.game")
local time_keys_cap = require("kernel.multi.time_keys")

H.current_file = "tests/test_multi_time_keys.lua"

io.write("== tests/test_multi_time_keys.lua（宿主: " .. _VERSION .. "）==\n")
io.write("项目根: " .. tostring(ROOT) .. "\n")

-- 本模块统计基线：公共入口下 H.results 为跨模块共享累计表（helpers 单例），
-- 尾部汇总只取相对该基线的增量差值；不清零、不篡改共享表本身。
local base_passed = H.results.passed
local base_failed = H.results.failed
local base_failures = #H.results.failures

------------------------------------------------------------------
-- 探针与工具
------------------------------------------------------------------

-- 被禁 legacy 十键（test_multi_game_integration.lua:31-36 同清单）+ 本能力不许引入的
-- kernel.common.calendar（§4.4：除 util/session_state 外零 require）。
local FORBIDDEN = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
    "kernel.common.calendar",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN) do package.loaded[name] = nil end
    for _, name in ipairs({ "kernel.multi.capability", "kernel.multi.game",
        "kernel.multi.save_sections", "kernel.multi.session_state",
        "kernel.multi.time_keys" }) do
        package.loaded[name] = nil
    end
end

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁模块 " .. name)
        end
    end
end

-- 静态扫描 require 白名单（复用证据 + 无 legacy 依赖的源级保证，test_multi_story.lua 先例）。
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

local function deep_eq(a, b)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    local n = 0
    for k, v in pairs(a) do
        n = n + 1
        if not deep_eq(v, b[k]) then
            return false
        end
    end
    local m = 0
    for _ in pairs(b) do
        m = m + 1
    end
    return n == m
end

local function make_collector()
    local events = {}
    return events, function(ev, payload)
        events[#events + 1] = { ev, payload }
    end
end

local function story_events(events)
    local out = {}
    for _, e in ipairs(events) do
        if e[1] == "story_state_changed" then
            out[#out + 1] = e[2]
        end
    end
    return out
end

------------------------------------------------------------------
-- 内联 stub clock def（测试夹具：按 §3.2 冻结面实现最小四字段算术；
-- 非生产分叉——真实 clock 能力互证归集成者端到端 §8.6）
------------------------------------------------------------------

local CAL_SLOTS_PER_DAY = 12
local CAL_DAYS_PER_MONTH = 30
local CAL_MONTHS_PER_YEAR = 12
local CAL_DAYS_PER_YEAR = CAL_DAYS_PER_MONTH * CAL_MONTHS_PER_YEAR
local CAL_DEFAULT_SLOT = 4 -- chen（既有默认起始时辰，clock.lua:23）

local function cal_total_days(c)
    return (c.year - 1) * CAL_DAYS_PER_YEAR + (c.month - 1) * CAL_DAYS_PER_MONTH + c.day - 1
end

local function cal_absolute_slots(c)
    return cal_total_days(c) * CAL_SLOTS_PER_DAY + c.time_slot
end

local function cal_set_total_days(c, total)
    c.year = math.floor(total / CAL_DAYS_PER_YEAR) + 1
    local day_of_year = total % CAL_DAYS_PER_YEAR
    c.month = math.floor(day_of_year / CAL_DAYS_PER_MONTH) + 1
    c.day = day_of_year % CAL_DAYS_PER_MONTH + 1
end

local function cal_check_field(value, name, min, max)
    if not util.is_integer(value) or value < min or value > max then
        local range = max == math.huge and string.format("≥%d", min)
            or string.format("%d..%d", min, max)
        util.fail("save_invalid", string.format(
            "clock.%s 必须是 %s 的整数，实际 %s。", name, range, tostring(value)))
    end
end

-- 校验并返回独立四字段拷贝（对齐 §3.2 from_record；记录消息风格 clock.lua:27-29）。
local function cal_from_record(record)
    if type(record) ~= "table" then
        util.fail("save_invalid", "clock 记录必须是表。")
    end
    cal_check_field(record.year, "year", 1, math.huge)
    cal_check_field(record.month, "month", 1, CAL_MONTHS_PER_YEAR)
    cal_check_field(record.day, "day", 1, CAL_DAYS_PER_MONTH)
    cal_check_field(record.time_slot, "time_slot", 0, CAL_SLOTS_PER_DAY - 1)
    return {
        year = record.year,
        month = record.month,
        day = record.day,
        time_slot = record.time_slot,
    }
end

local function stub_clock_def()
    return {
        name = "clock",
        version = 1,
        requires = {},
        setup = function(ctx)
            local session = ctx.state
            -- 节表每次现取（不闭包捕获）：save_sections.restore 会整节替换表
            -- （save_sections.lua:246-254），捕获旧表会读到恢复前状态。
            local function live()
                return session_state.section_data(session, "clock")
            end
            local init = live()
            init.year, init.month, init.day, init.time_slot = 1, 1, 1, CAL_DEFAULT_SLOT

            local function check_amount(n, what)
                if not util.is_integer(n) or n < 0 then
                    util.fail("invalid_argument", what .. " 需要非负整数。")
                end
            end

            local handle = {}

            -- 调用归一（冒号/点号均支持，story.lua:497-511 先例）。
            local function arg1(first, second)
                if first == handle then
                    return second
                end
                return first
            end

            function handle.snapshot()
                local cur = live()
                return {
                    year = cur.year,
                    month = cur.month,
                    day = cur.day,
                    time_slot = cur.time_slot,
                }
            end

            function handle.from_record(first, second)
                return cal_from_record(arg1(first, second))
            end

            function handle.advance_days_copy(first, second, third)
                local record, amount
                if first == handle then
                    record, amount = second, third
                else
                    record, amount = first, second
                end
                check_amount(amount, "advance_days")
                local copy = cal_from_record(record)
                cal_set_total_days(copy, cal_total_days(copy) + amount)
                return copy -- 整日推进时辰不变；入参不改；纯离线零事件
            end

            function handle.absolute_slots(first, second)
                return cal_absolute_slots(cal_from_record(arg1(first, second)))
            end

            function handle.advance_days(first, second)
                local amount = arg1(first, second)
                check_amount(amount, "advance_days")
                local cur = live()
                cal_set_total_days(cur, cal_total_days(cur) + amount)
                session_state.publish(session, "clock_changed", {})
            end

            function handle.advance_time_slots(first, second)
                local amount = arg1(first, second)
                check_amount(amount, "advance_time_slots")
                local cur = live()
                local total_slots = cur.time_slot + amount
                local elapsed_days = math.floor(total_slots / CAL_SLOTS_PER_DAY)
                cur.time_slot = total_slots % CAL_SLOTS_PER_DAY
                if elapsed_days > 0 then
                    cal_set_total_days(cur, cal_total_days(cur) + elapsed_days)
                end
                session_state.publish(session, "clock_changed", {})
            end

            function handle.advance_years(first, second)
                local amount = arg1(first, second)
                check_amount(amount, "advance_years")
                local cur = live()
                cal_set_total_days(cur, cal_total_days(cur) + amount * CAL_DAYS_PER_YEAR)
                session_state.publish(session, "clock_changed", {})
            end

            function handle.save_data(first, second)
                local cur = session_state.section_data(arg1(first, second) or session, "clock")
                return {
                    year = cur.year,
                    month = cur.month,
                    day = cur.day,
                    time_slot = cur.time_slot,
                }
            end

            function handle.validate(first, second)
                local data = arg1(first, second)
                if type(data) ~= "table" then
                    return "clock 存档 data 必须是表，实际 " .. type(data) .. "。"
                end
                local ok, err = pcall(cal_from_record, data)
                if not ok then
                    return tostring(type(err) == "table" and err.message or err)
                end
                return nil
            end

            function handle.load_data(first, second)
                local st = session
                local data = second
                if first ~= handle then
                    st = first or session
                end
                local cur = session_state.section_data(st, "clock")
                local copy = cal_from_record(data)
                cur.year, cur.month, cur.day, cur.time_slot =
                    copy.year, copy.month, copy.day, copy.time_slot
            end

            return handle
        end,
    }
end

------------------------------------------------------------------
-- 会话夹具
------------------------------------------------------------------

local function new_game(game_id, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = { stub_clock_def(), time_keys_cap.def{} },
        listeners = listeners,
    }
end

-- 存档条目构造器（validate 用例；合法基线项）。
local function valid_item(key, overrides)
    local item = {
        key = key,
        started_at = { year = 1, month = 1, day = 1, time_slot = 4 },
        limit_days = 1,
        deadline_at = { year = 1, month = 1, day = 2, time_slot = 4 },
        target_story_id = "seg",
    }
    for k, v in pairs(overrides or {}) do
        item[k] = v
    end
    return item
end

------------------------------------------------------------------
-- ① def 形状 / 独立性 / 静态守卫
------------------------------------------------------------------

H.test("①a def 形状：name/version/requires={\"clock\"}；options 仅 nil/空表，含键或非表 → invalid_argument", function()
    local d_nil = time_keys_cap.def()
    local d_empty = time_keys_cap.def{}
    H.eq(d_nil.name, "time_keys", "def()：name=time_keys")
    H.eq(d_nil.version, 1, "def()：version=1")
    H.truthy(deep_eq(d_nil.requires, { "clock" }), "requires 恰为 {\"clock\"}（显式依赖）")
    H.eq(type(d_nil.setup), "function", "setup 为函数")
    H.truthy(deep_eq(d_empty.requires, { "clock" }), "def{}：同形状")
    H.expect_error_code("invalid_argument", function() time_keys_cap.def{ any_key = 1 } end)
    H.expect_error_code("invalid_argument", function() time_keys_cap.def("x") end)
    H.expect_error_code("invalid_argument", function() time_keys_cap.def(1) end)
end)

H.test("①b 独立性：清缓存加载 kernel.multi.time_keys + new_game/save/restore 全程无 legacy/calendar", function()
    clear_cache()
    local fresh_tk = require("kernel.multi.time_keys")
    local fresh_multi = require("kernel.multi.game")
    H.truthy(type(fresh_tk) == "table" and type(fresh_tk.def) == "function",
        "require kernel.multi.time_keys 应返回带 def 的能力表")
    assert_forbidden_absent("加载 time_keys 能力之后")

    local game = fresh_multi.new_game{
        game_id = "iso-tk-1", capabilities = { stub_clock_def(), fresh_tk.def{} },
    }
    assert_forbidden_absent("new_game 之后")
    local s = game:capability("time_keys")
    s:set("k", 2, "seg")
    local record = game:save()
    assert_forbidden_absent("save 之后")
    local game2 = fresh_multi.restore(record, {
        capabilities = { stub_clock_def(), fresh_tk.def{} },
    })
    assert_forbidden_absent("restore 之后")
    H.truthy(game2:capability("time_keys"):has("k"), "restore 后键仍在")
end)

H.test("①c 静态守卫：require 白名单恰 {kernel.util, kernel.multi.session_state}；无动态执行/IO", function()
    local src = READER.read("kernel/multi/time_keys.lua")
    scan_requires(src, { "kernel.util", "kernel.multi.session_state" },
        "kernel/multi/time_keys.lua")
    assert_no_dynamic_exec(src, "kernel/multi/time_keys.lua")
end)

------------------------------------------------------------------
-- ② 运行态：set/remove/has
------------------------------------------------------------------

H.test("②a set：started_at=快照、deadline=整日推进时辰不变、字段齐全、has 命中", function()
    local game = new_game("tk-set-basic")
    local s = game:capability("time_keys")
    local entry = s:set("k1", 3, "seg_a")
    H.truthy(deep_eq(entry.started_at, { year = 1, month = 1, day = 1, time_slot = 4 }),
        "started_at 为当时快照（默认起点 day1·chen）")
    H.truthy(deep_eq(entry.deadline_at, { year = 1, month = 1, day = 4, time_slot = 4 }),
        "deadline=started_at+3 整日，时辰不变")
    H.eq(entry.limit_days, 3, "limit_days")
    H.eq(entry.target_story_id, "seg_a", "target_story_id")
    H.eq(entry.key, "k1", "key")
    H.truthy(s:has("k1"), "has 命中")
    H.eq(#s:entries_view(), 1, "映射恰一条")
    -- 返回值深拷贝：外改不伤内
    entry.limit_days = 99
    entry.deadline_at.day = 99
    H.eq(s:entries_view()[1].limit_days, 3, "返回拷贝改动不影响内部")
    H.eq(s:entries_view()[1].deadline_at.day, 4, "返回拷贝改动不影响 deadline")
end)

H.test("②b set 同 key 整体替换：恰一条、全部字段以新值为准", function()
    local game = new_game("tk-set-replace")
    local s = game:capability("time_keys")
    s:set("k", 1, "old")
    s:set("k", 7, "new")
    local view = s:entries_view()
    H.eq(#view, 1, "同 key 替换后映射恰一条")
    H.eq(view[1].limit_days, 7, "limit_days 以新值为准")
    H.eq(view[1].target_story_id, "new", "target 以新值为准")
    H.truthy(deep_eq(view[1].deadline_at, { year = 1, month = 1, day = 8, time_slot = 4 }),
        "deadline 以新期限为准（day1+7）")
end)

H.test("②c set/remove/has 零事件；remove/has 布尔返回", function()
    local events, listener = make_collector()
    local game = new_game("tk-zero-event", { listener })
    local s = game:capability("time_keys")
    H.falsy(s:has("nope"), "has 未命中 → false")
    H.falsy(s:remove("nope"), "remove 未命中 → false")
    s:set("k1", 1, "s")
    H.truthy(s:has("k1"), "has 命中 → true")
    H.truthy(s:remove("k1"), "remove 命中 → true")
    H.falsy(s:has("k1"), "删除后 has → false")
    H.eq(#events, 0, "set/remove/has 全程零事件（set/remove/has 不发事件，timekeys-contract §0.2）")
end)

H.test("②d set 参数校验：key 非空串、limit_days 整数≥1 → invalid_argument；target 非串归空串", function()
    local game = new_game("tk-set-args")
    local s = game:capability("time_keys")
    local e1 = H.expect_error_code("invalid_argument", function() s:set("", 1) end)
    H.contains({ e1.message }, "time key 必须是非空字符串", "key 消息")
    H.expect_error_code("invalid_argument", function() s:set(nil, 1) end)
    H.expect_error_code("invalid_argument", function() s:set(42, 1) end)
    local e2 = H.expect_error_code("invalid_argument", function() s:set("k", 0) end)
    H.contains({ e2.message }, "limit_days 必须是 ≥1 的整数", "limit_days 消息")
    H.expect_error_code("invalid_argument", function() s:set("k", 1.5) end)
    H.expect_error_code("invalid_argument", function() s:set("k", "2") end)
    -- 非字符串 target 按 ""（time_keys.lua:85-87）；空串与空白串合法
    H.eq(s:set("t1", 1, 123).target_story_id, "", "数字 target → 空串")
    H.eq(s:set("t2", 1, nil).target_story_id, "", "nil target → 空串")
    H.eq(s:set("t3", 1, "").target_story_id, "", "空串 target 保留")
end)

H.test("②e set 用当时快照而非活时钟：advance 后 set，started_at/deadline 均锚定快照", function()
    local game = new_game("tk-set-snapshot")
    local clock = game:capability("clock")
    local s = game:capability("time_keys")
    clock:advance_days(10) -- 活时钟 → day11
    local entry = s:set("k", 5, "seg")
    H.truthy(deep_eq(entry.started_at, { year = 1, month = 1, day = 11, time_slot = 4 }),
        "started_at=advance 后快照 day11")
    H.truthy(deep_eq(entry.deadline_at, { year = 1, month = 1, day = 16, time_slot = 4 }),
        "deadline=快照+5 整日 day16（时辰不变）")
    H.truthy(deep_eq(clock:snapshot(), { year = 1, month = 1, day = 11, time_slot = 4 }),
        "活时钟不被 set 触碰")
end)

------------------------------------------------------------------
-- ③ check_expired：严格 > / 稳定排序 / 空白 target 清扫
------------------------------------------------------------------

H.test("③a 严格 >：current==deadline 不触发；+1 时辰后触发且空白 target 就地删", function()
    local events, listener = make_collector()
    local game = new_game("tk-strict", { listener })
    local clock = game:capability("clock")
    local s = game:capability("time_keys")
    s:set("k", 2) -- target 缺省 → ""（空白）
    -- deadline = day3·chen，绝对时辰 = 2*12+4 = 28
    clock:advance_days(2) -- current 绝对时辰 = 28（== deadline）
    local r = s:check_expired()
    H.eq(#r, 0, "current==deadline：严格 > 不触发")
    H.truthy(s:has("k"), "未过期键保留")
    H.eq(#story_events(events), 0, "未删除零事件")
    clock:advance_time_slots(1) -- current = 29（> deadline）
    r = s:check_expired()
    H.eq(#r, 0, "空白 target 键就地删、不入返回")
    H.falsy(s:has("k"), "空白 target 过期即删")
    local evs = story_events(events)
    H.eq(#evs, 1, "删过 ≥1 键恰发一次 story_state_changed")
    H.truthy(deep_eq(evs[1].cleared, { "k" }), "cleared=[key]")
end)

H.test("③b 稳定排序：先 deadline 总时辰数升序、同 deadline 按 key 字节序", function()
    local game = new_game("tk-order")
    local s = game:capability("time_keys")
    s:set("b", 5, "s1") -- deadline day6（绝对 64）
    s:set("a", 5, "s2") -- deadline day6（平局）
    s:set("z", 3, "s3") -- deadline day4（绝对 40）
    game:capability("clock"):advance_days(6) -- current day7（绝对 76 > 64 > 40）
    local r = s:check_expired()
    H.eq(#r, 3, "三条全部过期返回")
    H.eq(r[1].key, "z", "deadline 更早者先")
    H.eq(r[2].key, "a", "平局按 key 字节序（a < b）")
    H.eq(r[3].key, "b", "平局按 key 字节序（a < b）")
    H.truthy(deep_eq(r[1].deadline_at, { year = 1, month = 1, day = 4, time_slot = 4 }), "z 的 deadline")
    H.truthy(deep_eq(r[2].deadline_at, { year = 1, month = 1, day = 6, time_slot = 4 }), "a 的 deadline")
    H.truthy(deep_eq(r[3].deadline_at, { year = 1, month = 1, day = 6, time_slot = 4 }), "b 的 deadline")
    for _, item in ipairs(r) do
        H.eq(type(item.target_story_id), "string", "报告含 target_story_id")
        local fields = 0
        for _ in pairs(item.deadline_at) do
            fields = fields + 1
        end
        H.eq(fields, 4, "报告 deadline_at 恰四字段（year/month/day/time_slot）")
        H.eq(type(item.deadline_at.year), "number", "deadline_at.year 为数值")
    end
end)

H.test("③c 空白 target（nil→\"\"/空串/纯空白）就地删；恰一次 cleared（字节序）；非空白保留", function()
    local events, listener = make_collector()
    local game = new_game("tk-blank", { listener })
    local s = game:capability("time_keys")
    s:set("c2", 1, "  ") -- 纯空白 → is_blank
    s:set("c1", 1, nil) -- nil → "" → is_blank
    s:set("c3", 1, "") -- 空串 → is_blank
    s:set("n1", 1, " x ") -- 含非空白字符 → 保留
    game:capability("clock"):advance_days(2) -- current day3（绝对 28 > deadline day2 绝对 16）
    local r = s:check_expired()
    H.eq(#r, 1, "仅非空白 target 入返回")
    H.eq(r[1].key, "n1", "保留键")
    H.eq(r[1].target_story_id, " x ", "target 逐字节保留")
    H.falsy(s:has("c1"), "c1 已删")
    H.falsy(s:has("c2"), "c2 已删")
    H.falsy(s:has("c3"), "c3 已删")
    H.truthy(s:has("n1"), "n1 保留待确认")
    local evs = story_events(events)
    H.eq(#evs, 1, "恰发一次 story_state_changed（三条合并为一次发布）")
    H.truthy(deep_eq(evs[1].cleared, { "c1", "c2", "c3" }), "cleared 按 key 字节序")
end)

H.test("③d 有目标条目可重复返回：再次 check_expired 仍返回且零新事件", function()
    local events, listener = make_collector()
    local game = new_game("tk-repeat", { listener })
    local s = game:capability("time_keys")
    s:set("k", 1, "seg")
    game:capability("clock"):advance_days(2)
    local r1 = s:check_expired()
    H.eq(#r1, 1, "首次返回")
    H.truthy(s:has("k"), "有目标键不删、留待确认")
    local r2 = s:check_expired()
    H.eq(#r2, 1, "可重复返回（未确认不消失）")
    H.truthy(deep_eq(r1[1].deadline_at, r2[1].deadline_at), "两次报告 deadline 一致")
    H.eq(#story_events(events), 0, "无删除即零 story_state_changed")
end)

------------------------------------------------------------------
-- ④ acknowledge：三元组确认
------------------------------------------------------------------

H.test("④a 三元组全等 → true：删除键并发布 {time_key,set=false}", function()
    local events, listener = make_collector()
    local game = new_game("tk-ack-ok", { listener })
    local s = game:capability("time_keys")
    s:set("k", 2, "seg")
    game:capability("clock"):advance_days(3)
    local report = s:check_expired()[1]
    H.truthy(report ~= nil, "先取得过期报告")
    H.truthy(s:acknowledge(report), "三元组全等 → true")
    H.falsy(s:has("k"), "确认后键已删")
    local evs = story_events(events)
    H.eq(#evs, 1, "恰发一次 story_state_changed")
    H.eq(evs[1].time_key, "k", "载荷 time_key=key")
    H.falsy(evs[1].set, "载荷 set=false")
end)

H.test("④b 三元组任一不符 → false 零改动零事件（键不存在/target 不符/deadline 字段不符/非表）", function()
    local events, listener = make_collector()
    local game = new_game("tk-ack-bad", { listener })
    local s = game:capability("time_keys")
    s:set("k", 2, "seg")
    game:capability("clock"):advance_days(3)
    local report = s:check_expired()[1]

    H.falsy(s:acknowledge({ key = "nope", target_story_id = "seg",
        deadline_at = report.deadline_at }), "key 不存在 → false")
    local wrong_target = { key = "k", target_story_id = "SEG",
        deadline_at = report.deadline_at }
    H.falsy(s:acknowledge(wrong_target), "target 逐字节比较（大小写不同 → false）")
    local wrong_slot = { key = "k", target_story_id = "seg",
        deadline_at = { year = 1, month = 1, day = 3, time_slot = 5 } }
    H.falsy(s:acknowledge(wrong_slot), "deadline time_slot 不等 → false")
    local wrong_day = { key = "k", target_story_id = "seg",
        deadline_at = { year = 1, month = 1, day = 2, time_slot = 4 } }
    H.falsy(s:acknowledge(wrong_day), "deadline day 不等 → false")
    local wrong_year = { key = "k", target_story_id = "seg",
        deadline_at = { year = 2, month = 1, day = 3, time_slot = 4 } }
    H.falsy(s:acknowledge(wrong_year), "deadline year 不等 → false")
    H.falsy(s:acknowledge({ key = "k", target_story_id = "seg" }), "deadline 缺失 → false")
    H.falsy(s:acknowledge(nil), "非表 nil → false")
    H.falsy(s:acknowledge("x"), "非表字符串 → false")

    H.truthy(s:has("k"), "全部失败分支键保留")
    H.eq(#story_events(events), 0, "失败分支零事件")
    H.truthy(s:acknowledge(report), "原报告仍可成功确认")
    H.eq(#story_events(events), 1, "成功恰一次事件")
end)

H.test("④c 重设同 key 新期限后旧确认失效：旧报告 false、键保留；新报告确认成功", function()
    local events, listener = make_collector()
    local game = new_game("tk-ack-reset", { listener })
    local s = game:capability("time_keys")
    s:set("k", 2, "seg")
    game:capability("clock"):advance_days(3) -- day4
    local old_report = s:check_expired()[1] -- deadline day3
    H.truthy(old_report ~= nil, "取得旧报告")
    s:set("k", 9, "seg") -- 同 key 整体替换：新 deadline = day4+9 = day13
    H.falsy(s:acknowledge(old_report), "旧确认失效（deadline 不再全等）→ false")
    H.truthy(s:has("k"), "键保留（新期限）")
    H.eq(#story_events(events), 0, "失效确认零事件")
    local view = s:entries_view()
    H.truthy(deep_eq(view[1].deadline_at, { year = 1, month = 1, day = 13, time_slot = 4 }),
        "新期限已生效")
    game:capability("clock"):advance_days(10) -- day14 > day13
    local new_report = s:check_expired()[1]
    H.truthy(new_report ~= nil and new_report.deadline_at.day == 13, "按新期限过期")
    H.truthy(s:acknowledge(new_report), "新报告确认成功")
    H.falsy(s:has("k"), "确认后删除")
end)

------------------------------------------------------------------
-- ⑤ entries_view
------------------------------------------------------------------

H.test("⑤ entries_view：key 字节序数组、恰五字段、深拷贝隔离", function()
    local game = new_game("tk-view")
    local s = game:capability("time_keys")
    s:set("b", 1, "tb")
    s:set("a", 2, "ta")
    s:set("c", 3, "tc")
    local view = s:entries_view()
    H.eq(#view, 3, "三条")
    H.eq(view[1].key, "a", "字节序 a")
    H.eq(view[2].key, "b", "字节序 b")
    H.eq(view[3].key, "c", "字节序 c")
    local fields = 0
    for _ in pairs(view[1]) do
        fields = fields + 1
    end
    H.eq(fields, 5, "entry 恰五字段（key/started_at/limit_days/deadline_at/target_story_id）")
    H.truthy(deep_eq(view[1], {
        key = "a", started_at = { year = 1, month = 1, day = 1, time_slot = 4 },
        limit_days = 2, deadline_at = { year = 1, month = 1, day = 3, time_slot = 4 },
        target_story_id = "ta",
    }), "条目内容逐字段一致")
    view[1].started_at.year = 99
    view[1].deadline_at.day = 99
    H.eq(s:entries_view()[1].started_at.year, 1, "视图深拷贝：外改不影响内部 started_at")
    H.eq(s:entries_view()[1].deadline_at.day, 3, "视图深拷贝：外改不影响内部 deadline_at")
end)

------------------------------------------------------------------
-- ⑥ 存档：validate / nil 兼容 / 存读往返 / restore 拒绝
------------------------------------------------------------------

H.test("⑥a validate 坏档逐条：下标字段路径消息 + 合法 nil + 不重算 deadline + 零副作用", function()
    local events, listener = make_collector()
    local game = new_game("tk-validate", { listener })
    local s = game:capability("time_keys")

    -- 合法：nil（空映射兼容）/ 空数组 / 完整条目
    H.falsy(s:validate(nil) ~= nil, "validate(nil) 合法（nil→空映射兼容）")
    H.falsy(s:validate({}) ~= nil, "validate({}) 合法（空数组）")
    H.falsy(s:validate({ valid_item("k") }) ~= nil, "完整条目合法")
    H.falsy(s:validate({ valid_item("k", { target_story_id = "" }) }) ~= nil, "空串 target 合法")
    -- 不重算 deadline：deadline 字段为存档权威（哪怕与 started_at+limit 不一致）
    local trusted = valid_item("k", {
        started_at = { year = 1, month = 1, day = 1, time_slot = 4 },
        limit_days = 5,
        deadline_at = { year = 1, month = 1, day = 1, time_slot = 4 }, -- 未推进也放行
    })
    H.falsy(s:validate({ trusted }) ~= nil, "不重算 deadline（存档字段信任）")

    -- 坏档逐条（消息逐字对齐 entries_from_record，time_keys.lua:246-287）
    local e
    e = s:validate("x")
    H.eq(e, "story.time_keys 必须是数组，实际 string。", "非数组字符串")
    e = s:validate({ key = "k" }) -- 映射形（非 1..n 数组）
    H.eq(e, "story.time_keys 必须是数组，实际 table。", "映射形非数组")
    e = s:validate({ [1] = "x" })
    H.eq(e, "story.time_keys[1] 必须是表，实际 \"x\"。", "条目非表（含下标）")
    e = s:validate({ valid_item("k", { key = "" }) })
    H.eq(e, "story.time_keys[1].key 必须是非空字符串，实际 \"\"。", "空 key")
    local no_key = valid_item("k")
    no_key.key = nil -- 注意：{key=nil} 是空表覆盖（无效），须直接置 nil
    e = s:validate({ no_key })
    H.eq(e, "story.time_keys[1].key 必须是非空字符串，实际 nil。", "缺 key")
    e = s:validate({ valid_item("k", { limit_days = 0 }) })
    H.eq(e, "story.time_keys[1].limit_days 必须是 ≥1 的整数，实际 0。", "limit_days=0")
    e = s:validate({ valid_item("k", { limit_days = 1.5 }) })
    H.eq(e, "story.time_keys[1].limit_days 必须是 ≥1 的整数，实际 1.5。", "limit_days 非整数")
    local no_start = valid_item("k")
    no_start.started_at = nil
    e = s:validate({ no_start })
    H.eq(e, "story.time_keys[1].started_at 必须是表，实际 nil。", "started_at 非表")
    e = s:validate({ valid_item("k", { started_at = { year = 0, month = 1, day = 1, time_slot = 4 } }) })
    H.eq(e, "story.time_keys[1].started_at.year 必须是 ≥1 的整数，实际 0。", "year 范围（含下标路径）")
    e = s:validate({ valid_item("k", { started_at = { year = 1, month = 13, day = 1, time_slot = 4 } }) })
    H.eq(e, "story.time_keys[1].started_at.month 必须是 1..12 的整数，实际 13。", "month 范围")
    e = s:validate({ valid_item("k", { deadline_at = { year = 1, month = 1, day = 31, time_slot = 4 } }) })
    H.eq(e, "story.time_keys[1].deadline_at.day 必须是 1..30 的整数，实际 31。", "day 范围")
    e = s:validate({ valid_item("k", { deadline_at = { year = 1, month = 1, day = 2, time_slot = 12 } }) })
    H.eq(e, "story.time_keys[1].deadline_at.time_slot 必须是 0..11 的整数，实际 12。", "time_slot 范围")
    local no_target = valid_item("k")
    no_target.target_story_id = nil
    e = s:validate({ no_target })
    H.eq(e, "story.time_keys[1].target_story_id 必须是字符串（可空串），实际 nil。", "target 非字符串")
    e = s:validate({ valid_item("k", { target_story_id = 7 }) })
    H.eq(e, "story.time_keys[1].target_story_id 必须是字符串（可空串），实际 7。", "target 数字")
    e = s:validate({ valid_item("k"), valid_item("k") })
    H.eq(e, "story.time_keys[2].key 重复：\"k\"。", "key 重复（含下标）")
    e = s:validate({ valid_item("a"), valid_item("b", { limit_days = 0 }) })
    H.contains({ e }, "story.time_keys[2].limit_days", "消息定位到违规条目下标")

    -- 零副作用：validate 不改入参、零事件
    local data = { valid_item("k") }
    local snapshot = util.deepcopy(data)
    s:validate(data)
    H.truthy(deep_eq(data, snapshot), "validate 不改入参")
    H.eq(#events, 0, "validate 零事件")
end)

H.test("⑥b nil 兼容：load nil→空映射、覆盖旧条目；全程零事件零 advance", function()
    local events, listener = make_collector()
    local game = new_game("tk-nil-compat", { listener })
    local clock = game:capability("clock")
    local s = game:capability("time_keys")
    s:set("k1", 1, "s")
    s:set("k2", 1, "s")
    H.eq(#s:entries_view(), 2, "前置两条")
    s:load_data() -- data 缺省 → nil → 空映射（entries_from_record nil 兼容语义由 load_data 承担）
    H.eq(#s:entries_view(), 0, "load(nil) → 空映射（旧条目清除）")
    H.eq(clock:snapshot().day, 1, "load 期零 advance（活时钟未动）")
    H.eq(#events, 0, "load 期零事件（含 clock_changed/story_state_changed）")
end)

H.test("⑥c 存读往返：save→restore 字段全一致；load 期零事件；deadline 不重算（restore 后按旧期限过期）", function()
    local events_a, listener_a = make_collector()
    local game = new_game("tk-round", { listener_a })
    local s = game:capability("time_keys")
    local clock = game:capability("clock")
    s:set("expired_one", 5, "seg1") -- day1 起算，deadline day6
    clock:advance_days(10) -- 活时钟 day11（deadline 不随之变化）
    s:set("future_one", 30, "seg2") -- day11 起算，deadline day41
    H.eq(#events_a, 1, "save 前：仅 advance 的 clock_changed 一次，无 story_state_changed")

    local record = game:save()
    H.eq(record.format, "multi-game", "record 形状")
    local tk = record.sections["time_keys"]
    H.eq(tk.version, 1, "节 version=1")
    H.eq(#tk.data, 2, "导出两条")
    H.eq(tk.data[1].key, "expired_one", "导出按 key 字节序")
    H.eq(tk.data[2].key, "future_one", "导出按 key 字节序")
    H.truthy(deep_eq(tk.data[1].deadline_at, { year = 1, month = 1, day = 6, time_slot = 4 }),
        "expired_one deadline=day6（保存期快照，非 day11+5）")
    H.truthy(deep_eq(tk.data[2].deadline_at, { year = 1, month = 2, day = 11, time_slot = 4 }),
        "future_one deadline=day11+30 → 跨月 year1·month2·day11（时辰不变）")
    H.truthy(deep_eq(record.sections["clock"].data,
        { year = 1, month = 1, day = 11, time_slot = 4 }), "clock 节为活时钟快照")

    local events_b, listener_b = make_collector()
    local game2 = multi.restore(record, {
        capabilities = { stub_clock_def(), time_keys_cap.def{} },
        listeners = { listener_b },
    })
    H.eq(#events_b, 0, "restore 全程零事件（validate/load_data 零发布，§7.6）")
    local s2 = game2:capability("time_keys")
    H.truthy(s2:has("expired_one"), "restore 后键 1 在")
    H.truthy(s2:has("future_one"), "restore 后键 2 在")
    H.truthy(deep_eq(s2:entries_view(), tk.data), "entries_view 与导出数组全一致（不重算 deadline）")
    H.truthy(deep_eq(game2:capability("clock"):snapshot(),
        { year = 1, month = 1, day = 11, time_slot = 4 }), "活时钟恢复 day11")
    -- deadline 不重算证据：若 load 期按恢复后活时钟+limit 重算（day11+5=day16），
    -- current day11 不会过期；按存档 deadline day6 则已过期。
    local r = s2:check_expired()
    H.eq(#r, 1, "expired_one 按存档 deadline（day6）过期返回")
    H.eq(r[1].key, "expired_one", "过期者=expired_one")
    H.truthy(deep_eq(r[1].deadline_at, { year = 1, month = 1, day = 6, time_slot = 4 }),
        "报告携带存档原 deadline")
    H.truthy(s2:has("future_one"), "future_one 未过期保留")
    H.eq(#events_b, 0, "清扫无空白键、零事件")
    H.truthy(s2:acknowledge(r[1]), "restore 后三元组确认可用")
end)

H.test("⑥d restore 坏档拒绝：能力校验消息包装为 save_invalid；版本/缺节/垃圾节同样拒绝", function()
    local record = new_game("tk-bad-save"):save()
    local caps = { stub_clock_def(), time_keys_cap.def{} }

    local dup = util.deepcopy(record)
    dup.sections["time_keys"].data = { valid_item("k"), valid_item("k") }
    local e1 = H.expect_error_code("save_invalid",
        function() multi.restore(dup, { capabilities = caps }) end)
    H.contains({ tostring(e1.message) }, "未通过能力校验", "save_sections 包装前缀")
    H.contains({ tostring(e1.message) }, "story.time_keys[2].key 重复", "条目消息保留")

    local zero = util.deepcopy(record)
    zero.sections["time_keys"].data = { valid_item("k", { limit_days = 0 }) }
    local e2 = H.expect_error_code("save_invalid",
        function() multi.restore(zero, { capabilities = caps }) end)
    H.contains({ tostring(e2.message) }, "[1].limit_days 必须是 ≥1 的整数", "范围消息保留")

    local ver = util.deepcopy(record)
    ver.sections["time_keys"].version = 2
    H.expect_error_code("save_invalid", function() multi.restore(ver, { capabilities = caps }) end)

    local missing = util.deepcopy(record)
    missing.sections["time_keys"] = nil
    local e3 = H.expect_error_code("save_invalid",
        function() multi.restore(missing, { capabilities = caps }) end)
    H.contains({ tostring(e3.message) }, "缺失", "已注册能力节缺失拒绝")

    local junk_clock = util.deepcopy(record)
    junk_clock.sections["clock"].data = "junk"
    local e4 = H.expect_error_code("save_invalid",
        function() multi.restore(junk_clock, { capabilities = caps }) end)
    H.contains({ tostring(e4.message) }, "sections[\"clock\"].data 必须是表",
        "clock 节 data 非表由 save_sections 前置拒绝（save_sections.lua:215-218）")
end)

------------------------------------------------------------------
-- ⑦ 依赖与隔离
------------------------------------------------------------------

H.test("⑦a requires={\"clock\"} 缺依赖：注册即 unknown_capability", function()
    local err = H.expect_error_code("unknown_capability", function()
        multi.new_game{ game_id = "tk-noclock", capabilities = { time_keys_cap.def{} } }
    end)
    H.contains({ tostring(err.message) }, "clock", "错误指向缺失依赖 clock")
    -- 反向：clock 先注册则装配成功
    local ok_game = new_game("tk-withclock")
    H.truthy(ok_game:capability("time_keys") ~= nil, "clock 先注册时装配成功")
end)

H.test("⑦b 双会话隔离：条目、事件互不串；跨 game_id 档案拒绝", function()
    local events_a, listener_a = make_collector()
    local events_b, listener_b = make_collector()
    local ga = new_game("iso-a-tk", { listener_a })
    local gb = new_game("iso-b-tk", { listener_b })
    ga:capability("time_keys"):set("k", 1, "seg")
    H.truthy(ga:capability("time_keys"):has("k"), "A 有键")
    H.falsy(gb:capability("time_keys"):has("k"), "B 无键（节互不串）")
    H.eq(#events_b, 0, "B 零事件")
    H.eq(#gb:capability("time_keys"):entries_view(), 0, "B 视图为空")
    local e = H.expect_error_code("save_invalid", function()
        multi.restore(ga:save(), {
            game_id = "iso-b-tk",
            capabilities = { stub_clock_def(), time_keys_cap.def{} },
        })
    end)
    H.contains({ tostring(e.message) }, "game_id", "跨会话档案按 game_id 隔离拒绝")
end)

------------------------------------------------------------------

-- 本模块增量统计：只取相对入口基线的差值，公共入口下前序模块的通过/失败不进入本汇总。
local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== time_keys 能力测试结果（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failures then
    io.write("失败明细:\n")
    for i = base_failures + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end

-- 失败处置按宿主契约分流（同 test_time_keys_save.lua）：独立宿主于文件末尾 error 上报
-- （不吞）；公共入口 run_tests.lua 已逐用例统计本模块失败，此处不再 error。
if mod_failed > 0 and STANDALONE then
    error("time_keys capability tests failed")
end
