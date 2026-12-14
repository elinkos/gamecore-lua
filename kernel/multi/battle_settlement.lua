-- kernel/multi/battle_settlement.lua -- 胜负奖励恰一次账本（任务 C）。
-- 合同：.zcode/battle-contract.md §3.3 冻结面 + §0 修订 D/E/F + §3.7 预算 + §3.8 恢复边界。
--
-- 性质：纯账本零发布零 I/O 零全局可变态；require 白名单恰 kernel/util.lua（§2 硬约束）；
-- 不 require battle_random / battle_machine（§2 修订 G 依赖隔离：A/B/C 互不 require，
-- 仅共享 §3 冻结形状，随机源与 bctx 一律 duck typing）；不 require
-- kernel.multi.resources.txn_gate——真实提交回执的读取归 fixture D（§3.4），本模块只
-- 提供 apply 侧账本置位与阶段门禁，不复制事务语义。
--
-- 阶段序冻结（§3.3）：finalized → applied → history_recorded → completed；
-- 乱序/回退 fail("battle_settlement_conflict")；每阶段幂等，重试不重写已固定事实。
-- entry 字段冻结（§3.3）：{ run_id, battle_id, outcome,
--   rewards=nil|{[币名]=非负整数}, rewards_finalized, rewards_applied,
--   history_recorded, history_entry_number, status }。
-- status ∈ "open"|"finalized"|"applied"|"history_recorded"|"completed"（与阶段位联动，
-- 供 resume 分支；阶段真值以布尔位为准）。
--
-- 握手映射（§3.3 修订；资源事务三段+明确回执冻结面 transact.lua:446-470 /
-- txn_gate.lua:100-104，桥不复制事务语义）：
--   prepare = M.fix_rewards          —— 奖励快照固化，零外部副作用，重试不重掷
--                                       （BattleService.cs:324-343 抽取一次固定）；
--   apply   = M.mark_rewards_applied —— 仅 fixture 在 pcall reward_sink(settlement) 后读
--                                       kernel.multi.resources.txn_gate.receipt(session)
--                                       真实提交回执（禁凭异常类型猜测）才调用：
--                                       committed=true（含 notified=false 通知中断形态，
--                                       外部奖励已提交）→ 置位，重试按 rewards_applied
--                                       跳过 sink 禁止重发；committed=false 或回执 nil →
--                                       不置位（外部零副作用），重试可重调 sink；
--   commit  = M.claim_history → M.mark_completed —— mark_completed 受门禁：win 且
--                                       rewards==nil 且 rewards_applied=false →
--                                       fail("battle_rewards_missing")（拒绝伪造零奖励，
--                                       BattleService.cs:345-355 语义）；空映射 {}＝宿主
--                                       显式零奖励决策放行；有桥 win 的 rewards_applied=
--                                       true 由 fixture 在 claim 前驱动（回执 committed
--                                       为证），账本不区分有桥/无桥，因此"先置 completed
--                                       后丢奖励"在握手结构上无路径；
--   recover = M.resume               —— restore 后按账本阶段续（幂等键=run_id，§3.8，
--                                       对齐 ResumeBattle 不需原 BattleState，
--                                       BattleService.cs:215-255）。
--
-- rewards 通用映射（§0 修订 E）：[币名]=非负整数，币名=非空字符串（对齐 wallet.lua:160-167
-- 币名/金额形状先例）；账本不解释币名语义，不硬编码 experience/silver/gold（transact §2.1
-- 零专名先例）。nil＝缺决策（win 门禁在 mark_completed 拦截）；{}＝显式零奖励决策。
--
-- run_id 双来源（§0 修订 D）：宿主提供优先（BattleService.cs:269-301 只消费幂等键）；
-- 本地生成仅经 M.create_run_id(random) 注入源驱动——禁 os.time/os.clock/math.random/
-- 全局计数器/_G/package 写入；未提供且未注入 random → fail("invalid_argument")。
--
-- 缺省结算（§0 修订 E）：M.calculate_settlement 未注入 calculate＝显式零奖励
-- {rewards={}}——零掷签、零币名、零随机消耗（bctx.random 不被推进，不扰动可重放序列）；
-- 原 gold_drop_chance/RollChance 缺省已撤销（最低经验 5/银 10 曲线属 C# 内容层
-- OrdinaryBattleVictorySettlementCalculator.cs:15-59，全归宿主 calculate 注入）。

local util = require("kernel.util")

local M = {}

-- outcome 归一白名单（对齐机器 try_end 归一，BattleState.cs:247-266）。
local OUTCOME_WHITELIST = { win = true, lose = true, timeout = true, retreat = true }

-- 单块抽取域＝C# int 入参域 [0, 2147483647)（含下不含上）。2026-11-22 集成联调修正
-- （合同 §0.J①）：原 next_int(0, 2^32) 超出 A/B 缺省源 next_int 入参域（C# int，
-- max ≤ 2147483647，battle_random.lua:151-156 / battle_machine.lua:194-199），对全部
-- 缺省源必 fail(invalid_argument)；修正后唯一性仍完全由注入源驱动（格式不入契约）。
local RUN_ID_BLOCK_MAX_EXCLUSIVE = 2147483647
local RUN_ID_BLOCKS = 4       -- 4×31bit＝124bit 源熵
local RUN_ID_PREFIX = "battle-run-"

------------------------------------------------------------------
-- 内部工具（模块私有，零可变模块状态：仅常量与纯函数）
------------------------------------------------------------------

local function expect_ledger(ledger)
    util.expect(util.is_table(ledger),
        "battle_settlement：ledger 必须是表（M.new_ledger() 或裸 {}，实际 "
        .. tostring(ledger) .. "）。")
    if ledger.entries ~= nil then
        util.expect(util.is_table(ledger.entries),
            "battle_settlement：ledger.entries 必须是表（实际 "
            .. tostring(ledger.entries) .. "）。")
    end
end

-- entries 懒建：begin_run 允许宿主传裸 {} 作账本（M.new_ledger 为显式等价构造器）。
local function ledger_entries(ledger)
    if ledger.entries == nil then
        ledger.entries = {}
    end
    return ledger.entries
end

local function expect_run_id(run_id)
    util.expect(util.is_nonempty_string(run_id),
        "battle_settlement：run_id 必须是非空字符串（宿主提供优先；本地仅经 create_run_id"
        .. " 注入源生成，§0 修订 D）——实际 " .. tostring(run_id) .. "。")
end

local function get_entry(ledger, run_id, op)
    expect_ledger(ledger)
    expect_run_id(run_id)
    local entry = ledger.entries and ledger.entries[run_id] or nil
    if entry == nil then
        util.fail("battle_settlement_missing",
            "battle_settlement." .. op .. "：账本无 run_id=" .. run_id
            .. " 的记录（先 begin_run；BattleService.cs:221/:224-226 同码）。")
    end
    return entry
end

-- rewards 通用映射校验：nil（缺决策）或 { [非空串币名]=非负整数 }；空映射 {}＝显式零奖励。
local function normalize_rewards(rewards, where)
    if rewards == nil then
        return nil
    end
    util.expect(util.is_table(rewards),
        where .. "：rewards 必须是映射表或 nil（实际 " .. tostring(rewards) .. "）。")
    for name, amount in pairs(rewards) do
        util.expect(util.is_nonempty_string(name),
            where .. "：币名必须是非空字符串（实际 " .. tostring(name) .. "；"
            .. "wallet.lua:160-167 币名形状先例）。")
        util.expect(util.is_integer(amount) and amount >= 0,
            where .. "：币 " .. name .. " 数量必须是非负整数（实际 "
            .. tostring(amount) .. "）。")
    end
    return rewards
end

------------------------------------------------------------------
-- 账本构造器（补充面：§3.3 冻结清单未列；fixture D 经此或自建裸 {} 等价）
------------------------------------------------------------------

function M.new_ledger()
    -- 载体 { entries = { [run_id]=entry } }，纯可序列化（§3.5 ledger=账本深拷贝入档）。
    return { entries = {} }
end

------------------------------------------------------------------
-- run_id 本地生成（§3.3 + §0 修订 D：宿主提供优先，本地仅此入口）
------------------------------------------------------------------

function M.create_run_id(random)
    util.expect(type(random) == "table" and type(random.next_int) == "function",
        "battle_settlement.create_run_id：必须注入含 next_int 函数的随机源"
        .. "（duck typing 形状，§3.1；宿主提供 run_id 优先，未提供且未注入 → "
        .. "invalid_argument，§0 修订 D）——实际 " .. tostring(random) .. "。")
    local parts = {}
    for _ = 1, RUN_ID_BLOCKS do
        local v = random.next_int(0, RUN_ID_BLOCK_MAX_EXCLUSIVE)
        util.expect(type(v) == "number" and v >= 0
                and v < RUN_ID_BLOCK_MAX_EXCLUSIVE and math.floor(v) == v,
            "battle_settlement.create_run_id：next_int 必须返回 [0,"
            .. (RUN_ID_BLOCK_MAX_EXCLUSIVE - 1) .. ") 内整数（实际 "
            .. tostring(v) .. "）。")
        parts[#parts + 1] = string.format("%08x", v)
    end
    -- 格式为实现细节（合同明示不入契约）：battle-run-XXXXXXXX-XXXXXXXX-XXXXXXXX-XXXXXXXX。
    -- 唯一性完全由注入源驱动：同源同序列 → 同 run_id（可重放）；源推进 → 新 run_id。
    return RUN_ID_PREFIX .. table.concat(parts, "-")
end

------------------------------------------------------------------
-- 阶段 0：begin_run（幂等键登记）
------------------------------------------------------------------

function M.begin_run(ledger, run_id, battle_id, outcome)
    expect_ledger(ledger)
    expect_run_id(run_id)
    util.expect(util.is_nonempty_string(battle_id),
        "battle_settlement.begin_run：battle_id 必须是非空字符串（实际 "
        .. tostring(battle_id) .. "）。")
    util.expect(type(outcome) == "string",
        "battle_settlement.begin_run：outcome 必须是字符串（实际 "
        .. tostring(outcome) .. "）。")
    local normalized = string.lower(outcome)
    util.expect(OUTCOME_WHITELIST[normalized] == true,
        "battle_settlement.begin_run：outcome 必须是 win/lose/timeout/retreat 之一"
        .. "（实际 " .. tostring(outcome) .. "；归一白名单 BattleState.cs:247-266）。")
    local entries = ledger_entries(ledger)
    local existing = entries[run_id]
    if existing ~= nil then
        -- 幂等键=run_id：同键同 battle_id/outcome → 幂等返回既有 entry（首次结果固定，
        -- BattleService.cs:278-301）；异结果 → conflict 不改写（BattleService.cs:298）。
        if existing.battle_id ~= battle_id or existing.outcome ~= normalized then
            util.fail("battle_settlement_conflict",
                "battle_settlement.begin_run：run_id=" .. run_id .. " 已存在且 "
                .. "battle_id/outcome 与既有记录不一致（同 RunId 异结果冲突）。")
        end
        return existing
    end
    local entry = {
        run_id = run_id,
        battle_id = battle_id,
        outcome = normalized,
        rewards = nil,
        rewards_finalized = false,
        rewards_applied = false,
        history_recorded = false,
        history_entry_number = nil,
        status = "open",
    }
    entries[run_id] = entry
    return entry
end

------------------------------------------------------------------
-- prepare：fix_rewards（奖励快照固化）
------------------------------------------------------------------

function M.fix_rewards(ledger, run_id, settlement, opts)
    local entry = get_entry(ledger, run_id, "fix_rewards")
    util.expect(opts == nil or util.is_table(opts),
        "battle_settlement.fix_rewards：opts 必须是表或 nil（签名预留位，当前无冻结键）。")
    if entry.rewards_finalized then
        -- 已固化：忽略（重试不重掷，抽取一次固定，BattleService.cs:324-343）——
        -- 含 applied/history_recorded/completed 后的恢复重放，快照永不改写。
        return entry
    end
    if entry.outcome == "win" then
        util.expect(util.is_table(settlement),
            "battle_settlement.fix_rewards：win 结算必须提供 settlement 表 "
            .. "{rewards=映射|nil}（实际 " .. tostring(settlement) .. "）。")
        local rewards = normalize_rewards(settlement.rewards,
            "battle_settlement.fix_rewards")
        -- 快照深拷贝：宿主结算表其后变异不污染账本（固化语义）。
        entry.rewards = util.deepcopy(rewards)
    else
        -- 非 win 固化为无奖励 finalized（无奖励面；settlement 参数不读）。
        entry.rewards = nil
    end
    entry.rewards_finalized = true
    entry.status = "finalized"
    return entry
end

------------------------------------------------------------------
-- apply：mark_rewards_applied（真实提交回执置位；调用时机归 fixture §3.4）
------------------------------------------------------------------

function M.mark_rewards_applied(ledger, run_id)
    local entry = get_entry(ledger, run_id, "mark_rewards_applied")
    if entry.rewards_applied then
        -- 幂等重试（含 committed=true,notified=false 通知中断形态的重试：不重发）。
        if not entry.rewards_finalized then
            util.fail("battle_settlement_conflict",
                "battle_settlement.mark_rewards_applied：坏账本状态——applied=true 而 "
                .. "finalized=false（run_id=" .. run_id .. "）。")
        end
        return entry
    end
    if not entry.rewards_finalized then
        util.fail("battle_settlement_conflict",
            "battle_settlement.mark_rewards_applied：乱序——applied 前置 finalized"
            .. "（阶段序 §3.3），run_id=" .. run_id .. "。")
    end
    if entry.outcome ~= "win" then
        util.fail("battle_settlement_conflict",
            "battle_settlement.mark_rewards_applied：非 win（" .. entry.outcome
            .. "）无外部发放面，applied 阶段不适用。")
    end
    entry.rewards_applied = true
    entry.status = "applied"
    return entry
end

------------------------------------------------------------------
-- commit（一）：claim_history（历史认领）
------------------------------------------------------------------

function M.claim_history(ledger, run_id, entry_number)
    local entry = get_entry(ledger, run_id, "claim_history")
    util.expect(util.is_integer(entry_number) and entry_number >= 0,
        "battle_settlement.claim_history：entry_number 必须是非负整数（实际 "
        .. tostring(entry_number) .. "）。")
    if entry.history_recorded then
        -- 已认领：同号幂等返回；异号＝异结果 → conflict 不改写（首次结果固定）。
        if entry.history_entry_number ~= entry_number then
            util.fail("battle_settlement_conflict",
                "battle_settlement.claim_history：run_id=" .. run_id .. " 已认领历史号 "
                .. tostring(entry.history_entry_number) .. "，重试异号 "
                .. tostring(entry_number) .. " 冲突不改写。")
        end
        return entry
    end
    if not entry.rewards_finalized then
        -- 前置（§3.3）：非 win 需 finalized；win 取修订握手与 §3.4 无桥路径的交集
        -- ＝finalized（有桥会话在 claim 前已由 fixture 经 apply 置 rewards_applied=true；
        -- 账本不区分有桥/无桥。win+rewards==nil+未 applied 的拒绝归 mark_completed 门禁，
        -- 保证验收 4 的 battle_rewards_missing 错误码落在 complete 调用）。
        util.fail("battle_settlement_conflict",
            "battle_settlement.claim_history：乱序——history_recorded 前置（win: applied/"
            .. "finalized；非 win: finalized）（阶段序 §3.3），run_id=" .. run_id .. "。")
    end
    entry.history_recorded = true
    entry.history_entry_number = entry_number
    entry.status = "history_recorded"
    return entry
end

------------------------------------------------------------------
-- commit（二）：mark_completed（门禁收口）
------------------------------------------------------------------

function M.mark_completed(ledger, run_id)
    local entry = get_entry(ledger, run_id, "mark_completed")
    if entry.status == "completed" then
        -- 幂等重试（含恢复重放整条驱动序列）。
        if not entry.history_recorded then
            util.fail("battle_settlement_conflict",
                "battle_settlement.mark_completed：坏账本状态——status=completed 而 "
                .. "history_recorded=false（run_id=" .. run_id .. "）。")
        end
        return entry
    end
    if not entry.history_recorded then
        util.fail("battle_settlement_conflict",
            "battle_settlement.mark_completed：乱序——completed 前置 history_recorded"
            .. "（阶段序 §3.3），run_id=" .. run_id .. "。")
    end
    if entry.outcome == "win" and entry.rewards == nil and not entry.rewards_applied then
        -- 门禁（§3.3 修订）：win 且奖励决策缺省（nil）且未确认发放 → 拒绝伪造零奖励
        -- （BattleService.cs:345-355 [battle_settlement_rewards_missing] 语义）；
        -- 空映射 {}＝宿主显式零奖励决策放行；有桥 win 必经 apply 置位才能到此。
        util.fail("battle_rewards_missing",
            "battle_settlement.mark_completed：win 且 rewards==nil 且 "
            .. "rewards_applied=false——缺奖励决策，拒绝伪造零奖励（run_id=" .. run_id .. "）。")
    end
    entry.status = "completed"
    return entry
end

------------------------------------------------------------------
-- recover：resume（只读已固定事实，供宿主续阶段）
------------------------------------------------------------------

function M.resume(ledger, run_id)
    local entry = get_entry(ledger, run_id, "resume")
    -- 只读快照（rewards 深拷贝防调用方变异账本）；不重掷不重发。
    return {
        outcome = entry.outcome,
        rewards = util.deepcopy(entry.rewards),
        status = entry.status,
    }
end

------------------------------------------------------------------
-- 结算计算：注入优先，缺省＝显式零奖励（§0 修订 E）
------------------------------------------------------------------

function M.calculate_settlement(bctx, opts)
    util.expect(util.is_table(bctx),
        "battle_settlement.calculate_settlement：bctx 必须是表（机器上下文，实际 "
        .. tostring(bctx) .. "）。")
    util.expect(opts == nil or util.is_table(opts),
        "battle_settlement.calculate_settlement：opts 必须是表或 nil（实际 "
        .. tostring(opts) .. "）。")
    local calculate = type(opts) == "table" and opts.calculate or nil
    if calculate ~= nil then
        util.expect(type(calculate) == "function",
            "battle_settlement.calculate_settlement：opts.calculate 必须是函数"
            .. "（RPG 曲线全归宿主注入，合同不捏造）。")
        local settlement = calculate(bctx)
        util.expect(util.is_table(settlement),
            "battle_settlement.calculate_settlement：calculate 必须返回 settlement 表 "
            .. "{rewards=映射|nil}（实际 " .. tostring(settlement) .. "）。")
        return { rewards = normalize_rewards(settlement.rewards,
            "battle_settlement.calculate_settlement") }
    end
    -- 缺省（§0 修订 E）：显式零奖励 {rewards={}}——零掷签、零币名、零随机消耗
    -- （bctx.random 不被推进，不扰动可重放序列）。
    return { rewards = {} }
end

return M
