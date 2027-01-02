-- tests/test_world_random.lua -- 世界事件随机源与确定性序列专项（任务 A）。
-- 合同：.zcode/world-events-contract.md §3.1（冻结 API）/§3.6（错误模型）/§4.1（专项
-- 用例清单）/§7。不接 run_tests.lua（§5.1 接线归最终集成者）；独立定向运行，文件尾
-- 输出 TESTS-WORLD-RANDOM 汇总行（收尾协议同 test_multi_clock.lua 先例）。
--
-- 固化向量（V1/V2/V3/V4 与推进行 F/G）来源：本批以 Python 按语义冻结源
-- EventDefinitions.cs:177-187 逐式模拟（uint32：v=seed；v=v*16777619^seq；
-- v=v*16777619^total；v mod bound）手工推导，并以「16 位高低半字分块」同一分解
-- 对 20000 组随机样形与直算互证一致后固化为常量。向量与运行进程无关，断言逐值
-- 一致即同时证明「同 (seed,action_seq,total,bound) 跨次运行逐值一致」（§4.1）。
--
-- 用例组（§4.1 全覆盖）：
--   ① 确定性：同元组跨次调用/跨次运行逐值一致（固化向量 V1/V2/V3/V4 + 同进程重复）
--   ② 推进改变序列：action_seq 单独推进 / total 单独推进各自改变输出行（固化行 F/G）
--   ③ seed=0 未播种语义与 ensure_seed 恰一次（1 起步）；非法 random/state/返回值拒绝
--   ④ restore_seed 兜底（有效种子零触碰；0/负/nil/非整数 → 兜底播种恰一次）
--   ⑤ hash 参数校验：bound≤0/负数/非整数/±inf/NaN 与 seed/action_seq/total 非法逐条 fail
--   ⑥ 固定源注入下全程无系统随机（math.random/randomseed/os.time 零调用）+ 整条序列固化 V1
--   ⑦ 32 位分块乘法无精度溢出：大 seed 抽样与手工分步推导一致；并证朴素双精度乘法确失真
--   ⑧ require 白名单恰 kernel/util.lua + 清缓存加载隔离（legacy 十键/expr/位库零加载）

-- 从本文件位置推导项目根并前置 package.path（独立运行不依赖 CWD；runner 已设则幂等）。
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT_DIR = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT_DIR .. "/?.lua;" .. ROOT_DIR .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local world_random = require("kernel.multi.world_random")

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

-- 计数注入源：记录每次 next_int(min,max) 调用参数并恒返回固定值（§3.1 注入口径）。
local function make_source(return_value, log)
    return {
        next_int = function(min, max)
            log[#log + 1] = { min = min, max = max }
            return return_value
        end,
    }
end

------------------------------------------------------------------
-- 固化向量（手工推导常量，见文件头说明）
------------------------------------------------------------------

-- V1：seed=2147483647（C# int.MaxValue）、bound=100；第 k 次掷点前
--   action_seq=total=k-1（计数器在掷点后自增，EventDefinitions.cs:153-154）；k=1..10。
local V1_SEED = 2147483647
local V1 = { 31, 13, 71, 49, 59, 41, 99, 69, 71, 53 }

-- V2：seed=20261122、bound=997 的交叉行 {action_seq, total, 期望值}。
local V2_SEED = 20261122
local V2 = { { 0, 0, 943 }, { 1, 0, 49 }, { 0, 1, 944 }, { 2, 0, 737 },
             { 0, 2, 941 }, { 5, 7, 639 }, { 7, 5, 431 } }

-- F/G：seed=20261122、bound=997 的单计数器 0..6 推进行（下标 = 计数值 + 1）。
local F_ROWS = { 943, 49, 737, 840, 531, 634, 325 }   -- total 恒 0，action_seq=i
local G_ROWS = { 943, 944, 941, 942, 947, 948, 945 }  -- action_seq 恒 0，total=i

------------------------------------------------------------------
-- ① 确定性（§4.1：同 (seed,action_seq,total,bound) 跨次运行逐值一致）
------------------------------------------------------------------

H.test("① 确定性：固化向量逐值一致 + 同进程重复调用一致", function()
    for k = 1, 10 do
        local expected = V1[k]
        H.eq(expected, world_random.hash(V1_SEED, k - 1, k - 1, 100),
            "V1 第 " .. k .. " 点（固化常量，跨次运行同值）")
        H.eq(expected, world_random.hash(V1_SEED, k - 1, k - 1, 100),
            "V1 第 " .. k .. " 点同进程重复调用一致")
    end
    for _, row in ipairs(V2) do
        H.eq(row[3], world_random.hash(V2_SEED, row[1], row[2], 997),
            "V2 (seq=" .. row[1] .. ",total=" .. row[2] .. ")")
    end
    -- 其他域手工推导抽样：换 bound / 全零链 / 小值链 / 大 seed 半字边界 / seed>2^32 截断
    H.eq(1, world_random.hash(V1_SEED, 3, 3, 7),
        "V1 第 4 点同元组换 bound=7（同值 71 的元组在 7 域的独立推导值）")
    H.eq(0, world_random.hash(0, 0, 0, 7),
        "全零链手工推导：0 乘异或链恒 0 → 0 mod 7")
    H.eq(6, world_random.hash(1, 2, 3, 10),
        "小值链手工推导：v1=16777619→v2=16777617→v3=604141379→v4=604141376→mod 10=6")
    H.eq(31, world_random.hash(V1_SEED, 0, 0, 100), "V1 首点（k=1 掷点前计数器全 0）")
end)

------------------------------------------------------------------
-- ② 推进改变序列（§4.1：total/action_seq 推进改变输出序列）
------------------------------------------------------------------

H.test("② 推进改变序列：action_seq 单独推进与 total 单独推进各自逐值改变输出（固化行 F/G）", function()
    for i = 1, 6 do
        H.eq(F_ROWS[i], world_random.hash(V2_SEED, i - 1, 0, 997),
            "F 行 action_seq=" .. (i - 1) .. "（total=0）")
        H.eq(G_ROWS[i], world_random.hash(V2_SEED, 0, i - 1, 997),
            "G 行 total=" .. (i - 1) .. "（action_seq=0）")
        H.neq(F_ROWS[i], F_ROWS[i + 1],
            "action_seq " .. (i - 1) .. "→" .. i .. " 改变输出")
        H.neq(G_ROWS[i], G_ROWS[i + 1],
            "total " .. (i - 1) .. "→" .. i .. " 改变输出")
    end
    -- 同一 seed/bound 下仅 action_seq 推进与仅 total 推进的序列互不相同
    H.neq(F_ROWS[2], G_ROWS[2], "推进哪个计数器产生不同序列（seq=1/total=0 vs seq=0/total=1）")
    -- 引擎口径（RecordEvent 双计数器同步自增）整条序列亦随推进推进：V1 即该序列
    H.neq(V1[1], V1[10], "同步推进 10 次的首末点不同")
end)

------------------------------------------------------------------
-- ③ seed=0 未播种语义与 ensure_seed 恰一次（§4.1；§3.1）
------------------------------------------------------------------

H.test("③ ensure_seed：seed=0 播种恰一次（1 起步）；已播种零调用；非法 random/state/返回值拒绝", function()
    -- seed=0 → 播种恰一次，参数恰 (1, 2147483647)（1 起步，0 永远表未播种）
    local log = {}
    local state = { seed = 0 }
    world_random.ensure_seed(state, make_source(42, log))
    H.eq(42, state.seed, "注入源返回值 42 成为种子")
    H.eq(1, #log, "恰调用一次 next_int")
    H.eq(1, log[1].min, "下界参数 1（1 起步）")
    H.eq(2147483647, log[1].max, "上界参数 2147483647")

    -- 已播种 → 再调 ensure_seed 零调用（恰一次语义，种子不被覆盖）
    world_random.ensure_seed(state, make_source(999, log))
    H.eq(42, state.seed, "种子已有效不再重播")
    H.eq(1, #log, "第二次 ensure_seed 零 next_int 调用")

    -- 1 起步：注入源返回下界 1 → 种子 1 合法可用
    local state1 = { seed = 0 }
    world_random.ensure_seed(state1, make_source(1, {}))
    H.eq(1, state1.seed, "种子可为下界 1（0 永远表未播种）")

    -- 非法 random：nil/非表/无 next_int/next_int 非函数 → invalid_argument，state 不动
    local untouched = { seed = 0 }
    H.expect_error_code("invalid_argument", world_random.ensure_seed, untouched, nil)
    H.expect_error_code("invalid_argument", world_random.ensure_seed, untouched, 42)
    H.expect_error_code("invalid_argument", world_random.ensure_seed, untouched, {})
    H.expect_error_code("invalid_argument", world_random.ensure_seed, untouched,
        { next_int = "x" })
    H.eq(0, untouched.seed, "非法 random 下 state.seed 不被改动")

    -- 非法 state：nil/非表 → invalid_argument
    H.expect_error_code("invalid_argument", world_random.ensure_seed, nil, make_source(1, {}))
    H.expect_error_code("invalid_argument", world_random.ensure_seed, 42, make_source(1, {}))
    H.expect_error_code("invalid_argument", world_random.ensure_seed, "state", make_source(1, {}))

    -- next_int 返回非法种子（0/负/非整数/非数值/nil）→ invalid_argument，种子不落
    for _, bad in ipairs({ 0, -1, 1.5, "x", nil }) do
        local st = { seed = 0 }
        H.expect_error_code("invalid_argument", world_random.ensure_seed, st, make_source(bad, {}))
        H.eq(0, st.seed, "next_int 返回 " .. tostring(bad) .. " 时种子不被写入")
    end
end)

------------------------------------------------------------------
-- ④ restore_seed 兜底（§4.1；§1.8）
------------------------------------------------------------------

H.test("④ restore_seed 兜底：有效种子零触碰；0/负/nil/非整数 → 兜底播种恰一次", function()
    -- 有效种子：逐字保留、零调用（惰性：random 不被触碰，nil 亦可）
    local log = {}
    local valid = { seed = 12345 }
    world_random.restore_seed(valid, make_source(1, log))
    H.eq(12345, valid.seed, "有效种子逐字保留")
    H.eq(0, #log, "有效种子零 next_int 调用")
    local valid2 = { seed = 5 }
    world_random.restore_seed(valid2, nil)
    H.eq(5, valid2.seed, "有效种子时 random 不被触碰（nil 亦可）")

    -- 兜底矩阵：0 / 负数 / nil / 非整数 / 非数值 → 恰一次播种，参数恰 (1, 2147483647)
    local cases = {
        { seed = 0, name = "0（未播种）" },
        { seed = -7, name = "负数" },
        { seed = nil, name = "nil" },
        { seed = 1.5, name = "非整数" },
        { seed = "x", name = "非数值" },
    }
    for _, case in ipairs(cases) do
        local clog = {}
        local st = { seed = case.seed }
        world_random.restore_seed(st, make_source(777, clog))
        H.eq(777, st.seed, "兜底：" .. case.name .. " → 播种")
        H.eq(1, #clog, "兜底：" .. case.name .. " 恰一次调用")
        H.eq(1, clog[1].min, "兜底：" .. case.name .. " 下界 1")
        H.eq(2147483647, clog[1].max, "兜底：" .. case.name .. " 上界 2147483647")
        world_random.restore_seed(st, make_source(888, clog))
        H.eq(777, st.seed, "兜底后种子已有效：再调零触碰")
        H.eq(1, #clog, "兜底后零新增调用")
    end

    -- 非法 random + 无效种子 → invalid_argument，种子不动；非法 state → invalid_argument
    local bad_st = { seed = 0 }
    H.expect_error_code("invalid_argument", world_random.restore_seed, bad_st, 42)
    H.eq(0, bad_st.seed, "非法 random 下种子不动")
    H.expect_error_code("invalid_argument", world_random.restore_seed, nil, make_source(1, {}))
    H.expect_error_code("invalid_argument", world_random.restore_seed, 7, make_source(1, {}))
end)

------------------------------------------------------------------
-- ⑤ hash 参数校验（§3.1：seed/action_seq/total 非负整数、bound 正整数否则 fail）
------------------------------------------------------------------

H.test("⑤ hash 参数校验：bound≤0/负数/非整数/±inf/NaN 与 seed/action_seq/total 非法逐条 invalid_argument", function()
    for _, bound in ipairs({ 0, -1, -100, 1.5, "5", nil, math.huge, -math.huge, 0 / 0 }) do
        H.expect_error_code("invalid_argument", world_random.hash, 1, 0, 0, bound)
    end
    for _, seed in ipairs({ -1, 1.5, "x", nil, math.huge, -math.huge, 0 / 0 }) do
        H.expect_error_code("invalid_argument", world_random.hash, seed, 0, 0, 10)
    end
    for _, seq in ipairs({ -1, 1.5, "x", nil, math.huge, 0 / 0 }) do
        H.expect_error_code("invalid_argument", world_random.hash, 1, seq, 0, 10)
    end
    for _, total in ipairs({ -1, 1.5, "x", nil, -math.huge, 0 / 0 }) do
        H.expect_error_code("invalid_argument", world_random.hash, 1, 0, total, 10)
    end
    -- 合法边界仍可用：bound=1 → [0,1) 唯一值 0；全零链恒 0；uint32 上界 seed 合法
    H.eq(0, world_random.hash(0, 0, 0, 1), "bound=1 → [0,1) 唯一值 0")
    H.eq(0, world_random.hash(0, 0, 0, 2147483647), "全零链恒 0")
    H.eq(3467, world_random.hash(4294967295, 4294967295, 4294967295, 12345),
        "uint32 极值域输入合法（V3 终值，见⑦）")
end)

------------------------------------------------------------------
-- ⑥ 固定源注入下全程无系统随机 + 整条序列固化向量（§4.1）
------------------------------------------------------------------

H.test("⑥ 固定源注入：math.random/randomseed/os.time 零调用；ensure_seed+restore_seed 恰一次；整条序列=V1", function()
    -- 系统随机探针：临时替换 math.random/math.randomseed/os.time 计数，finally 恢复。
    local real_random = math.random
    local real_randomseed = math.randomseed
    local real_time = os.time
    local sys_calls = 0
    math.random = function(...)
        sys_calls = sys_calls + 1
        return real_random(...)
    end
    math.randomseed = function(...)
        sys_calls = sys_calls + 1
        return real_randomseed(...)
    end
    os.time = function(...)
        sys_calls = sys_calls + 1
        return real_time(...)
    end
    local ok, err = pcall(function()
        local log = {}
        -- 固定源恒返回 V1_SEED：播种值与固化向量 V1 同 seed（2147483647），序列可直接对照。
        local fixed = make_source(V1_SEED, log)
        local state = { seed = 0 }
        world_random.ensure_seed(state, fixed)
        world_random.restore_seed(state, fixed)
        H.eq(V1_SEED, state.seed, "固定源播种值 = V1_SEED")
        H.eq(1, #log, "ensure_seed+restore_seed 合计恰一次播种")
        -- 整条序列：模拟 10 次触发，第 k 次掷点前 action_seq=total=k-1（掷点后自增）
        for k = 1, 10 do
            H.eq(V1[k], world_random.hash(state.seed, k - 1, k - 1, 100),
                "整条序列第 " .. k .. " 点与固化向量一致")
        end
    end)
    math.random = real_random
    math.randomseed = real_randomseed
    os.time = real_time
    H.truthy(ok, "固定源流程零异常：" .. tostring(err))
    H.eq(0, sys_calls, "全程零系统随机（math.random/math.randomseed/os.time 均未被调用）")
end)

------------------------------------------------------------------
-- ⑦ 32 位分块乘法无精度溢出（§4.1：大 seed 抽样值与手工分步推导一致）
------------------------------------------------------------------

H.test("⑦ 分块乘法：大 seed 抽样与手工分步推导一致；朴素双精度乘法在该域确失真", function()
    -- V3 手工分步推导（EventDefinitions.cs:182-185 逐式，uint32 域）：
    --   seed=4294967295、action_seq=4294967295、total=4294967295、bound=12345
    --   v0 = (uint)seed              = 4294967295
    --   v1 = v0*16777619 mod 2^32    = 4278189677
    --   v2 = v1 xor 4294967295       = 16777618
    --   v3 = v2*16777619 mod 2^32    = 620918998
    --   v4 = v3 xor 4294967295       = 3674048297
    --   hash = v4 mod 12345          = 3467
    H.eq(3467, world_random.hash(4294967295, 4294967295, 4294967295, 12345),
        "V3 全 1 域极值链（每个半字都非零）")
    -- V4：seed=2147483647、action_seq=2^30、total=2147483646、bound=123456789
    --   v1=2130706029；v2=1056964205；v3=2583528855；v4=3858922089 → mod = 31761630
    H.eq(31761630, world_random.hash(2147483647, 1073741824, 2147483646, 123456789),
        "V4 高位链（2^30/2^31 级计数器进高半字）")
    -- D：seed=4294967294、seq=65535、total=65536、bound=999999999
    --   v1=4261412058；v2=4261348133；v3=4252103487；v4=4252037951 → mod
    H.eq(4252037951 % 999999999,
        world_random.hash(4294967294, 65535, 65536, 999999999),
        "D 链终值 v4=4252037951（半字边界 65535/65536）→ mod 999999999 = 252037955")
    -- E：seed=123456789012（>2^32，截断为 3197704724）、seq=2147483647、total=0、bound=88888888
    --   v1=520359292；v2=1627124355；v3=798934073；v4=798934073 → mod = 87822969
    H.eq(87822969, world_random.hash(123456789012, 2147483647, 0, 88888888),
        "E 链（seed 超 2^32 经 (uint) 截断）终值 v4=798934073 → mod 88888888")

    -- 精度溢出前提实证：2147483647*16777619 ≈ 3.6e16 > 2^53=9007199254740992，
    -- 双精度必失真（Lua 5.3+ 对整型走 64 位整数乘法，故显式以双精度浮点验证 IEEE-754 失真）；
    -- 精确低 32 位应为 2130706029（V4 的 v1，手工推导）。
    local naive = (2147483647 + 0.0) * 16777619
    H.eq(2130706032, math.floor(naive) % 4294967296,
        "朴素双精度乘积 mod 2^32 = 2130706032（≠ 精确 2130706029 → 分块必要性）")
    H.truthy(36029662438096493.0 == 36029662438096496.0,
        "双精度在该域无法区分相邻整数（字面量 36029662438096493.0 舍入为 36029662438096496.0）")
    -- 而分块实现路径（上列 V3/V4/D/E 终值断言）与手工精确推导逐值一致 → 无精度溢出。
end)

------------------------------------------------------------------
-- ⑧ require 白名单恰 kernel/util.lua + 加载隔离（§3.1）
------------------------------------------------------------------

H.test("⑧ require 白名单恰 kernel/util.lua；清缓存加载后 legacy 十键/expr/位库仍零加载", function()
    local src = read_source("kernel/multi/world_random.lua")
    local found = {}
    for mod in src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        found[mod] = true
    end
    local count = 0
    for _ in pairs(found) do
        count = count + 1
    end
    H.eq(1, count, "require 恰一项")
    H.truthy(found["kernel.util"] == true, "唯一 require 为 kernel/util.lua（§3.1 白名单）")
    for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute" }) do
        H.falsy(src:find(banned, 1, true), "源码不含动态执行/IO 通道 " .. banned)
    end
    -- 位库禁依赖由 require 白名单扫描覆盖（恰 kernel.util 一项即排除 bit32/jit.bit）。
    -- 清缓存加载隔离（test_multi_clock.lua:62-74 口径）：require 后被禁模块仍为 nil。
    local forbidden = {
        "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
        "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
        "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
        "kernel.common.expr", "bit32", "bit",
    }
    package.loaded["kernel.multi.world_random"] = nil
    for _, name in ipairs(forbidden) do
        package.loaded[name] = nil
    end
    local fresh = require("kernel.multi.world_random")
    H.truthy(type(fresh) == "table" and type(fresh.hash) == "function"
        and type(fresh.ensure_seed) == "function"
        and type(fresh.restore_seed) == "function"
        and type(fresh.system_random) == "function", "fresh 加载面恰四函数齐备")
    for _, name in ipairs(forbidden) do
        H.falsy(package.loaded[name] ~= nil, "加载 world_random 后 " .. name .. " 仍未加载")
    end
    H.truthy(package.loaded["kernel.util"] ~= nil, "kernel.util 随白名单加载")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；§5.1 接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-WORLD-RANDOM PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
