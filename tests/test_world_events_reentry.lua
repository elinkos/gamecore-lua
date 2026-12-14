-- tests/test_world_events_reentry.lua -- 世界事件监听器重入预算专项（重入预算批 2026-11-22）。
-- 覆盖：会话级重入深度预算（MAX_REENTRY_DEPTH=8）与最外层调用共享总预算
-- （MAX_CALL_EVENTS=512=64×8）双上界的精确调用计数（恰 N 帧应用、第 N+1 帧入口拒绝）、
-- trigger_required/try_trigger 互调混用不可绕过、跨会话隔离、异常全出口复位（无粘滞）、
-- set_attributes 多键全量预检（任一键越域则本事件全部属性不写入，pairs 顺序无关）、
-- 存档 8 键形状冻结、load 往返一致、固定种子序列独立重推互证、once 环基线锚点。
-- 修复依据与最坏情形标定：WORLD-EVENTS-REENTRY-HANDOFF.md（修复前：每层监听器重入
-- 各自重置 64 帧链预算，无限互重入最终以 Lua 栈溢出 string 错误失败）。
-- 纪律：全部探针有界且精确——最大嵌套 = 8 链×64 帧全嵌套树（恰 512 帧，一次跑完，
-- 见④），无巨循环、无计时判断、不依赖栈溢出；不接 run_tests.lua，独立经 lupa
-- 单文件定向运行，文件尾输出 TESTS-WORLD-EVENTS-REENTRY 汇总行（收尾协议同
-- test_world_events_bounds.lua）。

local H = require("tests.helpers")
local session_state = require("kernel.multi.session_state")
local world_events = require("kernel.multi.world_events")
local world_random = require("kernel.multi.world_random")

local MAX_SAFE = 2^53 - 1

------------------------------------------------------------------
-- 会话与内容构造（test_world_events_bounds.lua 同型，最小化）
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

local function session_with_data(content, overrides)
    local state, handle = fresh_session(content)
    handle.load_data(state, {
        seed = overrides.seed, total = 0, action_seq = 0, now = 0,
        seen = {}, counts = {}, last_days = {}, attributes = {},
    })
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

-- 线性分支链 id1→…→idn（when=always；尾事件无分支）。
local function chain_events(prefix, n)
    local events = {}
    for i = 1, n do
        local extra = {}
        if i < n then
            extra.branches = { { when = { type = "always" },
                target_event_id = prefix .. (i + 1) } }
        end
        events[#events + 1] = ev(prefix .. i, extra)
    end
    return events
end

------------------------------------------------------------------
-- ① 深度预算上界：第 9 层顶层调用入口精确拒绝，已应用恰 8 帧
------------------------------------------------------------------

H.test("① 深度预算：第 9 层顶层调用入口 invalid_argument（上限 8），已应用恰 8 帧", function()
    local succ = {}
    for i = 1, 8 do
        succ["e" .. i] = "e" .. (i + 1)
    end
    local state, h = session_with_data(pkg(chain_events("e", 9)), { seed = 31 })
    session_state.on_event(state, function(_, payload)
        local nxt = succ[payload.event_id]
        if nxt ~= nil then
            h.trigger_required(nxt) -- 监听器同步重入：每帧再触发下一事件
        end
    end)
    local msg = expect_fail("invalid_argument", "监听器重入深度超限", h.trigger_required, "e1")
    H.truthy(string.find(msg, "已有 8 层顶层调用进行中", 1, true) ~= nil,
        "消息含进行中层数 8")
    H.truthy(string.find(msg, "上限 8", 1, true) ~= nil, "消息含上限 8")
    H.truthy(string.find(msg, "已按已应用前缀推进", 1, true) ~= nil, "消息明示非原子边界")
    H.eq(8, h.total_triggered(), "恰 8 帧应用（e1..e8）")
    H.eq(1, h.trigger_count("e8"), "e8 已应用")
    H.eq(0, h.trigger_count("e9"), "第 9 层入口拒绝：e9 未应用")
    -- 无残留：同会话继续可用
    h.trigger_required("e9")
    H.eq(9, h.total_triggered(), "预算失败后会话继续可用、计数一致推进")
end)

------------------------------------------------------------------
-- ② 深度预算异常出口复位：同会话第二组链仍恰 8 层（守卫深度无粘滞）
------------------------------------------------------------------

H.test("② 深度预算复位：①形状失败后同会话第二组链仍恰 8 帧后再拒（若深度残留将提前失败）", function()
    local succ = { e1 = "e2", e2 = "e3", e3 = "e4", e4 = "e5",
        e5 = "e6", e6 = "e7", e7 = "e8", e8 = "e9",
        f1 = "f2", f2 = "f3", f3 = "f4", f4 = "f5",
        f5 = "f6", f6 = "f7", f7 = "f8", f8 = "f9" }
    local state, h = session_with_data(pkg({
        ev("e1"), ev("e2"), ev("e3"), ev("e4"), ev("e5"),
        ev("e6"), ev("e7"), ev("e8"), ev("e9"),
        ev("f1"), ev("f2"), ev("f3"), ev("f4"), ev("f5"),
        ev("f6"), ev("f7"), ev("f8"), ev("f9"),
    }), { seed = 32 })
    session_state.on_event(state, function(_, payload)
        local nxt = succ[payload.event_id]
        if nxt ~= nil then
            h.trigger_required(nxt)
        end
    end)
    expect_fail("invalid_argument", "监听器重入深度超限", h.trigger_required, "e1")
    H.eq(8, h.total_triggered(), "e 组恰 8 帧")
    expect_fail("invalid_argument", "监听器重入深度超限", h.trigger_required, "f1")
    H.eq(16, h.total_triggered(), "f 组再次恰 8 帧（出口复位：深度残留 s≥1 将只应用 8-s 帧）")
    H.eq(1, h.trigger_count("f8"), "f8 已应用")
    H.eq(0, h.trigger_count("f9"), "f9 未应用")
end)

------------------------------------------------------------------
-- ③ 共享总预算上界与复位：try_trigger 重入子链同计一账，恰 512 帧
------------------------------------------------------------------

H.test("③ 共享总预算：监听器每帧重触发 64 帧子链，恰 512 帧后第 513 帧入口拒绝；try_trigger 与 trigger_required 两轮入口各自同账（互调不绕过）+ 出口复位", function()
    -- c1..c64 外链 + d1..d64 子链。监听器对每个 c 帧重入整条 d 链（深度 ≤2）；d 帧不再
    -- 重入。帧序：c1,[d1..d64],c2,[d1..d64],… → 第 k 个 c 帧序号 = 1+65(k-1)；第 513 帧
    -- = 第 8 条子链的 d57（已应用恰 512 = c1..c8 共 8 + 前 7 条子链 448 + 第 8 条 d1..d56）。
    local events = {}
    for i = 1, 64 do
        events[#events + 1] = ev("c" .. i,
            i < 64 and { branches = { { when = { type = "always" },
                target_event_id = "c" .. (i + 1) } } } or nil)
        local de = ev("d" .. i,
            i < 64 and { branches = { { when = { type = "always" },
                target_event_id = "d" .. (i + 1) } } } or nil)
        de.trigger = (i == 1) and "td" or "tx"
        events[#events + 1] = de
    end
    local state, h = session_with_data(pkg(events), { seed = 33 })
    local use_forced = false
    session_state.on_event(state, function(_, payload)
        if string.sub(payload.event_id, 1, 1) == "c" then
            if use_forced then
                h.trigger_required("d1") -- 第二轮：trigger_required 入口重入（绕过资格直接应用）
            else
                h.try_trigger("td") -- 第一轮：try_trigger 入口重入（唯一合格 d1，确定选中）
            end
        end
    end)
    local msg = expect_fail("invalid_argument", "最外层调用共享总预算超限",
        h.trigger_required, "c1")
    H.truthy(string.find(msg, "已应用 512", 1, true) ~= nil, "消息含已应用 512")
    H.truthy(string.find(msg, "上限 512", 1, true) ~= nil, "消息含上限 512")
    H.truthy(string.find(msg, "d56 → d57", 1, true) ~= nil, "消息含失败帧链路径 d56 → d57")
    H.truthy(string.find(msg, "不回滚", 1, true) ~= nil, "消息明示链非原子")
    H.eq(512, h.total_triggered(), "恰 512 帧应用后拒绝（第一轮，try_trigger 重入帧）")
    H.eq(1, h.trigger_count("c8"), "外链恰应用 c1..c8（8 帧）")
    H.eq(0, h.trigger_count("c9"), "c9 未应用")
    H.eq(8, h.trigger_count("d56"), "d1..d56 各 8 次（前 7 轮子链整链 + 第 8 轮前 56 帧）")
    H.eq(7, h.trigger_count("d57"), "d57 各 7 次（第 8 轮的 d57 即第 513 帧，入口拒绝）")
    H.eq(7, h.trigger_count("d64"), "d57..d64 各 7 次")

    -- 第二轮改用 trigger_required 重入：重入帧同计一账 → 同形恰 512 帧后拒绝
    -- （互调不绕过：两入口任一混用都进同一共享总预算）+ 最外层出口复位无粘滞。
    use_forced = true
    expect_fail("invalid_argument", "最外层调用共享总预算超限", h.trigger_required, "c1")
    H.eq(1024, h.total_triggered(), "第二轮又恰 512 帧（trigger_required 重入帧同账）")
    H.eq(2, h.trigger_count("c8"), "c1..c8 各 2 次")
    H.eq(16, h.trigger_count("d56"), "d1..d56 各 16 次")
    H.eq(14, h.trigger_count("d64"), "d57..d64 各 14 次")
end)

------------------------------------------------------------------
-- ④ 最坏情形全嵌套树恰在总预算内完整成功（8 链×64 帧，深度恰 8 层）
------------------------------------------------------------------

H.test("④ 最坏情形：8 链×64 帧全嵌套树（total=512=上限、深度恰 8 层）完整成功无错误", function()
    local state, h = session_with_data(pkg(chain_events("k", 64)), { seed = 35 })
    local reentered = 0
    session_state.on_event(state, function(_, payload)
        if payload.event_id == "k64" and reentered < 7 then
            reentered = reentered + 1
            h.trigger_required("k1") -- 第 2..8 条链在上一链 k64 帧内全嵌套重入
        end
    end)
    local r = h.trigger_required("k1")
    H.truthy(r ~= nil and r.event.id == "k1", "最外层调用正常返回（512=64×8 恰在预算内）")
    H.eq(512, h.total_triggered(), "8 链×64 帧全树 = 512 = 上限，完整应用")
    H.eq(8, h.trigger_count("k1"), "k1 8 条链各 1 次")
    H.eq(8, h.trigger_count("k64"), "k64 8 条链各 1 次")
    H.eq(7, reentered, "恰 7 次重入（第 8 链尾不再重入，干净收尾）")
end)

------------------------------------------------------------------
-- ⑤ trigger_required/try_trigger 互调不绕过：混合入口交替同账
------------------------------------------------------------------

H.test("⑤ 互调不绕过：两入口交替重入 5 帧，每帧恰一次入账、顺序确定（含冒号调用）", function()
    local state, h = session_with_data(pkg({
        ev("r"), ev("a", { trigger = "ta" }), ev("b"),
        ev("c", { trigger = "tc" }), ev("e"),
    }), { seed = 36 })
    local order = {}
    session_state.on_event(state, function(_, payload)
        order[#order + 1] = payload.event_id
        if payload.event_id == "r" then h.try_trigger("ta") end
        if payload.event_id == "a" then h.trigger_required("b") end
        if payload.event_id == "b" then h.try_trigger("tc") end
        if payload.event_id == "c" then h:trigger_required("e") end -- 冒号调用同守卫
    end)
    h.trigger_required("r")
    H.eq("r,a,b,c,e", table.concat(order, ","), "混合入口交替重入顺序确定")
    H.eq(5, h.total_triggered(), "5 帧全部同账入计")
    for _, id in ipairs({ "r", "a", "b", "c", "e" }) do
        H.eq(1, h.trigger_count(id), id .. " 恰一次（不重复不遗漏）")
    end
end)

------------------------------------------------------------------
-- ⑥ 跨会话隔离：A 监听器内调 B 引擎，B 守卫独立、状态互不串
------------------------------------------------------------------

H.test("⑥ 跨会话隔离：A 重入进行中调 B 引擎正常（对 B 是最外层），两会话 total 独立", function()
    local state_a, h_a = session_with_data(pkg({
        ev("a1", { branches = { { when = { type = "always" }, target_event_id = "a2" } } }),
        ev("a2"), ev("a3"),
    }), { seed = 37 })
    local state_b, h_b = session_with_data(pkg({ ev("b1"), ev("b2") }), { seed = 38 })
    session_state.on_event(state_a, function(_, payload)
        if payload.event_id == "a1" then
            h_b.trigger_required("b1") -- 跨会话调用：只占 B 的守卫，不占 A 的
        end
        if payload.event_id == "a2" then
            h_a.trigger_required("a3") -- A 自身重入（深度 2）
        end
    end)
    session_state.on_event(state_b, function(_, payload)
        if payload.event_id == "b1" then
            h_b.trigger_required("b2") -- B 自身重入（深度 2）
        end
    end)
    h_a.trigger_required("a1")
    H.eq(3, h_a.total_triggered(), "A total=3（a1,a2,a3）")
    H.eq(2, h_b.total_triggered(), "B total=2（b1,b2）——B 的 2 帧不占 A 的深度/总量")
    H.eq(1, h_a.trigger_count("a3"), "A 自身重入不受 B 影响")
    H.eq(1, h_b.trigger_count("b2"), "B 自身重入正常")
end)

------------------------------------------------------------------
-- ⑦ 嵌套重入中监听器抛错：原样冒泡 + 已应用前缀可见 + 出口复位
------------------------------------------------------------------

H.test("⑦ 深度 3 中监听器抛错：string 错误原样冒泡（零转译），前缀 3 帧不回滚；复位后 8 层链仍整链可跑", function()
    local state, h = session_with_data(pkg({
        ev("m1"), ev("m2"), ev("m3"),
        ev("n1"), ev("n2"), ev("n3"), ev("n4"), ev("n5"),
        ev("n6"), ev("n7"), ev("n8"), ev("n9"),
    }), { seed = 39 })
    local boom_armed = true
    local succ = { n1 = "n2", n2 = "n3", n3 = "n4", n4 = "n5",
        n5 = "n6", n6 = "n7", n7 = "n8", n8 = "n9" }
    session_state.on_event(state, function(_, payload)
        if boom_armed and payload.event_id == "m1" then
            h.trigger_required("m2") -- 深度 2
        end
        if boom_armed and payload.event_id == "m2" then
            h.trigger_required("m3") -- 深度 3
        end
        if boom_armed and payload.event_id == "m3" then
            error("boom in depth3 listener")
        end
        local nxt = succ[payload.event_id]
        if not boom_armed and nxt ~= nil then
            h.trigger_required(nxt)
        end
    end)
    local ok, err = pcall(function() h.trigger_required("m1") end)
    H.truthy(not ok, "监听器错误使本次触发失败")
    H.truthy(type(err) == "string"
        and string.find(err, "boom in depth3 listener", 1, true) ~= nil,
        "string 错误原样冒泡（守卫 pcall 不转译不改写）")
    H.eq(3, h.total_triggered(), "已应用前缀 m1..m3 不回滚（链非原子边界可见）")
    boom_armed = false
    expect_fail("invalid_argument", "监听器重入深度超限", h.trigger_required, "n1")
    H.eq(11, h.total_triggered(), "复位后 n 组又恰 8 帧（3+8=11；异常出口已复位）")
    H.eq(1, h.trigger_count("n8"), "n8 已应用")
    H.eq(0, h.trigger_count("n9"), "n9 未应用")
end)

------------------------------------------------------------------
-- ⑧ set_attributes 多键全量预检：任一键越域则本事件全部属性不写入
------------------------------------------------------------------

H.test("⑧ set_attributes 两遍式：{a=5, b=MAX_SAFE} 对 b=1 越域 → a/b 全不写入（pairs 顺序无关）；多键域内全写入", function()
    local _, h = session_with_data(pkg({
        ev("seed_b", { effects = { set_attributes = { b = 1 } } }),
        ev("X", { effects = { set_attributes = { a = 5, b = MAX_SAFE } } }),
        ev("ok", { trigger = "tok", effects = { set_attributes = { p = 1, q = 7 } } }),
    }), { seed = 40 })
    h.trigger_required("seed_b")
    H.eq(1, h.get_attribute("b"), "b 初始 1")
    local msg = expect_fail("invalid_argument", "累计结果", h.trigger_required, "X")
    H.truthy(string.find(msg, "」的属性「b」", 1, true) ~= nil, "消息定位越域键 b")
    H.truthy(string.find(msg, "全部属性未写入", 1, true) ~= nil,
        "消息明示全量预检无部分改写")
    H.eq(0, h.get_attribute("a"), "a 未被写入（修复前 pairs 先序键可能已写入）")
    H.eq(1, h.get_attribute("b"), "b 保持原值")
    H.eq(2, h.total_triggered(), "X 计数器已登记（seed_b+X，链非原子不变）")
    -- 正向：多键全在域内 → 全部写入且返回 attributes 含全部变更键
    local r = h.trigger_required("ok")
    H.eq(1, h.get_attribute("p"), "多键域内全部写入 p")
    H.eq(7, h.get_attribute("q"), "多键域内全部写入 q")
    H.truthy(r.attributes ~= nil and r.attributes.p == 1 and r.attributes.q == 7,
        "返回 attributes 含全部变更键")
end)

------------------------------------------------------------------
-- ⑨ 存档形状冻结（恰 8 键）与 load 往返一致
------------------------------------------------------------------

H.test("⑨ 重入后存档：键集合恰为冻结 8 键（守卫计数不入档）、validate 通过、load 往返状态一致", function()
    local content = pkg({
        ev("root", { effects = { set_attributes = { k = 1 } } }),
        ev("s1", { effects = { set_attributes = { k = 10 } } }),
        ev("s2", { effects = { set_attributes = { k = 100 } } }),
    })
    local state, h = session_with_data(content, { seed = 41 })
    session_state.on_event(state, function(_, payload)
        if payload.event_id == "root" then h.trigger_required("s1") end
        if payload.event_id == "s1" then h.trigger_required("s2") end
    end)
    h.trigger_required("root")
    H.eq(3, h.total_triggered(), "三级重入 total=3")
    H.eq(111, h.get_attribute("k"), "属性累计 1+10+100")
    local data = h.save_data(state)
    local keys = {}
    for key in pairs(data) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    H.eq("action_seq,attributes,counts,last_days,now,seed,seen,total",
        table.concat(keys, ","), "存档键集合不变（重入守卫计数为闭包私有不入节数据）")
    H.eq(nil, h.validate(data), "validate 通过")
    H.eq(3, data.action_seq, "action_seq=3（重入帧与普通帧同规推进）")
    H.eq(3, data.total, "total=3")
    -- load 往返：新会话回填后计数/属性/seen 一致
    local state2, h2 = session_with_data(content, { seed = 41 })
    h2.load_data(state2, data)
    H.eq(3, h2.total_triggered(), "load 后 total=3")
    H.eq(111, h2.get_attribute("k"), "load 后属性一致")
    H.truthy(h2.has_seen("s2"), "load 后 seen 一致")
end)

------------------------------------------------------------------
-- ⑩ 固定种子序列不变：重入帧同规推进计数器，掷点与独立重推互证
------------------------------------------------------------------

H.test("⑩ 固定种子序列不变：重入后三掷与 §1.8 公式独立重推逐值一致（守卫不入掷点路径）", function()
    local state, h = session_with_data(pkg({
        ev("root", { trigger = "go", effects = { set_attributes = { k = 1 } } }),
        ev("s1", { trigger = "x1" }),
        ev("w1", { weight = 1 }), ev("w2", { weight = 1 }), ev("w3", { weight = 2 }),
    }), { seed = 7 })
    local sec = session_state.section_data(state, "world_events")
    local before_seed = sec.seed
    session_state.on_event(state, function(_, payload)
        if payload.event_id == "root" then
            h.trigger_required("s1")
        end
    end)
    h.trigger_required("root") -- root trigger="go"，不进 "t1" 合格集（合格恰 w1/w2/w3）
    H.eq(2, h.total_triggered(), "重入两帧同规推进 total")
    H.eq(before_seed, sec.seed, "种子不被重入触碰")
    local actual_seq = {}
    for _ = 1, 3 do
        local r = h.try_trigger("t1")
        actual_seq[#actual_seq + 1] = r and r.event.id or "nil"
    end
    -- 独立重推：重入已推进 action_seq/total 至 2；每掷 roll=hash(7,seq,total,4)，
    -- 合格序 w1(1)/w2(1)/w3(2) 累计权重线性选区，每掷 seq/total 各进一。
    local expected = {}
    local seqn, totaln = 2, 2
    for _ = 1, 3 do
        local roll = world_random.hash(7, seqn, totaln, 4)
        local id
        if roll < 1 then
            id = "w1"
        elseif roll < 2 then
            id = "w2"
        else
            id = "w3"
        end
        expected[#expected + 1] = id
        seqn, totaln = seqn + 1, totaln + 1
    end
    H.eq(table.concat(expected, ","), table.concat(actual_seq, ","),
        "重入后三掷与独立重推逐值一致")
    H.eq(5, h.total_triggered(), "total=2+3 精确")
end)

------------------------------------------------------------------
-- ⑪ 基线锚点：once 环终止、try_trigger 返回形状、点/冒号调用不受守卫影响
------------------------------------------------------------------

H.test("⑪ 基线锚点：once 环终止（total=2）与 try_trigger 返回形状/点冒号调用保持", function()
    local _, h = session_with_data(pkg({
        ev("A", { once = true,
            branches = { { when = { type = "always" }, target_event_id = "B" } } }),
        ev("B", { branches = { { when = { type = "always" }, target_event_id = "A" } } }),
    }), { seed = 42 })
    h.trigger_required("A")
    H.eq(2, h.total_triggered(), "once&&seen 终止环基线 total=2 保持（预算不影响合法终止）")

    local _, h2 = session_with_data(pkg({
        ev("w", { trigger = "t1", effects = { set_attributes = { k = 3 } } }),
    }), { seed = 43 })
    local r = h2.try_trigger("t1")
    H.truthy(r ~= nil, "点调用 try_trigger 正常返回")
    H.eq("w", r.event.id, "返回 event.id")
    H.truthy(r.attributes ~= nil and r.attributes.k == 3, "返回 attributes 仅根事件变更键")
    local r2 = h2:try_trigger("t1") -- 冒号调用经同一守卫
    H.truthy(r2 ~= nil and r2.event.id == "w", "冒号调用正常返回")
    H.eq(2, h2.total_triggered(), "两次触发计数精确")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua）
------------------------------------------------------------------

io.write(string.format("TESTS-WORLD-EVENTS-REENTRY PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
