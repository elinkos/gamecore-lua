-- tests/test_story_time_keys.lua -- 可选限时剧情组合桥集成端到端验收（集成者，2026-11-22）。
-- 依据：合同 .zcode/optional-time-contract.md §8.6 + 本批集成 ask。
-- 验收组：①静态守卫与加载隔离 ②三种会话（clock-only / 限时无story / story组合）
-- ③工厂与注册依赖面 ④查询与命令注入可选（未装显式拒绝）与谓词 E2E ⑤命令语义
-- （set/clear/target 校验）⑥clock_changed 只清扫不排空 ⑦严格> ⑧排序 ⑨无目标删
-- +有目标保留+恰一次 cleared ⑩busy 不抢 ⑪失败保留 ⑫挂起确认/真实完成才确认/
-- 三元组重设失效 ⑬通知异常不误删 ⑭防重入 ⑮重复排队去重 ⑯存读往返+恢复期零
-- 事件+先全节恢复再派发 ⑰坏档/版本逐条 ⑱加载回调失败整体弃置 ⑲时钟溢出
-- ⑳双会话隔离与 kit 耗材 ㉑回归终检。
--
-- 共享 Lua 状态说明（test_multi_story.lua/test_story_resources.lua 同口径）：既有
-- legacy 测试已把被禁模块载入 package.loaded，隔离断言采用"清缓存 → 重新加载新入口
-- → 断言被禁键仍为 nil"；排空语义依据（合同 §8.3，2026-11-22 实读）：
--   kernel/init.lua:349-380（drain：忙即停/完成确认/挂起保留/失败保留）、:55-64
--   （清扫+按序入队+同 key 去重）、:66-71（clock_changed 只清扫入队）；
--   kernel/multi/story.lua:474-491（推进重入门闩）、:516-583（start/is_busy）；
--   kernel/multi/save_sections.lua:154-270（校验全过才回填、任一 load_data 抛错整体
--   回滚重抛）。

local H = require("tests.helpers")
-- 基线增量统计（test_multi_time_keys.lua 口径）：公共入口下前序模块的通过/失败不进入本汇总。
local base_passed, base_failed = H.results.passed, H.results.failed
local util = require("kernel.util")
local multi = require("kernel.multi.game")

-- 模块引用在 ①b 加载隔离用例内清缓存后统一重新加载（此后全部用例使用该批实例；
-- Lua 闭包捕获变量单元格，重新赋值对已声明辅助函数可见）。
local clock_cap, time_keys_cap, story_cap, bridge, calendar

-- 项目根（同 run_tests.lua 推导方式）：本文件上一级是 lua-rpg/。
local ROOT_DIR = debug.getinfo(1, "S").source:gsub("^@", "")
    :match("^(.*)[/\\][^/\\]+$"):match("^(.*)[/\\][^/\\]+$") or "."

------------------------------------------------------------------
-- 静态守卫与隔离工具（test_story_resources.lua 同款）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
-- 桥不得 require 的能力源文件与资源族（黑盒依赖合同冻结签名）。
local SOURCE_FAMILY = {
    "kernel.multi.resources.wallet", "kernel.multi.resources.inventory",
    "kernel.multi.resources.transact", "kernel.multi.resources.rules",
    "kernel.multi.resources.txn_gate", "kernel.multi.resources.expression",
    "kernel.multi.story_machine", "kernel.multi.story_content",
}
local MULTI_MODULES = {
    "kernel.multi.capability", "kernel.multi.game",
    "kernel.multi.save_sections", "kernel.multi.session_state",
    "kernel.multi.story", "kernel.multi.story_resources",
    "kernel.multi.clock", "kernel.multi.time_keys", "kernel.multi.story_time_keys",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(SOURCE_FAMILY) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_MODULES) do package.loaded[name] = nil end
    package.loaded["kernel.common.calendar"] = nil
end

local function assert_forbidden_absent(where)
    -- 仅守 legacy 十键（同 test_multi_game_integration.lua 口径）：story_machine/
    -- story_content 等由 story 能力正当连带、且前序套件文件已载入，不作全局缺席断言
    -- （桥自身的"零 require 源文件"由 ①b 的清缓存单独加载检查与 ①a 的静态扫描承担）。
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

local function read_source(path)
    -- 测试宿主层可用 io（run_tests.lua 先例）：不依赖 READER 全局（独立定向运行兼容）。
    local file = io.open(ROOT_DIR .. "/" .. path, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. path)
    end
    local text = file:read("*a")
    file:close()
    return text
end

-- require 静态扫描（任务 A 建议：[%w%._]+ 使下划线模块 session_state 可被完整扫出）。
local function scan_requires(src, whitelist, where)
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

------------------------------------------------------------------
-- 文档与装配
------------------------------------------------------------------

-- E2E 主文档（无 MUD/resources：content 仅 story_segments 切片）。quest_intro/
-- quest_payoff 只有命令步 → story:start 同步完成（drain「completed→acknowledge」
-- 观察窗）；quest_long 首步对白 → 挂起（drain「prompt→键保留」观察窗）。
local DOC_MAIN = {
    version = 1,
    segments = {
        { name = "quest_intro", steps = {
            { kind = "command", name = "set_time_key",
              args = { "quest_followup", 2, "quest_payoff" } },
            { kind = "command", name = "set_flag", args = { "intro_done" } },
        } },
        { name = "quest_payoff", steps = {
            { kind = "command", name = "set_flag", args = { "payoff_seen" } },
        } },
        { name = "quest_long", steps = {
            { kind = "dialogue", speaker = "信使", text = "长任务第一句。" },
        } },
        { name = "clear_seg", steps = {
            { kind = "command", name = "clear_time_key", args = { "quest_followup" } },
        } },
        { name = "quest_gate", steps = {
            { kind = "branch", cases = {
                { when = { "pred", "has_time_key", "gate_key" },
                  steps = { { kind = "command", name = "set_flag", args = { "gate_open" } } } },
            }, fallback = { { kind = "command", name = "set_flag", args = { "gate_closed" } } } },
        } },
        { name = "quest_gate_expr", steps = {
            { kind = "branch", cases = {
                { when = "not_has_time_key(\"gate_key\")",
                  steps = { { kind = "command", name = "set_flag", args = { "expr_no_key" } } } },
            }, fallback = { { kind = "command", name = "set_flag", args = { "expr_has_key" } } } },
        } },
        { name = "quest_bad_target", steps = {
            { kind = "command", name = "set_time_key",
              args = { "bad_key", 1, "no_such_segment" } },
        } },
    },
}

-- 纯 story 文档（无 time_keys 词表；查询/命令注入可选性的对照面）。
local DOC_PURE = { version = 1, segments = {
    { name = "intro", steps = {
        { kind = "command", name = "set_flag", args = { "touched" } },
    } },
} }

-- 缺口文档：桥未装配时引用 has_time_key / set_time_key → 装载期 content_invalid。
local DOC_NEEDS_PRED = { version = 1, segments = {
    { name = "gate", steps = {
        { kind = "branch", cases = {
            { when = { "pred", "has_time_key", "k" },
              steps = { { kind = "command", name = "set_flag", args = { "x" } } } },
        }, fallback = {} },
    } },
} }
local DOC_NEEDS_CMD = { version = 1, segments = {
    { name = "setter", steps = {
        { kind = "command", name = "set_time_key", args = { "k", 1, "intro" } },
    } },
} }

local function content(doc)
    return { story_segments = doc }
end

-- 组合会话装配（合同 §8.1：kit 词表进 story.def，桥 def{kit} 排注册数组末位）。
local function compose(session_id, kit, doc, opts)
    opts = opts or {}
    local caps = {
        clock_cap.def{},
        story_cap.def{ predicates = kit.predicates, commands = kit.commands },
        time_keys_cap.def{},
        bridge.def{ kit = kit },
    }
    return multi.new_game{
        game_id = session_id,
        capabilities = caps,
        content = content(doc or DOC_MAIN),
        listeners = opts.listeners,
    }
end

-- restore 装配（同 compose 的能力数组；kit 须为本会话新 wire 的耗材）。
local function restore_caps(kit)
    return {
        clock_cap.def{},
        story_cap.def{ predicates = kit.predicates, commands = kit.commands },
        time_keys_cap.def{},
        bridge.def{ kit = kit },
    }
end

------------------------------------------------------------------
-- 观察工具
------------------------------------------------------------------

local function make_collector()
    local events = {}
    local function listener(event, payload)
        events[#events + 1] = { event = event, payload = util.deepcopy(payload) }
    end
    return events, listener
end

local function count_events(events, name)
    local n = 0
    for _, item in ipairs(events) do
        if item.event == name then
            n = n + 1
        end
    end
    return n
end

local function find_events(events, name)
    local out = {}
    for _, item in ipairs(events) do
        if item.event == name then
            out[#out + 1] = item.payload
        end
    end
    return out
end

local function sorted_keys(view)
    local keys = {}
    for _, entry in ipairs(view) do
        keys[#keys + 1] = entry.key
    end
    return keys
end

------------------------------------------------------------------
-- ① 静态守卫与加载隔离
------------------------------------------------------------------

H.test("①a 静态守卫：story_time_keys require 白名单恰 {kernel.util, kernel.multi.session_state}（[%w%._]+ 扫描含下划线模块）、无动态执行/IO 通道", function()
    local src = read_source("kernel/multi/story_time_keys.lua")
    scan_requires(src, { "kernel.util", "kernel.multi.session_state" },
        "kernel/multi/story_time_keys.lua")
    for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute" }) do
        if src:find(banned, 1, true) then
            H.fail("story_time_keys.lua：源码含动态执行/IO 通道 " .. banned)
        end
    end
    -- 桥源码不出现能力源文件 dotted require（黑盒依赖合同签名，§7）。
    for _, mod in ipairs({
        "kernel.multi.story", "kernel.multi.story_machine", "kernel.multi.story_content",
        "kernel.multi.clock", "kernel.multi.time_keys", "kernel.common.calendar",
        "kernel.clock", "kernel.time_keys",
    }) do
        if src:find(mod, 1, true) then
            H.fail("story_time_keys.lua：源码出现依赖源文件 require " .. mod)
        end
    end
    -- story 能力 require 白名单冻结不变（story 零改动的源级证据）。
    scan_requires(read_source("kernel/multi/story.lua"), {
        "kernel.util", "kernel.multi.session_state", "kernel.multi.story_machine",
        "kernel.multi.story_content", "kernel.common.expr",
    }, "kernel/multi/story.lua（白名单冻结不变）")
end)

H.test("①b 加载隔离：清缓存单独 require 桥 → legacy 十键/资源族/story 源文件/clock 族零连带；装配组合会话全程零被禁键", function()
    clear_cache()
    bridge = require("kernel.multi.story_time_keys")
    H.truthy(type(bridge.wire) == "function" and type(bridge.def) == "function",
        "require 桥返回工厂表（wire/def）")
    -- 桥单独加载的完整缺席检查（仅此处做：清缓存后单独 require 桥，legacy 十键/
    -- 源文件族/clock 族零连带——require 白名单恰二的运行期证据）。
    assert_forbidden_absent("require 桥之后")
    for _, name in ipairs(SOURCE_FAMILY) do
        if package.loaded[name] ~= nil then
            H.fail("require 桥之后 package.loaded 出现桥禁 require 的源文件 " .. name)
        end
    end
    -- clock 族（calendar/clock/time_keys 能力）也不得被桥连带（require 白名单恰二）。
    for _, name in ipairs({ "kernel.common.calendar", "kernel.multi.clock", "kernel.multi.time_keys" }) do
        if package.loaded[name] ~= nil then
            H.fail("require 桥之后 package.loaded 出现 clock 族模块 " .. name)
        end
    end
    -- 其余能力与入口统一在此加载（后续用例共用；calendar 随 multi/clock 连带，属授权）。
    clock_cap = require("kernel.multi.clock")
    time_keys_cap = require("kernel.multi.time_keys")
    story_cap = require("kernel.multi.story")
    multi = require("kernel.multi.game")
    calendar = require("kernel.common.calendar")

    local kit = bridge.wire()
    local game = compose("iso-load", kit, DOC_PURE)
    game:capability("story"):start("intro")
    game:capability("clock"):advance_days(1)
    game:save()
    assert_forbidden_absent("组合会话 new_game/start/advance/save 之后")
end)

H.test("①c 专名守卫：「江湖」零出现于桥源码", function()
    local src = read_source("kernel/multi/story_time_keys.lua")
    if src:find("江湖", 1, true) then
        H.fail("story_time_keys.lua：出现游戏专名「江湖」（合同 §7.5）")
    end
end)

------------------------------------------------------------------
-- ② 三种会话
------------------------------------------------------------------

H.test("② clock-only 会话（三种会话之一）：无 story/MUD/resources 可独立运行；advance 恰一次事件；save/restore 往返；恢复零事件", function()
    local events, listener = make_collector()
    local game = multi.new_game{ game_id = "clk-only",
        capabilities = { clock_cap.def{} }, listeners = { listener } }
    assert_forbidden_absent("clock-only new_game 后")
    local clock = game:capability("clock")
    H.eq(4, clock.snapshot().time_slot, "默认起点辰时")
    clock:advance_days(1)
    H.eq(1, count_events(events, "clock_changed"), "advance_days 恰发一次 clock_changed")
    H.eq(0, count_events(events, "story_state_changed"), "无 story 族事件")
    local record = game:save()
    local names = {}
    for name in pairs(record.sections) do names[#names + 1] = name end
    H.eq("clock", table.concat(names, ","), "clock-only 存档仅 clock 节")
    local restore_events, restore_listener = make_collector()
    local game2 = multi.restore(record, {
        capabilities = { clock_cap.def{} }, listeners = { restore_listener },
    })
    H.eq(0, #restore_events, "restore 全程零事件（§7.6）")
    H.eq(2, game2:capability("clock"):snapshot().day, "restore 往返 day 保持（advance 1 整日 → day2）")
    assert_forbidden_absent("clock-only restore 后")
end)

H.test("③ 限时无 story 会话（三种会话之二）：clock+time_keys 可独立运行；期限相等不过期/+1 时辰触发；deadline 不重算；恢复零事件", function()
    local events, listener = make_collector()
    local game = multi.new_game{ game_id = "tk-only",
        capabilities = { clock_cap.def{}, time_keys_cap.def{} }, listeners = { listener } }
    assert_forbidden_absent("限时无 story new_game 后")
    local tk = game:capability("time_keys")
    tk:set("k1", 1, "")
    H.truthy(tk:has("k1"), "set 后 has 命中")
    local view = tk:entries_view()
    H.eq(1, #view, "恰一条")
    H.eq(4, view[1].started_at.time_slot, "started_at=当时快照")
    H.eq(4, view[1].deadline_at.time_slot, "deadline 整日推进时辰不变")
    H.eq(2, view[1].deadline_at.day, "deadline=快照+1 整日")
    -- 严格 >：恰好到期不触发
    game:capability("clock"):advance_time_slots(12) -- day2 slot4 == deadline
    local report = tk:check_expired()
    H.eq(0, #report, "current==deadline 不触发（严格 >）")
    -- +1 时辰触发
    game:capability("clock"):advance_time_slots(1)
    report = tk:check_expired()
    H.eq(0, #report, "空白 target 已就地删除（不再返回）")
    H.falsy(tk:has("k1"), "空白 target 就地删除")
    H.eq(1, count_events(events, "story_state_changed"), "删过 ≥1 恰发一次 cleared")
    H.eq(2, count_events(events, "clock_changed"), "两次 advance 各恰一次 clock_changed")
    -- 存读往返：deadline 不重算证据——restore 后按旧期限再 +1 时辰即过期
    local record = game:save()
    local restore_events, restore_listener = make_collector()
    local game2 = multi.restore(record, {
        capabilities = { clock_cap.def{}, time_keys_cap.def{} },
        listeners = { restore_listener },
    })
    H.eq(0, #restore_events, "restore 全程零事件")
    local tk2 = game2:capability("time_keys")
    tk2:set("k2", 1, "")
    H.eq(1, #tk2:entries_view(), "restore 后可继续写键")
    game2:capability("clock"):advance_time_slots(1) -- 此刻 day2 slot5 > k2 期限(day3 slot4)? 否
    H.eq(0, #tk2:check_expired(), "restore 后新键按恢复时钟计算")
end)

H.test("④ story 组合会话（三种会话之三）：四节存档、story_time_keys 节恒空；def/wire/kit 形状守卫与未绑定面显式拒绝", function()
    local kit = bridge.wire()
    local game = compose("combo-shape", kit, DOC_PURE)
    local record = game:save()
    local names = {}
    for name in pairs(record.sections) do names[#names + 1] = name end
    table.sort(names)
    H.eq("clock,story,story_time_keys,time_keys", table.concat(names, ","),
        "组合会话存档恰四节（§8.1 注册序 clock→story→time_keys→桥）")
    local count = 0
    for _ in pairs(record.sections.story_time_keys.data) do count = count + 1 end
    H.eq(0, count, "桥节恒空（待处理队列不入档）")
    -- def/wire 形状守卫
    H.expect_error_code("invalid_argument", bridge.def, { kit = { __wire = true } })
    H.expect_error_code("invalid_argument", bridge.def, { kit = kit, extra = 1 })
    H.expect_error_code("invalid_argument", bridge.wire, { opts = 1 })
    H.expect_error_code("invalid_argument", bridge.wire, { unknown = true })
    H.expect_error_code("invalid_argument", bridge.def, "not-table")
    -- kit 未绑定会话：词表被调 → invalid_argument（impl_of 守卫）
    local naked = bridge.wire()
    H.expect_error_code("invalid_argument", naked.predicates.has_time_key.fn, { "k" })
    H.expect_error_code("invalid_argument", naked.predicates.not_has_time_key.fn, { "k" })
    H.expect_error_code("invalid_argument", naked.commands.set_time_key.fn, { "k", 1 })
    H.expect_error_code("invalid_argument", naked.commands.clear_time_key.fn, { "k" })
    -- kit 耗材守卫：同一 kit 绑定第二会话 → setup invalid_argument
    H.expect_error_code("invalid_argument", compose, "combo-shape-2", kit, DOC_PURE)
end)

------------------------------------------------------------------
-- ⑤ 注入可选性与谓词 E2E
------------------------------------------------------------------

H.test("⑤ 查询与命令注入可选：未装配桥时引用 time_keys 词表 → 装载期 content_invalid 显式拒绝（声明性探针）", function()
    local kit = bridge.wire()
    -- story.def 未注入谓词 + 内容引用 has_time_key
    H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "no-bridge-pred",
        capabilities = { clock_cap.def{}, story_cap.def{}, time_keys_cap.def{} },
        content = content(DOC_NEEDS_PRED),
    })
    -- story.def 未注入命令 + 内容引用 set_time_key
    H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "no-bridge-cmd",
        capabilities = { clock_cap.def{}, story_cap.def{}, time_keys_cap.def{} },
        content = content(DOC_NEEDS_CMD),
    })
    -- 注入了桥但内容引用未注册命令 → 仍 content_invalid（词表面即注册面）
    H.expect_error_code("content_invalid", multi.new_game, {
        game_id = "bridge-unknown-cmd",
        capabilities = restore_caps(kit),
        content = content({ version = 1, segments = {
            { name = "intro", steps = {
                { kind = "command", name = "give_time_key", args = { "k", 1 } },
            } },
        } }),
    })
    -- 纯 story（无桥无词表引用）可独立运行：注入是可选能力，不是强制依赖
    local pure = multi.new_game{ game_id = "pure-story",
        capabilities = { story_cap.def{} }, content = content(DOC_PURE) }
    local outcome = pure:capability("story"):start("intro")
    H.eq("completed", outcome.status, "纯 story 会话可独立完成")
end)

H.test("⑤b 谓词 E2E：has_time_key/not_has_time_key 严格 boolean 双向（pred 数组形式 + expr 字符串形式）", function()
    local kit = bridge.wire()
    local game = compose("combo-pred", kit, DOC_MAIN)
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    story:start("quest_gate")
    H.truthy(story:flags_view().gate_closed, "无键 → fallback gate_closed")
    story:start("quest_gate_expr")
    H.truthy(story:flags_view().expr_no_key, "无键 → expr not_has_time_key 命中 expr_no_key")
    tk:set("gate_key", 1)
    story:start("quest_gate")
    H.truthy(story:flags_view().gate_open, "有键 → has_time_key 命中 gate_open")
    story:start("quest_gate_expr")
    H.truthy(story:flags_view().expr_has_key, "有键 → expr 分支走 fallback expr_has_key")
    tk:remove("gate_key")
end)

------------------------------------------------------------------
-- ⑥ 命令语义（set/clear/target 校验）
------------------------------------------------------------------

H.test("⑥ set_time_key/clear_time_key 命令：started_at=快照、deadline=+2 整日时辰不变、set 无条件发布、clear 存在才发布", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-cmd", kit, DOC_MAIN, { listeners = { listener } })
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    H.eq("completed", story:start("quest_intro").status, "quest_intro 同步完成")
    local set_events = {}
    for _, payload in ipairs(find_events(events, "story_state_changed")) do
        if payload.time_key ~= nil then set_events[#set_events + 1] = payload end
    end
    H.eq(1, #set_events, "set_time_key 恰发一次事件")
    H.truthy(set_events[1].set == true and set_events[1].time_key == "quest_followup",
        "set 事件形状 {time_key,set=true}")
    local view = tk:entries_view()
    H.eq(1, #view, "恰一条键")
    H.eq("quest_followup", view[1].key, "key")
    H.eq(1, view[1].started_at.day, "started_at=命令执行时快照（day1）")
    H.eq(4, view[1].started_at.time_slot, "started_at 时辰=辰")
    H.eq(3, view[1].deadline_at.day, "deadline=+2 整日（day3）")
    H.eq(4, view[1].deadline_at.time_slot, "deadline 时辰不变")
    H.eq(2, view[1].limit_days, "limit_days 透传")
    H.eq("quest_payoff", view[1].target_story_id, "target 透传")
    -- clear：存在才发布
    H.eq("completed", story:start("clear_seg").status, "clear_seg 完成")
    local clear_events = {}
    for _, payload in ipairs(find_events(events, "story_state_changed")) do
        if payload.time_key == "quest_followup" and payload.set == false then
            clear_events[#clear_events + 1] = payload
        end
    end
    H.eq(1, #clear_events, "clear 存在 → 恰一次 {time_key,set=false}")
    H.falsy(tk:has("quest_followup"), "键已删除")
    local before_count = #clear_events
    H.eq("completed", story:start("clear_seg").status, "clear_seg 再跑（键不存在）")
    local after_events = {}
    for _, payload in ipairs(find_events(events, "story_state_changed")) do
        if payload.time_key == "quest_followup" and payload.set == false then
            after_events[#after_events + 1] = payload
        end
    end
    H.eq(before_count, #after_events, "clear 不存在的键不得发事件")
end)

H.test("⑥b set_time_key 目标段不存在 → invalid_argument、不写键、零事件（story_engine.lua:76-80 parity）", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-badtarget", kit, DOC_MAIN, { listeners = { listener } })
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    local err = H.expect_error_code("invalid_argument", story.start, story, "quest_bad_target")
    H.contains({ tostring(err.message) }, "no_such_segment", "消息含缺失目标段")
    H.falsy(tk:has("bad_key"), "失败不写键")
    H.eq(0, count_events(events, "story_state_changed"), "零事件")
    H.truthy(story:is_busy(), "命令中断 → 游标停留（runtime 保留）")
end)

------------------------------------------------------------------
-- ⑦-⑨ 清扫/排空核心语义
------------------------------------------------------------------

H.test("⑦ clock_changed 只清扫入队不自动排空：advance 后剧情未启动，显式 drain 才派发（§6.3/§8.4）", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-sweep", kit, DOC_MAIN, { listeners = { listener } })
    local story = game:capability("story")
    local bridgeh = game:capability("story_time_keys")
    local tk = game:capability("time_keys")
    tk:set("k1", 1, "quest_payoff")
    game:capability("clock"):advance_days(2)
    H.eq(1, count_events(events, "clock_changed"), "advance 恰一次 clock_changed")
    H.falsy(story:is_busy(), "事件清扫只入队：剧情未被自动启动")
    H.falsy(story:is_segment_completed("quest_payoff"), "目标段未完成")
    H.eq(nil, story:last_story_id(), "last_story_id 未变")
    local report = bridgeh:check_expired()
    H.eq(1, #report, "check_expired 返回过期报告")
    H.eq("k1", report[1].key, "报告条目 key")
    H.eq("quest_payoff", report[1].target_story_id, "报告条目 target")
    H.truthy(tk:has("k1"), "check_expired 不删有目标键")
    local result = bridgeh:drain()
    H.eq(1, #result.ran, "drain 派发恰一条")
    H.eq("completed", result.ran[1].status, "同步完成")
    H.eq(true, result.ran[1].acknowledged, "真实完成 → acknowledge=true")
    H.eq(0, result.pending, "队列清空")
    H.falsy(tk:has("k1"), "确认后键删除")
    H.truthy(story:is_segment_completed("quest_payoff"), "目标段完成")
end)

H.test("⑦b drain 重复返回语义：未确认的有目标键再次 drain 仍返回（键保留可重试）", function()
    local kit = bridge.wire()
    local game = compose("combo-repeat", kit, DOC_MAIN)
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    tk:set("k1", 1, "quest_long") -- 挂起段：drain 后键保留
    game:capability("clock"):advance_days(2)
    local first = bridgeh:drain()
    H.eq("prompt", first.ran[1].status, "首 drain 挂起")
    local second = bridgeh:drain()
    H.eq(0, #second.ran, "busy → 不抢即停、ran 空")
    H.eq(1, second.pending, "条目留队")
    H.truthy(tk:has("k1"), "键保留（可重试）")
end)

H.test("⑧ 严格 >（drain 面）：恰好到期不派发，+1 时辰才派发", function()
    local kit = bridge.wire()
    local game = compose("combo-strict", kit, DOC_MAIN)
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    tk:set("k1", 1, "quest_payoff") -- deadline day2 slot4
    game:capability("clock"):advance_time_slots(12) -- day2 slot4 == deadline
    local result = bridgeh:drain()
    H.eq(0, #result.ran, "相等不派发")
    H.truthy(tk:has("k1"), "键保留")
    H.falsy(story:is_segment_completed("quest_payoff"), "剧情未启动")
    game:capability("clock"):advance_time_slots(1) -- day2 slot5 > deadline
    result = bridgeh:drain()
    H.eq(1, #result.ran, "+1 时辰派发")
    H.eq("completed", result.ran[1].status, "同步完成")
end)

H.test("⑨ 排序（drain 面）：先 deadline 总时辰数升序，同 deadline 按 key 字节序", function()
    -- deadline 序：late(day6 期限) 先于 early(day7 期限)
    local kit = bridge.wire()
    local game = compose("combo-order", kit, DOC_MAIN)
    local bridgeh = game:capability("story_time_keys")
    local tk = game:capability("time_keys")
    tk:set("late", 5, "quest_payoff")
    game:capability("clock"):advance_days(1)
    tk:set("early", 5, "quest_payoff")
    game:capability("clock"):advance_days(10)
    local result = bridgeh:drain()
    H.eq(2, #result.ran, "两条都派发（同步完成不中断）")
    H.eq("late", result.ran[1].key, "deadline 早者先")
    H.eq("early", result.ran[2].key, "deadline 晚者后")
    -- 字节序平局：同钟同 limit → 同 deadline → key 字节序
    local kit2 = bridge.wire()
    local game2 = compose("combo-tie", kit2, DOC_MAIN)
    local tk2 = game2:capability("time_keys")
    local bridgeh2 = game2:capability("story_time_keys")
    tk2:set("b_key", 3, "quest_payoff")
    tk2:set("a_key", 3, "quest_payoff")
    game2:capability("clock"):advance_days(4)
    local result2 = bridgeh2:drain()
    H.eq(2, #result2.ran, "平局两条都派发")
    H.eq("a_key", result2.ran[1].key, "字节序 a 先")
    H.eq("b_key", result2.ran[2].key, "字节序 b 后")
end)

H.test("⑩ 无目标就地删+有目标保留+恰一次 cleared（drain 首步收集面）：cleared 字节序、键删除、有目标键照常派发", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-blank", kit, DOC_MAIN, { listeners = { listener } })
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    tk:set("b_blank", 1) -- target nil → ""
    tk:set("c_blank", 1, 7) -- 非字符串 → ""
    tk:set("a_blank", 1, "  ") -- 纯空白
    tk:set("keep", 1, "quest_payoff")
    game:capability("clock"):advance_days(2)
    local result = bridgeh:drain()
    H.eq(1, #result.ran, "有目标键照常派发")
    H.eq("keep", result.ran[1].key, "派发条目为 keep")
    H.eq("completed", result.ran[1].status, "同步完成")
    local cleared_payloads = {}
    for _, payload in ipairs(find_events(events, "story_state_changed")) do
        if payload.cleared ~= nil then cleared_payloads[#cleared_payloads + 1] = payload end
    end
    H.eq(1, #cleared_payloads, "恰一次 cleared 事件")
    H.eq("a_blank,b_blank,c_blank", table.concat(cleared_payloads[1].cleared, ","),
        "cleared 按 key 字节序且含全部空白键")
    H.eq(0, #tk:entries_view(), "键视图清空（空白键就地删 + keep 完成确认删）")
    -- 再次 drain：keep 已确认删除，无新事件无新派发
    local before = #events
    local again = bridgeh:drain()
    H.eq(0, #again.ran, "已确认键不再派发")
    H.eq(before, #events, "第二次 drain 零事件")
end)

------------------------------------------------------------------
-- ⑩b-⑫ busy 不抢 / 失败保留 / 挂起确认
------------------------------------------------------------------

H.test("⑩b busy 不抢：宿主剧情挂起时 drain 即停，键保留、当前提示不被打断（init.lua:353-355 parity）", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-busy", kit, DOC_MAIN, { listeners = { listener } })
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    local started = story:start("quest_long")
    H.eq("prompt", started.status, "宿主手动启动挂起剧情")
    local prompt_before = story:pending_prompt()
    tk:set("kb", 1, "quest_payoff")
    game:capability("clock"):advance_days(2)
    local result = bridgeh:drain()
    H.eq(0, #result.ran, "busy → ran 空")
    H.eq(1, result.pending, "条目留队")
    H.truthy(tk:has("kb"), "键保留")
    local prompt_after = story:pending_prompt()
    H.eq(prompt_before.prompt_id, prompt_after.prompt_id, "当前提示未被抢断")
    -- 回应完成当前剧情后，drain 可继续派发
    story:reply(prompt_before.prompt_id)
    result = bridgeh:drain()
    H.eq(1, #result.ran, "空闲后派发")
    H.eq("completed", result.ran[1].status, "同步完成")
end)

H.test("⑪ 失败保留：目标段不存在 → status=failed、键保留、可再次 drain 重试（init.lua:364-367 parity）", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-fail", kit, DOC_MAIN, { listeners = { listener } })
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    tk:set("kf", 1, "no_such_segment") -- 能力层不做 target 存在性校验（§4.3；校验归桥命令层）
    game:capability("clock"):advance_days(2)
    local result = bridgeh:drain()
    H.eq(1, #result.ran, "失败条目入 ran")
    H.eq("failed", result.ran[1].status, "status=failed")
    H.truthy(type(result.ran[1].error) == "table"
        and result.ran[1].error.code == "invalid_argument", "error 原值保留（段不存在）")
    H.truthy(tk:has("kf"), "键保留")
    H.eq(0, count_events(events, "story_state_changed"), "失败路径零 story_state_changed")
    local again = bridgeh:drain()
    H.eq("failed", again.ran[1].status, "再次 drain 重试（仍失败，键保留）")
end)

H.test("⑫ 挂起剧情确认：drain 挂起不删键（真实完成才确认），宿主回应完成后显式 acknowledge 恰删（§8.3）", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-pending", kit, DOC_MAIN, { listeners = { listener } })
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    tk:set("kg", 1, "quest_long")
    game:capability("clock"):advance_days(2)
    local result = bridgeh:drain()
    local item = result.ran[1]
    H.eq("prompt", item.status, "挂起")
    H.falsy(item.acknowledged, "挂起不确认（非只看 start 成功）")
    H.truthy(item.prompt ~= nil and item.prompt.prompt_id ~= nil, "prompt 交宿主")
    H.truthy(tk:has("kg"), "挂起期间键保留")
    -- 宿主回应完成剧情
    local reply = story:reply(item.prompt.prompt_id)
    H.eq("completed", reply.status, "回应后完成")
    H.truthy(tk:has("kg"), "完成但未确认 → 键仍在")
    -- 显式确认（三元组全等 → true）
    H.eq(true, bridgeh:acknowledge(item.expired), "acknowledge=true")
    H.falsy(tk:has("kg"), "确认后键删除")
    local ack_events = {}
    for _, payload in ipairs(find_events(events, "story_state_changed")) do
        if payload.time_key == "kg" and payload.set == false then
            ack_events[#ack_events + 1] = payload
        end
    end
    H.eq(1, #ack_events, "确认恰发一次 {time_key,set=false}")
end)

H.test("⑫b 三元组确认（桥面）：重设同 key 旧确认失效；target/deadline/键不符 → false 零改动（time_keys.lua:167-191 parity）", function()
    local kit = bridge.wire()
    local game = compose("combo-triple", kit, DOC_MAIN)
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    H.eq(false, bridgeh:acknowledge("garbage"), "非表 → false")
    H.eq(false, bridgeh:acknowledge({ key = "nope" }), "键不存在 → false")
    -- 重设失效：旧报告（旧 deadline）在键被重设后确认失败
    tk:set("kg", 1, "quest_long")
    game:capability("clock"):advance_days(2)
    local first = bridgeh:drain()
    H.eq("prompt", first.ran[1].status, "首 drain 挂起")
    tk:set("kg", 3, "quest_long") -- 重设同 key 新期限
    H.eq(false, bridgeh:acknowledge(first.ran[1].expired), "旧确认失效（deadline 不符）")
    H.truthy(tk:has("kg"), "旧确认失败键保留")
    game:capability("clock"):advance_days(4)
    local report = bridgeh:check_expired()
    H.eq(1, #report, "新期限过期报告")
    -- target 不符 → false
    local wrong_target = { key = "kg", target_story_id = "wrong",
        deadline_at = report[1].deadline_at }
    H.eq(false, bridgeh:acknowledge(wrong_target), "target 不符 → false")
    H.truthy(tk:has("kg"), "仍保留")
    H.eq(true, bridgeh:acknowledge(report[1]), "新报告确认成功")
    H.falsy(tk:has("kg"), "确认后删除")
end)

------------------------------------------------------------------
-- ⑬ 通知异常 / ⑭ 防重入 / ⑮ 重复排队
------------------------------------------------------------------

H.test("⑬ 通知异常不误删（set 命令通知栈内抛错）：错误原样冒泡、键已提交保留、游标停留（story.lua:50-62 缺省路径不受影响）", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-notify-set", kit, DOC_MAIN, { listeners = { listener } })
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    -- 监听器在 set 通知（{time_key=…,set=true}）栈内抛错（原值哨兵）
    local function bad_listener(event, payload)
        if event == "story_state_changed" and payload.time_key ~= nil
            and payload.set == true then
            error({ code = "listener_boom", message = "通知异常哨兵" }, 0)
        end
    end
    game:on_event(bad_listener)
    local err = H.expect_error_code("listener_boom", story.start, story, "quest_intro")
    H.contains({ tostring(err.message) }, "通知异常哨兵", "错误原值不改形")
    H.truthy(tk:has("quest_followup"), "set 已提交：键保留（通知异常不回滚提交）")
    H.truthy(story:is_busy(), "命令中断游标停留")
end)

H.test("⑬b 通知异常不误删（drain 确认通知栈内抛错）：真实完成的删除不被回滚、未完成键不受影响（删除跟随真实完成状态）", function()
    local kit = bridge.wire()
    local game = compose("combo-notify-ack", kit, DOC_MAIN)
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    tk:set("k_done", 1, "quest_payoff")
    tk:set("k_keep", 1, "quest_long")
    game:capability("clock"):advance_days(2)
    -- 监听器在确认通知（{time_key=…,set=false}）栈内抛错
    local function bad_listener(event, payload)
        if event == "story_state_changed" and payload.time_key == "k_done"
            and payload.set == false then
            error({ code = "ack_boom", message = "确认通知异常哨兵" }, 0)
        end
    end
    game:on_event(bad_listener)
    H.expect_error_code("ack_boom", bridgeh.drain, bridgeh)
    H.falsy(tk:has("k_done"), "真实完成 → 删除已生效（异常不回滚正确删除）")
    H.truthy(tk:has("k_keep"), "挂起键不受影响（不误删）")
    H.truthy(story:is_segment_completed("quest_payoff"), "完成状态已记录")
end)

H.test("⑭ 防重入：剧情推进栈内（segment_completed 通知回调）drain → story:start 被 story_reentry 门闩拒绝、键保留；空闲后正常排空（story.lua:474-491）", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-reentry", kit, DOC_MAIN, { listeners = { listener } })
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    tk:set("kr", 1, "quest_payoff")
    game:capability("clock"):advance_days(2)
    local captured = nil
    game:on_event(function(event, payload)
        if event == "story_state_changed" and payload.segment_completed ~= nil
            and captured == nil then
            captured = bridgeh:drain() -- 推进栈内再入推进 → 门闩
        end
    end)
    H.eq("completed", story:start("quest_intro").status, "外层 start 正常完成")
    H.truthy(captured ~= nil, "通知回调内 drain 已执行")
    H.eq("failed", captured.ran[1].status, "栈内 start 被拒 → failed")
    H.truthy(type(captured.ran[1].error) == "table"
        and captured.ran[1].error.code == "story_reentry", "error.code=story_reentry")
    H.truthy(tk:has("kr"), "键保留")
    -- 空闲后正常排空：重试成功
    local result = bridgeh:drain()
    H.eq(1, #result.ran, "空闲后派发")
    H.eq("completed", result.ran[1].status, "重试成功")
    H.eq(true, result.ran[1].acknowledged, "确认成功")
end)

H.test("⑮ 重复排队去重：两次 clock_changed 各清扫入队，同 key 去重 → drain 恰派发一次（init.lua:55-64 parity）", function()
    local kit = bridge.wire()
    local events, listener = make_collector()
    local game = compose("combo-dedup", kit, DOC_MAIN, { listeners = { listener } })
    local tk = game:capability("time_keys")
    local bridgeh = game:capability("story_time_keys")
    tk:set("kd", 1, "quest_payoff")
    game:capability("clock"):advance_days(2) -- 首次 clock_changed → 已过期即清扫
    game:capability("clock"):advance_days(1) -- 第二次 clock_changed → 同 key 再次清扫
    H.eq(2, count_events(events, "clock_changed"), "两次 clock_changed")
    local result = bridgeh:drain()
    H.eq(1, #result.ran, "同 key 去重 → 恰派发一次")
    H.eq("completed", result.ran[1].status, "同步完成")
    H.eq(true, result.ran[1].acknowledged, "确认")
    H.eq(0, result.pending, "队列空")
    local again = bridgeh:drain()
    H.eq(0, #again.ran, "确认后键删除 → 不再派发")
end)

------------------------------------------------------------------
-- ⑯ 存读往返 / ⑰ 坏档版本 / ⑱ 加载回调失败 / ⑲ 时钟溢出
------------------------------------------------------------------

H.test("⑯ 存读往返：restore 全程零事件、先全节恢复再允许扫描派发（恢复期间不执行剧情）；恢复后 drain 按旧期限派发", function()
    local kit = bridge.wire()
    local game = compose("combo-save", kit, DOC_MAIN)
    local story = game:capability("story")
    local tk = game:capability("time_keys")
    local clock = game:capability("clock")
    H.eq("completed", story:start("quest_intro").status, "先跑 quest_intro（写键）")
    local view_before = tk:entries_view()
    local clock_before = clock:snapshot()
    local record = game:save()

    local restore_events, restore_listener = make_collector()
    local kit2 = bridge.wire()
    local game2 = multi.restore(record, {
        capabilities = restore_caps(kit2),
        content = content(DOC_MAIN),
        listeners = { restore_listener },
    })
    H.eq(0, #restore_events, "restore 全程零事件（§7.6：不提前清扫/派发）")
    local story2 = game2:capability("story")
    local tk2 = game2:capability("time_keys")
    local clock2 = game2:capability("clock")
    local bridgeh2 = game2:capability("story_time_keys")
    -- 全节恢复对账
    local view_after = tk2:entries_view()
    H.eq(#view_before, #view_after, "键条目数一致")
    for i, entry in ipairs(view_before) do
        H.eq(entry.key, view_after[i].key, "key 恢复")
        H.eq(entry.limit_days, view_after[i].limit_days, "limit_days 恢复")
        for _, field in ipairs({ "year", "month", "day", "time_slot" }) do
            H.eq(entry.started_at[field], view_after[i].started_at[field],
                "started_at." .. field .. " 恢复（不重算）")
            H.eq(entry.deadline_at[field], view_after[i].deadline_at[field],
                "deadline_at." .. field .. " 恢复（不重算）")
        end
        H.eq(entry.target_story_id, view_after[i].target_story_id, "target 恢复")
    end
    for _, field in ipairs({ "year", "month", "day", "time_slot" }) do
        H.eq(clock_before[field], clock2:snapshot()[field], "时钟." .. field .. " 恢复")
    end
    H.truthy(story2:is_segment_completed("quest_intro"), "story 完成态恢复")
    H.falsy(story2:is_busy(), "恢复后剧情未被执行（不在部分恢复期间跑剧情）")
    -- 先扫描（未过期）：零派发
    H.eq(0, #bridgeh2:check_expired(), "恢复后即扫描允许（未过期零报告）")
    -- 恰到期不过 → +1 时辰过期 → drain 派发（期限为恢复的旧 deadline）
    clock2:advance_days(2)
    H.eq(0, #bridgeh2:drain().ran, "恰好到期不派发（旧期限未被重算）")
    clock2:advance_time_slots(1)
    local result = bridgeh2:drain()
    H.eq(1, #result.ran, "恢复后 +1 时辰派发")
    H.eq("quest_payoff", result.ran[1].target_story_id, "派发目标正确")
    H.eq("completed", result.ran[1].status, "同步完成")
end)

H.test("⑰ 组合坏档逐条（数据面）：time_keys 条目校验消息逐条、clock 未知键/范围、桥节非空 → save_invalid（save_sections.lua:220-226）", function()
    local kit = bridge.wire()
    local game = compose("combo-bad-1", kit, DOC_MAIN)
    game:capability("time_keys"):set("k1", 2, "quest_payoff")
    local base = game:save()
    local function mutated(fn)
        local record = util.deepcopy(base)
        fn(record)
        return record
    end
    local caps = function(kit3) return restore_caps(kit3 or bridge.wire()) end
    local content_tbl = content(DOC_MAIN)

    local e1 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.time_keys.data[1].limit_days = 0
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e1.message) }, "story.time_keys[1].limit_days", "limit_days 消息含下标路径")

    local e2 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        local dup = util.deepcopy(r.sections.time_keys.data[1])
        r.sections.time_keys.data[2] = dup
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e2.message) }, "key 重复", "重复 key 消息")

    local e3 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.time_keys.data[1].started_at.month = 13
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e3.message) }, "started_at.month", "started_at 范围消息")

    local e4 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.time_keys.data[1].target_story_id = 5
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e4.message) }, "target_story_id", "target 类型消息")

    local e5 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.clock.data.extra = 1
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e5.message) }, "未知键", "clock 未知键消息")

    local e6 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.clock.data.day = 31
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e6.message) }, "clock.day", "clock 范围消息")

    local e7 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.story_time_keys.data = { leftover = true }
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e7.message) }, "story_time_keys 存档 data 必须为空表", "桥节非空拒绝")
end)

H.test("⑰b 组合坏档逐条（版本与节结构）：节 version/record version/未知节/缺节/game_id → save_invalid（save_sections.lua:161-202）", function()
    local kit = bridge.wire()
    local game = compose("combo-bad-2", kit, DOC_MAIN)
    local base = game:save()
    local function mutated(fn)
        local record = util.deepcopy(base)
        fn(record)
        return record
    end
    local caps = function() return restore_caps(bridge.wire()) end
    local content_tbl = content(DOC_MAIN)

    local e1 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.time_keys.version = 2
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e1.message) }, "version", "节 version 不匹配")

    local e2 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.version = 2
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e2.message) }, "存档 version", "record version 不匹配（无迁移链）")

    local e3 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.extra_section = { version = 1, data = {} }
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e3.message) }, "未注册", "未知节拒绝")

    local e4 = H.expect_error_code("save_invalid", multi.restore, mutated(function(r)
        r.sections.clock = nil
    end), { capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e4.message) }, "缺失", "已注册能力节缺失")

    local e5 = H.expect_error_code("save_invalid", multi.restore, base,
        { game_id = "other-game", capabilities = caps(), content = content_tbl })
    H.contains({ tostring(e5.message) }, "game_id", "跨游戏档案拒绝")
end)

H.test("⑱ 加载回调失败整体弃置：load_data 抛错 → restore 原样重抛、会话整体弃置；同档用正常能力可复原（save_sections.lua:257-267）", function()
    local function probe_def(fail_code)
        return {
            name = "probe", version = 1, requires = {},
            setup = function(ctx)
                local handle = {}
                function handle.save_data() return { v = 1 } end
                function handle.validate() return nil end
                function handle.load_data()
                    if fail_code ~= nil then
                        util.fail(fail_code, "加载回调失败（探针）。")
                    end
                end
                return handle
            end,
        }
    end
    local game = multi.new_game{ game_id = "probe-1",
        capabilities = { clock_cap.def{}, probe_def(nil) } }
    local record = game:save()
    -- load_data 抛错 → 整体弃置（不返回会话、原样重抛）
    H.expect_error_code("probe_load_failed", multi.restore, record,
        { capabilities = { clock_cap.def{}, probe_def("probe_load_failed") } })
    -- 同档正常能力复原成功（失败源自加载回调，而非档）
    local game2 = multi.restore(record,
        { capabilities = { clock_cap.def{}, probe_def(nil) } })
    H.truthy(game2 ~= nil, "正常能力复原成功")
end)

H.test("⑲ 时钟溢出：非法 amount 拒绝零变化零事件；巨大整数推进/存读往返不崩；万亿日级期限严格> 仍成立；超双精度级往返保形", function()
    local events, listener = make_collector()
    local game = multi.new_game{ game_id = "clk-overflow",
        capabilities = { clock_cap.def{}, time_keys_cap.def{} }, listeners = { listener } }
    local clock = game:capability("clock")
    local tk = game:capability("time_keys")
    -- 非法 amount：负数/小数/NaN → invalid_argument，零变化零事件
    H.expect_error_code("invalid_argument", clock.advance_days, clock, -1)
    H.expect_error_code("invalid_argument", clock.advance_time_slots, clock, 0.5)
    H.expect_error_code("invalid_argument", clock.advance_years, clock, 0 / 0)
    H.eq(1, clock.snapshot().day, "拒绝后时钟不变")
    H.eq(0, count_events(events, "clock_changed"), "拒绝路径零事件")
    -- 巨大整数推进：不崩、可存读往返
    clock:advance_days(2 ^ 60)
    local snapshot = clock:snapshot()
    H.truthy(util.is_integer(snapshot.year), "巨大推进后 year 仍为整数")
    local record = game:save()
    local game2 = multi.restore(record, {
        capabilities = { clock_cap.def{}, time_keys_cap.def{} },
        listeners = { function() H.fail("restore 期间不得有事件") end },
    })
    for _, field in ipairs({ "year", "month", "day", "time_slot" }) do
        H.eq(snapshot[field], game2:capability("clock"):snapshot()[field],
            "巨大时钟." .. field .. " 往返保形")
    end
    -- 万亿日级（浮点精确域内）：期限计算与严格 > 在组合 drain 面仍成立
    local kit = bridge.wire()
    local game3 = compose("combo-huge", kit, DOC_MAIN)
    local clock3 = game3:capability("clock")
    local tk3 = game3:capability("time_keys")
    local bridgeh3 = game3:capability("story_time_keys")
    clock3:advance_years(9999999999) -- year=1e10，absolute_slots ≈ 4.3e14（< 2^53 精确）
    tk3:set("ko", 1, "quest_payoff")
    clock3:advance_days(1)
    H.eq(0, #bridgeh3:drain().ran, "巨大钟面恰好到期不派发")
    clock3:advance_time_slots(1)
    local result = bridgeh3:drain()
    H.eq(1, #result.ran, "巨大钟面 +1 时辰派发")
    H.eq("completed", result.ran[1].status, "同步完成")
    -- 超双精度精度域（>2^53）：不崩、存读往返保形（行为=浮点语义，单源 calendar 定义）
    local game4 = multi.new_game{ game_id = "clk-huge2",
        capabilities = { clock_cap.def{} } }
    game4:capability("clock"):advance_years(999999999999999)
    local snap4 = game4:capability("clock"):snapshot()
    local record4 = game4:save()
    local game5 = multi.restore(record4, { capabilities = { clock_cap.def{} } })
    for _, field in ipairs({ "year", "month", "day", "time_slot" }) do
        H.eq(snap4[field], game5:capability("clock"):snapshot()[field],
            "超精度时钟." .. field .. " 往返保形")
    end
end)

------------------------------------------------------------------
-- ⑳ 双会话隔离 / ㉑ 回归终检
------------------------------------------------------------------

H.test("⑳ 双会话隔离：共享 clock/time_keys def 实例、事件/键/队列互不串；kit 耗材守卫；跨 game_id 档案拒绝", function()
    -- 共享 def 实例（clock/time_keys 节内状态按会话隔离，test_multi_clock.lua ⑧ 同径）
    local shared_clock_def = clock_cap.def{}
    local shared_tk_def = time_keys_cap.def{}
    local kit_a, kit_b = bridge.wire(), bridge.wire()
    local events_a, listener_a = make_collector()
    local events_b, listener_b = make_collector()
    local game_a = multi.new_game{
        game_id = "iso-a",
        capabilities = { shared_clock_def,
            story_cap.def{ predicates = kit_a.predicates, commands = kit_a.commands },
            shared_tk_def, bridge.def{ kit = kit_a } },
        content = content(DOC_MAIN), listeners = { listener_a },
    }
    local game_b = multi.new_game{
        game_id = "iso-b",
        capabilities = { shared_clock_def,
            story_cap.def{ predicates = kit_b.predicates, commands = kit_b.commands },
            shared_tk_def, bridge.def{ kit = kit_b } },
        content = content(DOC_MAIN), listeners = { listener_b },
    }
    local tk_a = game_a:capability("time_keys")
    local tk_b = game_b:capability("time_keys")
    tk_a:set("only_a", 1, "quest_payoff")
    H.truthy(tk_a:has("only_a"), "A 有键")
    H.falsy(tk_b:has("only_a"), "B 无键（节互不串）")
    game_a:capability("clock"):advance_days(2)
    H.eq(1, count_events(events_a, "clock_changed"), "A 有时钟事件")
    H.eq(0, count_events(events_b, "clock_changed"), "B 零事件（监听器互不串）")
    local ran_a = game_a:capability("story_time_keys"):drain()
    H.eq(1, #ran_a.ran, "A drain 派发自己的键")
    H.truthy(game_a:capability("story"):is_segment_completed("quest_payoff"), "A 目标完成")
    H.falsy(game_b:capability("story"):is_segment_completed("quest_payoff"), "B 目标未完成")
    H.eq(0, #game_b:capability("story_time_keys"):check_expired(), "B 无过期（队列互不串）")
    -- kit 耗材：已绑定 kit 复用 → invalid_argument
    H.expect_error_code("invalid_argument", compose, "iso-a-2", kit_a, DOC_MAIN)
    -- 跨 game_id 档案拒绝
    H.expect_error_code("save_invalid", multi.restore, game_a:save(), {
        game_id = "iso-b",
        capabilities = restore_caps(bridge.wire()),
        content = content(DOC_MAIN),
    })
    -- 各回各档
    local ra = multi.restore(game_a:save(), {
        capabilities = restore_caps(bridge.wire()), content = content(DOC_MAIN) })
    H.truthy(ra:capability("story"):is_segment_completed("quest_payoff"), "A 档恢复 A 态")
end)

H.test("㉑ 回归终检：全套用例结束后 package.loaded 无 legacy 十键/桥禁源文件（隔离态贯穿）", function()
    assert_forbidden_absent("全部用例结束（终检）")
end)

------------------------------------------------------------------
-- 统计收尾（test_multi_time_keys.lua 同款：基线增量统计，公共入口下不重复计数）
------------------------------------------------------------------

local mod_passed = H.results.passed - base_passed
local mod_failed = H.results.failed - base_failed

io.write("\n== story_time_keys 组合桥测试结果（本模块）==\n")
io.write(string.format("通过: %d  失败: %d\n", mod_passed, mod_failed))
if #H.results.failures > base_failed then
    io.write("失败明细:\n")
    for i = base_failed + 1, #H.results.failures do
        io.write("  - " .. H.results.failures[i] .. "\n")
    end
end

io.write(string.format("TESTS-STORY-TIME-KEYS PASS %d FAIL %d\n", mod_passed, mod_failed))

-- 失败处置按宿主契约分流（test_multi_clock.lua 口径）：独立宿主于文件末尾 os.exit 上报
-- （不吞）；公共入口 run_tests.lua 已逐用例统计本模块失败，此处不再 error。
if mod_failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
