-- kernel/multi/battle_random.lua -- 可选战斗：缺省确定性随机源与注入源校验（纯库，任务 B）。
-- 合同：.zcode/battle-contract.md §3.1（冻结 API 与算法冻结）/§3.5（bctx.random 入档）/§3.6
-- （错误模型）/验收 2（确定性、重放、随机源存读往返）。依赖隔离：任务 A/C 不 require 本文件
-- （§3.1，仅共享注入形状）；本文件是缺省实现与校验工具，fixture（任务 D，kernel/multi/*
-- 白名单内）可 require。
--
-- 语义冻结源（C# 只取形状，不复刻实现）：
--   IRandomService.cs:5-6 Next(minInclusive, maxExclusive)：含下界、不含上界；
--   BattleState.cs:22-31 构造注入 random、缺省 DeterministicRandomService(seed)。
-- 【修订 2026-11-22 规划批 §1.1/修订 C】不复刻 .NET System.Random——DeterministicRandomService.cs:12
--   内部为运行时内置 System.Random(seed)，实现非合同冻结语义；本文件冻结**自实现显式递推**
--   （见下「递推式冻结」注释块），mul32/xor32 半字分块为 world_random.lua:70-105 先例。
--
-- 递推式冻结（自实现，纯 Lua5.1 算术，无位库；乘数/递推/截断域逐项冻结于此）：
--   种子混出（seed → 初值字，冻结）：v0 = xor32(mul32(seed mod 2^32, 16777619), 2654435769)；
--     若 v0 == 0 则 v0 = 1（防 xorshift32 唯一不动点 0；冻结规则）。
--     16777619 = world_random.lua:22 先例乘数（FNV 素数）；2654435769 = 黄金比率常量 0x9E3779B9。
--   步进（冻结）：xorshift32 三元组 (13,17,5)（Marsaglia 2003《Xorshift RNGs》：非零态构成
--     单圈置换，周期 2^32-1；0 为唯一不动点）——
--       x = xor32(x, (x * 2^13) mod 2^32)     -- x ^= x<<13（乘幂实现左移）
--       x = xor32(x, floor(x / 2^17))         -- x ^= x>>17（floor 除实现右移）
--       x = xor32(x, (x * 2^5)  mod 2^32)     -- x ^= x<<5
--   截断域 uint32（2^32）；取值规则冻结：**先推进后取值**——每次抽取恰好推进一步，输出由
--     新字派生：next_int = min + (字 mod 宽度)；next_double = 字 / 2^32 ∈ [0,1)（除以 2 的
--     幂，双精度精确）。同 seed 同序列（验收 2 确定性断言对象）。
--   中间值上界：x*2^13 < 2^45 << 2^53，mul32 分块（world_random.lua:70-82 先例）中间值
--     < 2^33——全程双精度零失真。
--
-- 状态与恢复（§3.1 修订/§3.5，验收 2）：
--   源状态＝纯可序列化表 { seed, seq }（恰两键）：seed 为 make 入参原值（0=未播种标记，对齐
--     world_random.lua:23），seq＝当前 32 位递推字＝序列位置（决定全部后续输出）。
--   无闭包隐藏态：next_int/next_double 闭包只持状态表引用（对象身份），全部可变状态都在
--     表字段 {seed, seq}——deepcopy 可见可存；无时钟类调用（os 库 time/clock 均零调用）、
--     无全局计数器、无模块级可变量（world_random.lua:13「纯函数零可变模块状态」先例）。
--   函数经元表 __index 暴露为同名字段（src.next_int 可取到函数，duck typing 形状成立），
--     而 pairs 只见 {seed, seq} 两键 → util.deepcopy 得到纯状态（§3.5「无函数无环」自动
--     满足，宿主/测试侧无需剥离）；恢复＝make(纯状态表) 采用该表本体（就地 setmetatable），
--     restore 后续接序列位置——「restore 后 next 序列与不中断运行逐值一致」（验收 2）。
--     恢复配方（fixture load_data 侧）：bctx.random 经深拷贝回来是纯 {seed,seq}，对它调
--     battle_random.make(...) 即续接（tests/test_battle_random.lua ④ 为可执行规格）。
--   未播种（seed=0）源可构造可序列化，抽取即 fail("invalid_argument")——本地源禁时钟
--     （time/randomseed 链）自播种（§3.1 纪律），播种须由宿主以正整数种子 make。
--
-- 调用式（冻结）：random.next_int(min, max) / random.next_double()——点调用，对齐
--   world_random 注入源先例（world_random.lua:119）；next_int 入参限 C# int 域且 min < max
--   （world_random.lua:140-141 system_random 同口径）；next_int/next_double 各消耗一步。
-- 纪律：require 白名单恰 kernel/util.lua；零 I/O、零系统随机、零协程/动态执行通道；
--   无裸 error()（契约违规 util.fail，游戏内拒绝不涉本文件）。

local util = require("kernel.util")

local M = {}

local U32 = 4294967296               -- 2^32：截断域（uint32，world_random.lua:20 先例）
local HALF = 65536                   -- 2^16：半字宽度（world_random.lua:21 先例）
local PRIME = 16777619               -- 种子混出乘数（world_random.lua:22 先例，FNV 素数）
local SALT = 2654435769              -- 种子混出异或盐（黄金比率常量 0x9E3779B9）
local SHL1 = 8192                    -- 2^13：xorshift32 第一步左移（Marsaglia 三元组）
local SHR = 131072                   -- 2^17：xorshift32 第二步右移
local SHL2 = 32                      -- 2^5：xorshift32 第三步左移
local INT_MIN = -2147483648          -- C# int 域（next_int 入参域，world_random.lua:25-26 先例）
local INT_MAX = 2147483647

-- 非负整数。显式排除 ±inf 与 NaN：math.floor 对 inf 恒等返回，单靠 floor 判定会漏。
local function is_nonneg_integer(v)
    return type(v) == "number" and v == v
        and v ~= math.huge and v ~= -math.huge
        and math.floor(v) == v and v >= 0
end

-- C# int 域整数（next_int 区间入参；±inf/NaN 被域界比较排除）。
local function is_int32(v)
    return type(v) == "number" and v == v
        and math.floor(v) == v and v >= INT_MIN and v <= INT_MAX
end

-- uint32 域整数（seq＝当前递推字）。
local function is_u32(v)
    return type(v) == "number" and v == v
        and math.floor(v) == v and v >= 0 and v < U32
end

------------------------------------------------------------------
-- 32 位位运算原语（world_random.lua:49-82 先例同构：16 位逐位异或、
-- 半字拼装、半字分块模乘；Lua5.1 无位库，纯算术实现）
------------------------------------------------------------------

-- 16 位半字异或：逐位累加（x、y ∈ [0,65535]，16 步后必然归零）。
local function xor16(x, y)
    local result, bit = 0, 1
    for _ = 1, 16 do
        local xb = x % 2
        local yb = y % 2
        if xb ~= yb then
            result = result + bit
        end
        x = (x - xb) / 2
        y = (y - yb) / 2
        bit = bit * 2
    end
    return result
end

-- 32 位异或：高低 16 位半字各自 xor16 后拼装（x、y ∈ [0,2^32)）。
local function xor32(x, y)
    return xor16(math.floor(x / HALF), math.floor(y / HALF)) * HALF
        + xor16(x % HALF, y % HALF)
end

-- 32 位模乘 a*b mod 2^32：a、b 均按 16 位高低半字分块（world_random.lua:74-82 先例）。
-- 中间值上界 2*(2^16-1)^2 < 2^33 << 2^53，双精度精确无舍入。
local function mul32(a, b)
    local a_hi = math.floor(a / HALF)
    local a_lo = a % HALF
    local b_hi = math.floor(b / HALF)
    local b_lo = b % HALF
    local cross = (a_hi * b_lo + a_lo * b_hi) % HALF
    local low = (a_lo * b_lo) % U32
    return (cross * HALF + low) % U32
end

------------------------------------------------------------------
-- 递推式（冻结，见文件头）与行为绑定
------------------------------------------------------------------

-- 种子混出初值字（冻结：mul32(种子截断, 16777619) xor 2654435769；0 → 1 防不动点）。
local function mix_seed(seed)
    local v = xor32(mul32(seed % U32, PRIME), SALT)
    if v == 0 then
        return 1
    end
    return v
end

-- 步进一步：xorshift32(13,17,5)，先推进后取值（冻结）。
local function advance(state)
    local x = state.seq
    x = xor32(x, (x * SHL1) % U32)      -- x ^= x<<13
    x = xor32(x, math.floor(x / SHR))   -- x ^= x>>17
    x = xor32(x, (x * SHL2) % U32)      -- x ^= x<<5
    state.seq = x
    return x
end

-- 把递推行为就地挂到状态表本体：每源独立元表，闭包只持该表引用（对象身份）；
-- 全部可变状态都在 {seed, seq} 字段（无闭包隐藏态）；pairs 只见两键 →
-- util.deepcopy 得纯状态，恢复经 make(state) 就地重绑。
local function bind(state)
    local mt = {
        __index = {
            next_int = function(min_inclusive, max_exclusive)
                util.expect(is_int32(min_inclusive) and is_int32(max_exclusive)
                        and max_exclusive > min_inclusive,
                    "battle_random.next_int 需要整数区间 [min, max) 且 min < max、"
                        .. "限 C# int 域（实际 "
                        .. tostring(min_inclusive) .. ", " .. tostring(max_exclusive) .. "）。")
                util.expect(state.seed ~= 0,
                    "battle_random.next_int：源未播种（seed=0=未播种标记），"
                        .. "抽取前须以正整数种子 make。")
                local width = max_exclusive - min_inclusive
                return min_inclusive + (advance(state) % width)
            end,
            next_double = function()
                util.expect(state.seed ~= 0,
                    "battle_random.next_double：源未播种（seed=0=未播种标记），"
                        .. "抽取前须以正整数种子 make。")
                return advance(state) / U32
            end,
        },
    }
    setmetatable(state, mt)
    return state
end

------------------------------------------------------------------
-- §3.1 冻结面
------------------------------------------------------------------

-- M.make(seed) -> random：确定性缺省源 { next_int(min,max), next_double(), seed }。
-- 两种形式（同签名双形态）：
--   1) 冻结形式 make(seed)：seed 为非负整数——正整数 → 新建源，序列位置由混出式起点起步；
--      0 → 未播种源（0=未播种标记，world_random.lua:23；抽取即 fail，见文件头）。
--      负数/非整数/非数值 → fail("invalid_argument")。
--   2) 恢复形式 make(state)：state 为纯状态表 {seed, seq}（§3.5 深拷贝回来的表本体）——
--      严格校验恰两键（seed 非负整数；seq ∈ [0,2^32) 整数）后**就地** setmetatable 并返回
--      该表本体：序列位置（seq）原样续接，restore 后 next 序列与不中断运行逐值一致（验收 2）。
--      对已绑定源重复采用＝幂等重绑。键形不符/多余键 → fail("invalid_argument")。
function M.make(seed)
    if type(seed) == "table" then
        local state = seed
        local count, extra = 0, nil
        for k, _ in pairs(state) do
            count = count + 1
            if k ~= "seed" and k ~= "seq" then
                extra = tostring(k)
            end
        end
        util.expect(count == 2 and extra == nil,
            "battle_random.make：恢复形式状态表必须恰含 seed/seq 两键（实际 "
                .. tostring(count) .. " 键"
                .. (extra and ("，多余键 " .. extra) or "") .. "）。")
        util.expect(is_nonneg_integer(state.seed),
            "battle_random.make：状态表 seed 必须是非负整数（0=未播种；实际 "
                .. tostring(state.seed) .. "）。")
        util.expect(is_u32(state.seq),
            "battle_random.make：状态表 seq 必须是 [0, 2^32) 整数（当前递推字；实际 "
                .. tostring(state.seq) .. "）。")
        return bind(state)
    end
    util.expect(is_nonneg_integer(seed),
        "battle_random.make：seed 必须是非负整数（0=未播种，正整数=播种；实际 "
            .. tostring(seed) .. "）。")
    local state = { seed = seed, seq = 0 }
    if seed >= 1 then
        state.seq = mix_seed(seed)
    end
    return bind(state)
end

-- M.expect_random(v, where)：注入源形状校验（§3.1）——v.next_int 与 v.next_double 均
-- 为函数，否则 fail("invalid_argument")；where 为调用点标识，拼入错误消息。通过则
-- 原样返回 v（便于链式装配）。
function M.expect_random(v, where)
    local where_text = tostring(where or "expect_random")
    util.expect(type(v) == "table"
            and type(v.next_int) == "function"
            and type(v.next_double) == "function",
        "battle_random.expect_random：" .. where_text
            .. " 的注入源必须是含 next_int/next_double 函数的表（实际 "
            .. tostring(v) .. "）。")
    return v
end

return M
