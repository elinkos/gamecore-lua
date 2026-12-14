-- kernel/multi/resources/inventory.lua -- 多游戏通用资源能力：物品库存（可选堆叠上限）。
-- 合同：lua-rpg/.zcode/resources-contract.md（R2 评审修订 2026-11-22）
--   §3.1 def 工厂与依赖面 / §3.2 content 切片自校验 / §3.4 handle 冻结 API /
--   §3.6 存档回调；共同硬约束 §0/§2/§4（R2 修订）。
-- 冻结形状：M.def() -> { name="inventory", version=1, requires={}, setup(ctx)->handle }。
-- 私有节 data = { entries = { {id=非空串, count=整数≥1}... } }（§3.4）：运行期按 id 堆叠
-- 合并、恒按 id 字节序维护（确定性对齐 save_sections.lua:51 先例）。
-- content.inventory = { items = { [item_id]={ name=非空串, stack_limit=正整数或 nil } } }：
-- 切片缺失 → 空物品集、运行期全部 unknown_item（§3.2）；setup 即白名单深拷贝快照
-- （§2.8：RPG 型字段 type/price/effects/requirements 等不进入快照），宿主事后改 content
-- 不影响已 setup 会话；restore 无 content 只做结构校验，条目由 load_data 回填。
-- 数值边界（边界补齐批 2026-11-22，对齐 §2.3"所有数量处于 [0, 2^53-1]"与 wallet R3 修订
-- 先例：content/恢复越界属缺陷须拒，不再当"未覆盖面"披露）：① content stack_limit 须为
-- [1, 2^53-1] 内正整数或 nil，越上限 content_invalid；② 恢复条目 count 须为
-- [1, 2^53-1] 内整数，越上限坏档消息（经底座转 save_invalid，与 content 无关）；
-- ③ 恢复条目对已知物品定义核验 stack_limit：定义快照在场且该物品声明上限时 count 须
-- ≤stack_limit，恰上限可用、超上限坏档拒绝（不静默截断）；无 content/未声明 id/未声明
-- 上限维持结构校验（§2.8 不对称边界），该路径历史设计未"明确允许超堆叠恢复"，是
-- RESOURCES-HANDOFF §3.7 披露的未覆盖缺口，本批按 ask 补齐可核验面；不可核验条目此后
-- 亦无变更通道可达（add/remove 均因声明集缺失 unknown_item），不会产生负增量或溢出；
-- ④ 运行期数量上限三入口闭合：add 预检 blocked inventory_overflow（原有）、恢复 count
-- 上限（本批 validate）、load_data 直接误用响亮失败（本批 expect）——运行期 entries
-- count 恒 ∈[1, 2^53-1]。
-- 查询严格性（§2.10，R2 修订）：count 严格 number（未声明 → 0）；has 严格 boolean
-- （未声明 → false；count 必填整数≥1）；stack_limit 严格 number|nil（未声明
-- fail("unknown_item")，nil 仅表示已声明且无上限）；形状非法 fail("invalid_argument")。
-- 判定次序冻结 = 形状 → 未知 → 量词；未知定义一律不返回 blocked 真值表。
-- 变更 add/remove（§2.5 不半写）：预检段只读（失败 blocked：unknown_item / stack_limit /
-- inventory_overflow / insufficient_stock，零改动零事件），提交段纯整数运算不可失败；
-- 先落账后通知（session_state.publish 无捕获直调监听器，session_state.lua:25-29，§3.5 界定：
-- 监听器异常原样冒泡、不回滚）。add 成功发 "inventory_changed"={} 与
-- "item_acquired"={item_id,name,count}（对齐 InventoryService.cs:32-33）；remove 成功只发
-- "inventory_changed"={}（对齐 InventoryService.cs:53-59），扣减归零即删条目（Inventory.cs:53-71）。
-- 存档（§3.6）：save_data -> { entries 按 id 字节序 }（每次新建表，无别名泄漏）；validate
-- 逐条拒绝（entries 非数组 / 条目非表 / id 非空串 / count 非整数∈[1, 2^53-1] 含零 count
-- 与越上限 / id 重复 / 已知定义 count 超其 stack_limit，消息含字段名与实际值，零 count 与
-- id 重复对齐 Inventory.cs:133-141）；load_data 清-重填（深拷贝逐键，count 上限同面）。
-- 重入守卫（§3.5 R3 修订）：add/remove 入口经 txn_gate.check_mutation——组合事务
-- 通知段在途时 fail("transact_reentry")（编程错误非 blocked，覆盖"直接 inventory 回调
-- 重入"）；无窗口时为 no-op，公开单独使用零行为变化。load_data 写入口守卫
-- （reentry-load-guard 集成批 2026-11-22，REENTRY-LOAD-GUARD-HANDOFF.md §2；处方=
-- TRADE-LOAD-GUARD-HANDOFF.md §3.2）：经 txn_gate.active——提交段+通知段窗口在途
-- 一律拒绝（事务提交段只调 add/remove，从不回调 load_data），守卫先于形状校验；
-- 恢复期/无窗口单独调用 no-op。load_data 对已知定义 stack_limit 交叉核验镜像
-- validate（写入前预检零改动）——直接误用不再能整箱注入超限 entries。通知
-- （R3 修订）：单独使用时经 session_state.publish 即时送达；组合事务窗口内事件由
-- txn_gate 缓冲、提交段全部成功后按序统一送达（首个通知回调可见完整交易新态）。
-- 硬约束（§4）：只 require kernel/multi/* 与 kernel/util.lua；代码与消息零游戏专名（§2.1）；
-- 与 wallet/transact 三模块互不 require（§3.1，共件 txn_gate 除外）；不写 state.output
-- （§2.7，显示归宿主）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
-- 事务原子性门闩（R3 修订共件；kernel/multi/resources/* 家族内共用）。
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "inventory"
local MAX_SAFE = 9007199254740991 -- 2^53-1：Defold Lua 数值为 double 的整数安全上限（§2.3）

------------------------------------------------------------------
-- 结果构造与消息工具（对齐 fixtures/multi_tycoon.lua:44-59 的 result/blocked 形状，§2.9）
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

-- 实际值文本（消息含字段名与实际值，风格对齐 save_sections.lua:30-32；整数用 %.0f，
-- 避免 tostring 的 %.14g 把大整数转成科学计数法）。
local function show(value)
    if type(value) == "string" then
        return string.format("「%s」", value)
    end
    if type(value) == "number" and math.floor(value) == value then
        return string.format("%.0f", value)
    end
    return tostring(value)
end

------------------------------------------------------------------
-- content.inventory 切片自校验与白名单快照（§3.2 / §2.8）
------------------------------------------------------------------

local function content_invalid(message)
    util.fail("content_invalid", message)
end

-- 返回 { [item_id] = { name=, stack_limit= } } 白名单快照；切片缺失（content 或
-- content.inventory 缺失）返回 nil，由调用方落为空物品集（§3.2）。前提：content 为表或 nil
-- （setup 内先行归一）。
local function load_items(content)
    if content == nil then
        return nil
    end
    local slice = content.inventory
    if slice == nil then
        return nil
    end
    if not util.is_table(slice) then
        content_invalid(string.format("content.inventory 应为表，实际 %s。", show(slice)))
    end
    if not util.is_table(slice.items) then
        content_invalid(string.format(
            "content.inventory.items 应为表（可为空表），实际 %s。", show(slice.items)))
    end
    local items = {}
    for item_id, def_item in pairs(slice.items) do
        if not util.is_nonempty_string(item_id) then
            content_invalid(string.format(
                "content.inventory.items 的 item_id 应为非空字符串，实际 %s。", show(item_id)))
        end
        if not util.is_table(def_item) then
            content_invalid(string.format(
                "content.inventory.items[%s] 应为表，实际 %s。", item_id, show(def_item)))
        end
        if not util.is_nonempty_string(def_item.name) then
            content_invalid(string.format(
                "content.inventory.items[%s].name 应为非空字符串（必填），实际 %s。",
                item_id, show(def_item.name)))
        end
        if not (def_item.stack_limit == nil
                or (util.is_integer(def_item.stack_limit)
                    and def_item.stack_limit >= 1 and def_item.stack_limit <= MAX_SAFE)) then
            content_invalid(string.format(
                "content.inventory.items[%s].stack_limit 应为 [1, %.0f] 内正整数或 nil"
                        .. "（缺省无上限，越上限拒绝），实际 %s。",
                item_id, MAX_SAFE, show(def_item.stack_limit)))
        end
        -- 白名单快照：只携带 name/stack_limit；RPG 型字段（type/price/effects/requirements
        -- 等，§3.2 末条）不进入快照。
        items[item_id] = {
            name = def_item.name,
            stack_limit = def_item.stack_limit,
        }
    end
    return items
end

------------------------------------------------------------------
-- 能力 def（§3.1；每次 def() 返回全新表与全新 setup 闭包，模块级无可变共享状态）
------------------------------------------------------------------

local M = {}

function M.def()
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            util.expect(util.is_table(ctx), "inventory setup 需要 ctx 表。")
            util.expect(util.is_table(ctx.state), "ctx.state 应为会话状态表。")
            local session = ctx.state

            -- content 形如 { inventory = { items = {...} } }：切片缺失 → 空物品集（§3.2）；
            -- restore 流程无 content 同样空集，条目由 load_data 回填（§3.6）。
            local content = ctx.content
            if content ~= nil then
                util.expect(util.is_table(content), "ctx.content 应为表或 nil。")
            end
            local items = load_items(content) or {}

            -- 私有节（session_state §3.3 懒建）：live 库存存放处；setup 清节并初始化空库存。
            local section = session_state.section_data(session, CAP_NAME)
            for key in pairs(section) do
                section[key] = nil
            end
            section.entries = {}

            local handle = {}

            -- 每次经 section_data 取节：不闭包持有节表，节被外部替换后仍读到新表
            -- （对齐 fixtures/multi_tycoon.lua:128-130 先例）；并保证 entries 数组在场。
            local function current_entries()
                local sec = session_state.section_data(session, CAP_NAME)
                if not util.is_table(sec.entries) then
                    sec.entries = {}
                end
                return sec.entries
            end

            -- 调用约定归一（fixtures/multi_tycoon.lua:132-145 先例：冒号/点号均可）。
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

            -- 按 id 查条目下标（线性扫描；数量级 = 不同物品种类数）。
            local function find_index(entries, item_id)
                for i, entry in ipairs(entries) do
                    if entry.id == item_id then
                        return i
                    end
                end
                return nil
            end

            -- 新条目按 id 字节序插入，节内 entries 恒有序（items_view/save_data 确定性，§2.6）。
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

            ------------------------------------------------------------------
            -- 查询（§3.4 / §2.10 严格性）
            ------------------------------------------------------------------

            -- count(item_id) -> 整数（严格 number；未声明 → 0；形状非法 fail invalid_argument）。
            function handle.count(first, second)
                local item_id = arg1(first, second)
                if not util.is_nonempty_string(item_id) then
                    util.fail("invalid_argument",
                        "count 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
                end
                local entries = current_entries()
                local idx = find_index(entries, item_id)
                if idx == nil then
                    return 0
                end
                return entries[idx].count
            end

            -- has(item_id, count≥1) -> true|false（严格 boolean；未声明 → false；count 必填
            -- 整数≥1 否则 fail invalid_argument）。
            function handle.has(first, second, third)
                local item_id, need = arg2(first, second, third)
                if not util.is_nonempty_string(item_id) then
                    util.fail("invalid_argument",
                        "has 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
                end
                if not util.is_integer(need) or need < 1 then
                    util.fail("invalid_argument",
                        "has 需要 count（必填整数≥1），实际 " .. show(need) .. "。")
                end
                local entries = current_entries()
                local idx = find_index(entries, item_id)
                if idx == nil then
                    return false -- 未声明 → 严格 false（§2.10：不得返回 blocked 真值表）
                end
                return entries[idx].count >= need
            end

            -- stack_limit(item_id) -> 正整数或 nil（R2 修订：未声明 fail("unknown_item")；
            -- nil 仅表示已声明且无上限；形状非法 fail）。
            function handle.stack_limit(first, second)
                local item_id = arg1(first, second)
                if not util.is_nonempty_string(item_id) then
                    util.fail("invalid_argument",
                        "stack_limit 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
                end
                local def_item = items[item_id]
                if def_item == nil then
                    util.fail("unknown_item",
                        "物品未声明，无法查询堆叠上限：" .. show(item_id) .. "。")
                end
                return def_item.stack_limit
            end

            ------------------------------------------------------------------
            -- 变更（§3.4 / §2.5 不半写：预检段只读 → 提交段纯运算 → 先落账后通知）
            ------------------------------------------------------------------

            -- add(item_id, count≥1) -> result：预检（已声明、count 整数≥1、现有+count≤
            -- stack_limit，nil 则≤MAX_SAFE）失败 blocked 零改动；提交段合并堆叠；成功发
            -- inventory_changed={} 与 item_acquired={item_id,name,count}。
            function handle.add(first, second, third)
                txn_gate.check_mutation(session) -- §3.5 R3 修订：通知段重入守卫
                local item_id, count = arg2(first, second, third)
                -- 形状（判定次序：形状先于未知与量词，§2.10）
                if not util.is_nonempty_string(item_id) then
                    util.fail("invalid_argument",
                        "add 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
                end
                if not util.is_integer(count) or count < 1 then
                    util.fail("invalid_argument",
                        "add 需要 count（整数≥1），实际 " .. show(count) .. "。")
                end
                -- 未知
                local def_item = items[item_id]
                if def_item == nil then
                    return blocked("unknown_item",
                        "物品未声明，无法获得：" .. show(item_id) .. "。")
                end
                -- 量词（预检段只读，失败零改动零事件）
                local entries = current_entries()
                local idx = find_index(entries, item_id)
                local existing = (idx ~= nil) and entries[idx].count or 0
                local total = existing + count
                local limit = def_item.stack_limit
                if limit ~= nil and total > limit then
                    return blocked("stack_limit", string.format(
                        "堆叠上限不足：%s 现有 %s，上限 %s，请求 %s。",
                        show(item_id), show(existing), show(limit), show(count)))
                end
                if total > MAX_SAFE then
                    return blocked("inventory_overflow", string.format(
                        "库存总量将越过整数安全上限 %s：%s 现有 %s，请求 %s。",
                        show(MAX_SAFE), show(item_id), show(existing), show(count)))
                end
                -- 提交段（纯整数运算，不可失败；无上限物品以 MAX_SAFE 封顶保 §2.3 全局不变量）
                if idx ~= nil then
                    entries[idx].count = total
                else
                    insert_sorted(entries, { id = item_id, count = count })
                end
                -- 先落账后通知（§3.5）：监听器回调内查询已见新值；publish 无捕获直调
                -- （session_state.lua:25-29），监听器异常原样冒泡、不转译不回滚。
                session_state.publish(session, "inventory_changed", {})
                session_state.publish(session, "item_acquired", {
                    item_id = item_id,
                    name = def_item.name,
                    count = count,
                })
                return result(true, "added",
                    string.format("获得 %s ×%s（现有 %s）。",
                        show(item_id), show(count), show(total)))
            end

            -- remove(item_id, count≥1) -> result：预检（已声明、持有≥count）失败 blocked
            -- （insufficient_stock / unknown_item，未知先于量词）零改动；提交段扣减、
            -- 归零删条目；成功只发 inventory_changed={}。
            function handle.remove(first, second, third)
                txn_gate.check_mutation(session) -- §3.5 R3 修订：通知段重入守卫
                local item_id, count = arg2(first, second, third)
                -- 形状
                if not util.is_nonempty_string(item_id) then
                    util.fail("invalid_argument",
                        "remove 需要 item_id（非空字符串），实际 " .. show(item_id) .. "。")
                end
                if not util.is_integer(count) or count < 1 then
                    util.fail("invalid_argument",
                        "remove 需要 count（整数≥1），实际 " .. show(count) .. "。")
                end
                -- 未知（先于量词）
                if items[item_id] == nil then
                    return blocked("unknown_item",
                        "物品未声明，无法移除：" .. show(item_id) .. "。")
                end
                -- 量词（预检段只读）
                local entries = current_entries()
                local idx = find_index(entries, item_id)
                local held = (idx ~= nil) and entries[idx].count or 0
                if held < count then
                    return blocked("insufficient_stock", string.format(
                        "库存不足：%s 需 %s，现有 %s。",
                        show(item_id), show(count), show(held)))
                end
                -- 提交段（纯整数运算）：扣减，归零删条目（对齐 Inventory.cs:53-71 语义改 blocked）
                local remaining = held - count
                if remaining == 0 then
                    table.remove(entries, idx)
                else
                    entries[idx].count = remaining
                end
                session_state.publish(session, "inventory_changed", {})
                return result(true, "removed",
                    string.format("移除 %s ×%s（剩余 %s）。",
                        show(item_id), show(count), show(remaining)))
            end

            ------------------------------------------------------------------
            -- 只读视图（§3.4 / §2.6）
            ------------------------------------------------------------------

            -- items_view() -> { {id=,count=}... } 按 id 字节序；逐条新建表，改视图不触状态。
            function handle.items_view()
                local view = {}
                for i, entry in ipairs(current_entries()) do
                    view[i] = { id = entry.id, count = entry.count }
                end
                table.sort(view, function(a, b)
                    return a.id < b.id
                end)
                return view
            end

            ------------------------------------------------------------------
            -- 存档回调（§3.6）
            ------------------------------------------------------------------

            -- save_data -> { entries={ {id=,count=}... } 按 id 字节序 }（逐条新建，无别名泄漏；
            -- save_sections.export 侧还会整体 deepcopy 组包）。
            function handle.save_data(first, second)
                local st = arg1(first, second)
                local sec = session_state.section_data(st or session, CAP_NAME)
                local entries = util.is_table(sec.entries) and sec.entries or {}
                local data = { entries = {} }
                for i, entry in ipairs(entries) do
                    data.entries[i] = { id = entry.id, count = entry.count }
                end
                table.sort(data.entries, function(a, b)
                    return a.id < b.id
                end)
                return data
            end

            -- validate(data, content) -> nil 或坏档消息（消息含字段名与实际值）。content 形参
            -- 为底座冻结签名（save_sections.lua:221 传入）；已知定义核验用 setup 快照 items：
            -- restore 携带同源 content 时快照即其声明集，无 content 快照空集 → 纯结构校验
            -- （§2.8 不对称边界）。count 越上限拒绝（边界补齐批，对齐 wallet §2.3 R3 修订
            -- 先例"仅查下限属缺陷"）；零 count 拒绝、id 重复对齐 Inventory.cs:133-141；
            -- 未知节/版本不符等其余坏档分支由底座承担（§3.6）。
            function handle.validate(first, second)
                local data = arg1(first, second)
                -- 消息不带尾句号：底座包装「未通过能力校验：%s。」时补齐（save_sections.lua:223，
                -- 对齐 fixture validate 消息风格）
                if not util.is_table(data) then
                    return "inventory 存档 data 应为表，实际 " .. show(data)
                end
                if not util.is_array(data.entries) then
                    local shown = type(data.entries) == "table" and "表（非数组）"
                        or show(data.entries)
                    return "inventory 存档 entries 应为数组（可为空数组），实际 " .. shown
                end
                local seen = {}
                for i, entry in ipairs(data.entries) do
                    if not util.is_table(entry) then
                        return string.format(
                            "inventory 存档 entries[%d] 应为表，实际 %s", i, show(entry))
                    end
                    if not util.is_nonempty_string(entry.id) then
                        return string.format(
                            "inventory 存档 entries[%d].id 应为非空字符串，实际 %s",
                            i, show(entry.id))
                    end
                    if not util.is_integer(entry.count) or entry.count < 1
                            or entry.count > MAX_SAFE then
                        return string.format(
                            "inventory 存档 entries[%d].count 应为整数∈[1, %.0f]"
                                    .. "（零 count 拒绝，越上限拒绝），实际 %s",
                            i, MAX_SAFE, show(entry.count))
                    end
                    if seen[entry.id] then
                        return string.format(
                            "inventory 存档 entries[%d].id 重复（id 重复拒绝）：「%s」",
                            i, entry.id)
                    end
                    seen[entry.id] = true
                    -- 已知物品定义的 stack_limit 核验（边界补齐批）：恰上限可用，超上限坏档
                    -- 拒绝——不静默截断、不裁剪；未声明 id/上限与无 content 不在此面（§2.8）。
                    local def_item = items[entry.id]
                    if def_item ~= nil and def_item.stack_limit ~= nil
                            and entry.count > def_item.stack_limit then
                        return string.format(
                            "inventory 存档 entries[%d].count 超过物品「%s」的 stack_limit %s"
                                    .. "（恢复须≤stack_limit，恰上限可用），实际 %s",
                            i, entry.id, show(def_item.stack_limit), show(entry.count))
                    end
                end
                return nil
            end

            -- load_data(state, data)：清-重填私有节（深拷贝逐键，fixture 先例），entries 归一
            -- 按 id 字节序。坏档拦截归 validate 与底座 save_invalid（§3.6），此处只对直接
            -- 误用保持响亮失败（invalid_argument）；count 上限同面（边界补齐批：运行期
            -- 数量恒 ∈[1, 2^53-1] 的第三入口，add/validate 之外的最后写入口）。
            -- reentry-load-guard 集成批（2026-11-22，REENTRY-LOAD-GUARD-HANDOFF.md §2；
            -- 处方=TRADE-LOAD-GUARD-HANDOFF.md §3.2）：①写入口加事务窗口守卫——目标
            -- 会话窗口在途（txn_gate.active 公开只读查询，写入面零触碰）→
            -- fail("transact_reentry")：通知段栈内清-重填可整箱替换 entries，绕过
            -- add/remove 的 check_mutation 与 stack_limit（TRADE-LOAD-GUARD-HANDOFF.md
            -- §1 缺陷实证：注入 potion=100 成功）；守卫先于形状校验（add/remove 的
            -- check_mutation 入口纪律同款，inventory.lua:288/344），守卫目标=实际被写入
            -- 的会话（st 缺省=本会话，与下方 section_data(st or session) 同一目标；st 非
            -- 表跳过——由 section_data 对非表 state 的原始错误兜底，直接误用面不变）。
            -- 提交段拒绝论证：transact/chest 提交段只调用 handle 的 grant/spend/add/
            -- remove（transact.lua:321-350、chest.lua:308-338），从不回调 load_data——
            -- 栈内到达本入口者必非事务自身提交调用。恢复流程无窗口照常回填、单独调用
            -- 保持合法（守卫 no-op，行为逐字节不变）。②已知定义 stack_limit 交叉核验
            -- （与 validate 同面，inventory.lua:460-469——validate 只保护 restore 底座
            -- 路径，此处闭合直接误用面）：在清-重填【前】预检，任一形状合法条目超过其
            -- 声明上限则整个 load_data 响亮失败且节零改动（否则"报错后仍留下超限状态"
            -- 比缺口本身更糟：此后 add/remove 因超限拒绝、状态不可经正常通道修正）；
            -- 形状非法条目不在此面（交给下方既有逐条 expect，消息面不变）；未声明 id/
            -- 未声明上限/无 content 快照维持结构校验（§2.8 不对称边界，restore 无
            -- content 时快照空集同理）。
            function handle.load_data(first, second, third)
                local st, data = arg2(first, second, third)
                local target = (util.is_table(st) and st) or session
                if txn_gate.active(target) then
                    util.fail("transact_reentry", "inventory load_data：目标会话事务窗口"
                        .. "在途（txn_gate.active）——通知段栈内整箱替换会绕过 add/remove"
                        .. "预检与 stack_limit，明确拒绝；可能抛错的监听器宿主须自行 pcall。")
                end
                util.expect(util.is_table(data), "inventory load_data 需要 data 表。")
                if util.is_array(data.entries) then
                    for i, entry in ipairs(data.entries) do
                        local def_item = util.is_table(entry) and items[entry.id] or nil
                        if def_item ~= nil and def_item.stack_limit ~= nil
                                and util.is_integer(entry.count)
                                and entry.count > def_item.stack_limit then
                            util.fail("invalid_argument", string.format(
                                "inventory load_data：entries[%d].count 超过物品「%s」的"
                                    .. " stack_limit %s（须≤stack_limit，恰上限可用），"
                                    .. "实际 %s。",
                                i, entry.id, show(def_item.stack_limit),
                                show(entry.count)))
                        end
                    end
                end
                local sec = session_state.section_data(st or session, CAP_NAME)
                for key in pairs(sec) do
                    sec[key] = nil
                end
                for key, value in pairs(data) do
                    sec[key] = util.deepcopy(value)
                end
                if not util.is_array(sec.entries) then
                    local shown = type(sec.entries) == "table" and "表（非数组）"
                        or show(sec.entries)
                    util.fail("invalid_argument",
                        "inventory load_data：data.entries 应为数组（可为空数组），实际 "
                        .. shown .. "。")
                end
                for i, entry in ipairs(sec.entries) do
                    util.expect(util.is_table(entry)
                            and util.is_nonempty_string(entry.id)
                            and util.is_integer(entry.count)
                            and entry.count >= 1 and entry.count <= MAX_SAFE,
                        string.format(
                            "inventory load_data：entries[%d] 应为 {id=非空字符串,"
                            .. " count=整数∈[1, %.0f]}。", i, MAX_SAFE))
                end
                table.sort(sec.entries, function(a, b)
                    return a.id < b.id
                end)
            end

            return handle
        end,
    }
end

return M
