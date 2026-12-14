-- kernel/multi/story_time_keys.lua -- 可选限时剧情组合桥（独占新文件，2026-11-22）。
-- 合同：.zcode/optional-time-contract.md §8（最终集成者串行范围）。
--
-- 定位：把可选 time_keys 能力接到可选 story 能力的宿主扩展端口（story.def
-- options.predicates/commands 冻结面，story.lua:113-116/175-236 装载、story.lua:385-451
-- 运行期端口）上——限时查询条件进 when（has_time_key/not_has_time_key），写键效果进
-- 命令（set_time_key/clear_time_key），清扫/排空/确认经桥 handle（宿主显式 drain）。
-- 本模块零复制清扫/确认/排空逻辑、零自有键存储——time_keys 语义单源其能力 handle
-- （对齐 kernel/time_keys.lua），排空逐条 parity kernel/init.lua:349-380。story/clock/
-- time_keys 能力源文件零改动、零 require（黑盒依赖合同冻结签名）。
--
-- 装配（合同 §8.1，范式=story_resources.lua:1-15/315-356）：宿主先 wire() 产 kit，
-- kit.predicates/kit.commands 传入 story.def（story.def 对表深拷贝、函数引用保留——
-- util.lua:51-60，闭包经 kit 表惰性解析跨拷贝存活），桥 def{kit=kit} 排注册数组末位
-- （requires={"story","time_keys"}，clock 经 time_keys 传递；注册期缺依赖即
-- unknown_capability，capability.lua:93-96）。kit 是一次会话装配的耗材：绑定第二会话
-- → setup fail invalid_argument（双会话隔离守卫，story_resources.lua:369-384 先例）。
--
-- 注入词表（合同 §8.2，story_engine.lua parity）：
--   谓词（严格 boolean）：has_time_key(key)/not_has_time_key(key)，arity 冻结 1，
--     直接委托 time_keys handle has()（story_engine.lua:52-53 parity；坏 key 由
--     check_key invalid_argument 原样冒泡，与 legacy 同径）。
--   命令：set_time_key{arity={2,3}}——args={key,limit_days,target?}；target=args[3] or
--     ""（story_engine.lua:74 parity），非空串时 ctx.content.story_segments[target]
--     必须存在否则 invalid_argument（:76-80 parity）；通过后 time_keys set 并
--     【无条件】发布 "story_state_changed" {time_key=key,set=true}（:81-84 parity）。
--     clear_time_key{arity={1,1}}——remove 成功才发布 {time_key,set=false}（:85-89
--     parity）；不存在无事件不报错。两命令【不设 receipt 钩子】（合同 §8.2）：同 key
--     整体替换/存在才删均为幂等，恢复期重执行安全（story.lua:50-62 的"未提交→重执行"
--     缺省路径），与提交回执机制天然兼容；事务/资源类命令的回执面（applied_command）
--     不受桥影响。
--
-- 桥 handle（宿主排空入口，合同 §8.3，init.lua parity）：
--   check_expired()  清扫（time_keys:check_expired）+按序入队+同 key 去重（init.lua:
--                    55-64/:339-341 parity），返回本次过期报告（不启动故事）。
--   drain()          先收集；循环：story:is_busy()→不抢即停（init.lua:353-355 对应
--                    story.lua:580-583）；按序 story:start(target)（story.lua:516-523）
--                    →completed→acknowledge（真实完成才确认，init.lua:368-370 parity）
--                    →prompt/blocked→键保留、ran 记录并停（:372-375 parity）→start 抛
--                    错→status="failed"、键保留（:364-367 parity）；返回
--                    {ran=...,pending=...}。挂起剧情由宿主回应完成后显式 acknowledge
--                    ——按真实完成状态确认，而非只看 start 成功。
--   acknowledge(expired) 透传 time_keys:acknowledge（init.lua:385-387 parity；三元组：
--                    key 存在+target 逐字节+deadline 四字段全等）。
--   事件与读档（合同 §8.4）：桥订阅 "clock_changed" 只清扫入队，禁自动排空（init.lua:
--   66-71 parity）；setup 期不做初始清扫（restore 回填在 setup 后且 load_data 零事件，
--   §7.6）——读档后的首次清扫由宿主首个 drain/check_expired 的前置收集实现。待处理
--   队列仅在桥 handle 内存（闭包），不入档（对齐 legacy _pending_timed 非持久）。
--
-- 存档（合同 §8.4/§8.5，范式=story_resources.lua:401-447）：桥无状态，节
-- "story_time_keys" 恒空——save_data→{} / validate 拒非空表 / load_data 清-重填；
-- 键在 time_keys 节、时钟在 clock 节、游标在 story 节，桥不转存不过桥。
--
-- 硬约束（合同 §7）：require 白名单恰 {kernel.util, kernel.multi.session_state}——
-- 仍禁 legacy 十模块与 clock/time_keys/story 源文件；无动态执行/IO 通道；零专名；
-- 不写 state.output；模块级零可变共享状态（wire/def 每次调用产新闭包组）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "story_time_keys"

-- 前向声明：setup 在 M.def 之后定义（def 返回的闭包捕获本局部，story.lua:110-111 先例）。
local setup

local M = {}

------------------------------------------------------------------
-- kit 惰性解析（story_resources.lua:90-98 先例）：闭包捕获 kit 表本体，桥 setup 绑定
-- __impl/__session。story.def 对 predicates/commands 深拷贝只复制表结构，函数引用
-- 原样穿越——拷贝后的注册表与原 kit 共享同一批闭包，绑定后全部就绪。
------------------------------------------------------------------

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "story_time_keys 桥尚未绑定会话：%s 被调时 kit 未传入 story_time_keys.def"
                .. "（或桥未完成 setup）。", what))
    end
    return impl
end

------------------------------------------------------------------
-- 目标段存在性（合同 §8.2，story_engine.lua:76-80 parity 的 multi 必要适配，
-- OPTIONAL-TIME-HANDOFF.md §A 已记录）：multi story 的 ctx.content.story_segments
-- 为原始剧情文档 {version=1, segments=[…]}（段名在 seg.name；name→segment 装载
-- 注册表在 story 能力 setup 内部、不经 handle 外露）——按段名扫描文档数组判存在，
-- 语义等价 legacy 的 content.story_segments[target] 直查（legacy 形状为 name→segment
-- 映射，同函数兼容直查形态）。
------------------------------------------------------------------

local function segment_exists(content, target)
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
    return doc[target] ~= nil -- legacy content_loader 形状（name→segment 映射）兼容
end

------------------------------------------------------------------
-- wire 工厂（合同 §8.1）：产 kit（story.def 注入词表；本批无 options）。
------------------------------------------------------------------

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true
        or not util.is_table(kit.predicates) or not util.is_table(kit.commands) then
        util.fail("invalid_argument",
            "story_time_keys.def options.kit 必须是 story_time_keys.wire 的产物表。")
    end
end

function M.wire(opts)
    if opts ~= nil and (type(opts) ~= "table" or next(opts) ~= nil) then
        util.fail("invalid_argument",
            "story_time_keys.wire opts 仅接受 nil 或空表（本批不支持任何配置）。")
    end

    -- kit：闭包组捕获 kit 本体（惰性解析 __impl）；wire/def 每次调用产新闭包组，
    -- 模块级零可变共享状态（合同 §7）。
    local kit = { __wire = true, __session = nil, __impl = nil }

    kit.predicates = {
        has_time_key = {
            arity = 1,
            fn = function(args)
                local impl = impl_of(kit, "谓词 has_time_key")
                -- 严格 boolean（story_engine.lua:52-53 parity）：has() 返回 true/false。
                return impl.time_keys:has(args[1])
            end,
        },
        not_has_time_key = {
            arity = 1,
            fn = function(args)
                local impl = impl_of(kit, "谓词 not_has_time_key")
                return not impl.time_keys:has(args[1])
            end,
        },
    }

    kit.commands = {
        set_time_key = {
            arity = { 2, 3 },
            fn = function(args)
                local impl = impl_of(kit, "命令 set_time_key")
                -- target 缺省空串（story_engine.lua:74 parity）；非空串时目标段必须
                -- 存在（命令层职责，模型层不校验，:76-80 parity）——失败即故事运行
                -- 中断、不写键。
                local target = args[3] or ""
                if target ~= "" and not segment_exists(impl.content, target) then
                    util.fail("invalid_argument", string.format(
                        "set_time_key 的目标剧情段「%s」不存在。", tostring(target)))
                end
                -- 写键（同 key 整体替换；set 自身不发事件）后【无条件】发布
                -- （story_engine.lua:81-84 parity）；期限清扫由宿主驱动，命令收尾
                -- 不夹带 check_expired（timekeys-contract §0.7）。
                impl.time_keys:set(args[1], args[2], target)
                session_state.publish(impl.session, "story_state_changed",
                    { time_key = args[1], set = true })
            end,
        },
        clear_time_key = {
            arity = { 1, 1 },
            fn = function(args)
                local impl = impl_of(kit, "命令 clear_time_key")
                -- 存在且删除才发事件；不存在无事件、不报错（story_engine.lua:85-89 parity）。
                if impl.time_keys:remove(args[1]) then
                    session_state.publish(impl.session, "story_state_changed",
                        { time_key = args[1], set = false })
                end
            end,
        },
    }

    return kit
end

------------------------------------------------------------------
-- def 工厂（合同 §8.1）：opts{kit=wire 产物|nil}；requires={"story","time_keys"}。
------------------------------------------------------------------

local DEF_OPT_KEYS = { kit = true }

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "story_time_keys.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "story_time_keys.def options 含未知键 %s（冻结键仅 kit）。", tostring(key)))
            end
        end
        if opts.kit ~= nil then
            check_kit(opts.kit)
            kit = opts.kit
        end
    end

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "story", "time_keys" }, -- story 显式；clock 经 time_keys 传递（§8.1）
        setup = function(ctx)
            return setup(ctx, { kit = kit })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle（合同 §8.3/§8.4）：绑定 kit + 无状态节 + 清扫排空面
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "story_time_keys setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "story_time_keys setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "story_time_keys setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- kit 绑定（合同 §8.1 耗材守卫，story_resources.lua:369-384 先例）：一次会话装配
    -- 一只 kit；复用 → invalid_argument（双会话隔离守卫）。
    local kit = opts.kit
    if kit ~= nil then
        if kit.__session ~= nil then
            util.fail("invalid_argument",
                "story_time_keys kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话"
                    .. "装配的耗材；restore 请重新 wire）。")
        end
        kit.__session = session
        kit.__impl = {
            story = ctx.capability("story"),
            time_keys = ctx.capability("time_keys"),
            content = ctx.content,
            session = session,
        }
    end

    -- 能力 handle（requires 保证 story/time_keys 已完成 setup，capability.lua:128-175）。
    local story = ctx.capability("story")
    local time_keys = ctx.capability("time_keys")

    -- 桥无状态（story_resources.lua:401-447 范式）：setup 清节即幂等，存档节最小化为空表。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    ------------------------------------------------------------------
    -- 待处理队列（合同 §8.4）：仅桥 handle 内存（闭包），不入档（对齐 legacy
    -- _pending_timed 非持久）。清扫+按序入队+同 key 去重（init.lua:55-64 parity）。
    ------------------------------------------------------------------

    local pending, pending_set = {}, {}

    local function collect()
        local expired = time_keys:check_expired()
        for _, entry in ipairs(expired) do
            if not pending_set[entry.key] then
                pending_set[entry.key] = true
                pending[#pending + 1] = entry
            end
        end
        return expired
    end

    -- 订阅 "clock_changed" 只清扫入队，禁自动排空（init.lua:66-71 parity；合同 §6.3/
    -- §8.4：不强行自动抢剧情，排空由宿主显式 drain）。setup 期不做初始清扫：
    -- restore 回填在 setup 后（game.lua:260-288）且 load_data 零事件（§7.6），读档后
    -- 的首次清扫由宿主首个 drain/check_expired 的前置收集实现（drain 首步即 collect，
    -- init.lua:350 parity）。
    session_state.on_event(session, function(event, _payload)
        if event == "clock_changed" then
            collect()
        end
    end)

    ------------------------------------------------------------------
    -- handle（调用约定归一：冒号/点号均支持，story.lua:497-511 先例）
    ------------------------------------------------------------------

    local handle = {}

    -- 宿主 API（init.lua:339-341 parity）：清扫无目标键、把有目标条目按序并入待处理
    -- 队列，返回本次过期报告（{key,target_story_id,deadline_at} 数组，先 deadline
    -- 总时辰数再 key 字节序）。不启动故事。
    function handle.check_expired()
        return collect()
    end

    -- 排空待处理限时剧情（init.lua:349-380 逐条 parity；宿主显式触发）。按序启动
    -- 故事段（story:start 语义）：同步完成 → acknowledge（真实完成才确认）；挂起在
    -- 提示 → 保留键、交宿主回应（不自动抢答）；执行失败 → status="failed"、键保留
    -- （下次 clock_changed/drain 重新清扫返回即可重试）；忙 → 不抢当前剧情立即停止。
    -- 返回 { ran=..., pending=... }。
    function handle.drain()
        collect() -- 首步即收集（init.lua:350 parity；读档后的首次清扫由此实现）
        local ran = {}
        while #pending > 0 do
            if story:is_busy() then
                break -- 忙：不抢当前剧情，剩余条目留待下次排空（init.lua:353-355 parity）
            end
            local expired = table.remove(pending, 1)
            pending_set[expired.key] = nil
            local item = {
                key = expired.key,
                target_story_id = expired.target_story_id,
                expired = expired, -- 宿主回应完挂起剧情后传回 acknowledge（init.lua:361 parity）
                acknowledged = false,
            }
            local ok, outcome = pcall(story.start, story, expired.target_story_id)
            if not ok then
                item.status = "failed" -- 故事执行中断；键保留（init.lua:364-367 parity）
                item.error = outcome
            elseif outcome.status == "completed" then
                item.status = "completed"
                item.acknowledged = time_keys:acknowledge(expired) -- 成功才确认（:368-370 parity）
            else
                item.status = outcome.status -- "prompt"（挂起等待宿主回应）或 "blocked"
                item.prompt = outcome.prompt
                ran[#ran + 1] = item
                break -- 引擎已忙于该剧情，停止排空（键保留；init.lua:372-375 parity）
            end
            ran[#ran + 1] = item
        end
        return { ran = ran, pending = #pending }
    end

    -- 确认一条过期条目（init.lua:385-387 parity）：透传 time_keys 三元组确认（key
    -- 存在 + target 逐字节相等 + deadline_at 四字段全等）。expired 为 check_expired/
    -- drain 返回的条目表；限时剧情挂起在提示时，宿主回应完成剧情后调用本方法确认
    -- （成功才删键）。重设同 key 新期限后旧确认失效（time_keys.lua:167 语义）。
    function handle.acknowledge(first, second)
        local expired = (first == handle) and second or first
        return time_keys:acknowledge(expired)
    end

    ------------------------------------------------------------------
    -- 存档回调（save_sections 冻结机制自动调用；点/冒号调用均支持；无状态节）
    ------------------------------------------------------------------

    -- 恒空表（待处理队列不入档；save_sections.lua:127 dot 调用传 state）。
    function handle.save_data()
        return {}
    end

    -- 非表 / 非空表 → 坏档消息（含实际键数）；空表通过（返回 nil）。
    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("story_time_keys 存档 data 必须是表，实际 %s。", type(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "story_time_keys 存档 data 必须为空表（待处理队列不入档），实际 data 含 %d 个键。",
                count)
        end
        return nil
    end

    -- 清-重填私有节（深拷贝逐键，story_resources.lua:432-446 先例）；节应经 validate
    -- 保证为空表，此处不做重复坏档拦截（合同 §8.4）。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "story_time_keys load_data 需要 state 表。")
        util.expect(util.is_table(data), "story_time_keys load_data 需要 data 表。")
        local current = session_state.section_data(st, CAP_NAME)
        for key in pairs(current) do
            current[key] = nil
        end
        for key, value in pairs(data) do
            current[key] = util.deepcopy(value)
        end
    end

    return handle
end

return M
