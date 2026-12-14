-- kernel/multi/mud_time_keys.lua -- 可选 mud↔time_keys 组合桥（独占新文件，2026-11-22）。
-- 合同：.zcode/mud-time-conditions-contract.md（§3.1）。
--
-- 定位：把可选 time_keys 能力接到 mud 的两个通用扩展注册端口上——装载面
-- mud_content.load opts.extension_conditions（条件类型→{bridge,load} 注册）与运行面
-- mud_machine ports.conditions（条件类型→评估钩子 fn(ectx,cond)->reason|nil）——解锁
-- has_time_key/not_has_time_key 条件（出口 conditions 与交互对象 conditions 共用同一
-- load_condition/evaluate_conditions 路径：build_room_view / go / execute_action 三入口
-- 同径一致）。本模块零复制 time_keys 语义、零自有键存储——条件委托 time_keys handle
-- has()（kernel/multi/time_keys.lua 冻结面，C# 参照：MapConditionInvocationParser.cs:
-- 45-46 → StoryStatePredicates.cs:34-38 → StoryState.cs:99-102 ContainsKey）。
--
-- 条件语义（合同 §1）：按键【存在性】而非期限语义——期限已过而键未被清扫 →
-- has_time_key 仍真；到期清扫只归 time_keys 面（宿主显式 check_expired/acknowledge 或
-- story_time_keys 桥 drain），条件评估零隐式清扫。只读零事件零写入：不调 set/remove/
-- check_expired/acknowledge、不发布事件、不写 mud 节/time_keys 节、不启动剧情（story
-- 不在本桥依赖面）。
--
-- 装配（范式=mud_clock.lua:1-30）：宿主先 wire() 产 kit，kit 传入 mud.def
-- （options.time_keys_kit，表深拷贝快照、函数引用保留 util.lua:51-60，闭包经 kit 表
-- 惰性解析跨拷贝存活）与 mud_time_keys.def{kit=kit}（排注册数组末位，requires=
-- {"mud","time_keys"}——clock 经 time_keys 传递；注册期缺依赖 unknown_capability，
-- capability.lua:93-96；time_keys/clock 能力源文件零改动、不强绑 mud）。kit 是一次
-- 会话装配的耗材：绑定第二会话 → setup fail invalid_argument（双会话隔离守卫）。
-- restore 请重新 wire。
--
-- 存档（范式=story_resources.lua:401-447）：桥无状态，节 "mud_time_keys" 恒空——
-- save_data→{} / validate 拒非空表 / load_data 清-重填；键在 time_keys 节、mud 状态在
-- mud 节，桥不转存不过桥。
--
-- 硬约束（合同 §2 禁改清单 + optional-mud 合同 §7 十键守卫）：require 白名单恰
-- {kernel.util, kernel.multi.session_state}——禁 legacy 十模块与 clock/time_keys/mud/
-- story 源文件；无动态执行/IO 通道；零专名；不写 state.output；模块级零可变共享状态。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "mud_time_keys"

-- 前向声明：setup 在 M.def 之后定义（def 返回的闭包捕获本局部，mud_clock.lua:38-39 先例）。
local setup

local M = {}

------------------------------------------------------------------
-- kit 惰性解析（mud_clock.lua:47-55 同径）：闭包捕获 kit 表本体，桥 setup 绑定
-- __impl/__session。mud.def 对 time_keys_kit 深拷贝只复制表结构，函数引用原样穿越——
-- 拷贝后的注册/钩子表与原 kit 共享同一批闭包，绑定后全部就绪；分叉 kit（mud.def 与
-- 桥 def 各持一只）会使端口闭包解析到未绑定 kit → 运行期 invalid_argument 显式失败。
------------------------------------------------------------------

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "mud_time_keys 桥尚未绑定会话：%s 被调时 kit 未传入 mud_time_keys.def"
                .. "（或桥未完成 setup）。", what))
    end
    return impl
end

------------------------------------------------------------------
-- 装载闭包（合同 §3.1）：纯形状校验（不需要 time_keys——装载在 mud setup 期、先于
-- 桥 setup）。形状=与 has_story_flag 分支同构（mud_content.load_condition:125-136）：
-- { type, targetId（或 target_id 别名）=非空字符串（即 time key，与 time_keys
-- check_key 同规则），message? }；未知字段 → 既有 unknown_keys 警告路径。两类型共用。
------------------------------------------------------------------

local CONDITION_KNOWN_KEYS = { type = true, targetId = true, target_id = true,
    message = true }

local function load_time_key_condition(checker, raw, path, opts)
    local target = checker:require_string(raw, "targetId", path)
    if raw.targetId == nil and raw.target_id ~= nil then
        target = checker:require_string(raw, "target_id", path)
    end
    local cond
    if target then
        cond = {
            type = raw.type,
            target_id = target,
            message = checker:optional_string(raw, "message", path),
        }
    end
    checker:unknown_keys(raw, CONDITION_KNOWN_KEYS, path)
    return cond
end

------------------------------------------------------------------
-- wire 工厂（合同 §3.1）：产 kit（装载注册面 + 运行评估钩子面）。
------------------------------------------------------------------

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__kind ~= CAP_NAME
        or not util.is_table(kit.condition_registrations)
        or not util.is_table(kit.condition_hooks) then
        util.fail("invalid_argument",
            "mud_time_keys.def options.kit 必须是 mud_time_keys.wire 的产物表。")
    end
end
M.check_kit = check_kit

function M.wire(opts)
    if opts ~= nil and (type(opts) ~= "table" or next(opts) ~= nil) then
        util.fail("invalid_argument",
            "mud_time_keys.wire opts 仅接受 nil 或空表（本批不支持任何配置）。")
    end

    -- kit：闭包组捕获 kit 本体（惰性解析 __impl）；wire/def 每次调用产新闭包组，
    -- 模块级零可变共享状态（合同 §3.1）。
    local kit = { __wire = true, __kind = CAP_NAME, __session = nil, __impl = nil }

    -- 装载注册面（mud_content.load opts.extension_conditions）：类型 →
    -- {bridge=桥名（未使能拒绝文案「需组合 X 桥」用）, load=装载闭包}。
    kit.condition_registrations = {
        has_time_key = { bridge = CAP_NAME, load = load_time_key_condition },
        not_has_time_key = { bridge = CAP_NAME, load = load_time_key_condition },
    }

    -- 运行评估钩子面（mud_machine ports.conditions）：类型 → fn(ectx, cond)
    -- -> reason|nil。委托 time_keys handle has()（纯读零事件；check_key invalid_argument
    -- 原样冒泡——防御兜底，装载期已保证非空串）。
    kit.condition_hooks = {
        has_time_key = function(_ectx, cond)
            local impl = impl_of(kit, "条件 has_time_key")
            if impl.time_keys:has(cond.target_id) then
                return nil
            end
            return cond.message or string.format("需要限时键：%s。", cond.target_id)
        end,
        not_has_time_key = function(_ectx, cond)
            local impl = impl_of(kit, "条件 not_has_time_key")
            if not impl.time_keys:has(cond.target_id) then
                return nil
            end
            return cond.message or string.format("限时键「%s」已存在，条件不满足。",
                cond.target_id)
        end,
    }

    return kit
end

------------------------------------------------------------------
-- def 工厂（合同 §3.1）：opts{kit=wire 产物}；requires={"mud","time_keys"}
-- （clock 经 time_keys 传递——time_keys.lua:216，story_time_keys.lua:215 先例）。
------------------------------------------------------------------

local DEF_OPT_KEYS = { kit = true }

function M.def(opts)
    if opts ~= nil and type(opts) ~= "table" then
        util.fail("invalid_argument",
            "mud_time_keys.def 需要 options 表或 nil，实际 " .. type(opts) .. "。")
    end
    local kit = nil
    if opts ~= nil then
        for key in pairs(opts) do
            if not DEF_OPT_KEYS[key] then
                util.fail("invalid_argument", string.format(
                    "mud_time_keys.def options 含未知键 %s（冻结键仅 kit）。", tostring(key)))
            end
        end
        if opts.kit ~= nil then
            kit = opts.kit
        end
    end
    if kit == nil then
        util.fail("invalid_argument",
            "mud_time_keys.def options.kit 必须是 mud_time_keys.wire 的产物表（缺 kit）。")
    end
    check_kit(kit)

    return {
        name = CAP_NAME,
        version = 1,
        requires = { "mud", "time_keys" },
        setup = function(ctx)
            return setup(ctx, { kit = kit })
        end,
    }
end

------------------------------------------------------------------
-- setup(ctx, opts) -> handle：绑定 kit + 无状态节
------------------------------------------------------------------

setup = function(ctx, opts)
    util.expect(util.is_table(ctx), "mud_time_keys setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "mud_time_keys setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "mud_time_keys setup 需要 ctx.capability 门面。")
    local session = ctx.state

    -- kit 绑定（合同 §3.1）：一次会话装配一只 kit；复用 → invalid_argument（双会话
    -- 隔离守卫，mud_clock.lua:177-184 先例）。
    local kit = opts.kit
    if kit.__session ~= nil then
        util.fail("invalid_argument",
            "mud_time_keys kit 已绑定会话，不可复用于其它会话装配（kit 是一次会话装配的"
                .. "耗材；restore 请重新 wire）。")
    end
    kit.__session = session
    kit.__impl = {
        time_keys = ctx.capability("time_keys"),
        session = session,
    }

    -- 桥无状态（范式=mud_clock.lua:191-195）：setup 清节即幂等，存档节最小化。
    local section = session_state.section_data(session, CAP_NAME)
    for key in pairs(section) do
        section[key] = nil
    end

    -- handle：零业务 API（条件面经 kit.condition_hooks → time_keys handle），仅存档回调。
    local handle = {}

    function handle.save_data()
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("mud_time_keys 存档 data 必须是表，实际 %s。", tostring(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "mud_time_keys 存档 data 必须为空表（桥无状态），实际 data 含 %d 个键。", count)
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "mud_time_keys load_data 需要 state 表。")
        util.expect(util.is_table(data), "mud_time_keys load_data 需要 data 表。")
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
