-- kernel/multi/resources/chest.lua -- 可选储物箱能力（shop-chest 批 S2，独占新文件）。
-- 合同：lua-rpg/.zcode/shop-chest-contract.md（GLM 并行批 2026-11-22）：
--   §2 def 工厂与注册时序 / §3 content.chest 切片自校验与私有节 /
--   §5 handle 冻结 API 与两端原子六步转移 / §6 存档回调；
--   共同硬约束 §1（require 白名单恰 {kernel.util, kernel.multi.session_state,
--   kernel.multi.resources.txn_gate}；零专名；数值边界 [0,2^53-1]；判定次序冻结）。
-- 通用化（§2.1 零专名）：容量与禁存清单由宿主 content 声明（通用化 C# ChestService.cs
--   的按件计容量 :38 与 QuestItem 排除 :108-112）；容量成长策略=宿主经 set_capacity
--   声明（C# :114 的 Round 增量是宿主专名不进内核）；装备实例（非堆叠件）不在通用
--   库存模型内，不支持（§0）。
-- content.chest = { capacity=[0,2^53-1] 整数（缺失或切片缺失 → 0，存入全 blocked），
--   excluded={[item_id]=true} 或 nil（禁存清单）}；形状错 content_invalid（消息含字段名
--   与实际值，风格 inventory.lua:90-143）；setup 即白名单快照，宿主事后改 content 不影响
--   已 setup 会话；跨切片不校验（§3）。
-- 私有节 "chest" = { capacity=整数≥0, entries={ {id=非空串,count=整数≥1}... } }：
--   entries 维护规则镜像 inventory.lua:6-7/214-223（id 字节序恒有序、堆叠合并、扣减
--   归零删条目）。chest 是容器能力、不是第二个 inventory：无 add/remove 公开 API，
--   entries 只经 deposit/withdraw 变更（§3）。
-- handle 冻结 API（§5；调用约定冒号/点号归一，inventory.lua:189-201 先例；只读查询零
--   门闩、可重入含事务窗口在途）：stored_view（按 id 字节序，镜像 inventory:items_view
--   inventory.lua:387-396）/ stored_count（Σcount 按件计不按格计，C# GetStoredItemCount
--   ChestState.cs:27 口径）/ capacity（严格 number）/ set_capacity（[0,2^53-1] 整数
--   否则 invalid_argument；写入节 capacity，宿主容量成长唯一入口；trade-load-guard
--   批：本会话窗口在途 fail("transact_reentry")，守卫先于形状校验）。
-- deposit/withdraw 冻结判定次序（§5）：形状 → unknown_item（pcall inventory:stack_limit
--   探针，transact.lua:242-248 冻结先例）→ not_storable（excluded[item_id]，仅 deposit）
--   → insufficient_stock → stack_limit（合并现有堆叠复核）→ chest_full（按件计容量，
--   仅 deposit；withdraw 无容量检查、无 not_storable）。预检全只读、零改动、零事件。
-- 两端原子六步（§5 冻结，硬要求「不能把部分提交登记为边界」）：
--   1) 预检段（窗口外只读完成）；
--   2) txn_gate.begin(session)——窗口置位、监听器暂换采集器（txn_gate.lua:114-127）；
--      会话已有在途窗口（含 transact:run 提交/通知段、另一 chest 转移）→
--      fail("transact_reentry")（编程错误非 blocked）；
--   3) 自管快照：deepcopy section_data(session,"inventory") 与 section_data(session,
--      "chest") 两节——txn_gate.snapshot 只快照 wallet/inventory 且无扩展参数
--      （txn_gate.lua:51/130-137），本合同不扩底座实现，chest 自快照自还原；
--   4) 提交段：deposit = inventory:remove → chest 节堆叠合并 → publish("chest_changed",
--      {})（缓冲）；withdraw = chest 节扣减（归零删条目）→ inventory:add → publish
--      （次序对齐 C# Deposit 先扣玩家 ChestService.cs:51-52 / Withdraw 先扣箱 :86-87）。
--      提交段期间监听器不可达（事件全缓冲），被调 inventory:remove/add 的预检与第 1)
--      步同规则同码（同一冻结探针与中间状态），其返回 blocked 属底座缺陷 →
--      fail("invalid_argument")（transact.lua:306-319 纪律镜像）；被调抛错原样冒泡；
--   5) 回滚：任何内部错误 → txn_gate.cancel(session, nil)（复位监听器、丢弃缓冲、清
--      窗口，txn_gate.lua:158-168）→ 以快照清-重填 inventory/chest 两节 → 原始错误值
--      error(res,0) 原样重抛——两端零残留、零事件送达（无部分提交可登记为边界）；
--   6) 通知段：txn_gate.notify(session)（txn_gate.lua:174-189）——缓冲事件按提交序
--      送达：deposit = inventory_changed → chest_changed；withdraw = inventory_changed
--      → item_acquired → chest_changed（chest_changed payload 恒 {}，C#
--      ChestChangedEvent ChestService.cs:116-120 对齐）。首个通知回调即可见完整转移
--      新态；首个监听器异常中止通知流，状态保持完整已提交、异常原值冒泡（不转译不
--      误报 blocked）；已送达通知的宿主外部副作用不承诺回滚（resources-contract §6）。
-- 回执边界（§5 冻结）：回执写入面仍专属 transact:run（txn_gate.lua:18-24）；chest 转移
--   不调用 mark_*。已披露副作用：txn_gate.begin 进入即清空会话回执（txn_gate.lua:126）
--   ——chest 转移后 txn_gate.receipt(session) 为 nil，直至下一次 transact:run。
-- trade-load-guard 批（2026-11-22，TRADE-LOAD-GUARD-HANDOFF.md）：写入口事务窗口守卫
--   ——set_capacity（本会话）与 load_data（目标会话 st or session）在本会话/目标会话
--   窗口在途（txn_gate.active 公开只读查询，txn_gate.lua:64-66；写入面 begin/cancel/
--   notify 仍专属 chest 转移自身与 transact:run，chest 零触碰）时 fail("transact_reentry")，
--   且先于形状校验（wallet grant/spend 的 check_mutation 入口纪律同款，wallet.lua:209-210）。
--   动机=缺陷实证：通知段栈内 load_data 清-重填会整体清空箱内存量与容量、set_capacity
--   直改容量（破坏已提交转移的可观察一致性）；恢复期无窗口正常 load、单独调用保持
--   合法、跨会话目标无窗口不受限（弱键窗口表按会话隔离，txn_gate.lua:44）。提交段
--   拒绝论证：事务提交段不回调 chest 写入口（见 load_data 处注释）。
--   deposit/withdraw 的 begin 重入检查（重入先于清回执，txn_gate.lua:114-126）与六步
--   机制不变。
-- 存档（§6；签名对齐 save_sections.lua:127/221/253，冒号/点号归一）：save_data ->
--   { capacity=, entries=按 id 字节序 }（逐条新建，无别名泄漏）；validate：capacity 非
--   整数∈[0,2^53-1] 或 entries 结构违例（镜像 inventory.validate inventory.lua:424-472
--   全部分支）→ 坏档消息；已知定义 stack_limit 交叉核验经 pcall inventory:stack_limit
--   （未知 id → 跳过交叉核验，§2.8 不对称边界镜像 inventory.lua:18-20——无声明集路径
--   不可达任何变更通道）；恰上限可用、超上限坏档拒绝、不静默截断；load_data 清-重填 +
--   entries 归一字节序 + 直接误用响亮 expect（inventory.lua:478-507 镜像；trade-load-
--   guard 批：目标会话窗口在途 fail("transact_reentry")，见上文批注）。节
--   version=能力 version=1，无迁移链；事务窗口在途时 game:save 的拒绝面归桥层
--   （story_resources 先例），能力级 save_data 不设门闩（与资源族现状一致）。
-- 硬约束（§1）：禁 legacy 十模块与资源族源文件 require（只黑盒依赖 inventory 冻结签名，
--   经 ctx.capability 门面 game.lua:105-111 取 handle，镜像 transact.lua:10-12）；代码
--   与消息零游戏专名（§2.1）；全部数量 ∈[0,2^53-1] 整数（§2.3，无上限声明以整数安全
--   上限封顶，inventory.lua:316-319 先例）；不写 state.output（§2.7）；模块级零可变
--   共享状态（def() 每次新表新闭包）；不参与 result 形状变更（对齐 transact.lua:84-92）；
--   禁改 txn_gate 与资源族/底座源文件（本文件为 S2 独占新文件）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
-- 事务原子性门闩（资源族模块级共件先例，mud_resources.lua 头注；§1 require 白名单）。
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "chest"
local MAX_SAFE = 2^53 - 1 -- 整数安全上限（§2.3；Defold Lua 数值为 double，2^53-1 内精确）

------------------------------------------------------------------
-- 结果构造与消息工具（对齐 inventory.lua:59-84 / transact.lua:84-92 先例）
------------------------------------------------------------------

local function result(success, outcome, message)
    return {
        success = success,
        outcome = outcome,
        message = message,
        lines = { message },
    }
end

local function blocked(code, message)
    local res = result(false, "blocked", message)
    res.code = code
    return res
end

-- 实际值文本（消息含字段名与实际值；整数用 %.0f，避免 tostring 的 %.14g 把大整数
-- 转成科学计数法——inventory.lua:76-84 先例）。
local function show(value)
    if type(value) == "string" then
        return string.format("「%s」", value)
    end
    if type(value) == "number" and math.floor(value) == value then
        return string.format("%.0f", value)
    end
    return tostring(value)
end

local function content_invalid(message)
    util.fail("content_invalid", message)
end

------------------------------------------------------------------
-- 提交段缺陷纪律（transact.lua:306-319 镜像）与快照清-重填
------------------------------------------------------------------

-- expect_committed(res, what, key, amount)：提交段被调（inventory:remove/add）预检与
-- 第 1) 步同规则同码，返回 blocked/未成功属底座缺陷 → 响亮 fail("invalid_argument")；
-- 错误值经第 5) 步回滚后按原始值原样重抛。
local function expect_committed(res, what, key, amount)
    if type(res) ~= "table" or res.success ~= true then
        local detail
        if type(res) == "table" then
            detail = string.format("code=%s outcome=%s",
                tostring(res.code), tostring(res.outcome))
        else
            detail = "返回值类型 " .. type(res)
        end
        util.fail("invalid_argument", string.format(
            "提交段被调 %s(\"%s\", %s) 未成功（%s）——视为底座缺陷，响亮失败"
                .. "（状态按提交前快照回滚，无部分残留）。",
            what, key, tostring(amount), detail))
    end
end

-- refill_section(st, name, saved)：以快照清-重填一节（镜像 txn_gate.restore 的清-重填
-- 方式 txn_gate.lua:141-153；只作用于 chest 自管快照的两节，不扩底座实现）。
local function refill_section(st, name, saved)
    local section = session_state.section_data(st, name)
    for key in pairs(section) do
        section[key] = nil
    end
    for key, value in pairs(saved) do
        section[key] = util.deepcopy(value)
    end
end

------------------------------------------------------------------
-- content.chest 切片自校验与白名单快照（§3；风格 inventory.lua:90-143）
------------------------------------------------------------------

-- 返回 { capacity=整数≥0, excluded=禁存集|nil }；content 或 content.chest 切片缺失 →
-- capacity=0（存入全 blocked）且无禁存清单。前提：content 为表或 nil（setup 内先行归一）。
local function load_chest(content)
    if content == nil then
        return { capacity = 0, excluded = nil }
    end
    local slice = content.chest
    if slice == nil then
        return { capacity = 0, excluded = nil }
    end
    if not util.is_table(slice) then
        content_invalid(string.format("content.chest 应为表，实际 %s。", show(slice)))
    end
    local capacity = 0
    if slice.capacity ~= nil then
        if not (util.is_integer(slice.capacity) and slice.capacity >= 0
                and slice.capacity <= MAX_SAFE) then
            content_invalid(string.format(
                "content.chest.capacity 应为 [0, %.0f] 内整数（缺失 → 0），实际 %s。",
                MAX_SAFE, show(slice.capacity)))
        end
        capacity = slice.capacity
    end
    local excluded = nil
    if slice.excluded ~= nil then
        if not util.is_table(slice.excluded) then
            content_invalid(string.format(
                "content.chest.excluded 应为表（[item_id]=true 禁存清单）或 nil，实际 %s。",
                show(slice.excluded)))
        end
        excluded = {}
        for item_id, flag in pairs(slice.excluded) do
            if not util.is_nonempty_string(item_id) then
                content_invalid(string.format(
                    "content.chest.excluded 的 item_id 应为非空字符串，实际 %s。",
                    show(item_id)))
            end
            if flag ~= true then
                content_invalid(string.format(
                    "content.chest.excluded[%s] 应为 true（禁存清单标记），实际 %s。",
                    item_id, show(flag)))
            end
            excluded[item_id] = true -- 白名单快照：宿主事后改 content 不影响已 setup 会话
        end
    end
    return { capacity = capacity, excluded = excluded }
end

------------------------------------------------------------------
-- 能力 def（§2；每次 def() 返回全新表与全新 setup 闭包，模块级无可变共享状态）
------------------------------------------------------------------

local M = {}

local function setup(ctx)
    util.expect(util.is_table(ctx), "chest setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "ctx.state 应为会话状态表。")
    local session = ctx.state

    -- content 形如 { chest = { capacity=, excluded= } }：切片缺失 → 容量 0 + 无禁存
    -- 清单（§3）；restore 流程无 content 同样如此，capacity/entries 由 load_data 回填。
    local content = ctx.content
    if content ~= nil then
        util.expect(util.is_table(content), "ctx.content 应为表或 nil。")
    end
    local conf = load_chest(content)

    -- 依赖 handle（§2：requires={"inventory"}，setup_order 保证先行 setup
    -- capability.lua:128-175；缺依赖注册期已 fail("unknown_capability") 兜底 :93-96；
    -- 只依赖合同冻结签名，不 require inventory 源文件）。
    util.expect(type(ctx.capability) == "function", "chest setup 需要 ctx.capability 门面。")
    local inventory_handle = ctx.capability("inventory")

    -- 私有节（session_state §3.3 懒建）：setup 清节即幂等（inventory.lua:170-174 先例）。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end
    section.capacity = conf.capacity
    section.entries = {}
    local excluded = conf.excluded

    local handle = {}

    -- 每次经 section_data 取节：不闭包持有节表，节被外部替换后仍读到新表
    -- （inventory.lua:178-186 先例）；并保证 entries 数组在场。
    local function current_entries()
        local sec = session_state.section_data(session, CAP_NAME)
        if not util.is_table(sec.entries) then
            sec.entries = {}
        end
        return sec.entries
    end

    -- 容量读取（setup 恒写 capacity；防御缺键 → 0，对齐切片缺失语义 §3）。
    local function current_capacity()
        local cap = session_state.section_data(session, CAP_NAME).capacity
        if cap == nil then
            return 0
        end
        return cap
    end

    -- 调用约定归一（inventory.lua:189-201 先例：冒号/点号均可）。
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

    -- 按 id 查条目下标（线性扫描；数量级 = 不同物品种类数）。inventory.lua:204-211 镜像。
    local function find_index(entries, item_id)
        for i, entry in ipairs(entries) do
            if entry.id == item_id then
                return i
            end
        end
        return nil
    end

    -- 新条目按 id 字节序插入，节内 entries 恒有序（stored_view/save_data 确定性，
    -- §2.6）。inventory.lua:214-223 镜像。
    local function insert_sorted(entries, entry)
        local pos = #entries + 1
        for i = 1, #entries do
            if entry.id < entries[i].id then
                pos = i
                break
            end
        end
        table.insert(entries, pos, entry)
    end

    -- 箱内持有合计（Σcount 按件计，C# GetStoredItemCount ChestState.cs:27 口径）。
    local function stored_count()
        local total = 0
        for _, entry in ipairs(current_entries()) do
            total = total + entry.count
        end
        return total
    end

    ------------------------------------------------------------------
    -- 提交段（§5 第 4) 步；事件经 begin 暂换的采集器全缓冲、不即时送达）
    ------------------------------------------------------------------

    -- deposit 提交：先扣玩家（C# ChestService.cs:51-52 次序）→ chest 节堆叠合并
    -- （纯表写；无条目则按 id 字节序插入）→ publish("chest_changed",{})（缓冲）。
    local function commit_deposit(item_id, quantity)
        expect_committed(inventory_handle:remove(item_id, quantity),
            "inventory:remove", item_id, quantity)
        local entries = current_entries()
        local idx = find_index(entries, item_id)
        if idx ~= nil then
            entries[idx].count = entries[idx].count + quantity
        else
            insert_sorted(entries, { id = item_id, count = quantity })
        end
        session_state.publish(session, "chest_changed", {})
    end

    -- withdraw 提交：先扣箱（C# ChestService.cs:86-87 次序；归零删条目）→
    -- inventory:add（其 inventory_changed/item_acquired 亦缓冲）→
    -- publish("chest_changed",{})（缓冲）。
    local function commit_withdraw(item_id, quantity)
        local entries = current_entries()
        local idx = find_index(entries, item_id)
        util.expect(idx ~= nil, "提交段缺陷：chest entries 缺少待取出条目（预检与提交"
            .. "同规则同码，不应可达）。")
        local remaining = entries[idx].count - quantity
        if remaining == 0 then
            table.remove(entries, idx)
        else
            entries[idx].count = remaining
        end
        expect_committed(inventory_handle:add(item_id, quantity),
            "inventory:add", item_id, quantity)
        session_state.publish(session, "chest_changed", {})
    end

    ------------------------------------------------------------------
    -- 查询（§5 / §2.10 严格性；只读零门闩、可重入含事务窗口在途）
    ------------------------------------------------------------------

    -- stored_view() -> { {id=,count=}... } 按 id 字节序；逐条新建表，改视图不触状态
    -- （镜像 inventory:items_view inventory.lua:387-396）。
    function handle.stored_view()
        local view = {}
        for i, entry in ipairs(current_entries()) do
            view[i] = { id = entry.id, count = entry.count }
        end
        table.sort(view, function(a, b)
            return a.id < b.id
        end)
        return view
    end

    -- stored_count() -> 整数（Σcount 按件计不按格计）。
    function handle.stored_count()
        return stored_count()
    end

    -- capacity() -> 整数（严格 number）。
    function handle.capacity()
        return current_capacity()
    end

    -- set_capacity(n)：n 须 [0,2^53-1] 整数否则 invalid_argument；写入节 capacity
    -- （宿主容量成长策略唯一入口，通用化 ChestService.cs:114 的 Round 增量）。
    -- trade-load-guard 批（2026-11-22，TRADE-LOAD-GUARD-HANDOFF.md）：写入口加事务
    -- 窗口守卫——本会话窗口在途（txn_gate.active 公开只读查询，写入面零触碰）
    -- → fail("transact_reentry")：通知段栈内改容量会破坏已提交转移的可观察一致性
    -- （缺陷实证：deposit 通知回调内 set_capacity(999) 直写成功）；守卫先于形状
    -- 校验（wallet grant/spend 的 check_mutation 入口纪律同款，wallet.lua:209-210），
    -- 无窗口零行为变化；提交段拒绝论证同 load_data 处（事务提交段不回调 chest 写入口）。
    function handle.set_capacity(first, second)
        if txn_gate.active(session) then
            util.fail("transact_reentry", "chest set_capacity：本会话事务窗口在途"
                .. "（txn_gate.active）——通知段栈内容量写入明确拒绝；可能抛错的"
                .. "监听器宿主须自行 pcall。")
        end
        local n = arg1(first, second)
        if not (util.is_integer(n) and n >= 0 and n <= MAX_SAFE) then
            util.fail("invalid_argument", string.format(
                "set_capacity 需要 n（[0, %.0f] 内整数），实际 %s。", MAX_SAFE, show(n)))
        end
        session_state.section_data(session, CAP_NAME).capacity = n
    end

    ------------------------------------------------------------------
    -- deposit（§5：玩家库存 → 储物箱，两端原子六步）
    ------------------------------------------------------------------

    function handle.deposit(first, second, third)
        local item_id, quantity = arg2(first, second, third)

        -- 1) 预检段（窗口外只读完成，零改动零事件；判定次序冻结：形状 → unknown_item
        --    → not_storable → insufficient_stock → stack_limit → chest_full）
        -- 形状（§2.10：形状先于未知与量词）
        if not util.is_nonempty_string(item_id) then
            util.fail("invalid_argument",
                "deposit 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
        end
        if not util.is_integer(quantity) or quantity < 1 then
            util.fail("invalid_argument",
                "deposit 需要 quantity（整数≥1），实际 " .. show(quantity) .. "。")
        end
        -- unknown_item：pcall inventory:stack_limit 探针（transact.lua:242-248 冻结
        -- 先例；非 unknown_item 的被调错误原样冒泡不转译）
        local ok, limit_or_err = pcall(inventory_handle.stack_limit, inventory_handle, item_id)
        if not ok then
            if type(limit_or_err) == "table" and limit_or_err.code == "unknown_item" then
                return blocked("unknown_item",
                    "物品未声明，无法存入：" .. show(item_id) .. "。")
            end
            error(limit_or_err, 0)
        end
        -- not_storable（excluded 禁存清单；通用化 C# ChestService.cs:108-112）
        if excluded ~= nil and excluded[item_id] then
            return blocked("not_storable",
                "物品被禁存清单排除，无法存入：" .. show(item_id) .. "。")
        end
        -- insufficient_stock（玩家持有；C# ChestService.cs:46-48 对齐）
        local held = inventory_handle:count(item_id)
        if held < quantity then
            return blocked("insufficient_stock", string.format(
                "库存不足：%s 需 %s，现有 %s。",
                show(item_id), show(quantity), show(held)))
        end
        -- stack_limit（箱内 count(id)+quantity 合并现有堆叠复核）
        local entries = current_entries()
        local idx = find_index(entries, item_id)
        local in_chest = (idx ~= nil) and entries[idx].count or 0
        local merged = in_chest + quantity
        if limit_or_err ~= nil and merged > limit_or_err then
            return blocked("stack_limit", string.format(
                "储物箱堆叠上限不足：%s 箱内现有 %s，上限 %s，请求 %s。",
                show(item_id), show(in_chest), show(limit_or_err), show(quantity)))
        end
        if merged > MAX_SAFE then
            return blocked("stack_limit", string.format(
                "储物箱存量将越过整数安全上限 %s：%s 箱内现有 %s，请求 %s。",
                show(MAX_SAFE), show(item_id), show(in_chest), show(quantity)))
        end
        -- chest_full（按件计容量；C# ChestService.cs:38-41 对齐）
        local cap = current_capacity()
        local already = stored_count()
        if already + quantity > cap then
            return blocked("chest_full", string.format(
                "储物箱已满：容量 %s，已存 %s，请求存入 %s。",
                show(cap), show(already), show(quantity)))
        end

        -- 2) 窗口置位（txn_gate.lua:114-127）：重入（transact:run 提交/通知段、另一
        --    chest 转移、通知回调栈内）→ fail("transact_reentry")；进入即清会话回执
        --    （txn_gate.lua:126，§5 已披露副作用）。
        txn_gate.begin(session)

        -- 3) 自管快照（deepcopy inventory/chest 两节；不扩 txn_gate.snapshot，底座零改动）
        local snap_inventory = util.deepcopy(session_state.section_data(session, "inventory"))
        local snap_chest = util.deepcopy(session_state.section_data(session, CAP_NAME))

        -- 4) 提交段 + 5) 回滚：任何内部错误 → cancel（复位监听器/丢弃缓冲/清窗口，
        --    txn_gate.lua:158-168）→ 以快照清-重填两节 → 原始错误值原样重抛——
        --    两端零残留、零事件送达。
        local committed, err = pcall(commit_deposit, item_id, quantity)
        if not committed then
            txn_gate.cancel(session, nil)
            refill_section(session, "inventory", snap_inventory)
            refill_section(session, CAP_NAME, snap_chest)
            error(err, 0)
        end

        -- 6) 通知段（txn_gate.lua:174-189）：缓冲序 inventory_changed → chest_changed；
        --    首个通知回调可见完整新态；首个监听器异常中止通知流，状态保持完整已提交、
        --    异常原值冒泡（窗口复位由 notify 自行承担）。
        local res = result(true, "deposited", string.format(
            "存入 %s ×%s（箱内现有 %s）。",
            show(item_id), show(quantity), show(in_chest + quantity)))
        txn_gate.notify(session)
        return res
    end

    ------------------------------------------------------------------
    -- withdraw（§5：储物箱 → 玩家库存，反向转移；无容量检查、无 not_storable）
    ------------------------------------------------------------------

    function handle.withdraw(first, second, third)
        local item_id, quantity = arg2(first, second, third)

        -- 1) 预检段（判定次序冻结：形状 → unknown_item → insufficient_stock（箱内）
        --    → stack_limit（玩家合并））
        if not util.is_nonempty_string(item_id) then
            util.fail("invalid_argument",
                "withdraw 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
        end
        if not util.is_integer(quantity) or quantity < 1 then
            util.fail("invalid_argument",
                "withdraw 需要 quantity（整数≥1），实际 " .. show(quantity) .. "。")
        end
        -- unknown_item（同一冻结探针）
        local ok, limit_or_err = pcall(inventory_handle.stack_limit, inventory_handle, item_id)
        if not ok then
            if type(limit_or_err) == "table" and limit_or_err.code == "unknown_item" then
                return blocked("unknown_item",
                    "物品未声明，无法取出：" .. show(item_id) .. "。")
            end
            error(limit_or_err, 0)
        end
        -- insufficient_stock（箱内持有）
        local entries = current_entries()
        local idx = find_index(entries, item_id)
        local in_chest = (idx ~= nil) and entries[idx].count or 0
        if in_chest < quantity then
            return blocked("insufficient_stock", string.format(
                "储物箱存量不足：%s 需 %s，箱内现有 %s。",
                show(item_id), show(quantity), show(in_chest)))
        end
        -- stack_limit（玩家合并 existing+quantity 超 stack_limit）
        local held = inventory_handle:count(item_id)
        local merged = held + quantity
        if limit_or_err ~= nil and merged > limit_or_err then
            return blocked("stack_limit", string.format(
                "堆叠上限不足：%s 现有 %s，上限 %s，请求 %s。",
                show(item_id), show(held), show(limit_or_err), show(quantity)))
        end
        if merged > MAX_SAFE then
            return blocked("stack_limit", string.format(
                "库存总量将越过整数安全上限 %s：%s 现有 %s，请求 %s。",
                show(MAX_SAFE), show(item_id), show(held), show(quantity)))
        end

        -- 2)-6) 与 deposit 同一冻结六步（提交段次序对齐 C# Withdraw 先扣箱）。
        txn_gate.begin(session)
        local snap_inventory = util.deepcopy(session_state.section_data(session, "inventory"))
        local snap_chest = util.deepcopy(session_state.section_data(session, CAP_NAME))
        local committed, err = pcall(commit_withdraw, item_id, quantity)
        if not committed then
            txn_gate.cancel(session, nil)
            refill_section(session, "inventory", snap_inventory)
            refill_section(session, CAP_NAME, snap_chest)
            error(err, 0)
        end
        local res = result(true, "withdrawn", string.format(
            "取出 %s ×%s（箱内剩余 %s）。",
            show(item_id), show(quantity), show(in_chest - quantity)))
        txn_gate.notify(session)
        return res
    end

    ------------------------------------------------------------------
    -- 存档回调（§6；签名对齐 save_sections.lua:127/221/253，冒号/点号归一）
    ------------------------------------------------------------------

    -- save_data -> { capacity=, entries=按 id 字节序 }（逐条新建，无别名泄漏；
    -- save_sections.export 侧还会整体 deepcopy 组包，save_sections.lua:127）。
    function handle.save_data(first, second)
        local st = arg1(first, second)
        local sec = session_state.section_data(st or session, CAP_NAME)
        local entries = util.is_table(sec.entries) and sec.entries or {}
        local cap = sec.capacity
        if cap == nil then
            cap = 0
        end
        local data = { capacity = cap, entries = {} }
        for i, entry in ipairs(entries) do
            data.entries[i] = { id = entry.id, count = entry.count }
        end
        table.sort(data.entries, function(a, b)
            return a.id < b.id
        end)
        return data
    end

    -- validate(data, content) -> nil 或坏档消息（content 形参为底座冻结签名
    -- save_sections.lua:221，本能力不读它——物品声明集经依赖 handle 探针获取）。
    -- 消息不带尾句号：底座包装「未通过能力校验：%s。」时补齐（save_sections.lua:223）。
    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return "chest 存档 data 应为表，实际 " .. show(data)
        end
        if not (util.is_integer(data.capacity) and data.capacity >= 0
                and data.capacity <= MAX_SAFE) then
            return string.format(
                "chest 存档 capacity 应为整数∈[0, %.0f]，实际 %s",
                MAX_SAFE, show(data.capacity))
        end
        if not util.is_array(data.entries) then
            local shown = type(data.entries) == "table" and "表（非数组）"
                or show(data.entries)
            return "chest 存档 entries 应为数组（可为空数组），实际 " .. shown
        end
        local seen = {}
        for i, entry in ipairs(data.entries) do
            if not util.is_table(entry) then
                return string.format(
                    "chest 存档 entries[%d] 应为表，实际 %s", i, show(entry))
            end
            if not util.is_nonempty_string(entry.id) then
                return string.format(
                    "chest 存档 entries[%d].id 应为非空字符串，实际 %s",
                    i, show(entry.id))
            end
            if not util.is_integer(entry.count) or entry.count < 1
                    or entry.count > MAX_SAFE then
                return string.format(
                    "chest 存档 entries[%d].count 应为整数∈[1, %.0f]"
                            .. "（零 count 拒绝，越上限拒绝），实际 %s",
                    i, MAX_SAFE, show(entry.count))
            end
            if seen[entry.id] then
                return string.format(
                    "chest 存档 entries[%d].id 重复（id 重复拒绝）：「%s」",
                    i, entry.id)
            end
            seen[entry.id] = true
            -- 已知物品定义的 stack_limit 交叉核验经 pcall inventory:stack_limit
            -- （chest content 不声明物品集，inventory.lua:460-469 的快照核验在此以
            -- 探针等价替代；未知 id → 跳过交叉核验，§2.8 不对称边界）。
            local probe_ok, limit_or_err =
                pcall(inventory_handle.stack_limit, inventory_handle, entry.id)
            if probe_ok then
                if limit_or_err ~= nil and entry.count > limit_or_err then
                    return string.format(
                        "chest 存档 entries[%d].count 超过物品「%s」的 stack_limit %s"
                                .. "（恢复须≤stack_limit，恰上限可用），实际 %s",
                        i, entry.id, show(limit_or_err), show(entry.count))
                end
            else
                if not (type(limit_or_err) == "table"
                        and limit_or_err.code == "unknown_item") then
                    error(limit_or_err, 0) -- 非预期被调错误原样冒泡，不转译
                end
                -- unknown_item：未声明 id，跳过交叉核验
            end
        end
        return nil
    end

    -- load_data(state, data)：清-重填私有节（深拷贝逐键），entries 归一按 id 字节序。
    -- 坏档拦截归 validate 与底座 save_invalid（§6），此处只对直接误用保持响亮失败
    -- （invalid_argument；inventory.lua:478-507 镜像）；capacity/count 上限同面
    -- （§2.3 运行期数量恒 ∈[0,2^53-1] 的最后写入口）。
    -- trade-load-guard 批（2026-11-22，TRADE-LOAD-GUARD-HANDOFF.md）：状态重载写入口
    -- 加事务窗口守卫——目标会话窗口在途（txn_gate.active，提交段/通知段一并覆盖）
    -- → fail("transact_reentry")：通知段栈内清-重填会整体清空箱内存量与容量（缺陷
    -- 实证：deposit 通知回调内 load_data 清箱成功）；恢复流程无窗口照常回填、单独
    -- 调用保持合法、跨会话目标无窗口不受限（守卫只看被写入的会话）。守卫目标=实际
    -- 被写入的会话（st 缺省=本会话，与下方 section_data(st or session) 同一目标），
    -- 先于形状校验（入口纪律同 set_capacity）；提交段拒绝论证：transact/chest 提交段
    -- 只调用 wallet/inventory handle（transact.lua:321-350、chest.lua:308-338），从不
    -- 回调 chest 写入口，故栈内到达者必非事务自身提交调用。
    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        local target = (util.is_table(st) and st) or session
        if txn_gate.active(target) then
            util.fail("transact_reentry", "chest load_data：目标会话事务窗口在途"
                .. "（txn_gate.active）——通知段栈内状态重载会清空箱内存量与容量，"
                .. "明确拒绝；可能抛错的监听器宿主须自行 pcall。")
        end
        util.expect(util.is_table(data), "chest load_data 需要 data 表。")
        local sec = session_state.section_data(st or session, CAP_NAME)
        for key in pairs(sec) do
            sec[key] = nil
        end
        for key, value in pairs(data) do
            sec[key] = util.deepcopy(value)
        end
        if not (util.is_integer(sec.capacity) and sec.capacity >= 0
                and sec.capacity <= MAX_SAFE) then
            util.fail("invalid_argument", string.format(
                "chest load_data：capacity 应为整数∈[0, %.0f]，实际 %s。",
                MAX_SAFE, show(sec.capacity)))
        end
        if not util.is_array(sec.entries) then
            local shown = type(sec.entries) == "table" and "表（非数组）"
                or show(sec.entries)
            util.fail("invalid_argument",
                "chest load_data：entries 应为数组（可为空数组），实际 " .. shown .. "。")
        end
        for i, entry in ipairs(sec.entries) do
            util.expect(util.is_table(entry)
                    and util.is_nonempty_string(entry.id)
                    and util.is_integer(entry.count)
                    and entry.count >= 1 and entry.count <= MAX_SAFE,
                string.format(
                    "chest load_data：entries[%d] 应为 {id=非空字符串,"
                    .. " count=整数∈[1, %.0f]}。", i, MAX_SAFE))
        end
        table.sort(sec.entries, function(a, b)
            return a.id < b.id
        end)
    end

    return handle
end

function M.def()
    return {
        name = CAP_NAME,
        version = 1,
        requires = { "inventory" },
        setup = setup,
    }
end

return M
