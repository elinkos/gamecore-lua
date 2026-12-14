-- kernel/multi/world_events_story.lua -- 可选 world_events↔story 事件剧情联动桥
-- （独占新文件，2026-11-22）。合同：.zcode/world-events-story-contract.md。
--
-- 定位：把可选 world_events 能力发布的 "world_event_triggered"（world_events.lua:781-787，
-- 载荷形状冻结 {event_id,trigger,name,description,via_branch}）接到可选 story 能力——
-- 事件通知只入队不在回调抢跑剧情，宿主显式 drain 派发（busy 不抢/成功真实完成才确认
-- 移除/失败保留），确认账本持久化不得重复领奖。本模块零复制派发/确认/去重逻辑——
-- 派发全语义逐条 parity kernel/init.lua:349-380 与 kernel/multi/story_time_keys.lua:308-339
-- （同型桥先例），剧情执行单源 story handle（start/is_busy/is_segment_completed 黑盒三函数，
-- story.lua:516-523/580-589）；world_events/story 两能力源文件零改动零 require。
--
-- 与 story_time_keys 的两点关键差异（ask 要求）：
--   ① 去重键=事件发生实例唯一 id（event_id.."#"..序号），不按 event_id 吞多次真实
--     事件——同一事件 N 次发生产生 N 个实例各占队位（story_time_keys 同 key 去重会吞）。
--     序号来源：payload.instance_seq 显式在场用之（前向兼容，world_events v1 载荷无
--     此字段）；缺省用桥私有会话单调序号（节内 next_seq 持久化，只在真实入队时消耗）
--     ——payload 缺实例序号的最小策略（ask 指定），不改 world_events 源。
--   ② 待派发队列、挂起剧情↔事件实例关联（status="prompt" 条目）、失败条目与确认
--     账本全部持久化入档（story_time_keys 待处理队列仅内存不入档）——保存恢复
--     不丢不重，确认跨存档幂等（不得重复领奖）。不以坏档拒绝代替可恢复完成点：
--     failed/prompt 条目跨存档保留，恢复后 drain 续推。
--
-- 未知映射策略（显式）：mapping 未覆盖的事件不入队不联动，stats.unmapped 持久计数
-- 可观测；mapping 键∈事件池、值∈剧情段在 setup 期交叉校验（错误键/目标段不存在
-- → 装配期 invalid_argument）。
--
-- 有界性：单次 drain 派发预算 MAX_DRAIN_EVENTS=64（对齐 world_events.lua:153
-- MAX_CHAIN_EVENTS=64 与 kernel/expr 缺省 64 先例）——drain 进行中经剧情命令桥
-- 再入通知（world_events 重入守卫 world_events.lua:697-717 已限深度）入队的增长
-- 同被截断；挂起剧情推进栈内再 drain → story:start 被 story 推进门闩拒绝
-- （story.lua:474-491 story_reentry）→ 条目 failed 保留，空闲重试。
--
-- 通知异常一致状态：监听器先全量形状校验（零状态）后一次性提交（提交段全为
-- 普通表写，不可失败）——校验失败 invalid_argument 原样冒泡，桥零半态；已知限制
-- （合同 §8.1）：host 监听器注册先于能力监听器（game.lua:181-183），其在通知栈内
-- 抛错时桥监听器本轮不执行（通知未入队、序号未消耗，状态=「未收到通知」一致）。
--
-- 恢复后对账（2026-11-24 集成批 / 2026-11-25 归属修复批）：不以 story 的段级
-- is_segment_completed 做实例归属判据——该态永久粘滞（story.lua:585-589），无法区分
-- “本次派发造成的完成”与“此前历史完成”。改为【运行身份 + 本次运行完成事件】双证据
-- （ask ②+① 组合，仅用 story 公开面）：
--   · 运行身份 dispatch_run（正整数）：每次 story:start 之前自增写入并随条目入档，
--     是该实例“本运行”的唯一身份；start 被推进门闩 story_reentry 拒绝
--     （story.lua:474-491，进入机器之前即抛错）→ 撤回身份（该次派发未真正开始），
--     空闲后重新派发并取新身份；
--   · 本次运行完成证据 run_completed（true）：桥监听 story_state_changed 的
--     segment_completed（story.lua:452-456 完成发布点），只归属于“当前在途实例”
--     （segment_id 匹配且 dispatch_run 在场且尚未记录完成）；该事件只在本运行真的
--     执行到完成步时发布，因此它不可由历史完成冒充，也不再读 is_segment_completed。
-- 对账规则：failed/prompt 条目仅当 run_completed=true 时直接确认移除（dispatched=0），
-- 绝不 story:start 重跑已执行过段体的实例；run_completed 缺省的 failed 条目一律重新
-- 派发（含 story_reentry 拒绝的未开始派发、同段预先完成的第二实例）。因此：
--   · 段在派发前已完成（同段第二实例）→ 本次运行仍会执行段体并发布完成事件 → 计数 +1；
--   · 本实例运行中途失败（含完成通知抛错）→ 完成事件已由桥监听捕获（或宿主 resume
--     再次完成时捕获）→ 对账确认，不重跑；
--   · 宿主监听器先于桥监听器抛错使完成发布中断（§8.1）→ 条目保持 failed/prompt，
--     既不确认也不重派；下一次成功完成发布（典型=resume）归属并确认。
--
-- 存档（合同 §4）：私有节 "world_events_story" 恰四键 {next_seq, pending, confirmed,
-- stats}；pending 条目基础六键 {instance_id,event_id,seq,segment_id,status,error?}
-- + 可选派发标记键 dispatch_run（正整数；本实例派发运行身份）与 run_completed
-- （true；该运行身份实际观测到完成事件；须与 dispatch_run 同在）；
-- validate 逐条坏档消息（save_sections.lua:220-226 转 save_invalid），含 pending/confirmed
-- 实例不重叠、prompt 条目 ≤1（结构不变式）、event_id∈当前 mapping、segment_id∈
-- content.story_segments 交叉校验（story.lua:661-664 同径）；load_data 纯回填零事件
-- 零派发（先独立深拷贝快照防别名，兼容 save_sections 直调与 game.lua:267-285 包装
-- 两路径），重建内存去重集合（集合不入档）。
--
-- 硬约束（合同 §6）：require 白名单恰 {kernel.util, kernel.multi.session_state}——
-- world_events/story 经 ctx.capability 门面黑盒消费（requires={"world_events","story"}
-- 显式冻结，capability.lua:93-96 注册期缺依赖 unknown_capability，setup_order 依赖
-- 先行）；禁 require 其源文件与 story_machine/story_content/world_random/资源族；
-- 无动态执行/IO 通道；零专名；不写 state.output；模块级零可变共享状态（def/setup
-- 每次调用产新闭包组，无 kit 无跨会话耗材，def 实例可安全复用于多会话）；
-- 不默认订阅 clock/MUD 族事件（只订阅 world_event_triggered）；不扩世界事件效果。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "world_events_story"
local EVENT_NAME = "world_event_triggered"

-- drain 派发工作预算（单次 drain 允许的 story:start 派发尝试次数上限；含失败
-- 尝试——计数器按次自进）。对齐 world_events.lua:153 MAX_CHAIN_EVENTS=64 与
-- kernel/expr evaluator 缺省 64 的仓库先例。挂起对账确认（§3.5①纯账面）不计入。
-- drain 进行中监听器再入队的新条目同被本预算截断（重入有界；余量保留，
-- budget_reached=true，再次 drain 续推不饿死）。
local MAX_DRAIN_EVENTS = 64

-- 条目 status 白名单与 stats 键白名单（validate/load_data 用）。
local PENDING_STATUS = { queued = true, prompt = true, failed = true }
local STATS_KEYS = { received = true, enqueued = true, duplicate = true, unmapped = true }

-- 前向声明：setup 在 M.def 之后定义（def 返回的闭包捕获本局部，story.lua:110-111 先例）。
local setup

local M = {}

------------------------------------------------------------------
-- 数值判定（world_events.lua:130-139 同口径：util.is_integer 不排除 ±Inf——
-- math.floor(inf)==inf 恒真；NaN 由 floor 自反性恒假排除。next_seq/seq 为纯
-- 计数器（每通知 +1，物理不可达越界），不做 2^53 上限，对齐 world_events
-- total/action_seq 计数器例外口径）
------------------------------------------------------------------

local function is_nonneg_integer(v)
    return type(v) == "number" and v == v
        and v ~= math.huge and v ~= -math.huge
        and math.floor(v) == v and v >= 0
end

------------------------------------------------------------------
-- 内容交叉校验辅助（mud_story.lua:104-119 同径扫描；world_events 事件池 id 集）
------------------------------------------------------------------

-- 剧情段存在性：multi story 的 ctx.content.story_segments 为原始剧情文档
-- {version=1, segments=[…]}（段名在 seg.name），兼容 legacy name→segment 映射形状。
local function story_segment_exists(content, target)
    if type(content) ~= "table" or type(content.story_segments) ~= "table" then
        return false
    end
    local doc = content.story_segments
    local segments = type(doc.segments) == "table" and doc.segments or nil
    if segments ~= nil then
        for _, seg in ipairs(segments) do
            if type(seg) == "table" and seg.name == target then
                return true
            end
        end
        return false
    end
    return doc[target] ~= nil
end

-- 事件池已注册 id 集（world_events 内容包 {format,version,events={事件...}}；
-- 池缺失/空池 → 空集）。仅读 id 字段，不复制池。
local function world_event_ids(content)
    local ids = {}
    if type(content) == "table" and type(content.world_events) == "table" then
        local events = content.world_events.events
        if type(events) == "table" then
            for _, event in ipairs(events) do
                if type(event) == "table" and type(event.id) == "string" then
                    ids[event.id] = true
                end
            end
        end
    end
    return ids
end

------------------------------------------------------------------
-- def 工厂（合同 §2.1）：options 恰 {mapping}；requires={"world_events","story"}。
------------------------------------------------------------------

local DEF_OPT_KEYS = { mapping = true }

function M.def(options)
    if type(options) ~= "table" then
        util.fail("invalid_argument", "world_events_story.def 需要 options 表"
            .. "（必含 mapping 键），实际 " .. type(options) .. "。")
    end
    for key in pairs(options) do
        if not DEF_OPT_KEYS[key] then
            util.fail("invalid_argument", string.format(
                "world_events_story.def options 含未知键 %s（冻结键仅 mapping）。", tostring(key)))
        end
    end
    local mapping = options.mapping
    if type(mapping) ~= "table" then
        util.fail("invalid_argument", "world_events_story.def options.mapping 必须是表"
            .. "（event_id→剧情段映射；空表=被动桥），实际 " .. type(mapping) .. "。")
    end
    for event_id, segment_id in pairs(mapping) do
        if not util.is_nonempty_string(event_id) then
            util.fail("invalid_argument", "world_events_story.def options.mapping 的键"
                .. "（event_id）必须是非空字符串，实际 " .. tostring(event_id) .. "。")
        end
        if not util.is_nonempty_string(segment_id) then
            util.fail("invalid_argument", string.format(
                "world_events_story.def options.mapping[「%s」] 的值（剧情段名）必须是"
                    .. "非空字符串，实际 %s。", event_id, tostring(segment_id)))
        end
    end
    -- 深拷贝快照（story.lua:150 先例）：def 后宿主改原表不影响会话。
    local snapshot = util.deepcopy(mapping)
    return {
        name = CAP_NAME,
        version = 1,
        requires = { "world_events", "story" }, -- 显式冻结（合同 §2.1）
        setup = function(ctx)
            return setup(ctx, { mapping = snapshot })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "world_events_story setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "world_events_story setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "world_events_story setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- 依赖绑定（requires 保证 world_events/story 已完成 setup，capability.lua:128-175）；
    -- 黑盒消费，零 require 其源文件。
    local story = ctx.capability("story")
    local world_events = ctx.capability("world_events")
    util.expect(util.is_table(story), "world_events_story setup：story handle 应为表。")
    util.expect(util.is_table(world_events), "world_events_story setup：world_events handle 应为表。")

    -- mapping 内容交叉校验（def 期已查形状；此处对内容：键∈事件池、值∈剧情段；
    -- 任一违规装配期 fail invalid_argument，game 逆序 teardown，game.lua:186-199）。
    local mapping = opts.mapping
    local pool_ids = world_event_ids(ctx.content)
    for event_id, segment_id in pairs(mapping) do
        if not pool_ids[event_id] then
            util.fail("invalid_argument", string.format(
                "world_events_story mapping 键「%s」不是 world_events 内容包已注册事件 id。"
                    .. "（池缺失/空池时映射必须为空表）", event_id))
        end
        if not story_segment_exists(ctx.content, segment_id) then
            util.fail("invalid_argument", string.format(
                "world_events_story mapping[「%s」] 的目标剧情段「%s」不存在。", event_id, segment_id))
        end
    end

    -- 能力私有节（合同 §4 形状）：{ next_seq, pending, confirmed, stats }。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end
    section.next_seq = 0 -- 桥派发序号计数器（已消耗数；只在真实入队时 +1）
    section.pending = {} -- 待派发队列（入队序；含挂起/失败条目，§4）
    section.confirmed = {} -- 确认账本（确认序；不得重复领奖，§3.8）
    section.stats = { received = 0, enqueued = 0, duplicate = 0, unmapped = 0 }

    -- 内存去重集合（合同 §4：不入档，load_data 重建；跨保存恢复一致性的内存镜像）。
    local pending_set, confirmed_set = {}, {}

    local function section_of()
        return session_state.section_data(session, CAP_NAME)
    end

    ------------------------------------------------------------------
    -- 通知监听器（合同 §3.1-§3.4）：只入队，不在回调抢跑剧情。
    -- 先全量形状校验（零状态），后一次性提交（提交段全为普通表写，不可失败）。
    ------------------------------------------------------------------

    session_state.on_event(session, function(event, payload)
        -- 本次运行完成事件（归属修复批，ask ①）：story 完成段时发布
        -- story_state_changed {segment_completed=id}（story.lua:452-456）。只把该事件
        -- 记到“当前在途实例”名下（段匹配、运行身份 dispatch_run 在场、尚未记录完成）：
        -- 并发在途至多一个（story 单运行时 + busy 门闩），故恰好归属一个条目。
        -- 只写条目布尔标记，不确认不移除（确认仍由 drain/confirm 的统一闸门决定）。
        if event == "story_state_changed" then
            if type(payload) ~= "table" then
                return
            end
            local completed_segment = payload.segment_completed
            if not util.is_nonempty_string(completed_segment) then
                return
            end
            local sec_done = section_of()
            for _, item in ipairs(sec_done.pending) do
                if item.segment_id == completed_segment
                    and item.dispatch_run ~= nil
                    and item.run_completed ~= true then
                    item.run_completed = true -- 本次运行完成证据（可归因、随档持久化）
                    break
                end
            end
            return
        end
        if event ~= EVENT_NAME then
            return -- 只订阅 world_event_triggered 与 story 完成事件；clock/MUD 族零订阅（合同 §7）
        end
        -- ①形状校验（零状态；失败 invalid_argument 原样冒泡经 world_events publish
        --   → 触发调用方，桥零半态——合同 §3.4）。
        util.expect(util.is_table(payload), "world_events_story 收到 " .. EVENT_NAME
            .. " 载荷必须是表，实际 " .. type(payload) .. "。")
        local event_id = payload.event_id
        util.expect(util.is_nonempty_string(event_id), EVENT_NAME
            .. " 载荷 event_id 必须是非空字符串，实际 " .. tostring(event_id) .. "。")
        local explicit_seq = nil
        if payload.instance_seq ~= nil then
            util.expect(is_nonneg_integer(payload.instance_seq), EVENT_NAME
                .. " 载荷 instance_seq 必须是非负整数或 nil（前向兼容字段），实际 "
                .. tostring(payload.instance_seq) .. "。")
            explicit_seq = payload.instance_seq
        end
        local sec = section_of()
        -- ②收到计数（形状校验后；畸形载荷不计入）。
        sec.stats.received = sec.stats.received + 1
        -- ③未知映射策略（合同 §3.1③）：未映射事件不入队不联动，显式计数可观测。
        local segment_id = mapping[event_id]
        if segment_id == nil then
            sec.stats.unmapped = sec.stats.unmapped + 1
            return
        end
        -- ④实例化与去重（合同 §3.2/§3.3）：实例 id = event_id.."#"..序号；序号显式
        --   在场用之（零消耗），否则消耗桥单调序号；实例已在 pending/confirmed →
        --   duplicate 计数不入队（不按 event_id 吞多次真实事件——每次发生产生新序号）。
        local seq
        if explicit_seq ~= nil then
            seq = explicit_seq
        else
            seq = sec.next_seq + 1
        end
        local instance_id = event_id .. "#" .. tostring(seq)
        if pending_set[instance_id] or confirmed_set[instance_id] then
            sec.stats.duplicate = sec.stats.duplicate + 1
            return
        end
        -- ⑤提交（不可失败段）：桥序号只在真实入队时消耗。
        if explicit_seq == nil then
            sec.next_seq = seq
        end
        sec.pending[#sec.pending + 1] = {
            instance_id = instance_id,
            event_id = event_id,
            seq = seq,
            segment_id = segment_id,
            status = "queued",
        }
        pending_set[instance_id] = true
        sec.stats.enqueued = sec.stats.enqueued + 1
    end)

    ------------------------------------------------------------------
    -- 确认账本（合同 §3.8）：确认=实例 id 入 confirmed（确认序）+移出 pending
    -- +内存集合记账。幂等闸：已确认实例永不再确认（不得重复领奖）。
    ------------------------------------------------------------------

    local function confirm_at(sec, index, item)
        if confirmed_set[item.instance_id] then
            return false
        end
        confirmed_set[item.instance_id] = true
        sec.confirmed[#sec.confirmed + 1] = item.instance_id
        pending_set[item.instance_id] = nil
        table.remove(sec.pending, index)
        return true
    end

    ------------------------------------------------------------------
    -- 错误归一化（合同 §3.7）：持久化安全表——table 错误取 {code?, message}，
    -- 非表错误取 {message=tostring}；原值不改写语义（code/message 逐字保留）。
    ------------------------------------------------------------------

    local function normalize_error(err)
        if type(err) == "table" then
            return {
                code = util.is_nonempty_string(err.code) and err.code or nil,
                message = util.is_nonempty_string(err.message) and err.message
                    or tostring(err.message),
            }
        end
        return { message = tostring(err) }
    end

    ------------------------------------------------------------------
    -- handle（调用约定归一：冒号/点号均支持，story.lua:497-511 先例）
    ------------------------------------------------------------------

    local handle = {}

    -- 宿主显式排空（合同 §3.5；init.lua:349-380 / story_time_keys.lua:308-339 parity）。
    -- 返回 { ran, pending, dispatched, budget_reached }。
    function handle.drain()
        local sec = section_of()
        local ran = {}
        local dispatched = 0
        local budget_reached = false
        local i = 1
        while i <= #sec.pending do
            if dispatched >= MAX_DRAIN_EVENTS then
                budget_reached = true -- 预算即停：余量保留，再次 drain 续推（合同 §3.5）
                break
            end
            local item = sec.pending[i]
            if item.status == "prompt" then
                -- ①既往挂起条目对账（合同 §3.5①）：读“本次运行完成证据”（纯账面，不启动
                --   剧情，busy 亦可确认）；未观测到本次运行完成（引擎仍忙于该挂起剧情或
                --   宿主监听器中断了完成发布）→ 即停，保留本条及其后全部条目
                --   （FIFO 不乱序，story_time_keys.lua:333-335 同径）。
                --   归属判据=run_completed（完成事件只在挂起剧情真的完成时发布），不读
                --   段级 is_segment_completed（历史完成会粘滞冒充，§归属修复批）。
                if item.run_completed == true then
                    confirm_at(sec, i, item) -- 真实完成才确认（成功真实完成才确认/移除）
                    ran[#ran + 1] = {
                        instance_id = item.instance_id,
                        event_id = item.event_id,
                        seq = item.seq,
                        segment_id = item.segment_id,
                        status = "completed",
                        acknowledged = true,
                    }
                    -- i 不动（数组左移，下一条仍在 index i）
                else
                    break
                end
            else
                -- ②queued/failed：busy 不抢（init.lua:353-355 parity）；否则派发。
                -- 恢复后对账（归属修复批）：failed 条目只有在【本运行完成证据
                -- run_completed=true】时才直接确认移除（该实例本次派发真的执行到段完成
                -- 步，宿主 resume/rescue 亦可触发该发布），不再 story:start 重跑——
                -- 否则已提交资源命令会重复派发（集成验收 ⑤ 实证）。
                -- 无本次运行完成证据的 failed 条目一律重新派发：story_reentry 拒绝的
                -- 未开始派发、同段预先完成的第二实例都由此真实执行一遍（§3.2 实例不吞，
                -- 完成计数真实 +1）。判据不再包含段级 is_segment_completed。
                if item.status == "failed" and item.run_completed == true then
                    confirm_at(sec, i, item)
                    ran[#ran + 1] = {
                        instance_id = item.instance_id,
                        event_id = item.event_id,
                        seq = item.seq,
                        segment_id = item.segment_id,
                        status = "completed",
                        acknowledged = true,
                    }
                elseif story:is_busy() then
                    break
                else
                    dispatched = dispatched + 1
                    -- 运行身份（归属修复批）：每次真实派发尝试取新身份并清上轮证据，
                    -- 写在 story:start 之前随条目入档；该身份使“本实例这次运行”与历史
                    -- 完成/前后尝试可区分（ask ②）。story_reentry 拒绝时身份撤回。
                    item.dispatch_run = (item.dispatch_run or 0) + 1
                    item.run_completed = nil
                    local ok, outcome = pcall(story.start, story, item.segment_id)
                    if not ok then
                        -- 失败保留（init.lua:364-367 parity）：error 归一化持久化，可重试。
                        item.status = "failed"
                        item.error = normalize_error(outcome)
                        -- 推进门闩在进入剧情机器之前拒绝（story.lua:474-491）：本实例这次
                        -- 派发并未真正开始 → 撤回运行身份与完成证据，空闲后必须重新派发
                        -- （不得凭段完成状态吞实例）。
                        if type(outcome) == "table" and outcome.code == "story_reentry" then
                            item.dispatch_run = nil
                            item.run_completed = nil
                        end
                        ran[#ran + 1] = {
                            instance_id = item.instance_id,
                            event_id = item.event_id,
                            seq = item.seq,
                            segment_id = item.segment_id,
                            status = "failed",
                            error = item.error,
                        }
                        i = i + 1
                    elseif type(outcome) == "table" and outcome.status == "completed" then
                        -- 同步完成：确认+移除（真实完成才确认）。
                        confirm_at(sec, i, item)
                        ran[#ran + 1] = {
                            instance_id = item.instance_id,
                            event_id = item.event_id,
                            seq = item.seq,
                            segment_id = item.segment_id,
                            status = "completed",
                            acknowledged = true,
                        }
                    elseif type(outcome) == "table" and outcome.status == "prompt" then
                        -- 挂起：条目转 prompt（挂起剧情↔事件实例关联持久化，§4），
                        -- 提示交宿主回应；引擎已忙于该剧情 → 即停（story_time_keys.lua:333-335）。
                        -- 失败→挂起重试：error 仅 failed 条目可携带（§4.2 validate 强制），
                        -- 状态转 prompt 时必须清空，否则存读恢复被误判坏档（修复批 D2）。
                        item.status = "prompt"
                        item.error = nil
                        ran[#ran + 1] = {
                            instance_id = item.instance_id,
                            event_id = item.event_id,
                            seq = item.seq,
                            segment_id = item.segment_id,
                            status = "prompt",
                            prompt = outcome.prompt,
                        }
                        i = i + 1
                        break
                    else
                        -- 防御性：blocked/未知形状（is_busy 预检后不可达）——原状保留即停。
                        break
                    end
                end
            end
        end
        return {
            ran = ran,
            pending = #sec.pending,
            dispatched = dispatched,
            budget_reached = budget_reached,
        }
    end

    -- 显式确认（合同 §3.8；宿主回应完成挂起剧情后调用）。全闸：非空字符串入参 →
    -- 已确认 false（不得重复领奖）→ 不在 pending false（未知/已移除）→ 条目无本次
    -- 运行完成证据 false（保留；成功真实完成才确认，判据=run_completed，不读段级
    -- is_segment_completed）→ 确认移除 true。
    function handle.confirm(first, second)
        local instance_id = (first == handle) and second or first
        util.expect(util.is_nonempty_string(instance_id),
            "world_events_story confirm 需要非空字符串 instance_id，实际 "
                .. tostring(instance_id) .. "。")
        local sec = section_of()
        if confirmed_set[instance_id] then
            return false
        end
        for index, item in ipairs(sec.pending) do
            if item.instance_id == instance_id then
                if item.run_completed ~= true then
                    return false -- 无本实例运行完成证据：保留（零改动）
                end
                return confirm_at(sec, index, item)
            end
        end
        return false
    end

    -- 待派发队列只读视图（深拷贝；队列序）。
    function handle.pending_view()
        return util.deepcopy(section_of().pending)
    end

    -- 计数器只读视图（深拷贝；合同 §3.1 计数面）。
    function handle.stats()
        return util.deepcopy(section_of().stats)
    end

    ------------------------------------------------------------------
    -- 存档回调（save_sections 冻结机制自动调用；点/冒号调用均支持；合同 §4）
    ------------------------------------------------------------------

    -- 导出（合同 §4.1 恰四键；pending 按入队序、confirmed 按确认序——数组追加序
    -- 确定性，无 map 遍历）。save_sections.export 对返回值深拷贝（:127-131）。
    function handle.save_data()
        local sec = section_of()
        return {
            next_seq = sec.next_seq,
            pending = util.deepcopy(sec.pending),
            confirmed = util.deepcopy(sec.confirmed),
            stats = util.deepcopy(sec.stats),
        }
    end

    -- 存档校验（合同 §4.2 矩阵；逐条返回消息，save_sections.lua:220-226 转
    -- save_invalid）。content 形参缺席时退回 setup 闭包 content。零变异。
    function handle.validate(first, second, third)
        local data, content_arg
        if first == handle then
            data, content_arg = second, third
        else
            data, content_arg = first, second
        end
        if not util.is_table(data) then
            return string.format("world_events_story 存档 data 必须是表，实际 %s。", type(data))
        end
        for key in pairs(data) do
            if key ~= "next_seq" and key ~= "pending" and key ~= "confirmed" and key ~= "stats" then
                return "world_events_story 存档含未知键：" .. tostring(key) .. "。"
            end
        end
        if not is_nonneg_integer(data.next_seq) then
            return "world_events_story.next_seq 必须是非负整数，实际 "
                .. tostring(data.next_seq) .. "。"
        end
        local content_tbl = util.is_table(content_arg) and content_arg or ctx.content

        -- pending（不重：instance_id 队内唯一；不变式：至多一条 prompt）
        local pending = data.pending
        if not util.is_array(pending) then
            return string.format("world_events_story.pending 必须是数组，实际 %s。", type(pending))
        end
        local seen_pending = {}
        local prompt_count = 0
        for index, entry in ipairs(pending) do
            local where = string.format("world_events_story.pending[%d]", index)
            if not util.is_table(entry) then
                return string.format("%s 必须是表，实际 %s。", where, type(entry))
            end
            for key in pairs(entry) do
                if key ~= "instance_id" and key ~= "event_id" and key ~= "seq"
                    and key ~= "segment_id" and key ~= "status" and key ~= "error"
                    and key ~= "dispatch_run" and key ~= "run_completed" then
                    return string.format("%s 含未知键：%s。", where, tostring(key))
                end
            end
            if not util.is_nonempty_string(entry.instance_id) then
                return string.format("%s.instance_id 必须是非空字符串，实际 %s。",
                    where, tostring(entry.instance_id))
            end
            if seen_pending[entry.instance_id] then
                return string.format("world_events_story.pending 含重复实例：%s。",
                    entry.instance_id)
            end
            seen_pending[entry.instance_id] = true
            if not util.is_nonempty_string(entry.event_id) then
                return string.format("%s.event_id 必须是非空字符串，实际 %s。",
                    where, tostring(entry.event_id))
            end
            if mapping[entry.event_id] == nil then
                return string.format(
                    "%s.event_id「%s」不在当前 world_events_story mapping 中（跨映射恢复显式拒绝）。",
                    where, entry.event_id)
            end
            if not is_nonneg_integer(entry.seq) then
                return string.format("%s.seq 必须是非负整数，实际 %s。", where, tostring(entry.seq))
            end
            if not util.is_nonempty_string(entry.segment_id) then
                return string.format("%s.segment_id 必须是非空字符串，实际 %s。",
                    where, tostring(entry.segment_id))
            end
            if not story_segment_exists(content_tbl, entry.segment_id) then
                return string.format(
                    "%s.segment_id「%s」引用的剧情段在内容中不存在。", where, entry.segment_id)
            end
            if not PENDING_STATUS[entry.status] then
                return string.format(
                    "%s.status 必须是 queued/prompt/failed，实际 %s。",
                    where, tostring(entry.status))
            end
            if entry.status == "prompt" then
                prompt_count = prompt_count + 1
            end
            if entry.dispatch_run ~= nil
                and not (is_nonneg_integer(entry.dispatch_run) and entry.dispatch_run >= 1) then
                return string.format(
                    "%s.dispatch_run 若在场必须是正整数（本实例派发运行身份），实际 %s。",
                    where, tostring(entry.dispatch_run))
            end
            if entry.run_completed ~= nil and entry.run_completed ~= true then
                return string.format("%s.run_completed 若在场必须为 true，实际 %s。",
                    where, tostring(entry.run_completed))
            end
            if entry.run_completed == true and entry.dispatch_run == nil then
                return string.format(
                    "%s.run_completed 在场时必须有 dispatch_run（完成证据须可归因到本实例运行）。",
                    where)
            end
            if entry.status == "failed" then
                if type(entry.error) ~= "table" then
                    return string.format("%s.error 必须是表（failed 条目），实际 %s。",
                        where, type(entry.error))
                end
                if not util.is_nonempty_string(entry.error.message) then
                    return string.format("%s.error.message 必须是非空字符串，实际 %s。",
                        where, tostring(entry.error.message))
                end
                if entry.error.code ~= nil and not util.is_nonempty_string(entry.error.code) then
                    return string.format("%s.error.code 必须是非空字符串或 nil，实际 %s。",
                        where, tostring(entry.error.code))
                end
            elseif entry.error ~= nil then
                return string.format(
                    "%s.error 仅 failed 条目可携带，实际 status=%s。", where, tostring(entry.status))
            end
        end
        if prompt_count > 1 then
            return string.format(
                "world_events_story.pending 含 %d 个挂起条目（结构不变式：至多一个 prompt）。",
                prompt_count)
        end

        -- confirmed（不重：确认账本内唯一）
        local confirmed = data.confirmed
        if not util.is_array(confirmed) then
            return string.format("world_events_story.confirmed 必须是数组，实际 %s。",
                type(confirmed))
        end
        local seen_confirmed = {}
        for index, instance_id in ipairs(confirmed) do
            if not util.is_nonempty_string(instance_id) then
                return string.format(
                    "world_events_story.confirmed[%d] 必须是非空字符串，实际 %s。",
                    index, tostring(instance_id))
            end
            if seen_confirmed[instance_id] then
                return string.format("world_events_story.confirmed 含重复实例：%s。", instance_id)
            end
            seen_confirmed[instance_id] = true
        end

        -- pending ∩ confirmed = ∅（不重：同实例不可既待派发又已确认）
        for instance_id in pairs(seen_pending) do
            if seen_confirmed[instance_id] then
                return string.format(
                    "world_events_story.pending 与 confirmed 实例重叠：%s。", instance_id)
            end
        end

        -- stats（恰四键非负整数）
        local stats = data.stats
        if not util.is_table(stats) then
            return string.format("world_events_story.stats 必须是表，实际 %s。", type(stats))
        end
        for key in pairs(stats) do
            if not STATS_KEYS[key] then
                return "world_events_story.stats 含未知键：" .. tostring(key) .. "。"
            end
        end
        for _, key in ipairs({ "received", "enqueued", "duplicate", "unmapped" }) do
            if not is_nonneg_integer(stats[key]) then
                return string.format("world_events_story.stats.%s 必须是非负整数，实际 %s。",
                    key, tostring(stats[key]))
            end
        end
        return nil
    end

    -- 纯回填（合同 §3.9：零事件零派发零确认）：先独立深拷贝快照（防 save_sections
    -- 直调路径节/数据别名——game.lua:267-285 包装路径亦兼容），清节后逐字段回填，
    -- 再重建内存去重集合（集合不入档，§4）。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "world_events_story load_data 需要 state 表。")
        util.expect(util.is_table(data), "world_events_story load_data 需要 data 表。")
        local snapshot = util.deepcopy(data)
        util.expect(is_nonneg_integer(snapshot.next_seq),
            "world_events_story load_data：data.next_seq 必须是非负整数，实际 "
                .. tostring(snapshot.next_seq) .. "。")
        util.expect(util.is_array(snapshot.pending),
            "world_events_story load_data：data.pending 必须是数组，实际 "
                .. type(snapshot.pending) .. "。")
        util.expect(util.is_array(snapshot.confirmed),
            "world_events_story load_data：data.confirmed 必须是数组，实际 "
                .. type(snapshot.confirmed) .. "。")
        util.expect(util.is_table(snapshot.stats),
            "world_events_story load_data：data.stats 必须是表，实际 "
                .. type(snapshot.stats) .. "。")
        local current = session_state.section_data(st, CAP_NAME)
        for key in pairs(current) do
            current[key] = nil
        end
        current.next_seq = snapshot.next_seq
        current.pending = snapshot.pending
        current.confirmed = snapshot.confirmed
        current.stats = snapshot.stats
        -- 重建内存去重集合（合同 §3.3；跨保存恢复不丢不重的内存镜像）。
        pending_set = {}
        confirmed_set = {}
        for _, entry in ipairs(current.pending) do
            pending_set[entry.instance_id] = true
        end
        for _, instance_id in ipairs(current.confirmed) do
            confirmed_set[instance_id] = true
        end
    end

    return handle
end

return M
