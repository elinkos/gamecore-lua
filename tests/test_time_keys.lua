-- tests/test_time_keys.lua -- 限时剧情 time_keys 模块（合同 lua-rpg/.zcode/timekeys-contract.md §7A）。
-- 独立测试：手工构造 {clock=..., story={time_keys={},...}} 状态，不依赖 tests.world；
-- 覆盖 §0.2/0.5/0.6 全部边界与 §1.2 存档转换校验。C# 基准：StoryServiceTests.cs:448-593。

local H = require("tests.helpers")
local clock_mod = require("kernel.clock")
local state_mod = require("kernel.state")
local tk = require("kernel.time_keys")

------------------------------------------------------------------
-- 手工构造与事件采集
------------------------------------------------------------------

local function new_state()
    return {
        clock = clock_mod.new(), -- 江湖一年一月一日·辰时
        story = { time_keys = {} },
        listeners = {},
    }
end

local function collect_events(state)
    local events = {}
    state_mod.on_event(state, function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end)
    return events
end

local function count_keys(map)
    local n = 0
    for _ in pairs(map) do
        n = n + 1
    end
    return n
end

local function clock_rec(y, m, d, s)
    return { year = y, month = m, day = d, time_slot = s }
end

------------------------------------------------------------------
-- set（§0.2：快照整日推进保留时辰、同 key 整体替换、自身不发事件）
------------------------------------------------------------------

H.test("set：started 取时钟快照，deadline 整日推进保留时辰（day1 辰时+3日→day4 辰时）", function()
    local state = new_state()
    local events = collect_events(state)
    local entry = tk.set(state, "rescue", 3, "rescue_timeout")
    H.eq("rescue", entry.key)
    H.eq(3, entry.limit_days)
    H.eq("rescue_timeout", entry.target_story_id)
    H.eq(1, entry.started_at.year)
    H.eq(1, entry.started_at.month)
    H.eq(1, entry.started_at.day)
    H.eq(4, entry.started_at.time_slot, "起始于辰时（对齐 StoryServiceTests.cs:482-485）")
    H.eq(4, entry.deadline_at.day, "day1+3 → day4（对齐 StoryServiceTests.cs:486）")
    H.eq(4, entry.deadline_at.time_slot, "时辰保留（辰时）")
    H.eq(1, state.clock.day, "活时钟未被改动")
    H.eq(4, state.clock.time_slot, "活时钟时辰未变")
    H.eq(0, #events, "set 自身不发事件（事件由命令层发）")
    H.truthy(state.story.time_keys.rescue == entry, "写入 state.story.time_keys 并返回条目")
end)

H.test("set：空 key 与 limit_days ≤0/非整数 → invalid_argument，不写入", function()
    local state = new_state()
    H.expect_error_code("invalid_argument", tk.set, state, "", 1)
    H.expect_error_code("invalid_argument", tk.set, state, nil, 1)
    H.expect_error_code("invalid_argument", tk.set, state, "k", 0)
    H.expect_error_code("invalid_argument", tk.set, state, "k", -2)
    H.expect_error_code("invalid_argument", tk.set, state, "k", 1.5)
    H.expect_error_code("invalid_argument", tk.set, state, "k", "3")
    H.expect_error_code("invalid_argument", tk.set, state, "k", true)
    H.eq(0, count_keys(state.story.time_keys), "校验失败不写入")
    H.expect_error_code("invalid_argument", tk.set,
        { clock = clock_mod.new(), story = {} }, "k", 1, "缺 time_keys 字段的状态")
end)

H.test("set：同 key 整体替换；target 非字符串按空串处理", function()
    local state = new_state()
    tk.set(state, "rescue", 1, "seg_old")
    clock_mod.advance_days(state.clock, 1) -- 推进活时钟，使重设的快照不同
    local second = tk.set(state, "rescue", 3, "seg_new")
    H.eq(1, count_keys(state.story.time_keys), "同 key 只保留一个条目")
    H.eq(3, state.story.time_keys.rescue.limit_days)
    H.eq("seg_new", state.story.time_keys.rescue.target_story_id)
    H.eq(2, state.story.time_keys.rescue.started_at.day, "started_at 取当前时钟快照")
    H.eq(5, state.story.time_keys.rescue.deadline_at.day, "day2+3 → day5")
    H.eq(4, state.story.time_keys.rescue.deadline_at.time_slot, "时辰保留")
    H.eq("", tk.set(state, "no_target", 1).target_story_id, "target 缺省为空串")
    H.eq("", tk.set(state, "num_target", 1, 42).target_story_id, "target 非字符串按空串处理")
end)

H.test("remove/has：布尔返回、不发事件、key 非空校验", function()
    local state = new_state()
    local events = collect_events(state)
    H.falsy(tk.has(state, "ghost"), "不存在返回 false")
    H.falsy(tk.remove(state, "ghost"), "不存在删除返回 false")
    tk.set(state, "k", 1)
    H.truthy(tk.has(state, "k"))
    H.truthy(tk.remove(state, "k"), "存在且删除返回 true")
    H.falsy(tk.has(state, "k"), "删除后不存在")
    H.eq(0, #events, "remove/has 不发事件")
    H.expect_error_code("invalid_argument", tk.has, state, "")
    H.expect_error_code("invalid_argument", tk.has, state, nil)
    H.expect_error_code("invalid_argument", tk.remove, state, "")
    H.expect_error_code("invalid_argument", tk.remove, state, nil)
end)

------------------------------------------------------------------
-- check_expired（§0.5：严格 >、排序两要素、无目标删除恰发一次事件、有目标幂等）
------------------------------------------------------------------

H.test("check_expired：deadline 相等不过期、超过 1 时辰才过期（严格 >，StoryServiceTests.cs:488-496）", function()
    local state = new_state()
    local events = collect_events(state)
    tk.set(state, "cooldown", 1) -- deadline = day2 辰时（绝对时辰 16）
    clock_mod.advance_time_slots(state.clock, 7) -- day1 亥时（11 < 16）
    H.eq(0, #tk.check_expired(state))
    clock_mod.advance_time_slots(state.clock, 5) -- day2 辰时（16 == deadline）
    H.eq(0, #tk.check_expired(state), "相等不过期")
    H.truthy(tk.has(state, "cooldown"), "未过期不删除")
    H.eq(0, #events, "未删除不发事件")
    clock_mod.advance_time_slots(state.clock, 1) -- day2 巳时（17 > 16）
    H.eq(0, #tk.check_expired(state), "无目标键过期即删除、不进返回数组（StoryServiceTests.cs:538）")
    H.falsy(tk.has(state, "cooldown"), "无目标键已删除")
    H.eq(1, #events, "删除发事件")
end)

H.test("check_expired：无目标键就地删除，恰发一次事件，cleared 按 key 字节序", function()
    local state = new_state()
    local events = collect_events(state)
    tk.set(state, "b_key", 1) -- deadline day2 辰
    tk.set(state, "a_key", 2) -- deadline day3 辰
    clock_mod.advance_days(state.clock, 3) -- day4 辰：两者均严格过期
    local expired = tk.check_expired(state)
    H.eq(0, #expired, "无目标键不进返回数组")
    H.falsy(tk.has(state, "a_key"))
    H.falsy(tk.has(state, "b_key"))
    H.eq(1, #events, "删过 ≥1 键恰发一次事件")
    H.eq("story_state_changed", events[1].event)
    H.eq(2, #events[1].payload.cleared)
    H.eq("a_key", events[1].payload.cleared[1], "cleared 按 key 字节序")
    H.eq("b_key", events[1].payload.cleared[2])
    tk.check_expired(state)
    H.eq(1, #events, "无删除不发事件")
end)

H.test("check_expired：有目标键只返回不删除（幂等）且不发事件；无目标键删除", function()
    local state = new_state()
    local events = collect_events(state)
    tk.set(state, "beta", 1, "seg_beta")
    tk.set(state, "alpha", 1, "seg_alpha")
    tk.set(state, "cold", 1) -- 无目标
    clock_mod.advance_days(state.clock, 1)
    clock_mod.advance_time_slots(state.clock, 1) -- day2 巳 > deadline day2 辰
    local expired = tk.check_expired(state)
    H.eq(2, #expired, "只返回有目标键")
    H.eq("alpha", expired[1].key, "同 deadline 按 key 字节序")
    H.eq("beta", expired[2].key)
    H.eq("seg_alpha", expired[1].target_story_id)
    H.eq(2, expired[1].deadline_at.day, "deadline 快照随条目返回")
    H.eq(4, expired[1].deadline_at.time_slot)
    H.truthy(tk.has(state, "alpha"), "有目标键保留")
    H.truthy(tk.has(state, "beta"))
    H.falsy(tk.has(state, "cold"), "无目标键删除")
    H.eq(1, #events)
    H.eq(1, #events[1].payload.cleared)
    H.eq("cold", events[1].payload.cleared[1])
    local again = tk.check_expired(state)
    H.eq(2, #again, "有目标键可重复返回（幂等）")
    H.eq("alpha", again[1].key)
    H.eq("beta", again[2].key)
    H.eq(1, #events, "幂等返回不发事件")
end)

H.test("check_expired：排序先 deadline 总时辰数，同 deadline 按 key 字节序（Ordinal）", function()
    local state = new_state()
    local events = collect_events(state)
    tk.set(state, "a_late", 3, "seg_a") -- deadline day4 辰
    tk.set(state, "z_early", 1, "seg_z") -- deadline day2 辰
    tk.set(state, "Beta", 1, "seg_b") -- deadline day2 辰
    tk.set(state, "alpha", 1, "seg_a2") -- deadline day2 辰
    clock_mod.advance_days(state.clock, 3)
    clock_mod.advance_time_slots(state.clock, 1) -- day4 巳：全部过期
    local expired = tk.check_expired(state)
    H.eq(4, #expired)
    H.eq("Beta", expired[1].key, "同 deadline 按 key 字节序：B(0x42) 最小")
    H.eq("alpha", expired[2].key, "a(0x61)")
    H.eq("z_early", expired[3].key, "z(0x7A)")
    H.eq("a_late", expired[4].key, "deadline 更晚者靠后（即使 key 字节最小）")
    H.eq(0, #events, "全部有目标：只返回不发事件")
end)

------------------------------------------------------------------
-- acknowledge（§0.6：三要素全等 → 删除+事件；任一不满足 → false 保留）
------------------------------------------------------------------

H.test("acknowledge：三要素全等 → 删除并恰发一次 {time_key=key,set=false}", function()
    local state = new_state()
    local events = collect_events(state)
    tk.set(state, "rescue", 1, "rescue_timeout")
    clock_mod.advance_days(state.clock, 1)
    clock_mod.advance_time_slots(state.clock, 1) -- day2 巳 > deadline day2 辰
    local expired = tk.check_expired(state)[1]
    H.truthy(expired ~= nil, "有目标键返回过期条目")
    H.eq(0, #events, "清扫未删除不发事件")
    H.truthy(tk.acknowledge(state, expired), "三要素全等 → true")
    H.falsy(tk.has(state, "rescue"), "确认后删除")
    H.eq(1, #events, "恰发一次事件")
    H.eq("story_state_changed", events[1].event)
    H.eq("rescue", events[1].payload.time_key)
    H.falsy(events[1].payload.set, "set=false")
    H.falsy(tk.acknowledge(state, expired), "已删键再确认 → false")
    H.eq(1, #events, "失败确认不发事件")
end)

H.test("acknowledge：target/deadline 任一字段不等或 key 不存在 → false 且状态保留", function()
    local state = new_state()
    local events = collect_events(state)
    tk.set(state, "rescue", 1, "rescue_timeout")
    clock_mod.advance_days(state.clock, 1)
    clock_mod.advance_time_slots(state.clock, 1)
    local expired = tk.check_expired(state)[1]

    local bad_target = { key = "rescue", target_story_id = "other_seg", deadline_at = expired.deadline_at }
    H.falsy(tk.acknowledge(state, bad_target), "target 不等")
    H.truthy(tk.has(state, "rescue"), "键保留")

    local bad_day = { key = "rescue", target_story_id = "rescue_timeout", deadline_at = clock_rec(1, 1, 9, 4) }
    H.falsy(tk.acknowledge(state, bad_day), "deadline 日不等")
    H.truthy(tk.has(state, "rescue"))

    local bad_slot = { key = "rescue", target_story_id = "rescue_timeout", deadline_at = clock_rec(1, 1, 2, 5) }
    H.falsy(tk.acknowledge(state, bad_slot), "deadline 时辰不等")

    local bad_month = { key = "rescue", target_story_id = "rescue_timeout", deadline_at = clock_rec(1, 2, 2, 4) }
    H.falsy(tk.acknowledge(state, bad_month), "deadline 月不等")

    local bad_year = { key = "rescue", target_story_id = "rescue_timeout", deadline_at = clock_rec(2, 1, 2, 4) }
    H.falsy(tk.acknowledge(state, bad_year), "deadline 年不等")

    local missing = { key = "nope", target_story_id = "rescue_timeout", deadline_at = expired.deadline_at }
    H.falsy(tk.acknowledge(state, missing), "key 不存在")

    H.falsy(tk.acknowledge(state, nil), "非条目输入 → false 不抛错")
    H.eq(0, #events, "全部失败：不发事件")
end)

H.test("重设同 key 后旧确认失效（对齐 StoryServiceTests.cs:543-558）", function()
    local state = new_state()
    local events = collect_events(state)
    tk.set(state, "rescue", 1, "timeout_old")
    clock_mod.advance_days(state.clock, 1)
    clock_mod.advance_time_slots(state.clock, 1)
    local expired = tk.check_expired(state)[1]
    local replacement = tk.set(state, "rescue", 3, "timeout_new") -- 同 key 重设新期限
    H.falsy(tk.acknowledge(state, expired), "旧确认失效（target 已变）")
    H.truthy(tk.has(state, "rescue"))
    H.truthy(state.story.time_keys.rescue == replacement, "保留重设条目")
    H.eq(3, state.story.time_keys.rescue.limit_days)
    H.eq("timeout_new", state.story.time_keys.rescue.target_story_id)
    -- 同 target 重设但 deadline 已变 → 同样失效
    clock_mod.advance_days(state.clock, 3) -- day5 辰 == 新 deadline
    clock_mod.advance_time_slots(state.clock, 1) -- day5 巳 > 新 deadline
    local expired_new = tk.check_expired(state)[1]
    H.eq("timeout_new", expired_new.target_story_id)
    local replaced_again = tk.set(state, "rescue", 2, "timeout_new")
    H.falsy(tk.acknowledge(state, expired_new), "deadline 变化后旧确认失效")
    H.truthy(state.story.time_keys.rescue == replaced_again)
    H.eq(0, #events, "失败确认不发事件")
end)

------------------------------------------------------------------
-- 存档转换（§1.2：导出 key 字节序；恢复逐条校验、不重算 deadline）
------------------------------------------------------------------

H.test("entries_to_record：按 key 字节序导出数组（对齐 StoryState.cs:134-137 Ordinal）", function()
    local state = new_state()
    tk.set(state, "Zulu", 1)
    tk.set(state, "alpha", 2, "seg_a")
    tk.set(state, "Beta", 3, "seg_b")
    local list = tk.entries_to_record(state.story.time_keys)
    H.eq(3, #list)
    H.eq("Beta", list[1].key, "字节序 B(0x42) < Z(0x5A) < a(0x61)")
    H.eq("Zulu", list[2].key)
    H.eq("alpha", list[3].key)
    H.eq(3, list[1].limit_days)
    H.eq("seg_b", list[1].target_story_id)
    H.eq(1, list[1].started_at.day, "started_at 四字段快照")
    H.eq(4, list[1].started_at.time_slot)
    H.eq(4, list[1].deadline_at.day, "deadline day4 辰时")
    H.eq(4, list[1].deadline_at.time_slot)
    H.eq("", list[2].target_story_id, "无目标键导出空串")
    H.truthy(next(tk.entries_to_record({})) == nil, "空映射 → 空数组")
    H.expect_error_code("invalid_argument", tk.entries_to_record, nil)
end)

H.test("entries_from_record：合法条目恢复为映射且不重算 deadline（对齐 C# Restore 信任存档）", function()
    local map = tk.entries_from_record({
        {
            key = "k",
            started_at = clock_rec(1, 1, 1, 4),
            limit_days = 5,
            deadline_at = clock_rec(9, 9, 9, 11), -- 与 started+limit 不一致：信任存档字段
            target_story_id = "seg",
        },
        {
            key = "edge",
            started_at = clock_rec(1, 12, 30, 11),
            limit_days = 1,
            deadline_at = clock_rec(2, 1, 1, 0),
            target_story_id = "",
        },
    })
    H.eq(2, count_keys(map))
    local entry = map.k
    H.eq("k", entry.key)
    H.eq(5, entry.limit_days)
    H.eq(9, entry.deadline_at.month, "deadline 信任存档字段，不按 started+limit 重算")
    H.eq(9, entry.deadline_at.day)
    H.eq(11, entry.deadline_at.time_slot)
    H.eq("seg", entry.target_story_id)
    H.eq(4, entry.started_at.time_slot)
    H.eq("", map.edge.target_story_id, "空串 target 合法（纯冷却键）")
    H.eq(11, map.edge.started_at.time_slot, "边界值 12月30日·亥时合法")
end)

H.test("entries_from_record：nil/空数组 → 空映射（可选字段兼容，StoryState.cs:40 ?? []）", function()
    local empty = tk.entries_from_record(nil)
    H.truthy(type(empty) == "table")
    H.eq(0, count_keys(empty))
    H.eq(0, count_keys(tk.entries_from_record({})), "空数组 → 空映射")
end)

H.test("entries_from_record：非数组与坏条目 → save_invalid（消息含下标/字段/实际值）", function()
    H.expect_error_code("save_invalid", tk.entries_from_record, "nope")
    H.expect_error_code("save_invalid", tk.entries_from_record, 42)
    H.expect_error_code("save_invalid", tk.entries_from_record, { key = "x", limit_days = 1 }) -- 哈希表非数组
    H.expect_error_code("save_invalid", tk.entries_from_record, { "junk" })

    local err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "", started_at = clock_rec(1, 1, 1, 4), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "[1]")
    H.contains({ err.message }, "key")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(1, 1, 1, 4), limit_days = 0, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "limit_days")
    H.contains({ err.message }, "实际 0")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(1, 1, 1, 4), limit_days = 1.5, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "limit_days")
    H.contains({ err.message }, "1.5")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(1, 1, 1, 4), limit_days = "3", deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "limit_days")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(1, 13, 1, 4), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "started_at.month")
    H.contains({ err.message }, "13")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(1, 1, 31, 4), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "started_at.day")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(1, 1, 1, 12), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "started_at.time_slot")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(0, 1, 1, 4), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "started_at.year")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = "x", limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "started_at")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(1, 1, 1, 4), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 12), target_story_id = "" },
    })
    H.contains({ err.message }, "deadline_at.time_slot")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "k", started_at = clock_rec(1, 1, 1, 4), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4) },
    })
    H.contains({ err.message }, "target_story_id")
    H.contains({ err.message }, "nil")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "dup", started_at = clock_rec(1, 1, 1, 4), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
        { key = "dup", started_at = clock_rec(1, 1, 1, 4), limit_days = 2, deadline_at = clock_rec(1, 1, 3, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "[2]")
    H.contains({ err.message }, "重复")

    err = H.expect_error_code("save_invalid", tk.entries_from_record, {
        { key = "ok", started_at = clock_rec(1, 1, 1, 4), limit_days = 1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
        { key = "bad", started_at = clock_rec(1, 1, 1, 4), limit_days = -1, deadline_at = clock_rec(1, 1, 2, 4), target_story_id = "" },
    })
    H.contains({ err.message }, "[2]", "坏条目消息带自身下标")
end)

return H
