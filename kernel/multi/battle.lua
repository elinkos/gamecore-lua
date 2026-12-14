-- kernel/multi/battle.lua -- 可选 battle 能力生产装配入口（2026-11-22 生产化批）。
-- 合同：.zcode/battle-contract.md §3.4（能力包装/通知边界/资源桥回执握手）/ §3.5（存档节）/
-- §3.7（预算）/ §3.8（恢复边界）。def = { name="battle", version=1, requires={} }——独立可装，
-- 零强制 MUD/story/clock/resources（§0/§6）：机器层（battle_machine）零发布零 I/O；
-- 一切通知（battle_started/battle_ended/battle_settled）在本能力层发出。
--
-- 生产入口定位（非测试宿主直接使用面）：require("kernel.multi.battle") 即取 def
-- （模块表本体即 def，multi.new_game{capabilities={...}} 直装）。本文件不 require
-- 任何测试命名空间（tests.* 零字面零依赖），装配逻辑单源在本文件——原 fixture
-- （tests/fixtures/multi_battle.lua）已于本批降薄为单行委托适配，不复制两套装配。
--
-- require 白名单（kernel/multi/capability.lua §3.4 硬约束：恰 kernel/multi/* 与
-- kernel/util.lua）：kernel.util / kernel.multi.session_state /
-- kernel.multi.battle_machine / kernel.multi.battle_settlement /
-- kernel.multi.resources.txn_gate。禁 legacy 十模块。txn_gate 属 kernel/multi/*
-- 白名单内纯库（§3.4 修订）：仅只读回执面（clear_receipt/receipt），不构成对
-- resources 能力安装的静态依赖——未装 wallet/inventory/transact 的会话，sink 不经
-- transact 时回执恒 nil = 未提交（§3.4 修订兜底语义，恰一次外部发放以 transact 背书
-- sink 为前提，合同如实声明，不虚报非事务 sink 的恰一次保证）。
--
-- content.battle（可选，键冻结）：{ units, completion, seed, max_ticks, calculate=nil,
-- reward_sink=nil }。gold_drop_chance 键已随 §3.3 修订撤销——本能力对未知键
-- fail("invalid_argument")（响亮拒绝，防宿主沿用已撤销专名键）。
--
-- handle api（§3.4）：begin()（new_battle+发布 battle_started）/ advance() / act(kind,args) /
-- view()（只读快照）/ settle()（胜负恰一次结算）/ history_view()。
-- 通知边界（恰一次，经 session_state.publish——game:publish 的同一总线，game.lua:125-127）：
--   battle_started            仅 begin() 成功路径（payload={}，形状未冻结）；
--   battle_ended{outcome}     仅本次调用观察到 try_end 终局跃迁（phase→ended）时发一次；
--   battle_settled{run_id,outcome,settlement} 仅本次调用 mark_completed 成功路径；
--                             发布异常不回滚账本、不重发奖励（§3.3 通知面非资损），
--                             重试 settle 时账本 status 守卫不发（含 restore 续完）。
--
-- settle 握手（§3.3 修订 prepare/apply/commit/recover，§3.4 修订能力层落地）：
--   prepare = fix_rewards：奖励快照固化，零外部副作用，重试不重掷（已 finalized 忽略）；
--   apply   = 外部发放（仅有桥 win 且未 applied）：pcall reward_sink 后**必须查真实提交
--             回执** txn_gate.receipt(session)（禁凭异常类型猜测）：committed=true（含
--             notified=false 通知中断形态）→ 置 rewards_applied=true，重试跳过 sink
--             禁止重发；committed=false/nil → 不置位（外部零副作用），重试可重调 sink，
--             settle 返回 blocked result（游戏内拒绝，不抛错）。
--   commit  = claim_history → mark_completed（账本门禁守护：win 且 rewards==nil 且未
--             applied → battle_rewards_missing；「先置 completed 丢奖励」路径在本能力
--             结构性不存在——有桥 win 未拿到 committed 回执前永不进入 commit 段）。
--   recover = restore 后按账本阶段续（§3.8，幂等键=run_id，入口为下一次 settle）。
--   §3.7「settle 每调用至多一次账本变更」实现口径：各账本阶段（finalized/applied/
--   history_recorded/completed）每调用至多执行一次（阶段守卫幂等），整链 prepare→
--   apply→commit 单次调用内走完（§3.3 握手与 §3.4 settle()「胜负恰一次结算」语义）。
--
-- run_id 双来源（§3.3 修订）：宿主提供优先——本能力冻结 content.battle 无 run_id 键，
-- 本地派生恰经 M.create_run_id(bctx.random)（§3.3 字面主路径；2026-11-22 集成联调回折：
-- create_run_id 抽取域已修正为 C# int 入参域 [0,2147483647)，原 next_int(0,2^32) 域缺陷
-- 已在 battle_settlement.lua 修复，合同 §0.J①，临时 derive_run_id 撤销）；
-- 重试/恢复一律复用账本既有 run_id（§3.8），不重派生。
-- battle_id 恒为 "battle"（单战斗会话常量）；history_entry_number 恒为 1
-- （每战斗账本恰一条历史记录，能力层本地编号）。
--
-- 存档节（§3.5，节名 "battle"，version=1）：save_data -> data = { battle=bctx 深拷贝,
-- ledger=账本深拷贝 }，纯可序列化（无函数无环）——bctx.random 以纯表状态入档（§3.1 修订：
-- 源状态={seed,seq} 即完整序列位置；导出剔除函数键）。run_id 不单列（§3.5 冻结形状），
-- 恢复时由账本 entry 扫描取回（entry 形状 §3.3 冻结，容器形状未冻结→深度有界扫描）。
-- 恢复后随机源重建（仅经冻结 API，见 rebuild_random 注释）：重建失败一律响亮
-- fail("save_invalid") 或退回纯状态表（缺省零随机路径可用），绝不静默错位。
--
-- 结果形状对齐先例（multi_puzzle.lua）：{ success, outcome, message, lines, ... }；
-- 游戏内拒绝 = blocked result（附 code），契约违规 = util.fail（{code,message}，§3.6）。
-- 调用约定归一（先例 transact.lua/puzzle）：首参为 handle 本身（冒号约定）则左移。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local battle_machine = require("kernel.multi.battle_machine")
local battle_settlement = require("kernel.multi.battle_settlement")
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "battle"
local BATTLE_ID = "battle"          -- 单战斗会话常量（begin_run 的 battle_id）
local HISTORY_ENTRY_NUMBER = 1      -- 每战斗账本恰一条历史记录（见文件头）

------------------------------------------------------------------
-- content.battle 键冻结（§3.4；gold_drop_chance 已撤销 → 未知键响亮拒绝）
------------------------------------------------------------------

local CONTENT_KEYS = {
    units = true, completion = true, seed = true, max_ticks = true,
    calculate = true, reward_sink = true,
}

local function check_content_battle(cap_content)
    util.expect(util.is_table(cap_content), "content.battle 应为表或 nil。")
    for key in pairs(cap_content) do
        if not CONTENT_KEYS[key] then
            util.fail("invalid_argument", string.format(
                "content.battle 含未知键「%s」（冻结键=units/completion/seed/max_ticks/"
                    .. "calculate/reward_sink；gold_drop_chance 已撤销，结算器经 calculate 注入）。",
                tostring(key)))
        end
    end
    if cap_content.units ~= nil then
        util.expect(util.is_array(cap_content.units),
            "content.battle.units 应为单位数组（形状由 battle_machine.new_battle 校验）。")
    end
    if cap_content.completion ~= nil then
        util.expect(util.is_table(cap_content.completion),
            "content.battle.completion 应为表（形状由 battle_machine.new_battle 校验）。")
    end
    if cap_content.seed ~= nil then
        util.expect(type(cap_content.seed) == "number" and math.floor(cap_content.seed) == cap_content.seed
                and cap_content.seed >= 1,
            "content.battle.seed 应为正整数（0 表未播种，本键缺省时不注入）。")
    end
    if cap_content.max_ticks ~= nil then
        util.expect(type(cap_content.max_ticks) == "number" and math.floor(cap_content.max_ticks) == cap_content.max_ticks
                and cap_content.max_ticks >= 1,
            "content.battle.max_ticks 应为正整数（缺省 100000，§3.7）。")
    end
    if cap_content.calculate ~= nil then
        util.expect(type(cap_content.calculate) == "function",
            "content.battle.calculate 应为函数 calculate(bctx)->settlement 或 nil（缺省=显式零奖励，§3.3 修订）。")
    end
    if cap_content.reward_sink ~= nil then
        util.expect(type(cap_content.reward_sink) == "function",
            "content.battle.reward_sink 应为函数 settlement->result|nil 或 nil（资源桥可选，§3.4）。")
    end
end

------------------------------------------------------------------
-- 结果构造（对齐 multi_puzzle.lua / mud_engine result 形状）
------------------------------------------------------------------

local function result(success, outcome, message, code)
    local res = {
        success = success,
        outcome = outcome,
        message = message,
        lines = { message },
    }
    if code ~= nil then
        res.code = code
    end
    return res
end

local function blocked(code, message)
    return result(false, "blocked", message, code)
end

------------------------------------------------------------------
-- run_id 本地派生（§3.3 修订 D；2026-11-22 集成联调回折）：恰经
-- battle_settlement.create_run_id(bctx.random) 注入源驱动（同 seed 同序列 → 同
-- run_id，可重放；禁 os.time/os.clock/全局计数器由 create_run_id 冻结面承接）。
-- 历史注记：create_run_id 原以 next_int(0,2^32) 抽取、超出 A/B 缺省源 C# int 入参域，
-- 当时能力层临时以本地两块 [1,2^31) 派生绕行（§0.J① 已记录）；抽取域已在
-- battle_settlement.lua 修正为 [0,2147483647)，临时派生已回折主路径。
------------------------------------------------------------------

------------------------------------------------------------------
-- 账本 entry 定位（§3.3 entry 形状冻结、容器形状未冻结 → 深度有界扫描）
-- entry 判据 = run_id 与 battle_id 均非空字符串（两者皆 §3.3 冻结字段）；单战斗会话
-- 至多一条 entry，发现多个不同 run_id → battle_settlement_conflict（响亮，不静默择一）。
------------------------------------------------------------------

local function looks_like_entry(t)
    return util.is_table(t)
        and util.is_nonempty_string(t.run_id)
        and util.is_nonempty_string(t.battle_id)
end

local function find_ledger_entry(ledger)
    if not util.is_table(ledger) then
        return nil
    end
    local found = {}
    local function visit(t, depth)
        if type(t) ~= "table" or depth > 4 then
            return
        end
        if looks_like_entry(t) then
            found[#found + 1] = t
            return -- entry 内部不再下钻
        end
        for _, v in pairs(t) do
            visit(v, depth + 1)
        end
    end
    visit(ledger, 0)
    if #found == 0 then
        return nil
    end
    local first = found[1]
    for i = 2, #found do
        if found[i].run_id ~= first.run_id then
            util.fail("battle_settlement_conflict", string.format(
                "battle 账本存在多个不同 run_id 的结算记录（%s / %s）：单战斗会话至多一条，"
                    .. "恢复判定拒绝歧义。", first.run_id, found[i].run_id))
        end
    end
    return first
end

------------------------------------------------------------------
-- 随机源纯表状态恢复（§3.1 修订 + §3.5「bctx.random 为纯表状态随节入档」）
------------------------------------------------------------------

-- rebuild_random(pure)：存档纯状态 {seed,seq} -> 可用注入源（就地重绑）。
-- A/B 缺省源设计（2026-11-22 实读 battle_machine.lua:189-254 / battle_random.lua:148-218）：
-- 方法经元表 __index 暴露、pairs 只见 {seed, seq} 两键 → util.deepcopy 天然产纯状态
-- （无函数无环，§3.5 自动满足，无需剥离函数键）；恢复＝把纯状态表本体经恢复形态构造器
-- 就地 setmetatable（battle_machine.default_random(state) 恢复形态，镜像
-- battle_random.make(state)）——序列位置（seq）原样续接，restore 后 next 序列与不中断
-- 运行逐值一致（验收 2）。状态表键形不符 → fail("save_invalid") 响亮拒绝（绝不静默错位；
-- 缺省伤害策略零随机直伤与缺省结算零随机路径不依赖重建成功）。
local function rebuild_random(pure)
    if pure == nil then
        return nil
    end
    if type(pure) ~= "table" then
        util.fail("save_invalid",
            "battle 存档 data.battle.random 应为纯表状态，实际 " .. type(pure) .. "。")
    end
    local ok, src = pcall(battle_machine.default_random, pure)
    if ok then
        return src
    end
    util.fail("save_invalid",
        "battle 存档随机源状态无法恢复（须恰 {seed, seq} 两键，§3.1 修订）："
            .. tostring(src))
end

------------------------------------------------------------------
-- 纯可序列化校验（§3.5「无函数无环」；validate 于 restore 深拷贝前执行，
-- 环检测必须在此处——save_sections.restore 的 deepcopy 对环不设防）
------------------------------------------------------------------

local MAX_PURE_DEPTH = 64

-- 返回 nil（合法）或错误消息字符串（含路径与实际类型）。
local function check_pure(value, path, depth, seen)
    if depth > MAX_PURE_DEPTH then
        return path .. " 嵌套超过 " .. MAX_PURE_DEPTH .. " 层（疑似环）。"
    end
    local t = type(value)
    if t == "function" then
        return path .. " 含函数值（存档必须为纯可序列化数据）。"
    end
    if t ~= "table" then
        return nil
    end
    if seen[value] then
        return path .. " 存在循环引用（存档必须无环）。"
    end
    seen[value] = true
    for k, v in pairs(value) do
        if type(k) == "function" then
            return path .. " 含函数键（存档必须为纯可序列化数据）。"
        end
        local msg = check_pure(v, path .. "." .. tostring(k), depth + 1, seen)
        if msg ~= nil then
            return msg
        end
    end
    seen[value] = nil
    return nil
end

------------------------------------------------------------------
-- 能力 def（§3.1/§3.4：name/version/requires/setup；requires={} 独立可装）
-- 模块表本体即 def：宿主 require("kernel.multi.battle") 直取直装。
------------------------------------------------------------------

local def = {
    name = CAP_NAME,
    version = 1,
    requires = {},
    setup = function(ctx)
        util.expect(util.is_table(ctx), "setup 需要 ctx 表。")
        util.expect(util.is_table(ctx.state), "ctx.state 应为会话状态表。")

        local calls = { "setup" } -- 生命周期调用序记录起点（先例 multi_puzzle.lua）
        local session = ctx.state
        local content = ctx.content
        local cap_content = nil
        if content ~= nil then
            util.expect(util.is_table(content), "ctx.content 应为表或 nil。")
            cap_content = content.battle
        end
        if cap_content ~= nil then
            check_content_battle(cap_content)
        end

        -- 端口（宿主注入面，§3.4）：calculate=结算器（缺省 nil=显式零奖励）；
        -- reward_sink=资源桥（缺省 nil=无桥会话，奖励仅入账本）。
        local calculate_port = cap_content ~= nil and cap_content.calculate or nil
        local reward_sink_port = cap_content ~= nil and cap_content.reward_sink or nil

        -- 能力私有节（§3.3 section_data 懒建）：live 数据存放处；save_data 导出的是
        -- §3.5 冻结形状 {battle, ledger}，本节不直接入档（先例 multi_puzzle.lua）。
        local section = session_state.section_data(session, CAP_NAME)
        for key in pairs(section) do
            section[key] = nil
        end
        -- section = { battle=bctx|nil, ledger=账本|nil, run_id=string|nil }

        local handle = { calls = calls }

        local function current_section()
            return session_state.section_data(session, CAP_NAME)
        end

        -- 调用约定归一（先例 transact.lua/puzzle）：首参为 handle 本身则左移。
        local function arg1(first, second)
            if first == handle then
                return second
            end
            return first
        end

        local function arg2(first, second, third)
            if first == handle then
                return second, third
            end
            return first, second
        end

        -- 账本容器初始化（§3.3 未冻结容器构造 API）：特性探测任务 C 的显式构造器，
        -- 缺席时退回空表（begin_run 负责填充）。
        local function new_ledger()
            if type(battle_settlement.new_ledger) == "function" then
                return battle_settlement.new_ledger()
            end
            return {}
        end

        -- 终局跃迁观察：battle_ended 仅在本次调用把战斗推进到 ended 时发布一次
        -- （机器层零发布，§3.2/§3.4）。restore 后已终局的战斗不再重复发布。
        local function publish_ended_if_transitioned(bctx, was_ended)
            if not was_ended and bctx ~= nil and bctx.phase == "ended" then
                session_state.publish(session, "battle_ended", { outcome = bctx.outcome })
            end
        end

        ------------------------------------------------------------------
        -- 业务 API（§3.4）
        ------------------------------------------------------------------

        -- begin()：new_battle + 发布 battle_started。已开始/无 units → blocked result。
        function handle.begin(first)
            arg1(first)
            local sec = current_section()
            if sec.battle ~= nil then
                return blocked("already_begun", "战斗已开始，begin 不可重复调用。")
            end
            if cap_content == nil or cap_content.units == nil then
                return blocked("battle_content_missing",
                    "战斗未装配 units（content.battle.units 缺失），无法开始战斗。")
            end
            -- damage 端口不注入（content.battle 冻结键无 damage）：缺省=显式声明的
            -- 本机策略「零随机零修正直伤 attacker.power」（§3.2 修订，非 C# 曲线复刻）。
            -- random 端口同理不注入：缺省须 seed（§3.2）。
            local bctx = battle_machine.new_battle{
                units = util.deepcopy(cap_content.units),
                completion = cap_content.completion ~= nil
                    and util.deepcopy(cap_content.completion) or nil,
                seed = cap_content.seed,
                max_ticks = cap_content.max_ticks,
            }
            sec.battle = bctx
            sec.ledger = new_ledger()
            sec.run_id = nil
            -- battle_started 通知（恰一次=begin 成功路径唯一入口；发布异常原样冒泡，
            -- 战斗状态已建立，不回滚——通知面非资损，与 battle_settled 同径）。
            session_state.publish(session, "battle_started", {})
            return result(true, "battle_started", "战斗开始。", nil)
        end

        -- advance()：推进时间轴至下一行动者；预算耗尽 → 机器 fail（§3.6，原样冒泡）。
        function handle.advance(first)
            arg1(first)
            local sec = current_section()
            local bctx = sec.battle
            if bctx == nil then
                return blocked("battle_not_begun", "战斗尚未开始，不能推进时间轴。")
            end
            local was_ended = bctx.phase == "ended"
            local acting_unit_id = battle_machine.advance(bctx)
            publish_ended_if_transitioned(bctx, was_ended)
            local res = result(true, "advanced",
                "时间轴推进，行动者：" .. tostring(acting_unit_id) .. "。", nil)
            res.acting_unit_id = acting_unit_id -- 附加观测字段（形状未冻结，便于宿主/测试断言）
            return res
        end

        -- act(kind, args)：机器行动 API 的能力层直通（校验/拒绝全归机器，§3.2）。
        -- kind ∈ attack/guard/wait/end_action/surrender/retreat（C# 命令子集，§3.2）。
        function handle.act(first, kind, second_args)
            local a_kind, a_args
            if first == handle then
                a_kind, a_args = kind, second_args
            else
                a_kind, a_args = first, kind
            end
            if not util.is_nonempty_string(a_kind) then
                util.fail("invalid_argument", "act 需要 kind（非空字符串）。")
            end
            if a_args ~= nil and not util.is_table(a_args) then
                util.fail("invalid_argument", "act 的 args 应为表或 nil。")
            end
            local sec = current_section()
            local bctx = sec.battle
            if bctx == nil then
                return blocked("battle_not_begun", "战斗尚未开始，不能行动。")
            end
            local args = a_args or {}
            local unit_id = args.unit_id
            local target_id = args.target_id
            local was_ended = bctx.phase == "ended"
            local res
            if a_kind == "attack" then
                res = battle_machine.act_attack(bctx, unit_id, target_id)
            elseif a_kind == "guard" then
                res = battle_machine.act_guard(bctx, unit_id)
            elseif a_kind == "wait" then
                res = battle_machine.act_wait(bctx, unit_id)
            elseif a_kind == "end_action" then
                res = battle_machine.act_end(bctx, unit_id)
            elseif a_kind == "surrender" then
                res = battle_machine.act_surrender(bctx, unit_id)
            elseif a_kind == "retreat" then
                res = battle_machine.act_retreat(bctx, unit_id)
            else
                util.fail("invalid_argument", "未知行动 kind：" .. tostring(a_kind)
                    .. "（attack/guard/wait/end_action/surrender/retreat）。")
            end
            publish_ended_if_transitioned(bctx, was_ended)
            return res
        end

        -- view()：bctx 只读快照。util.deepcopy 对缺省源天然产纯状态（方法在元表，
        -- pairs 只见 {seed,seq}，battle_machine.lua:59/189-213），无需剥离函数键。
        function handle.view(first)
            arg1(first)
            local bctx = current_section().battle
            if bctx == nil then
                return nil
            end
            return util.deepcopy(bctx)
        end

        ------------------------------------------------------------------
        -- settle()：胜负恰一次结算（§3.3 握手 / §3.4 / §3.8；见文件头口径）
        ------------------------------------------------------------------

        function handle.settle(first)
            arg1(first)
            local sec = current_section()
            local bctx = sec.battle
            if bctx == nil then
                return blocked("battle_not_begun", "战斗尚未开始，无结算。")
            end
            if bctx.phase ~= "ended" or bctx.outcome == nil then
                return blocked("battle_not_ended", "战斗尚未终局，不能结算。")
            end
            local ledger = sec.ledger
            if ledger == nil then
                ledger = new_ledger()
                sec.ledger = ledger
            end

            -- run_id 恢复（§3.8 幂等键）：优先私有节缓存，其次账本 entry 扫描；
            -- 均无 → 恰经 battle_settlement.create_run_id(bctx.random) 注入源本地生成
            -- （§3.3 修订 D；宿主提供优先——本能力冻结 content.battle 无 run_id 键）。
            local entry = find_ledger_entry(ledger)
            local run_id = sec.run_id
            if run_id == nil and entry ~= nil then
                run_id = entry.run_id
            end
            if run_id == nil then
                if not (util.is_table(bctx.random) and type(bctx.random.next_int) == "function") then
                    util.fail("invalid_argument",
                        "settle 需要 next_int 可调用的随机源以派生 run_id（存档恢复的源"
                            .. "未重建为可调用形态）。")
                end
                run_id = battle_settlement.create_run_id(bctx.random)
            end
            entry = battle_settlement.begin_run(ledger, run_id, BATTLE_ID, bctx.outcome)
            -- 幂等：同 run_id 同 battle_id/outcome → 返回既有 entry；异 outcome →
            -- battle_settlement_conflict 原样冒泡（§3.3，首次结果固定）。
            sec.run_id = run_id

            -- prepare（=fix_rewards）：奖励快照固化，重试不重掷（已 finalized 忽略）。
            -- 计算只在首次固化时进行（injected calculate 可能消耗随机——重试不得重掷）；
            -- calculate 端口缺省 nil → calculate_settlement 缺省＝显式零奖励 {rewards={}}
            -- （§3.3 修订，零掷签零随机消耗）。
            if entry.rewards_finalized ~= true then
                if bctx.outcome == "win" then
                    local settlement = battle_settlement.calculate_settlement(
                        bctx, { calculate = calculate_port })
                    battle_settlement.fix_rewards(ledger, run_id, settlement)
                else
                    -- 非 win 固化为无奖励 finalized（settlement 不需要，§3.3）。
                    battle_settlement.fix_rewards(ledger, run_id, nil)
                end
                entry = find_ledger_entry(ledger) or entry
            end

            -- apply（=外部发放；仅有桥 win 且未 applied）：pcall sink 后必须查真实提交
            -- 回执（禁凭异常类型猜测，§3.4 修订）。sink 收到的是已固化快照（重试不重掷）。
            if bctx.outcome == "win" and type(reward_sink_port) == "function"
                and entry.rewards_applied ~= true then
                txn_gate.clear_receipt(session) -- 回执窗口起点（story_resources.lua:230 先例；
                                                -- transact:run begin 亦清一次双保险）
                pcall(reward_sink_port, { rewards = entry.rewards })
                local receipt = txn_gate.receipt(session)
                if receipt ~= nil and receipt.committed == true then
                    -- committed=true（含 notified=false 通知中断形态）：外部奖励已提交——
                    -- 经账本 apply 阶段 API 置位（battle_settlement.mark_rewards_applied，
                    -- 阶段守卫幂等）；重试按本位跳过 sink，禁止重发。
                    entry = battle_settlement.mark_rewards_applied(ledger, run_id)
                else
                    -- committed=false / 回执 nil：不置位（外部零副作用），重试可重调 sink。
                    return blocked("rewards_not_committed",
                        "奖励发放未获提交回执（committed=false/nil）：账本保持 finalized 未"
                            .. " applied，外部零副作用，可重试结算。")
                end
                entry = find_ledger_entry(ledger) or entry
            end

            -- commit（=claim_history → mark_completed，§3.3 握手）。阶段守卫幂等：
            -- 已 history_recorded / 已 completed 不重调（§3.7 至多一次口径）。
            if entry.history_recorded ~= true then
                battle_settlement.claim_history(ledger, run_id, HISTORY_ENTRY_NUMBER)
                entry = find_ledger_entry(ledger) or entry
            end
            local newly_completed = false
            if entry.status ~= "completed" then
                battle_settlement.mark_completed(ledger, run_id)
                newly_completed = true
                entry = find_ledger_entry(ledger) or entry
            end

            -- battle_settled 通知恰一次：仅本次调用真正走到 completed 成功路径才发布；
            -- 发布异常原样冒泡（账本已 completed、奖励已按回执守护，重试不发——§3.3）。
            if newly_completed then
                session_state.publish(session, "battle_settled", {
                    run_id = run_id,
                    outcome = bctx.outcome,
                    settlement = { rewards = entry.rewards },
                })
            end

            local res = result(true, "settled", "战斗结算完成（run_id：" .. run_id .. "）。", nil)
            res.run_id = run_id
            res.outcome_field = bctx.outcome
            res.rewards = util.deepcopy(entry.rewards)
            res.status = entry.status
            return res
        end

        -- history_view()：账本结算记录只读视图（未开始结算 → {run_id=nil, entry=nil}）。
        function handle.history_view(first)
            arg1(first)
            local sec = current_section()
            local entry = find_ledger_entry(sec.ledger)
            if entry == nil then
                return { run_id = sec.run_id, entry = nil }
            end
            return { run_id = entry.run_id, entry = util.deepcopy(entry) }
        end

        ------------------------------------------------------------------
        -- 可选回调（§3.5：save_data/load_data/validate/teardown；§3.1）
        ------------------------------------------------------------------

        -- save_data：§3.5 冻结形状 { battle=bctx 深拷贝, ledger=账本深拷贝 }；
        -- bctx.random 以纯表状态入档（§3.1/§3.5 修订，函数键剔除）。
        -- 未开始战斗 → battle={}（占位，validate/load_data 同形约定）。
        function handle.save_data(first, second)
            calls[#calls + 1] = "save_data"
            local st = arg1(first, second) or session
            local sec = session_state.section_data(st, CAP_NAME)
            local data = {}
            if util.is_table(sec.battle) then
                -- deepcopy 对缺省源天然产纯状态（方法经元表 __index，pairs 只见
                -- {seed,seq}；battle_machine.lua:59/189-213）→ §3.5「无函数」自动满足。
                data.battle = util.deepcopy(sec.battle)
            else
                data.battle = {}
            end
            data.ledger = util.is_table(sec.ledger) and util.deepcopy(sec.ledger) or {}
            return data
        end

        -- load_data：清-重填私有节（恢复语义=以档为准）。battle 纯表 + 随机源重建；
        -- run_id 不入档（§3.5 冻结形状），由 settle 时账本扫描取回（§3.8 幂等键）。
        function handle.load_data(first, second, third)
            calls[#calls + 1] = "load_data"
            local st, data = arg2(first, second, third)
            st = st or session
            util.expect(util.is_table(data), "load_data 需要 data 表。")
            local section = session_state.section_data(st, CAP_NAME)
            for key in pairs(section) do
                section[key] = nil
            end
            local bctx_data = data.battle
            if util.is_table(bctx_data) and bctx_data.phase ~= nil then
                local bctx = util.deepcopy(bctx_data)
                bctx.random = rebuild_random(bctx.random)
                section.battle = bctx
            end
            section.ledger = util.is_table(data.ledger) and util.deepcopy(data.ledger) or {}
            section.run_id = nil
        end

        -- validate：形状不符返回错误消息字符串，合法返回 nil（§3.5）。只做结构校验；
        -- restore 无 content 不做交叉校验（先例 multi_puzzle.lua）。
        -- 校验顺序：顶层冻结形状 → 纯可序列化（无函数无环，深拷贝前执行）→ bctx 关键
        -- 字段 → random 纯表状态 → ledger entry 形状。
        function handle.validate(first, second, third)
            calls[#calls + 1] = "validate"
            local data = arg2(first, second, third)
            if not util.is_table(data) then
                return "battle 存档 data 应为表，实际 " .. type(data) .. "。"
            end
            for k in pairs(data) do
                if k ~= "battle" and k ~= "ledger" then
                    return "battle 存档 data 含未知键「" .. tostring(k)
                        .. "」（冻结形状={battle, ledger}）。"
                end
            end
            if not util.is_table(data.battle) then
                return "battle 存档 data.battle 应为表，实际 " .. type(data.battle) .. "。"
            end
            if not util.is_table(data.ledger) then
                return "battle 存档 data.ledger 应为表，实际 " .. type(data.ledger) .. "。"
            end
            local pure_msg = check_pure(data, "data", 0, {})
            if pure_msg ~= nil then
                return pure_msg
            end
            local b = data.battle
            if b.phase ~= nil then -- 已开始战斗的 bctx 关键字段
                if b.phase ~= "waiting" and b.phase ~= "action" and b.phase ~= "ended" then
                    return string.format(
                        "battle 存档 data.battle.phase 应为 waiting/action/ended，实际 %s。",
                        tostring(b.phase))
                end
                if not util.is_array(b.units) or #b.units < 1 then
                    return "battle 存档 data.battle.units 应为非空数组。"
                end
                if b.outcome ~= nil and b.outcome ~= "win" and b.outcome ~= "lose"
                    and b.outcome ~= "timeout" and b.outcome ~= "retreat" then
                    return string.format(
                        "battle 存档 data.battle.outcome 应为 win/lose/timeout/retreat 或 nil，"
                            .. "实际 %s。", tostring(b.outcome))
                end
                if not util.is_array(b.trace) then
                    return "battle 存档 data.battle.trace 应为数组（trace 全量入档，可重放前提）。"
                end
                if not util.is_array(b.events) then
                    return "battle 存档 data.battle.events 应为数组。"
                end
                if b.random ~= nil then
                    if type(b.random) ~= "table" then
                        return string.format(
                            "battle 存档 data.battle.random 应为纯表状态，实际 %s。",
                            type(b.random))
                    end
                    for k, v in pairs(b.random) do
                        if type(v) == "function" then
                            return "battle 存档 data.battle.random 应为纯表状态（无函数键 "
                                .. tostring(k) .. "）。"
                        end
                    end
                end
            end
            local entry = find_ledger_entry(data.ledger)
            if entry ~= nil then
                local status = entry.status
                if not util.is_nonempty_string(status) then
                    return "battle 存档账本 entry.status 应为非空字符串。"
                end
                if type(entry.rewards_finalized) ~= "boolean"
                    or type(entry.rewards_applied) ~= "boolean"
                    or type(entry.history_recorded) ~= "boolean" then
                    return "battle 存档账本 entry 阶段位（rewards_finalized/rewards_applied/"
                        .. "history_recorded）应为布尔值。"
                end
                if entry.rewards ~= nil then
                    if not util.is_table(entry.rewards) then
                        return "battle 存档账本 entry.rewards 应为映射表或 nil。"
                    end
                    for currency, amount in pairs(entry.rewards) do
                        if not util.is_nonempty_string(currency) then
                            return "battle 存档账本 entry.rewards 的键（币名）应为非空字符串。"
                        end
                        if not util.is_integer(amount) or amount < 0 then
                            return string.format(
                                "battle 存档账本 entry.rewards[\"%s\"] 应为非负整数，实际 %s。",
                                currency, tostring(amount))
                        end
                    end
                end
            end
            return nil
        end

        -- 关停（§3.4 shutdown 逆序 teardown）：纯 Lua 表无外部资源，只记调用序。
        function handle.teardown()
            calls[#calls + 1] = "teardown"
        end

        return handle
    end,
}

return def
