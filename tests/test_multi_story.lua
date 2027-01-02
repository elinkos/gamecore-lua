-- tests/test_multi_story.lua -- 可选 story 能力验收（合同 .zcode/optional-story-contract.md §11）。
-- 九组验收：①独立性 ②执行语义 ③expr when ④只读注入 ⑤桥 ⑥存档往返/坏档 ⑦预算 ⑧事件
-- ⑨回归（回归由 .zcode/verify_optional_story.py 编排全套+diff，不在本文件）。
-- 另含附组：story_machine 端口契约单元 + 复用证据静态扫描（提取而非复制的 ask 硬要求）。
--
-- 共享 Lua 状态说明（同 test_multi_game_integration.lua §5.1 口径）：既有 legacy 测试已把
-- 被禁模块载入 package.loaded，隔离断言采用"清缓存 → 重新加载新入口 → 断言被禁键仍为 nil"。

local H = require("tests.helpers")
local util = require("kernel.util")
local F = require("tests.fixtures.multi_story")
local multi = require("kernel.multi.game")
local story_cap = require("kernel.multi.story")
local story_machine = require("kernel.multi.story_machine")
local story_content = require("kernel.multi.story_content")

------------------------------------------------------------------
-- 常量与探针
------------------------------------------------------------------

-- 被禁 legacy 十键（test_multi_game_integration.lua:32-36 同清单）。
local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
local MULTI_MODULES = {
    "kernel.multi.capability", "kernel.multi.game",
    "kernel.multi.save_sections", "kernel.multi.session_state",
    "kernel.multi.story_machine", "kernel.multi.story_content", "kernel.multi.story",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_MODULES) do package.loaded[name] = nil end
    package.loaded["tests.fixtures.multi_story"] = nil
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

------------------------------------------------------------------
-- ① 独立性（含双会话隔离）
------------------------------------------------------------------

H.test("①a 独立性：清缓存加载 kernel.multi.story + new_game/save/restore 全程无 legacy", function()
    clear_cache()
    local fresh_story = require("kernel.multi.story")
    local fresh_multi = require("kernel.multi.game")
    H.truthy(type(fresh_story) == "table" and type(fresh_story.def) == "function",
        "require kernel.multi.story 应返回带 def 的能力表")
    assert_forbidden_absent("加载 story 能力之后")

    local game = fresh_multi.new_game{
        game_id = "iso-story-1", capabilities = { fresh_story.def{} },
        content = F.content(F.DOC_MAIN),
    }
    assert_forbidden_absent("new_game 之后")
    local s = game:capability("story")
    local r1 = s:start("intro")
    H.truthy(r1.status == "prompt", "独立会话可推进剧情")
    local record = game:save()
    assert_forbidden_absent("save 之后")
    local game2 = fresh_multi.restore(record, {
        capabilities = { fresh_story.def{} }, content = F.content(F.DOC_MAIN),
    })
    assert_forbidden_absent("restore 之后")
    H.truthy(game2:capability("story"):is_busy(), "restore 后挂起态恢复")
end)

H.test("①b 双会话隔离：私有节、旗标、事件互不串", function()
    local events_a, events_b = {}, {}
    local ga = multi.new_game{ game_id = "iso-a", capabilities = { story_cap.def{} },
        content = F.content(F.DOC_MAIN),
        listeners = { function(ev, p) events_a[#events_a + 1] = { ev, p } end } }
    local gb = multi.new_game{ game_id = "iso-b", capabilities = { story_cap.def{} },
        content = F.content(F.DOC_MAIN),
        listeners = { function(ev, p) events_b[#events_b + 1] = { ev, p } end } }
    local sa, sb = ga:capability("story"), gb:capability("story")
    -- A 走到 choice 并选左（set_flag → 事件）
    sa:start("intro")
    sa:reply("intro#1")
    sa:reply("intro#2", 1)
    H.truthy(#events_a > 0, "A 会话有事件")
    H.eq(0, #events_b, "B 会话零事件（监听器互不串）")
    local af = sa:flags_view()
    H.truthy(af.went_left == true, "A 旗标已置")
    local bf = sb:flags_view()
    for _ in pairs(bf) do
        H.fail("B 会话旗标应为空，实际含 " .. tostring(next(bf)))
    end
    H.falsy(sb:is_busy(), "B 会话不忙")
    -- B 独立推进到同一段同一提示（私有节互不影响）
    local p = sb:start("intro")
    H.eq("intro#1", p.prompt.prompt_id, "B 会话独立从头推进")
    -- A 的挂起不受 B 影响
    H.truthy(sa:is_busy(), "A 会话挂起态保留")
    H.eq("left_end#1", sa:pending_prompt().prompt_id, "A 挂起于 jump 目标段")
end)

------------------------------------------------------------------
-- ② 执行语义
------------------------------------------------------------------

H.test("②a 执行语义：对白→choice→表达式分支→jump→完成；插值与 prompt_id 确定性", function()
    local game = multi.new_game{ game_id = "exec-1",
        capabilities = { story_cap.def{ placeholders = { player = "勇者" } } },
        content = F.content(F.DOC_MAIN) }
    local s = game:capability("story")
    local r1 = s:start("intro")
    H.truthy(r1.status == "prompt" and r1.prompt.kind == "dialogue", "对白挂起")
    H.eq("intro#1", r1.prompt.prompt_id, "根帧确定性 prompt_id")
    H.eq("你好，勇者。", r1.prompt.text, "占位符插值")
    H.eq("引路者", r1.prompt.speaker)

    -- 忙态 start → blocked（story_engine.lua:331-346 parity）
    local blocked = s:start("left_end")
    H.truthy(blocked.status == "blocked" and blocked.code == "story_busy", "忙态 start blocked")

    local r2 = s:reply("intro#1")
    H.truthy(r2.success and r2.prompt.kind == "choice", "choice 挂起")
    H.eq("intro#2", r2.prompt.prompt_id, "choice prompt_id")
    H.eq(2, #r2.prompt.options, "两个选项")
    H.eq("走左路", r2.prompt.options[1], "选项文本插值（无占位符原文）")

    -- 坏 prompt_id（陈旧提示）→ result 表
    local stale = s:reply("intro#999")
    H.falsy(stale.success)
    H.eq("stale_prompt", stale.code, "陈旧提示拒绝")
    -- 坏选项序号 → result 表
    local bad_choice = s:reply("intro#2", 5)
    H.falsy(bad_choice.success)
    H.eq("invalid_choice", bad_choice.code, "越界选项拒绝")
    -- 非整数 payload
    local bad_payload = s:reply("intro#2", "x")
    H.eq("invalid_choice", bad_payload.code, "非整数 payload 拒绝")

    -- 选择左 → set_flag → 表达式分支命中 → jump 整栈换段 → 目标段挂起
    local r3 = s:reply("intro#2", 1)
    H.truthy(r3.success and r3.status == "prompt", "jump 后挂起于目标段")
    H.eq("left_end#1", r3.prompt.prompt_id, "jump 换段后 prompt_id=新段根帧")
    H.eq("左路尽头有一扇门。", r3.prompt.text)
    H.truthy(s:is_segment_completed("intro"), "jump 跳出段标完成")
    H.truthy(s:flags_view().went_left == true, "choice 选项旗标已写节")
    H.falsy(s:flags_view().went_right ~= nil, "未选项未置旗标")

    local r4 = s:reply("left_end#1")
    H.truthy(r4.success and r4.status == "completed", "回应至完成")
    H.eq("left_end", r4.segment_id, "完成段=目标段")
    H.eq("left_end", s:last_story_id(), "last_story_id=完成段")
    H.falsy(s:is_busy(), "完成后不忙")

    -- 无挂起 reply → not_waiting；段不存在 → invalid_argument
    local nw = s:reply("left_end#1")
    H.eq("not_waiting", nw.code, "无待回应提示拒绝")
    H.expect_error_code("invalid_argument", s.start, s, "no_such_seg")
    H.expect_error_code("invalid_argument", s.start, s, "")
end)

H.test("②b 旧 pred 形式 branch 行为同现状（不迁移不重写）", function()
    local game = multi.new_game{ game_id = "exec-pred",
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_PRED_FORM) }
    local s = game:capability("story")
    local r = s:start("pred_seg")
    H.eq("PRED_HIT", r.prompt.text, "旧 pred 形式 has_flag 命中")
    local fin = s:reply(r.prompt.prompt_id)
    H.truthy(fin.status == "completed", "pred 形式走完")
end)

------------------------------------------------------------------
-- ③ expr when
------------------------------------------------------------------

H.test("③a 显式开关：allow_expr_when=false 字符串 when 装载报 content_invalid（含 legacy 委托同参）", function()
    -- 能力级：def 关闭表达式 when → setup content_invalid
    H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "expr-off", capabilities = { story_cap.def{ allow_expr_when = false } },
        content = F.content(F.DOC_MAIN) })
    -- 装载器级（legacy 委托同参：allow_expr=false 行为零变的单源证据）
    local err = H.expect_error_code("content_invalid", story_content.load, F.DOC_MAIN, {
        preds = { has_flag = 1, not_has_flag = 1 },
        preds_text = "has_flag / not_has_flag",
        commands = {},
        commands_text = "set_flag / clear_flag / log",
        allow_expr = false })
    H.contains({ err.message }, "when 必须是谓词数组", "字符串 when 走既有非数组拒绝路径")
    -- 开关缺省 true：同文档可装载
    local game = multi.new_game{ game_id = "expr-on",
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_MAIN) }
    H.truthy(game:capability("story"):start("intro").status == "prompt", "缺省开启可装载可推进")
end)

H.test("③b 坏表达式装载报 content_invalid 且消息含 when 路径", function()
    local err = H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "expr-bad", capabilities = { story_cap.def{} },
        content = F.content(F.DOC_BAD_EXPR) })
    H.contains({ err.message }, "expr 解析失败", "expr 解析折叠文案")
    H.contains({ err.message }, "cases[1].when", "消息含 when 路径")
end)

H.test("③c 运行期 EXPRT_* 原样冒泡（未知变量）", function()
    local doc = { version = 1, segments = { { name = "expr_unknown", steps = {
        { kind = "branch",
          cases = { { when = "ghost_flag == true", steps = {} } },
          fallback = {} } },
    } } }
    local game = multi.new_game{ game_id = "expr-rt",
        capabilities = { story_cap.def{} }, content = F.content(doc) }
    local s = game:capability("story")
    local err = H.expect_error_code("EXPRT_VAR_UNKNOWN", s.start, s, "expr_unknown")
    H.truthy(type(err.message) == "string" and #err.message > 0, "错误含消息")
end)

H.test("③e 表达式短路：and 左假不评右（宿主桥谓词零调用零异常）", function()
    local doc = { version = 1, segments = { { name = "sc_seg", steps = {
        { kind = "branch",
          cases = { { when = 'has_flag("nope") and explode("x")', steps = {} } },
          fallback = { { kind = "dialogue", speaker = "旁白", text = "SC_FALLBACK" } } } },
    } } }
    local calls = 0
    local game = multi.new_game{ game_id = "expr-sc",
        capabilities = { story_cap.def{ predicates = { explode = { arity = 1, fn = function()
            calls = calls + 1
            error({ code = "host_query_failed", message = "短路右侧不应被求值" })
        end } } } },
        content = F.content(doc) }
    local s = game:capability("story")
    local r = s:start("sc_seg")
    H.eq("SC_FALLBACK", r.prompt.text, "and 左假短路，右侧未求值走 fallback")
    H.eq(0, calls, "短路右侧宿主桥零调用零异常")
end)

H.test("③f 表达式冻结限额（story 侧不放宽不覆写）：超节点/超源长装载期折叠 content_invalid", function()
    -- 超节点上限（max_nodes=256 缺省）：150 项 or 链 ≈300 节点，源长 <4096，节点上限先触发
    local parts = {}
    for i = 1, 150 do
        parts[i] = 'has_flag("never_' .. i .. '")'
    end
    local doc_nodes = { version = 1, segments = { { name = "nodes_seg", steps = {
        { kind = "branch", cases = { { when = table.concat(parts, " or "), steps = {} } },
          fallback = {} } },
    } } }
    local err_nodes = H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "expr-nodes", capabilities = { story_cap.def{} },
        content = F.content(doc_nodes) })
    H.contains({ err_nodes.message }, "expr 解析失败", "解析限额折叠文案")
    H.contains({ err_nodes.message }, "节点数", "超节点上限（折叠消息含实际值，合同 §4.2 只并 message）")
    -- 超源长上限（max_source_length=4096 缺省）
    local long_when = string.rep('has_flag("x") or ', 300) .. 'has_flag("y")'
    local doc_long = { version = 1, segments = { { name = "long_seg", steps = {
        { kind = "branch", cases = { { when = long_when, steps = {} } }, fallback = {} } },
    } } }
    local err_long = H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "expr-long", capabilities = { story_cap.def{} },
        content = F.content(doc_long) })
    H.contains({ err_long.message }, "源长度", "超源长上限（同上）")
end)

H.test("③d expr 显式格式分支成立：节内 flag + 宿主变量组合", function()
    -- 节内 flag 覆盖 + and/not 短路组合（DOC_MAIN 已在 ②a 覆盖命中路径；此处覆盖 fallback）
    local game = multi.new_game{ game_id = "expr-fb",
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_MAIN) }
    local s = game:capability("story")
    s:start("intro")
    s:reply("intro#1")
    s:reply("intro#2", 2) -- went_right
    local r = s:pending_prompt()
    H.eq("右路寂静。", r.text, "表达式不成立走 fallback")
    local fin = s:reply(r.prompt_id)
    H.truthy(fin.status == "completed", "fallback 路径走完")
end)

------------------------------------------------------------------
-- ④ 只读注入
------------------------------------------------------------------

H.test("④a 宿主基础变量进 expr env（表形式）；节内 flags 覆盖宿主变量", function()
    local game = multi.new_game{ game_id = "ro-1",
        capabilities = { story_cap.def{ variables = { level = 3, welcome = "yes" } } },
        content = F.content(F.DOC_EXPR_HOST) }
    local s = game:capability("story")
    local r = s:start("host_seg")
    H.eq("HOST_VARS_HIT", r.prompt.text, "宿主变量经表达式通道可读")
    local fin = s:reply(r.prompt.prompt_id)
    H.truthy(fin.status == "completed", "走完")

    local game2 = multi.new_game{ game_id = "ro-2",
        capabilities = { story_cap.def{ variables = { level = 2, welcome = "yes" } } },
        content = F.content(F.DOC_EXPR_HOST) }
    local r2 = game2:capability("story"):start("host_seg")
    H.eq("HOST_VARS_MISS", r2.prompt.text, "不满足走 fallback")
end)

H.test("④b 宿主变量函数形式 + 表达式面触达写 API 不可达：when 求值不改写 flags", function()
    local calls = {}
    local game = multi.new_game{ game_id = "ro-3",
        capabilities = { story_cap.def{ variables = function(name)
            calls[#calls + 1] = name
            if name == "level" then return 5 end
            if name == "welcome" then return "yes" end
            return nil
        end } },
        content = F.content(F.DOC_EXPR_HOST) }
    local s = game:capability("story")
    local r = s:start("host_seg")
    H.eq("HOST_VARS_HIT", r.prompt.text, "函数形式变量可读")
    H.truthy(#calls >= 2, "变量回调按名触发（level/welcome）")
    -- when 求值只读：flags 节保持为空（无 set_flag 步骤、when 不写）
    for _ in pairs(s:flags_view()) do
        H.fail("when 求值不应写 flags 节")
    end
    local fin = s:reply(r.prompt.prompt_id)
    H.truthy(fin.status == "completed", "走完")
    H.falsy(s:is_busy(), "走完不忙")
end)

H.test("④c 静态守卫：三新文件 require 白名单 + 无动态执行通道", function()
    local src_story = READER.read("kernel/multi/story.lua")
    local src_machine = READER.read("kernel/multi/story_machine.lua")
    local src_content = READER.read("kernel/multi/story_content.lua")
    scan_requires(src_story, { "kernel.util", "kernel.multi.session_state",
        "kernel.multi.story_machine", "kernel.multi.story_content", "kernel.common.expr" },
        "kernel/multi/story.lua")
    scan_requires(src_machine, { "kernel.util" }, "kernel/multi/story_machine.lua")
    scan_requires(src_content, { "kernel.util", "kernel.common.expr" }, "kernel/multi/story_content.lua")
    assert_no_dynamic_exec(src_story, "kernel/multi/story.lua")
    assert_no_dynamic_exec(src_machine, "kernel/multi/story_machine.lua")
    assert_no_dynamic_exec(src_content, "kernel/multi/story_content.lua")
end)

------------------------------------------------------------------
-- ⑤ 桥（宿主谓词/命令注入）
------------------------------------------------------------------

H.test("⑤a 未注入而内容使用 → 装载 content_invalid（声明性探针，含未知命令不吞）", function()
    local err = H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "bridge-none", capabilities = { story_cap.def{} },
        content = F.content(F.DOC_BRIDGE) })
    H.contains({ err.message }, "has_token", "指明未注入谓词")
    local err2 = H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "bridge-none2", capabilities = { story_cap.def{} },
        content = F.content(F.DOC_BAD_UNKNOWN_COMMAND) })
    H.contains({ err2.message }, "teleport", "指明未知命令（不悄悄吞）")
    local err3 = H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "bridge-none3", capabilities = { story_cap.def{} },
        content = F.content(F.DOC_BAD_UNKNOWN_PRED) })
    H.contains({ err3.message }, "has_money", "指明未知谓词")
    -- 限时命令未装对应能力 → 显式拒绝（ask 硬要求）
    local err4 = H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "tk-none", capabilities = { story_cap.def{} },
        content = F.content(F.DOC_TIMEKEY) })
    H.contains({ err4.message }, "set_time_key", "限时命令未装桥显式拒绝")
end)

H.test("⑤b 桥注入后装载与求值可用：跨会话谓词桥 + 宿主命令桥", function()
    -- 外部会话（被桥引用的"资源侧"）：置 gold 旗标（模拟另一会话的持有态）
    local foreign_doc = { version = 1, segments = {
        { name = "mine", steps = { { kind = "command", name = "set_flag", args = { "gold" } } } } } }
    local foreign = multi.new_game{ game_id = "foreign",
        capabilities = { story_cap.def{} }, content = F.content(foreign_doc) }
    local sf = foreign:capability("story")
    H.truthy(sf:start("mine").status == "completed", "外部会话置旗标")
    H.truthy(sf:flags_view().gold == true, "外部会话旗标就绪")

    local counter, store = {}, {}
    local game = multi.new_game{ game_id = "bridge-on",
        capabilities = { story_cap.def{
            predicates = F.make_foreign_predicates(
                function() return sf:flags_view() end, counter),
            commands = F.make_foreign_commands(store, counter),
        } },
        content = F.content(F.DOC_BRIDGE) }
    local s = game:capability("story")
    local r = s:start("bridge_seg")
    H.eq("TOKEN_HIT", r.prompt.text, "跨会话谓词桥求值命中")
    H.eq(1, counter.has_token, "谓词桥被调用恰一次")
    local r2 = s:reply(r.prompt.prompt_id)
    H.eq("BRIDGE_DONE", r2.prompt.text, "宿主命令桥执行后继续")
    H.eq(7, store.score, "命令桥写入宿主存储")
    H.eq(1, counter.set_score, "命令桥被调用恰一次")
    local fin = s:reply(r2.prompt.prompt_id)
    H.truthy(fin.status == "completed", "桥路径走完")
end)

H.test("⑤c 宿主桥查询异常原样冒泡（不 pcall 不转译）", function()
    local doc = { version = 1, segments = { { name = "boom_seg", steps = {
        { kind = "branch",
          cases = { { when = { "pred", "explode", "x" }, steps = {} } },
          fallback = {} } },
    } } }
    local game = multi.new_game{ game_id = "bridge-boom",
        capabilities = { story_cap.def{ predicates = F.make_failing_predicates() } },
        content = F.content(doc) }
    local s = game:capability("story")
    local err = H.expect_error_code("host_query_failed", s.start, s, "boom_seg")
    H.contains({ err.message }, "宿主查询失败", "异常原样（消息未被转译）")
end)

H.test("⑤d 装桥后限时命令可用（host 命令桥声明 set_time_key 形状）", function()
    local store = { keys = {} }
    local game = multi.new_game{ game_id = "tk-on",
        capabilities = { story_cap.def{
            commands = { set_time_key = { arity = { 2, 3 }, fn = function(args)
                store.keys[args[1]] = { days = args[2], target = args[3] }
            end } },
            predicates = { has_time_key = { arity = 1, fn = function(args)
                return store.keys[args[1]] ~= nil end } },
        } },
        content = F.content(F.DOC_TIMEKEY) }
    local s = game:capability("story")
    local r = s:start("tk_seg")
    H.eq("KEY_SET", r.prompt.text, "装桥后限时命令装载且执行")
    H.truthy(store.keys["tk_x"] ~= nil and store.keys["tk_x"].days == 2, "桥收到限时命令参数")
    local r2 = s:reply(r.prompt.prompt_id)
    -- jump 至 tk_later：has_time_key 谓词桥命中
    H.eq("KEY_HIT", r2.prompt.text, "jump 后谓词桥命中")
end)

------------------------------------------------------------------
-- ⑥ 分节存档 / 坏档校验
------------------------------------------------------------------

local function build_pending_record(game_id, doc)
    local game = multi.new_game{ game_id = game_id,
        capabilities = { story_cap.def{} }, content = F.content(doc) }
    local s = game:capability("story")
    s:start("long_a")
    s:reply("long_a#1")
    s:reply("long_a#2")
    local pending = s:pending_prompt()
    local record = game:save()
    return record, pending
end

H.test("⑥a 推进中 save→restore：pending_prompt 一致、原 prompt_id 续推（挂起默认可入档）", function()
    local record, pending = build_pending_record("save-1", F.DOC_LONG)
    H.eq("choice", pending.kind, "挂起于 choice")
    H.eq("long_a#3", pending.prompt_id, "确定性 prompt_id")
    -- busy 挂起默认可入档（§A 有意 diverge：multi 无 busy 拒存策略）
    local game2 = multi.restore(record, {
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_LONG) })
    local s2 = game2:capability("story")
    local p2 = s2:pending_prompt()
    H.truthy(p2 ~= nil, "恢复后挂起视图可用")
    H.eq(pending.prompt_id, p2.prompt_id, "prompt_id 一致")
    H.eq(pending.text, p2.text, "插值文本一致")
    H.eq(pending.speaker, p2.speaker, "说话人一致")
    H.eq(pending.options[1], p2.options[1], "选项一致")
    H.eq(pending.options[2], p2.options[2], "选项一致")
    H.truthy(s2:is_busy(), "busy 态恢复")
    -- 原 prompt_id 继续（陈旧档 prompt 不匹配会被拒——此处原样续推）
    local r = s2:reply(pending.prompt_id, 2)
    H.eq("L3B", r.prompt.text, "原 prompt_id 回应续推")
    local r2 = s2:reply(r.prompt.prompt_id)
    H.eq("L4", r2.prompt.text, "子帧弹回主帧继续")
    local fin = s2:reply("long_a#4")
    H.truthy(fin.status == "completed", "存读往返后走完")
    H.truthy(s2:is_segment_completed("long_a"), "完成态随档")
end)

H.test("⑥b 完成态/空节往返", function()
    -- 完成态
    local game = multi.new_game{ game_id = "save-done",
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_MAIN) }
    local s = game:capability("story")
    s:start("intro")
    s:reply("intro#1")
    s:reply("intro#2", 2)
    local fallback = s:pending_prompt()
    H.eq("右路寂静。", fallback.text, "右路 fallback 挂起")
    s:reply(fallback.prompt_id)
    H.truthy(s:is_segment_completed("intro"), "intro 完成")
    local record = game:save()
    local game2 = multi.restore(record, {
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_MAIN) })
    local s2 = game2:capability("story")
    H.truthy(s2:is_segment_completed("intro"), "完成态随档恢复")
    H.eq("intro", s2:last_story_id(), "last_story_id 随档")
    H.falsy(s2:is_busy(), "完成态不忙")
    -- 空节（未启动过剧情）
    local game3 = multi.new_game{ game_id = "save-empty",
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_MAIN) }
    local empty_record = game3:save()
    local game4 = multi.restore(empty_record, {
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_MAIN) })
    local s4 = game4:capability("story")
    local flags = s4:flags_view()
    for _ in pairs(flags) do
        H.fail("空节恢复后 flags 应为空")
    end
    H.falsy(s4:is_busy(), "空节不忙")
    H.falsy(s4:pending_prompt() ~= nil, "空节无挂起")
end)

H.test("⑥c 坏档逐条拒绝：code==save_invalid 且消息含字段名（未知段/变量非 boolean/坏游标各分支/pending 不一致/陈旧 prompt）", function()
    local record = build_pending_record("save-bad", F.DOC_LONG)

    -- 深拷贝辅助（局部，避免依赖宿主 json）。
    local function deepcopy(value)
        if type(value) ~= "table" then return value end
        local out = {}
        for k, v in pairs(value) do out[k] = deepcopy(v) end
        return out
    end

    local function expect_restore_invalid(mutate, field_hint)
        local bad = deepcopy(record)
        mutate(bad)
        local err = H.expect_error_code("save_invalid", multi.restore, bad, {
            capabilities = { story_cap.def{} }, content = F.content(F.DOC_LONG) })
        H.contains({ err.message }, field_hint, "坏档消息含字段名/线索")
        return err
    end

    -- completed 未知段（未知段拒绝）
    expect_restore_invalid(function(bad)
        bad.sections.story.data.completed["ghost_seg"] = true
    end, "ghost_seg")
    -- 变量非 boolean true
    expect_restore_invalid(function(bad)
        bad.sections.story.data.variables["f_x"] = 5
    end, "f_x")
    -- completed 值非 true
    expect_restore_invalid(function(bad)
        bad.sections.story.data.completed["long_a"] = 1
    end, "completed")
    -- last_story_id 未知段
    expect_restore_invalid(function(bad)
        bad.sections.story.data.last_story_id = "ghost_seg"
    end, "last_story_id")
    -- runtime.segment_id 未知段
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.segment_id = "ghost_seg"
    end, "runtime.segment_id")
    -- 坏游标：非数组
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.cursor = "junk"
    end, "cursor")
    -- 坏游标：空数组
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.cursor = {}
    end, "cursor")
    -- 坏游标：条目 index 非整数
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[1].index = "x"
    end, "cursor[1]")
    -- 坏游标：末端 index 越界
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[1].index = 99
    end, "index 越界")
    -- 坏游标：条目非表
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[1] = 3
    end, "cursor[1]")
    -- pending.kind 与游标末端步骤类型不一致（choice 处声明 dialogue）
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.pending.kind = "dialogue"
    end, "pending.kind")
    -- 陈旧 prompt：prompt_id 与重算不一致
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.pending.prompt_id = "long_a#999"
    end, "prompt_id")
    -- pending 缺失（2026-11-22 提交握手批修订：pending=nil 的 mid-advance 恢复态可入档，
    -- 原"挂起存档必须有 pending"拒绝面由恢复标记 applied_command 严格校验取代——
    -- 下列恢复标记坏形仍逐条拒绝，坏档检查不削弱）
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.pending = nil
        bad.sections.story.data.runtime.applied_command = true
    end, "恢复标记只指向命令步") -- 基档末端为 choice 步，非命令步
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.applied_command = true
    end, "不得共存") -- 恢复标记与 pending 共存
    expect_restore_invalid(function(bad)
        bad.sections.story.data.runtime.applied_command = "yes"
    end, "applied_command 必须为 true 或 null")

    -- 坏游标嵌套分支：需要子帧档（choice 已回应 → 子帧挂起）
    local nested = multi.new_game{ game_id = "save-nested",
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_LONG) }
    local sn = nested:capability("story")
    sn:start("long_a")
    sn:reply("long_a#1")
    sn:reply("long_a#2")
    sn:reply("long_a#3", 2) -- 子帧 L3B 挂起（cursor 两帧）
    local nested_record = nested:save()
    H.truthy(#nested_record.sections.story.data.runtime.cursor == 2, "两帧游标")

    local function expect_nested_invalid(mutate, field_hint)
        local bad = deepcopy(nested_record)
        mutate(bad)
        local err = H.expect_error_code("save_invalid", multi.restore, bad, {
            capabilities = { story_cap.def{} }, content = F.content(F.DOC_LONG) })
        H.contains({ err.message }, field_hint, "嵌套坏游标消息含线索")
    end
    -- via 越界（choice 选项 1..2）
    expect_nested_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[2].via = 9
    end, "via 超出选项范围")
    -- 祖先帧 index 越界（祖先必须 ≥2 且 ≤ steps+1=5）
    expect_nested_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[1].index = 1
    end, "index 越界")
    -- 父步骤不是 choice/branch（spawn_index=2 是 dialogue）
    expect_nested_invalid(function(bad)
        bad.sections.story.data.runtime.cursor[1].index = 3
    end, "父步骤不是 choice/branch")

    -- 未知节（存档有而会话未注册）
    expect_restore_invalid(function(bad)
        bad.sections["mystery"] = { version = 1, data = {} }
    end, "未注册")
    -- 节版本不符（无迁移链，整体拒绝）
    expect_restore_invalid(function(bad)
        bad.sections.story.version = 2
    end, "version")
end)

------------------------------------------------------------------
-- ⑦ 执行预算
------------------------------------------------------------------

H.test("⑦a 默认预算 100000 截断 jump 自环；中断不吞运行时", function()
    local game = multi.new_game{ game_id = "budget-1",
        capabilities = { story_cap.def{} }, content = F.content(F.DOC_LOOP) }
    local s = game:capability("story")
    local err = H.expect_error_code("story_budget_exceeded", s.start, s, "loop_a")
    H.contains({ err.message }, "预算", "超限消息含预算信息")
    H.truthy(s:is_busy(), "中断不吞运行时（multi 同径）")
end)

H.test("⑦b step_budget 覆写生效（def 期校验）", function()
    local game = multi.new_game{ game_id = "budget-2",
        capabilities = { story_cap.def{ step_budget = 7 } },
        content = F.content(F.DOC_LOOP) }
    local s = game:capability("story")
    local err = H.expect_error_code("story_budget_exceeded", s.start, s, "loop_a")
    H.contains({ err.message }, "预算 7 步", "覆写预算进入消息（第 8 步执行前中断）")
    -- def() 期非法覆写
    H.expect_error_code("invalid_argument", story_cap.def, { step_budget = 0 })
    H.expect_error_code("invalid_argument", story_cap.def, { step_budget = 1.5 })
    H.expect_error_code("invalid_argument", story_cap.def, { step_budget = "x" })
end)

H.test("⑦c 预算不入档：恢复后从 0 重计（同预算继续推进）", function()
    local game = multi.new_game{ game_id = "budget-3",
        capabilities = { story_cap.def{ step_budget = 2 } },
        content = F.content(F.DOC_LONG) }
    local s = game:capability("story")
    s:start("long_a") -- 步 1
    local record = game:save() -- L1 挂起（executed_steps 不入档）
    local game2 = multi.restore(record, {
        capabilities = { story_cap.def{ step_budget = 2 } },
        content = F.content(F.DOC_LONG) })
    local s2 = game2:capability("story")
    local r1 = s2:reply("long_a#1") -- 恢复后步 1（计数重置）
    H.eq("L2", r1.prompt.text, "恢复后同预算继续（若预算入档此处已超限）")
    local r2 = s2:reply("long_a#2") -- 恢复后步 2
    H.truthy(r2.success, "第 2 步仍成功")
    H.expect_error_code("story_budget_exceeded", s2.reply, s2, "long_a#3", 2)
end)

------------------------------------------------------------------
-- ⑧ 事件
------------------------------------------------------------------

H.test("⑧ 事件：story_state_changed（set/clear/completed）与 story_log 到达；无 clock_changed", function()
    local events = {}
    local doc = { version = 1, segments = { { name = "ev_seg", steps = {
        { kind = "command", name = "set_flag", args = { "f1" } },
        { kind = "command", name = "log", args = { "写日志" } },
        { kind = "command", name = "clear_flag", args = { "f1" } },
    } } } }
    local game = multi.new_game{ game_id = "ev-1",
        capabilities = { story_cap.def{} }, content = F.content(doc),
        listeners = { function(ev, p) events[#events + 1] = { ev, p } end } }
    local out = game:capability("story"):start("ev_seg")
    H.truthy(out.status == "completed", "纯命令段同步完成")

    local counts, payloads = {}, {}
    for _, item in ipairs(events) do
        counts[item[1]] = (counts[item[1]] or 0) + 1
        payloads[#payloads + 1] = item
        H.neq(item[1], "clock_changed", "story 能力不绑 clock_changed")
    end
    H.eq(3, counts["story_state_changed"] or 0, "set/clear/completed 各一次（state.lua:94,100,109 parity）")
    H.eq(1, counts["story_log"] or 0, "story_log 恰一次")

    H.truthy(payloads[1][2].flag == "f1" and payloads[1][2].set == true, "set 事件 payload")
    H.truthy(payloads[2][2].segment_id == "ev_seg" and payloads[2][2].text == "写日志",
        "story_log payload {segment_id, text}（无 clock 字段）")
    H.truthy(payloads[3][2].flag == "f1" and payloads[3][2].set == false, "clear 事件 payload")
    H.truthy(payloads[4][2].segment_completed == "ev_seg", "完成事件 payload")
end)

------------------------------------------------------------------
-- ⑨ 复用证据（静态）+ 能力形状
------------------------------------------------------------------

H.test("⑨a 复用证据：story_engine/content_loader 委托提取机器/装载器，而非复制", function()
    local src_engine = READER.read("kernel/story_engine.lua")
    local src_loader = READER.read("kernel/content_loader.lua")
    local src_story = READER.read("kernel/multi/story.lua")
    -- story_engine：执行转调 story_machine（start/reply/纯函数面）
    H.truthy(src_engine:find("story_machine.start", 1, true) ~= nil, "story_engine.start 转调机器")
    H.truthy(src_engine:find("story_machine.reply", 1, true) ~= nil, "story_engine.reply 转调机器")
    H.truthy(src_engine:find("story_machine.frames_from_cursor", 1, true) ~= nil,
        "游标函数面转发机器")
    -- content_loader：story 装载委托 story_content（单源）
    H.truthy(src_loader:find("story_content.load", 1, true) ~= nil, "content_loader 委托 story_content")
    H.truthy(src_loader:find("allow_expr = false", 1, true) ~= nil, "legacy 委托显式关闭表达式 when")
    -- story.lua：复用机器与装载器（组装而非复制）
    H.truthy(src_story:find("story_machine.start", 1, true) ~= nil, "story 能力复用机器")
    H.truthy(src_story:find("story_content.load", 1, true) ~= nil, "story 能力复用装载器")
    -- story_machine：五端口装配面在场
    local src_machine = READER.read("kernel/multi/story_machine.lua")
    for _, port in ipairs({ "evaluate_when", "eval_expr", "exec_command", "mark_completed", "on_log" }) do
        H.truthy(src_machine:find(port, 1, true) ~= nil, "机器五端口含 " .. port)
    end
end)

H.test("⑨b 能力形状：name/version/requires 冻结；def 期形状校验", function()
    local def = story_cap.def{}
    H.eq("story", def.name, "能力名")
    H.eq(1, def.version, "能力版本")
    H.eq(0, #def.requires, "requires 为空（不拉 clock/time_keys/资源族）")
    H.expect_error_code("invalid_argument", story_cap.def, { unknown_key = 1 })
    H.expect_error_code("invalid_argument", story_cap.def, { step_budget = 0 })
    H.expect_error_code("invalid_argument", story_cap.def,
        { predicates = { has_flag = { arity = 1, fn = function() return true end } } })
    H.expect_error_code("invalid_argument", story_cap.def,
        { commands = { set_flag = { fn = function() end } } })
end)

------------------------------------------------------------------
-- 附：story_machine 端口契约单元（手搭规范化内容，模式同 test_story_flags_jump.lua）
------------------------------------------------------------------

H.test("附a machine.new(ports)：五端口缺一 invalid_argument", function()
    local full = {
        evaluate_when = function() return false end,
        eval_expr = function() return false end,
        exec_command = function() end,
        mark_completed = function() end,
        on_log = function() end,
    }
    H.truthy(type(story_machine.new(full).start) == "function", "五端口齐全可装配")
    for _, port in ipairs({ "evaluate_when", "eval_expr", "exec_command", "mark_completed", "on_log" }) do
        local broken = {}
        for k, v in pairs(full) do broken[k] = v end
        broken[port] = nil
        H.expect_error_code("invalid_argument", story_machine.new, broken)
    end
end)

H.test("附b 机器零事件零状态写入：log 拦截走 on_log，其余整支交端口；eval_expr=nil 端口 invalid_argument", function()
    local calls = {}
    local ports = {
        evaluate_when = function(when, senv)
            calls[#calls + 1] = "evaluate_when:" .. when.name
            return senv.flags[when.args[1]] == true
        end,
        eval_expr = function() return nil end, -- 本引擎不支持表达式 when
        exec_command = function(name, args, senv)
            calls[#calls + 1] = "exec_command:" .. name
            if name == "set_flag" then
                senv.flags[args[1]] = true
            end
        end,
        mark_completed = function(segment_id)
            calls[#calls + 1] = "mark_completed:" .. segment_id
        end,
        on_log = function(text)
            calls[#calls + 1] = "on_log:" .. text
        end,
    }
    local engine = story_machine.new(ports)
    local content = { story_segments = {
        m1 = { id = "m1", steps = {
            { kind = "command", name = "log", args = { "记录" } },
            { kind = "command", name = "set_flag", args = { "mf" } },
            { kind = "branch", cases = { { when = { kind = "pred", name = "has_flag", args = { "mf" } },
                                          steps = { { kind = "jump", target = "m2" } } } },
                                fallback = {} },
        } },
        m2 = { id = "m2", steps = {
            { kind = "dialogue", speaker = "旁白", text = "M2" },
        } },
    } }
    local ectx = { runtime = nil, content = content, placeholders = nil,
        ports = ports, senv = { flags = {} }, step_budget = nil }
    local r = engine.start(ectx, "m1")
    -- log→on_log；set_flag→exec_command；branch→evaluate_when(pred)；jump→mark_completed+换段
    local joined = table.concat(calls, ",")
    H.truthy(joined:find("on_log:记录", 1, true) ~= nil, "log 被机器拦截走 on_log 端口")
    H.truthy(joined:find("exec_command:set_flag", 1, true) ~= nil, "其余命令整支交端口")
    H.truthy(joined:find("evaluate_when:has_flag", 1, true) ~= nil, "pred 分派端口")
    H.truthy(joined:find("mark_completed:m1", 1, true) ~= nil, "jump 跳出段标完成端口")
    H.eq("m2#1", r.prompt.prompt_id, "jump 换段挂起")
    -- runtime 赋值同步点：调用后适配方从 ectx.runtime 读回
    H.truthy(ectx.runtime ~= nil and ectx.runtime.segment_id == "m2", "runtime 活表供适配同步")
    local fin = engine.reply(ectx, "m2#1")
    H.truthy(fin.success and fin.status == "completed", "回应至完成")
    H.eq(nil, ectx.runtime, "完成清栈：机器对 ectx.runtime 赋 nil（适配方同步点）")

    -- expr when + eval_expr 返回 nil → invalid_argument（不支持表达式 when）
    local content2 = {
        story_segments = {
            m3 = {
                id = "m3",
                steps = {
                    { kind = "branch",
                      cases = { { when = { kind = "expr", ast = {} }, steps = {} } },
                      fallback = {} },
                },
            },
        },
    }
    local ectx2 = { runtime = nil, content = content2, placeholders = nil,
        ports = ports, senv = { flags = {} }, step_budget = nil }
    H.expect_error_code("invalid_argument", engine.start, ectx2, "m3")
end)

H.test("附c 机器预算与游标函数面（多侧共享同一实现）", function()
    H.eq(100000, story_machine.MAX_EXECUTED_STEPS, "默认预算常量")
    H.eq(100000, require("kernel.story_engine").MAX_EXECUTED_STEPS,
        "legacy 适配器常量同源")
    local frames = { { steps = {}, index = 2, via = nil },
                     { steps = {}, index = 1, via = 3 } }
    local cursor = story_machine.frames_to_cursor(frames)
    H.eq(2, cursor[1].index, "游标编码根帧")
    H.eq(3, cursor[2].via, "游标编码子帧 via")
    H.eq("seg#2.3.1", story_machine.prompt_id_for("seg", frames), "确定性 prompt_id 同一实现")
end)
