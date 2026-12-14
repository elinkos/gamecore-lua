-- tests/test_world_events_bounds.lua -- 世界事件引擎有界性专项（有界性补齐批 2026-11-22）。
-- 覆盖：分支链工作预算（非 once 互环/自环不再爆栈、预算边界、失败可见性与无残留）、
-- 条件表达式装配期深度上限、数值精确域 ±(2^53-1) 与 NaN/±Inf 拒绝（装配/运行累计/
-- set_now/validate/load 兜底全闸口）、通知重入下计数与随机状态一致性、双会话隔离、
-- 固定种子确定性序列保持（独立重推互证）。
-- 修复依据与修复前探针实证：WORLD-EVENTS-BOUNDS-HANDOFF.md（修复前行为：互环/自环
-- 与超深嵌套均 stack overflow string 错误；±Inf 漏过 util.is_integer 的 floor 判定；
-- Σweight 与属性累计越 2^53 域静默失真）。
-- 不接 run_tests.lua；独立经 lupa 单文件定向运行，文件尾输出
-- TESTS-WORLD-EVENTS-BOUNDS 汇总行（收尾协议同 test_multi_world_events.lua）。
-- 纪律：全部探针有界（≤65 事件、≤65 层嵌套、≤8 次触发循环），无巨循环不挂进程。

local H = require("tests.helpers")
local session_state = require("kernel.multi.session_state")
local world_events = require("kernel.multi.world_events")
local world_random = require("kernel.multi.world_random")

local MAX_SAFE = 2^53 - 1

------------------------------------------------------------------
-- 会话与内容构造（test_multi_world_events.lua 同型，最小化）
------------------------------------------------------------------

local function pkg(events)
    return { world_events = { format = "world_events.v1", version = 1, events = events } }
end

local function ev(id, extra)
    local event = { id = id, name = "名" .. id, description = "述" .. id,
        trigger = "t1", weight = 1 }
    for k, v in pairs(extra or {}) do
        event[k] = v
    end
    return event
end

-- 固定随机源：依序返回预置值（§3.1 注入源口径；播种/读档兜底专用，不入掷点路径）。
local function fixed_random(values)
    local queue = {}
    for _, v in ipairs(values or {}) do
        queue[#queue + 1] = v
    end
    return {
        next_int = function()
            local v = table.remove(queue, 1)
            if v == nil then
                H.fail("固定随机源已耗尽")
            end
            return v
        end,
    }
end

local function fresh_session(content, random_source)
    local state = session_state.new()
    local def = world_events.def(random_source and { random = random_source } or nil)
    local handle = def.setup({
        state = state,
        content = content,
        log = { info = function() end, warn = function() end, error = function() end },
        capability = function()
            error({ code = "unknown_capability", message = "world_events 无依赖，不应被调用" })
        end,
    })
    return state, handle
end

local function make_data(overrides)
    local data = {
        seed = 0, total = 0, action_seq = 0, now = 0,
        seen = {}, counts = {}, last_days = {}, attributes = {},
    }
    for k, v in pairs(overrides or {}) do
        data[k] = v
    end
    return data
end

-- 以指定节数据开局（load_data 直调；正整数 seed 不触发兜底，状态完全确定）。
local function session_with_data(content, overrides, random_source)
    local state, handle = fresh_session(content, random_source)
    handle.load_data(state, make_data(overrides))
    return state, handle
end

-- 精确错误断言：code 相等 + 消息含字面子串（plain find），返回消息供再断言。
local function expect_fail(code, substr, fn, ...)
    local ok, err = pcall(fn, ...)
    if ok then
        H.fail("预期 code=" .. code .. " 的错误，实际调用成功")
    end
    if type(err) ~= "table" or err.code ~= code then
        H.fail("预期 code=" .. code .. "，实际: " .. tostring(err))
    end
    local message = tostring(err.message or "")
    if substr ~= nil and not string.find(message, substr, 1, true) then
        H.fail("错误消息应含「" .. substr .. "」，实际: " .. message)
    end
    return message
end

-- 装配期失败断言（setup 期 build_pool/build_event 抛 invalid_argument）。
local function expect_setup_fail(substr, mutate)
    local def = world_events.def()
    local ok, err = pcall(function()
        local events = { ev("A", { trigger = "t1" }) }
        mutate(events[1])
        def.setup({
            state = session_state.new(),
            content = pkg(events),
            log = { info = function() end, warn = function() end, error = function() end },
            capability = function() end,
        })
    end)
    H.truthy(not ok, "装配应失败（消息应含「" .. substr .. "」）")
    H.truthy(type(err) == "table" and err.code == "invalid_argument",
        "invalid_argument（修复前部分坏例为 stack overflow string 或运行期迟爆）")
    local msg = tostring(err.message or "")
    H.truthy(string.find(msg, substr, 1, true) ~= nil,
        "消息应含「" .. substr .. "」，实际: " .. msg)
end

-- 线性分支链 c1→c2→…→cn（when=always；尾事件无分支）。
local function chain_events(n)
    local events = {}
    for i = 1, n do
        local extra = {}
        if i < n then
            extra.branches = { { when = { type = "always" }, target_event_id = "c" .. (i + 1) } }
        end
        events[#events + 1] = ev("c" .. i, extra)
    end
    return events
end

-- 嵌套 not×n 的 include 表（迭代构造，n≤65 有界）。
local function deep_not(n)
    local expr = { type = "always" }
    for _ = 1, n do
        expr = { type = "not", condition = expr }
    end
    return expr
end

------------------------------------------------------------------
-- ① 非 once 互环 A→B→A：预算精确失败、链路径、已应用前缀可见（不回滚）
------------------------------------------------------------------

H.test("① 非 once 互环 A→B→A：第 65 帧入口 invalid_argument 携带链路径，已应用 64 帧不回滚", function()
    local _, h = session_with_data(pkg({
        ev("A", { branches = { { when = { type = "always" }, target_event_id = "B" } } }),
        ev("B", { branches = { { when = { type = "always" }, target_event_id = "A" } } }),
        ev("C", { trigger = "tc" }),
    }), { seed = 11 })
    local msg = expect_fail("invalid_argument", "分支链工作预算超限", h.trigger_required, "A")
    H.truthy(string.find(msg, "上限 64", 1, true) ~= nil, "消息含上限 64")
    H.truthy(string.find(msg, "A → B", 1, true) ~= nil, "消息含链路径 A → B")
    H.truthy(string.find(msg, "不回滚", 1, true) ~= nil, "消息明示已应用事件不回滚（链非原子）")
    -- 已发生事件状态精确可见：64 帧 = A/B 各 32 次，计数器/seen 按前缀推进
    H.eq(64, h.total_triggered(), "互环失败后 total=已应用 64")
    H.eq(32, h.trigger_count("A"), "counts.A=32")
    H.eq(32, h.trigger_count("B"), "counts.B=32")
    H.truthy(h.has_seen("A") and h.has_seen("B"), "seen 已登记")
    -- 会话无残留：同会话继续触发无关事件正常（错误路径不留粘滞状态）
    H.truthy(h.try_trigger("tc") ~= nil, "预算失败后会话继续可用")
    H.eq(65, h.total_triggered(), "后续触发正常计数")
end)

------------------------------------------------------------------
-- ② 非 once 自环 A→A：同预算语义
------------------------------------------------------------------

H.test("② 非 once 自环 A→A：invalid_argument，链路径 A → A，counts.A=64", function()
    local _, h = session_with_data(pkg({
        ev("A", { branches = { { when = { type = "always" }, target_event_id = "A" } } }),
    }), { seed = 12 })
    local msg = expect_fail("invalid_argument", "分支链工作预算超限", h.trigger_required, "A")
    H.truthy(string.find(msg, "A → A", 1, true) ~= nil, "消息含链路径 A → A")
    H.eq(64, h.total_triggered(), "自环失败后 total=64")
    H.eq(64, h.trigger_count("A"), "counts.A=64")
end)

------------------------------------------------------------------
-- ③ once 环基线保持 + 预算逐次复位（无粘滞残留）
------------------------------------------------------------------

H.test("③ once 环 A(once)→B→A 正常终止（total=2 基线保持）；预算按次复位", function()
    local _, h = session_with_data(pkg({
        ev("A", { once = true,
            branches = { { when = { type = "always" }, target_event_id = "B" } } }),
        ev("B", { branches = { { when = { type = "always" }, target_event_id = "A" } } }),
    }), { seed = 13 })
    h.trigger_required("A")
    H.eq(2, h.total_triggered(), "once&&seen 终止环不受预算影响（基线 total=2）")

    -- 预算按次复位：同会话再进互环（A/B 非 once），又一次恰好 64 帧后才失败
    local _, h2 = session_with_data(pkg({
        ev("A", { branches = { { when = { type = "always" }, target_event_id = "B" } } }),
        ev("B", { branches = { { when = { type = "always" }, target_event_id = "A" } } }),
    }), { seed = 131 })
    expect_fail("invalid_argument", "分支链工作预算超限", h2.trigger_required, "A")
    H.eq(64, h2.total_triggered(), "第一次失败：total=64")
    expect_fail("invalid_argument", "分支链工作预算超限", h2.trigger_required, "A")
    H.eq(128, h2.total_triggered(), "第二次失败：再应用恰好 64 帧（预算逐次复位）")
end)

------------------------------------------------------------------
-- ④ 预算边界（恰 64 帧含边界成功 / 第 65 帧精确拒绝）
------------------------------------------------------------------

H.test("④ 预算边界：64 帧链全部应用（total=64）；65 帧链第 65 帧拒绝（已应用 64、c65=0）", function()
    local _, ok_h = session_with_data(pkg(chain_events(64)), { seed = 14 })
    ok_h.trigger_required("c1")
    H.eq(64, ok_h.total_triggered(), "64 帧链全部应用（边界含）")

    local _, bad_h = session_with_data(pkg(chain_events(65)), { seed = 141 })
    expect_fail("invalid_argument", "分支链工作预算超限", bad_h.trigger_required, "c1")
    H.eq(64, bad_h.total_triggered(), "65 帧链：已应用前缀 64")
    H.eq(0, bad_h.trigger_count("c65"), "第 65 帧事件未应用")
end)

------------------------------------------------------------------
-- ⑤ 监听器错误原样冒泡且无残留（不吞不转译）
------------------------------------------------------------------

H.test("⑤ 监听器错误原样冒泡（string 错误不转译），之后会话计数一致", function()
    local state, h = session_with_data(pkg({
        ev("root"), ev("sub", { trigger = "ts" }),
    }), { seed = 15 })
    local calls = 0
    session_state.on_event(state, function(_, payload)
        calls = calls + 1
        if payload.event_id == "root" then
            error("listener boom")
        end
    end)
    local ok, err = pcall(function() h.trigger_required("root") end)
    H.truthy(not ok, "监听器错误使本次触发失败")
    H.truthy(tostring(err):find("listener boom", 1, true) ~= nil,
        "错误原样冒泡（不 pcall 不转译）")
    H.eq(1, h.total_triggered(), "root 计数器已登记（先变更后发布，链非原子）")
    H.eq(1, calls, "监听器恰被调一次")
    -- 无残留：改触发 sub（监听器对 sub 不抛错）→ 正常完成
    H.truthy(h.try_trigger("ts") ~= nil, "错误路径后会话继续可用")
    H.eq(2, h.total_triggered(), "计数一致推进")
end)

------------------------------------------------------------------
-- ⑥ 条件表达式装配期深度上限（MAX_EXPR_DEPTH=64，对齐 kernel/expr 缺省）
------------------------------------------------------------------

H.test("⑥ 条件深度：63 节点（not×62+叶，偶数层取反为真）装配+求值合法；65 节点（not×64+叶）setup 期精确拒绝", function()
    -- 深度语义对齐 kernel/expr：最深路径节点数（叶计 1）。not×62+always=63 节点 ≤64
    -- 且偶数层 not 使 include 恒真（奇数层恒假，事件永不合格，故取偶数层探针）。
    local _, ok_h = session_with_data(pkg({ ev("A", { include = deep_not(62) }) }), { seed = 16 })
    H.truthy(ok_h.try_trigger("t1") ~= nil, "63 节点 include 求值为真，正常触发")

    -- not×64+always=65 节点 >64 → 拒绝（修复前为 stack overflow string）
    local def = world_events.def()
    local ok, err = pcall(function()
        def.setup({
            state = session_state.new(),
            content = pkg({ ev("A", { include = deep_not(64) }) }),
            log = { info = function() end, warn = function() end, error = function() end },
            capability = function() end,
        })
    end)
    H.truthy(not ok, "65 节点装配失败")
    H.truthy(type(err) == "table" and err.code == "invalid_argument",
        "invalid_argument（修复前为 stack overflow string）")
    local msg = tostring(err.message or "")
    H.truthy(string.find(msg, "条件嵌套深度超限", 1, true) ~= nil, "消息含深度超限")
    H.truthy(string.find(msg, "预期 ≤64", 1, true) ~= nil, "消息含预期 ≤64")
    H.truthy(string.find(msg, "实际 65", 1, true) ~= nil, "消息含实际 65")
end)

------------------------------------------------------------------
-- ⑦ 数值精确域·装配期闸口（NaN/±Inf/2^53 域外拒绝；消息含域界与实际值）
------------------------------------------------------------------

H.test("⑦ 装配期数值域：weight/cooldown/max_occurrences/min_age/max_age/delta/attribute.value", function()
    expect_setup_fail("的 weight 必须是 [0,", function(e) e.weight = math.huge end)
    expect_setup_fail("实际 " .. tostring(math.huge), function(e) e.weight = math.huge end)
    expect_setup_fail("实际 " .. tostring(0 / 0), function(e) e.weight = 0 / 0 end)
    expect_setup_fail(tostring(MAX_SAFE + 1), function(e) e.weight = MAX_SAFE + 1 end)
    expect_setup_fail("的 cooldown 必须是 [0,", function(e) e.cooldown = -math.huge end)
    expect_setup_fail("的 max_occurrences 必须是 [0,", function(e) e.max_occurrences = 1.5 end)
    expect_setup_fail("condition.min_age 必须是 [0,", function(e) e.condition = { min_age = math.huge } end)
    expect_setup_fail("condition.max_age 必须是 [0,", function(e) e.condition = { max_age = -1 } end)
    expect_setup_fail("的 delta 必须是 [-", function(e) e.effects = { set_attributes = { x = math.huge } } end)
    expect_setup_fail("实际 -inf", function(e) e.effects = { set_attributes = { x = -math.huge } } end)
    expect_setup_fail(tostring(MAX_SAFE + 1), function(e) e.effects = { set_attributes = { x = MAX_SAFE + 1 } } end)
    expect_setup_fail("的 value 必须是 [-", function(e)
        e.include = { type = "attribute", attribute_id = "x", op = "gt", value = math.huge }
    end)
end)

H.test("⑦b 域内边界放行：weight=2^53-1 可装配可抽取；delta=-(2^53-1) 负边界精确落账", function()
    local _, h = session_with_data(pkg({
        ev("A", { trigger = "ta", weight = MAX_SAFE,
            effects = { set_attributes = { k = -MAX_SAFE } } }),
    }), { seed = 17 })
    local r = h.try_trigger("ta")
    H.truthy(r ~= nil, "weight=2^53-1 恰在域内，正常抽取")
    H.eq(-MAX_SAFE, h.get_attribute("k"), "负边界 delta 精确落账")
end)

------------------------------------------------------------------
-- ⑧ 数值精确域·运行期累计（属性累计闸 + Σweight 闸）
------------------------------------------------------------------

H.test("⑧ 属性累计越域：第二次触发精确拒绝，属性保持原值，本事件计数器已登记（消息明示）", function()
    local _, h = session_with_data(pkg({
        ev("A", { effects = { set_attributes = { k = 2^52 } } }),
    }), { seed = 18 })
    h.trigger_required("A")
    H.eq(2^52, h.get_attribute("k"), "第一次落账 2^52（域内）")
    local msg = expect_fail("invalid_argument", "累计结果", h.trigger_required, "A")
    H.truthy(string.find(msg, "超出 [-", 1, true) ~= nil, "消息含精确域界")
    H.truthy(string.find(msg, "本事件计数器已登记", 1, true) ~= nil, "消息明示失败时已发生状态")
    H.eq(2^52, h.get_attribute("k"), "越域写入被拦截，属性保持 2^52（修复前静默失真）")
    H.eq(2, h.total_triggered(), "第二次触发的计数器已登记（先变更后效果，链非原子）")
    H.eq(2, h.trigger_count("A"), "counts.A=2")
end)

H.test("⑧b Σweight 越域：2×(2^53-1) 与 1+(2^53-1)=2^53 均拒绝掷点且零应用", function()
    local _, h = session_with_data(pkg({
        ev("A", { weight = MAX_SAFE }), ev("B", { weight = MAX_SAFE }),
    }), { seed = 19 })
    expect_fail("invalid_argument", "累计权重", h.try_trigger, "t1")
    H.eq(0, h.total_triggered(), "掷点前拒绝，零应用")

    local _, h2 = session_with_data(pkg({
        ev("A", { weight = 1 }), ev("B", { weight = MAX_SAFE }),
    }), { seed = 191 })
    expect_fail("invalid_argument", "累计权重", h2.try_trigger, "t1")
    H.eq(0, h2.total_triggered(), "Σ=2^53 恰越域（>2^53-1）同样拒绝")
end)

------------------------------------------------------------------
-- ⑨ 数值精确域·set_now / age / 存档 validate / load 兜底
------------------------------------------------------------------

H.test("⑨ set_now 与 context.age 域闸；validate 对 ±Inf/越域逐字段拒绝；load 种子兜底", function()
    local _, h = fresh_session(pkg({ ev("A") }))
    expect_fail("invalid_argument", "set_now 需要是 [0,", h.set_now, math.huge)
    h.set_now(MAX_SAFE)
    H.eq(MAX_SAFE, h.now(), "set_now 上边界放行")
    expect_fail("invalid_argument", "context.age 必须是 [-", h.try_trigger, "t1", { age = math.huge })

    -- 存档 validate 与运行域一致（修复前 inf 全放行——探针⑥⑦实证）
    local _, v = session_with_data(pkg({ ev("A") }), { seed = 21 })
    H.truthy(v.validate(make_data({ total = math.huge })) ~= nil, "validate: total=inf 拒绝")
    H.truthy(v.validate(make_data({ attributes = { x = math.huge } })) ~= nil,
        "validate: 属性 inf 拒绝")
    H.truthy(v.validate(make_data({ attributes = { x = MAX_SAFE + 1 } })) ~= nil,
        "validate: 属性越域拒绝")
    H.truthy(v.validate(make_data({ last_days = { A = math.huge } })) ~= nil,
        "validate: last_days inf 拒绝")
    H.truthy(v.validate(make_data({ seed = math.huge })) ~= nil, "validate: seed inf 拒绝")
    H.truthy(v.validate(make_data({ counts = { A = MAX_SAFE } })) == nil,
        "validate: 域内边界放行")

    -- load_data 直调坏种子兜底（is_exact_integer 闸）：inf/越域 → 视同未播种经注入源兜底。
    -- 注入源需 3 个值：setup 播种一次 + 两次 load 兜底各一次。
    local state, lh = fresh_session(pkg({ ev("A") }), fixed_random({ 42, 42, 42 }))
    lh.load_data(state, make_data({ seed = math.huge }))
    H.eq(42, session_state.section_data(state, "world_events").seed, "inf 种子兜底为注入源值")
    lh.load_data(state, make_data({ seed = MAX_SAFE + 1 }))
    H.eq(42, session_state.section_data(state, "world_events").seed, "越域种子同兜底")
end)

------------------------------------------------------------------
-- ⑩ 通知重入：计数与随机状态一致（良性重入保持 + 预算逐链独立）
------------------------------------------------------------------

H.test("⑩ 监听器重入 trigger_required：发布/计数/属性/种子全部一致", function()
    local state, h = session_with_data(pkg({
        ev("root", { effects = { set_attributes = { k = 1 } } }),
        ev("sub", { effects = { set_attributes = { k = 10 } } }),
    }), { seed = 22 })
    local before_seed = session_state.section_data(state, "world_events").seed
    local pub = 0
    session_state.on_event(state, function(_, payload)
        pub = pub + 1
        if payload.event_id == "root" and pub == 1 then
            h.trigger_required("sub") -- 重入
        end
    end)
    h.trigger_required("root")
    H.eq(2, pub, "恰两次发布（root+sub）")
    H.eq(2, h.total_triggered(), "total 精确")
    H.eq(1, h.trigger_count("root"), "counts.root=1（重入不重复计数）")
    H.eq(1, h.trigger_count("sub"), "counts.sub=1")
    H.eq(11, h.get_attribute("k"), "属性累计 1+10")
    H.eq(before_seed, session_state.section_data(state, "world_events").seed, "种子不被重入破坏")
end)

H.test("⑩b 有界多级重入（root→s1→s2→s3）：顺序确定、计数精确", function()
    local state, h = session_with_data(pkg({
        ev("root"), ev("s1", { trigger = "x1" }),
        ev("s2", { trigger = "x2" }), ev("s3", { trigger = "x3" }),
    }), { seed = 23 })
    local order = {}
    session_state.on_event(state, function(_, payload)
        order[#order + 1] = payload.event_id
        if payload.event_id == "root" then h.trigger_required("s1") end
        if payload.event_id == "s1" then h.try_trigger("x2") end
        if payload.event_id == "s2" then h.trigger_required("s3") end
    end)
    h.trigger_required("root")
    H.eq("root,s1,s2,s3", table.concat(order, ","), "重入顺序确定")
    H.eq(4, h.total_triggered(), "total=4 精确")
    for _, id in ipairs({ "root", "s1", "s2", "s3" }) do
        H.eq(1, h.trigger_count(id), id .. " 恰一次")
    end
end)

H.test("⑩c 重入子链预算独立：监听器内重触发 64 帧链，两链各自完整应用（total=128、各事件恰 2 次）", function()
    local state, h = session_with_data(pkg(chain_events(64)), { seed = 24 })
    local reentered = false
    session_state.on_event(state, function(_, payload)
        if not reentered and payload.event_id == "c1" then
            reentered = true
            h.trigger_required("c1") -- 重入顶层：独立预算的完整 64 帧链
        end
    end)
    h.trigger_required("c1") -- 外层链 c1..c64（发布 c1 时重入整链）
    H.truthy(reentered, "监听器重入发生")
    H.eq(128, h.total_triggered(), "外链 64 + 重入链 64，两链独立预算互不串账")
    H.eq(2, h.trigger_count("c1"), "c1 外链+重入链各 1 次")
    H.eq(2, h.trigger_count("c64"), "c64 外链+重入链各 1 次")
end)

------------------------------------------------------------------
-- ⑪ 双会话隔离 + ⑫ 固定种子确定性序列保持（独立重推互证）
------------------------------------------------------------------

H.test("⑪ 双会话隔离：同种子各自序列一致、状态互不串", function()
    local content = pkg({
        ev("w1", { weight = 1 }), ev("w2", { weight = 1 }), ev("w3", { weight = 2 }),
    })
    local s1, h1 = session_with_data(content, { seed = 7 })
    local s2, h2 = session_with_data(content, { seed = 7 })
    local seq1 = {}
    for _ = 1, 3 do
        local r = h1.try_trigger("t1")
        seq1[#seq1 + 1] = r.event.id
    end
    H.eq(3, h1.total_triggered(), "s1 total=3")
    H.eq(0, h2.total_triggered(), "s2 未被 s1 推进")
    local seq2 = {}
    for _ = 1, 3 do
        local r = h2.try_trigger("t1")
        seq2[#seq2 + 1] = r.event.id
    end
    H.eq(table.concat(seq1, ","), table.concat(seq2, ","), "同种子双会话序列逐值一致")
end)

H.test("⑫ 固定种子序列与 §1.8 公式独立重推互证（有界补齐不改变掷点路径）", function()
    local _, h = session_with_data(pkg({
        ev("w1", { weight = 1 }), ev("w2", { weight = 1 }), ev("w3", { weight = 2 }),
    }), { seed = 7 })
    local actual_seq = {}
    for _ = 1, 6 do
        local r = h.try_trigger("t1")
        actual_seq[#actual_seq + 1] = r and r.event.id or "nil"
    end
    -- 独立重推：roll=hash(seed,action_seq,total,4)，累计权重线性选区（roll<accum），
    -- 合格序 w1(1)/w2(1)/w3(2)，每掷 action_seq/total 各进一。
    local expected = {}
    local seq, total = 0, 0
    for _ = 1, 6 do
        local roll = world_random.hash(7, seq, total, 4)
        local id
        if roll < 1 then
            id = "w1"
        elseif roll < 2 then
            id = "w2"
        else
            id = "w3"
        end
        expected[#expected + 1] = id
        seq, total = seq + 1, total + 1
    end
    H.eq(table.concat(expected, ","), table.concat(actual_seq, ","),
        "六掷逐值一致（guard 不入掷点路径）")
    H.eq(6, h.total_triggered(), "total 推进精确")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua）
------------------------------------------------------------------

io.write(string.format("TESTS-WORLD-EVENTS-BOUNDS PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
