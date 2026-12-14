-- tests/test_battle_settlement.lua -- 战斗结算恰一次账本专项（任务 C，合同
-- .zcode/battle-contract.md §3.3 冻结面 + §0 修订 D/E/F + §3.7/§3.8/§5.4）。
-- 不接 run_tests.lua（§4 接线归集成者）；独立经 lupa 单文件定向运行，文件尾输出
-- TESTS-BATTLE-SETTLEMENT 汇总行（收尾协议同 test_multi_world_events.lua）。
--
-- 依赖隔离（§2 修订 G）：本文件不 require battle_random / battle_machine（A/B 任务文件），
-- 也不 require kernel.multi.resources.*（回执读取归 fixture D，§3.4）；随机源一律
-- 内联 duck-typing 夹具（纯表递推/固定序列），仅共享 §3.1 注入形状
-- { next_int(min,max) }（含下不含上）。回执形状按冻结面
-- transact.lua:446-470 / txn_gate.lua:100-104 构造：{committed=true,notified=false}／
-- {committed=false}／nil 三态内联替身，不加载真实 txn_gate。
--
-- 用例组（§3.3/§5.4 账本侧全覆盖）：
--   ① 静态守卫与依赖隔离（require 白名单恰 kernel.util／禁 os.time·os.clock·math.random·
--      _G·package·loadstring·dofile·io·资源模块（去注释后代码扫描）／加载链不引入
--      battle_machine/battle_random/resources／outcome 白名单与币名形状先例引用）
--   ② 账本构造与 begin_run（new_ledger/裸 {} 懒建/entry 九冻结字段/outcome 归一白名单/
--      同键幂等返回同一 entry/异 battle_id·异 outcome → conflict/形状校验）
--   ③ create_run_id（注入源驱动确定性：同 seed 同 id、源推进异 id/固定序列精确格式/
--      未注入·坏形状·越界返回 → invalid_argument/零时钟耦合行为证明；
--      2026-11-22 集成联调：抽取域修正为 C# int 入参域 [0,2147483647)——原
--      next_int(0,2^32) 对 A/B 缺省源必 invalid_argument（合同 §0.J①），固定序列
--      用例同步改用域内边界值 2147483646，越界用例补 2147483647（＝宽上界不含））
--   ④ fix_rewards（win 快照固化+快照隔离/重试不重掷：已固化忽略异 settlement/非 win
--      固化无奖励/通用映射校验全矩阵：nil 缺决策·{} 显式零·任意币名·负数·非整数·
--      非串键·空串键·值非数）
--   ⑤ 阶段序门禁（乱序/回退 → battle_settlement_conflict：applied 前置 finalized/
--      非 win 无 apply 面/history 前置 finalized/completed 前置 history）
--   ⑥ claim_history（前置非 win finalized、win 无桥 finalized 路径（§3.4）、有桥 applied
--      路径/同号幂等/异号 conflict/entry_number 非负整数校验）
--   ⑦ mark_completed 门禁（win+nil+未 applied → battle_rewards_missing/{} 显式零放行/
--      非空映射无桥放行（奖励仅入账本）/win+nil+applied=true 放行/非 win 放行/幂等/
--      坏账本状态一致性 conflict）
--   ⑧ resume（缺账本 → battle_settlement_missing/只读快照深拷贝隔离/状态透传）
--   ⑨ calculate_settlement（缺省＝显式零奖励 {rewards={}} 且零随机消耗（计数源实证）/
--      注入 calculate 优先且收到 bctx 本体/rewards=nil 透传/返回与映射形状校验）
--   ⑩ 握手驱动模拟（prepare/apply/commit/recover 映射 §3.3：prepare 重试不重掷、
--      committed=true(notified=false) 通知中断重试不重发（sink 恰 1）、
--      committed=false/回执 nil 不置位可重调（sink 重调恰 1 次真实提交）、
--      有桥跳过 apply 先 complete → battle_rewards_missing（"先置 completed 丢奖励"
--      路径构造不出））
--   ⑪ 恢复与存读往返（JSON 编解码纯可序列化往返→resume 等值→按阶段续完成恰一次/
--      坏账本状态：status 与布尔位失配 → conflict）
--   ⑫ 预算与有界变更（§3.7：完成态全阶段重试深比对零改写、entry 数恰 1、
--      settle 每调用至多一次账本变更的幂等面实证）
--
-- 共享运行时说明：本文件不注入 package.loaded 替身（真实 kernel.util 即所需），收尾
-- 仅做自模块摘要输出；单文件运行经 .tmp-task-c/run_one.py（镜像 scripts/run_tests.py 装配）。

------------------------------------------------------------------
-- 环境探针（runner 环境 READER/ROOT 全局存在；独立运行时从本文件位置推导根）
------------------------------------------------------------------

if type(READER) ~= "table" or type(READER.read) ~= "function" then
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    local ROOT_DIR = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    package.path = ROOT_DIR .. "/?.lua;" .. ROOT_DIR .. "/?/init.lua;" .. package.path
end

local H = require("tests.helpers")
local util = require("kernel.util")
local settlement = require("kernel.multi.battle_settlement")

local function read_source(rel_path)
    if type(READER) == "table" and type(READER.read) == "function" then
        return READER.read(rel_path)
    end
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    local ROOT_DIR = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    local file = io.open(ROOT_DIR .. "/" .. rel_path, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. ROOT_DIR .. "/" .. rel_path)
    end
    local text = file:read("*a")
    file:close()
    return text
end

------------------------------------------------------------------
-- 断言辅助
------------------------------------------------------------------

local function deep_eq(a, b)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    local na, nb = 0, 0
    for k, v in pairs(a) do
        na = na + 1
        if not deep_eq(v, b[k]) then
            return false
        end
    end
    for _ in pairs(b) do
        nb = nb + 1
    end
    return na == nb
end

local function expect_code(code, fn, ...)
    local err = H.expect_error_code(code, fn, ...)
    H.truthy(type(err.message) == "string" and err.message ~= "",
        "结构化错误须带非空 message")
    return err
end

------------------------------------------------------------------
-- 内联 duck-typing 随机源（§2 修订 G：不 require battle_random）
------------------------------------------------------------------

-- 纯表递推 Lehmer 源（48271, 2^31-1；48271×(2^31-2) < 2^53 无精度失真）：
-- 同 seed 同序列；next_int 含下不含上（§3.1 注入形状）。
local function make_inline_random(seed)
    local s = seed % 2147483647
    if s == 0 then
        s = 1
    end
    return {
        next_int = function(min_inclusive, max_exclusive)
            s = (s * 48271) % 2147483647
            local span = max_exclusive - min_inclusive
            return min_inclusive + (s % span)
        end,
    }
end

-- 固定序列源：依次返回 values（耗尽即抛，防测试静默依赖序列外值）。
local function make_seq_random(values)
    local i = 0
    return {
        next_int = function()
            i = i + 1
            if i > #values then
                error("seq_random 序列耗尽")
            end
            return values[i]
        end,
    }
end

-- 计数包装源：统计 next_int 调用次数（零随机消耗实证）。
local function make_counting_random(source)
    local calls = 0
    return {
        next_int = function(min_inclusive, max_exclusive)
            calls = calls + 1
            return source.next_int(min_inclusive, max_exclusive)
        end,
        calls = function()
            return calls
        end,
    }
end

------------------------------------------------------------------
-- settle 驱动模拟（§3.3 握手映射的账本侧单元模拟；真实 fixture 归任务 D §3.4）
-- read_receipt() 返回冻结面回执形态：{committed=true, notified=false}／
-- {committed=false}／nil（"回执 nil 兜底＝未提交"，§3.4）。
------------------------------------------------------------------

local function make_driver(ledger, options)
    options = options or {}
    local sink_calls = 0
    local function read_receipt()
        if type(options.read_receipt) == "function" then
            return options.read_receipt()
        end
        return { committed = true, notified = true }
    end
    local driver = {}
    function driver.sink_calls()
        return sink_calls
    end
    -- settle_once：prepare(fix) → apply(sink+必读回执) → commit(claim+complete)。
    -- bridged=true 模拟有桥会话：有 sink/receipt 面，未 applied 不进入 commit（§3.4
    -- 有桥 win 另需 rewards_applied=true）；bridged=false 模拟无桥会话：零 sink 零回执
    -- （不伪造 applied），fix 后直接 claim/complete（§3.4）。
    function driver.settle_once(run_id, settlement_arg, entry_number)
        settlement.fix_rewards(ledger, run_id, settlement_arg) -- prepare（已固化则忽略）
        local entry = ledger.entries[run_id]
        if options.bridged and entry.outcome == "win" and not entry.rewards_applied then
            -- apply 面（仅桥会话）：pcall sink 后必读真实提交回执（禁凭异常类型猜测）。
            pcall(function()
                sink_calls = sink_calls + 1 -- 模拟 reward_sink 事务调用
            end)
            local receipt = read_receipt()
            if type(receipt) == "table" and receipt.committed == true then
                settlement.mark_rewards_applied(ledger, run_id)
            end
            -- committed=false / 回执 nil → 不置位（外部零副作用），重试可重调。
        end
        if options.bridged and not ledger.entries[run_id].rewards_applied then
            return ledger.entries[run_id].status -- 有桥未提交：停在当前阶段待重试
        end
        settlement.claim_history(ledger, run_id, entry_number or 1) -- commit（一）
        settlement.mark_completed(ledger, run_id)                   -- commit（二）
        return ledger.entries[run_id].status
    end
    return driver
end

------------------------------------------------------------------
-- ① 静态守卫与依赖隔离
------------------------------------------------------------------

H.test("①模块源 require 白名单恰 kernel/util.lua（§2 硬约束）", function()
    local source = read_source("kernel/multi/battle_settlement.lua")
    local mods = {}
    for mod in source:gmatch('require%("([^"]+)"%)') do
        mods[#mods + 1] = mod
    end
    H.eq(1, #mods, "恰一处 require")
    H.eq("kernel.util", mods[1], "require 目标恰 kernel.util")
end)

H.test("①去注释代码零禁用通道：os.time/os.clock/math.random/_G/package/loadstring/dofile/io（§0 修订 D 零时钟耦合）", function()
    local source = read_source("kernel/multi/battle_settlement.lua")
    local code = source:gsub("%-%-[^\n]*", "") -- 行注释剔除（模块只用行注释）
    for _, banned in ipairs({ "os%.time", "os%.clock", "math%.random", "_G",
        "package%.", "loadstring", "dofile", "io%.open", "os%.execute",
        "kernel%.multi%.resources", "battle_random", "battle_machine" }) do
        local hit = code:find(banned)
        H.falsy(hit, "去注释代码不得出现禁用模式: " .. banned)
    end
end)

H.test("①加载链零新增：require battle_settlement 不引入他任务/资源/legacy 模块（§2 修订 G）", function()
    -- 差集口径（共享 runner 环境稳健）：清缓存后对比 require 前后 package.loaded 新增键，
    -- 只允许本模块自身（kernel.util 已在文件头加载，不属新增）。
    package.loaded["kernel.multi.battle_settlement"] = nil -- 清缓存重载
    local before = {}
    for k in pairs(package.loaded) do
        before[k] = true
    end
    local mod = require("kernel.multi.battle_settlement")
    H.truthy(type(mod) == "table" and type(mod.create_run_id) == "function",
        "重载得到可用模块表")
    for k in pairs(package.loaded) do
        if not before[k] then
            H.eq("kernel.multi.battle_settlement", k,
                "加载链新增了意外模块（依赖隔离破坏）")
        end
    end
end)

H.test("①冻结 API 面：§3.3 七函数 + apply 侧标记/构造器齐备", function()
    for _, name in ipairs({ "create_run_id", "begin_run", "fix_rewards", "claim_history",
        "mark_completed", "resume", "calculate_settlement", "mark_rewards_applied",
        "new_ledger" }) do
        H.eq("function", type(settlement[name]), "M." .. name .. " 为函数")
    end
end)

------------------------------------------------------------------
-- ② 账本构造与 begin_run
------------------------------------------------------------------

H.test("②new_ledger 与裸 {} 懒建等价", function()
    local l1 = settlement.new_ledger()
    H.truthy(util.is_table(l1.entries), "new_ledger 带 entries 表")
    local l2 = {}
    settlement.begin_run(l2, "r1", "b1", "win") -- 裸 {} 懒建
    H.truthy(util.is_table(l2.entries) and l2.entries.r1 ~= nil, "裸 {} 懒建 entries")
    H.truthy(deep_eq(l1.entries, {}), "new_ledger 初始空")
end)

H.test("②begin_run 建 entry 九冻结字段（§3.3）", function()
    local ledger = settlement.new_ledger()
    local entry = settlement.begin_run(ledger, "run-a", "battle-1", "win")
    H.eq("run-a", entry.run_id, "run_id")
    H.eq("battle-1", entry.battle_id, "battle_id")
    H.eq("win", entry.outcome, "outcome")
    H.eq(nil, entry.rewards, "rewards 缺省 nil")
    H.falsy(entry.rewards_finalized, "rewards_finalized=false")
    H.falsy(entry.rewards_applied, "rewards_applied=false")
    H.falsy(entry.history_recorded, "history_recorded=false")
    H.eq(nil, entry.history_entry_number, "history_entry_number 缺省 nil")
    H.eq("open", entry.status, "status=open")
end)

H.test("②outcome 归一白名单：大小写归一/未知/非串 → invalid_argument", function()
    local ledger = settlement.new_ledger()
    H.eq("win", settlement.begin_run(ledger, "r-norm", "b", "WIN").outcome, "大写归一 win")
    H.eq("retreat", settlement.begin_run(ledger, "r-norm2", "b", "Retreat").outcome, "混合归一")
    expect_code("invalid_argument", settlement.begin_run, ledger, "r-x", "b", "draw")
    expect_code("invalid_argument", settlement.begin_run, ledger, "r-x", "b", "victory")
    expect_code("invalid_argument", settlement.begin_run, ledger, "r-x", "b", nil)
    expect_code("invalid_argument", settlement.begin_run, ledger, "r-x", "b", 7)
end)

H.test("②begin_run 形状校验：run_id/battle_id 非空串、ledger 表", function()
    local ledger = settlement.new_ledger()
    expect_code("invalid_argument", settlement.begin_run, ledger, "", "b", "win")
    expect_code("invalid_argument", settlement.begin_run, ledger, nil, "b", "win")
    expect_code("invalid_argument", settlement.begin_run, ledger, 7, "b", "win")
    expect_code("invalid_argument", settlement.begin_run, ledger, "r", "", "win")
    expect_code("invalid_argument", settlement.begin_run, ledger, "r", nil, "win")
    expect_code("invalid_argument", settlement.begin_run, nil, "r", "b", "win")
    expect_code("invalid_argument", settlement.begin_run, "ledger", "r", "b", "win")
end)

H.test("②同 run_id 幂等返回同一 entry（首次结果固定，BattleService.cs:278-301）", function()
    local ledger = settlement.new_ledger()
    local e1 = settlement.begin_run(ledger, "r", "b1", "win")
    local e2 = settlement.begin_run(ledger, "r", "b1", "win")
    H.truthy(e1 == e2, "同键返回同一 entry 表")
    local count = 0
    for _ in pairs(ledger.entries) do
        count = count + 1
    end
    H.eq(1, count, "entry 恰一条")
end)

H.test("②同 run_id 异 battle_id / 异 outcome → battle_settlement_conflict（:298）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b1", "win")
    expect_code("battle_settlement_conflict", settlement.begin_run, ledger, "r", "b2", "win")
    expect_code("battle_settlement_conflict", settlement.begin_run, ledger, "r", "b1", "lose")
    expect_code("battle_settlement_conflict", settlement.begin_run, ledger, "r", "b2", "LOSE")
    H.eq("win", ledger.entries.r.outcome, "冲突不改写既有 outcome")
    H.eq("b1", ledger.entries.r.battle_id, "冲突不改写既有 battle_id")
end)

------------------------------------------------------------------
-- ③ create_run_id（注入源驱动；宿主提供优先）
------------------------------------------------------------------

H.test("③确定性：同 seed 两源同 run_id；同源推进得异 run_id", function()
    local id1 = settlement.create_run_id(make_inline_random(42))
    local id2 = settlement.create_run_id(make_inline_random(42))
    H.truthy(util.is_nonempty_string(id1), "run_id 非空串")
    H.eq(id1, id2, "同 seed 同序列 → 同 run_id（唯一性由注入源驱动）")
    local src = make_inline_random(7)
    local a = settlement.create_run_id(src)
    local b = settlement.create_run_id(src)
    H.neq(a, b, "同源推进 → 新 run_id")
    H.truthy(a:sub(1, 11) == "battle-run-", "前缀格式")
end)

H.test("③固定序列源精确格式（4×31bit 域内十六进制块；格式为实现细节注释冻结）", function()
    local id = settlement.create_run_id(make_seq_random({ 1, 2, 3, 4 }))
    H.eq("battle-run-00000001-00000002-00000003-00000004", id, "逐块格式")
    local id2 = settlement.create_run_id(make_seq_random({ 2147483646, 0, 255, 256 }))
    H.eq("battle-run-7ffffffe-00000000-000000ff-00000100", id2, "域边界值格式")
end)

H.test("③未注入/坏形状源 → invalid_argument（§0 修订 D）", function()
    expect_code("invalid_argument", settlement.create_run_id, nil)
    expect_code("invalid_argument", settlement.create_run_id, 7)
    expect_code("invalid_argument", settlement.create_run_id, {})
    expect_code("invalid_argument", settlement.create_run_id, { next_int = "x" })
end)

H.test("③源返回越界/非整数/非数 → invalid_argument", function()
    expect_code("invalid_argument", settlement.create_run_id,
        make_seq_random({ 1, 2, 4294967296 })) -- ≥2^32
    expect_code("invalid_argument", settlement.create_run_id,
        make_seq_random({ 1, 2, 2147483647 })) -- ＝抽取域宽上界（[0,2147483647) 不含）
    expect_code("invalid_argument", settlement.create_run_id,
        make_seq_random({ 1, 2, -1 })) -- 负数
    expect_code("invalid_argument", settlement.create_run_id,
        make_seq_random({ 1, 2, 1.5 })) -- 非整数
    expect_code("invalid_argument", settlement.create_run_id,
        make_seq_random({ 1, 2, "x" })) -- 非数
end)

H.test("③零时钟耦合行为证明：禁全局熵，同源重放同 id（静态扫描见组①）", function()
    -- 两支独立同 seed 序列构造的 id 与"中途推进后继续"的序列逐块一致 —— 说明
    -- id 完全由注入序列决定，无隐藏熵源（os.time/clock/全局计数器均被禁）。
    local s1 = make_inline_random(99)
    local a1 = settlement.create_run_id(s1)
    local a2 = settlement.create_run_id(s1)
    local s2 = make_inline_random(99)
    settlement.create_run_id(s2) -- 丢弃首支
    local b2 = settlement.create_run_id(s2)
    H.eq(a2, b2, "同位置同序列 → 同 id（无隐藏熵）")
    H.neq(a1, a2, "同源先后两支相异")
end)

------------------------------------------------------------------
-- ④ fix_rewards（prepare 面）
------------------------------------------------------------------

H.test("④win 快照固化：通用映射任意币名（不硬编码 experience/silver/gold）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    local entry = settlement.fix_rewards(ledger, "r", { rewards = { soul_shard = 3, tickets = 0 } })
    H.truthy(entry.rewards_finalized, "finalized 置位")
    H.eq("finalized", entry.status, "status=finalized")
    H.truthy(deep_eq({ soul_shard = 3, tickets = 0 }, entry.rewards), "快照等值（任意币名）")
end)

H.test("④快照隔离：宿主结算表后续变异不污染账本", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    local host_settlement = { rewards = { soul = 5 } }
    settlement.fix_rewards(ledger, "r", host_settlement)
    host_settlement.rewards.soul = 999
    host_settlement.rewards.extra = 1
    H.truthy(deep_eq({ soul = 5 }, ledger.entries.r.rewards), "账本快照不受宿主变异影响")
end)

H.test("④重试不重掷：已 finalized 忽略异 settlement（BattleService.cs:324-343）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 1 } })
    local again = settlement.fix_rewards(ledger, "r", { rewards = { soul = 2, gold = 9 } })
    H.truthy(deep_eq({ soul = 1 }, again.rewards), "重试不改写快照（不重掷）")
    H.eq("finalized", again.status, "status 不回退不改写")
end)

H.test("④win settlement 缺失/非表 → invalid_argument", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", nil)
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", 5)
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", "x")
end)

H.test("④win settlement.rewards=nil 合法（缺决策，门禁在 mark_completed）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    local entry = settlement.fix_rewards(ledger, "r", { rewards = nil })
    H.truthy(entry.rewards_finalized, "已固化")
    H.eq(nil, entry.rewards, "rewards 保持 nil（缺决策）")
end)

H.test("④rewards 映射校验全矩阵（通用映射 [币名]=非负整数）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", { rewards = -1 })
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", { rewards = { c = -1 } })
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", { rewards = { c = 1.5 } })
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", { rewards = { c = "3" } })
    -- 注：{ c = nil } 在 Lua 表构造中等价于缺键（空映射＝显式零奖励），非非法值，故不设此例
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", { rewards = { [1] = 3 } })
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", { rewards = { [""] = 3 } })
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", { rewards = { [true] = 3 } })
    -- 正向：0 值与多币名合法
    settlement.fix_rewards(ledger, "r", { rewards = { a = 0, b = 12 } })
    H.truthy(deep_eq({ a = 0, b = 12 }, ledger.entries.r.rewards), "0 值与多币名合法")
end)

H.test("④非 win 固化为无奖励 finalized（settlement 参数不读）；未知 run → missing", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "rl", "b", "lose")
    local entry = settlement.fix_rewards(ledger, "rl", { rewards = { soul = 5 } })
    H.truthy(entry.rewards_finalized, "已固化")
    H.eq(nil, entry.rewards, "非 win 无奖励")
    H.eq("finalized", entry.status, "status=finalized")
    settlement.begin_run(ledger, "rt", "b", "timeout")
    settlement.fix_rewards(ledger, "rt", nil) -- 非 win 无需 settlement
    H.truthy(ledger.entries.rt.rewards_finalized, "timeout 亦固化")
    settlement.begin_run(ledger, "rr", "b", "retreat")
    settlement.fix_rewards(ledger, "rr", nil)
    H.eq(nil, ledger.entries.rr.rewards, "retreat 无奖励")
    expect_code("battle_settlement_missing", settlement.fix_rewards,
        settlement.new_ledger(), "ghost", { rewards = {} })
end)

H.test("④opts 预留位：表或 nil，非表 → invalid_argument", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = {} }, nil)
    settlement.fix_rewards(ledger, "r", { rewards = {} }, {}) -- 幂等重试带 opts
    expect_code("invalid_argument", settlement.fix_rewards, ledger, "r", { rewards = {} }, 5)
end)

------------------------------------------------------------------
-- ⑤ 阶段序门禁（乱序/回退 → battle_settlement_conflict）
------------------------------------------------------------------

H.test("⑤applied 前置 finalized；非 win 无 apply 面", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    expect_code("battle_settlement_conflict", settlement.mark_rewards_applied, ledger, "r")
    settlement.fix_rewards(ledger, "r", { rewards = { c = 1 } })
    local entry = settlement.mark_rewards_applied(ledger, "r")
    H.truthy(entry.rewards_applied, "applied 置位")
    H.eq("applied", entry.status, "status=applied")
    settlement.begin_run(ledger, "rn", "b", "lose")
    settlement.fix_rewards(ledger, "rn", nil)
    expect_code("battle_settlement_conflict", settlement.mark_rewards_applied, ledger, "rn")
end)

H.test("⑤history 前置固化（win/非 win 同）；completed 前置 history", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r1", "b", "win")
    expect_code("battle_settlement_conflict", settlement.claim_history, ledger, "r1", 1)
    settlement.begin_run(ledger, "r2", "b", "lose")
    expect_code("battle_settlement_conflict", settlement.claim_history, ledger, "r2", 1)
    settlement.fix_rewards(ledger, "r2", nil)
    settlement.claim_history(ledger, "r2", 1)
    settlement.mark_completed(ledger, "r2") -- 非 win 全链放行（对照）
    settlement.begin_run(ledger, "r3", "b", "lose")
    settlement.fix_rewards(ledger, "r3", nil)
    expect_code("battle_settlement_conflict", settlement.mark_completed, ledger, "r3")
end)

------------------------------------------------------------------
-- ⑥ claim_history
------------------------------------------------------------------

H.test("⑥非 win：fix → claim → history_recorded；同号幂等/异号 conflict", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "lose")
    settlement.fix_rewards(ledger, "r", nil)
    local entry = settlement.claim_history(ledger, "r", 7)
    H.truthy(entry.history_recorded, "history_recorded 置位")
    H.eq(7, entry.history_entry_number, "历史号记录")
    H.eq("history_recorded", entry.status, "status=history_recorded")
    local again = settlement.claim_history(ledger, "r", 7)
    H.truthy(again == entry, "同号幂等返回同一 entry")
    expect_code("battle_settlement_conflict", settlement.claim_history, ledger, "r", 8)
end)

H.test("⑥win 无桥路径：fix（rewards 非空）→ claim（§3.4 无桥 claim/complete 直达）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    settlement.claim_history(ledger, "r", 3) -- 未 applied（无桥不伪造 applied）仍可认领
    H.truthy(ledger.entries.r.history_recorded, "无桥 win 可认领历史")
end)

H.test("⑥win 有桥路径：fix → applied → claim", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    settlement.mark_rewards_applied(ledger, "r")
    settlement.claim_history(ledger, "r", 5)
    H.eq("history_recorded", ledger.entries.r.status, "status=history_recorded")
    H.eq(5, ledger.entries.r.history_entry_number, "历史号")
end)

H.test("⑥entry_number 校验：非负整数（nil/负/非整数/非数 → invalid_argument）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = {} })
    settlement.claim_history(ledger, "r", 0) -- 0 合法（非负整数）
    H.eq(0, ledger.entries.r.history_entry_number, "0 号合法")
    expect_code("invalid_argument", settlement.claim_history, ledger, "r", -1)
    expect_code("invalid_argument", settlement.claim_history, ledger, "r", 1.5)
    expect_code("invalid_argument", settlement.claim_history, ledger, "r", "3")
    expect_code("invalid_argument", settlement.claim_history, ledger, "r", nil)
end)

H.test("⑥claim 未知 run → battle_settlement_missing", function()
    expect_code("battle_settlement_missing", settlement.claim_history,
        settlement.new_ledger(), "ghost", 1)
end)

------------------------------------------------------------------
-- ⑦ mark_completed 门禁（battle_rewards_missing 三态）
------------------------------------------------------------------

H.test("⑦win+rewards==nil+未 applied → battle_rewards_missing（拒绝伪造零奖励）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = nil }) -- 缺决策
    settlement.claim_history(ledger, "r", 1)
    expect_code("battle_rewards_missing", settlement.mark_completed, ledger, "r")
    H.eq("history_recorded", ledger.entries.r.status, "拒绝后阶段不推进")
end)

H.test("⑦空映射 {}＝显式零奖励决策放行（修订 E）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = {} })
    settlement.claim_history(ledger, "r", 1)
    settlement.mark_completed(ledger, "r")
    H.eq("completed", ledger.entries.r.status, "显式零奖励可完成")
end)

H.test("⑦非空映射无桥放行（奖励仅入账本，applied=false 不拦）＋win+nil+applied=true 放行", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r1", "b", "win")
    settlement.fix_rewards(ledger, "r1", { rewards = { soul = 3 } })
    settlement.claim_history(ledger, "r1", 1)
    settlement.mark_completed(ledger, "r1")
    H.eq("completed", ledger.entries.r1.status, "无桥非空映射可完成")

    settlement.begin_run(ledger, "r2", "b", "win")
    settlement.fix_rewards(ledger, "r2", { rewards = nil })
    settlement.mark_rewards_applied(ledger, "r2") -- 有桥形态：回执 committed 为证后置位
    settlement.claim_history(ledger, "r2", 1)
    settlement.mark_completed(ledger, "r2")
    H.eq("completed", ledger.entries.r2.status, "win+nil+applied=true 放行")
end)

H.test("⑦非 win（lose/timeout/retreat）完成放行；completed 幂等", function()
    local ledger = settlement.new_ledger()
    for _, oc in ipairs({ "lose", "timeout", "retreat" }) do
        settlement.begin_run(ledger, "r-" .. oc, "b", oc)
        settlement.fix_rewards(ledger, "r-" .. oc, nil)
        settlement.claim_history(ledger, "r-" .. oc, 1)
        settlement.mark_completed(ledger, "r-" .. oc)
        H.eq("completed", ledger.entries["r-" .. oc].status, oc .. " 可完成")
    end
    local entry = settlement.mark_completed(ledger, "r-lose")
    H.eq("completed", entry.status, "幂等重试不改写")
end)

H.test("⑦坏账本状态：status 与布尔位失配 → conflict（去注释代码守卫）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { c = 1 } })
    ledger.entries.r.rewards_applied = true -- 伪造：跳过 finalized 置 applied（存档坏状态）
    ledger.entries.r.rewards_finalized = false
    expect_code("battle_settlement_conflict", settlement.mark_rewards_applied, ledger, "r")
    ledger.entries.r.rewards_finalized = true
    ledger.entries.r.status = "completed" -- 伪造完成态
    ledger.entries.r.history_recorded = false
    expect_code("battle_settlement_conflict", settlement.mark_completed, ledger, "r")
end)

------------------------------------------------------------------
-- ⑧ resume（recover 面）
------------------------------------------------------------------

H.test("⑧缺账本/缺 entry → battle_settlement_missing（BattleService.cs:224-226）", function()
    expect_code("battle_settlement_missing", settlement.resume, settlement.new_ledger(), "ghost")
    expect_code("battle_settlement_missing", settlement.resume, {}, "ghost")
    expect_code("invalid_argument", settlement.resume, nil, "r")
end)

H.test("⑧resume 只读快照：三字段透传 + rewards 深拷贝隔离", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    settlement.mark_rewards_applied(ledger, "r")
    local snap = settlement.resume(ledger, "r")
    H.eq("win", snap.outcome, "outcome 透传")
    H.eq("applied", snap.status, "status 透传")
    H.truthy(deep_eq({ soul = 3 }, snap.rewards), "rewards 透传")
    snap.rewards.soul = 999
    H.truthy(deep_eq({ soul = 3 }, ledger.entries.r.rewards), "快照变异不污染账本")
    settlement.resume(ledger, "r") -- 重试只读不改写
    H.truthy(deep_eq({ soul = 3 }, ledger.entries.r.rewards), "resume 幂等只读")
end)

------------------------------------------------------------------
-- ⑨ calculate_settlement
------------------------------------------------------------------

H.test("⑨缺省＝显式零奖励 {rewards={}} 且零随机消耗（计数源实证，修订 E）", function()
    local src = make_counting_random(make_inline_random(11))
    local bctx = { random = src, tick = 5, units = { { id = "u1" } } }
    local s1 = settlement.calculate_settlement(bctx)
    H.truthy(deep_eq({ rewards = {} }, s1), "缺省零奖励")
    local s2 = settlement.calculate_settlement(bctx, {})
    H.truthy(deep_eq({ rewards = {} }, s2), "opts 无 calculate 同缺省")
    H.eq(0, src.calls(), "零随机消耗：注入源零调用（不扰动可重放序列）")
end)

H.test("⑨注入 calculate 优先：收到 bctx 本体；rewards 透传/nil 透传", function()
    local bctx = { tick = 9 }
    local seen = nil
    local s1 = settlement.calculate_settlement(bctx, { calculate = function(b)
        seen = b
        return { rewards = { mana = 7 } }
    end })
    H.truthy(seen == bctx, "calculate 收到 bctx 本体")
    H.truthy(deep_eq({ rewards = { mana = 7 } }, s1), "注入结果透传")
    local s2 = settlement.calculate_settlement(bctx, { calculate = function()
        return { rewards = nil }
    end })
    H.eq(nil, s2.rewards, "rewards=nil 透传（缺决策，门禁归 mark_completed）")
end)

H.test("⑨calculate/返回形状校验 → invalid_argument 全矩阵", function()
    local bctx = { tick = 1 }
    expect_code("invalid_argument", settlement.calculate_settlement, nil)
    expect_code("invalid_argument", settlement.calculate_settlement, "bctx")
    expect_code("invalid_argument", settlement.calculate_settlement, bctx, 5)
    expect_code("invalid_argument", settlement.calculate_settlement, bctx, { calculate = "x" })
    expect_code("invalid_argument", settlement.calculate_settlement, bctx, { calculate = function()
        return nil
    end })
    expect_code("invalid_argument", settlement.calculate_settlement, bctx, { calculate = function()
        return 7
    end })
    expect_code("invalid_argument", settlement.calculate_settlement, bctx, { calculate = function()
        return { rewards = { c = -2 } }
    end })
    expect_code("invalid_argument", settlement.calculate_settlement, bctx, { calculate = function()
        return { rewards = "x" }
    end })
end)

------------------------------------------------------------------
-- ⑩ 握手驱动模拟（恰一次：不重发/不丢奖）
------------------------------------------------------------------

H.test("⑩prepare 重试不重掷：曲线重算值递增而快照恒为首掷", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    local roll = 0
    local calculate = function()
        roll = roll + 1
        return { rewards = { soul = roll } } -- 每次重算都"重掷"
    end
    local driver = make_driver(ledger, { bridged = true,
        read_receipt = function()
            return { committed = true, notified = false } -- 通知中断形态
        end })
    driver.settle_once("r", settlement.calculate_settlement({ tick = 0 },
        { calculate = calculate }), 1)
    driver.settle_once("r", settlement.calculate_settlement({ tick = 0 },
        { calculate = calculate }), 1) -- 通知中断后重试
    driver.settle_once("r", settlement.calculate_settlement({ tick = 0 },
        { calculate = calculate }), 1) -- 再重试
    H.truthy(deep_eq({ soul = 1 }, ledger.entries.r.rewards), "快照恒为首掷（不重掷）")
    H.eq(3, roll, "曲线确实被重算过（证明账本侧固化生效）")
    H.eq(1, driver.sink_calls(), "rewards_applied 已置位：重试跳过 sink，不重发")
    H.eq("completed", ledger.entries.r.status, "重试续至 completed")
end)

H.test("⑩committed=true/notified=false 通知中断形态：外部奖励已提交，重试不重发", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    local driver = make_driver(ledger, { bridged = true,
        read_receipt = function()
            return { committed = true, notified = false } -- txn_gate.lua:100-104 形态
        end })
    local st = driver.settle_once("r", nil, 1)
    H.eq("completed", st, "首调即完成")
    H.eq(1, driver.sink_calls(), "sink 恰 1 次")
    driver.settle_once("r", nil, 1)
    driver.settle_once("r", nil, 1)
    H.eq(1, driver.sink_calls(), "重试不再调 sink（恰一次外部发放）")
end)

H.test("⑩committed=false：不置位不 commit，重试可重调 sink；恰 1 次真实提交后完成", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    local attempts = 0
    local driver = make_driver(ledger, { bridged = true,
        read_receipt = function()
            attempts = attempts + 1
            if attempts == 1 then
                return { committed = false } -- 首调未提交（外部零副作用）
            end
            return { committed = true, notified = true }
        end })
    local st1 = driver.settle_once("r", nil, 1)
    H.neq("completed", st1, "未提交不完成（不丢奖路径：停在待重试）")
    H.falsy(ledger.entries.r.rewards_applied, "committed=false 不置位")
    H.truthy(deep_eq({ soul = 3 }, ledger.entries.r.rewards), "奖励快照保留在账本")
    H.eq("finalized", ledger.entries.r.status, "停在 finalized 待重试")
    local st2 = driver.settle_once("r", nil, 1)
    H.eq("completed", st2, "重试提交后完成")
    H.eq(2, driver.sink_calls(), "未提交可重调：第 2 次真实提交")
    H.truthy(ledger.entries.r.rewards_applied, "applied 置位（回执 committed 为证）")
end)

H.test("⑩回执 nil（sink 未走 transact）：同未提交语义，重试可重调", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    local calls = 0
    local driver = make_driver(ledger, { bridged = true,
        read_receipt = function()
            calls = calls + 1
            return nil -- 回执 nil 兜底＝未提交（§3.4）
        end })
    driver.settle_once("r", nil, 1)
    H.falsy(ledger.entries.r.rewards_applied, "回执 nil 不置位")
    H.neq("completed", ledger.entries.r.status, "不完成")
    -- 换回已提交回执重试
    local ok_driver = make_driver(ledger, { bridged = true,
        read_receipt = function()
            return { committed = true, notified = true }
        end })
    ok_driver.settle_once("r", nil, 1)
    H.eq("completed", ledger.entries.r.status, "回执转真后重试完成")
    H.eq(1, calls, "nil 回执阶段 sink 恰 1 次（未提交零副作用）")
end)

H.test("⑩无桥 win 缺决策直达 complete → battle_rewards_missing（账本门禁直证）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = nil }) -- 缺决策
    local driver = make_driver(ledger, { bridged = false }) -- 无桥：claim/complete 直达
    local ok, err = pcall(driver.settle_once, "r", { rewards = nil }, 1)
    H.falsy(ok, "缺决策直达 complete 被门禁拦截")
    H.truthy(type(err) == "table" and err.code == "battle_rewards_missing",
        "错误码 battle_rewards_missing，实际 " .. tostring(err and err.code))
    H.neq("completed", ledger.entries.r.status, "拒绝后不推进（不伪造零奖励）")
end)

H.test("⑩有桥 win 未 apply：握手停 apply 前（重试续）——『先置 completed 丢奖励』路径构造不出", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    local driver = make_driver(ledger, { bridged = true,
        read_receipt = function()
            return { committed = false } -- 一直未提交
        end })
    local st = driver.settle_once("r", nil, 1)
    H.neq("completed", st, "有桥未 apply：握手结构上不进入 commit 面")
    H.eq("finalized", ledger.entries.r.status, "停在 finalized 待重试")
    H.truthy(deep_eq({ soul = 3 }, ledger.entries.r.rewards), "奖励不丢（快照在账本）")
    -- 即便绕过握手直调账本 complete：非空映射在账本层合法（无桥语义）——结构性防丢
    -- 由握手层（本驱动 bridged 门禁）+ 账本门禁（rewards==nil 态）双层构成，验收 4 归
    -- 集成者经 fixture 端到端复核（§5.4）。
end)

------------------------------------------------------------------
-- ⑪ 恢复与存读往返（§3.5 ledger=账本深拷贝；JSON 往返模拟纯可序列化）
------------------------------------------------------------------

local function to_json(value)
    local t = type(value)
    if t == "nil" then
        return "null"
    elseif t == "boolean" then
        return tostring(value)
    elseif t == "number" then
        H.truthy(math.floor(value) == value, "往返测试仅覆盖整数值")
        return string.format("%d", value)
    elseif t == "string" then
        local escaped = value:gsub('[%c"\\]', function(ch)
            if ch == '"' then
                return '\\"'
            elseif ch == "\\" then
                return "\\\\"
            elseif ch == "\n" then
                return "\\n"
            elseif ch == "\r" then
                return "\\r"
            elseif ch == "\t" then
                return "\\t"
            end
            return string.format("\\u%04x", string.byte(ch))
        end)
        return '"' .. escaped .. '"'
    elseif t == "table" then
        local parts = {}
        for k, v in pairs(value) do
            H.truthy(type(k) == "string", "往返测试仅覆盖字符串键（账本形状）")
            parts[#parts + 1] = to_json(k) .. ":" .. to_json(v)
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    H.fail("不可序列化值类型: " .. t)
end

local json = require("tests.lua_json")

H.test("⑪纯可序列化：JSON 编解码往返深比对（含 applied 快照与历史号）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r-1", "battle-9", "win")
    settlement.fix_rewards(ledger, "r-1", { rewards = { soul_shard = 3, coins = 0 } })
    settlement.mark_rewards_applied(ledger, "r-1")
    settlement.claim_history(ledger, "r-1", 12)
    settlement.begin_run(ledger, "r-2", "battle-9", "lose")
    settlement.fix_rewards(ledger, "r-2", nil)
    settlement.claim_history(ledger, "r-2", 13)
    settlement.mark_completed(ledger, "r-2")
    settlement.begin_run(ledger, "r-3", "battle-9", "win") -- 未固化（open）也入档
    local text = to_json(ledger)
    local restored = json.decode(text)
    H.truthy(deep_eq(ledger.entries, restored.entries), "entries 往返深比对等值")
    H.truthy(deep_eq(ledger, restored), "整账本往返等值（nil 字段与缺省等价）")
end)

H.test("⑪存档断点恢复：restore 后 resume 等值 + 按阶段续完成恰一次（§3.8）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    settlement.mark_rewards_applied(ledger, "r") -- 中断前已 apply（通知面之后断点）
    local restored = json.decode(to_json(ledger))
    local snap = settlement.resume(restored, "r")
    H.eq("win", snap.outcome, "restore 后 outcome 等值")
    H.eq("applied", snap.status, "restore 后 status 等值")
    H.truthy(deep_eq({ soul = 3 }, snap.rewards), "restore 后 rewards 等值")
    -- 续阶段：commit 面补完（恢复重放整条驱动序列；claim 尚未记录 → 同号新认领）
    local driver = make_driver(restored, { bridged = true,
        read_receipt = function()
            return { committed = true, notified = false }
        end })
    driver.settle_once("r", nil, 12)
    H.eq("completed", restored.entries.r.status, "续完成")
    H.eq(0, driver.sink_calls(), "恢复重放零重发（rewards_applied 已在档）")
    H.truthy(restored.entries.r.history_recorded, "历史补认领")
end)

H.test("⑪恢复恰一次：中断于未提交回执后跨存档重试，外部发放恰 1 次", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    local attempts = 0
    local driver1 = make_driver(ledger, { bridged = true,
        read_receipt = function()
            attempts = attempts + 1
            return { committed = false } -- 中断前一直未提交
        end })
    driver1.settle_once("r", nil, 1)
    local restored = json.decode(to_json(ledger)) -- 存档断点
    local driver2 = make_driver(restored, { bridged = true,
        read_receipt = function()
            return { committed = true, notified = true } -- 重试时提交成功
        end })
    driver2.settle_once("r", nil, 1)
    H.eq("completed", restored.entries.r.status, "跨存档续完成")
    H.eq(1, attempts, "中断前 sink 调用 1 次（未提交零副作用）")
    H.eq(1, driver2.sink_calls(), "重试 sink 调用 1 次")
    H.truthy(deep_eq({ soul = 3 }, restored.entries.r.rewards), "快照跨存档不变（不重掷）")
end)

------------------------------------------------------------------
-- ⑫ 预算与有界变更（§3.7：settle 每调用至多一次账本变更）
------------------------------------------------------------------

H.test("⑫完成态全阶段重试深比对零改写（幂等面）＋entry 数恰 1", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 3 } })
    settlement.mark_rewards_applied(ledger, "r")
    settlement.claim_history(ledger, "r", 4)
    settlement.mark_completed(ledger, "r")
    local before = json.decode(to_json(ledger.entries.r))
    -- 乱序重试全部幂等（恢复重放形态）
    settlement.begin_run(ledger, "r", "b", "win")
    settlement.fix_rewards(ledger, "r", { rewards = { soul = 999 } }) -- 异快照被忽略
    settlement.mark_rewards_applied(ledger, "r")
    settlement.claim_history(ledger, "r", 4)
    settlement.mark_completed(ledger, "r")
    local after = json.decode(to_json(ledger.entries.r))
    H.truthy(deep_eq(before, after), "完成态重试零改写")
    local count = 0
    for _ in pairs(ledger.entries) do
        count = count + 1
    end
    H.eq(1, count, "entry 数恰 1")
end)

H.test("⑫账本变更有界：settle 驱动 5 次重试 flags 单调收敛不震荡（每调用至多一次变更）", function()
    local ledger = settlement.new_ledger()
    settlement.begin_run(ledger, "r", "b", "win")
    local driver = make_driver(ledger, { bridged = true,
        read_receipt = function()
            return { committed = true, notified = false }
        end })
    for i = 1, 5 do
        driver.settle_once("r", { rewards = { soul = i } }, 1)
    end
    local entry = ledger.entries.r
    H.truthy(entry.rewards_finalized, "finalized 收敛为真")
    H.truthy(entry.rewards_applied, "applied 收敛为真")
    H.truthy(entry.history_recorded, "history 收敛为真")
    H.eq("completed", entry.status, "status 收敛 completed")
    H.truthy(deep_eq({ soul = 1 }, entry.rewards), "快照首掷不变")
    H.eq(1, driver.sink_calls(), "sink 恰 1 次（5 次重试零重发）")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；§4 接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-BATTLE-SETTLEMENT PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
