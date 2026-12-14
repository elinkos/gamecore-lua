-- kernel/multi/world_random.lua -- 世界事件：注入随机源与确定性序列（纯库，任务 A）。
-- 合同：.zcode/world-events-contract.md §3.1（冻结 API）/§3.6（错误模型）/§4.1/§6.5/§7。
-- 语义冻结源（C#，本批逐行实读）：
--   EventDefinitions.cs:162-169 EnsureRandomSeed：seed==0 → random.Next(1, int.MaxValue)，
--     种子 1 起步，0 永远表「未播种」；
--   EventDefinitions.cs:177-187 NextRandomValue：value=(uint)seed；
--     value = value*16777619 ^ (uint)action_seq；value = value*16777619 ^ (uint)total；
--     return value % bound（C# 的 ^ 为异或、* 先于 ^ 结合；全程 uint32 截断域）；
--   IRandomService.cs:5 Next(minInclusive, maxExclusive)：含下界、不含上界。
-- Lua 5.1 无位运算且仓库无 bit 库先例：模块内自实现 32 位 xor 与 16 位高低半字
-- 分块乘法（乘数/被乘数均按高低 16 位分块），不依赖任何位库。分块使每个中间值
-- < 2^34 << 2^53，双精度零失真——直接乘会到 16777619*2^32≈7.2e16 > 2^53 舍入。
-- 纪律：hash 为纯函数、零可变模块状态；os.time 直调仅 system_random 种子链一处
-- （§6.5）；require 白名单恰 kernel/util.lua（§3.1）；无网络/协程/动态执行通道。

local util = require("kernel.util")

local M = {}

local U32 = 4294967296                 -- 2^32：C# unchecked (uint) 截断域
local HALF = 65536                     -- 2^16：半字宽度
local PRIME = 16777619                 -- EventDefinitions.cs:183-184 的乘数
local SEED_MIN = 1                     -- 播种下界（1 起步，0 永远表未播种）
local SEED_MAX_EXCLUSIVE = 2147483647  -- int.MaxValue（EnsureRandomSeed 上界参数）
local INT_MIN = -2147483648            -- C# int 域（system_random.next_int 入参域）
local INT_MAX = 2147483647

-- 非负整数。显式排除 ±inf 与 NaN：math.floor 对 inf 恒等返回，单靠 floor 判定会漏。
local function is_nonneg_integer(v)
    return type(v) == "number" and v == v
        and v ~= math.huge and v ~= -math.huge
        and math.floor(v) == v and v >= 0
end

-- 正整数＝有效种子域（0 视同未播种，播种自 1 起步）。
local function is_positive_integer(v)
    return type(v) == "number" and v == v
        and v ~= math.huge and v ~= -math.huge
        and math.floor(v) == v and v >= 1
end

-- C# int 域整数（system_random.next_int 区间入参；±inf/NaN 被域界比较排除）。
local function is_int32(v)
    return type(v) == "number" and v == v
        and math.floor(v) == v and v >= INT_MIN and v <= INT_MAX
end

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

-- 32 位模乘 a*b mod 2^32：a、b 均按 16 位高低半字分块。
-- a*b = a_hi*b_hi*2^32 + (a_hi*b_lo + a_lo*b_hi)*2^16 + a_lo*b_lo（mod 2^32），
-- 首项被截断域吸收；两个 2^16 加权项只保留 mod 2^16 的残留，低位项 mod 2^32。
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
-- §3.1 冻结面
------------------------------------------------------------------

-- M.hash(seed, action_seq, total, bound) -> 整数 [0, bound)。
-- 掷点纯函数（零可变模块状态）；逐条实现 EventDefinitions.cs:177-187：
-- 值域 = C# unchecked uint32；seed/action_seq/total 经 mod 2^32 模拟 (uint) 截断
-- （对非负整数与 C# int 域逐值一致，超域输入仍确定）。
function M.hash(seed, action_seq, total, bound)
    util.expect(is_nonneg_integer(seed),
        "world_random.hash：seed 必须是非负整数（实际 " .. tostring(seed) .. "）。")
    util.expect(is_nonneg_integer(action_seq),
        "world_random.hash：action_seq 必须是非负整数（实际 " .. tostring(action_seq) .. "）。")
    util.expect(is_nonneg_integer(total),
        "world_random.hash：total 必须是非负整数（实际 " .. tostring(total) .. "）。")
    util.expect(is_positive_integer(bound),
        "world_random.hash：bound 必须是正整数（实际 " .. tostring(bound) .. "）。")
    local value = seed % U32                                 -- C# (uint)RandomSeed :182
    value = xor32(mul32(value, PRIME), action_seq % U32)     -- :183
    value = xor32(mul32(value, PRIME), total % U32)          -- :184
    return value % bound                                     -- :185
end

-- M.ensure_seed(state, random)：state.seed 无有效种子时播种恰一次。
-- 「恰一次」：种子已有效（正整数）则零调用；0 表未播种（EventDefinitions.cs:162-169）；
-- 非正整数种子（含 nil/负数/非整数/非数值）同视未播种——使 restore_seed 的读档兜底
-- 对全部非法种子生效（§1.8：record.RandomSeed 无效 → fallback=random.Next(1,int.MaxValue)）。
-- random 必须是表且 next_int 为函数，否则 invalid_argument（§3.1）。
function M.ensure_seed(state, random)
    util.expect(type(state) == "table",
        "world_random.ensure_seed：state 必须是表（实际 " .. type(state) .. "）。")
    util.expect(type(random) == "table" and type(random.next_int) == "function",
        "world_random.ensure_seed：random 必须是含 next_int 函数的表（实际 "
            .. tostring(random) .. "）。")
    if not is_positive_integer(state.seed) then
        local seeded = random.next_int(SEED_MIN, SEED_MAX_EXCLUSIVE)
        util.expect(is_positive_integer(seeded),
            "world_random.ensure_seed：random.next_int 必须返回正整数种子（实际 "
                .. tostring(seeded) .. "）。")
        state.seed = seeded
    end
end

-- M.restore_seed(state, random)：读档兜底（§1.8 SaveGame.cs:257-261）。
-- 种子非正整数时经 ensure_seed 播种；种子已有效时不触碰 random
-- （「非正整数时」的字面惰性语义：注入源只在真兜底时被推进）。
function M.restore_seed(state, random)
    util.expect(type(state) == "table",
        "world_random.restore_seed：state 必须是表（实际 " .. type(state) .. "）。")
    if not is_positive_integer(state.seed) then
        M.ensure_seed(state, random)
    end
end

-- M.system_random() -> { next_int(min, max) }：内建系统源，仅缺省兜底用；
-- 确定性宿主与测试必须注入固定源（§4.1）。Lua 5.1 os.time + math.randomseed 种子链；
-- §6.5：os.time 直调全模块仅此一处。next_int 区间语义对齐 C# IRandomService.Next：
-- 含下界、不含上界（返回 [min, max)），入参限 C# int 域且 min < max。
function M.system_random()
    math.randomseed(os.time())
    return {
        next_int = function(min_inclusive, max_exclusive)
            util.expect(is_int32(min_inclusive) and is_int32(max_exclusive)
                    and max_exclusive > min_inclusive,
                "world_random.system_random.next_int 需要整数区间 [min, max) 且 min < max（实际 "
                    .. tostring(min_inclusive) .. ", " .. tostring(max_exclusive) .. "）。")
            return math.random(min_inclusive, max_exclusive - 1)
        end,
    }
end

return M
