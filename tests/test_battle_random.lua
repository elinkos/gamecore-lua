-- tests/test_battle_random.lua -- 战斗缺省随机源专项（合同 .zcode/battle-contract.md
-- §3.1 冻结 API 与算法冻结 / §3.5 bctx.random 入档 / §3.6 错误模型 / 验收 2，任务 B）。
-- 不接 run_tests.lua（§4 接线归最终集成者）；独立定向运行，文件尾输出
-- TESTS-BATTLE-RANDOM 汇总行（收尾协议同 test_world_random.lua 先例）。
--
-- 固化向量（V_A..V_E 与混出白盒值）来源：本批以 Python 按文件头冻结递推独立推导
-- （种子混出 v0=xor32(mul32(seed mod 2^32,16777619),2654435769)；步进 xorshift32(13,17,5)
-- 纯算术移位；先推进后取值；next_int=min+word%宽度；next_double=word/2^32），再与 Lua
-- 实现互证——向量先于实现固化，防自证循环（test_world_random.lua:6-10 先例口径）。
-- 向量与运行进程无关，断言逐值一致即同时证明「同 seed 跨次运行逐值一致」（验收 2）。
--
-- 用例组（§3.1 冻结面全覆盖）：
--   ① 冻结向量与确定性：V_A/V_B/V_C/V_D/V_E 逐值一致 + 同进程双源同序列 + 混出式白盒
--   ② next_int 区间语义（含下不含上/单点/负区间/最大宽度）与参数校验矩阵
--   ③ 未播种语义（seed=0 构造可序列化、抽取 fail）与 make 形式校验矩阵（含恢复形式）
--   ④ 恢复验收 2：深拷贝入档→采用续接，restore 后序列与不中断运行逐值一致 + 二次往返
--     + 幂等采用 + bctx 壳预演（fixture load_data 接线模式可执行规格）
--   ⑤ expect_random 形状校验：合法源通过/非法矩阵/where 拼入消息/返回本体
--   ⑥ 全程零系统随机（math 随机链与 os 时钟链换探针计数 → 0 调用）
--   ⑦ 纯状态操作性证明：pairs 恰两键无函数字段、任意推进点深拷贝完整捕获位置、
--     模块导出面零可变（无全局计数器）
--   ⑧ require 白名单恰 kernel/util.lua + 清缓存加载隔离 + 导出面恰 make/expect_random

-- 从本文件位置推导项目根并前置 package.path（独立运行不依赖 CWD；runner 已设则幂等）。
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT_DIR = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT_DIR .. "/?.lua;" .. ROOT_DIR .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local battle_random = require("kernel.multi.battle_random")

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

-- 混合抽取一序列（next_int 与 next_double 交替，覆盖两出口推进一致性）。
local function draw_mixed(src, n, lo, hi)
    local out = {}
    for i = 1, n do
        if i % 2 == 1 then
            out[#out + 1] = src.next_int(lo, hi)
        else
            out[#out + 1] = src.next_double()
        end
    end
    return out
end

------------------------------------------------------------------
-- 固化向量（Python 独立推导常量，见文件头说明）
------------------------------------------------------------------

-- V_A：seed=42、next_int(1,101)；首步字 993899206（白盒：v0=3023518631 步进一次）。
local V_A = { 7, 9, 75, 43, 8, 6, 22, 52, 54, 11 }

-- V_B：seed=2147483647（C# int.MaxValue）、next_int(0,9973)。
local V_B = { 7396, 7279, 4995, 946, 3356, 957, 652, 3064 }

-- V_C：seed=7、next_double 五点——白盒字与双精度值双断言（字/2^32 除 2 的幂精确）。
local V_C_WORDS = { 2608457868, 1802456248, 3724129604, 2172214636, 4031088838 }
local V_C_DOUBLES = { 0.6073289243504405, 0.41966704837977886, 0.8670914927497506,
                      0.5057581318542361, 0.9385610087774694 }

-- V_D：seed=4294967295（uint32 全 1 域）手工分步链（Python 逐步推导）：
--   v0 = mul32(4294967295,16777619) xor 2654435769 = 4278189677 xor 2654435769 = 1623754708
--   w1 = 1987429997 → w2 = 431499025 → w3 = 3055238716 → w4 = 3930459282 → w5 = 1365210744
--   next_int(0,12345)：w1%12345=8447 → w2%12345=4240 → w3%12345=11701 → w4%12345=8802
--   → w5%12345=1884。
local V_D = { 8447, 4240, 11701, 8802, 1884 }

-- V_E：seed=123456789012（> 2^32，经 mod 2^32 截断 = 3197704724）、next_int(0,88888888)。
local V_E = { 6427128, 64746502, 14914769 }

-- 混出式白盒值（v0 = xor32(mul32(seed mod 2^32, 16777619), 2654435769)，0→1 规则）。
local MIX_V0 = {
    [1] = 2671212586,
    [7] = 2570547900,
    [42] = 3023518631,
    [43] = 3040295432,
    [4294967295] = 1623754708,
    [123456789012] = 2167633093,  -- 截断域：seed mod 2^32 后混出
}
local MIX_V0_SALT = 2654435769   -- seed=2^32 ≡ 0 mod 2^32 → mul32=0 → v0=盐值精确命中
local MIX_V0_SEED1_CHAIN = { 2671212586, 1987184211, 3786923247, 1600917178 }  -- v0+w1..w3

------------------------------------------------------------------
-- ① 冻结向量与确定性（§3.1：同 seed 同序列；验收 2）
------------------------------------------------------------------

H.test("① 冻结向量逐值一致（V_A/V_B/V_C/V_D/V_E）+ 混出式白盒 + 同进程双源同序列", function()
    local src_a = battle_random.make(42)
    for k = 1, 10 do
        H.eq(V_A[k], src_a.next_int(1, 101),
            "V_A 第 " .. k .. " 点（单源顺序推进；双源一致性由下方 1000 点组证）")
    end
    local src_b = battle_random.make(2147483647)
    for k = 1, 8 do
        H.eq(V_B[k], src_b.next_int(0, 9973), "V_B 第 " .. k .. " 点")
    end
    local src_c = battle_random.make(7)
    for k = 1, 5 do
        H.eq(V_C_DOUBLES[k], src_c.next_double(), "V_C 第 " .. k .. " 点双精度值")
        H.eq(V_C_WORDS[k], src_c.seq, "V_C 第 " .. k .. " 点白盒字（seq=当前递推字）")
    end
    local src_d = battle_random.make(4294967295)
    for k = 1, 5 do
        H.eq(V_D[k], src_d.next_int(0, 12345), "V_D 第 " .. k .. " 点（uint32 全 1 域链）")
    end
    H.eq(V_D[1], 1987429997 % 12345, "V_D 首点＝w1 mod 宽度（分步链互证）")
    local src_e = battle_random.make(123456789012)
    for k = 1, 3 do
        H.eq(V_E[k], src_e.next_int(0, 88888888), "V_E 第 " .. k .. " 点（超 2^32 种子截断）")
    end
    -- 混出式白盒：v0 逐 seed 与独立推导一致（乘数/盐/截断域冻结的执行面）
    for seed, v0 in pairs(MIX_V0) do
        H.eq(v0, battle_random.make(seed).seq, "混出白盒 v0（seed=" .. tostring(seed) .. "）")
    end
    H.eq(MIX_V0_SALT, battle_random.make(4294967296).seq,
        "seed=2^32 ≡ 0 mod 2^32 → mul32=0 → v0=盐值精确命中")
    local s1 = battle_random.make(1)
    for k, w in ipairs(MIX_V0_SEED1_CHAIN) do
        H.eq(w, s1.seq, "seed=1 链第 " .. (k - 1) .. " 步白盒字")
        if k < #MIX_V0_SEED1_CHAIN then
            s1.next_int(0, 2)   -- 推进一步（宽度 1 不取区间信息，纯推进）
        end
    end
    -- 同进程双源 1000 点逐值一致（next_int/next_double 混合出口）
    local x, y = battle_random.make(42), battle_random.make(42)
    local dx, dy = draw_mixed(x, 1000, 1, 101), draw_mixed(y, 1000, 1, 101)
    for k = 1, 1000 do
        H.eq(dx[k], dy[k], "双源 1000 点第 " .. k .. " 点一致")
    end
    -- 不同 seed 序列不同（固化：42 首点 7 vs 43 首点 64）
    H.neq(battle_random.make(42).next_int(1, 101), battle_random.make(43).next_int(1, 101),
        "相邻种子序列不同（固化 7 vs 64）")
end)

------------------------------------------------------------------
-- ② next_int 区间语义与参数校验（§3.1：含下不含上，IRandomService.cs:5-6）
------------------------------------------------------------------

H.test("② next_int 含下不含上（端点实证）+ 单点/负区间/最大宽度 + 参数校验矩阵", function()
    local src = battle_random.make(42)
    local mn, mx = 2147483647, -2147483648
    for _ = 1, 20000 do
        local v = src.next_int(1, 101)
        mn = math.min(mn, v)
        mx = math.max(mx, v)
    end
    H.eq(1, mn, "20000 点下界 1 出现（含下界，固化同序探针）")
    H.eq(100, mx, "20000 点上界 100 出现且 101 永不出现（不含上界）")
    -- 单点区间 [5,6)：宽度 1 → 恒 5（固化首点）
    local single = battle_random.make(42)
    for _ = 1, 5 do
        H.eq(5, single.next_int(5, 6), "单点区间恒返回下界 5")
    end
    -- 负区间（固化向量）
    local neg = battle_random.make(42)
    local neg_v = { neg.next_int(-5, 5), neg.next_int(-5, 5), neg.next_int(-5, 5),
                    neg.next_int(-5, 5), neg.next_int(-5, 5), neg.next_int(-5, 5) }
    for k = 1, 6 do
        H.truthy(neg_v[k] >= -5 and neg_v[k] < 5, "负区间值在 [-5,5)")
    end
    -- 最大宽度：整个 C# int 域 [INT_MIN, INT_MAX)（宽度 2^32-1，双精度全程精确）
    local wide = battle_random.make(42)
    for _ = 1, 50 do
        local v = wide.next_int(-2147483648, 2147483647)
        H.truthy(v >= -2147483648 and v < 2147483647, "最大宽度值在 int32 域 [min,max)")
    end
    -- 参数校验矩阵：非整数/±inf/NaN/越 int32 域/min≥max → invalid_argument（推进零消耗）
    local guard = battle_random.make(42)
    local before = guard.seq
    local bad_pair = {
        { "x", 5 }, { 1.5, 5 }, { nil, 5 }, { 0 / 0, 5 },
        { math.huge, 5 }, { -math.huge, 5 }, { 1, "x" }, { 1, 1.5 },
        { 1, 0 / 0 }, { 1, math.huge },
        { -2147483649, 0 }, { 0, 2147483648 },      -- 越 int32 域两侧
        { 5, 5 }, { 5, 4 },                          -- min≥max
    }
    for _, pair in ipairs(bad_pair) do
        H.expect_error_code("invalid_argument", guard.next_int, pair[1], pair[2])
    end
    H.eq(before, guard.seq, "全部非法入参零推进（消耗为零）")
end)

------------------------------------------------------------------
-- ③ 未播种语义与 make 形式校验（§3.1：seed 正整数、0=未播种；恢复形式形状校验）
------------------------------------------------------------------

H.test("③ make(0)=未播种可序列化、抽取 fail；make 非法矩阵与恢复形式严格形状", function()
    -- 0=未播种：构造成功、状态恰 {seed=0, seq=0}、抽取 fail（本地源无时钟自播种）
    local un = battle_random.make(0)
    H.eq(0, un.seed, "未播种源 seed=0")
    H.eq(0, un.seq, "未播种源 seq=0（规范形）")
    H.expect_error_code("invalid_argument", un.next_int, 1, 101)
    H.expect_error_code("invalid_argument", un.next_double)
    H.eq(0, un.seq, "未播种抽取失败后状态零变化")
    -- 冻结形式非法矩阵：负/分数/字符串/nil/布尔/NaN/inf
    for _, bad in ipairs({ -1, 1.5, "x", nil, true, false, 0 / 0, math.huge, -math.huge }) do
        H.expect_error_code("invalid_argument", battle_random.make, bad)
    end
    -- 恢复形式严格形状：恰两键 {seed, seq}
    H.expect_error_code("invalid_argument", battle_random.make, {})                        -- 0 键
    H.expect_error_code("invalid_argument", battle_random.make, { seed = 42 })             -- 1 键
    H.expect_error_code("invalid_argument", battle_random.make,
        { seed = 42, seq = 1, extra = true })                                              -- 多余键
    H.expect_error_code("invalid_argument", battle_random.make,
        { seed = "x", seq = 0 })                                                           -- seed 非数
    H.expect_error_code("invalid_argument", battle_random.make,
        { seed = -3, seq = 0 })                                                            -- seed 负
    H.expect_error_code("invalid_argument", battle_random.make,
        { seed = 42, seq = -1 })                                                           -- seq 域下界
    H.expect_error_code("invalid_argument", battle_random.make,
        { seed = 42, seq = 1.5 })                                                          -- seq 非整数
    H.expect_error_code("invalid_argument", battle_random.make,
        { seed = 42, seq = 4294967296 })                                                   -- seq 域上界
    -- 恢复形式合法边界：seq=U32-1 采纳；未播种纯状态 {0,0} 采纳且抽取仍 fail
    local edge = battle_random.make({ seed = 42, seq = 4294967295 })
    H.truthy(edge.seed == 42 and edge.seq == 4294967295, "seq 上界 2^32-1 合法采纳")
    local un2 = battle_random.make({ seed = 0, seq = 0 })
    H.expect_error_code("invalid_argument", un2.next_int, 1, 101)
    -- 下界 1 合法（白盒链已断言）；恢复形式对已绑定源幂等（④ 覆盖续接）
    H.truthy(battle_random.make(1).seed == 1, "seed 下界 1 合法")
end)

------------------------------------------------------------------
-- ④ 恢复验收 2：深拷贝入档 → make 采用续接，与不中断运行逐值一致
------------------------------------------------------------------

H.test("④ 深拷贝入档恰保存序列位置；make(纯状态) 采用续接＝不中断孪生逐值一致；二次往返/幂等/bctx 壳", function()
    -- 前段：源推进 7 混合步
    local src = battle_random.make(42)
    local head = draw_mixed(src, 7, 1, 101)
    -- 入档：deepcopy 得纯状态（元表不复制 → 函数字段消失，恰两键）
    local pure = util.deepcopy(src)
    H.truthy(getmetatable(pure) == nil, "深拷贝无元表（纯数据）")
    H.truthy(pure.next_int == nil and pure.next_double == nil,
        "深拷贝无函数字段（§3.5 无函数）")
    H.eq(42, pure.seed, "入档 seed")
    H.eq(src.seq, pure.seq, "入档 seq＝序列位置（白盒逐值）")
    -- 中断模拟：原源继续推进 5 步（与入档快照分叉）
    for _ = 1, 5 do
        src.next_int(1, 101)
    end
    H.neq(src.seq, pure.seq, "中断后原源已前进，快照位置不变")
    -- 恢复：make(纯状态) 采用表本体（身份不变），续接第 8 步起
    local revived = battle_random.make(pure)
    H.truthy(revived == pure, "恢复返回状态表本体（就地绑定）")
    -- 不中断孪生：同 seed 重建，重放前 7 步后续接 500 混合步，与 revived 逐值一致
    local twin = battle_random.make(42)
    local twin_head = draw_mixed(twin, 7, 1, 101)
    for k = 1, 7 do
        H.eq(head[k], twin_head[k], "孪生前 7 步与原运行一致（同 seed 同序列）")
    end
    for k = 1, 500 do
        if k % 2 == 1 then
            H.eq(twin.next_int(1, 101), revived.next_int(1, 101),
                "恢复续接第 " .. k .. " 混合步（next_int）与不中断运行逐值一致")
        else
            H.eq(twin.next_double(), revived.next_double(),
                "恢复续接第 " .. k .. " 混合步（next_double）与不中断运行逐值一致")
        end
    end
    -- 二次往返：再入档→再采用→续接仍一致
    local pure2 = util.deepcopy(revived)
    for _ = 1, 5 do
        revived.next_int(1, 101)
    end
    local revived2 = battle_random.make(pure2)
    for k = 1, 200 do
        if k % 2 == 1 then
            H.eq(twin.next_int(1, 101), revived2.next_int(1, 101),
                "二次往返续接第 " .. k .. " 步一致")
        else
            H.eq(twin.next_double(), revived2.next_double(),
                "二次往返续接第 " .. k .. " 步一致")
        end
    end
    -- 幂等采用：对已绑定源重复 make → 序列不变（续接 100 步仍一致）
    H.truthy(battle_random.make(revived2) == revived2, "重复采用返回本体")
    for k = 1, 100 do
        if k % 2 == 1 then
            H.eq(twin.next_int(1, 101), revived2.next_int(1, 101), "幂等采用后续接一致")
        else
            H.eq(twin.next_double(), revived2.next_double(), "幂等采用后续接一致")
        end
    end
    -- bctx 壳预演（fixture load_data 接线模式，§3.5）：bctx.random 随 bctx 深拷贝入档
    -- 得纯状态；恢复侧对纯状态 make 即续接——验收 2 的端到端形状。
    local bctx = { random = battle_random.make(42), tick = 3, phase = "waiting" }
    draw_mixed(bctx.random, 3, 1, 101)
    local saved = util.deepcopy(bctx)
    H.truthy(saved.random.next_int == nil and saved.random.seed == 42,
        "bctx 深拷贝入档：random 字段为纯 {seed,seq}")
    local bctx2 = util.deepcopy(saved)
    local live = battle_random.make(bctx2.random)
    H.truthy(bctx2.random == live, "恢复后 bctx2.random 本体绑定")
    local b_src = battle_random.make(42)
    draw_mixed(b_src, 3, 1, 101)
    H.eq(b_src.next_int(1, 101), live.next_int(1, 101),
        "bctx 壳恢复后续接首点与不中断运行一致")
    H.eq(b_src.next_double(), live.next_double(), "bctx 壳恢复后续接次点一致")
    -- 位置语义白盒：采用 {seed=42, seq=首步字} → 下一抽＝V_A 第 2 点（位置被字精确保存）
    local at1 = battle_random.make({ seed = 42, seq = 993899206 })
    H.eq(V_A[2], at1.next_int(1, 101), "采用首步字状态 → 恰续接第 2 点（位置语义白盒）")
end)

------------------------------------------------------------------
-- ⑤ expect_random 形状校验（§3.1：next_int/next_double 均函数）
------------------------------------------------------------------

H.test("⑤ expect_random：合法源通过；nil/非表/缺函数/非函数逐条 invalid_argument；where 拼入消息", function()
    -- 合法：make 结果（元表暴露函数被接受）与 duck 注入表（world_random 风格源）均通过
    local ok1 = battle_random.make(5)
    H.truthy(battle_random.expect_random(ok1, "case.ok") == ok1, "返回入参本体（链式装配）")
    local duck = { next_int = function(a, b) return a + b end,
                   next_double = function() return 0 end }
    H.truthy(battle_random.expect_random(duck, "case.duck") == duck, "duck 注入表通过")
    -- 非法矩阵
    H.expect_error_code("invalid_argument", battle_random.expect_random, nil, "case.nil")
    H.expect_error_code("invalid_argument", battle_random.expect_random, 42, "case.num")
    H.expect_error_code("invalid_argument", battle_random.expect_random, "src", "case.str")
    H.expect_error_code("invalid_argument", battle_random.expect_random, {}, "case.empty")
    H.expect_error_code("invalid_argument", battle_random.expect_random,
        { next_int = function() return 1 end }, "case.missing_double")
    H.expect_error_code("invalid_argument", battle_random.expect_random,
        { next_double = function() return 1 end }, "case.missing_int")
    H.expect_error_code("invalid_argument", battle_random.expect_random,
        { next_int = "x", next_double = function() return 1 end }, "case.int_not_fn")
    H.expect_error_code("invalid_argument", battle_random.expect_random,
        { next_int = function() return 1 end, next_double = 7 }, "case.double_not_fn")
    -- where 拼入消息（定位调用点）
    local ok, err = pcall(battle_random.expect_random, {}, "new_battle.random")
    H.truthy(not ok and type(err) == "table" and type(err.message) == "string"
        and string.find(err.message, "new_battle.random", 1, true) ~= nil,
        "where 调用点标识出现在错误消息中")
end)

------------------------------------------------------------------
-- ⑥ 全程零系统随机（§3.1 纪律：确定性源禁时钟/系统随机链）
------------------------------------------------------------------

H.test("⑥ 固定源全流程零系统随机：math 随机链与 os 时钟链探针计数恒 0", function()
    local real_random = math.random
    local real_randomseed = math.randomseed
    local real_time = os.time
    local real_clock = os.clock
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
    os.clock = function(...)
        sys_calls = sys_calls + 1
        return real_clock(...)
    end
    local ok, err = pcall(function()
        local src = battle_random.make(42)
        draw_mixed(src, 1000, 1, 101)
        local pure = util.deepcopy(src)
        local revived = battle_random.make(pure)
        draw_mixed(revived, 200, 1, 101)
        battle_random.expect_random(revived, "probe")
        battle_random.make({ seed = 7, seq = 0 })
    end)
    math.random = real_random
    math.randomseed = real_randomseed
    os.time = real_time
    os.clock = real_clock
    H.truthy(ok, "全流程零异常：" .. tostring(err))
    H.eq(0, sys_calls, "全程零系统随机/零时钟调用")
end)

------------------------------------------------------------------
-- ⑦ 纯状态操作性证明（§3.1：源状态＝纯可序列化表 {seed, seq}，无闭包隐藏态）
------------------------------------------------------------------

H.test("⑦ 纯状态：pairs 恰两键无函数字段；任意推进点深拷贝完整捕获位置；模块导出面零可变", function()
    -- 键面：恰 seed/seq 两键（函数在元表，pairs 不可见 → 深拷贝天然纯）
    local src = battle_random.make(42)
    local keys = {}
    for k, _ in pairs(src) do
        keys[#keys + 1] = tostring(k)
    end
    table.sort(keys)
    H.eq("seed,seq", table.concat(keys, ","), "pairs 恰两键（无函数字段泄漏）")
    -- 任意推进点深拷贝完整捕获位置（k=0/1/7/999 白盒逐值）
    for _, k in ipairs({ 0, 1, 7, 999 }) do
        local probe = battle_random.make(42)
        draw_mixed(probe, k, 1, 101)
        local snapshot = util.deepcopy(probe)
        H.eq(probe.seed, snapshot.seed, "k=" .. k .. " 入档 seed")
        H.eq(probe.seq, snapshot.seq, "k=" .. k .. " 入档 seq 白盒逐值")
        H.truthy(snapshot.next_int == nil, "k=" .. k .. " 入档无函数字段")
    end
    -- 模块导出面零可变：1000 抽前后键集一致（无全局计数器/无模块级状态）
    local mod = package.loaded["kernel.multi.battle_random"]
    local before = {}
    for k, _ in pairs(mod) do
        before[k] = true
    end
    local burner = battle_random.make(424242)
    draw_mixed(burner, 1000, 1, 9973)
    local after_same = true
    local after_count = 0
    for k, _ in pairs(mod) do
        after_count = after_count + 1
        if before[k] ~= true then
            after_same = false
        end
    end
    local before_count = 0
    for _ in pairs(before) do
        before_count = before_count + 1
    end
    H.truthy(after_same and after_count == before_count,
        "模块键集抽取前后一致（零全局计数器）")
end)

------------------------------------------------------------------
-- ⑧ require 白名单恰 kernel/util.lua + 清缓存加载隔离 + 导出面（§3.1 硬约束）
------------------------------------------------------------------

H.test("⑧ require 白名单恰 kernel.util；禁通道字样零出现；清缓存加载后 legacy 十键/expr/位库仍零加载", function()
    local src = read_source("kernel/multi/battle_random.lua")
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
    -- 时钟/系统随机字样零出现（纪律由 ⑥ 运行时探针实证，此处源码面复核）
    for _, banned in ipairs({ "os.time", "os.clock", "math.random", "math.randomseed" }) do
        H.falsy(src:find(banned, 1, true), "源码不含时钟/系统随机字样 " .. banned)
    end
    -- 清缓存加载隔离（test_world_random.lua:337-356 口径）
    local forbidden = {
        "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
        "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
        "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
        "kernel.common.expr", "bit32", "bit",
    }
    package.loaded["kernel.multi.battle_random"] = nil
    for _, name in ipairs(forbidden) do
        package.loaded[name] = nil
    end
    local fresh = require("kernel.multi.battle_random")
    H.truthy(type(fresh) == "table" and type(fresh.make) == "function"
        and type(fresh.expect_random) == "function", "fresh 加载冻结面两函数齐备")
    for _, name in ipairs(forbidden) do
        H.falsy(package.loaded[name] ~= nil, "加载 battle_random 后 " .. name .. " 仍未加载")
    end
    H.truthy(package.loaded["kernel.util"] ~= nil, "kernel.util 随白名单加载")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；§4 接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-BATTLE-RANDOM PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
