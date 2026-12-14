-- tests/test_time_keys_save.lua -- 限时剧情 time_keys 存档序列化/恢复与版本策略（合同任务 B）。
-- 覆盖（timekeys-contract.md §0.8/§1.2/§3.3/§7-B；C# 基准行号见括号）：
--   导出  record.story.time_keys 为按 key 字节序数组（C# StoryState.cs:134-137 Ordinal）
--   往返  字段全一致；day1+limit5 → deadline day6、时辰不变（SaveGameTests.cs:883-931）
--   兼容  version=1 缺 time_keys 字段 / 显式 null → 恢复空映射（StoryState.cs:40 `?? []`）
--   拒绝  坏 key / limit_days≤0 / 时钟越界 / 非字符串 target / 重复 key / time_keys 非表
--         → save_invalid（合同 §2：消息含条目下标与字段名；本模块只断言 code 与字段名等
--         已冻结要素，不锁定 kernel.time_keys 的具体文案格式）
--   引用  非空 target_story_id 缺内容段 → save_invalid，消息含 key 与 target
--         （本仓先例 kernel/save_service.lua:114-117,330-334，合同 §2 标注为本仓更严方向）
--   版本  M.VERSION 保持 1；version≠1 整体拒绝（SaveGame.cs:44-54、SaveMigration.cs:66-107
--         迁移链为空；可选字段不触发版本变化，旧档向后兼容，禁止升版本）
--   形状  恢复后 state.story.time_keys 为合同 §1.1 映射（键=key、恰五字段、四字段时钟）
-- 运行方式同 tests/test_save_validation.lua（三种宿主）：公共入口 tests/run_tests.lua 注入
-- READER 后 dofile，逐用例失败由入口 H.results 统计；独立 dofile 自建 READER，本模块
-- 失败>0 时于文件末尾 error 上报（不吞失败）；统计只取相对入口基线的增量差值，
-- 不重置、不篡改共享统计表。

-- 宿主适配：独立运行时（无 run_tests.lua 的 READER）自建内容读取器。
local STANDALONE = READER == nil
if STANDALONE then
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path
    local json = require("tests.lua_json")
    READER = {}
    function READER.read(path)
        local abs = ROOT .. "/" .. path
        local file = io.open(abs, "r")
        if not file then
            error("测试读取内容失败：找不到 " .. abs)
        end
        local text = file:read("*a")
        file:close()
        return text
    end
    function READER.decode(path)
        return json.decode(READER.read(path))
    end
end

local H = require("tests.helpers")
local util = require("kernel.util")
local save_service = require("kernel.save_service")
local content_loader = require("kernel.content_loader")
local rpg = require("kernel.init")
local W = require("tests.world")

H.current_file = "tests/test_time_keys_save.lua"

io.write("== tests/test_time_keys_save.lua（宿主: " .. _VERSION .. "）==\n")
io.write("项目根: " .. tostring(ROOT) .. "\n")

-- 本模块统计基线：公共入口下 H.results 为跨模块共享累计表（helpers 单例），
-- 尾部汇总只取相对该基线的增量差值；不清零、不篡改共享表本身。
local base_passed = H.results.passed
local base_failed = H.results.failed
local base_failures = #H.results.failures

------------------------------------------------------------------
-- 夹具
------------------------------------------------------------------

-- 手工构造最小可导出 state（只含 save_service.export 触及的字段；time_keys 为 §1.1 映射）。
local function make_state(time_keys_map)
    return {
        clock = { year = 1, month = 1, day = 1, time_slot = 4 }, -- 辰时，对齐 C# ClockState 默认
        mud = { current_room_id = nil, interactions = {}, cooldowns = {} },
        story = { variables = {}, completed = {}, last_story_id = nil, time_keys = time_keys_map },
        journal = {},
        runtime = nil,
    }
end

-- 手工最小已加载 content：save_service.restore 的 time_keys 校验只读 story_segments
-- （本文件存档无 interactions/completed，mud_rooms 不会被访问）。
local function make_content(segment_ids)
    local content = { story_segments = {}, mud_rooms = {} }
    for _, id in ipairs(segment_ids or {}) do
        content.story_segments[id] = { id = id, steps = {} }
    end
    return content
end

-- §1.2 存档条目构造（四字段时钟快照；target 缺省 = 空串纯冷却键）。
local function tke(key, started_at, limit_days, deadline_at, target)
    return {
        key = key,
        started_at = started_at,
        limit_days = limit_days,
        deadline_at = deadline_at,
        target_story_id = target or "",
    }
end

-- 坏档构造：干净导出后篡改 story.time_keys（对齐 test_save_validation.lua 的篡改模式）。
local function record_with_time_keys(entries)
    local record = save_service.export(make_state({}))
    record.story.time_keys = entries
    return record
end

-- 深比较（结构与值全等，键集合必须一致；本文件内部使用）。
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

local function clock_at(year, month, day, time_slot)
    return { year = year, month = month, day = day, time_slot = time_slot }
end

------------------------------------------------------------------
-- 导出
------------------------------------------------------------------

H.test("导出：record.story.time_keys 为按 key 字节序排序的数组（对齐 C# Ordinal，StoryState.cs:134-137）", function()
    local state = make_state({
        ["b_key"]    = tke("b_key", clock_at(1, 1, 1, 4), 5, clock_at(1, 1, 6, 4)),
        ["a_key"]    = tke("a_key", clock_at(1, 1, 2, 0), 1, clock_at(1, 1, 3, 0)),
        ["B_key"]    = tke("B_key", clock_at(1, 1, 1, 11), 2, clock_at(1, 1, 3, 11)),
        ["阿芦急报"] = tke("阿芦急报", clock_at(2, 3, 4, 7), 9, clock_at(2, 3, 13, 7)),
    })
    local list = save_service.export(state).story.time_keys
    H.truthy(type(list) == "table", "time_keys 必须是表")
    H.eq(4, #list, "导出为数组（对齐 C# IReadOnlyList，StoryStateRecord.cs:9）")
    -- 字节序（Ordinal）：大写 0x42 < 小写 0x61 < 中文 UTF-8 首字节（≥0xE4）。
    -- 大小写混排可区分「按字节序」与「大小写不敏感序」两种实现，前者才与 C# Ordinal 等价。
    H.eq("B_key", list[1].key, "大写 B_key 在小写 a_key 之前（Ordinal 而非 IgnoreCase）")
    H.eq("a_key", list[2].key)
    H.eq("b_key", list[3].key)
    H.eq("阿芦急报", list[4].key, "多字节 key 按字节序排在 ASCII 之后")
    for i, entry in ipairs(list) do
        for _, field in ipairs({ "key", "started_at", "limit_days", "deadline_at", "target_story_id" }) do
            H.truthy(entry[field] ~= nil, string.format("list[%d].%s 必须存在（§1.2 五字段）", i, field))
        end
    end
end)

------------------------------------------------------------------
-- 往返
------------------------------------------------------------------

H.test("往返：export→M.restore_state 字段全一致；day1+limit5→deadline day6 且时辰不变（C# SaveGameTests.cs:883-931）", function()
    local state = make_state({
        ["襄阳急报"] = tke("襄阳急报", clock_at(1, 1, 1, 4), 5, clock_at(1, 1, 6, 4), "zyty_guihe_ask_aflu"),
        ["跨月冷却"] = tke("跨月冷却", clock_at(2, 3, 30, 11), 3, clock_at(2, 4, 3, 11), ""),
    })
    local record = save_service.export(state)
    record.game_id = "guihe" -- 对齐 engine:save 的 game_id 填充（kernel/init.lua:302）
    -- 经 kernel.init 的 M.restore_state 低层 API（真实示例内容，target 为真实存在的段 id）。
    local content = content_loader.load(W.load_content())
    local restored = rpg.restore_state(record, content, "guihe")
    local map = restored.story.time_keys
    H.truthy(type(map) == "table", "恢复后 time_keys 是映射")

    local e = map["襄阳急报"]
    H.truthy(e ~= nil, "以 key 为映射键（§1.1，对齐 C# Dictionary）")
    H.eq("襄阳急报", e.key, "key 保留")
    H.eq(1, e.started_at.year)
    H.eq(1, e.started_at.month)
    H.eq(1, e.started_at.day)
    H.eq(4, e.started_at.time_slot, "started 时辰保留")
    H.eq(5, e.limit_days, "limit_days 保留")
    H.eq(1, e.deadline_at.year)
    H.eq(1, e.deadline_at.month)
    H.eq(6, e.deadline_at.day, "day1+5 → deadline day6（对齐 C# 基准 DeadlineAt.Day==6）")
    H.eq(4, e.deadline_at.time_slot, "deadline 时辰不变（整日推进保留时辰）")
    H.eq("zyty_guihe_ask_aflu", e.target_story_id, "非空 target 保留")

    local c = map["跨月冷却"]
    H.truthy(c ~= nil, "空 target 条目（纯冷却键）恢复")
    H.eq(2, c.deadline_at.year)
    H.eq(4, c.deadline_at.month, "跨月进位快照原样保留（恢复不重算）")
    H.eq(3, c.deadline_at.day)
    H.eq(11, c.deadline_at.time_slot)
    H.eq("", c.target_story_id, "空串 target 保留")

    -- 再导出与首导出深度一致（往返稳定）。
    local again = save_service.export(restored)
    H.truthy(deep_eq(record.story.time_keys, again.story.time_keys),
        "再导出的 time_keys 数组与首导出深度一致")
end)

------------------------------------------------------------------
-- 可选字段兼容（版本策略）
------------------------------------------------------------------

H.test("兼容：version=1 缺 time_keys 字段与显式 null 均恢复为空映射（C# StoryState.cs:40 ?? []）", function()
    -- 旧档形态：story 无 time_keys 键（JSON 缺键与显式 null 解码后同为 nil，两者等价覆盖）。
    local record = save_service.export(make_state({}))
    record.story.time_keys = nil
    local restored = save_service.restore(record, make_content())
    H.truthy(type(restored.story.time_keys) == "table", "恢复为空表（非 nil，合同 §3.3）")
    H.truthy(next(restored.story.time_keys) == nil, "空映射")
    local again = save_service.export(restored)
    H.truthy(type(again.story.time_keys) == "table" and #again.story.time_keys == 0,
        "再导出为空数组（往返稳定，不回写 nil）")

    -- 真实引擎新会话（未设任何键）导出同样为空数组，恢复后仍为空映射。
    local engine = W.new_engine()
    local fresh = engine:save()
    H.truthy(type(fresh.story.time_keys) == "table" and #fresh.story.time_keys == 0,
        "新会话导出 time_keys 为空数组")
    local content = content_loader.load(W.load_content())
    local fresh_restored = save_service.restore(fresh, content, "guihe")
    H.truthy(type(fresh_restored.story.time_keys) == "table" and next(fresh_restored.story.time_keys) == nil,
        "新会话存档恢复空映射")
end)

H.test("版本策略：M.VERSION 保持 1；version≠1 整体拒绝、无迁移（合同 §3.3，依据 SaveGame.cs:44-54/SaveMigration.cs:66-107）", function()
    H.eq(1, save_service.VERSION, "M.VERSION 保持 1（可选字段不触发版本变化，禁止升版本拒绝旧档）")
    local valid_entries = { tke("k", clock_at(1, 1, 1, 4), 5, clock_at(1, 1, 6, 4)) }

    local v2 = record_with_time_keys(valid_entries)
    v2.version = 2
    local err = H.expect_error_code("save_invalid", save_service.restore, v2, make_content())
    H.contains({ err.message }, "版本", "整体拒绝消息指明版本（现有行为不变，无迁移链）")

    local vnil = record_with_time_keys(valid_entries)
    vnil.version = nil
    H.expect_error_code("save_invalid", save_service.restore, vnil, make_content(),
        "version 缺失同样整体拒绝")
end)

------------------------------------------------------------------
-- 恢复校验拒绝（合同 §2，违规一律 save_invalid）
------------------------------------------------------------------

H.test("拒绝：坏 key（空串/缺失/非字符串）→ save_invalid，消息含字段名", function()
    local s = clock_at(1, 1, 1, 4)
    local d = clock_at(1, 1, 6, 4)
    local cases = {
        { name = "空串 key",     entry = tke("", s, 5, d) },
        { name = "key 缺失",     entry = { started_at = s, limit_days = 5, deadline_at = d, target_story_id = "" } },
        { name = "key 非字符串", entry = tke(42, s, 5, d) },
    }
    for _, case in ipairs(cases) do
        local err = H.expect_error_code("save_invalid", save_service.restore,
            record_with_time_keys({ case.entry }), make_content())
        H.truthy(type(err.message) == "string" and err.message ~= "", case.name .. "：消息非空")
        -- 注：字段名 key 是 time_keys 前缀的子串，此断言弱于其余字段名，仍锁定消息
        -- 提及该字段（合同 §2「消息含条目下标与字段名」）。
        H.contains({ err.message }, "key", case.name .. "：消息含字段名 key")
    end
end)

H.test("拒绝：limit_days 为 0/负数/非整数/缺失/字符串 → save_invalid，消息含 limit_days", function()
    local s = clock_at(1, 1, 1, 4)
    local d = clock_at(1, 1, 6, 4)
    for _, value in ipairs({ 0, -1, 1.5, "3", nil }) do
        local entry = tke("k", s, value, d) -- value=nil 时字段不存在（缺失用例）
        local err = H.expect_error_code("save_invalid", save_service.restore,
            record_with_time_keys({ entry }), make_content())
        H.contains({ err.message }, "limit_days",
            "消息含字段名 limit_days（实际值 " .. tostring(value) .. "）")
    end
end)

H.test("拒绝：started_at/deadline_at 时钟字段越界/缺失/非整数 → save_invalid，消息含对应字段名", function()
    local cases = {
        { name = "started_at.year=0",            field = "started_at",  entry = tke("k", clock_at(0, 1, 1, 4), 5, clock_at(1, 1, 6, 4)) },
        { name = "started_at.month 下越界",      field = "started_at",  entry = tke("k", clock_at(1, 0, 1, 4), 5, clock_at(1, 1, 6, 4)) },
        { name = "started_at.month 上越界",      field = "started_at",  entry = tke("k", clock_at(1, 13, 1, 4), 5, clock_at(1, 1, 6, 4)) },
        { name = "started_at.day 下越界",        field = "started_at",  entry = tke("k", clock_at(1, 1, 0, 4), 5, clock_at(1, 1, 6, 4)) },
        { name = "started_at.day 上越界",        field = "started_at",  entry = tke("k", clock_at(1, 1, 31, 4), 5, clock_at(1, 1, 6, 4)) },
        { name = "started_at.time_slot 下越界",  field = "started_at",  entry = tke("k", clock_at(1, 1, 1, -1), 5, clock_at(1, 1, 6, 4)) },
        { name = "started_at.time_slot 上越界",  field = "started_at",  entry = tke("k", clock_at(1, 1, 1, 12), 5, clock_at(1, 1, 6, 4)) },
        { name = "started_at.time_slot 非整数",  field = "started_at",  entry = tke("k", clock_at(1, 1, 1, 4.5), 5, clock_at(1, 1, 6, 4)) },
        { name = "started_at 整体缺失",          field = "started_at",  entry = { key = "k", limit_days = 5, deadline_at = clock_at(1, 1, 6, 4), target_story_id = "" } },
        { name = "deadline_at.year=0",           field = "deadline_at", entry = tke("k", clock_at(1, 1, 1, 4), 5, clock_at(0, 1, 1, 4)) },
        { name = "deadline_at.day 上越界",       field = "deadline_at", entry = tke("k", clock_at(1, 1, 1, 4), 5, clock_at(1, 1, 31, 4)) },
        { name = "deadline_at.month 上越界",     field = "deadline_at", entry = tke("k", clock_at(1, 1, 1, 4), 5, clock_at(1, 13, 1, 4)) },
        { name = "deadline_at.time_slot 上越界", field = "deadline_at", entry = tke("k", clock_at(1, 1, 1, 4), 5, clock_at(1, 1, 6, 12)) },
        { name = "deadline_at 整体缺失",         field = "deadline_at", entry = { key = "k", started_at = clock_at(1, 1, 1, 4), limit_days = 5, target_story_id = "" } },
    }
    for _, case in ipairs(cases) do
        local err = H.expect_error_code("save_invalid", save_service.restore,
            record_with_time_keys({ case.entry }), make_content())
        H.contains({ err.message }, case.field, case.name .. "：消息含字段名 " .. case.field)
    end
end)

H.test("拒绝：target_story_id 非字符串/缺失 → save_invalid，消息含 target_story_id（空串合法=纯冷却键）", function()
    local s = clock_at(1, 1, 1, 4)
    local d = clock_at(1, 1, 6, 4)
    local cases = {
        { name = "数字 target", entry = tke("k", s, 5, d, 42) },
        { name = "布尔 target", entry = tke("k", s, 5, d, true) },
        { name = "target 缺失", entry = { key = "k", started_at = s, limit_days = 5, deadline_at = d } },
    }
    for _, case in ipairs(cases) do
        local err = H.expect_error_code("save_invalid", save_service.restore,
            record_with_time_keys({ case.entry }), make_content())
        H.contains({ err.message }, "target_story_id", case.name .. "：消息含字段名 target_story_id")
    end
end)

H.test("拒绝：key 重复 → save_invalid（合同 §2），不静默去重", function()
    local record = record_with_time_keys({
        tke("dup_key", clock_at(1, 1, 1, 4), 5, clock_at(1, 1, 6, 4)),
        tke("dup_key", clock_at(2, 2, 2, 2), 7, clock_at(2, 2, 9, 2)),
    })
    local err = H.expect_error_code("save_invalid", save_service.restore, record, make_content())
    H.contains({ err.message }, "key", "消息含字段名 key")
end)

H.test("拒绝：story.time_keys 为非表非 nil 垃圾 → save_invalid（合同 §2「list 非表非 nil → 拒绝」）", function()
    for _, garbage in ipairs({ "垃圾", 42, true }) do
        local record = save_service.export(make_state({}))
        record.story.time_keys = garbage
        H.expect_error_code("save_invalid", save_service.restore, record, make_content())
    end
end)

------------------------------------------------------------------
-- 引用完整性（本仓更严方向，先例 save_service.lua:114-117,330-334）
------------------------------------------------------------------

H.test("拒绝：非空 target_story_id 引用不存在的段 → save_invalid，消息含 key 与 target", function()
    local record = record_with_time_keys({
        tke("襄阳急报", clock_at(1, 1, 1, 4), 5, clock_at(1, 1, 6, 4), "totally_bogus_segment"),
    })
    local err = H.expect_error_code("save_invalid", save_service.restore, record, make_content())
    H.contains({ err.message }, "totally_bogus_segment", "消息含 target")
    H.contains({ err.message }, "襄阳急报", "消息含 key")

    -- 对照：空串 target 不做内容校验（纯冷却键，合同 §0.1）。
    local ok_record = record_with_time_keys({
        tke("纯冷却", clock_at(1, 1, 1, 4), 5, clock_at(1, 1, 6, 4), ""),
    })
    local restored = save_service.restore(ok_record, make_content())
    H.truthy(restored.story.time_keys["纯冷却"] ~= nil, "空 target 放行")
end)

H.test("恢复不重算 deadline：deadline ≠ started+limit_days 仍放行且原值保留（C# 信任存档字段，合同 §0.8）", function()
    -- started=1年1月1日辰时 + 5 日 ≠ deadline（2年3月15日巳时），恢复必须原样信任。
    local record = record_with_time_keys({
        tke("信任档", clock_at(1, 1, 1, 4), 5, clock_at(2, 3, 15, 7), ""),
    })
    local restored = save_service.restore(record, make_content())
    local e = restored.story.time_keys["信任档"]
    H.truthy(e ~= nil, "条目放行")
    H.eq(2, e.deadline_at.year)
    H.eq(3, e.deadline_at.month)
    H.eq(15, e.deadline_at.day, "deadline 原样保留，不按 started+limit 重算")
    H.eq(7, e.deadline_at.time_slot)
    H.eq(5, e.limit_days, "limit_days 原样保留")
end)

------------------------------------------------------------------
-- §1.1 形状
------------------------------------------------------------------

H.test("形状：恢复后 state.story.time_keys 为合同 §1.1 映射（键=key、恰五字段、四字段时钟范围内整数）", function()
    local record = save_service.export(make_state({
        ["有目标"] = tke("有目标", clock_at(1, 12, 30, 11), 1, clock_at(2, 1, 1, 11), "seg_x"),
        ["纯冷却"] = tke("纯冷却", clock_at(3, 6, 15, 0), 10, clock_at(3, 6, 25, 0), ""),
    }))
    local restored = save_service.restore(record, make_content({ "seg_x" }))
    local map = restored.story.time_keys
    local expected_fields = { key = true, started_at = true, limit_days = true, deadline_at = true, target_story_id = true }
    local count = 0
    for key, entry in pairs(map) do
        count = count + 1
        H.eq(key, entry.key, "映射键 == entry.key")
        for field in pairs(entry) do
            H.truthy(expected_fields[field] == true,
                string.format("time_keys[\"%s\"] 含意外字段 %s", tostring(key), tostring(field)))
        end
        for field in pairs(expected_fields) do
            H.truthy(entry[field] ~= nil, string.format("time_keys[\"%s\"].%s 缺失", key, field))
        end
        H.truthy(type(entry.key) == "string" and entry.key ~= "", "key 为非空字符串")
        H.truthy(util.is_integer(entry.limit_days) and entry.limit_days >= 1, "limit_days 为 ≥1 整数")
        H.truthy(type(entry.target_story_id) == "string", "target_story_id 为字符串（可空串）")
        for _, clock_name in ipairs({ "started_at", "deadline_at" }) do
            local clock = entry[clock_name]
            H.truthy(type(clock) == "table", string.format("time_keys[\"%s\"].%s 为四字段表", key, clock_name))
            H.truthy(util.is_integer(clock.year) and clock.year >= 1, clock_name .. ".year ≥1 整数")
            H.truthy(util.is_integer(clock.month) and clock.month >= 1 and clock.month <= 12, clock_name .. ".month 1..12")
            H.truthy(util.is_integer(clock.day) and clock.day >= 1 and clock.day <= 30, clock_name .. ".day 1..30")
            H.truthy(util.is_integer(clock.time_slot) and clock.time_slot >= 0 and clock.time_slot <= 11, clock_name .. ".time_slot 0..11")
        end
    end
    H.eq(2, count, "映射恰好两条（含边界值 day30/time_slot11/time_slot0）")
end)

------------------------------------------------------------------

-- 本模块增量统计：只取相对入口基线的差值，公共入口下前序模块的通过/失败不进入本汇总。
local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== time_keys 存档测试结果（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failures then
    io.write("失败明细:\n")
    for i = base_failures + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end

-- 失败处置按宿主契约分流（同 test_save_validation.lua）：独立宿主于文件末尾 error 上报
-- （不吞）；公共入口 run_tests.lua 已逐用例统计本模块失败，此处不再 error，
-- 否则入口按「加载失败」额外计数。
if mod_failed > 0 and STANDALONE then
    error("time keys save tests failed")
end
