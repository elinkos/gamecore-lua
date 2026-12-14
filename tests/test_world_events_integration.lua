-- tests/test_world_events_integration.lua -- 世界事件端到端集成（合同
-- .zcode/world-events-contract.md §4.3 任务 C / §5.1：C 的 integration 跑真实 A+B——
-- 本文件装配真实 kernel/multi/world_random.lua + kernel/multi/world_events.lua 实体，
-- 不用 B 并行期的夹具 stub）。不接 run_tests.lua（§5.1 接线归集成者）；独立经 lupa
-- 单文件定向运行，文件尾输出 TESTS-WORLD-EVENTS-INTEGRATION 汇总行（收尾协议同
-- test_multi_clock.lua 先例）。
--
-- 用例组（§4.3 清单全覆盖）：
--   ① 静态守卫与加载隔离（清缓存加载真实 A+B 后 FORBIDDEN_LEGACY 十键全 nil +
--      恰 require 白名单扫描）
--   ② 真实 world_random 互证（B 并行期报告的固定向量复算）+ options.random 注入
--      播种恰一次
--   ③ 三事件权重场景确定性序列（真实模块掷点逐点重推互证：Σweight→hash→累计选区）
--   ④ 同 seed 跨会话序列逐值一致（重放确定性）
--   ⑤ 完整触发→存档→multi.restore→同 (seed,action_seq,total) 继续触发序列逐值重现
--      （确定性跨存档）+ seed/action_seq/total 精确保留
--   ⑥ load 期零事件 + save_sections record 顶层 format="multi-game",version=1 +
--      world_events 节形状（§3.3 八键、seen 数组）
--   ⑦ 分支链级联（载荷与次数：via_branch、恰一次发布、once&&seen 链终止）
--   ⑧ 资格闸（age 缺省 0/999 边界、required_flag、include event_seen_any、
--      exclude attribute）
--   ⑨ clock 装配会话对照证零耦合（now 私有计数与 clock 互不串；同 seed 序列一致）
--   ⑩ 坏包矩阵逐条（夹具 BAD_PACKAGES → setup 期 invalid_argument）
--   ⑪ 双会话 game_id 隔离互喂坏档 + 坏档逐条（restore 层 save_invalid）+
--      seed=0 档 restore_seed 兜底（§1.8 经注入源）

local H = require("tests.helpers")
local F = require("tests.fixtures.world_events")
local util = require("kernel.util")

------------------------------------------------------------------
-- 静态守卫工具（test_multi_clock.lua:50-99 同口径）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs({
        "kernel.multi.capability", "kernel.multi.game",
        "kernel.multi.save_sections", "kernel.multi.session_state",
        "kernel.multi.world_random", "kernel.multi.world_events",
    }) do package.loaded[name] = nil end
end

local function read_source(rel_path)
    if type(READER) == "table" and type(READER.read) == "function" then
        return READER.read(rel_path)
    end
    local source = debug.getinfo(1, "S").source:gsub("^@", "")
    local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
    local root = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
    local file = io.open(root .. "/" .. rel_path, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. root .. "/" .. rel_path)
    end
    local text = file:read("*a")
    file:close()
    return text
end

local function scan_requires(src, whitelist, where)
    for mod in src:gmatch("require%(%s*\"([%w%._]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then ok = true break end
        end
        if not ok then
            H.fail(where .. "：require 越界 " .. mod)
        end
    end
end

-- 固定随机源（§4.1：测试注入固定源；next_int 恒返回注入值并计数——播种恰一次断言）。
local function fixed_random(seed_value)
    local calls = 0
    return {
        calls = function() return calls end,
        next_int = function(min_inclusive, max_exclusive)
            calls = calls + 1
            H.truthy(min_inclusive == 1 and max_exclusive == 2147483647,
                "固定源区间应为 [1, 2147483647)")
            return seed_value
        end,
    }
end

clear_cache()
local multi = require("kernel.multi.game")
local world_random = require("kernel.multi.world_random")
local world_events = require("kernel.multi.world_events")

-- 会话组装助手：world_events-only（同 seed 注入）。
local function new_events_session(game_id, package, seed_value, listeners)
    return multi.new_game{
        game_id = game_id,
        capabilities = { world_events.def({ random = fixed_random(seed_value) }) },
        content = F.content(package),
        listeners = listeners,
    }
end

H.test("① 静态守卫：清缓存加载真实 A+B 后十键全 nil；恰 require 白名单扫描", function()
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        H.falsy(package.loaded[name] ~= nil,
            "加载 world_random/world_events/game 后被禁 legacy 模块 " .. name .. " 不得出现")
    end
    H.truthy(package.loaded["kernel.multi.world_random"] ~= nil, "world_random 已加载")
    H.truthy(package.loaded["kernel.multi.world_events"] ~= nil, "world_events 已加载")
    scan_requires(read_source("kernel/multi/world_random.lua"),
        { "kernel.util" }, "world_random.lua")
    scan_requires(read_source("kernel/multi/world_events.lua"),
        { "kernel.util", "kernel.multi.world_random" }, "world_events.lua")
end)

H.test("② 真实 world_random 互证：B 并行期固定向量复算；options.random 播种恰一次", function()
    -- 固定向量（tests/test_multi_world_events.lua 并行期夹具推导；真实模块复算一致
    -- ——A↔B seam 互证，归集成者核对点）。
    H.eq(696617, world_random.hash(1, 0, 0, 1000000), "hash(1,0,0,1e6) 固定向量")
    H.eq(918998, world_random.hash(1, 1, 0, 1000000), "hash(1,1,0,1e6) 固定向量")

    local source = fixed_random(12345)
    local game = multi.new_game{
        game_id = "seed-once",
        capabilities = { world_events.def({ random = source }) },
        content = F.content(F.package_weights()),
    }
    local h = game:capability("world_events")
    H.eq(12345, h:save_data().seed, "setup 期播种恰一次且种子=注入值")
    H.eq(1, source.calls(), "ensure_seed 恰调用随机源一次（seed==0 → 1 起步）")
end)

H.test("③ 三事件权重场景：真实模块掷点逐点重推互证（Σweight→hash→累计选区）", function()
    local game = new_events_session("weights", F.package_weights(), 424242)
    local h = game:capability("world_events")
    local weights = { explore_hint = 30, explore_merchant = 20, explore_ambush = 10 }
    local sequence = {}
    for step = 1, 12 do
        local data = h:save_data()
        -- 重推：资格集三事件（ambush max_occurrences=2 耗尽后剔除——同口径模拟）。
        local eligible, total_weight = {}, 0
        for _, id in ipairs({ "explore_hint", "explore_merchant", "explore_ambush" }) do
            local max_ok = id ~= "explore_ambush" or (h:trigger_count(id) or 0) < 2
            if max_ok then
                eligible[#eligible + 1] = id
                total_weight = total_weight + weights[id]
            end
        end
        local roll = world_random.hash(data.seed, data.action_seq, data.total, total_weight)
        local accum, expected = 0, nil
        for _, id in ipairs(eligible) do
            accum = accum + weights[id]
            if roll < accum then expected = id break end
        end
        local res = h:try_trigger("explore")
        H.truthy(res ~= nil, "第 " .. step .. " 步应有合格事件")
        H.eq(expected, res.event.id,
            "第 " .. step .. " 步实际选中应与真实 world_random 掷点重推一致")
        sequence[#sequence + 1] = res.event.id
    end
    H.eq(12, #sequence, "序列长度 12")
    H.truthy(h:total_triggered() == 12, "total 计数 12")
end)

H.test("④ 同 seed 跨会话序列逐值一致（重放确定性）", function()
    local a = new_events_session("twin-a", F.package_weights(), 987654)
    local b = new_events_session("twin-b", F.package_weights(), 987654)
    local ha, hb = a:capability("world_events"), b:capability("world_events")
    local seq_a, seq_b = {}, {}
    for _ = 1, 12 do
        local ra = ha:try_trigger("explore")
        local rb = hb:try_trigger("explore")
        H.truthy(ra ~= nil and rb ~= nil, "两会话均应命中")
        seq_a[#seq_a + 1] = ra.event.id
        seq_b[#seq_b + 1] = rb.event.id
    end
    H.eq(table.concat(seq_a, ","), table.concat(seq_b, ","),
        "同 (seed,action_seq,total) 推进下两会话序列逐值一致")
end)

H.test("⑤ 完整触发→存档→multi.restore→继续触发序列逐值重现（确定性跨存档）", function()
    local seed_value = 555111
    local a = new_events_session("persist-a", F.package_weights(), seed_value)
    local ha = a:capability("world_events")
    for _ = 1, 5 do ha:try_trigger("explore") end
    local record = a:save()
    local saved = record.sections.world_events.data
    H.eq(seed_value, saved.seed, "存档 seed 精确保留")
    H.eq(5, saved.total, "存档 total 精确保留")
    H.eq(5, saved.action_seq, "存档 action_seq 精确保留")

    -- 对照 twin：不存档一路触发满 12 次。
    local twin = new_events_session("twin-cont", F.package_weights(), seed_value)
    local ht = twin:capability("world_events")
    local full = {}
    for _ = 1, 12 do
        full[#full + 1] = ht:try_trigger("explore").event.id
    end

    -- restore A → 继续 7 次 → 与 twin 的后 7 值逐值一致（对照其 12 值全序列的后缀）。
    local b = multi.restore(record, {
        capabilities = { world_events.def({ random = fixed_random(1) }) },
        content = F.content(F.package_weights()),
    })
    local hb = b:capability("world_events")
    local data = hb:save_data()
    H.eq(seed_value, data.seed, "restore 后 seed 精确保留（注入源不被误用）")
    H.eq(5, data.total, "restore 后 total 精确保留")
    H.eq(5, data.action_seq, "restore 后 action_seq 精确保留")
    local continued = {}
    for _ = 1, 7 do
        continued[#continued + 1] = hb:try_trigger("explore").event.id
    end
    local tail = {}
    for i = 6, 12 do tail[#tail + 1] = full[i] end
    H.eq(table.concat(tail, ","), table.concat(continued, ","),
        "存档断点续跑与不存档对照序列后 7 值逐值一致（同 seed 重放确定性）")
end)

H.test("⑥ load 期零事件 + record 顶层 multi-game 形状 + world_events 节形状", function()
    local a = new_events_session("shape-a", F.package_legal(), 31337)
    local ha = a:capability("world_events")
    ha:try_trigger("ceremony") -- 分支级联：root+child
    local record = a:save()
    H.eq("multi-game", record.format, "record 顶层 format 仍是 multi-game")
    H.eq(1, record.version, "record 顶层 version 仍是 1")
    local sec = record.sections.world_events
    H.truthy(sec ~= nil and sec.version == 1, "world_events 节 version=1")
    local keys = {}
    for key in pairs(sec.data) do keys[#keys + 1] = key end
    table.sort(keys)
    H.eq("action_seq,attributes,counts,last_days,now,seed,seen,total",
        table.concat(keys, ","),
        "节数据形状恰 §3.3 八键（键字节序）")
    H.truthy(util.is_array(sec.data.seen), "seen 为字节序数组")

    local load_events = {}
    local b = multi.restore(record, {
        capabilities = { world_events.def({ random = fixed_random(7) }) },
        content = F.content(F.package_legal()),
        listeners = { function(ev) load_events[#load_events + 1] = ev end },
    })
    H.eq(0, #load_events, "load 期零事件（load_data 纯回填零发布）")
    local hb = b:capability("world_events")
    H.truthy(hb:has_seen("ceremony_root") and hb:has_seen("ceremony_child"),
        "恢复后 seen 并集齐备")
    H.eq(2, hb:total_triggered(), "恢复后 total 保留")
end)

H.test("⑦ 分支链级联：载荷与次数（via_branch、恰一次发布、once&&seen 链终止）", function()
    local published = {}
    local a = new_events_session("branch-a", F.package_legal(), 24680, { function(ev, payload)
        if ev == "world_event_triggered" then
            published[#published + 1] = {
                event_id = payload.event_id, trigger = payload.trigger,
                name = payload.name, description = payload.description,
                via_branch = payload.via_branch,
            }
        end
    end })
    local h = a:capability("world_events")
    local res = h:try_trigger("ceremony")
    H.truthy(res ~= nil and res.event.id == "ceremony_root", "命中根事件")
    H.eq(2, #published, "分支级联恰两次发布（root+child）")
    H.falsy(published[1].via_branch, "根事件 via_branch=false")
    H.truthy(published[2].via_branch, "分支事件 via_branch=true")
    H.eq("ceremony_root", published[1].event_id, "首次发布载荷 event_id=root")
    H.eq("ceremony_child", published[2].event_id, "二次发布载荷 event_id=child")
    H.eq("ceremony", published[1].trigger, "载荷 trigger 字段")
    H.truthy(published[1].name ~= nil and published[1].description ~= nil,
        "载荷 name/description 字段在场")
    H.eq(2, h:total_triggered(), "total=2（级联各计一次）")
    H.truthy(h:has_seen("ceremony_child"), "目标事件已 seen")
    H.eq(3, h:get_attribute("blessing"), "属性增量累加 1+2")

    -- 再次 trigger_required：目标 once&&seen → 链条终止不报错、恰一次发布。
    local before = #published
    h:trigger_required("ceremony_root")
    H.eq(before + 1, #published, "once&&seen 终止：仅根事件一次发布")
    H.eq(3, h:total_triggered(), "链终止后 total=3")
end)

H.test("⑧ 资格闸：age 缺省边界 / required_flag / include seen_any / exclude attribute / cooldown", function()
    local a = new_events_session("gates-a", F.package_legal(), 13579)
    local h = a:capability("world_events")
    -- min_age/max_age 对调用方 age（context.age，缺省 0/999，§1.4 :116-121）：
    -- festival min_age=3、max_age=9。age 缺省（context=nil）= 0 → 低于 min_age。
    H.eq(nil, h:try_trigger("festival"), "age 缺省 0 < min_age 无合格 → nil")
    H.eq(nil, h:try_trigger("festival", { age = 2 }), "age<min_age 无合格 → nil")
    H.truthy(h:try_trigger("festival", { age = 3 }) ~= nil, "age==min_age 可触发（下界含）")
    H.truthy(h:try_trigger("festival", { age = 9 }) ~= nil, "age==max_age 可触发（上界含）")
    H.eq(nil, h:try_trigger("festival", { age = 10 }), "age>max_age 无合格 → nil")
    -- required_flag + include event_seen_any。
    H.eq(nil, h:try_trigger("discover"), "未满足 required_flag → nil")
    H.eq(nil, h:try_trigger("discover", { flag = "initiated" }),
        "flag 满足但 include（ceremony_root 未 seen）不通过 → nil")
    h:trigger_required("ceremony_root")
    H.truthy(h:try_trigger("discover", { flag = "initiated" }) ~= nil,
        "flag+include 均满足 → 触发")
    H.eq(nil, h:try_trigger("discover"), "flag 缺省（context=nil）→ nil")
    -- cooldown 边界（now-last<cooldown 剔除；now-last==cooldown 恢复资格；§1.4）：
    -- now 为引擎私有计数器（§2.4），festival 已 seen（last_days=0）。
    local c = multi.new_game{
        game_id = "gates-cool",
        capabilities = { world_events.def({ random = fixed_random(3) }) },
        content = F.content({ format = "world_events.v1", version = 1, events = {
            { id = "cooldown_event", name = "冷却之事", description = "间歇出现的巡逻。",
              trigger = "patrol", weight = 1, cooldown = 5 },
        } }),
    }
    local hc = c:capability("world_events")
    hc:set_now(10)
    H.truthy(hc:try_trigger("patrol") ~= nil, "冷却事件首次可触发（last_days=10）")
    hc:set_now(12)
    H.eq(nil, hc:try_trigger("patrol"), "now-last=2 < cooldown=5 → nil")
    hc:set_now(15)
    H.truthy(hc:try_trigger("patrol") ~= nil, "now-last=5 == cooldown → 恢复资格（下界含）")
    -- exclude attribute（hp lte 0）：专包定向。
    local b = multi.new_game{
        game_id = "gates-b",
        capabilities = { world_events.def({ random = fixed_random(2) }) },
        content = F.content({ format = "world_events.v1", version = 1, events = {
            { id = "probe_guarded", name = "禁地", description = "伤者止步。",
              trigger = "probe", weight = 1,
              exclude = { type = "attribute", attribute_id = "hp", op = "lte", value = 0 } },
            { id = "giver", name = "补给", description = "回复伤势。",
              trigger = "gift", weight = 1,
              effects = { set_attributes = { hp = 5 } } },
        } }),
    }
    local hb = b:capability("world_events")
    H.eq(nil, hb:try_trigger("probe"), "hp=0 → exclude 命中 → nil")
    hb:trigger_required("giver")
    H.eq(5, hb:get_attribute("hp"), "效果生效 hp=5")
    H.truthy(hb:try_trigger("probe") ~= nil, "hp>0 → exclude 不命中 → 触发")
end)

H.test("⑨ clock 装配会话对照证零耦合：now 私有计数互不串；同 seed 序列一致", function()
    local clock_cap = require("kernel.multi.clock")
    local combo = multi.new_game{
        game_id = "couple-a",
        capabilities = {
            clock_cap.def({}),
            world_events.def({ random = fixed_random(80808) }),
        },
        content = F.content(F.package_weights()),
    }
    local h = combo:capability("world_events")
    local clock = combo:capability("clock")
    H.eq(0, h:now(), "初始 now=0")
    clock:advance_days(5)
    H.eq(0, h:now(), "clock 推进不动 world_events 私有 now（零订阅 clock_changed）")
    h:set_now(7)
    H.eq(7, h:now(), "set_now 写私有计数")
    H.eq(6, clock:snapshot().day, "set_now 不动 clock（默认 1年1月1日 + advance_days(5) → 日=6）")
    -- 同 seed 序列一致（无 clock 会话对照）。
    local plain = new_events_session("couple-b", F.package_weights(), 80808)
    local hp = plain:capability("world_events")
    local seq_combo, seq_plain = {}, {}
    for _ = 1, 10 do
        seq_combo[#seq_combo + 1] = h:try_trigger("explore").event.id
        seq_plain[#seq_plain + 1] = hp:try_trigger("explore").event.id
    end
    H.eq(table.concat(seq_plain, ","), table.concat(seq_combo, ","),
        "world_events+clock 组合与 world_events-only 同 seed 序列逐值一致（零耦合）")
end)

H.test("⑩ 坏包矩阵逐条：setup 期 invalid_argument（装配失败）", function()
    for _, bad in ipairs(F.BAD_PACKAGES) do
        local ok, err = pcall(multi.new_game, {
            game_id = "bad-pkg",
            capabilities = { world_events.def({ random = fixed_random(1) }) },
            content = F.content(bad.package),
        })
        H.falsy(ok, "坏包「" .. bad.name .. "」必须装配失败")
        H.truthy(type(err) == "table" and err.code == "invalid_argument",
            "坏包「" .. bad.name .. "」应 invalid_argument，实际 " .. tostring(err))
        H.truthy(type(err) == "table" and type(err.message) == "string"
            and string.find(err.message, bad.expect, 1, true) ~= nil,
            "坏包「" .. bad.name .. "」消息应含「" .. bad.expect .. "」，实际 "
                .. tostring(type(err) == "table" and err.message or err))
    end
end)

H.test("⑪ 双会话 game_id 隔离互喂坏档 + 坏档逐条 + seed=0 档 restore_seed 兜底", function()
    local a = new_events_session("iso-a", F.package_weights(), 60606)
    local ha = a:capability("world_events")
    ha:try_trigger("explore")
    local record = a:save()
    -- A 档喂显式 game_id=B 会话 → save_invalid（跨游戏隔离）。
    H.expect_error_code("save_invalid", multi.restore, record,
        { game_id = "iso-b", capabilities = { world_events.def({ random = fixed_random(1) }) },
          content = F.content(F.package_weights()) })
    -- 双会话各自存档互不串（同 def 工厂各自 setup）。
    local b = new_events_session("iso-b", F.package_weights(), 60606)
    local hb = b:capability("world_events")
    hb:try_trigger("explore")
    hb:try_trigger("explore")
    H.eq(1, ha:total_triggered(), "A 会话计数不受 B 影响")
    H.eq(2, hb:total_triggered(), "B 会话计数独立")
    -- 坏档逐条（restore 层 save_invalid：消息含字段名与实际值）。
    local function broken(mutate)
        local r = a:save()
        mutate(r.sections.world_events.data)
        return r
    end
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.seed = -1 end),
        { capabilities = { world_events.def({ random = fixed_random(1) }) },
          content = F.content(F.package_weights()) })
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.seen = "x" end),
        { capabilities = { world_events.def({ random = fixed_random(1) }) },
          content = F.content(F.package_weights()) })
    H.expect_error_code("save_invalid", multi.restore, broken(function(d)
        d.mystery = 1 end),
        { capabilities = { world_events.def({ random = fixed_random(1) }) },
          content = F.content(F.package_weights()) })
    -- 有效种子档 restore：随机源只在 setup 播种推进一次，load_data 精确保留不兜底
    -- （注入源调用数 == 1）。
    local valid_source = fixed_random(888)
    local rv = multi.restore(a:save(), {
        capabilities = { world_events.def({ random = valid_source }) },
        content = F.content(F.package_weights()),
    })
    H.eq(60606, rv:capability("world_events"):save_data().seed,
        "有效种子档 restore 精确保留（兜底不触发）")
    H.eq(1, valid_source.calls(), "有效种子档随机源仅 setup 播种推进一次")
    -- seed=0 档（旧档无效种子）→ load_data 经 restore_seed 兜底（§1.8 SaveGame.cs
    -- :257-261 parity）：restore 路径 = setup 播种一次 + load_data 兜底一次，最终
    -- 种子=注入值且确定性。
    local fallback_source = fixed_random(777)
    local r0 = a:save()
    r0.sections.world_events.data.seed = 0
    local c = multi.restore(r0, {
        capabilities = { world_events.def({ random = fallback_source }) },
        content = F.content(F.package_weights()),
    })
    H.eq(777, c:capability("world_events"):save_data().seed, "seed=0 档兜底播种=注入值")
    H.eq(2, fallback_source.calls(), "seed=0 档：setup 播种 + load_data 兜底各推进一次")
end)

------------------------------------------------------------------
-- 独立运行收尾（不接 run_tests.lua；§5.1 接线归集成者。READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-WORLD-EVENTS-INTEGRATION PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
