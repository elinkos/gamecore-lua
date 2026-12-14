-- tests/test_save_validation.lua -- 存档恢复校验补齐测试（已入 tests/run_tests.lua 公共清单）。
-- 覆盖（PLAN §6 恢复校验清单「房间/剧情段引用存在」+ journal 快照时钟范围）：
--   篡改1 story.completed 未知剧情段      → save_invalid，消息含段 id
--   篡改2 story.last_story_id 未知剧情段  → save_invalid，消息含段 id
--   篡改3 journal 快照时钟字段垃圾/越界   → save_invalid，消息含字段名与实际值
--   篡改4 journal 快照缺时钟字段          → save_invalid，消息含字段名
--   对照  合法 completed/last_story_id/journal 放行且 get_journal/is_segment_completed 数据保留
-- 运行方式（三种宿主，统计口径统一为本模块相对入口基线的增量差值）：
--   1) 公共入口 tests/run_tests.lua：入口注入 READER 后 dofile；逐用例失败由
--      入口 H.results 统计，本模块失败>0 时不再 error（避免入口按加载失败重复+1）。
--   2) 独立 dofile（.zcode/verify_save_validation.py / .zcode/verify_kernel_extensions.py
--      的独立宿主）：文件自建 READER，不注入；汇总行
--      SAVE-VALIDATION-PASS <本模块通过> FAIL <本模块失败>，
--      本模块失败>0 时于文件末尾 error 供宿主 pcall 捕获上报。
--   3) 任意 Lua 5.1 宿主 dofile（含 run_tests.lua 同款注入环境，同方式 1 处置）。

-- 宿主适配：独立运行时（无 run_tests.lua 的 READER）自建内容读取器。
-- STANDALONE 记录是否走了自建分支：决定尾部失败处置（error vs 交给入口统计）。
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
local rpg = require("kernel.init")
local W = require("tests.world")

H.current_file = "tests/test_save_validation.lua"

io.write("== tests/test_save_validation.lua（宿主: " .. _VERSION .. "）==\n")
io.write("项目根: " .. tostring(ROOT) .. "\n")

-- 本模块统计基线：公共入口下 H.results 为跨模块共享累计表（helpers 单例），
-- 尾部汇总只取相对该基线的增量差值；不清零、不篡改共享表本身。
local base_passed = H.results.passed
local base_failed = H.results.failed
local base_failures = #H.results.failures

-- 已完成剧情的完整走查（对齐 tests/test_save.lua 的往返路径）。
local function engine_with_finished_story()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")
    engine:execute("ask ask_soup_girl")
    local prompt = engine:get_pending_prompt()
    engine:story_reply(prompt.prompt_id)
    prompt = engine:get_pending_prompt()
    engine:story_reply(prompt.prompt_id, 1)
    W.finish_story(engine)
    return engine
end

-- ----------------------------------------------------------------
-- 篡改1：story.completed 未知剧情段
-- ----------------------------------------------------------------

H.test("篡改1：story.completed 未知剧情段拒绝，消息含段 id", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.story.completed["totally_bogus_segment"] = true
    local err = H.expect_error_code("save_invalid", rpg.restore, record,
        { content = W.load_content() })
    H.contains({ err.message }, "totally_bogus_segment", "消息指明未知段 id")
    H.contains({ err.message }, "story.completed", "消息指明字段位置")

    -- 内容中真实存在但未走过的段放行（引用完整性，非反作弊，见 kernel/save_service.lua
    -- check_interaction_key 注释的同款设计）。
    local record2 = engine:save()
    record2.story.completed["zyty_guihe_inspect_array"] = true
    local restored = rpg.restore(record2, { content = W.load_content() })
    H.truthy(restored:is_segment_completed("zyty_guihe_inspect_array"),
        "真实存在段 id 放行且完成标记保留")
end)

-- ----------------------------------------------------------------
-- 篡改2：story.last_story_id 未知剧情段
-- ----------------------------------------------------------------

H.test("篡改2：story.last_story_id 未知剧情段拒绝，消息含段 id", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local record = engine:save()
    record.story.last_story_id = "totally_bogus_segment"
    local err = H.expect_error_code("save_invalid", rpg.restore, record,
        { content = W.load_content() })
    H.contains({ err.message }, "totally_bogus_segment", "消息指明未知段 id")
    H.contains({ err.message }, "story.last_story_id", "消息指明字段位置")

    -- 空字符串仍按原类型校验拒绝；null 允许（未走过剧情的合法存档）。
    local record2 = engine:save()
    record2.story.last_story_id = ""
    H.expect_error_code("save_invalid", rpg.restore, record2, { content = W.load_content() })
    local record3 = engine:save()
    H.falsy(record3.story.last_story_id, "新会话存档 last_story_id 为 null")
    local restored = rpg.restore(record3, { content = W.load_content() })
    H.falsy(restored:get_last_story_id(), "null last_story_id 合法放行")
end)

-- ----------------------------------------------------------------
-- 篡改3：journal 快照时钟字段垃圾/越界（逐字段消息）
-- ----------------------------------------------------------------

H.test("篡改3：journal 快照时钟字段越界/类型非法拒绝，消息含字段名与实际值", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")   -- 保证 journal[1] 为引擎写入的真实快照

    local cases = {
        { key = "year 下越界",     entry = { year = 0,   month = 1,  day = 1,   time_slot = 4,   text = "篡改日志" }, needle = "year" },
        { key = "year 类型垃圾",   entry = { year = "三十一", month = 1, day = 1,  time_slot = 4,   text = "篡改日志" }, needle = "三十一" },
        { key = "year 非整数",     entry = { year = 1.5, month = 1,  day = 1,   time_slot = 4,   text = "篡改日志" }, needle = "year" },
        { key = "month 下越界",    entry = { year = 31,  month = 0,  day = 1,   time_slot = 4,   text = "篡改日志" }, needle = "month" },
        { key = "month 上越界",    entry = { year = 31,  month = 13, day = 1,   time_slot = 4,   text = "篡改日志" }, needle = "month" },
        { key = "day 下越界",      entry = { year = 31,  month = 1,  day = 0,   time_slot = 4,   text = "篡改日志" }, needle = "day" },
        { key = "day 上越界",      entry = { year = 31,  month = 1,  day = 31,  time_slot = 4,   text = "篡改日志" }, needle = "day" },
        { key = "day 非整数",      entry = { year = 31,  month = 1,  day = 1.5, time_slot = 4,   text = "篡改日志" }, needle = "day" },
        { key = "time_slot 下越界", entry = { year = 31, month = 1,  day = 1,   time_slot = -1,  text = "篡改日志" }, needle = "time_slot" },
        { key = "time_slot 上越界", entry = { year = 31, month = 1,  day = 1,   time_slot = 12,  text = "篡改日志" }, needle = "time_slot" },
        { key = "time_slot 非整数", entry = { year = 31, month = 1,  day = 1,   time_slot = 4.5, text = "篡改日志" }, needle = "time_slot" },
    }
    for _, case in ipairs(cases) do
        local record = engine:save()
        record.journal[1] = case.entry
        local err = H.expect_error_code("save_invalid", rpg.restore, record,
            { content = W.load_content() })
        H.contains({ err.message }, "journal[1]", "消息指明条目下标: " .. case.key)
        H.contains({ err.message }, case.needle, "消息指明字段/值: " .. case.key)
    end
end)

-- ----------------------------------------------------------------
-- 篡改4：journal 快照缺时钟字段
-- ----------------------------------------------------------------

H.test("篡改4：journal 快照缺时钟字段拒绝，消息含缺失字段名", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("drink drink_soup")

    -- 全部时钟字段缺失：第一个被指明的字段是 year。
    local r1 = engine:save()
    r1.journal[1] = { text = "只有文本" }
    local err1 = H.expect_error_code("save_invalid", rpg.restore, r1,
        { content = W.load_content() })
    H.contains({ err1.message }, "journal[1]", "消息指明条目下标")
    H.contains({ err1.message }, "year", "消息指明缺失字段 year")

    -- 只缺 month 及之后的字段：按 year/month/day/time_slot 顺序指明第一个缺失字段。
    local r2 = engine:save()
    r2.journal[1] = { year = 31, text = "缺 month/day/time_slot" }
    local err2 = H.expect_error_code("save_invalid", rpg.restore, r2,
        { content = W.load_content() })
    H.contains({ err2.message }, "month", "消息指明缺失字段 month")
end)

-- ----------------------------------------------------------------
-- 对照：合法 completed/last_story_id/journal 放行且数据保留
-- ----------------------------------------------------------------

H.test("对照：合法 completed/last_story_id/journal 放行且 get_journal/is_segment_completed 数据保留", function()
    local engine = engine_with_finished_story()
    local record = engine:save()
    H.truthy(record.story.completed["zyty_guihe_ask_aflu"] == true, "真实完成段入档")
    H.eq("zyty_guihe_ask_aflu", record.story.last_story_id, "last_story_id 入档")
    H.eq(1, #record.journal, "引擎日志入档")

    -- 追加两条手工合法快照：时钟范围边界值（下限/上限）均应放行。
    record.journal[2] = { year = 1, month = 1, day = 1, time_slot = 0,
        text = "边界下限：一年一月一日·子时" }
    record.journal[3] = { year = 31, month = 12, day = 30, time_slot = 11,
        text = "边界上限：三十一年十二月三十日·亥时" }

    local restored = rpg.restore(record, { content = W.load_content() })
    H.truthy(restored:is_segment_completed("zyty_guihe_ask_aflu"), "完成段恢复")
    H.eq("zyty_guihe_ask_aflu", restored:get_last_story_id(), "last_story_id 保留")

    local journal = restored:get_journal()
    H.eq(3, #journal, "三条日志全部保留")
    H.eq("边界下限：一年一月一日·子时", journal[2].text, "手工快照文本保留")
    H.eq(1, journal[2].year, "下限快照 year 保留")
    H.eq(1, journal[2].month, "下限快照 month 保留")
    H.eq(1, journal[2].day, "下限快照 day 保留")
    H.eq(0, journal[2].time_slot, "下限快照 time_slot 保留")
    H.eq("边界上限：三十一年十二月三十日·亥时", journal[3].text, "上限快照文本保留")
    H.eq(31, journal[3].year, "上限快照 year 保留")
    H.eq(12, journal[3].month, "上限快照 month 保留")
    H.eq(30, journal[3].day, "上限快照 day 保留")
    H.eq(11, journal[3].time_slot, "上限快照 time_slot 保留")
    H.truthy(journal[1].text ~= nil and journal[1].year == 31, "引擎写入快照原样保留")

    -- 恢复后再存档，追加数据不丢失。
    local record2 = restored:save()
    H.eq(3, #record2.journal, "再存档日志条数")
    H.truthy(record2.story.completed["zyty_guihe_ask_aflu"] == true, "再存档完成段保留")
    H.eq("zyty_guihe_ask_aflu", record2.story.last_story_id, "再存档 last_story_id 保留")
end)

H.test("对照：真实存档往返（completed/last_story_id/journal 全部合法）恢复零改动", function()
    local engine = engine_with_finished_story()
    local record = engine:save()
    local restored = rpg.restore(record, { content = W.load_content() })
    -- 探针缺口 1/2/3 的原样值在合法存档上必须原样保留（对照篡改用例）。
    H.eq(engine:get_last_story_id(), restored:get_last_story_id(), "last_story_id 一致")
    H.truthy(restored:is_segment_completed("zyty_guihe_ask_aflu"), "完成段一致")
    H.eq(engine:get_journal()[1].text, restored:get_journal()[1].text, "日志文本一致")
    H.eq(engine:get_journal()[1].year, restored:get_journal()[1].year, "日志快照 year 一致")
    H.eq(engine:get_journal()[1].time_slot, restored:get_journal()[1].time_slot, "日志快照时辰一致")
end)

------------------------------------------------------------------

-- 本模块增量统计：只取相对入口基线的差值，公共入口下前序模块的
-- 通过/失败不进入本汇总；本模块的失败也不会被吞掉（见下方处置）。
local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== 存档校验补齐结果（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failures then
    io.write("失败明细:\n")
    for i = base_failures + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end

-- 供 .zcode/verify_save_validation.py / .zcode/verify_kernel_extensions.py
-- 读取的机器可读汇总（数字为本模块增量；独立宿主下基线为 0，增量即全局累计，
-- 与两脚本解析契约 SAVE-VALIDATION-PASS <n> FAIL <m> 及运行时交叉校验一致）。
io.write("SAVE-VALIDATION-PASS " .. mod_passed .. " FAIL " .. mod_failed .. "\n")
-- 失败处置按宿主契约分流：
--   独立宿主（自建 READER 分支）：依赖文件末尾 error 上报失败（现有两个
--   verify 脚本以 pcall ok==False 判定失败），失败必须抛出，不吞；
--   公共入口（tests/run_tests.lua）：入口 pcall 已逐用例统计本模块失败，
--   此处不再 error，否则入口按“加载失败”额外 +1（前序模块失败时还会被
--   旧逻辑误触发，造成重复计数）。
if mod_failed > 0 and STANDALONE then
    error("save validation tests failed")
end
