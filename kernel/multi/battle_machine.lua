-- kernel/multi/battle_machine.lua -- 可选战斗：纯规则状态机（纯库，任务 A）。
-- 合同：.zcode/battle-contract.md §3.2（冻结 API 与 bctx 形状）/§3.5（可入档）/§3.6（错误模型）/
-- §3.7（预算）；验收 2（确定性/重放/随机源存读往返）、3（胜负恰一次）、7（预算有界）。
-- require 白名单恰 kernel/util.lua（验收 1）；机器零事件发布零 I/O 零全局态——events 只入
-- bctx.events，发布归能力层（§3.2 尾注/§3.4）；独立可装，不涉 MUD/story/clock/resources。
-- C# 只作规则语义参考（合同 §1.1 规则层 5 种子集）：本文件迁移的是时间轴/行动校验/终局评估/
-- 重放校验四块核心语义，**不声称全部 C# 战斗已迁移**——技能/buff/移动/物品/反应/网格/AI/
-- 呈现/编排全不迁（§6 非目标）。
--
-- 语义冻结源（C# 本批逐行实读）：
--   时间轴：BattleEngine.Timeline.cs:52-94 AdvanceUntilNextAction——每调用独立预算 maxTicks、
--     每次无就绪单位即 tick++ 且仅存活单位 gauge+=speed；:96-102 就绪选择序
--     gauge↓→speed↓→Id Ordinal（字节序）↑；:8-50 BeginAction——行动者 clearing guard（:35
--     SetGuarding(false)）、ActionSerial++、ActionStarted 事件；BattleEngine.cs:143-164
--     EndActionCore——gauge=max(0,gauge-100)（:156）、ActionEnded 事件、评估非终局回 waiting；
--     BattleEngine.cs:13 ActionGaugeThreshold=100。预算耗尽时已推进的 tick 保留（C# 异常前
--     逐 tick 突变同构）；预算为**每调用独立**（Timeline.cs:52 maxTicks 形参，非全程累计）。
--   行动校验一处覆盖全部入口：BattleEngine.cs:82-117 ValidateActingUnit——已终局/无行动者/
--     非当前行动者/行动者已死/主行动已提交 → 失败 result（游戏内拒绝不抛错）；
--     BattleEngine.Actions.cs:635 主行动已提交二次门（guard/retreat 的 committedMainAction 路径）。
--   行动语义：guard=置守护+提交主行动+结束（Actions.cs:432-447）；wait 不提交主行动结束并
--     发 Waited 事件（:421-430）；end_action 同不提交且无专属事件（:415-419）；surrender
--     任意时刻（不必在行动中）直接 TryEnd("lose")（:505-522）；retreat 须在行动中+提交主
--     行动+置 has_retreated（:488-503）。伤害：ApplyDamage（Resources.cs:8-75）hp=max(0,hp-
--     amount)、死亡发 UnitDefeated(target,detail=source)+UnitKilled(source,detail=target)
--     （:62-65）；amount 负数抛错（:16）→ 本机对端口返回值 fail("invalid_argument")。
--   终局恰一次：BattleState.TryEnd（BattleState.cs:247-266）已终局返回 false 不改写、outcome
--     归一白名单 win/lose/timeout/retreat（BattleEncounterDefinition.cs:81-94，Trim+小写）、
--     未知抛 InvalidOperationException → 本机 fail("invalid_argument")。
--   终局评估序：BattleCompletionEvaluator.cs:18-56 retreat 优先 → win 全满足（非空）→
--     lose 任一（非空）→ timeout（max_action_count 非负且 ActionSerial≥）；条件谓词 :66-113。
--     条件种实数 13（:66-113 逐 case 计数），本批迁 5 种子集＝聚合队伍系 4＋行动数系 1；
--     个体系 4（依赖 C# Character/Unit 引用）与到达位置系 4（依赖 Grid.Topology）不迁留
--     扩展位（§1.1 修订/§0-A）。kind 归一 Trim+小写（BattleDefinition.cs:386-389）。
--   重放：BattleCommandReplayRunner.cs:20-72 Replay——trace 非空前检（:27-33）、index 严格
--     递增（:36-47）、surrender/retreat 必末条（:54-68）；:79-126 ExecuteCommand 每命令恰产
--     一 trace 且逐字段一致（FindMismatch :297-379），机器 fail（C# ArgumentException/
--     InvalidOperationException）转失败 result；:253-283 EnsureAction——行动中须同行动者且
--     同 serial，等待态须 serial+1 并推进时间轴核对行动者。failed_index 对齐 C#
--     failedCommand 在 commands 列表的 **0 基位置**（executed=已成功执行命令数）。
--   damage 双来源（合同 §3.2 修订冻结）：宿主端口全权（随机伤害/守护减伤/友伤修正全在
--     端口内，端口自读 bctx 与注入源）；未注入时缺省＝**显式声明的本机策略**「零随机零
--     修正直伤 attacker.power」——非 C# 曲线复刻：BattleDamageCalculator.cs 技能/属性曲线
--     与 BattleDamageRules.cs:5-6 固定乘数（守护 0.5/友伤 0.25）全数不迁不捏造（§6）。
--
-- 【语义裁决：completion=nil 时的 retreat】合同 §3.2 明文「completion=nil=无自动终局
-- （surrender/retreat 仍可终局）」以合同为准：撤退检查（Evaluator.cs:26-29 任一
-- team==player_team 单位 has_retreated）脱离 completion!=nil 门独立评估——玩家队单位
-- 撤退即 try_end("retreat")；敌方单位撤退不触发（评估器只认玩家队），此时若 completion
-- 非空仍按条件评估（与 C# Evaluate 检查序一致）。C# 引擎侧 retreat 经 TryCompleteBattle
-- 受 completion!=nil 门控（BattleEngine.cs:166-171），无 completion 时撤退后战斗继续且
-- 撤退者因 GetLivingUnits 不过滤 HasRetreated 仍可再被选中——本机取合同文本语义，不复制
-- 该引擎侧死路形态；编排层存活回退（BattleService.cs:193-199）属宿主呈现层不迁。
--
-- 缺省随机源（无注入时按 seed 自建）：递推式与 battle_random.lua 文件头冻结项**逐项一致**
-- （种子混出 mul32(seed mod 2^32,16777619) xor 2654435769、0→1 防不动点；xorshift32
-- (13,17,5) 步进；先推进后取值；uint32 截断域）——独立实现、零 require（§3.1 依赖隔离：
-- 任务 A 不 require battle_random，仅共享冻结形状与递推式；同 seed 两实现序列逐值一致）。
-- 源状态＝纯表字段 {seed, seq}：函数经元表 __index 暴露（pairs 只见两键 → util.deepcopy
-- 得纯状态，§3.5「无函数无环」自动满足）；恢复＝M.default_random(纯状态表) 就地重绑续接
-- 序列位置（恢复配方与 battle_random.make 恢复形态同构，fixture 任选其一）。
-- 机器规则面零随机消费（damage 缺省零随机、终局/时间轴全确定）——bctx.random 仅为宿主
-- damage 端口与下游结算而存。
--
-- bctx 冻结数据面（§3.2）之外的**两簿记字段**（语义必需，非新增自由面）：
--   main_committed——行动内主行动已提交位（C# BattleActionContext.HasCommittedMainAction
--     的 bctx 平面化；§3.2 行动校验第五条「主行动已提交」的唯一可达状态载体）；
--   damage——注入端口引用（函数），机器无其他可达存储；无端口时为 nil（pairs 不可见）。
--   端口/闭包不入档：§3.5 入档由 fixture 剥离 damage 并以 M.default_random 重绑 random。
--
-- 事件词表（snake_case ← C# BattleEventKind，事件形状 {kind,unit_id,detail?}）：
--   action_started/action_ended/waited/guarded/retreated/battle_ended(unit_id="",
--   detail=outcome)/damaged(unit_id=受击者,detail=伤害值文本)/unit_defeated(unit_id=受击者,
--   detail=来源)/unit_killed(unit_id=来源,detail=受击者)。
-- trace 命令词表：attack/guard/wait/end_action/surrender/retreat（C# BattleCommandKinds
--   同名五项＋本机原生 attack；trace 形状 {index(1起),tick,action_serial,kind,unit_id,
--   target_unit_id?,event_start_index(0基偏移,对齐 C# EventStartIndex),event_count}）。
-- 行动拒绝 result 词表（{success=false,reason=<token>}，token ← C# ValidateActingUnit 消息）：
--   battle_ended/no_unit_acting/not_acting_unit/acting_unit_defeated/main_action_committed/
--   target_not_alive/target_not_enemy；成功返回 {success=true}。
-- 校验次序：契约违规（形状错/未知 unit/未知 outcome → fail invalid_argument）优先于游戏内
--   拒绝（result）——kernel 错误模型（util.lua:2 契约违规抛错、游戏内拒绝返回 result）。

local util = require("kernel.util")

local M = {}

-- 冻结常量（§3.2/§3.7；C# BattleEngine.cs:13 与 Timeline.cs:52）。
M.GAUGE_THRESHOLD = 100
M.MAX_TICKS = 100000
M.MAX_REPLAY_COMMANDS = 100000

local U32 = 4294967296               -- 2^32：uint32 截断域（world_random.lua:20 先例）
local HALF = 65536                   -- 2^16：半字宽度（world_random.lua:21 先例）
local PRIME = 16777619               -- 种子混出乘数（FNV 素数，world_random.lua:22 先例）
local SALT = 2654435769              -- 种子混出异或盐（黄金比率 0x9E3779B9）
local SHL1 = 8192                    -- 2^13：xorshift32 第一步左移
local SHR = 131072                   -- 2^17：xorshift32 第二步右移
local SHL2 = 32                      -- 2^5：xorshift32 第三步左移
local INT_MIN = -2147483648          -- C# int 域（next_int 入参域，IRandomService.cs:5-6）
local INT_MAX = 2147483647

local OUTCOME_WHITELIST = { win = true, lose = true, timeout = true, retreat = true }

-- 条件种冻结 5 种（§3.2；C# :66-113 无网格/无引用模型子集）。
local CONDITION_KINDS = {
    all_enemies_defeated = true,
    player_team_defeated = true,
    team_defeated = true,
    team_alive = true,
    action_count_reached = true,
}

------------------------------------------------------------------
-- 数值谓词（world_random.lua:28-46 先例：显式排除 ±inf/NaN）
------------------------------------------------------------------

local function is_integer(v)
    return type(v) == "number" and v == v
        and v ~= math.huge and v ~= -math.huge
        and math.floor(v) == v
end

local function is_nonneg_integer(v)
    return is_integer(v) and v >= 0
end

local function is_positive_integer(v)
    return is_integer(v) and v >= 1
end

------------------------------------------------------------------
-- 缺省随机源（递推式冻结见文件头；与 battle_random.lua §3.1 冻结项逐项一致）
------------------------------------------------------------------

-- 16 位半字异或：逐位累加（world_random.lua:49-62 先例）。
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

-- 32 位异或：高低半字各自 xor16 后拼装（world_random.lua:64-68 先例）。
local function xor32(x, y)
    return xor16(math.floor(x / HALF), math.floor(y / HALF)) * HALF
        + xor16(x % HALF, y % HALF)
end

-- 32 位模乘 a*b mod 2^32：半字分块（world_random.lua:70-82 先例；中间值 < 2^33 << 2^53）。
local function mul32(a, b)
    local a_hi = math.floor(a / HALF)
    local a_lo = a % HALF
    local b_hi = math.floor(b / HALF)
    local b_lo = b % HALF
    local cross = (a_hi * b_lo + a_lo * b_hi) % HALF
    local low = (a_lo * b_lo) % U32
    return (cross * HALF + low) % U32
end

-- 种子混出初值字（冻结：mul32(seed mod 2^32, 16777619) xor 2654435769；0→1 防不动点）。
local function mix_seed(seed)
    local v = xor32(mul32(seed % U32, PRIME), SALT)
    if v == 0 then
        return 1
    end
    return v
end

-- 步进一步：xorshift32(13,17,5)，先推进后取值（冻结；乘幂实现移位，floor 除实现右移）。
local function advance_state(state)
    local x = state.seq
    x = xor32(x, (x * SHL1) % U32)      -- x ^= x<<13
    x = xor32(x, math.floor(x / SHR))   -- x ^= x>>17
    x = xor32(x, (x * SHL2) % U32)      -- x ^= x<<5
    state.seq = x
    return x
end

-- 把递推行为就地挂到状态表本体：每源独立元表、闭包只持该表引用；全部可变状态都在
-- {seed, seq} 字段（无闭包隐藏态）；pairs 只见两键 → util.deepcopy 得纯状态。
local function bind_random(state)
    local mt = {
        __index = {
            next_int = function(min_inclusive, max_exclusive)
                util.expect(is_integer(min_inclusive) and is_integer(max_exclusive)
                        and min_inclusive >= INT_MIN and max_exclusive <= INT_MAX
                        and max_exclusive > min_inclusive,
                    "battle_machine.next_int 需要整数区间 [min, max) 且 min < max、"
                        .. "限 C# int 域（实际 "
                        .. tostring(min_inclusive) .. ", " .. tostring(max_exclusive) .. "）。")
                util.expect(state.seed >= 1,
                    "battle_machine.next_int：源未播种（seed=0=未播种标记），"
                        .. "抽取前须以正整数种子构造。")
                local width = max_exclusive - min_inclusive
                return min_inclusive + (advance_state(state) % width)
            end,
            next_double = function()
                util.expect(state.seed >= 1,
                    "battle_machine.next_double：源未播种（seed=0=未播种标记）。")
                return advance_state(state) / U32
            end,
        },
    }
    setmetatable(state, mt)
    return state
end

-- M.default_random(seed_or_state)：缺省源构造/恢复双形态（镜像 battle_random.make 面形，
-- 供无注入战斗与 §3.5 恢复配方使用）。
--   1) 数字形态：正整数 seed → 新建源（序列位置由混出式起步）；0=未播种标记（可构造可
--      序列化，抽取即 fail）；负数/非整数/非数值 fail("invalid_argument")。
--   2) 表形态（恢复）：纯状态表 {seed, seq}（§3.5 深拷贝回来的表本体）——严格校验恰两键
--      （seed 非负整数；seq ∈ [0,2^32) 整数）后就地 setmetatable 并返回该表本体：序列位置
--      原样续接，restore 后 next 序列与不中断运行逐值一致（验收 2）。
function M.default_random(seed_or_state)
    if type(seed_or_state) == "table" then
        local state = seed_or_state
        local count, extra = 0, nil
        for k, _ in pairs(state) do
            count = count + 1
            if k ~= "seed" and k ~= "seq" then
                extra = tostring(k)
            end
        end
        util.expect(count == 2 and extra == nil,
            "battle_machine.default_random：恢复形态状态表必须恰含 seed/seq 两键（实际 "
                .. tostring(count) .. " 键"
                .. (extra and ("，多余键 " .. extra) or "") .. "）。")
        util.expect(is_nonneg_integer(state.seed),
            "battle_machine.default_random：状态表 seed 必须是非负整数（实际 "
                .. tostring(state.seed) .. "）。")
        util.expect(is_nonneg_integer(state.seq) and state.seq < U32,
            "battle_machine.default_random：状态表 seq 必须是 [0, 2^32) 整数（实际 "
                .. tostring(state.seq) .. "）。")
        return bind_random(state)
    end
    util.expect(is_nonneg_integer(seed_or_state),
        "battle_machine.default_random：seed 必须是非负整数（0=未播种；实际 "
            .. tostring(seed_or_state) .. "）。")
    local state = { seed = seed_or_state, seq = 0 }
    if seed_or_state >= 1 then
        state.seq = mix_seed(seed_or_state)
    end
    return bind_random(state)
end

-- 注入源形状校验（§3.1：next_int/next_double 均函数；镜像 battle_random.expect_random 面）。
local function expect_random_source(v, where)
    util.expect(type(v) == "table"
            and type(v.next_int) == "function"
            and type(v.next_double) == "function",
        "battle_machine." .. where .. "：注入源必须是含 next_int/next_double 函数的表（实际 "
            .. tostring(v) .. "）。")
end

------------------------------------------------------------------
-- 通用谓词与机器内部件
------------------------------------------------------------------

-- 字符串归一（对齐 C# Trim().ToLowerInvariant()——BattleEncounterDefinition.cs:88-89）。
local function normalize_text(v)
    if type(v) ~= "string" then
        return nil
    end
    return string.lower(string.match(v, "^%s*(.-)%s*$") or v)
end

local function find_unit(bctx, unit_id)
    for _, unit in ipairs(bctx.units) do
        if unit.id == unit_id then
            return unit
        end
    end
    return nil
end

local function add_event(bctx, kind, unit_id, detail)
    bctx.events[#bctx.events + 1] = detail ~= nil
        and { kind = kind, unit_id = unit_id, detail = detail }
        or { kind = kind, unit_id = unit_id }
end

-- trace 条目（index 1 起递增；event_start_index 为 0 基偏移、对齐 C# EventStartIndex）。
local function record_command(bctx, kind, unit_id, target_unit_id, event_start)
    bctx.trace[#bctx.trace + 1] = {
        index = #bctx.trace + 1,
        tick = bctx.tick,
        action_serial = bctx.action_serial,
        kind = kind,
        unit_id = unit_id,
        target_unit_id = target_unit_id,
        event_start_index = event_start,
        event_count = #bctx.events - event_start,
    }
end

-- bctx 形状守卫（§3.5 存档坏状态的机器面：restore 后的 bctx 须经此关才可操作）。
local function expect_bctx(bctx, where)
    util.expect(type(bctx) == "table"
            and util.is_array(bctx.units)
            and type(bctx.tick) == "number"
            and is_integer(bctx.action_serial)
            and (bctx.phase == "waiting" or bctx.phase == "action" or bctx.phase == "ended")
            and util.is_array(bctx.events)
            and util.is_array(bctx.trace)
            and is_integer(bctx.player_team)
            and is_positive_integer(bctx.max_ticks)
            and (bctx.outcome == nil or OUTCOME_WHITELIST[bctx.outcome] == true),
        "battle_machine." .. where .. "：bctx 形状不符（须经 M.new_battle 构造或按 §3.5 "
            .. "存档恢复；实际 " .. tostring(bctx) .. "）。")
end

-- 行动校验（C# ValidateActingUnit :82-117 前四类；主行动已提交位由调用方按入口补查）。
-- 返回拒绝 token 或 nil。
local function acting_rejection(bctx, unit_id)
    if bctx.phase == "ended" then
        return "battle_ended"
    end
    if bctx.phase ~= "action" or bctx.acting_unit_id == nil then
        return "no_unit_acting"
    end
    if bctx.acting_unit_id ~= unit_id then
        return "not_acting_unit"
    end
    local unit = find_unit(bctx, unit_id)
    if unit == nil or not unit.is_alive then
        return "acting_unit_defeated"
    end
    return nil
end

local function reject(reason)
    return { success = false, reason = reason }
end

-- M.try_end(bctx, outcome) -> boolean：终局恰一次（BattleState.cs:247-266 语义）。
-- 已终局返回 false 不改写；outcome 归一白名单 win/lose/timeout/retreat，未知/非字符串
-- fail("invalid_argument")。
function M.try_end(bctx, outcome)
    expect_bctx(bctx, "try_end")
    if bctx.phase == "ended" then
        return false
    end
    local normalized = normalize_text(outcome)
    util.expect(normalized ~= nil and OUTCOME_WHITELIST[normalized] == true,
        "battle_machine.try_end：outcome 必须归一到 win/lose/timeout/retreat 白名单（实际 "
            .. tostring(outcome) .. "）。")
    bctx.outcome = normalized
    bctx.phase = "ended"
    bctx.acting_unit_id = nil
    add_event(bctx, "battle_ended", "", normalized)
    return true
end

-- 条件谓词（5 种子集，C# :66-113 逐条同构；空集量词语义保持 C# All/Any 原样）。
local function condition_met(bctx, condition)
    local kind = condition.kind
    if kind == "all_enemies_defeated" then
        -- All(team != player_team → !alive)；无敌单位 → true（All 空真，C# :68-69）。
        for _, unit in ipairs(bctx.units) do
            if unit.team ~= bctx.player_team and unit.is_alive then
                return false
            end
        end
        return true
    elseif kind == "player_team_defeated" then
        -- All(team == player_team → !alive)；空队 → true（C# :70-71）。
        for _, unit in ipairs(bctx.units) do
            if unit.team == bctx.player_team and unit.is_alive then
                return false
            end
        end
        return true
    elseif kind == "team_defeated" then
        -- All(team == condition.team → !alive)；无该队单位 → true（C# :72-73）。
        for _, unit in ipairs(bctx.units) do
            if unit.team == condition.team and unit.is_alive then
                return false
            end
        end
        return true
    elseif kind == "team_alive" then
        -- Any(team == condition.team 且 alive)；无该队单位 → false（C# :74-75）。
        for _, unit in ipairs(bctx.units) do
            if unit.team == condition.team and unit.is_alive then
                return true
            end
        end
        return false
    elseif kind == "action_count_reached" then
        -- ActionSerial >= action_count（C# :110-111）。
        return bctx.action_serial >= condition.action_count
    end
    -- new_battle 已拒未知 kind；防御性 false（C# `_ => false`）。
    return false
end

-- 终局评估（BattleCompletionEvaluator.cs:18-56 检查序 + BattleEngine.cs:166-175 装配）。
-- 撤退检查脱离 completion 门（文件头「语义裁决」）；completion=nil 时条件评估跳过
-- （BattleEngine.cs:168-171）。返回是否已终局。
local function evaluate_completion(bctx)
    for _, unit in ipairs(bctx.units) do
        if unit.team == bctx.player_team and unit.has_retreated then
            return M.try_end(bctx, "retreat")
        end
    end
    local completion = bctx.completion
    if completion ~= nil then
        if #completion.win_conditions > 0 then
            local all_met = true
            for _, condition in ipairs(completion.win_conditions) do
                if not condition_met(bctx, condition) then
                    all_met = false
                    break
                end
            end
            if all_met then
                return M.try_end(bctx, "win")
            end
        end
        if #completion.lose_conditions > 0 then
            for _, condition in ipairs(completion.lose_conditions) do
                if condition_met(bctx, condition) then
                    return M.try_end(bctx, "lose")
                end
            end
        end
        local max_action_count = completion.max_action_count
        if max_action_count ~= nil and max_action_count >= 0
            and bctx.action_serial >= max_action_count then
            -- timeout_outcome 归一：未知回落 timeout（C# :47-52 Normalize/IsKnown 同构）。
            local timeout_outcome = normalize_text(completion.timeout_outcome)
            if timeout_outcome == nil or not OUTCOME_WHITELIST[timeout_outcome] then
                timeout_outcome = "timeout"
            end
            return M.try_end(bctx, timeout_outcome)
        end
    end
    return false
end

-- 行动收束（BattleEngine.cs:143-164 EndActionCore：gauge 减阈值下限 0、ActionEnded 事件、
-- 评估非终局回 waiting）。
local function end_action_core(bctx, unit, committed_main)
    bctx.main_committed = committed_main
    bctx.phase = "action"
    unit.action_gauge = math.max(0, unit.action_gauge - M.GAUGE_THRESHOLD)
    bctx.acting_unit_id = nil
    add_event(bctx, "action_ended", unit.id)
    if not evaluate_completion(bctx) then
        bctx.phase = "waiting"
    end
end

-- 行动者中途死亡收束（BattleEngine.cs:124-141 CollapseDefeatedActingUnit：damage 端口
-- 击杀行动者时命令照记、行动收束、终局评估）。
local function collapse_acting(bctx, unit)
    bctx.main_committed = true
    bctx.phase = "action"
    unit.action_gauge = math.max(0, unit.action_gauge - M.GAUGE_THRESHOLD)
    bctx.acting_unit_id = nil
    add_event(bctx, "action_ended", unit.id)
    if not evaluate_completion(bctx) then
        bctx.phase = "waiting"
    end
end

------------------------------------------------------------------
-- M.new_battle
------------------------------------------------------------------

local OPT_KEYS = {
    units = true, completion = true, seed = true, random = true,
    player_team = true, max_ticks = true, damage = true,
}
local UNIT_KEYS = {
    id = true, team = true, hp = true, max_hp = true,
    action_speed = true, power = true,
}
local COMPLETION_KEYS = {
    win_conditions = true, lose_conditions = true,
    max_action_count = true, timeout_outcome = true,
}
local CONDITION_KEYS = { kind = true, team = true, action_count = true }

local function validate_condition(item, list_name, position)
    util.expect(type(item) == "table",
        "battle_machine.new_battle：" .. list_name .. "[" .. position .. "] 必须是表。")
    for k, _ in pairs(item) do
        util.expect(CONDITION_KEYS[k] == true,
            "battle_machine.new_battle：" .. list_name .. "[" .. position
                .. "] 未知键 '" .. tostring(k) .. "'（冻结键 kind/team/action_count）。")
    end
    local kind = normalize_text(item.kind)
    util.expect(kind ~= nil and CONDITION_KINDS[kind] == true,
        "battle_machine.new_battle：" .. list_name .. "[" .. position
            .. "] kind 须为冻结 5 种之一（all_enemies_defeated/player_team_defeated/"
            .. "team_defeated/team_alive/action_count_reached；实际 " .. tostring(item.kind)
            .. "）。个体系/位置系条件不迁（合同 §0-A/§6）。")
    if kind == "team_defeated" or kind == "team_alive" then
        util.expect(is_integer(item.team),
            "battle_machine.new_battle：" .. kind .. " 条件须整数 team（实际 "
                .. tostring(item.team) .. "）。")
        return { kind = kind, team = item.team }
    elseif kind == "action_count_reached" then
        util.expect(is_nonneg_integer(item.action_count),
            "battle_machine.new_battle：action_count_reached 条件须非负整数 action_count"
                .. "（实际 " .. tostring(item.action_count) .. "）。")
        return { kind = kind, action_count = item.action_count }
    end
    return { kind = kind }
end

local function validate_condition_list(list, list_name)
    if list == nil then
        return {}
    end
    util.expect(util.is_array(list),
        "battle_machine.new_battle：" .. list_name .. " 必须是数组。")
    local out = {}
    for i, item in ipairs(list) do
        out[i] = validate_condition(item, list_name, i)
    end
    return out
end

local function validate_completion(completion)
    util.expect(type(completion) == "table",
        "battle_machine.new_battle：completion 必须是表或 nil。")
    for k, _ in pairs(completion) do
        util.expect(COMPLETION_KEYS[k] == true,
            "battle_machine.new_battle：completion 未知键 '" .. tostring(k) .. "'。")
    end
    local max_action_count = completion.max_action_count
    util.expect(max_action_count == nil or is_nonneg_integer(max_action_count),
        "battle_machine.new_battle：max_action_count 须非负整数或 nil（实际 "
            .. tostring(max_action_count) .. "）。")
    local timeout_outcome = completion.timeout_outcome
    if timeout_outcome == nil then
        timeout_outcome = "timeout"
    end
    util.expect(type(timeout_outcome) == "string",
        "battle_machine.new_battle：timeout_outcome 须字符串（实际 "
            .. tostring(timeout_outcome) .. "）。")
    return {
        win_conditions = validate_condition_list(completion.win_conditions, "win_conditions"),
        lose_conditions = validate_condition_list(completion.lose_conditions, "lose_conditions"),
        max_action_count = max_action_count,
        timeout_outcome = timeout_outcome,
    }
end

-- M.new_battle{ units, completion=nil, seed=nil, random=nil, player_team=1,
--   max_ticks=100000, damage=nil } -> bctx（§3.2 冻结签名）。
function M.new_battle(opts)
    util.expect(type(opts) == "table",
        "battle_machine.new_battle：opts 必须是表（实际 " .. tostring(opts) .. "）。")
    for k, _ in pairs(opts) do
        util.expect(OPT_KEYS[k] == true,
            "battle_machine.new_battle：未知键 '" .. tostring(k)
                .. "'（冻结键 units/completion/seed/random/player_team/max_ticks/damage）。")
    end

    -- units：非空数组，项形状冻结，id 唯一（§3.2）。
    local units_input = opts.units
    util.expect(util.is_array(units_input) and #units_input >= 1,
        "battle_machine.new_battle：units 必须是非空数组。")
    local units = {}
    local seen_ids = {}
    for i, spec in ipairs(units_input) do
        util.expect(type(spec) == "table",
            "battle_machine.new_battle：units[" .. i .. "] 必须是表。")
        for k, _ in pairs(spec) do
            util.expect(UNIT_KEYS[k] == true,
                "battle_machine.new_battle：units[" .. i .. "] 未知键 '" .. tostring(k)
                    .. "'（冻结键 id/team/hp/max_hp/action_speed/power）。")
        end
        util.expect(util.is_nonempty_string(spec.id),
            "battle_machine.new_battle：units[" .. i .. "].id 须非空字符串（实际 "
                .. tostring(spec.id) .. "）。")
        util.expect(seen_ids[spec.id] == nil,
            "battle_machine.new_battle：unit id '" .. spec.id .. "' 重复。")
        seen_ids[spec.id] = true
        util.expect(is_integer(spec.team),
            "battle_machine.new_battle：units[" .. i .. "].team 须整数（实际 "
                .. tostring(spec.team) .. "）。")
        util.expect(is_positive_integer(spec.hp),
            "battle_machine.new_battle：units[" .. i .. "].hp 须正整数（实际 "
                .. tostring(spec.hp) .. "）。")
        local max_hp = spec.max_hp == nil and spec.hp or spec.max_hp
        util.expect(is_positive_integer(max_hp),
            "battle_machine.new_battle：units[" .. i .. "].max_hp 须正整数（实际 "
                .. tostring(max_hp) .. "）。")
        local action_speed = spec.action_speed == nil and 1 or spec.action_speed
        util.expect(is_positive_integer(action_speed),
            "battle_machine.new_battle：units[" .. i .. "].action_speed 须正整数（实际 "
                .. tostring(action_speed) .. "）。")
        local power = spec.power == nil and 0 or spec.power
        util.expect(is_nonneg_integer(power),
            "battle_machine.new_battle：units[" .. i .. "].power 须非负整数（实际 "
                .. tostring(power) .. "）。")
        units[i] = {
            id = spec.id,
            team = spec.team,
            hp = spec.hp,
            max_hp = max_hp,
            action_speed = action_speed,
            power = power,
            is_alive = true,
            is_guarding = false,
            has_retreated = false,
            action_gauge = 0,
        }
    end

    -- completion：nil=无自动终局（surrender/retreat 仍可终局，见文件头语义裁决）。
    local completion = nil
    if opts.completion ~= nil then
        completion = validate_completion(opts.completion)
    end

    -- random 注入优先，缺省须 seed（§3.2）；0=未播种不作战斗缺省（须正整数）。
    local random
    if opts.random ~= nil then
        expect_random_source(opts.random, "new_battle")
        random = opts.random
    else
        util.expect(is_positive_integer(opts.seed),
            "battle_machine.new_battle：未注入 random 时须正整数 seed（0=未播种标记；实际 "
                .. tostring(opts.seed) .. "）。")
        random = M.default_random(opts.seed)
    end

    local player_team = opts.player_team == nil and 1 or opts.player_team
    util.expect(is_integer(player_team),
        "battle_machine.new_battle：player_team 须整数（实际 " .. tostring(player_team) .. "）。")
    local max_ticks = opts.max_ticks == nil and M.MAX_TICKS or opts.max_ticks
    util.expect(is_positive_integer(max_ticks),
        "battle_machine.new_battle：max_ticks 须正整数（实际 " .. tostring(max_ticks) .. "）。")
    local damage = opts.damage
    util.expect(damage == nil or type(damage) == "function",
        "battle_machine.new_battle：damage 须函数或 nil（实际 " .. tostring(damage) .. "）。")

    return {
        units = units,
        tick = 0,
        action_serial = 0,
        phase = "waiting",
        outcome = nil,
        acting_unit_id = nil,
        events = {},
        trace = {},
        random = random,
        player_team = player_team,
        completion = completion,
        max_ticks = max_ticks,
        main_committed = false,
        damage = damage,
    }
end

------------------------------------------------------------------
-- M.advance（时间轴推进）
------------------------------------------------------------------

-- 就绪选择（Timeline.cs:96-102）：存活且 gauge≥100；gauge↓→speed↓→id 字节序↑
-- （Lua 字符串 < 为字节序，ASCII 域与 C# StringComparer.Ordinal 一致）。
local function select_ready(bctx)
    local best = nil
    for _, unit in ipairs(bctx.units) do
        if unit.is_alive and unit.action_gauge >= M.GAUGE_THRESHOLD then
            if best == nil
                or unit.action_gauge > best.action_gauge
                or (unit.action_gauge == best.action_gauge
                    and (unit.action_speed > best.action_speed
                        or (unit.action_speed == best.action_speed and unit.id < best.id))) then
                best = unit
            end
        end
    end
    return best
end

-- M.advance(bctx) -> acting_unit_id（§3.2）：每调用独立预算 max_ticks（Timeline.cs:52-94）；
-- 预算耗尽 fail("battle_budget_exhausted")（已推进 tick 保留，C# 同构）；已终局/行动中
-- 推进 fail("invalid_argument")（C# AdvanceUntilNextAction/BeginAction 抛 InvalidOperationException）。
function M.advance(bctx)
    expect_bctx(bctx, "advance")
    util.expect(bctx.phase ~= "ended",
        "battle_machine.advance：战斗已终局（outcome=" .. tostring(bctx.outcome)
            .. "），不可推进。")
    util.expect(bctx.phase ~= "action",
        "battle_machine.advance：单位行动中（acting_unit_id=" .. tostring(bctx.acting_unit_id)
            .. "），不可推进。")
    for _ = 1, bctx.max_ticks do
        local ready = select_ready(bctx)
        if ready ~= nil then
            -- BeginAction（Timeline.cs:8-50）：clearing guard、serial++、ActionStarted 事件。
            ready.is_guarding = false
            bctx.phase = "action"
            bctx.action_serial = bctx.action_serial + 1
            bctx.acting_unit_id = ready.id
            bctx.main_committed = false
            add_event(bctx, "action_started", ready.id)
            return ready.id
        end
        bctx.tick = bctx.tick + 1
        for _, unit in ipairs(bctx.units) do
            if unit.is_alive then
                unit.action_gauge = unit.action_gauge + unit.action_speed
            end
        end
    end
    util.fail("battle_budget_exhausted",
        "battle_machine.advance：预算 " .. bctx.max_ticks .. " tick 内无单位就绪（§3.7）。")
end

------------------------------------------------------------------
-- damage 解析（双来源冻结：端口全权 / 显式缺省策略）
------------------------------------------------------------------

local function resolve_damage(bctx, attacker, target)
    if bctx.damage ~= nil then
        local amount = bctx.damage(bctx, attacker, target)
        util.expect(is_nonneg_integer(amount),
            "battle_machine.act_attack：damage 端口必须返回非负整数（实际 "
                .. tostring(amount) .. "）。")
        return amount
    end
    -- 显式缺省策略：零随机零修正直伤 attacker.power（合同 §3.2 修订；C# 曲线/乘数不迁）。
    return attacker.power
end

------------------------------------------------------------------
-- 行动 API（§3.2；拒绝返回 result，契约违规 fail）
------------------------------------------------------------------

-- M.act_attack(bctx, unit_id, target_id)：主行动。校验序＝形状/未知 unit（fail）→ 行动状态
-- （result，ValidateActingUnit :82-117）→ 主行动位（:635）→ 目标存活且敌方（result）。
-- 扣血=damage 端口/缺省策略；hp≤0 → is_alive=false+UnitDefeated/UnitKilled 事件+终局评估
-- （Resources.cs:55-65）。行动者被端口击杀 → 收束（Collapse :124-141）且命令照记。
function M.act_attack(bctx, unit_id, target_id)
    expect_bctx(bctx, "act_attack")
    util.expect(util.is_nonempty_string(unit_id),
        "battle_machine.act_attack：unit_id 须非空字符串（实际 " .. tostring(unit_id) .. "）。")
    util.expect(util.is_nonempty_string(target_id),
        "battle_machine.act_attack：target_id 须非空字符串（实际 " .. tostring(target_id) .. "）。")
    local attacker = find_unit(bctx, unit_id)
    util.expect(attacker ~= nil,
        "battle_machine.act_attack：未知 unit '" .. tostring(unit_id) .. "'。")
    local target = find_unit(bctx, target_id)
    util.expect(target ~= nil,
        "battle_machine.act_attack：未知 unit '" .. tostring(target_id) .. "'。")
    local rejection = acting_rejection(bctx, unit_id)
    if rejection ~= nil then
        return reject(rejection)
    end
    if bctx.main_committed then
        return reject("main_action_committed")
    end
    if not target.is_alive then
        return reject("target_not_alive")
    end
    if target.team == attacker.team then
        return reject("target_not_enemy")
    end

    local event_start = #bctx.events
    local amount = resolve_damage(bctx, attacker, target)
    add_event(bctx, "damaged", target.id, tostring(amount))
    target.hp = math.max(0, target.hp - amount)
    if target.is_alive and target.hp == 0 then
        target.is_alive = false
        add_event(bctx, "unit_defeated", target.id, attacker.id)
        add_event(bctx, "unit_killed", attacker.id, target.id)
    end
    if attacker.is_alive then
        end_action_core(bctx, attacker, true)
    else
        collapse_acting(bctx, attacker)
    end
    record_command(bctx, "attack", unit_id, target_id, event_start)
    return { success = true }
end

-- 通用结束行动命令（C# EndActionWithCommand :617-664：校验 → configure → 事件 → 收束 → 照记）。
local function end_with_command(bctx, where, unit_id, kind, opts)
    expect_bctx(bctx, where)
    util.expect(util.is_nonempty_string(unit_id),
        "battle_machine." .. where .. "：unit_id 须非空字符串（实际 " .. tostring(unit_id) .. "）。")
    local unit = find_unit(bctx, unit_id)
    util.expect(unit ~= nil,
        "battle_machine." .. where .. "：未知 unit '" .. tostring(unit_id) .. "'。")
    local rejection = acting_rejection(bctx, unit_id)
    if rejection ~= nil then
        return reject(rejection)
    end
    if opts.committed and bctx.main_committed then
        return reject("main_action_committed")
    end
    local event_start = #bctx.events
    if opts.configure ~= nil then
        opts.configure(unit)
    end
    if opts.event_kind ~= nil then
        add_event(bctx, opts.event_kind, unit.id)
    end
    end_action_core(bctx, unit, opts.committed)
    record_command(bctx, kind, unit_id, nil, event_start)
    return { success = true }
end

-- M.act_guard：置 is_guarding、提交主行动并结束（Actions.cs:432-447）。
function M.act_guard(bctx, unit_id)
    return end_with_command(bctx, "act_guard", unit_id, "guard", {
        event_kind = "guarded",
        committed = true,
        configure = function(unit)
            unit.is_guarding = true
        end,
    })
end

-- M.act_wait：不提交主行动结束，发 waited 事件（Actions.cs:421-430）。
function M.act_wait(bctx, unit_id)
    return end_with_command(bctx, "act_wait", unit_id, "wait", {
        event_kind = "waited",
        committed = false,
    })
end

-- M.act_end：不提交主行动结束，无专属事件（Actions.cs:415-419；收束自记 action_ended）。
function M.act_end(bctx, unit_id)
    return end_with_command(bctx, "act_end", unit_id, "end_action", {
        committed = false,
    })
end

-- M.act_retreat：须在行动中、提交主行动、置 has_retreated → 终局评估 retreat
-- （Actions.cs:488-503、Evaluator.cs:26-29；敌方撤退不触发，见文件头语义裁决）。
function M.act_retreat(bctx, unit_id)
    return end_with_command(bctx, "act_retreat", unit_id, "retreat", {
        event_kind = "retreated",
        committed = true,
        configure = function(unit)
            unit.has_retreated = true
        end,
    })
end

-- M.act_surrender：任意时刻（不必在行动中）→ try_end("lose")（Actions.cs:505-522）。
-- 机器统一校验已知 unit（合同 §3.2「未知 unit → fail」；C# 仅校验非空白，不解析单位）。
function M.act_surrender(bctx, unit_id)
    expect_bctx(bctx, "act_surrender")
    util.expect(util.is_nonempty_string(unit_id),
        "battle_machine.act_surrender：unit_id 须非空字符串（实际 " .. tostring(unit_id) .. "）。")
    util.expect(find_unit(bctx, unit_id) ~= nil,
        "battle_machine.act_surrender：未知 unit '" .. tostring(unit_id) .. "'。")
    if bctx.phase == "ended" then
        return reject("battle_ended")
    end
    local event_start = #bctx.events
    M.try_end(bctx, "lose")
    record_command(bctx, "surrender", unit_id, nil, event_start)
    return { success = true }
end

------------------------------------------------------------------
-- M.replay（重放校验，BattleCommandReplayRunner.cs 语义）
------------------------------------------------------------------

local REPLAY_ENSURE_KINDS = {
    attack = true, guard = true, wait = true, end_action = true, retreat = true,
}

local function trace_mismatch(expected, actual)
    if expected.index ~= actual.index then
        return string.format("Replay command index mismatch. Expected '%s', got '%s'.",
            tostring(expected.index), tostring(actual.index))
    end
    if expected.tick ~= actual.tick then
        return string.format("Replay command tick mismatch. Expected '%s', got '%s'.",
            tostring(expected.tick), tostring(actual.tick))
    end
    if expected.action_serial ~= actual.action_serial then
        return string.format(
            "Replay command action serial mismatch. Expected '%s', got '%s'.",
            tostring(expected.action_serial), tostring(actual.action_serial))
    end
    if expected.kind ~= actual.kind then
        return string.format("Replay command kind mismatch. Expected '%s', got '%s'.",
            tostring(expected.kind), tostring(actual.kind))
    end
    if expected.unit_id ~= actual.unit_id then
        return string.format("Replay command unit mismatch. Expected '%s', got '%s'.",
            tostring(expected.unit_id), tostring(actual.unit_id))
    end
    if expected.target_unit_id ~= actual.target_unit_id then
        return string.format("Replay command target unit mismatch. Expected '%s', got '%s'.",
            tostring(expected.target_unit_id), tostring(actual.target_unit_id))
    end
    if expected.event_start_index ~= actual.event_start_index then
        return string.format("Replay command event start mismatch. Expected '%s', got '%s'.",
            tostring(expected.event_start_index), tostring(actual.event_start_index))
    end
    if expected.event_count ~= actual.event_count then
        return string.format("Replay command event count mismatch. Expected '%s', got '%s'.",
            tostring(expected.event_count), tostring(actual.event_count))
    end
    return nil
end

-- 0 基位置失败 result（对齐 C# BattleCommandReplayResult.Failed(executed, failedCommand)）。
local function replay_failure(position0, error_message)
    return {
        success = false,
        executed = position0,
        failed_index = position0,
        error = error_message,
    }
end

-- EnsureAction（ReplayRunner.cs:253-283）：行动中须同行动者同 serial；等待态须 serial+1
-- 并推进时间轴核对行动者。返回失败 result 或 nil。
local function replay_ensure_action(bctx, command)
    if bctx.phase == "action" then
        if bctx.acting_unit_id ~= command.unit_id then
            return replay_failure(0, string.format(
                "Replay expected acting unit '%s', but current acting unit is '%s'.",
                tostring(command.unit_id), tostring(bctx.acting_unit_id)))
        end
        if bctx.action_serial ~= command.action_serial then
            return replay_failure(0, string.format(
                "Replay expected action serial '%s', but current action serial is '%s'.",
                tostring(command.action_serial), tostring(bctx.action_serial)))
        end
        return nil
    end
    if command.action_serial ~= bctx.action_serial + 1 then
        return replay_failure(0, string.format(
            "Replay expected next action serial '%s', but command has '%s'.",
            tostring(bctx.action_serial + 1), tostring(command.action_serial)))
    end
    local acting_id = M.advance(bctx)
    if acting_id ~= command.unit_id then
        return replay_failure(0, string.format(
            "Replay expected acting unit '%s', but timeline selected '%s'.",
            tostring(command.unit_id), tostring(acting_id)))
    end
    return nil
end

-- 单命令执行（ReplayRunner.cs:79-126）：执行 → 恰一条 trace → 逐字段一致。
-- 返回失败 result 或 nil；机器 fail 由外层 pcall 转失败 result（C# catch 同构）。
local function replay_execute(bctx, command)
    util.expect(type(command) == "table", "replay 命令必须是表。")
    local kind = command.kind
    util.expect(util.is_nonempty_string(kind),
        "replay 命令须非空字符串 kind（实际 " .. tostring(kind) .. "）。")
    util.expect(util.is_nonempty_string(command.unit_id),
        "replay 命令须非空字符串 unit_id（实际 " .. tostring(command.unit_id) .. "）。")
    util.expect(is_nonneg_integer(command.action_serial),
        "replay 命令须非负整数 action_serial（实际 " .. tostring(command.action_serial) .. "）。")
    util.expect(is_nonneg_integer(command.tick),
        "replay 命令须非负整数 tick（实际 " .. tostring(command.tick) .. "）。")
    util.expect(is_nonneg_integer(command.event_start_index),
        "replay 命令须非负整数 event_start_index（实际 "
            .. tostring(command.event_start_index) .. "）。")
    util.expect(is_nonneg_integer(command.event_count),
        "replay 命令须非负整数 event_count（实际 " .. tostring(command.event_count) .. "）。")

    if REPLAY_ENSURE_KINDS[kind] then
        local failure = replay_ensure_action(bctx, command)
        if failure ~= nil then
            return failure
        end
    end

    local before = #bctx.trace
    local result
    if kind == "attack" then
        util.expect(util.is_nonempty_string(command.target_unit_id),
            "replay 命令 attack 须 target_unit_id（实际 "
                .. tostring(command.target_unit_id) .. "）。")
        result = M.act_attack(bctx, command.unit_id, command.target_unit_id)
    elseif kind == "guard" then
        result = M.act_guard(bctx, command.unit_id)
    elseif kind == "wait" then
        result = M.act_wait(bctx, command.unit_id)
    elseif kind == "end_action" then
        result = M.act_end(bctx, command.unit_id)
    elseif kind == "retreat" then
        result = M.act_retreat(bctx, command.unit_id)
    elseif kind == "surrender" then
        result = M.act_surrender(bctx, command.unit_id)
    else
        return replay_failure(0, "Unsupported battle replay command '" .. kind .. "'.")
    end

    if not result.success then
        return replay_failure(0, tostring(result.reason))
    end
    if #bctx.trace ~= before + 1 then
        return replay_failure(0,
            "Replay command '" .. kind .. "' did not produce exactly one command trace entry.")
    end
    local mismatch = trace_mismatch(command, bctx.trace[before + 1])
    if mismatch ~= nil then
        return replay_failure(0, mismatch)
    end
    return nil
end

-- M.replay(bctx_new, commands, random) -> {success, executed, failed_index?, error?}
-- （§3.2 冻结）。random 可选：非 nil 时校验注入形状并写入 bctx_new.random（重放会话源重
-- 注入），nil 保持既有源。failed_index 为 commands 列表 **0 基位置**（对齐 C# failedCommand
-- 位置语义；executed=已成功执行命令数）；commands 数超预算域上限（§3.7）fail
-- ("battle_budget_exhausted")；trace 非空前检失败返回 executed=0/failed_index=nil。
function M.replay(bctx, commands, random)
    expect_bctx(bctx, "replay")
    util.expect(type(commands) == "table" and util.is_array(commands),
        "battle_machine.replay：commands 必须是数组（实际 " .. tostring(commands) .. "）。")
    if #commands > M.MAX_REPLAY_COMMANDS then
        util.fail("battle_budget_exhausted",
            "battle_machine.replay：commands 数 " .. #commands .. " 超预算域上限 "
                .. M.MAX_REPLAY_COMMANDS .. "（§3.7 同预算域）。")
    end
    if random ~= nil then
        expect_random_source(random, "replay")
        bctx.random = random
    end
    if #bctx.trace ~= 0 then
        return {
            success = false,
            executed = 0,
            failed_index = nil,
            error = "Replay state must not already contain command trace entries.",
        }
    end
    local previous_index = 0
    for i = 1, #commands do
        local command = commands[i]
        -- index 严格递增（ReplayRunner.cs:36-47）；0 基位置 = i - 1。
        if type(command) ~= "table" or not is_nonneg_integer(command.index)
            or command.index <= previous_index then
            local shown = type(command) == "table" and tostring(command.index) or type(command)
            return replay_failure(i - 1,
                "Command index '" .. shown .. "' is not strictly increasing.")
        end
        previous_index = command.index

        local ok, failure = pcall(replay_execute, bctx, command)
        if not ok then
            -- 机器 fail{code,message} → 失败 result（C# ExecuteCommand catch
            -- ArgumentException/InvalidOperationException → BattleActionResult.Failed）。
            local message = type(failure) == "table" and tostring(failure.message)
                or tostring(failure)
            return replay_failure(i - 1, message)
        end
        if failure ~= nil then
            failure.executed = i - 1
            failure.failed_index = i - 1
            return failure
        end

        -- surrender/retreat 必末条（ReplayRunner.cs:54-68）：失败指向下一条命令（0 基=i）。
        if (command.kind == "surrender" or command.kind == "retreat") and i ~= #commands then
            return {
                success = false,
                executed = i,
                failed_index = i,
                error = command.kind == "surrender"
                    and "Surrender must be the final replay command."
                    or "Retreat must be the final replay command.",
            }
        end
    end
    return { success = true, executed = #commands }
end

return M
