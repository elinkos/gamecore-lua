-- tests/test_multi_world_events.lua -- 可选世界事件引擎能力专项（合同
-- .zcode/world-events-contract.md §3.2-§3.6/§4.2/§6/§7，任务 B）。
-- 不接 run_tests.lua（§5.1 接线归集成者）；独立经 lupa 单文件定向运行，文件尾输出
-- TESTS-MULTI-WORLD-EVENTS 汇总行（收尾协议同 test_multi_clock.lua）。
--
-- 并行期说明：依赖任务 A 的 kernel/multi/world_random（§3.1 冻结面）。真实模块已落盘时
-- 直接 require 互证使用（集成期 A→B 编译序，§5.1）；未落盘（并行期）注入夹具级 stub
-- （按 §3.1 面逐函数实现，含 §1.8 确定性哈希公式与两条手工推导固定向量），可独立实跑。
-- 文件收尾移除 stub 注入与其装配的 world_events 实例，不污染 run_tests.lua 单运行时中
-- 后续测试文件（真实 world_random 互证归最终集成者 §4.2；本文件全程不读写任务 A 的文件）。
--
-- 用例组（§4.2 清单全覆盖）：
--   ① 静态守卫与加载隔离（require 白名单恰两项/禁动态执行与 os、io、协程通道/零时钟耦合
--      标记/FORBIDDEN_LEGACY 十键守卫（test_multi_clock.lua:50-63 式）/multi 兄弟模块零加载）
--   ② def options 矩阵（nil/空表/{random=表}/未知键/非表/非表 random；def 形状与 requires={}）
--   ③ 内容包坏例全矩阵（§1.10：包级/id/name/trigger/weight/once/cooldown/condition/
--      条件表达式 type 白名单含 traitany、lifeattribute 拒绝/op/空列表/列表重复/未知键/
--      分支 when/target_event_id/分支目标缺失/效果零 delta/未迁移效果键拒绝）+ 正向对照
--      （trim 语义/类型与算符归一/weight 缺省）
--   ④ 资格四闸含边界（once/冷却 now-last<cooldown 双侧边界/max_occurrences/required_flag/
--      min_age/max_age 缺省 0/999 与双侧边界/weight 0/全零权重）
--   ⑤ 权重抽取与确定性序列（累计线性选区/roll=0 边界/weight 缺省 100 实证/固定种子序列
--      与 §1.8 公式逐点重推互证/计数器推进）
--   ⑥ include/exclude 与 attribute 条件、set_attributes 效果、缺省 0、get/负 delta
--   ⑦ 分支链级联（首条件命中/按序首个/once&&seen 终止不报错/三级级联各发一次/
--      when=never 不级联/attributes 仅根事件口径）
--   ⑧ trigger_required 绕过全部资格（once/冷却/max/flag/weight0）+ unknown_event/入参校验
--   ⑨ 无合格事件 → nil（未知 trigger/全被闸/空池）且零发布
--   ⑩ 恰一次发布（§2.5 载荷形状）与查询面/save/validate/load 零发布
--   ⑪ now 解耦（无 clock 会话可跑；与 clock 同装配零耦合动态证明；set_now 校验）
--   ⑫ 空池会话存读往返（content=nil/{}/world_events=nil）
--   ⑬ 存读往返精确保留（§3.3 重放确定性：直跑 vs 存档断点续跑逐值一致；multi.save/restore
--      组包往返、节形状、全查询面深比对、恢复后同序列续接）
--   ⑭ 坏档逐条（validate 矩阵/restore 层 save_invalid/load_data 直调与 seed 兜底）
--   ⑮ 双会话隔离与 requires={} 无依赖性（跨 game_id 拒绝/池与会话态互不串）
--   ⑯ handle 冻结面完整十一函数/节机制与 session_state.section_data 同源/点冒号调用/
--      context 与查询面入参校验
--
-- 共享 Lua 状态说明（test_multi_clock.lua 同口径）：既有 legacy 测试可能已把被禁模块
-- 载入 package.loaded，隔离断言采用"清缓存 → 重新加载新入口 → 断言被禁键仍为 nil"。

local H = require("tests.helpers")
local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local multi = require("kernel.multi.game")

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
-- world_random 夹具级 stub（§3.1 冻结面；真实 world_random 互证归集成者）
------------------------------------------------------------------

-- §1.8 确定性哈希（NextRandomValue EventDefinitions.cs:177-187）：
--   value=seed*16777619 ^ action_seq；value*=16777619 ^ total；value mod bound。
-- Lua 5.1 无位运算：16 位高低半字分块乘法（防 2^53 失真）+ 逐位 xor。
-- 手工固定向量（按 §1.8 逐步演算）：hash(1,0,0,1000000)=696617；hash(1,1,0,1000000)=918998。
local function make_world_random_stub()
    local TWO32 = 4294967296
    local MUL = 16777619

    local function mul32(a, b)
        local a_hi = math.floor(a / 65536)
        local a_lo = a % 65536
        local b_hi = math.floor(b / 65536)
        local b_lo = b % 65536
        local cross1 = (a_hi * b_lo) % 65536 * 65536
        local cross2 = (a_lo * b_hi) % 65536 * 65536
        local low = a_lo * b_lo
        return (cross1 + cross2 + low) % TWO32
    end

    local function xor32(a, b)
        local out, bit = 0, 1
        for _ = 1, 32 do
            local abit = a % 2
            local bbit = b % 2
            if abit ~= bbit then
                out = out + bit
            end
            a = (a - abit) / 2
            b = (b - bbit) / 2
            bit = bit * 2
        end
        return out
    end

    local stub = {}

    function stub.hash(seed, action_seq, total, bound)
        for _, item in ipairs({ { "seed", seed }, { "action_seq", action_seq }, { "total", total } }) do
            if not util.is_integer(item[2]) or item[2] < 0 then
                util.fail("invalid_argument", "hash 的 " .. item[1] .. " 必须是非负整数，实际 "
                    .. tostring(item[2]) .. "。")
            end
        end
        if not util.is_integer(bound) or bound <= 0 then
            util.fail("invalid_argument", "hash 的 bound 必须是正整数，实际 " .. tostring(bound) .. "。")
        end
        local value = seed % TWO32
        value = xor32(mul32(value, MUL), action_seq % TWO32)
        value = xor32(mul32(value, MUL), total % TWO32)
        return value % bound
    end

    function stub.ensure_seed(state, random)
        if type(random) ~= "table" or type(random.next_int) ~= "function" then
            util.fail("invalid_argument", "ensure_seed 需要 random 表且 next_int 为函数，实际 "
                .. tostring(random) .. "。")
        end
        if state.seed == 0 then
            state.seed = random.next_int(1, 2147483647) -- 1 起步（§1.8）
        end
    end

    function stub.restore_seed(state, random)
        local seed = state.seed
        if type(seed) ~= "number" or math.floor(seed) ~= seed or seed <= 0 then
            state.seed = 0 -- 视同未播种（EventDefinitions.cs:136-138 口径）
            stub.ensure_seed(state, random)
        end
    end

    function stub.system_random()
        math.randomseed(os.time())
        return {
            next_int = function(min, max)
                return math.random(min, max)
            end,
        }
    end

    return stub
end

-- 任务 A 冻结面装配（§3.1）：真实 world_random 可用即互证使用；未落盘则注入 stub。
local WORLD_RANDOM_STUB = package.loaded["kernel.multi.world_random"]
if WORLD_RANDOM_STUB == nil then
    local ok_loaded, mod = pcall(require, "kernel.multi.world_random")
    if ok_loaded and type(mod) == "table" then
        WORLD_RANDOM_STUB = mod -- 集成期：真实模块（互证）
    end
end
local USING_STUB = false
if WORLD_RANDOM_STUB == nil then
    USING_STUB = true -- 并行期：A 未落盘，夹具级替身
    WORLD_RANDOM_STUB = make_world_random_stub()
    package.loaded["kernel.multi.world_random"] = WORLD_RANDOM_STUB
end

local world_events = require("kernel.multi.world_events")

------------------------------------------------------------------
-- 静态守卫与断言工具（test_multi_clock.lua:50-99 同口径）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
local MULTI_SIBLINGS = {
    "kernel.multi.capability", "kernel.multi.game",
    "kernel.multi.save_sections", "kernel.multi.session_state",
    "kernel.multi.clock", "kernel.common.calendar",
}
local WORLD_EVENTS_REQUIRE_WHITELIST = { "kernel.util", "kernel.multi.world_random" }

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_SIBLINGS) do package.loaded[name] = nil end
    package.loaded["kernel.multi.world_events"] = nil
    package.loaded["kernel.util"] = nil
    if USING_STUB then
        package.loaded["kernel.multi.world_random"] = WORLD_RANDOM_STUB -- 夹具替身保持注入
    else
        package.loaded["kernel.multi.world_random"] = nil -- 真实模块交由 require 重载
    end
end

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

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

-- 去行注释后的源码（静态通道扫描只看代码，不看注释）。
local function strip_comments(src)
    local lines = {}
    for line in string.gmatch(src .. "\n", "(.-)\n") do
        local text = line
        local cut = string.find(text, "--", 1, true)
        if cut then
            text = string.sub(text, 1, cut - 1)
        end
        lines[#lines + 1] = text
    end
    return table.concat(lines, "\n")
end

local function assert_no_dynamic_exec(src, where)
    for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute",
        "os.time", "coroutine", "clock_changed", "package.loaded" }) do
        if src:find(banned, 1, true) then
            H.fail(where .. "：源码含禁用通道 " .. banned)
        end
    end
end

local function assert_msg(err, sub, where)
    H.truthy(type(err) == "table" and type(err.message) == "string"
        and string.find(err.message, sub, 1, true) ~= nil,
        where .. "：错误消息应含「" .. sub .. "」，实际 "
            .. tostring(type(err) == "table" and err.message or err))
end

local function count_keys(t)
    local n = 0
    for _ in pairs(t) do
        n = n + 1
    end
    return n
end

local function deep_eq(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then
        return a == b
    end
    local n = 0
    for k, v in pairs(a) do
        if not deep_eq(v, b[k]) then
            return false
        end
        n = n + 1
    end
    for _ in pairs(b) do
        n = n - 1
    end
    return n == 0
end

------------------------------------------------------------------
-- 内容包/会话夹具
------------------------------------------------------------------

-- 内容表：ctx.content.world_events 为内容包（§3.2；包内 format/version/events，§1.10）。
local function pkg(events)
    return { world_events = { format = "world_events.v1", version = 1, events = events } }
end

local function ev(id, extra)
    local event = { id = id, name = "名" .. id, description = "述" .. id, trigger = "t1", weight = 1 }
    for k, v in pairs(extra or {}) do
        event[k] = v
    end
    return event
end

-- 固定随机源：next_int 依序返回预置值，并记录调用次数（§3.1 注入源口径）。
local function fixed_random(values)
    local queue = {}
    for _, v in ipairs(values or {}) do
        queue[#queue + 1] = v
    end
    local calls = 0
    return {
        next_int = function(min, max)
            calls = calls + 1
            local v = table.remove(queue, 1)
            if v == nil then
                H.fail("固定随机源已耗尽（min=" .. tostring(min) .. " max=" .. tostring(max) .. "）")
            end
            return v
        end,
        count = function()
            return calls
        end,
    }
end

-- 手工最小会话（不经 game.lua）：直驱 setup 产物 handle 的点号调用约定
-- （save_sections.lua:127/221/253 同形），用于 save_data/validate/load_data 直测。
local function fresh_session(content, random_source)
    local state = session_state.new()
    local options = random_source ~= nil and { random = random_source } or nil
    local def = world_events.def(options)
    local handle = def.setup({
        state = state,
        content = content,
        log = { info = function() end, warn = function() end, error = function() end },
        capability = function()
            error({ code = "unknown_capability", message = "world_events 无依赖，不应被调用" })
        end,
    })
    return state, handle, def
end

local function fresh_session_listening(content, random_source)
    local state, handle, def = fresh_session(content, random_source)
    local events = {}
    session_state.on_event(state, function(name, payload)
        events[#events + 1] = { name = name, payload = payload }
    end)
    return state, handle, events
end

-- §3.3 节数据字面量（缺省全零空态）。
local function make_data(overrides)
    local data = {
        seed = 0, total = 0, action_seq = 0, now = 0,
        seen = {}, counts = {}, last_days = {}, attributes = {},
    }
    for k, v in pairs(overrides or {}) do
        data[k] = v
    end
    return data
end

-- 以指定节数据开局（load_data 直调；正整数 seed 不触发兜底，状态完全确定）。
local function session_with_data(content, data_overrides)
    local state, handle = fresh_session(content)
    handle.load_data(state, make_data(data_overrides))
    return state, handle
end

local function assert_payload(payload, event_id, trigger, name, via_branch, where)
    H.truthy(type(payload) == "table", where .. "：载荷应为表")
    H.eq(5, count_keys(payload), where .. "：载荷恰五键（§2.5）")
    H.eq(event_id, payload.event_id, where .. ".event_id")
    H.eq(trigger, payload.trigger, where .. ".trigger")
    H.eq(name, payload.name, where .. ".name")
    H.truthy(type(payload.description) == "string" and payload.description ~= "",
        where .. ".description 非空字符串")
    H.eq(via_branch, payload.via_branch, where .. ".via_branch")
end

local function assert_invalid_argument(fn, ...)
    return H.expect_error_code("invalid_argument", fn, ...)
end

local function rich_content()
    return pkg({
        ev("w1", { trigger = "t1", weight = 1, effects = { set_attributes = { karma = 2 } } }),
        ev("w2", { trigger = "t1", weight = 1, effects = { set_attributes = { karma = -1 } } }),
        ev("w3", { trigger = "t1", weight = 2 }),
        ev("forced", { trigger = "t9", weight = 0, effects = { set_attributes = { karma = -1 } } }),
    })
end

------------------------------------------------------------------
-- ① 静态守卫与加载隔离
------------------------------------------------------------------

H.test("①a 静态守卫：require 白名单恰两项/禁动态执行与 os、io、协程通道/零时钟耦合标记", function()
    local src = read_source("kernel/multi/world_events.lua")
    scan_requires(src, WORLD_EVENTS_REQUIRE_WHITELIST, "kernel/multi/world_events.lua")
    local found = {}
    for mod in src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        found[mod] = true
    end
    for _, allowed in ipairs(WORLD_EVENTS_REQUIRE_WHITELIST) do
        H.truthy(found[allowed] == true, "kernel/multi/world_events.lua 缺冻结依赖 " .. allowed)
    end
    H.eq(#WORLD_EVENTS_REQUIRE_WHITELIST, count_keys(found),
        "require 白名单恰两项（§3.2）：util/world_random，不多不少")
    assert_no_dynamic_exec(strip_comments(src), "kernel/multi/world_events.lua")

    -- 节取用/发布按 session_state.lua:25-29/32-40 同语义内联（§3.2 白名单不含 session_state）：
    -- 代码不得出现对 multi 兄弟模块的任何引用。
    local stripped = strip_comments(src)
    for _, banned in ipairs({ "session_state", "save_sections", "capability", "kernel.multi.game" }) do
        if stripped:find(banned, 1, true) then
            H.fail("kernel/multi/world_events.lua 代码出现白名单外依赖 " .. banned)
        end
    end
end)

H.test("①b 清缓存重载 kernel.multi.world_events：new_game/trigger/save/restore 全程无 legacy 十键", function()
    clear_cache()
    local fresh = require("kernel.multi.world_events")
    H.truthy(type(fresh) == "table" and type(fresh.def) == "function",
        "require kernel.multi.world_events 应返回带 def 的能力表")
    assert_forbidden_absent("加载 world_events 能力之后")
    -- 白名单恰两项的动态证据：multi 兄弟模块未被连带加载（§3.2/§6.1）
    for _, name in ipairs(MULTI_SIBLINGS) do
        if package.loaded[name] ~= nil then
            H.fail("加载 world_events 连带加载了白名单外模块 " .. name)
        end
    end

    local fresh_multi = require("kernel.multi.game")
    local game = fresh_multi.new_game{
        game_id = "iso-world-events",
        capabilities = { fresh.def{ random = fixed_random{ 42 } } },
        content = pkg({ ev("solo", { trigger = "t1" }) }),
    }
    assert_forbidden_absent("new_game 之后")
    local result = game:capability("world_events"):try_trigger("t1")
    H.eq("solo", result.event.id, "触发命中")
    assert_forbidden_absent("try_trigger 之后")
    local record = game:save()
    assert_forbidden_absent("save 之后")
    local game2 = fresh_multi.restore(record, { capabilities = { fresh.def{} } })
    assert_forbidden_absent("restore 之后")
    H.truthy(game2:capability("world_events"):has_seen("solo"), "restore 后 seen 精确保留")
    H.eq(42, game2:capability("world_events"):save_data().seed, "seed 精确保留")
end)

------------------------------------------------------------------
-- ② def options 矩阵（§3.2）
------------------------------------------------------------------

H.test("② def 形状与 options 矩阵：nil/空表/{random=表} 通过；未知键/非表/非表 random 拒绝", function()
    local def = world_events.def()
    H.eq("world_events", def.name, "能力名")
    H.eq(1, def.version, "版本")
    H.eq(0, #def.requires, "requires 为空数组（§3.2 可独立运行）")
    H.eq(nil, def.requires[1], "requires 不含任何依赖（不依赖 clock，§4.2）")
    H.truthy(type(def.setup) == "function", "setup 为函数")

    local def_nil = world_events.def(nil)
    H.eq("world_events", def_nil.name, "def(nil) 通过")
    local def_empty = world_events.def{}
    H.eq("world_events", def_empty.name, "def({}) 通过")
    local def_rand = world_events.def{ random = fixed_random{ 1 } }
    H.eq("world_events", def_rand.name, "def({random=源}) 通过")
    local def_rand_nil = world_events.def{ random = nil }
    H.eq("world_events", def_rand_nil.name, "def({random=nil}) 通过")
    H.truthy(def ~= world_events.def(), "def() 每次返回独立 def 表（多会话各用各的）")

    assert_msg(assert_invalid_argument(world_events.def, "x"), "options", "def(字符串)")
    assert_msg(assert_invalid_argument(world_events.def, 7), "options", "def(数字)")
    assert_msg(assert_invalid_argument(world_events.def, false), "options", "def(布尔)")
    assert_msg(assert_invalid_argument(world_events.def, { seed = 1 }), "random", "def(未知键 seed)")
    assert_msg(assert_invalid_argument(world_events.def, { random = fixed_random{ 1 }, extra = 1 }),
        "未知键", "def(random+未知键)")
    assert_msg(assert_invalid_argument(world_events.def, { random = "sys" }), "random", "def(random=串)")
    assert_msg(assert_invalid_argument(world_events.def, { random = 5 }), "random", "def(random=数)")
    assert_msg(assert_invalid_argument(world_events.def, { random = false }), "random", "def(random=布尔)")

    -- random 为缺 next_int 的表：def 放行，setup 期经 §3.1 ensure_seed 校验拒绝
    local bad_def = world_events.def{ random = {} }
    local ok, err = pcall(bad_def.setup, {
        state = session_state.new(), content = nil,
        log = { info = function() end, warn = function() end, error = function() end },
        capability = function() end,
    })
    H.truthy(not ok and type(err) == "table" and err.code == "invalid_argument",
        "缺 next_int 的随机源在 setup 期 fail(invalid_argument)（§3.1）")
end)

------------------------------------------------------------------
-- ③ 内容包坏例全矩阵（§1.10）
------------------------------------------------------------------

H.test("③a 内容包坏例（包级/事件字段级）+ 正向对照", function()
    local state, handle = fresh_session(pkg({ ev("ok1"), ev("ok2", { trigger = "t2" }) }), fixed_random{ 7 })
    H.truthy(handle.try_trigger("t1") ~= nil, "合法包可装配可触发")

    local function bad(case_name, mutate)
        local content = pkg({ ev("ok1"), ev("ok2", { trigger = "t2" }) })
        mutate(content.world_events)
        local ok, err = pcall(fresh_session, content)
        H.truthy(not ok, case_name .. "：应装配失败")
        H.truthy(type(err) == "table" and err.code == "invalid_argument",
            case_name .. "：应 invalid_argument，实际 "
                .. tostring(type(err) == "table" and err.code or err))
        return err
    end

    -- 包级（WorldEventJsonLoader.cs:49-67）
    local ok_non_table, err_non_table = pcall(fresh_session, { world_events = "x" })
    H.truthy(not ok_non_table and err_non_table.code == "invalid_argument", "包非表 → invalid_argument")
    local ok_bad_content, err_bad_content = pcall(fresh_session, "x")
    H.truthy(not ok_bad_content and err_bad_content.code == "invalid_argument", "content 非表 → invalid_argument")
    local ok_nil_content, err_nil_content = pcall(fresh_session, nil)
    H.truthy(ok_nil_content, "content=nil → 空池合法")
    bad("format 缺失", function(p) p.format = nil end)
    bad("format 错误", function(p) p.format = "world_events.v2" end)
    bad("version 缺失", function(p) p.version = nil end)
    bad("version=2", function(p) p.version = 2 end)
    bad("version 非整数", function(p) p.version = 1.5 end)
    bad("version 串", function(p) p.version = "1" end)
    bad("events 缺失", function(p) p.events = nil end)
    bad("events 空数组", function(p) p.events = {} end)
    bad("events 非数组", function(p) p.events = "x" end)
    bad("events 条目非表", function(p) p.events = { 1 } end)
    bad("包未知键", function(p) p.source = "x" end)

    -- 事件字段级（:21-43/:85-94）
    bad("id 缺失", function(p) p.events[1].id = nil end)
    bad("id 空白", function(p) p.events[1].id = "  " end)
    bad("name 空", function(p) p.events[1].name = "" end)
    bad("description 缺失", function(p) p.events[1].description = nil end)
    bad("trigger 空白", function(p) p.events[1].trigger = "  " end)
    bad("weight 负", function(p) p.events[1].weight = -1 end)
    bad("weight 非整数", function(p) p.events[1].weight = 1.5 end)
    bad("weight 串", function(p) p.events[1].weight = "3" end)
    bad("once 非布尔", function(p) p.events[1].once = 1 end)
    bad("cooldown 负", function(p) p.events[1].cooldown = -1 end)
    bad("cooldown 非整数", function(p) p.events[1].cooldown = 1.5 end)
    bad("max_occurrences 负", function(p) p.events[1].max_occurrences = -2 end)
    bad("category 非串", function(p) p.events[1].category = 5 end)
    bad("post_description 非串", function(p) p.events[1].post_description = 7 end)
    bad("source_id 非串", function(p) p.events[1].source_id = 8 end)
    bad("事件未知键", function(p) p.events[1].unknown = 1 end)
    bad("id 重复", function(p) p.events[2].id = "ok1" end)

    -- 资格 condition（§1.4 结构）
    bad("condition 非表", function(p) p.events[1].condition = "x" end)
    bad("condition 未知键", function(p) p.events[1].condition = { required_flag = "a", stat_min = 1 } end)
    bad("required_flag 非串", function(p) p.events[1].condition = { required_flag = 7 } end)
    bad("required_flag 空", function(p) p.events[1].condition = { required_flag = "" } end)
    bad("min_age 非整数", function(p) p.events[1].condition = { min_age = "5" } end)
    bad("min_age 负", function(p) p.events[1].condition = { min_age = -1 } end)
    bad("max_age 负", function(p) p.events[1].condition = { max_age = -1 } end)

    assert_msg(bad("id 重复（消息含 id）", function(p) p.events[2].id = "ok1" end), "ok1", "重复 id 消息")
end)

H.test("③b 条件表达式坏例（type 白名单/traitany 与 lifeattribute 拒绝/op/空列表/重复/未知键）", function()
    local function bad(case_name, expr, field)
        field = field or "include"
        local package = pkg({ ev("ok1", { [field] = expr }) })
        local ok, err = pcall(fresh_session, package)
        H.truthy(not ok, case_name .. "：应装配失败")
        H.truthy(type(err) == "table" and err.code == "invalid_argument",
            case_name .. "：应 invalid_argument，实际 "
                .. tostring(type(err) == "table" and err.code or err))
        return err
    end

    bad("include 非表", "x")
    bad("include 空", {})
    bad("type 缺失", { attribute_id = "k" })
    bad("type 空白", { type = "  " })
    bad("未知 type", { type = "magic" })
    bad("traitany 拒绝（未迁移，§2.3）", { type = "trait_any", trait_ids = { "t" } })
    bad("lifeattribute 拒绝（Lua 侧更名 attribute）", { type = "life_attribute", attribute_id = "k", op = "lt", value = 1 })
    bad("all 空 conditions", { type = "all", conditions = {} })
    bad("all 缺 conditions", { type = "all" })
    bad("all conditions 非数组", { type = "all", conditions = "x" })
    bad("all 子条件非法", { type = "all", conditions = { { type = "magic" } } })
    bad("all 未知键", { type = "all", conditions = { { type = "always" } }, extra = 1 })
    bad("any 空 conditions", { type = "any", conditions = {} })
    bad("not 缺 condition", { type = "not" })
    bad("not condition=nil", { type = "not", condition = nil })
    bad("not 子条件非法", { type = "not", condition = { type = "magic" } })
    bad("attribute 缺 attribute_id", { type = "attribute", op = "lt", value = 1 })
    bad("attribute attribute_id 空白", { type = "attribute", attribute_id = " ", op = "lt", value = 1 })
    bad("attribute 缺 op", { type = "attribute", attribute_id = "k", value = 1 })
    bad("attribute op 非法", { type = "attribute", attribute_id = "k", op = "=~", value = 1 })
    bad("attribute 缺 value", { type = "attribute", attribute_id = "k", op = "lt" })
    bad("attribute value 非整数", { type = "attribute", attribute_id = "k", op = "lt", value = 1.5 })
    bad("attribute value 串", { type = "attribute", attribute_id = "k", op = "lt", value = "1" })
    bad("attribute 未知键", { type = "attribute", attribute_id = "k", op = "lt", value = 1, extra = 2 })
    bad("event_seen_any 缺 event_ids", { type = "event_seen_any" })
    bad("event_seen_any 空列表", { type = "event_seen_any", event_ids = {} })
    bad("event_seen_any 列表含空白", { type = "event_seen_any", event_ids = { "a", "  " } })
    bad("event_seen_any 列表重复", { type = "event_seen_any", event_ids = { "a", "a" } })
    bad("event_seen_any 条目非串", { type = "event_seen_any", event_ids = { "a", 5 } })
    bad("event_seen_any 未知键", { type = "event_seen_any", event_ids = { "a" }, extra = 1 })
    bad("exclude 路径同样校验", { type = "magic" }, "exclude")

    -- 正向对照：归一化（NormalizeToken :310-313）与 trim 语义
    do
        local s, h = session_with_data(pkg({
            ev("n1", { trigger = " t1 ", include = { type = " Event_Seen_Any ", event_ids = { " n2 " } } }),
            ev(" n2 ", { trigger = "t2" }),
        }), { seed = 301 })
        H.eq(nil, h.try_trigger("t1"), "n2 未 seen → n1 拒绝（类型归一 event_seen_any 生效）")
        H.truthy(h.try_trigger("t2") ~= nil, "trim 后 id 可触发")
        H.truthy(h.try_trigger("t1") ~= nil, "归一类型与 trim 生效后通过")
        H.truthy(h.has_seen("n2"), "id trim 后按归一名登记")
    end
    do
        local s, h = session_with_data(pkg({
            ev("m1", { trigger = "a", include = { type = "ALL", conditions = {
                { type = "Always" },
                { type = "attribute", attribute_id = "k", op = " <= ", value = 5 } } } }),
        }), { seed = 302 })
        H.truthy(h.try_trigger("a") ~= nil, "大写类型与带空白 op 别名归一通过（缺省属性 0 <= 5）")
    end
end)

H.test("③c 分支与效果坏例（when 必填/目标非空/目标缺失/零 delta/未迁移效果键拒绝）+ 空合法", function()
    local function bad(case_name, mutate)
        local content = pkg({ ev("ok1"), ev("ok2", { trigger = "t2" }) })
        mutate(content.world_events)
        local ok, err = pcall(fresh_session, content)
        H.truthy(not ok, case_name .. "：应装配失败")
        H.truthy(type(err) == "table" and err.code == "invalid_argument",
            case_name .. "：应 invalid_argument，实际 "
                .. tostring(type(err) == "table" and err.code or err))
        return err
    end

    -- 分支（BuildBranches :159-181 / ValidateBranchTargets :276-295）
    bad("branches 非数组", function(p) p.events[1].branches = "x" end)
    bad("branches 条目非表", function(p) p.events[1].branches = { 1 } end)
    bad("branch 缺 when", function(p) p.events[1].branches = { { target_event_id = "ok2" } } end)
    bad("branch when=nil", function(p) p.events[1].branches = { { when = nil, target_event_id = "ok2" } } end)
    bad("branch when 非法", function(p) p.events[1].branches = { { when = { type = "magic" }, target_event_id = "ok2" } } end)
    bad("branch 缺 target_event_id", function(p) p.events[1].branches = { { when = { type = "always" } } } end)
    bad("branch target 空白", function(p) p.events[1].branches = { { when = { type = "always" }, target_event_id = " " } } end)
    bad("branch 未知键", function(p) p.events[1].branches = { { when = { type = "always" }, target = "ok2" } } end)
    bad("分支目标缺失", function(p) p.events[1].branches = { { when = { type = "always" }, target_event_id = "ghost" } } end)

    -- 效果（BuildEffect :96-130 / BuildDeltaMap :132-157；最小集 set_attributes §2.2）
    bad("effects 非表", function(p) p.events[1].effects = "x" end)
    bad("effects 未迁移键 stats 拒绝", function(p) p.events[1].effects = { stats = { a = 1 } } end)
    bad("effects 未迁移键 set_flag 拒绝", function(p) p.events[1].effects = { set_flag = "f" } end)
    bad("set_attributes 非表", function(p) p.events[1].effects = { set_attributes = "x" } end)
    bad("零 delta 拒绝", function(p) p.events[1].effects = { set_attributes = { k = 0 } } end)
    bad("delta 非整数", function(p) p.events[1].effects = { set_attributes = { k = 1.5 } } end)
    bad("delta 空 key", function(p) p.events[1].effects = { set_attributes = { [""] = 1 } } end)
    bad("delta 数字 key", function(p) p.events[1].effects = { set_attributes = { [3] = 1 } } end)

    -- 正向：空 branches/空 set_attributes 合法（C# 空集合 → 无分支/无效果）
    do
        local s, h = session_with_data(pkg({
            ev("empty_ok", { trigger = "t1", branches = {}, effects = { set_attributes = {} } }),
        }), { seed = 303 })
        local r = h.try_trigger("t1")
        H.truthy(r ~= nil, "空 branches/空 set_attributes 合法")
        H.truthy(deep_eq({}, r.attributes), "无效果 → attributes 空表")
    end
    do
        -- trim 语义：category/post_description 空白归一 nil；category 值出现在结果
        local s, h = session_with_data(pkg({
            ev("cat", { trigger = "t1", category = "  测试类  ", post_description = "   " }),
        }), { seed = 304 })
        local r = h.try_trigger("t1")
        H.eq(5, count_keys(r.event), "空白 post_description 归一 nil → event 恰五键")
        H.eq("测试类", r.event.category, "category trim")
        H.eq(nil, r.event.post_description, "空白 post_description → nil")
    end
end)

------------------------------------------------------------------
-- ④ 资格四闸含边界（§1.4）
------------------------------------------------------------------

H.test("④ 资格四闸含边界：once/冷却/max_occurrences/required_flag/age 缺省 0/999/weight 0", function()
    -- once
    do
        local s, h = session_with_data(pkg({ ev("o1", { once = true, trigger = "a" }) }), { seed = 11 })
        H.truthy(h.try_trigger("a") ~= nil, "once 首次可触发")
        H.eq(nil, h.try_trigger("a"), "once&&seen 剔除（§1.4）")
        H.eq(1, h.trigger_count("o1"))
        H.truthy(h.has_seen("o1") == true, "has_seen 布尔")
    end
    -- 冷却：cooldown=3，now-last<cooldown 双侧边界
    do
        local s, h = session_with_data(pkg({ ev("c1", { trigger = "b", cooldown = 3 }) }), { seed = 12 })
        H.truthy(h.try_trigger("b") ~= nil, "无 last 记录可触发（last=now=0）")
        H.eq(nil, h.try_trigger("b"), "now-last=0 < 3 剔除")
        h.set_now(2)
        H.eq(nil, h.try_trigger("b"), "now-last=2 < 3 剔除")
        h.set_now(3)
        H.truthy(h.try_trigger("b") ~= nil, "now-last=3 恰达边界可触发")
        h.set_now(5)
        H.eq(nil, h.try_trigger("b"), "now-last=2 < 3 剔除")
        h.set_now(6)
        H.truthy(h.try_trigger("b") ~= nil, "now-last=3 再次达边界可触发")
    end
    -- max_occurrences
    do
        local s, h = session_with_data(pkg({ ev("m1", { trigger = "c", max_occurrences = 2 }) }), { seed = 13 })
        H.truthy(h.try_trigger("c") ~= nil)
        H.truthy(h.try_trigger("c") ~= nil)
        H.eq(nil, h.try_trigger("c"), "count=2 >= max 剔除")
        H.eq(2, h.trigger_count("m1"))
    end
    do
        local s, h = session_with_data(pkg({ ev("m2", { trigger = "c" }) }), { seed = 14 })
        for i = 1, 5 do
            H.truthy(h.try_trigger("c") ~= nil, "max_occurrences=0 无上限（第" .. i .. "次）")
        end
    end
    -- required_flag（严格等值，C# :111）
    do
        local s, h = session_with_data(pkg({
            ev("f1", { trigger = "d", condition = { required_flag = "quest_a" } }),
            ev("f2", { trigger = "e" }),
        }), { seed = 15 })
        H.eq(nil, h.try_trigger("d"), "无 flag 剔除")
        H.eq(nil, h.try_trigger("d", { flag = "quest_b" }), "flag 不等剔除")
        H.truthy(h.try_trigger("d", { flag = "quest_a" }) ~= nil, "flag 相等可触发")
        H.truthy(h.try_trigger("e", { flag = "anything" }) ~= nil, "无 condition 时 flag 不参与闸")
    end
    -- min_age：age 缺省 0（C# :116 逐字）
    do
        local s, h = session_with_data(pkg({ ev("a1", { trigger = "f", condition = { min_age = 5 } }) }), { seed = 17 })
        H.eq(nil, h.try_trigger("f"), "age 缺省 0 < min_age 剔除")
        H.eq(nil, h.try_trigger("f", { age = 4 }), "age=4 < min_age 剔除")
        H.truthy(h.try_trigger("f", { age = 5 }) ~= nil, "age=5 恰达 min_age 边界")
    end
    -- max_age：age 缺省 999（C# :121 逐字）
    do
        local s, h = session_with_data(pkg({ ev("a2", { trigger = "g", condition = { max_age = 10 } }) }), { seed = 18 })
        H.eq(nil, h.try_trigger("g"), "age 缺省 999 > max_age 剔除")
        H.truthy(h.try_trigger("g", { age = 10 }) ~= nil, "age=10 恰达 max_age 边界")
        H.eq(nil, h.try_trigger("g", { age = 11 }), "age=11 > max_age 剔除")
    end
    -- 组合区间
    do
        local s, h = session_with_data(pkg({
            ev("a3", { trigger = "h", condition = { min_age = 3, max_age = 7 } }) }), { seed = 19 })
        H.eq(nil, h.try_trigger("h", { age = 2 }), "组合 min 闸")
        H.truthy(h.try_trigger("h", { age = 5 }) ~= nil, "组合区间内可触发")
        H.eq(nil, h.try_trigger("h", { age = 8 }), "组合 max 闸")
    end
    -- weight 0 与全零权重
    do
        local s, h = session_with_data(pkg({
            ev("z1", { trigger = "i", weight = 0 }),
            ev("z2", { trigger = "i", weight = 0, once = true }),
        }), { seed = 20 })
        H.eq(nil, h.try_trigger("i"), "全零权重无合格 → nil")
    end
    do
        local s, h = session_with_data(pkg({
            ev("z3", { trigger = "j", weight = 0 }),
            ev("z4", { trigger = "j" }),
        }), { seed = 21 })
        H.eq("z4", h.try_trigger("j").event.id, "weight 0 事件不参与抽取（§1.3 weight>0 前置过滤）")
    end
end)

------------------------------------------------------------------
-- ⑤ 权重抽取与确定性序列（§1.3/§1.8）
------------------------------------------------------------------

H.test("⑤ 权重抽取：累计线性选区/roll=0 边界/weight 缺省 100/固定种子序列与公式重推互证", function()
    -- §1.8 固定向量（手工逐步推导；并行期锁 stub 公式，集成期互证真实 world_random）
    H.eq(696617, WORLD_RANDOM_STUB.hash(1, 0, 0, 1000000),
        "hash 固定向量1（seed=1,seq=0,total=0,bound=1000000）")
    H.eq(918998, WORLD_RANDOM_STUB.hash(1, 1, 0, 1000000),
        "hash 固定向量2（seed=1,seq=1,total=0,bound=1000000）")
    -- 两事件权重 1/3：roll=hash(seed,seq,total,4)；roll<1 → wA 否则 wB
    local seed = 20260101
    local s1, h1 = session_with_data(pkg({
        ev("wA", { trigger = "t1", weight = 1 }),
        ev("wB", { trigger = "t1", weight = 3 }),
    }), { seed = seed })
    local roll = WORLD_RANDOM_STUB.hash(seed, 0, 0, 4)
    local expected = roll < 1 and "wA" or "wB"
    H.eq(expected, h1.try_trigger("t1").event.id,
        "累计权重线性选区与 §1.3/§1.8 一致（roll=" .. roll .. "）")

    -- roll=0 边界：扫描种子使 roll=0 → 必落首个累计区
    local zero_seed = nil
    for s = 1, 5000 do
        if WORLD_RANDOM_STUB.hash(s, 0, 0, 4) == 0 then
            zero_seed = s
            break
        end
    end
    H.truthy(zero_seed ~= nil, "扫描到 roll=0 的种子")
    local s2, h2 = session_with_data(pkg({
        ev("wA", { trigger = "t1", weight = 1 }),
        ev("wB", { trigger = "t1", weight = 3 }),
    }), { seed = zero_seed })
    H.eq("wA", h2.try_trigger("t1").event.id, "roll=0 < accum=1 → 首个选区")

    -- weight 缺省 100 实证：无 weight 键事件与 weight=1 事件 → bound=101
    do
        local dflt = ev("dflt", { trigger = "t1" })
        dflt.weight = nil -- 移除 ev 夹具的缺省 weight=1，验证内容缺省 100
        local s3, h3 = session_with_data(pkg({ dflt, ev("one", { trigger = "t1", weight = 1 }) }),
            { seed = seed })
        local roll3 = WORLD_RANDOM_STUB.hash(seed, 0, 0, 101)
        local expected3 = roll3 < 100 and "dflt" or "one"
        H.eq(expected3, h3.try_trigger("t1").event.id, "weight 缺省 100（JSON 缺省 :331 对齐）")
    end

    -- 固定种子序列 + 计数器推进 + 公式逐点重推
    do
        local s4, h4 = session_with_data(pkg({
            ev("s1", { trigger = "t1", weight = 1 }),
            ev("s2", { trigger = "t1", weight = 1 }),
            ev("s3", { trigger = "t1", weight = 2 }),
        }), { seed = 987654321 })
        local seq = {}
        for i = 1, 4 do
            seq[i] = h4.try_trigger("t1").event.id
            local data = h4.save_data(s4)
            H.eq(i, data.action_seq, "每次触发 action_seq 进一（§1.6，第" .. i .. "次）")
            H.eq(i, data.total, "每次触发 total 进一（第" .. i .. "次）")
            H.eq(987654321, data.seed, "seed 不随触发变化")
        end
        local function expected_pick_at(k) -- 第 k 次触发前 action_seq=total=k-1
            local seqn = k - 1
            local rollk = WORLD_RANDOM_STUB.hash(987654321, seqn, seqn, 4)
            local accum = 0
            local order = { "s1", "s2", "s3" }
            local weights = { 1, 1, 2 }
            for idx, id in ipairs(order) do
                accum = accum + weights[idx]
                if rollk < accum then
                    return id
                end
            end
            return nil
        end
        for i = 1, 4 do
            H.eq(expected_pick_at(i), seq[i], "第" .. i .. "次抽取与 §1.8 公式逐点重推一致")
        end
    end
end)

------------------------------------------------------------------
-- ⑥ include/exclude 与 attribute 条件、效果（§1.5/§2.2/§2.3）
------------------------------------------------------------------

H.test("⑥ include/exclude 四象限与嵌套/event_seen_any", function()
    local function gate_fires(extra, context, seed)
        local s, h = session_with_data(pkg({ ev("g", extra) }), { seed = seed or 1 })
        return h.try_trigger("a", context) ~= nil
    end
    H.truthy(gate_fires({ trigger = "a", include = { type = "always" } }), "include always 通过")
    H.falsy(gate_fires({ trigger = "a", include = { type = "never" } }), "include never 拒绝")
    H.falsy(gate_fires({ trigger = "a", exclude = { type = "always" } }), "exclude always 拒绝")
    H.truthy(gate_fires({ trigger = "a", exclude = { type = "never" } }), "exclude never 通过")
    H.truthy(gate_fires({ trigger = "a", include = { type = "all", conditions = {
        { type = "always" }, { type = "not", condition = { type = "never" } } } } }),
        "all+not 嵌套通过")
    H.falsy(gate_fires({ trigger = "a", include = { type = "all", conditions = {
        { type = "always" }, { type = "never" } } } }), "all 含 never 拒绝")
    H.truthy(gate_fires({ trigger = "a", include = { type = "any", conditions = {
        { type = "never" }, { type = "always" } } } }), "any 命中即通过")
    H.falsy(gate_fires({ trigger = "a", include = { type = "any", conditions = {
        { type = "never" }, { type = "never" } } } }), "any 全不通过拒绝")
    H.truthy(gate_fires({ trigger = "a", include = { type = "all", conditions = {
        { type = "any", conditions = { { type = "never" }, { type = "always" } } },
        { type = "not", condition = { type = "never" } } } } }), "深层嵌套通过")
    do
        local s, h = session_with_data(pkg({
            ev("gate", { trigger = "a", include = { type = "event_seen_any", event_ids = { "seed_ev" } } }),
            ev("seed_ev", { trigger = "b" }),
        }), { seed = 109 })
        H.falsy(h.try_trigger("a") ~= nil, "seen_any 目标未见 → 拒绝")
        H.truthy(h.try_trigger("b") ~= nil, "先触发 seed_ev")
        H.truthy(h.try_trigger("a") ~= nil, "seen_any 目标已 seen → 通过")
    end
end)

H.test("⑥b attribute 条件与 set_attributes 效果：缺省 0/累加/负 delta/get", function()
    local s, h = session_with_data(pkg({
        ev("up", { trigger = "up",
            include = { type = "attribute", attribute_id = "karma", op = "lt", value = 3 },
            effects = { set_attributes = { karma = 2, fame = 1 } } }),
        ev("eq0", { trigger = "eq",
            include = { type = "attribute", attribute_id = "karma", op = "eq", value = 0 } }),
        ev("gt0", { trigger = "gt",
            include = { type = "attribute", attribute_id = "karma", op = "gt", value = 0 } }),
        ev("ne1", { trigger = "ne",
            include = { type = "attribute", attribute_id = "karma", op = "ne", value = 1 } }),
        ev("band", { trigger = "band", include = { type = "all", conditions = {
            { type = "attribute", attribute_id = "karma", op = "gte", value = 0 },
            { type = "attribute", attribute_id = "karma", op = "lte", value = 4 } } } }),
        ev("neg", { trigger = "tneg", weight = 0, effects = { set_attributes = { karma = -9, wealth = -3 } } }),
    }), { seed = 110 })
    H.eq(0, h.get_attribute("karma"), "get_attribute 缺省 0（§3.2）")
    H.eq(0, h.get_attribute("missing"), "未知属性缺省 0")
    local r1 = h.try_trigger("up")
    H.truthy(r1 ~= nil, "karma=0 < 3 通过")
    H.truthy(deep_eq({ karma = 2, fame = 1 }, r1.attributes), "attributes=变更键→新值")
    H.eq(2, h.get_attribute("karma"))
    H.eq(1, h.get_attribute("fame"))
    local r2 = h.try_trigger("up")
    H.truthy(r2 ~= nil, "karma=2 < 3 仍通过")
    H.truthy(deep_eq({ karma = 4, fame = 2 }, r2.attributes), "效果增量累加（C# ChangeAttribute 语义）")
    H.eq(nil, h.try_trigger("up"), "karma=4 < 3 拒绝")
    H.eq(nil, h.try_trigger("eq"), "eq 0 对 karma=4 拒绝")
    H.truthy(h.try_trigger("gt") ~= nil, "gt 0 通过")
    H.truthy(h.try_trigger("ne") ~= nil, "ne 1 通过（karma=4≠1）")
    H.truthy(h.try_trigger("band") ~= nil, "gte 0 且 lte 4 通过")
    -- 负 delta 效果（weight 0 事件经 trigger_required 直触）
    local r3 = h.trigger_required("neg")
    H.truthy(deep_eq({ karma = -5, wealth = -3 }, r3.attributes), "负 delta 累加")
    H.eq(-5, h.get_attribute("karma"), "属性可为负整数（§3.3 attributes=整数）")
    H.eq(-3, h.get_attribute("wealth"))
    -- set_now 与属性无关
    h.set_now(50)
    H.eq(-5, h.get_attribute("karma"), "set_now 不改属性")
end)

------------------------------------------------------------------
-- ⑦ 分支链级联（§1.6 :165-197）
------------------------------------------------------------------

H.test("⑦ 分支链：首条件命中/按序首个/once&&seen 终止/三级级联各发一次/never 不级联", function()
    do
        local s, h, evs = fresh_session_listening(pkg({
            ev("root", { trigger = "go", effects = { set_attributes = { ra = 1 } },
                branches = { { when = { type = "always" }, target_event_id = "child" } } }),
            ev("child", { trigger = "x", effects = { set_attributes = { cb = 2 } } }),
            ev("other", { trigger = "z" }),
        }), fixed_random{ 51 })
        local r = h.try_trigger("go")
        H.eq("root", r.event.id, "根事件命中")
        H.eq(2, #evs, "级联两事件（§2.5 每级各一次）")
        H.eq("world_event_triggered", evs[1].name, "事件名最小集（§2.5）")
        assert_payload(evs[1].payload, "root", "go", "名root", false, "根事件发布")
        -- 载荷 trigger=事件自身 trigger（child 仅经分支到达，trigger="x"）
        assert_payload(evs[2].payload, "child", "x", "名child", true, "级联事件发布")
        H.truthy(h.has_seen("child"), "级联目标已登记")
        H.eq(1, h.trigger_count("child"))
        H.truthy(deep_eq({ ra = 1 }, r.attributes), "attributes 仅根事件变更键（文件头口径）")
        H.eq(2, h.get_attribute("cb"), "级联属性变更经 get_attribute 可见")
        H.eq(2, h.total_triggered(), "total 含级联（§1.6）")
        H.eq(2, h.save_data(s).action_seq, "action_seq 含级联进一")
        H.eq(0, h.save_data(s).last_days.child, "级联目标 last_days=当前 now")
    end
    do
        local s, h, evs = fresh_session_listening(pkg({
            ev("root2", { trigger = "go", branches = {
                { when = { type = "never" }, target_event_id = "c1" },
                { when = { type = "always" }, target_event_id = "c2" } } }),
            ev("c1", { trigger = "x" }),
            ev("c2", { trigger = "x" }),
        }), fixed_random{ 52 })
        h.try_trigger("go")
        H.eq(2, #evs, "首个通过条件的分支级联")
        H.eq("c2", evs[2].payload.event_id, "按序首个通过=never 后的 always → c2")
        H.falsy(h.has_seen("c1"), "未通过的分支不触发")
    end
    do
        local s, h, evs = fresh_session_listening(pkg({
            ev("root3", { trigger = "go",
                branches = { { when = { type = "always" }, target_event_id = "child3" } } }),
            ev("child3", { trigger = "x", once = true }),
        }), fixed_random{ 53 })
        h.trigger_required("child3") -- 预先 seen
        local before = #evs
        local r3 = h.try_trigger("go")
        H.eq("root3", r3.event.id, "目标 once&&seen：链条终止不报错（:188-191），根事件正常返回")
        H.eq(before + 1, #evs, "链终止后仅根事件一次发布")
        H.eq(1, h.trigger_count("child3"), "目标未再触发")
    end
    do
        local s, h, evs = fresh_session_listening(pkg({
            ev("lvl0", { trigger = "go",
                branches = { { when = { type = "always" }, target_event_id = "lvl1" } } }),
            ev("lvl1", { trigger = "x",
                branches = { { when = { type = "always" }, target_event_id = "lvl2" } } }),
            ev("lvl2", { trigger = "x" }),
        }), fixed_random{ 54 })
        h.try_trigger("go")
        H.eq(3, #evs, "三级级联各发一次")
        H.eq("lvl0", evs[1].payload.event_id)
        H.falsy(evs[1].payload.via_branch, "根级 via_branch=false")
        H.eq("lvl1", evs[2].payload.event_id)
        H.truthy(evs[2].payload.via_branch, "级联级 via_branch=true")
        H.eq("lvl2", evs[3].payload.event_id)
        H.eq(3, h.total_triggered())
    end
    do
        local s, h, evs = fresh_session_listening(pkg({
            ev("solo_root", { trigger = "go",
                branches = { { when = { type = "never" }, target_event_id = "c5" } } }),
            ev("c5", { trigger = "z" }),
        }), fixed_random{ 55 })
        h.try_trigger("go")
        H.eq(1, #evs, "when=never 不级联")
        H.falsy(h.has_seen("c5"))
    end
end)

------------------------------------------------------------------
-- ⑧ trigger_required（§1.7 :68-76）
------------------------------------------------------------------

H.test("⑧ trigger_required 绕过全部资格检查 + unknown_event/入参校验", function()
    local s, h = session_with_data(pkg({
        ev("o1", { trigger = "a", once = true }),
        ev("c1", { trigger = "b", cooldown = 3 }),
        ev("m1", { trigger = "c", max_occurrences = 1 }),
        ev("f1", { trigger = "d", condition = { required_flag = "quest" } }),
        ev("w0", { trigger = "e", weight = 0 }),
        ev("root", { trigger = "f", branches = { { when = { type = "always" }, target_event_id = "leaf" } } }),
        ev("leaf", { trigger = "f" }),
    }), { seed = 61 })
    h.try_trigger("a")
    H.eq(nil, h.try_trigger("a"), "once 闸生效（对照组）")
    h.trigger_required("o1")
    H.eq(2, h.trigger_count("o1"), "trigger_required 绕过 once（§1.7）")
    h.set_now(0)
    h.try_trigger("b")
    h.set_now(1)
    H.eq(nil, h.try_trigger("b"), "冷却闸生效（对照组）")
    h.trigger_required("c1")
    H.eq(2, h.trigger_count("c1"), "trigger_required 绕过冷却")
    h.try_trigger("c")
    H.eq(nil, h.try_trigger("c"), "max 闸生效（对照组）")
    h.trigger_required("m1")
    H.eq(2, h.trigger_count("m1"), "trigger_required 绕过 max_occurrences")
    H.eq(nil, h.try_trigger("d"), "required_flag 闸生效（对照组）")
    h.trigger_required("f1")
    H.eq(1, h.trigger_count("f1"), "trigger_required 绕过 required_flag")
    H.eq(nil, h.try_trigger("e"), "weight 0 不抽取（对照组）")
    h.trigger_required("w0")
    H.eq(1, h.trigger_count("w0"), "trigger_required 不看 weight")
    -- 级联仍生效 + via_branch=false
    local evs = {}
    session_state.on_event(s, function(n, p) evs[#evs + 1] = { n = n, p = p } end)
    local r = h.trigger_required("root")
    H.eq("root", r.event.id, "trigger_required 命中")
    H.truthy(deep_eq({}, r.attributes), "无效果 → attributes 空表")
    H.eq(2, #evs, "trigger_required 级联各发一次")
    assert_payload(evs[1].p, "root", "f", "名root", false, "trigger_required 根发布")
    H.truthy(evs[2].p.via_branch == true, "级联级 via_branch=true")
    -- 未注册/入参
    H.expect_error_code("unknown_event", h.trigger_required, "ghost")
    assert_msg(H.expect_error_code("unknown_event", h.trigger_required, "ghost"), "ghost", "消息含 id")
    H.expect_error_code("invalid_argument", h.trigger_required, "")
    H.expect_error_code("invalid_argument", h.trigger_required, "  ")
    H.expect_error_code("invalid_argument", h.trigger_required, nil)
    H.expect_error_code("invalid_argument", h.trigger_required, 7)
end)

------------------------------------------------------------------
-- ⑨ 无合格 → nil（§3.2/§1.7 TryTrigger 无合格返回 null）
------------------------------------------------------------------

H.test("⑨ 无合格事件 → nil 且零发布（未知 trigger/全被闸/空池）", function()
    local s, h, evs = fresh_session_listening(pkg({ ev("e1", { trigger = "t1", once = true }) }),
        fixed_random{ 71 })
    h.try_trigger("t1")
    H.eq(nil, h.try_trigger("t1"), "once 后无合格")
    H.eq(nil, h.try_trigger("nobody"), "未知 trigger → nil")
    H.eq(1, #evs, "nil 结果零发布")
    local s2, h2, evs2 = fresh_session_listening(nil)
    H.eq(nil, h2.try_trigger("t1"), "空池 → nil")
    H.eq(0, #evs2, "空池零发布")
end)

------------------------------------------------------------------
-- ⑩ 恰一次发布与查询面零发布（§2.5/§6.3）
------------------------------------------------------------------

H.test("⑩ 恰一次发布与查询面/save/validate/load 零发布", function()
    local s, h, evs = fresh_session_listening(pkg({
        ev("e1", { trigger = "t1", effects = { set_attributes = { k = 1 } } }),
        ev("e2", { trigger = "t2" }),
    }), fixed_random{ 81 })
    local r = h.try_trigger("t1")
    H.eq(1, #evs, "try_trigger 无分支恰一次发布")
    H.eq("world_event_triggered", evs[1].name, "事件名（§2.5 最小集）")
    assert_payload(evs[1].payload, "e1", "t1", "名e1", false, "载荷")
    H.truthy(deep_eq({ k = 1 }, r.attributes))
    h.has_seen("e1")
    h.trigger_count("e1")
    h.total_triggered()
    h.get_attribute("k")
    h.now()
    H.eq(1, #evs, "查询面零发布")
    h.set_now(5)
    H.eq(1, #evs, "set_now 零发布（§2.5 仅 world_event_triggered）")
    local data = h.save_data(s)
    H.eq(1, #evs, "save_data 零发布")
    H.eq(nil, h.validate(data), "合法档 validate=nil")
    H.eq(1, #evs, "validate 零发布")
    h.load_data(s, data)
    H.eq(1, #evs, "load_data 零发布（§7.6 口径）")
    local r2 = h.trigger_required("e2")
    H.eq(2, #evs, "trigger_required 恰一次发布")
    H.truthy(deep_eq({}, r2.attributes), "无效果事件 attributes 空表")
end)

------------------------------------------------------------------
-- ⑪ now 解耦与 clock 零耦合（§2.4/§7.3）
------------------------------------------------------------------

H.test("⑪ now 解耦：无 clock 会话可跑；与 clock 同装配零耦合；set_now 校验", function()
    do
        local game = multi.new_game{
            game_id = "we-only",
            capabilities = { world_events.def{ random = fixed_random{ 91 } } },
            content = pkg({ ev("cd", { trigger = "t1", cooldown = 2 }) }),
        }
        local h = game:capability("world_events")
        H.eq(0, h:now(), "now 缺省 0")
        h:set_now(0)
        H.truthy(h:try_trigger("t1") ~= nil, "无 clock 会话可触发（requires={}）")
        h:set_now(1)
        H.eq(nil, h:try_trigger("t1"), "冷却以私有 now 为基数")
        h:set_now(2)
        H.truthy(h:try_trigger("t1") ~= nil, "now 推进解冷却")
        H.expect_error_code("invalid_argument", h.set_now, -1)
        H.expect_error_code("invalid_argument", h.set_now, 1.5)
        H.expect_error_code("invalid_argument", h.set_now, "3")
        H.eq(2, h:now(), "非法 set_now 零变化")
    end
    do
        local clock_cap = require("kernel.multi.clock")
        local evs = {}
        local game2 = multi.new_game{
            game_id = "we-clock",
            capabilities = { clock_cap.def{}, world_events.def{ random = fixed_random{ 92 } } },
            content = pkg({ ev("solo", { trigger = "t1" }) }),
            listeners = { function(n, p) evs[#evs + 1] = { n = n, p = p } end },
        }
        local hc = game2:capability("clock")
        local hw = game2:capability("world_events")
        hc:advance_days(3)
        H.eq(1, #evs, "clock 推进发布 clock_changed")
        H.eq("clock_changed", evs[1].n)
        H.eq(0, hw:now(), "clock 推进不改引擎私有 now（§2.4 解耦）")
        H.falsy(hw:has_seen("solo"), "clock 推进不触发事件")
        H.eq(0, hw:total_triggered(), "clock 推进零触发")
        local r = hw:try_trigger("t1")
        H.eq("solo", r.event.id, "同装配会话事件引擎正常")
        H.eq(2, #evs, "world_events 触发恰发一次")
        H.eq("world_event_triggered", evs[2].n)
        hw:set_now(10)
        H.eq(2, #evs, "set_now 零发布")
        H.eq(10, hw:now())
        local clock_changed_count = 0
        for _, item in ipairs(evs) do
            if item.n == "clock_changed" then
                clock_changed_count = clock_changed_count + 1
            end
        end
        H.eq(1, clock_changed_count, "clock_changed 仅来自 clock 推进（引擎零发布零订阅）")
    end
end)

------------------------------------------------------------------
-- ⑫ 空池会话存读往返（§3.2）
------------------------------------------------------------------

H.test("⑫ 空池会话存读往返（content=nil/{}/world_events=nil）", function()
    local contents = {
        { name = "content=nil", value = "NIL" },
        { name = "content={}", value = {} },
        { name = "content={world_events=nil}", value = { world_events = nil } },
    }
    for _, item in ipairs(contents) do
        local real_content = nil
        if item.value ~= "NIL" then
            real_content = item.value
        end
        local s, h = fresh_session(real_content, fixed_random{ 7 })
        local s, h = fresh_session(real_content, fixed_random{ 7 })
        H.eq(nil, h.try_trigger("t1"), "空池无合格")
        local data = h.save_data(s)
        H.truthy(deep_eq(make_data{ seed = 7 }, data), "空池存档为全零空态+seed")
        H.eq(nil, h.validate(data), "空池存档合法")
        h.load_data(s, data)
        H.eq(nil, h.try_trigger("t1"), "空池存读后仍无事件")
        H.falsy(h.has_seen("nope"), "空池查询 false")
    end
    do
        local game = multi.new_game{ game_id = "we-empty", capabilities = { world_events.def{} } }
        H.eq(nil, game:capability("world_events"):try_trigger("t1"))
        local record = game:save()
        H.eq(1, count_keys(record.sections), "恰一节")
        H.eq(1, record.sections.world_events.version, "节 version=1")
        local game2 = multi.restore(record, { capabilities = { world_events.def{} } })
        H.eq(nil, game2:capability("world_events"):try_trigger("t1"), "restore 后能力活着（事件全无但能力在）")
    end
end)

------------------------------------------------------------------
-- ⑬ 存读往返精确保留与重放确定性（§3.3/§6.5）
------------------------------------------------------------------

H.test("⑬ 存读往返精确保留：直跑 vs 存档断点续跑逐值一致；multi.save/restore 组包往返", function()
    do
        local seq_direct = {}
        local s0, h0 = session_with_data(rich_content(), { seed = 987654321 })
        for i = 1, 6 do
            seq_direct[i] = h0.try_trigger("t1").event.id
        end
        local seq_first, seq_last = {}, {}
        local s2, h2 = session_with_data(rich_content(), { seed = 987654321 })
        for i = 1, 3 do
            seq_first[i] = h2.try_trigger("t1").event.id
        end
        local mid = h2.save_data(s2)
        H.eq(3, mid.total, "断点计数器")
        H.eq(3, mid.action_seq)
        local s3, h3 = fresh_session(rich_content()) -- 池为 setup 期作用域，续跑会话须同内容
        h3.load_data(s3, mid)
        H.truthy(deep_eq(mid, h3.save_data(s3)), "load_data 回填精确保留（seen/counts/last/attributes/seed）")
        for i = 1, 3 do
            seq_last[i] = h3.try_trigger("t1").event.id
        end
        for i = 1, 3 do
            H.eq(seq_direct[i], seq_first[i], "前段逐值一致（第" .. i .. "步）")
            H.eq(seq_direct[i + 3], seq_last[i], "续段逐值一致（重放确定性，第" .. i .. "步）")
        end
    end
    do
        local game = multi.new_game{
            game_id = "we-rt",
            capabilities = { world_events.def{ random = fixed_random{ 4242 } } },
            content = rich_content(),
        }
        local h = game:capability("world_events")
        h:set_now(7)
        h:try_trigger("t1")
        h:try_trigger("t1")
        h:trigger_required("forced")
        local record = game:save()
        H.eq("multi-game", record.format, "顶层 format 零新格式（§3.4）")
        H.eq(1, record.version, "顶层 version=1")
        H.eq(1, count_keys(record.sections), "world_events-only 恰一节")
        H.eq(1, record.sections.world_events.version, "节 version=1（§3.3）")
        local data_before = h:save_data()
        H.truthy(deep_eq(data_before, record.sections.world_events.data), "存档 data 与 save_data 一致")
        H.eq(7, data_before.now, "now 随档保留")
        H.eq(4242, data_before.seed, "seed 随档保留")
        H.eq(1, h:trigger_count("forced"), "trigger_required 登记入档")
        H.truthy(data_before.now ~= nil and data_before.last_days ~= nil, "last_days 入档")
        local game2 = multi.restore(record, { capabilities = { world_events.def{} }, content = rich_content() })
        local h2 = game2:capability("world_events")
        H.truthy(deep_eq(data_before, h2:save_data()), "存读往返精确保留（§4.2）")
        H.eq(7, h2:now(), "now 往返")
        H.eq(4242, h2:save_data().seed, "seed 往返")
        H.truthy(h2:has_seen("forced"), "seen 往返")
        H.eq(h:get_attribute("karma"), h2:get_attribute("karma"), "attributes 往返")
        H.eq(h:trigger_count("w1"), h2:trigger_count("w1"), "counts 往返")
        H.eq(h:trigger_count("w2"), h2:trigger_count("w2"), "counts 往返 2")
        H.eq(h:has_seen("w3"), h2:has_seen("w3"), "seen 往返 2")
        H.eq(h:save_data().last_days.w1, h2:save_data().last_days.w1, "last_days 往返")
        -- 恢复后同序列续接：两会话各再触发 2 次逐值一致
        local c1 = { h:try_trigger("t1").event.id, h:try_trigger("t1").event.id }
        local c2 = { h2:try_trigger("t1").event.id, h2:try_trigger("t1").event.id }
        H.truthy(deep_eq(c1, c2), "恢复后同 (seed,seq,total) 序列逐值重现（确定性跨存档）")
    end
end)

------------------------------------------------------------------
-- ⑭ 坏档逐条（§3.3 矩阵 / restore 层 / load_data 直调）
------------------------------------------------------------------

H.test("⑭a validate 坏档逐条（消息含字段名与实际值；乱序 seen 不拒）", function()
    local s, h = fresh_session(nil, fixed_random{ 7 })
    H.truthy(string.find(h.validate("x"), "world_events 存档 data 必须是表", 1, true) ~= nil, "非表")
    H.truthy(string.find(h.validate(42), "实际 number", 1, true) ~= nil, "非表含实际类型")
    H.truthy(string.find(h.validate(nil), "实际 nil", 1, true) ~= nil, "nil")
    H.truthy(string.find(h.validate({}), "world_events.seed", 1, true) ~= nil, "空表报首个标量字段")
    H.truthy(string.find(h.validate(make_data{ seed = -1 }), "world_events.seed", 1, true) ~= nil, "seed 负数")
    H.truthy(string.find(h.validate(make_data{ seed = 1.5 }), "world_events.seed", 1, true) ~= nil, "seed 非整数")
    H.truthy(string.find(h.validate(make_data{ seed = "1" }), "world_events.seed", 1, true) ~= nil, "seed 串")
    H.truthy(string.find(h.validate(make_data{ total = -2 }), "world_events.total", 1, true) ~= nil, "total 负")
    H.truthy(string.find(h.validate(make_data{ action_seq = -1 }), "world_events.action_seq", 1, true) ~= nil, "action_seq 负")
    H.truthy(string.find(h.validate(make_data{ now = -1 }), "world_events.now", 1, true) ~= nil, "now 负")
    H.truthy(string.find(h.validate(make_data{ seen = "x" }), "world_events.seen 必须是字符串数组", 1, true) ~= nil, "seen 非数组")
    H.truthy(string.find(h.validate(make_data{ seen = { ["k"] = true } }),
        "world_events.seen 必须是字符串数组", 1, true) ~= nil, "seen 带串键非数组")
    H.truthy(string.find(h.validate(make_data{ seen = { "a", "" } }), "world_events.seen[2]", 1, true) ~= nil, "空串条目")
    H.truthy(string.find(h.validate(make_data{ seen = { "a", "a" } }), "重复条目", 1, true) ~= nil, "键重复（§3.3）")
    H.truthy(string.find(h.validate(make_data{ seen = { "a", 5 } }), "world_events.seen[2]", 1, true) ~= nil, "非串条目")
    H.truthy(string.find(h.validate(make_data{ counts = "x" }), "world_events.counts 必须是表", 1, true) ~= nil, "counts 非表")
    H.truthy(string.find(h.validate(make_data{ counts = { e1 = -1 } }), "world_events.counts[「e1」]", 1, true) ~= nil, "负计数")
    H.truthy(string.find(h.validate(make_data{ counts = { e1 = 1.5 } }), "world_events.counts[「e1」]", 1, true) ~= nil, "计数非整数")
    H.truthy(string.find(h.validate(make_data{ counts = { e1 = "2" } }), "world_events.counts[「e1」]", 1, true) ~= nil, "计数串")
    H.truthy(string.find(h.validate(make_data{ counts = { [3] = 1 } }), "键必须是非空字符串", 1, true) ~= nil, "counts 数字键")
    H.truthy(string.find(h.validate(make_data{ counts = { [""] = 1 } }), "键必须是非空字符串", 1, true) ~= nil, "counts 空键")
    H.truthy(string.find(h.validate(make_data{ last_days = { e1 = -1 } }), "world_events.last_days[「e1」]", 1, true) ~= nil, "last_days 负")
    H.truthy(string.find(h.validate(make_data{ attributes = { k = "v" } }), "world_events.attributes[「k」]", 1, true) ~= nil, "属性非整数")
    H.eq(nil, h.validate(make_data{ attributes = { k = -5 } }), "负属性合法（整数域）")
    H.truthy(string.find(h.validate(make_data{ extra = 1 }), "未知键", 1, true) ~= nil, "未知键拒绝")
    H.truthy(string.find(h.validate(make_data{ seed = -1, extra = 1 }), "未知键", 1, true) ~= nil, "未知键先于标量（确定性）")
    H.eq(nil, h.validate(make_data()), "全零空态合法")
    H.eq(nil, h.validate(make_data{ seed = 5, total = 3, action_seq = 3, now = 9,
        seen = { "b", "a" }, counts = { a = 2 }, last_days = { a = 9 }, attributes = { karma = -5 } }),
        "乱序 seen 合法（校验不要求字节序）")
    H.eq(nil, h.validate(make_data(), nil), "content 缺省仍合法")
end)

H.test("⑭b restore 坏档逐条 save_invalid（validate 转换/节 version/缺节/未知节/game_id）", function()
    local game = multi.new_game{
        game_id = "we-bad",
        capabilities = { world_events.def{ random = fixed_random{ 99 } } },
        content = rich_content(),
    }
    local h = game:capability("world_events")
    h:set_now(3)
    h:try_trigger("t1")
    local record = game:save()
    local ok_game = multi.restore(record, { capabilities = { world_events.def{} } })
    H.truthy(type(ok_game) == "table", "未改动存档可恢复（对照）")
    local function bad(mutate)
        local copy = util.deepcopy(record)
        mutate(copy)
        return copy
    end
    local caps = { capabilities = { world_events.def{} } }
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.world_events.data = "x" end), caps)
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.world_events.data.total = -1 end), caps)
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.world_events.data.seen = { "a", "a" } end), caps)
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.world_events.data.extra = 1 end), caps)
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.world_events.data.seed = nil end), caps)
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.world_events.version = 2 end), caps)
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.world_events = nil end), caps)
    H.expect_error_code("save_invalid", multi.restore,
        bad(function(r) r.sections.other = { version = 1, data = {} } end), caps)
    H.expect_error_code("save_invalid", multi.restore, record,
        { game_id = "we-other", capabilities = { world_events.def{} } })
end)

H.test("⑭c load_data 直调：深拷贝回填/零发布/seed 兜底（§1.8 restore_seed）", function()
    do
        local s, h = fresh_session(nil, fixed_random{ 1 })
        local data = make_data{ seed = 424242, total = 3, action_seq = 3, now = 9,
            seen = { "a", "b" }, counts = { a = 2, b = 1 }, last_days = { a = 4, b = 9 },
            attributes = { karma = -5, fame = 7 } }
        local evs = {}
        session_state.on_event(s, function() evs[#evs + 1] = true end)
        h.load_data(s, data)
        H.eq(0, #evs, "load_data 零发布")
        local expect = make_data{ seed = 424242, total = 3, action_seq = 3, now = 9,
            seen = { "a", "b" }, counts = { a = 2, b = 1 }, last_days = { a = 4, b = 9 },
            attributes = { karma = -5, fame = 7 } }
        H.truthy(deep_eq(expect, h.save_data(s)), "回填精确保留")
        data.counts.a = 99
        data.attributes.karma = 0
        table.insert(data.seen, "c")
        H.truthy(deep_eq(expect, h.save_data(s)), "改入参不回读（深拷贝回填）")
        H.eq(2, h.trigger_count("a"), "查询面反映回填 counts")
        H.eq(1, h.trigger_count("b"))
        H.eq(-5, h.get_attribute("karma"), "查询面反映回填 attributes")
        H.eq(9, h.now(), "查询面反映回填 now")
        H.truthy(h.has_seen("b"), "查询面反映回填 seen")
        H.falsy(h.has_seen("c"), "后插入 seen 的 c 未被回读")
    end
    do
        local s2, h2 = fresh_session(nil, fixed_random{ 1, 31337 })
        h2.load_data(s2, make_data{ seed = 0 })
        H.eq(31337, h2.save_data(s2).seed, "seed=0 经 restore_seed 兜底播种恰一次（§1.8）")
        H.eq(0, h2.save_data(s2).total, "其余字段纯回填")
    end
    do
        local s3, h3 = fresh_session(nil, fixed_random{ 1, 777 })
        h3.load_data(s3, make_data{ seed = "x" })
        H.eq(777, h3.save_data(s3).seed, "非正整数 seed 归一未播种后兜底（C# :136-138 口径）")
    end
    do
        local s4, h4 = fresh_session(nil, fixed_random{ 1 })
        h4.load_data(s4, make_data{ seed = 88888 })
        H.eq(88888, h4.save_data(s4).seed, "正整数 seed 精确保留，不触发兜底")
    end
end)

------------------------------------------------------------------
-- ⑮ 双会话隔离与 requires={} 无依赖性
------------------------------------------------------------------

H.test("⑮ 双会话隔离：共享 def 状态/池/事件互不串；跨 game_id 拒绝", function()
    local shared_def = world_events.def{}
    local evs_a, evs_b = {}, {}
    local ga = multi.new_game{
        game_id = "we-a", capabilities = { shared_def },
        content = pkg({ ev("ax", { trigger = "t1" }) }),
        listeners = { function(n) evs_a[#evs_a + 1] = n end },
    }
    local gb = multi.new_game{
        game_id = "we-b", capabilities = { shared_def },
        content = pkg({ ev("bx", { trigger = "t1" }) }),
        listeners = { function(n) evs_b[#evs_b + 1] = n end },
    }
    local ha = ga:capability("world_events")
    local hb = gb:capability("world_events")
    H.eq("ax", ha:try_trigger("t1").event.id, "A 池命中 A 事件")
    H.eq("bx", hb:try_trigger("t1").event.id, "B 池命中 B 事件（各自 setup 池）")
    H.truthy(ha:has_seen("ax"))
    H.falsy(ha:has_seen("bx"), "B 的触发不影响 A")
    H.truthy(hb:has_seen("bx"))
    H.falsy(hb:has_seen("ax"))
    H.eq(1, #evs_a, "A 监听器恰一事件")
    H.eq(1, #evs_b, "B 监听器恰一事件")
    local ra_rec = ga:save()
    local rb_rec = gb:save()
    H.eq("ax", ra_rec.sections.world_events.data.seen[1], "A 档含 A 态")
    H.eq("bx", rb_rec.sections.world_events.data.seen[1], "B 档含 B 态")
    local ga2 = multi.restore(ra_rec, { capabilities = { shared_def } })
    H.truthy(ga2:capability("world_events"):has_seen("ax"))
    H.falsy(ga2:capability("world_events"):has_seen("bx"))
    H.expect_error_code("save_invalid", multi.restore, ra_rec,
        { game_id = "we-b", capabilities = { shared_def } })
    -- 手工双会话：同一 def 两次 setup，池为各自 setup 闭包（模块级零共享状态 §6.2）
    local s1, h1 = fresh_session(pkg({ ev("m1", { trigger = "t1" }) }), fixed_random{ 5 })
    local s2, h2 = fresh_session(pkg({ ev("m2", { trigger = "t1" }) }), fixed_random{ 6 })
    H.eq("m1", h1.try_trigger("t1").event.id, "会话 1 池")
    H.eq("m2", h2.try_trigger("t1").event.id, "会话 2 池独立")
    H.falsy(h1.has_seen("m2"))
end)

------------------------------------------------------------------
-- ⑯ handle 冻结面/节机制同源/点冒号调用/入参校验
------------------------------------------------------------------

H.test("⑯ handle 冻结面完整十一函数/节机制与 session_state.section_data 同源/点冒号调用", function()
    local s, h = fresh_session(nil, fixed_random{ 3 })
    for _, name in ipairs({ "try_trigger", "trigger_required", "has_seen", "trigger_count",
        "total_triggered", "get_attribute", "set_now", "now", "save_data", "validate", "load_data" }) do
        H.truthy(type(h[name]) == "function", "handle." .. name .. " 为函数（§3.2 冻结面）")
    end
    H.truthy(s.sections["world_events"] ~= nil, "setup 建节（§3.3）")
    H.truthy(s.sections["world_events"] == session_state.section_data(s, "world_events"),
        "会话态节机制与 session_state.section_data 同源（§3.3）")
    local keys = {}
    for k in pairs(s.sections["world_events"]) do
        keys[#keys + 1] = k
    end
    table.sort(keys)
    H.eq("action_seq,attributes,counts,last_days,now,seed,seen,total",
        table.concat(keys, ","), "节内存态恰八字段（§3.3）")
    -- 点/冒号调用同支持（clock.lua:124-136 先例）
    H.eq(h.has_seen("x"), h:has_seen("x"), "has_seen 点/冒号同型")
    H.eq(0, h:trigger_count("x"), "trigger_count 冒号")
    H.eq(0, h:total_triggered(), "total_triggered 冒号")
    H.eq(0, h:get_attribute("x"), "get_attribute 冒号")
    H.truthy(deep_eq(h.save_data(s), h:save_data()), "save_data 点/冒号同型")
    H.eq(nil, h:validate(h.save_data(s)), "validate 冒号")
    h.load_data(s, make_data{ seed = 5 })
    H.eq(5, h.save_data(s).seed, "load_data 点号双参")
    h:load_data(s, make_data{ seed = 6 })
    H.eq(6, h.save_data(s).seed, "load_data 冒号双参")
    h:set_now(3)
    H.eq(3, h:now(), "set_now/now 冒号")
    -- try_trigger 入参校验
    H.expect_error_code("invalid_argument", h.try_trigger, "")
    H.expect_error_code("invalid_argument", h.try_trigger, "  ")
    H.expect_error_code("invalid_argument", h.try_trigger, nil)
    H.expect_error_code("invalid_argument", h.try_trigger, 7)
    H.expect_error_code("invalid_argument", h.try_trigger, "t1", "bad-context")
    H.expect_error_code("invalid_argument", h.try_trigger, "t1", { flag = 7 })
    H.expect_error_code("invalid_argument", h.try_trigger, "t1", { age = 1.5 })
    H.expect_error_code("invalid_argument", h.try_trigger, "t1", { age = "3" })
    H.expect_error_code("invalid_argument", h.try_trigger, "t1", { flag = "x", extra = 1 })
    H.eq(nil, h.try_trigger("t1", {}), "context 空表合法（age 缺省 0/999）")
    H.eq(nil, h.try_trigger("t1", { flag = nil, age = nil }), "context 显式 nil 合法")
    -- 查询面入参校验（字符串宽容：空串 id 查询合法）
    H.expect_error_code("invalid_argument", h.has_seen, 7)
    H.expect_error_code("invalid_argument", h.trigger_count, 7)
    H.expect_error_code("invalid_argument", h.get_attribute, 7)
    H.falsy(h.has_seen(""), "空串 id 查询 false")
    H.eq(0, h.trigger_count(""), "空串 id 计数 0")
    H.eq(0, h.get_attribute(""), "空串 id 属性 0")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；§5.1 接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

-- 收尾隔离：移除并行期注入的夹具 stub 与本文件装配的 world_events 实例，
-- 不污染 run_tests.lua 单运行时中后续测试文件（集成期真实 world_random 保持原样）。
if USING_STUB then
    package.loaded["kernel.multi.world_random"] = nil
end
package.loaded["kernel.multi.world_events"] = nil

io.write(string.format("TESTS-MULTI-WORLD-EVENTS PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
