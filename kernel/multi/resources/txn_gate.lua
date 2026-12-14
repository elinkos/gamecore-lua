-- kernel/multi/resources/txn_gate.lua -- 资源批事务原子性门闩（三资源模块共件，R3 修订新增）。
-- 合同：.zcode/resources-contract.md（R3 修订 2026-11-22）§3.5：
--   transact:run 冻结为「预检段 → 提交段 → 通知段」：
--   1) 预检段：全量只读复核，业务失败 blocked 返回——零改动、零成功事件；
--   2) 提交段：全部资源状态变更一次性完成；段内被依赖能力经 session_state.publish
--      发出的事件由本模块按序缓冲、不即时送达监听器（先全部落账后统一通知）；段内
--      任何内部错误（底座缺陷，如被调返回 blocked）→ 按提交前状态快照回滚，无部分
--      状态残留，缓冲事件一并丢弃，原始错误值原样冒泡（不转译）；
--   3) 通知段：提交全部成功后按提交序（=提交调用顺序，事件序列契约不变）统一送达
--      缓冲事件——首个通知回调即可见完整交易新态（全部余额/库存已更新）。首个监听器
--      异常即中止通知流（其后缓冲事件不再送达），已提交状态保持完整（不回滚），异常
--      原值冒泡（禁止误报 blocked）；已送达通知引发的宿主外部副作用不承诺回滚。
-- 重入门闩（R3 修订：按会话隔离，取代旧模块级门闩）：窗口（提交段+通知段）在途期间，
--   本会话 transact:run 与 wallet/inventory 变更操作（grant/spend/add/remove）一律
--   fail("transact_reentry")（编程错误，非 blocked 业务结果）；只读查询与 preview 不
--   受限（通知回调内查询可见完整新态）；全部退出路径（正常/业务失败/内部错误/通知
--   异常）窗口必清——异常复位由本模块保证，调用方无需手动清理。
-- 明确提交回执（2026-11-22 剧情命令恢复批新增，ask 授权的回执接线面）：本模块按会话
--   记录最近一次事务运行的回执，供 story 命令桥在命令异常后【显式查询】——准确区分
--   未提交（业务 blocked/内部错误回滚：committed=false）、已提交但通知未完成
--   （committed=true, notified=false）与完整完成（committed=true, notified=true），
--   禁止凭异常类型猜测。回执由 transact:run 按段写入（transact.lua run 三段），begin
--   进入即清空（每轮运行回执自此起算，无陈旧回执）；与窗口表同理弱键（会话弃置可回收），
--   通知异常路径窗口已清而回执保留——这正是恢复判定要读取的时刻。
-- 实现边界（最小 Lua 机制：事件缓冲 + 内部准备/提交快照回滚）：
--   - 只改写本会话（ctx.state）自有字段：listeners 数组引用（暂换为采集器）与
--     sections 下 wallet/inventory 私有节（提交段前后快照/回填，清-重填原节表对象）；
--     不改 session_state/game 通用底座事件契约（session_state.publish 语义、事件名、
--     payload 形状冻结不变），不改 multi 底座四文件；
--   - 提交段期间宿主代码不可能在栈上（事件全缓冲、无监听器回调执行），故提交段放行
--     资源变更（到达的变更必为事务自身提交调用）；通知段才拒绝变更（覆盖"直接
--     wallet/inventory 回调重入"，不能只防 transact:run 而可从直接 API 破坏提交）；
--   - wallet/inventory 公开单独使用（无窗口）路径零行为变化：守卫为 no-op、发布走
--     原生 session_state.publish。
-- 硬约束（§4①）：只 require kernel/multi/* 与 kernel/util.lua，禁 require legacy 十模块；
--   零专名（§2.1）；不写 state.output（§2.7）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local M = {}

-- 会话状态表 -> 事务窗口；弱键：会话弃置后窗口随之可回收（不阻止 GC）。
local windows = setmetatable({}, { __mode = "k" })

-- 会话状态表 -> 最近一次事务运行回执；弱键同窗口表。语义见文件头「明确提交回执」。
local receipts = setmetatable({}, { __mode = "k" })

-- 提交段状态快照覆盖的私有节名（§3.1 能力名冻结：提交段只经由这两个被依赖能力
-- 变更状态；节内其余键一并快照，保证恢复=提交前原状）。
local SNAP_SECTIONS = { "wallet", "inventory" }

local function fail_reentry(where)
    util.fail("transact_reentry", string.format(
        "%s：本会话事务窗口在途（通知回调栈内禁止任何资源变更操作与嵌套 transact:run；"
            .. "可能抛错的监听器宿主须自行 pcall）。", where))
end

------------------------------------------------------------------
-- 窗口查询
------------------------------------------------------------------

-- active(session) -> boolean：会话是否有在途事务窗口（提交段或通知段）。
function M.active(session)
    return windows[session] ~= nil
end

------------------------------------------------------------------
-- 明确提交回执（transact:run 写入 / story 命令桥读取；写入序=运行段序）
------------------------------------------------------------------

-- clear_receipt(session)：清空回执（begin 进入与 story 命令桥执行起点各清一次——
-- 回执只反映"最近一次运行"，杜绝陈旧回执误标恢复点）。
function M.clear_receipt(session)
    receipts[session] = nil
end

-- mark_uncommitted(session)：业务 blocked（预检失败）或内部错误（快照回滚）→
-- 明确回执 committed=false（零状态零事件或已回滚，重试语义=重新执行命令）。
function M.mark_uncommitted(session)
    receipts[session] = { committed = false }
end

-- mark_committed(session)：提交段全部成功、通知段即将开始 → committed=true,
-- notified=false。此后首个监听器异常中止通知流时回执保持此形态——story 命令桥
-- 异常后据此判定"已提交但通知未完成"，置可持久化恢复标记（runtime.applied_command）。
function M.mark_committed(session)
    receipts[session] = { committed = true, notified = false }
end

-- mark_notified(session)：通知段完整送达（notify 正常返回）→ notified=true。
-- notify 异常路径不到达此调用，回执保持 notified=false。
function M.mark_notified(session)
    local receipt = receipts[session]
    if receipt ~= nil then
        receipt.notified = true
    end
end

-- receipt(session) -> 回执表|nil：最近一次事务运行的明确回执（只读查询；窗口已清
-- 而回执保留——通知异常冒泡后 story 命令桥异常处理路径的读取时刻）。
function M.receipt(session)
    return receipts[session]
end

------------------------------------------------------------------
-- 窗口生命周期（transact:run 专用调用序：begin → snapshot → [提交] → cancel/notify）
------------------------------------------------------------------

-- begin(session)：进入提交段。置窗口（mode=commit）并把 session.listeners 暂换为
-- 采集器——此后被依赖能力经 session_state.publish 发出的事件按序缓冲、不即时送达。
-- 会话已有在途窗口 → fail("transact_reentry")（run 重入防护入口；本调用在任何写入
-- 前先查重入，重入方不产生任何部分状态、外层窗口不受影响）。
function M.begin(session)
    util.expect(util.is_table(session), "txn_gate.begin 需要会话状态表。")
    if windows[session] ~= nil then
        fail_reentry("transact:run 重入")
    end
    local saved = util.is_table(session.listeners) and session.listeners or {}
    local window = { mode = "commit", buffer = {}, saved_listeners = saved }
    session.listeners = { function(event, payload)
        window.buffer[#window.buffer + 1] =
            { event = event, payload = util.deepcopy(payload) }
    end }
    windows[session] = window
    receipts[session] = nil -- 每轮运行回执自此起算（陈旧回执不得跨运行误标恢复点）
end

-- snapshot(session)：内部准备——深拷贝 wallet/inventory 私有节（提交段回滚依据）。
function M.snapshot(session)
    util.expect(util.is_table(session), "txn_gate.snapshot 需要会话状态表。")
    local snap = {}
    for _, name in ipairs(SNAP_SECTIONS) do
        snap[name] = util.deepcopy(session_state.section_data(session, name))
    end
    return snap
end

-- restore(session, snapshot)：清-重填被快照节（恢复=以快照为准；在原节表对象内清空
-- 再逐键深拷贝回填，能力侧每次经 section_data 取节即读到恢复值，无别名残留）。
function M.restore(session, snapshot)
    util.expect(util.is_table(session), "txn_gate.restore 需要会话状态表。")
    util.expect(util.is_table(snapshot), "txn_gate.restore 需要快照表。")
    for name, saved in pairs(snapshot) do
        local section = session_state.section_data(session, name)
        for key in pairs(section) do
            section[key] = nil
        end
        for key, value in pairs(saved) do
            section[key] = util.deepcopy(value)
        end
    end
end

-- cancel(session, snapshot)：中止窗口——恢复真实监听器数组、丢弃缓冲事件、清窗口
-- （门闩复位）；snapshot 非 nil 时先按快照回滚状态（提交段内部错误路径：无部分
-- 状态残留）。预检段业务失败路径 snapshot 传 nil（本就零改动，无需回滚）。
function M.cancel(session, snapshot)
    util.expect(util.is_table(session), "txn_gate.cancel 需要会话状态表。")
    local window = windows[session]
    windows[session] = nil
    if window ~= nil then
        session.listeners = window.saved_listeners
    end
    if snapshot ~= nil then
        M.restore(session, snapshot)
    end
end

-- notify(session)：进入通知段——恢复真实监听器数组，按提交序（=缓冲序）送达全部
-- 缓冲事件；窗口保持登记（mode=notify）直至通知流结束，期间本会话变更操作/嵌套
-- run 被门闩拦截。首个监听器异常即中止通知流：无论成败窗口必清（异常复位），
-- 异常以原始值原样冒泡（不转译、不误报 blocked）。
function M.notify(session)
    util.expect(util.is_table(session), "txn_gate.notify 需要会话状态表。")
    local window = windows[session]
    util.expect(window ~= nil, "txn_gate.notify：会话无在途事务窗口（调用序缺陷）。")
    session.listeners = window.saved_listeners
    window.mode = "notify"
    local ok, err = pcall(function()
        for _, item in ipairs(window.buffer) do
            session_state.publish(session, item.event, item.payload)
        end
    end)
    windows[session] = nil -- 通知流结束（含异常路径）门闩复位（§3.5 异常路径必须复位）
    if not ok then
        error(err, 0) -- 原始异常值原样冒泡（携带原始值，不转译不包装）
    end
end

------------------------------------------------------------------
-- 变更守卫（wallet/inventory 变更操作 grant/spend/add/remove 入口调用）
------------------------------------------------------------------

-- check_mutation(session)：通知段（mode=notify）一律 fail("transact_reentry")——
-- 通知回调栈内禁止任何资源变更；提交段（mode=commit）放行——段内无监听器回调执行，
-- 宿主代码不可能在栈上，到达的变更必为事务自身提交调用；无窗口时 no-op（公开
-- wallet/inventory 单独使用零行为变化）。
function M.check_mutation(session)
    local window = windows[session]
    if window ~= nil and window.mode == "notify" then
        fail_reentry("通知段资源变更重入")
    end
end

return M
