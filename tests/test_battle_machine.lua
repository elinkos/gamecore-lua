-- tests/test_battle_machine.lua -- 战斗纯规则状态机独占专项（合同 .zcode/battle-contract.md
-- §3.2 冻结面/§3.5 可入档/§3.6 错误模型/§3.7 预算，任务 A）。不接 run_tests.lua（接线归
-- 集成者 §4）；独立经 lupa 单文件定向运行，文件尾输出 TESTS-BATTLE-MACHINE 汇总行
-- （收尾协议同 test_multi_world_events.lua）。
--
-- 依赖隔离：不 require battle_random/battle_settlement/fixture（任务 B/C/D 文件零读写，
-- 合同 §2 分工细化）；本文件仅 require tests.helpers + kernel.util +
-- kernel.multi.battle_machine。
--
-- 用例组（覆盖 ask 指定的四类真实验证：预算/行动拒绝/存档坏状态机器面/随机序列）：
--   ① 静态守卫与加载隔离（require 白名单恰 kernel.util 动态探针/禁 I/O·os·动态执行·全局
--      通道/公共面恰冻结 API）
--   ② new_battle 形状矩阵（opts/units/completion/random-vs-seed/缺省值/bctx 冻结键集）
--   ③ 时间轴与就绪选择序（gauge↓→speed↓→id 字节序↑/BeginAction 语义/tick 计数/守护开清）
--   ④ 预算（验收 7：max_ticks 耗尽 fail 有界且已推进保留/每调用独立预算实证/终局·行动中推进拒绝）
--   ⑤ 行动拒绝矩阵（result 词表逐态/契约违规 fail 分界/主行动位/形状与未知 unit）
--   ⑥ damage 双来源（缺省=零随机零修正直伤 attacker.power 实证/端口全权与入参恒等/端口
--      返回域校验/端口击杀行动者收束且命令照记）
--   ⑦ 终局恰一次（try_end 二次 no-op/白名单归一/未知拒绝/投降终局）
--   ⑧ completion 5 种逐条（聚合 4+行动数 1/空集量词语义/win 先于 lose/timeout_outcome
--      归一/retreat 语义裁决：玩家队撤退仍可终局、敌方撤退不触发）
--   ⑨ 确定性与重放（验收 2：同 seed 同命令 trace 逐项一致/重放终局一致/篡改矩阵→
--      failed_index+error/surrender·retreat 必末条/trace 非空前检/超预算域 fail）
--   ⑩ 随机源与存档往返（递推式独立第二实现互证/同 seed 同序列/深拷贝纯态 {seed,seq}/
--      restore 续接逐值一致/中断续跑到终局 trace 逐项一致/存档坏状态机器面逐条）
--
-- 时间轴预算语义注记（③④断言口径来源）：C# AdvanceUntilNextAction 的就绪检查在每个迭代
-- **开头**（Timeline.cs:67-91 for 循环）——gauge 0/speed 1 自零起步恰需 100 次 tick 后、
-- 于第 101 次迭代的检查才被选中；maxTicks=100 时第 100 次 tick 耗尽预算即抛错。机器逐帧
-- 同构（预算=每调用迭代上限，tick 推进数为其中无就绪迭代的个数）。

local H = require("tests.helpers")
local util = require("kernel.util")
local machine = require("kernel.multi.battle_machine")

------------------------------------------------------------------
-- 环境探针（runner 环境 READER/ROOT 全局存在；独立运行时从本文件位置推导根）
------------------------------------------------------------------

local source_info = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source_info:match("^(.*)[/\\][^/\\]+$") or "."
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
-- 夹具
------------------------------------------------------------------

local function basic_units()
    return {
        { id = "u1", team = 1, hp = 20, power = 5 },
        { id = "u2", team = 2, hp = 10, power = 3 },
    }
end

local function basic_completion()
    return {
        win_conditions = { { kind = "all_enemies_defeated" } },
        lose_conditions = { { kind = "player_team_defeated" } },
    }
end

-- 缺省基础战斗（seed=42；completion=基础胜负）。no_completion=true 时不注入 completion。
local function new_basic(opts)
    opts = opts or {}
    if opts.units == nil then
        opts.units = basic_units()
    end
    if opts.completion == nil and not opts.no_completion then
        opts.completion = basic_completion()
    end
    opts.no_completion = nil
    if opts.seed == nil and opts.random == nil then
        opts.seed = 42
    end
    return machine.new_battle(opts)
end

-- 基础战斗行动脚本（就绪序冻结为 u1,u2,u1；③/⑨ 断言）。
local function act(bctx, kind, acting, target)
    if kind == "attack" then
        return machine.act_attack(bctx, acting, target)
    elseif kind == "guard" then
        return machine.act_guard(bctx, acting)
    elseif kind == "wait" then
        return machine.act_wait(bctx, acting)
    elseif kind == "end" then
        return machine.act_end(bctx, acting)
    elseif kind == "surrender" then
        return machine.act_surrender(bctx, acting)
    elseif kind == "retreat" then
        return machine.act_retreat(bctx, acting)
    end
    error("未知脚本步骤 " .. tostring(kind))
end

local function run_script(bctx, script)
    local acting_log = {}
    for i, step in ipairs(script) do
        local acting = machine.advance(bctx)
        acting_log[i] = acting
        local result = act(bctx, step.kind, acting, step.target)
        H.truthy(result.success,
            "脚本步骤 " .. i .. " (" .. step.kind .. ") 被拒: " .. tostring(result.reason))
    end
    return acting_log
end

local BASIC_SCRIPT = {
    { kind = "attack", target = "u2" }, -- u1：u2 10→5
    { kind = "attack", target = "u1" }, -- u2：u1 20→17
    { kind = "attack", target = "u2" }, -- u1：u2 5→0 → win
}

local function assert_reject(fn, reason, ...)
    local result = fn(...)
    H.truthy(type(result) == "table" and result.success == false and result.reason == reason,
        "预期 result 拒绝 reason=" .. tostring(reason) .. "，实际 "
            .. tostring(result and result.reason))
    local count = 0
    for _ in pairs(result) do
        count = count + 1
    end
    H.eq(2, count, "拒绝 result 恰 success/reason 两键（§3.2 冻结 result 面）")
end

local function assert_trace_eq(a, b, msg)
    H.eq(#a, #b, msg .. "（条数）")
    local fields = { "index", "tick", "action_serial", "kind", "unit_id",
        "target_unit_id", "event_start_index", "event_count" }
    for i = 1, #a do
        for _, key in ipairs(fields) do
            H.eq(a[i][key], b[i][key], msg .. " trace[" .. i .. "]." .. key)
        end
    end
end

local function event_kinds(bctx)
    local kinds = {}
    for i, event in ipairs(bctx.events) do
        kinds[i] = event.kind
    end
    return table.concat(kinds, ",")
end

------------------------------------------------------------------
-- ① 静态守卫与加载隔离
------------------------------------------------------------------

H.test("①-1 require 白名单：恰一次 require(\"kernel.util\")（验收 1）", function()
    local src = read_source("kernel/multi/battle_machine.lua")
    local count = 0
    local pos = 1
    while true do
        local s, e = string.find(src, "require(", pos, true)
        if not s then
            break
        end
        count = count + 1
        pos = e + 1
    end
    H.eq(1, count, "源文件 require( 恰一次")
    H.truthy(string.find(src, 'require("kernel.util")', 1, true) ~= nil,
        "唯一 require 即 kernel.util")
end)

H.test("①-2 禁 I/O·os·动态执行·全局态·发布通道（静态扫描）", function()
    local src = read_source("kernel/multi/battle_machine.lua")
    local forbidden = { "io.", "os.", "loadstring", "dofile", "_G", "package.",
        "coroutine", "math.random", "collectgarbage", "publish" }
    for _, token in ipairs(forbidden) do
        H.truthy(string.find(src, token, 1, true) == nil,
            "机器源码不得含通道标记 '" .. token .. "'")
    end
end)

H.test("①-3 require 探针：动态加载期仅请求 kernel.util；公共面恰冻结 API", function()
    local src = read_source("kernel/multi/battle_machine.lua")
    local recorded = {}
    local function fake_require(name)
        recorded[#recorded + 1] = name
        if name == "kernel.util" then
            return util
        end
        error("越权 require: " .. tostring(name))
    end
    local env = setmetatable({ require = fake_require }, { __index = _G })
    local chunk
    if setfenv and loadstring then
        chunk = assert(loadstring(src, "battle_machine_probe"))
        setfenv(chunk, env)
    else
        chunk = assert(load(src, "battle_machine_probe", "t", env))
    end
    local probe = chunk()
    H.eq(1, #recorded, "动态加载仅 require 一次")
    H.eq("kernel.util", recorded[1], "请求名恰 kernel.util")
    local expected = { "new_battle", "advance", "act_attack", "act_guard", "act_wait",
        "act_end", "act_surrender", "act_retreat", "try_end", "replay",
        "default_random", "MAX_TICKS", "GAUGE_THRESHOLD", "MAX_REPLAY_COMMANDS" }
    local actual = {}
    for k, _ in pairs(probe) do
        actual[#actual + 1] = k
    end
    table.sort(actual)
    table.sort(expected)
    H.eq(table.concat(expected, ","), table.concat(actual, ","), "公共面恰冻结成员")
end)

------------------------------------------------------------------
-- ② new_battle 形状矩阵
------------------------------------------------------------------

H.test("②-1 opts/unit 项形状错全矩阵 → invalid_argument", function()
    H.expect_error_code("invalid_argument", machine.new_battle, nil)
    H.expect_error_code("invalid_argument", machine.new_battle, "x")
    H.expect_error_code("invalid_argument", machine.new_battle, { seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle, { units = {}, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle, { units = "u", seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { "u1" }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { team = 1, hp = 3 } }, seed = 1 }) -- 缺 id
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "", team = 1, hp = 3 } }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", hp = 3 } }, seed = 1 }) -- 缺 team
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", team = 1.5, hp = 3 } }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", team = 1, hp = 0 } }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", team = 1, hp = 3.5 } }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", team = 1, hp = 3, max_hp = 0 } }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", team = 1, hp = 3, action_speed = 0 } }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", team = 1, hp = 3, power = -1 } }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", team = 1, hp = 3, extra = 1 } }, seed = 1 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = { { id = "a", team = 1, hp = 3 }, { id = "a", team = 2, hp = 4 } },
            seed = 1 }) -- id 重复
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, unknown_key = true })
end)

H.test("②-2 单位缺省值与 bctx 初始态（max_hp=hp/speed=1/power=0/gauge=0）", function()
    local b = machine.new_battle{
        units = { { id = "x", team = 1, hp = 7 }, { id = "y", team = 2, hp = 9, power = 2 } },
        seed = 1,
    }
    H.eq(7, b.units[1].max_hp, "max_hp 缺省=hp")
    H.eq(1, b.units[1].action_speed, "action_speed 缺省=1")
    H.eq(0, b.units[1].power, "power 缺省=0")
    H.eq(0, b.units[1].action_gauge, "action_gauge 初始 0")
    H.truthy(b.units[1].is_alive and not b.units[1].is_guarding
        and not b.units[1].has_retreated, "初始 is_alive/guard/retreat")
    H.truthy(b.completion == nil, "completion 缺省 nil=无自动终局")
    H.eq(1, b.player_team, "player_team 缺省 1")
    H.eq(machine.MAX_TICKS, b.max_ticks, "max_ticks 缺省 100000")
    H.eq(0, b.tick, "tick 初始 0")
    H.eq(0, b.action_serial, "action_serial 初始 0")
    H.eq("waiting", b.phase, "phase 初始 waiting")
end)

H.test("②-3 bctx 冻结数据面键集（键不越冻结面；nil 值字段不现形）", function()
    local b = new_basic()
    local frozen = { units = true, tick = true, action_serial = true, phase = true,
        outcome = true, acting_unit_id = true, events = true, trace = true,
        random = true, player_team = true, completion = true, max_ticks = true,
        main_committed = true, damage = true }
    for k, _ in pairs(b) do
        H.truthy(frozen[k] == true, "bctx 出现冻结面之外的字段: " .. tostring(k))
    end
    H.truthy(b.outcome == nil, "outcome 初始 nil（未终局，nil 值键不现形）")
    H.truthy(b.acting_unit_id == nil, "acting_unit_id 初始 nil")
    H.truthy(b.damage == nil, "damage 初始 nil（无端口不现形）")
    H.truthy(b.units ~= nil and b.events ~= nil and b.trace ~= nil
        and b.random ~= nil and b.completion ~= nil, "数据面字段在场")
end)

H.test("②-4 random 注入优先；未注入须正整数 seed；注入形状校验", function()
    local src = machine.default_random(9)
    local b = new_basic({ seed = 5, random = src })
    H.truthy(b.random == src, "注入源优先于 seed（同引用存入 bctx.random）")
    H.expect_error_code("invalid_argument", machine.new_battle, { units = basic_units() })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 0 }) -- 0=未播种不作战斗缺省
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = -3 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 2.5 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), random = { next_int = function() return 1 end } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), random = 7 })
end)

H.test("②-5 completion 形状矩阵与 kind 归一/键冻结/个体系不迁", function()
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, completion = 3 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, completion = { bad_key = 1 } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, completion = { win_conditions = "x" } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1,
            completion = { win_conditions = { { kind = "unit_defeated", unit_id = "u2" } } } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1,
            completion = { win_conditions = { { kind = "team_defeated" } } } }) -- 缺 team
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1,
            completion = { lose_conditions = { { kind = "team_alive", team = "1" } } } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1,
            completion = { win_conditions = { { kind = "action_count_reached" } } } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1,
            completion = { win_conditions = { { kind = "action_count_reached",
                action_count = -1 } } } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1,
            completion = { win_conditions = { { kind = "team_defeated", team = 2, pos = 1 } } } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, completion = { max_action_count = -1 } })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, completion = { timeout_outcome = 7 } })
    local b = machine.new_battle{
        units = basic_units(), seed = 1,
        completion = { win_conditions = { { kind = " ALL_ENEMIES_DEFEATED " } } },
    }
    H.eq("all_enemies_defeated", b.completion.win_conditions[1].kind,
        "kind 归一存储（Trim+小写，BattleDefinition.cs:386-389 同构）")
end)

H.test("②-6 damage/player_team/max_ticks 入参校验", function()
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, damage = "port" })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, player_team = 1.5 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, max_ticks = 0 })
    H.expect_error_code("invalid_argument", machine.new_battle,
        { units = basic_units(), seed = 1, max_ticks = 100.5 })
    local b = machine.new_battle{ units = basic_units(), seed = 1,
        player_team = 3, max_ticks = 7, damage = function() return 0 end }
    H.eq(3, b.player_team, "player_team 可注入")
    H.eq(7, b.max_ticks, "max_ticks 可调小")
    H.truthy(type(b.damage) == "function", "damage 端口存入 bctx")
end)

------------------------------------------------------------------
-- ③ 时间轴与就绪选择序
------------------------------------------------------------------

H.test("③-1 逐 tick 推进：speed 1 首就绪于 tick=100；serial/事件/行动者", function()
    local b = new_basic()
    local acting = machine.advance(b)
    H.eq("u1", acting, "同 gauge 同 speed → id 字节序 u1<u2")
    H.eq(100, b.tick, "gauge 0 起步 speed 1 → 100 次 tick 后就绪")
    H.eq(1, b.action_serial, "BeginAction serial++（Timeline.cs:38）")
    H.eq("action", b.phase, "phase=action")
    H.eq("u1", b.acting_unit_id, "acting_unit_id")
    H.eq("action_started", b.events[1].kind, "ActionStarted 事件（Timeline.cs:39）")
    H.eq("u1", b.events[1].unit_id, "事件 unit_id")
end)

H.test("③-2 gauge 优先：等 tick 同刻就绪取 gauge 高者（speed 100 vs 200）", function()
    local b = machine.new_battle{
        units = {
            { id = "slow", team = 1, hp = 5, action_speed = 100 },
            { id = "fast", team = 2, hp = 5, action_speed = 200 },
        },
        seed = 1,
    }
    H.eq("fast", machine.advance(b), "tick1 gauge 200>100 且均≥阈值 → fast 先")
end)

H.test("③-3 speed 优先：等 gauge 时速度高者先（50 vs 100 于 tick2 同达 100）", function()
    local b = machine.new_battle{
        units = {
            { id = "m", team = 1, hp = 5, action_speed = 50 },
            { id = "n", team = 2, hp = 5, action_speed = 100 },
        },
        seed = 1,
    }
    H.eq("n", machine.advance(b), "tick1: n=100 就绪、m=50 未就绪")
    H.truthy(machine.act_attack(b, "n", "m").success, "n 攻击收束（n gauge→0）")
    H.eq("n", machine.advance(b), "tick2: m=100,n=100 等 gauge → speed 100>50 → n 连动")
end)

H.test("③-4 id 字节序终裁：等 gauge 等 speed 按 id 升序，与数组序无关", function()
    local b = machine.new_battle{
        units = {
            { id = "b1", team = 1, hp = 5 },
            { id = "a1", team = 2, hp = 5 },
        },
        seed = 1,
    }
    H.eq("a1", machine.advance(b), "数组序 b1,a1 但 id 字节序 a1 先")
end)

H.test("③-5 死者不积 gauge；守护在本人下次 BeginAction 清除（Timeline.cs:35）", function()
    local b = new_basic({ no_completion = true })
    run_script(b, {
        { kind = "attack", target = "u2" }, -- u1 攻 u2（hp10→5）
        { kind = "attack", target = "u1" }, -- u2 攻 u1
        { kind = "attack", target = "u2" }, -- u1 击杀 u2（无 completion 不终局）
    })
    H.truthy(not b.units[2].is_alive, "u2 已死")
    H.eq(200, b.tick, "三步行动 tick=100,100,200")
    machine.advance(b) -- u1 就绪（死者外唯一单位）
    H.truthy(machine.act_guard(b, "u1").success, "u1 守护")
    H.truthy(b.units[1].is_guarding, "守护已置位")
    machine.advance(b) -- u1 下次就绪
    H.truthy(not b.units[1].is_guarding, "BeginAction 清除守护（Timeline.cs:35）")
end)

------------------------------------------------------------------
-- ④ 预算（验收 7）
------------------------------------------------------------------

H.test("④-1 max_ticks 耗尽 fail(battle_budget_exhausted) 有界且已推进保留", function()
    local b = new_basic({ max_ticks = 10 })
    local ok, err = pcall(machine.advance, b)
    H.falsy(ok, "预算耗尽必须 fail")
    H.eq("battle_budget_exhausted", err.code, "错误码")
    H.eq(10, b.tick, "耗尽前已推进的 tick 保留（C# 异常前逐 tick 突变同构）")
    H.eq(10, b.units[1].action_gauge, "gauge 已按 10 tick 推进")
    H.eq("waiting", b.phase, "phase 不变")
end)

H.test("④-2 预算为每调用独立（C# Timeline.cs:52 maxTicks 形参非全程累计）", function()
    local b = new_basic({ max_ticks = 101, no_completion = true })
    for i = 1, 30 do
        local acting = machine.advance(b)
        local result = machine.act_wait(b, acting)
        H.truthy(result.success, "第 " .. i .. " 轮等待被拒: " .. tostring(result.reason))
        acting = machine.advance(b)
        result = machine.act_wait(b, acting)
        H.truthy(result.success, "第 " .. i .. " 轮第二行动被拒: " .. tostring(result.reason))
    end
    H.eq(3000, b.tick, "30 轮累计 3000 tick ≫ 单调用 101 —— 累计制将已 fail")
end)

H.test("④-3 advance 在已终局/行动中 → fail(invalid_argument)", function()
    local b = new_basic()
    machine.advance(b)
    H.expect_error_code("invalid_argument", machine.advance, b) -- 行动中
    H.truthy(machine.act_surrender(b, b.acting_unit_id).success, "投降终局")
    H.expect_error_code("invalid_argument", machine.advance, b) -- 已终局
end)

------------------------------------------------------------------
-- ⑤ 行动拒绝矩阵
------------------------------------------------------------------

H.test("⑤-1 全行动 API 形状错/未知 unit → fail(invalid_argument)", function()
    local b = new_basic()
    local fns = { machine.act_attack, machine.act_guard, machine.act_wait,
        machine.act_end, machine.act_surrender, machine.act_retreat }
    for _, fn in ipairs(fns) do
        H.expect_error_code("invalid_argument", fn, b, 7)
        H.expect_error_code("invalid_argument", fn, b, nil)
        H.expect_error_code("invalid_argument", fn, b, "")
        H.expect_error_code("invalid_argument", fn, b, "zz") -- 未知 unit
    end
    H.expect_error_code("invalid_argument", machine.act_attack, b, "u1", 7)
    H.expect_error_code("invalid_argument", machine.act_attack, b, "u1", "zz")
end)

H.test("⑤-2 waiting 态行动 → no_unit_acting；非行动者 → not_acting_unit", function()
    local b = new_basic()
    assert_reject(machine.act_attack, "no_unit_acting", b, "u1", "u2")
    assert_reject(machine.act_guard, "no_unit_acting", b, "u1")
    assert_reject(machine.act_wait, "no_unit_acting", b, "u1")
    assert_reject(machine.act_end, "no_unit_acting", b, "u1")
    assert_reject(machine.act_retreat, "no_unit_acting", b, "u1")
    machine.advance(b) -- u1 行动中
    assert_reject(machine.act_attack, "not_acting_unit", b, "u2", "u1")
    assert_reject(machine.act_retreat, "not_acting_unit", b, "u2")
end)

H.test("⑤-3 主行动已提交位：attack/guard/retreat 拒、wait/end 放行（Actions.cs:635 门）", function()
    local b = new_basic()
    machine.advance(b)
    b.main_committed = true -- 单测直设簿记位（机器内无留位路径，防御面验证）
    assert_reject(machine.act_attack, "main_action_committed", b, "u1", "u2")
    assert_reject(machine.act_guard, "main_action_committed", b, "u1")
    assert_reject(machine.act_retreat, "main_action_committed", b, "u1")
    H.truthy(machine.act_wait(b, "u1").success, "wait 不受主行动位限制")
    machine.advance(b)
    b.main_committed = true
    H.truthy(machine.act_end(b, b.acting_unit_id).success, "end 同放行")
end)

H.test("⑤-4 目标校验：死亡目标 target_not_alive；自指 target_not_enemy", function()
    local b = new_basic({ no_completion = true })
    run_script(b, {
        { kind = "attack", target = "u2" },
        { kind = "attack", target = "u1" },
        { kind = "attack", target = "u2" }, -- u2 死（无 completion 不终局）
    })
    machine.advance(b)
    assert_reject(machine.act_attack, "target_not_alive", b, "u1", "u2")
    local b2 = new_basic()
    machine.advance(b2)
    assert_reject(machine.act_attack, "target_not_enemy", b2, "u1", "u1")
end)

H.test("⑤-5 行动者死亡（手术构造）→ acting_unit_defeated", function()
    local b = new_basic()
    machine.advance(b)
    b.units[1].is_alive = false -- 单测手术：行动者被外部效果击杀态
    assert_reject(machine.act_wait, "acting_unit_defeated", b, "u1")
    assert_reject(machine.act_attack, "acting_unit_defeated", b, "u1", "u2")
end)

H.test("⑤-6 已终局一切行动 result 拒绝（验收 3）", function()
    local b = new_basic()
    machine.advance(b)
    H.truthy(machine.act_surrender(b, b.acting_unit_id).success, "投降")
    H.eq("ended", b.phase, "phase=ended")
    assert_reject(machine.act_attack, "battle_ended", b, "u1", "u2")
    assert_reject(machine.act_guard, "battle_ended", b, "u1")
    assert_reject(machine.act_wait, "battle_ended", b, "u1")
    assert_reject(machine.act_end, "battle_ended", b, "u1")
    assert_reject(machine.act_retreat, "battle_ended", b, "u1")
    assert_reject(machine.act_surrender, "battle_ended", b, "u1")
end)

------------------------------------------------------------------
-- ⑥ damage 双来源
------------------------------------------------------------------

H.test("⑥-1 缺省策略＝零随机零修正直伤 attacker.power（守护不折减）", function()
    local b = new_basic()
    run_script(b, {
        { kind = "wait" },  -- u1 让先
        { kind = "guard" }, -- u2 守护（is_guarding=true）
    })
    H.truthy(b.units[2].is_guarding, "u2 守护中")
    machine.advance(b) -- u1 就绪
    local hp_before = b.units[2].hp
    H.truthy(machine.act_attack(b, "u1", "u2").success, "u1 攻击守护中的 u2")
    H.eq(hp_before - 5, b.units[2].hp, "伤害=u1.power=5（守护 0.5 乘数不迁，§3.2 修订）")
end)

H.test("⑥-2 缺省策略零随机消耗：整场战斗 bctx.random.seq 不动", function()
    local reference = machine.default_random(42)
    local initial_seq = reference.seq
    local b = new_basic({ seed = 42 })
    run_script(b, BASIC_SCRIPT)
    H.eq("win", b.outcome, "战斗正常终局")
    H.eq(initial_seq, b.random.seq, "规则面+缺省伤害全程零随机抽取（§3.2 修订）")
end)

H.test("⑥-3 端口全权：入参恒等、自读 bctx.random 可推进序列", function()
    local seen = nil
    local b = new_basic{
        seed = 11,
        damage = function(ctx, attacker, target)
            seen = { ctx = ctx, attacker = attacker, target = target }
            return ctx.random.next_int(1, 7) -- 端口自读注入源
        end,
    }
    machine.advance(b)
    local seq_before = b.random.seq
    H.truthy(machine.act_attack(b, "u1", "u2").success, "攻击成功")
    H.truthy(seen.ctx == b and seen.attacker == b.units[1] and seen.target == b.units[2],
        "端口收到 (bctx, attacker, target) 恒等引用")
    H.truthy(b.random.seq ~= seq_before, "端口抽取推进序列")
end)

H.test("⑥-4 端口返回域校验：非负整数之外 fail(invalid_argument)", function()
    local bad_values = { -1, 1.5, "3", nil, true }
    for _, bad in ipairs(bad_values) do
        local b = new_basic{ seed = 1, damage = function() return bad end }
        machine.advance(b)
        H.expect_error_code("invalid_argument", machine.act_attack, b, "u1", "u2")
    end
end)

H.test("⑥-5 端口击杀行动者 → 收束（Collapse :124-141）且命令照记恰一条", function()
    local b = new_basic{
        seed = 1,
        damage = function(ctx, attacker, target)
            target.is_alive = false
            attacker.is_alive = false -- 端口经 bctx 全权施加：反杀行动者
            return 0
        end,
    }
    machine.advance(b)
    local result = machine.act_attack(b, "u1", "u2")
    H.truthy(result.success, "端口击杀行动者仍成功（命令照记，C# :176-178 同构）")
    H.eq(1, #b.trace, "恰一条 trace（成功结果=一条命令轨迹不变量）")
    H.truthy(not b.units[1].is_alive and not b.units[2].is_alive, "双方均亡")
    H.truthy(string.find(event_kinds(b), "action_ended", 1, true) ~= nil,
        "行动已收束（action_ended 事件）")
    H.eq("ended", b.phase, "收束后终局评估（本例带 completion：双亡 → win）")
    H.eq("win", b.outcome, "评估在收束路径照常运行（Collapse :137 同构）")
end)

------------------------------------------------------------------
-- ⑦ 终局恰一次
------------------------------------------------------------------

H.test("⑦-1 try_end 归一白名单；二次 no-op 返回 false 不改写（验收 3）", function()
    local b = new_basic()
    H.truthy(machine.try_end(b, " WIN "), "归一大写+空白 → win")
    H.eq("win", b.outcome, "outcome 归一")
    H.eq("ended", b.phase, "phase=ended")
    H.falsy(b.acting_unit_id, "行动者清空（BattleState.cs:263）")
    local events_before = #b.events
    H.falsy(machine.try_end(b, "lose"), "二次 try_end → false")
    H.eq("win", b.outcome, "outcome 不改写")
    H.eq(events_before, #b.events, "事件不再追加（恰一次）")
    local ended = b.events[#b.events]
    H.eq("battle_ended", ended.kind, "BattleEnded 事件")
    H.eq("", ended.unit_id, "BattleEnded unit_id 空串（C# BattleState.cs:264）")
    H.eq("win", ended.detail, "detail=outcome")
end)

H.test("⑦-2 未知/非字符串 outcome → fail(invalid_argument)", function()
    local b = new_basic()
    H.expect_error_code("invalid_argument", machine.try_end, b, "draw")
    H.expect_error_code("invalid_argument", machine.try_end, b, "  ")
    H.expect_error_code("invalid_argument", machine.try_end, b, nil)
    H.expect_error_code("invalid_argument", machine.try_end, b, 7)
end)

H.test("⑦-3 surrender：waiting 态直接终局 lose；trace 记录；事件含 battle_ended", function()
    local b = new_basic()
    H.truthy(machine.act_surrender(b, "u1").success, "任意时刻（不必在行动中）投降")
    H.eq("lose", b.outcome, "surrender → lose（Actions.cs:515）")
    H.eq(1, #b.trace, "trace 恰一条")
    H.eq("surrender", b.trace[1].kind, "trace kind=surrender")
    H.eq(1, b.trace[1].event_count, "event_count=1（battle_ended）")
end)

------------------------------------------------------------------
-- ⑧ completion 5 种与 retreat 裁决
------------------------------------------------------------------

H.test("⑧-1 all_enemies_defeated → win（击杀即评）", function()
    local b = new_basic()
    run_script(b, BASIC_SCRIPT)
    H.eq("win", b.outcome, "敌全灭 → win")
    H.eq("ended", b.phase, "终局 phase")
    H.truthy(string.find(event_kinds(b), "battle_ended", 1, true) ~= nil, "battle_ended 事件")
end)

H.test("⑧-2 player_team_defeated → lose", function()
    local b = machine.new_battle{
        units = {
            { id = "weak", team = 1, hp = 3, power = 1 },
            { id = "strong", team = 2, hp = 20, power = 10 },
        },
        seed = 1,
        completion = basic_completion(),
    }
    -- 就绪序按 id 字节序："strong"<"weak" → strong 先动
    local acting = machine.advance(b)
    H.eq("strong", acting, "id 字节序 strong 先于 weak")
    H.truthy(machine.act_attack(b, acting, "weak").success, "strong 攻 weak（3→0）")
    H.eq("lose", b.outcome, "玩家队全灭 → lose（Evaluator.cs:37-41 任一 lose 条件）")
end)

H.test("⑧-3 team_defeated{team=2} → win；空队量词空真（All 空集，C# :72-73）", function()
    local b = machine.new_battle{
        units = basic_units(), seed = 1,
        completion = { win_conditions = { { kind = "team_defeated", team = 2 } } },
    }
    run_script(b, BASIC_SCRIPT)
    H.eq("win", b.outcome, "2 队全灭 → win")
    local vacuous = machine.new_battle{
        units = basic_units(), seed = 1,
        completion = { win_conditions = { { kind = "team_defeated", team = 3 } } },
    }
    run_script(vacuous, { { kind = "wait" } })
    H.eq("win", vacuous.outcome, "无 3 队单位 → All 空真 → 首次行动结束即 win")
end)

H.test("⑧-4 team_alive{team=1} → win（Any 量词，C# :74-75）", function()
    local b = machine.new_battle{
        units = basic_units(), seed = 1,
        completion = { win_conditions = { { kind = "team_alive", team = 1 } } },
    }
    run_script(b, { { kind = "wait" } })
    H.eq("win", b.outcome, "1 队有人存活 → Any 真 → win")
end)

H.test("⑧-5 action_count_reached{2} → timeout 于 serial=2；max=0 于首次行动后", function()
    local b = machine.new_battle{
        units = basic_units(), seed = 1,
        completion = { max_action_count = 2 },
    }
    run_script(b, { { kind = "wait" }, { kind = "wait" } })
    H.eq("timeout", b.outcome, "serial 2≥2 → timeout（Evaluator.cs:43-53）")
    local b0 = machine.new_battle{
        units = basic_units(), seed = 1,
        completion = { max_action_count = 0 },
    }
    run_script(b0, { { kind = "wait" } })
    H.eq("timeout", b0.outcome, "serial 1≥0 → 首次行动结束即 timeout")
end)

H.test("⑧-6 timeout_outcome 归一与未知回落 timeout（C# :47-52）", function()
    local b = machine.new_battle{
        units = basic_units(), seed = 1,
        completion = { max_action_count = 1, timeout_outcome = " RETREAT " },
    }
    run_script(b, { { kind = "wait" } })
    H.eq("retreat", b.outcome, "自定义 timeout_outcome 归一生效")
    local b2 = machine.new_battle{
        units = basic_units(), seed = 1,
        completion = { max_action_count = 1, timeout_outcome = "nonsense" },
    }
    run_script(b2, { { kind = "wait" } })
    H.eq("timeout", b2.outcome, "未知 timeout_outcome 回落 timeout")
end)

H.test("⑧-7 retreat：玩家队撤退仍可终局（completion=nil 亦然，合同 §3.2 明文）", function()
    local b = new_basic({ no_completion = true })
    machine.advance(b)
    H.truthy(machine.act_retreat(b, "u1").success, "玩家队 u1 撤退")
    H.eq("retreat", b.outcome, "撤退 → retreat 终局（Evaluator.cs:26-29 检查序首位）")
    H.truthy(b.units[1].has_retreated, "has_retreated 置位")
    H.eq("retreat", b.trace[1].kind, "trace kind=retreat")
end)

H.test("⑧-8 敌方撤退不触发终局（评估器只认玩家队；战斗继续）", function()
    local b = new_basic({ no_completion = true })
    run_script(b, { { kind = "wait" } }) -- u1 让先
    H.eq("u2", machine.advance(b), "u2 行动")
    H.truthy(machine.act_retreat(b, "u2").success, "敌方 u2 撤退")
    H.truthy(b.units[2].has_retreated, "has_retreated 置位")
    H.falsy(b.outcome, "玩家队未撤退 → 不终局")
    H.eq("waiting", b.phase, "战斗继续")
    H.eq("u1", machine.advance(b), "时间轴继续选择（C# GetLivingUnits 不过滤撤退者同构）")
end)

H.test("⑧-9 win 先于 lose（同回合双达取 win，Evaluator.cs:31-41 检查序）", function()
    local b = new_basic{
        completion = {
            win_conditions = { { kind = "all_enemies_defeated" } },
            lose_conditions = { { kind = "player_team_defeated" } },
        },
        seed = 1,
        damage = function(ctx, attacker, target) -- 端口全权：同击双亡
            target.is_alive = false
            attacker.is_alive = false
            return 0
        end,
    }
    machine.advance(b)
    H.truthy(machine.act_attack(b, "u1", "u2").success, "同击双亡行动")
    H.eq("win", b.outcome, "win 条件先评 → win 而非 lose")
end)

------------------------------------------------------------------
-- ⑨ 确定性与重放（验收 2）
------------------------------------------------------------------

H.test("⑨-1 同 seed 同命令序列两次运行 trace 逐项一致", function()
    local a = new_basic({ seed = 4242 })
    local c = new_basic({ seed = 4242 })
    run_script(a, BASIC_SCRIPT)
    run_script(c, BASIC_SCRIPT)
    assert_trace_eq(a.trace, c.trace, "同 seed 同脚本两次运行")
    H.eq(a.outcome, c.outcome, "终局一致")
    H.eq(event_kinds(a), event_kinds(c), "事件序列一致")
end)

H.test("⑨-2 注入随机消耗端口下同 seed 仍逐项一致（伤害曲线归宿主端口）", function()
    local make_with_port = function()
        return new_basic{
            seed = 77,
            damage = function(ctx) return ctx.random.next_int(1, 7) end,
        }
    end
    local a = make_with_port()
    local c = make_with_port()
    run_script(a, BASIC_SCRIPT)
    run_script(c, BASIC_SCRIPT)
    assert_trace_eq(a.trace, c.trace, "随机伤害端口同 seed 确定性")
    H.eq(a.outcome, c.outcome, "终局一致")
end)

H.test("⑨-3 重放：新 bctx 重放录得 trace → success/终局一致/重生成 trace 一致", function()
    local a = new_basic({ seed = 42 })
    run_script(a, BASIC_SCRIPT)
    local commands = util.deepcopy(a.trace)
    local fresh = new_basic({ seed = 42 })
    local result = machine.replay(fresh, commands)
    H.truthy(result.success, "重放成功: " .. tostring(result.error))
    H.eq(3, result.executed, "executed=命令数")
    H.eq("win", fresh.outcome, "重放终局一致")
    assert_trace_eq(a.trace, fresh.trace, "重生成 trace 逐项一致")
    H.eq(17, fresh.units[1].hp, "重放状态一致（u1 hp 20-3=17）")
    H.eq(event_kinds(a), event_kinds(fresh), "事件序列一致")
end)

H.test("⑨-4 篡改矩阵：index 非递增/tick 篡改/目标篡改均失败并给 failed_index+error", function()
    local a = new_basic({ seed = 42 })
    run_script(a, BASIC_SCRIPT)
    -- index 非严格递增（ReplayRunner.cs:36-47）
    local cmds1 = util.deepcopy(a.trace)
    cmds1[2].index = 1
    local r1 = machine.replay(new_basic({ seed = 42 }), cmds1)
    H.falsy(r1.success, "index 非递增失败")
    H.eq(1, r1.executed, "executed=失败前已执行条数")
    H.eq(1, r1.failed_index, "failed_index=失败命令 0 基位置（C# failedCommand 语义）")
    H.truthy(string.find(r1.error, "strictly increasing", 1, true) ~= nil, "错误消息")
    -- tick 篡改 → 重生成 trace 与命令逐字段不一致（FindMismatch）
    local cmds2 = util.deepcopy(a.trace)
    cmds2[2].tick = 999
    local r2 = machine.replay(new_basic({ seed = 42 }), cmds2)
    H.falsy(r2.success, "tick 篡改失败")
    H.eq(1, r2.executed, "失败前已执行 1 条")
    H.eq(1, r2.failed_index, "failed_index 指向第 2 条（0 基）")
    H.truthy(string.find(r2.error, "tick mismatch", 1, true) ~= nil, "mismatch 消息")
    -- 目标篡改为同队 → 行动拒绝转失败
    local cmds3 = util.deepcopy(a.trace)
    cmds3[1].target_unit_id = "u1"
    local r3 = machine.replay(new_basic({ seed = 42 }), cmds3)
    H.falsy(r3.success, "目标篡改失败")
    H.eq(0, r3.executed, "失败前已执行 0 条")
    H.eq("target_not_enemy", r3.error, "拒绝 token 作 error")
end)

H.test("⑨-5 surrender/retreat 必末条（ReplayRunner.cs:54-68）", function()
    -- event_start 口径：BeginAction 先记 action_started（events[1]），attack 命令事件自
    -- index 1 起（damaged+action_ended=2）；surrender/retreat 自 index 3 起。
    local commands = {
        { index = 1, tick = 100, action_serial = 1, kind = "attack",
            unit_id = "u1", target_unit_id = "u2",
            event_start_index = 1, event_count = 2 },
        -- surrender 自 waiting 态直发（任意时刻，Actions.cs:505-522）：不推进 → serial 仍 1
        { index = 2, tick = 100, action_serial = 1, kind = "surrender",
            unit_id = "u2", event_start_index = 3, event_count = 1 },
        { index = 3, tick = 100, action_serial = 3, kind = "wait",
            unit_id = "u1", event_start_index = 0, event_count = 0 },
    }
    local r = machine.replay(new_basic({ seed = 42 }), util.deepcopy(commands))
    H.falsy(r.success, "surrender 非末条失败")
    H.eq(2, r.executed, "已执行 2 条（含 surrender）")
    H.eq(2, r.failed_index, "failed_index=下一条命令 0 基位置（C# :56-60 Failed(i+1,...)）")
    H.eq("Surrender must be the final replay command.", r.error, "错误消息（C# :59 同文）")
    commands[2].kind = "retreat"
    -- retreat 须在行动中（EnsureAction 推进：serial 1+1=2，就绪序 u2；BeginAction 另记
    -- action_started=events[4] → retreat 事件自 index 4 起）
    commands[2].action_serial = 2
    commands[2].event_start_index = 4
    -- 敌方撤退不终局（组⑧-8）：事件恰 retreated+action_ended=2
    commands[2].event_count = 2
    local r2 = machine.replay(new_basic({ seed = 42 }), util.deepcopy(commands))
    H.falsy(r2.success, "retreat 非末条失败")
    H.eq("Retreat must be the final replay command.", r2.error, "错误消息（C# :67 同文）")
end)

H.test("⑨-6 trace 非空前检 / commands 形状 / 不支持命令种类", function()
    local b = new_basic({ seed = 42 })
    run_script(b, { { kind = "wait" } })
    local r = machine.replay(b, {}) -- 同一 bctx 已有 trace
    H.falsy(r.success, "trace 非空 → 拒绝重放")
    H.eq(0, r.executed, "executed=0")
    H.truthy(r.failed_index == nil, "failed_index=nil（C# Failed(0,null,...)）")
    H.truthy(string.find(r.error, "trace entries", 1, true) ~= nil, "错误消息")
    H.expect_error_code("invalid_argument", machine.replay, new_basic({ seed = 1 }), "x")
    H.expect_error_code("invalid_argument", machine.replay, new_basic({ seed = 1 }), { x = 1 })
    local single = { { index = 1, tick = 100, action_serial = 1, kind = "cast_skill",
        unit_id = "u1", event_start_index = 0, event_count = 0 } }
    local r2 = machine.replay(new_basic({ seed = 1 }), single)
    H.falsy(r2.success, "不支持种类失败")
    H.eq("Unsupported battle replay command 'cast_skill'.", r2.error,
        "C# :98 默认分支同文")
end)

H.test("⑨-7 commands 超预算域 100000 → fail(battle_budget_exhausted)（§3.7 同预算域）", function()
    local many = {}
    for i = 1, machine.MAX_REPLAY_COMMANDS + 1 do
        many[i] = { index = i, tick = 0, action_serial = 0, kind = "wait",
            unit_id = "u1", event_start_index = 0, event_count = 0 }
    end
    H.expect_error_code("battle_budget_exhausted", machine.replay,
        new_basic({ seed = 1 }), many)
end)

H.test("⑨-8 重放内时间轴预算耗尽 → 失败 result（C# catch InvalidOperationException 同构）", function()
    local b = machine.new_battle{
        units = basic_units(), seed = 1, max_ticks = 1,
        completion = basic_completion(),
    }
    local command = { index = 1, tick = 100, action_serial = 1, kind = "wait",
        unit_id = "u1", event_start_index = 0, event_count = 2 }
    local r = machine.replay(b, { command })
    H.falsy(r.success, "重放内推进预算耗尽 → 失败")
    H.eq(0, r.executed, "executed=0")
    H.eq(0, r.failed_index, "failed_index=0")
    H.truthy(string.find(r.error, "预算", 1, true) ~= nil,
        "error 携带预算耗尽消息（实际 " .. tostring(r.error) .. "）")
end)

H.test("⑨-9 replay random 重注入：形状校验与写回 bctx.random", function()
    local a = new_basic({ seed = 42 })
    run_script(a, BASIC_SCRIPT)
    local fresh = new_basic({ seed = 42 })
    local src = machine.default_random(99)
    local r = machine.replay(fresh, util.deepcopy(a.trace), src)
    H.truthy(r.success, "重放成功")
    H.truthy(fresh.random == src, "random 写回 bctx.random")
    H.expect_error_code("invalid_argument", machine.replay,
        new_basic({ seed = 1 }), {}, { nope = 1 })
end)

------------------------------------------------------------------
-- ⑩ 随机源与存档往返（§3.5/验收 2；存档坏状态机器面）
------------------------------------------------------------------

-- 冻结递推式的独立第二实现（逐位异或，非机器的半字拼装路径）——互证用。
local function ref_bits_xor(a, b)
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

local function ref_mul32(a, b)
    -- a*b mod 2^32：a*b = ah*bh*2^32 + (ah*bl + al*bh)*2^16 + al*bl（首项被截断域吸收）
    local ah = math.floor(a / 65536)
    local al = a % 65536
    local bh = math.floor(b / 65536)
    local bl = b % 65536
    local cross = (ah * bl + al * bh) % 65536
    return (al * bl + cross * 65536) % 4294967296
end

local function ref_mix(seed)
    local v = ref_bits_xor(ref_mul32(seed % 4294967296, 16777619), 2654435769)
    if v == 0 then
        return 1
    end
    return v
end

local function ref_advance(x)
    x = ref_bits_xor(x, (x * 8192) % 4294967296)       -- x ^= x<<13
    x = ref_bits_xor(x, math.floor(x / 131072))        -- x ^= x>>17
    x = ref_bits_xor(x, (x * 32) % 4294967296)         -- x ^= x<<5
    return x
end

H.test("⑩-1 递推式互证：混出初值与三步序列逐值一致（先推进后取值）", function()
    local src = machine.default_random(7)
    H.eq(ref_mix(7), src.seq, "混出初值字（seq 即序列位置）")
    local expected = ref_mix(7)
    for i = 1, 3 do
        expected = ref_advance(expected)
        H.truthy(math.abs(src.next_double() - expected / 4294967296) < 1e-15,
            "第 " .. i .. " 步 next_double 逐值一致")
        H.eq(expected, src.seq, "seq 跟随递推")
    end
end)

H.test("⑩-2 next_int 含下不含上（IRandomService.cs:5-6）与入参域", function()
    local src = machine.default_random(3)
    H.eq(1 + ref_advance(ref_mix(3)) % 6, src.next_int(1, 7), "next_int 与独立实现一致")
    for _ = 1, 50 do
        H.eq(3, src.next_int(3, 4), "宽度 1 区间恒返回下界")
    end
    for _ = 1, 50 do
        local v = src.next_int(-5, 6)
        H.truthy(v >= -5 and v < 6, "负区间含下不含上")
    end
    H.expect_error_code("invalid_argument", src.next_int, 5, 5)
    H.expect_error_code("invalid_argument", src.next_int, 6, 2)
    H.expect_error_code("invalid_argument", src.next_int, 1.5, 7)
    H.expect_error_code("invalid_argument", src.next_int, 1, 2147483648) -- 超 int32 上界
end)

H.test("⑩-3 同 seed 同序列；seed=0 未播种抽取即 fail；构造域校验", function()
    local a = machine.default_random(123)
    local b = machine.default_random(123)
    for i = 1, 5 do
        H.eq(a.next_int(0, 1000), b.next_int(0, 1000), "第 " .. i .. " 抽逐值一致")
    end
    local unseeded = machine.default_random(0)
    H.expect_error_code("invalid_argument", unseeded.next_double)
    H.expect_error_code("invalid_argument", machine.default_random, -1)
    H.expect_error_code("invalid_argument", machine.default_random, 2.5)
    H.expect_error_code("invalid_argument", machine.default_random, "x")
end)

H.test("⑩-4 深拷贝纯态：pairs 恰 {seed,seq} 且无元表（§3.5 无函数无环）", function()
    local b = new_basic({ seed = 55 })
    machine.advance(b)
    H.truthy(machine.act_attack(b, "u1", "u2").success, "推进一场")
    local deep = util.deepcopy(b)
    local keys = {}
    for k, _ in pairs(deep.random) do
        keys[#keys + 1] = k
    end
    table.sort(keys)
    H.eq("seed,seq", table.concat(keys, ","), "deepcopy 后 random 恰两键")
    H.truthy(getmetatable(deep.random) == nil, "纯态无元表（函数不入拷贝）")
    H.eq(#b.trace, #deep.trace, "trace 随档完整")
end)

H.test("⑩-5 恢复配方实跑：快照恰两键、就地重绑、续抽逐值一致（验收 2）", function()
    -- 不中断参照：前 3 抽后记录续抽 3 值
    local continuous = machine.default_random(88)
    for _ = 1, 3 do
        continuous.next_int(1, 1000)
    end
    local expected_tail = {}
    for i = 1, 3 do
        expected_tail[i] = continuous.next_int(1, 1000)
    end
    -- 模拟存档往返：中断源取前 3 抽 → pairs 纯态快照 → 恢复（就地重绑）→ 续抽
    local interrupted = machine.default_random(88)
    for _ = 1, 3 do
        interrupted.next_int(1, 1000)
    end
    local snapshot = {}
    for k, v in pairs(interrupted) do
        snapshot[k] = v
    end
    local count = 0
    for _, _ in pairs(snapshot) do
        count = count + 1
    end
    H.eq(2, count, "快照恰 {seed,seq} 两键（元表函数不现形）")
    local restored = machine.default_random(snapshot)
    H.truthy(restored == snapshot, "恢复形态就地重绑返回表本体")
    for i = 1, 3 do
        H.eq(expected_tail[i], restored.next_int(1, 1000),
            "恢复后第 " .. i .. " 抽与不中断一致")
    end
    -- 快照形状校验矩阵
    H.expect_error_code("invalid_argument", machine.default_random, { seed = 1 })
    H.expect_error_code("invalid_argument", machine.default_random,
        { seed = 1, seq = 1, extra = true })
    H.expect_error_code("invalid_argument", machine.default_random,
        { seed = -1, seq = 1 })
    H.expect_error_code("invalid_argument", machine.default_random,
        { seed = 1, seq = 4294967296 })
    H.expect_error_code("invalid_argument", machine.default_random,
        { seed = 1, seq = 2.5 })
end)

H.test("⑩-6 中断存档续跑到终局：trace 与不中断逐项一致（§3.5 往返断言）", function()
    local full = new_basic({ seed = 4242 })
    run_script(full, BASIC_SCRIPT)
    local part = new_basic({ seed = 4242 })
    run_script(part, { BASIC_SCRIPT[1] })
    local deep = util.deepcopy(part)
    deep.random = machine.default_random(deep.random) -- 恢复配方（就地重绑）
    run_script(deep, { BASIC_SCRIPT[2], BASIC_SCRIPT[3] })
    assert_trace_eq(full.trace, deep.trace, "中断续跑 trace 逐项一致")
    H.eq(full.outcome, deep.outcome, "终局一致")
    H.eq(event_kinds(full), event_kinds(deep), "事件序列一致")
end)

H.test("⑩-7 存档坏状态机器面：restore 后 bctx 形状守卫逐条拒绝", function()
    H.expect_error_code("invalid_argument", machine.advance, nil)
    H.expect_error_code("invalid_argument", machine.advance, 7)
    H.expect_error_code("invalid_argument", machine.advance, {})
    local broken_variants = {
        ["phase"] = function(ctx) ctx.phase = "bogus" end,
        ["units"] = function(ctx) ctx.units = nil end,
        ["events"] = function(ctx) ctx.events = nil end,
        ["trace"] = function(ctx) ctx.trace = nil end,
        ["max_ticks"] = function(ctx) ctx.max_ticks = 0 end,
        ["player_team"] = function(ctx) ctx.player_team = "x" end,
        ["outcome"] = function(ctx) ctx.outcome = "draw" end,
        ["action_serial"] = function(ctx) ctx.action_serial = 0.5 end,
    }
    for name, break_fn in pairs(broken_variants) do
        local ctx = new_basic()
        break_fn(ctx)
        H.expect_error_code("invalid_argument", machine.advance, ctx)
        local ctx2 = new_basic()
        break_fn(ctx2)
        H.expect_error_code("invalid_argument", machine.try_end, ctx2, "win")
        local ctx3 = new_basic()
        break_fn(ctx3)
        H.expect_error_code("invalid_argument", machine.act_surrender, ctx3, "u1")
        local ctx4 = new_basic()
        break_fn(ctx4)
        H.expect_error_code("invalid_argument", machine.replay, ctx4, {})
    end
end)

H.test("⑩-8 双实例零共享态（机器零全局态动态证明）", function()
    local a = new_basic({ seed = 1 })
    local c = new_basic({ seed = 1 })
    run_script(a, { BASIC_SCRIPT[1] })
    H.eq(0, c.tick, "b 未被 a 推进污染")
    H.eq(0, #c.trace, "b trace 为空")
    H.eq(0, c.units[2].action_gauge, "b 单位态未被污染")
    H.eq(0, #c.events, "b 事件为空")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-BATTLE-MACHINE PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
