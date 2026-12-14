-- kernel/multi/mud_story.lua -- 可选 mud↔story 组合桥（独占新文件，2026-11-22）。
-- 合同：.zcode/optional-mud-contract.md §4.4（任务 D，可并行）+ §4.4 v2 修订
-- （2026-11-22 第二批：组合会话旗标一致性——OPTIONAL-MUD-HANDOFF.md 修订节）。
--
-- 定位：把可选 story 能力接到 mud 机器的 story 端口（mud_machine §4.1）上——flow 启动
-- 全语义（mud_engine.lua:440-457 parity：blocked→blocked 结果、res.story 字段、
-- story_prompt 发布、completed 行）+ 组合会话旗标共享根链接（v2，双向一致）。本模块
-- 零复制剧情执行逻辑、零自有旗标存储——flow_start 委托 story handle start
-- （story.lua:516-523 parity，busy→blocked story_busy），segment_exists 按段名扫描
-- story 文档（story_time_keys.lua:66-91 同径）。
--
-- 旗标一致性契约 v2（替换 v1 的 story→mud 单向事件镜像监听器）：
--   * 纯 mud / 纯 story（未组合本桥）：各自节内旗标私有自持，行为零变（各自 def 不改）。
--   * 显式组合（本桥 setup 完成，requires={"mud","story"} 保证 mud/story 先行 setup）：
--     把 mud 节 flags 与 story 节 variables 链接为同一张共享根表（story 节为根——旗标
--     语义所有者：效果名即 set_story_flag/clear_story_flag；legacy 单根
--     state.story.variables:92-104 同构，C# MudActionRuleService.HasStoryFlag 同根读）。
--     任何一侧经公开面写/清（story set_flag/clear_flag 命令 story.lua:411-426、mud
--     set_story_flag/clear_story_flag 效果与 flags 端口 set/clear mud.lua:277-295），
--     另一侧即时可见——story pred/表达式（读 senv.variables==section.variables）与
--     mud 条件/视图/执行（读 ports.flags.has==section.flags）跨入口双向一致。
--   * 事件面零参与：桥不监听、不发布。源侧发布行为零变（story_state_changed {flag,set}
--     恰一次由源发布，story.lua §9 / mud.lua §9 形状不动）→ 零递归、零回声、零重复
--     通知；宿主监听器异常（无论注册先后，game.lua build_session 先登记 options.
--     listeners）与同步回调栈内重入均不可能造成半同步——旗标写发生在发布前、两侧
--     共享同一张表，异常只中断通知不中断状态。
--   * 语义区分保持：story 侧谓词/when 严格 boolean true（story.lua:26-28/354-360），
--     mud 侧条件经适配器 flags.has 读节内 boolean（合同 §4.1「宽松语义归适配器」，
--     multi 节校验恒 boolean true——两读点代码路径不动）；共享根只存 boolean true
--     （两侧存档校验 story.lua:643-649 / mud.lua:492-497 冻结），非 boolean 宿主只读
--     基础变量走 story variables 表达式通道不进旗标根。
--   * 恢复（回填拓扑序，save_sections.lua:236-256：桥 requires mud+story → 桥 load_data
--     最后执行，mud/story 节已整节替换）：桥 load_data 做并集对账后重建链接——两侧键集
--     取并集（值恒 boolean true，无真冲突），mud 独有键=旧单向档（v1 期 mud 置旗标
--     story 不可见）遗留的镜像缺失，并入 story 根而非丢弃；story 独有键补进 mud 侧。
--     矛盾档策略=确定来源不静默丢状态（来源=story 语义所有者 + 并集，不拒绝——拒绝会
--     搁浅 v1 期合法组合存档）；同档一致档恢复后两侧一致；恢复零事件（session_state.
--     lua:25-29 同步直调，无事件重放——不存在旧事件覆盖新状态）。
--
-- 装配（范式=story_resources.lua:1-15/315-356）：宿主先 wire() 产 kit，kit 传入
-- mud.def（options.story_kit，表深拷贝快照、函数引用保留——util.lua:51-60，闭包经
-- kit 表惰性解析跨拷贝存活）与 mud_story.def{kit=kit}（排注册数组末位，
-- requires={"mud","story"}，注册期缺依赖 unknown_capability，capability.lua:93-96）。
-- kit 是一次会话装配的耗材：绑定第二会话 → setup fail invalid_argument（双会话隔离
-- 守卫，story_resources.lua:369-384 先例）。restore 请重新 wire。
--
-- 存档（范式=story_resources.lua:401-447）：桥无状态，节 "mud_story" 恒空——
-- save_data→{} / validate 拒非空表 / load_data 清-重填；旗标在 mud 节（mud 侧持久化）
-- 与 story 节（story 侧持久化）——共享根两侧 save_data 各自 deepcopy 出两份相同独立
-- 副本（record 自持，game.lua:267-282 断别名），桥不转存不过桥。
--
-- 硬约束（合同 §7 十键守卫）：require 白名单恰 {kernel.util, kernel.multi.session_state}
-- ——仍禁 legacy 十模块与 story/mud 源文件；无动态执行/IO 通道；零专名；不写
-- state.output；模块级零可变共享状态（wire/def 每次调用产新闭包组）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "mud_story"

-- 前向声明：setup 在 M.def 之后定义（def 返回的闭包捕获本局部，story.lua:110-111 先例）。
local setup

local M = {}

------------------------------------------------------------------
-- kit 惰性解析（story_resources.lua:90-98 先例）：闭包捕获 kit 表本体，桥 setup 绑定
-- __impl/__session。mud.def 对 story_kit 深拷贝只复制表结构，函数引用原样穿越——
-- 拷贝后的端口表与原 kit 共享同一批闭包，绑定后全部就绪。
------------------------------------------------------------------

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "mud_story 桥尚未绑定会话：%s 被调时 kit 未传入 mud_story.def"
                .. "（或桥未完成 setup）。", what))
    end
    return impl
end

------------------------------------------------------------------
-- 结果构造（mud_engine.lua:97-118 blocked 同形：机器把 failure_result 原样返回）
------------------------------------------------------------------

local function blocked(code, message)
    return {
        success = false,
        outcome = "blocked",
        message = message,
        lines = { message },
        code = code,
    }
end

------------------------------------------------------------------
-- 目标段存在性（story_time_keys.lua:66-91 同径）：multi story 的
-- ctx.content.story_segments 为原始剧情文档 {version=1, segments=[…]}（段名在
-- seg.name；name→segment 装载注册表在 story 能力 setup 内部、不经 handle 外露）
-- ——按段名扫描文档数组判存在，语义等价 legacy 的 content.story_segments[target]
-- 直查（legacy 形状为 name→segment 映射，同函数兼容直查形态）。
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
    return doc[target] ~= nil
end

------------------------------------------------------------------
-- 旗标共享根链接（契约 v2 核心）：取 mud/story 两节，把 mud 节 flags 重指向 story 节
-- variables（story 节为根）。链接前做防御并集（正常路径两侧皆空——各自 setup 刚清节
-- story.lua:321-328 / mud.lua:248-256；非空仅见于非常规装配，取并集不丢键）。
-- 闭包每次现取节（story.lua:474-476 / mud.lua:278-294），节内子表重指向即时生效；
-- 后续 restore 整节替换后由桥 load_data 重建（本文件 load_data）。
------------------------------------------------------------------

local function link_flag_root(session)
    local mud_section = session_state.section_data(session, "mud")
    local story_section = session_state.section_data(session, "story")
    util.expect(util.is_table(mud_section.flags),
        "mud_story 链接旗标根：mud 节 flags 应已由 mud 能力 setup 初始化。")
    util.expect(util.is_table(story_section.variables),
        "mud_story 链接旗标根：story 节 variables 应已由 story 能力 setup 初始化。")
    -- 防御并集：mud 节独有键并入 story 根（不丢键；值恒 boolean true）。
    for name, value in pairs(mud_section.flags) do
        if story_section.variables[name] == nil then
            story_section.variables[name] = value
        end
    end
    mud_section.flags = story_section.variables
end

------------------------------------------------------------------
-- wire 工厂（合同 §4.4）：产 kit（story 端口三函数）。
------------------------------------------------------------------

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__kind ~= CAP_NAME
        or not util.is_table(kit.story_port)
        or type(kit.story_port.is_busy) ~= "function"
        or type(kit.story_port.segment_exists) ~= "function"
        or type(kit.story_port.flow_start) ~= "function" then
        util.fail("invalid_argument",
            "mud_story.def options.kit 必须是 mud_story.wire 的产物表。")
    end
end
M.check_kit = check_kit

function M.wire(opts)
    if opts ~= nil and (type(opts) ~= "table" or next(opts) ~= nil) then
        util.fail("invalid_argument",
            "mud_story.wire opts 仅接受 nil 或空表（本批不支持任何配置）。")
    end

    -- kit：闭包组捕获 kit 本体（惰性解析 __impl）；wire/def 每次调用产新闭包组，
    -- 模块级零可变共享状态（合同 §7）。
    local kit = { __wire = true, __kind = CAP_NAME, __session = nil, __impl = nil }

    -- story 端口（mud_machine §4.1 形状）：flow_start 实现 mud_engine.lua:440-457
    -- 全部语义（blocked→blocked 结果、res.story 字段、story_prompt 发布、completed 行）。
    kit.story_port = {
        is_busy = function()
            local impl = impl_of(kit, "story 端口 is_busy")
            return impl.story:is_busy()
        end,
        segment_exists = function(segment_id)
            local impl = impl_of(kit, "story 端口 segment_exists")
            return segment_exists(impl.content, segment_id)
        end,
        flow_start = function(flow, res)
            local impl = impl_of(kit, "story 端口 flow_start")
            local outcome = impl.story:start(flow.target_id)
            if outcome.status == "blocked" then
                return blocked(outcome.code or "story_busy", "剧情已在进行中。")
            end
            res.story = {
                segment_id = flow.target_id,
                status = outcome.status,
                prompt = outcome.prompt,
            }
            if outcome.prompt then
                session_state.publish(impl.session, "story_prompt", { prompt = outcome.prompt })
            end
            if outcome.status == "completed" then
                res.lines[#res.lines + 1] = string.format("剧情完成：%s", flow.target_id)
            end
            return nil
        end,
    }

    return kit
end

------------------------------------------------------------------
-- def 工厂（合同 §4.4）：opts{kit=wire 产物}；requires={"mud","story"}。
------------------------------------------------------------------

local DEF_OPT_KEYS = { kit = true }

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "mud_story.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "mud_story.def options 含未知键 %s（冻结键仅 kit）。", tostring(key)))
            end
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if kit == nil then
        util.fail("invalid_argument",
            "mud_story.def options.kit 必须是 mud_story.wire 的产物表（缺 kit）。")
    end
    check_kit(kit)

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "mud", "story" },
        setup = function(ctx)
            return setup(ctx, { kit = kit })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle：绑定 kit + 旗标共享根链接 + 无状态节
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "mud_story setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "mud_story setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "mud_story setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- kit 绑定（合同 §4.4）：一次会话装配一只 kit；复用 → invalid_argument（双会话
    -- 隔离守卫，story_resources.lua:369-384 先例）。
    local kit = opts.kit
    if kit.__session ~= nil then
        util.fail("invalid_argument",
            "mud_story kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话装配的"
                .. "耗材；restore 请重新 wire）。")
    end
    kit.__session = session
    kit.__impl = {
        story = ctx.capability("story"),
        content = ctx.content,
        session = session,
    }

    -- 组合旗标共享根链接（契约 v2，替换 v1 的 story→mud 单向事件镜像监听器——
    -- 事件面零参与：不监听不发布，源侧 story_state_changed 发布行为零变）。
    link_flag_root(session)

    -- 桥无状态（范式=story_resources.lua:386-390）：setup 清节即幂等，存档节最小化。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- handle：零业务 API（查询面经 kit.story_port、效果面经 story handle），仅存档回调。
    local handle = {}

    function handle.save_data()
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("mud_story 存档 data 必须是表，实际 %s。", tostring(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "mud_story 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。", count)
        end
        return nil
    end

    -- 恢复对账（契约 v2）：save_sections 整节替换 + 回填拓扑序（桥 requires mud+story
    -- → 桥 load_data 最后执行，mud/story 节均已替换为存档深拷贝）后到达此处：
    -- ① 桥自身无状态节清-重填（范式=story_resources.lua:401-447）；② 两侧旗标并集
    -- 对账（矛盾档=旧单向档遗留镜像缺失，取并集不丢键；来源=story 语义所有者）；③
    -- 重建共享根链接（整节替换已切断 setup 期链接）。零发布零事件（无事件重放，
    -- 不存在恢复旧事件覆盖新状态；mud/story load_data 亦零发布——save_sections.lua
    -- 回填期无事件通道触达）。
    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "mud_story load_data 需要 state 表。")
        util.expect(util.is_table(data), "mud_story load_data 需要 data 表。")
        local current = session_state.section_data(st, CAP_NAME)
        for key in pairs(current) do
            current[key] = nil
        end
        for key, value in pairs(data) do
            current[key] = util.deepcopy(value)
        end
        -- 两侧并集对账 + 重建链接（game.lua:267-282 已断 data 别名，直接操作节表安全；
        -- 任一 load_data 抛错时 save_sections 整体回滚节替换，此处表内改动随新节弃置）。
        local mud_section = session_state.section_data(st, "mud")
        local story_section = session_state.section_data(st, "story")
        util.expect(util.is_table(mud_section.flags),
            "mud_story 恢复对账：mud 节 flags 应为表（存档校验先于回填）。")
        util.expect(util.is_table(story_section.variables),
            "mud_story 恢复对账：story 节 variables 应为表（存档校验先于回填）。")
        for name in pairs(mud_section.flags) do
            if story_section.variables[name] == nil then
                story_section.variables[name] = true
            end
        end
        for name in pairs(story_section.variables) do
            if mud_section.flags[name] == nil then
                mud_section.flags[name] = true
            end
        end
        mud_section.flags = story_section.variables
    end

    return handle
end

return M
