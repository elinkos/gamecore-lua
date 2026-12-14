-- tests/test_multi_game_integration.lua -- multi_game 通用底座集成端到端验收（集成者）。
-- 依据：合同 .zcode/multi-game-contract.md §3/§4/§5（验收清单 1)-6)）+ 本批集成 ask。
-- 文件名说明：合同 §2 原名单为 tests/test_multi_game.lua，本批 ask 指定端到端文件为
-- tests/test_multi_game_integration.lua（沿用 test_*_integration.lua 命名先例）。
--
-- §5.7 兼容回归（原 238 项全套）不由本文件承担：由编排经 .zcode/verify_multi_game.py
-- 对公共入口 tests/run_tests.lua 恰一次运行核验（基线 20 文件分段保留 + FAIL 0 +
-- PASS >= 238 + 本批专项实际 PASS）。§5.8 kernel/ 现有文件 diff 为空由 mtime 快照核对。
--
-- 共享 Lua 状态说明（§5.1 口径）：run_tests.lua 在同一 Lua 状态内依次 dofile 各测试文件，
-- 既有 legacy 测试（如 test_clock.lua → kernel.clock）已把被禁模块载入 package.loaded。
-- 因此隔离断言采用"清缓存 → 重新加载新入口 → 断言被禁键仍为 nil"：先移除 package.loaded
-- 中全部被禁 legacy 键与 kernel.multi*/fixture 键，再 require kernel.multi.game 并跑
-- new_game/save/restore 全链路，断言被禁键全程为 nil——该断言只可能因新入口自身 require
-- 链拉起 legacy 模块而失败，与此前 legacy 测试的加载无关（被禁键在本文件之后无再消费者，
-- 本文件为清单末位）。

local H = require("tests.helpers")
local util = require("kernel.util")
local capability = require("kernel.multi.capability")
local session_state = require("kernel.multi.session_state")
local save_sections = require("kernel.multi.save_sections")
local multi = require("kernel.multi.game") -- 新通用公开入口（合同 §3.4 唯一路径）
local puzzle_def = require("tests.fixtures.multi_puzzle")
local tycoon_def = require("tests.fixtures.multi_tycoon")

------------------------------------------------------------------
-- 常量与探针
------------------------------------------------------------------

-- 合同 §3.4 硬约束的被禁模块确切键名（package.loaded 键 = require 名）。
local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
local MULTI_MODULES = {
    "kernel.multi.capability", "kernel.multi.game",
    "kernel.multi.save_sections", "kernel.multi.session_state",
}

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

-- 两个异构宿主 content（§4）：puzzle=状态机转移表；tycoon=配方输入计数表。
local PUZZLE_CONTENT = {
    puzzle = {
        initial = "sealed",
        transitions = {
            sealed = { turn = "half", knock = "sealed" },
            half = { turn = "open" },
            open = { reset = "sealed" },
        },
    },
}
local TYCOON_CONTENT = {
    tycoon = {
        recipes = { log = {}, plank = { log = 2 }, gear = { plank = 1 } },
    },
}

-- 生命周期探针 def（§5.3）：记录 setup/teardown 调用序；setup 期做依赖注入探查。
local topo_log, teardown_log, di_probe, late_probe = {}, {}, {}, {}

local function topo_def(name, requires)
    return {
        name = name, version = 1, requires = requires or {},
        setup = function(ctx)
            topo_log[#topo_log + 1] = name
            if name == "alpha" then
                local ok, handle_or_err = pcall(ctx.capability, "beta")
                di_probe.ok = ok and type(handle_or_err) == "table"
                    and handle_or_err.handle_for == "beta"
                local ok2, err2 = pcall(ctx.capability, "late")
                late_probe.code = ok2 and "no-error"
                    or (type(err2) == "table" and err2.code or tostring(err2))
            end
            return {
                handle_for = name,
                teardown = function() teardown_log[#teardown_log + 1] = name end,
            }
        end,
    }
end

------------------------------------------------------------------
-- §5.1 加载期/运行期隔离（确切模块名断言）
------------------------------------------------------------------

H.test("§5.1 新入口加载/new_game/save/restore 全程 package.loaded 无 legacy 模块", function()
    -- 清缓存：被禁模块 + kernel.multi/fixture 全部移除，强制新入口真实重新加载。
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_MODULES) do package.loaded[name] = nil end
    package.loaded["tests.fixtures.multi_puzzle"] = nil
    package.loaded["tests.fixtures.multi_tycoon"] = nil

    local fresh_multi = require("kernel.multi.game")
    H.truthy(type(fresh_multi) == "table" and type(fresh_multi.new_game) == "function",
        "require kernel.multi.game 应返回带 new_game 的入口表")
    assert_forbidden_absent("加载 kernel.multi.game 之后")

    local fresh_puzzle = require("tests.fixtures.multi_puzzle")
    local fresh_tycoon = require("tests.fixtures.multi_tycoon")
    assert_forbidden_absent("加载两个 fixture 之后")

    local pz = fresh_multi.new_game{
        game_id = "iso-pz-1", capabilities = { fresh_puzzle }, content = PUZZLE_CONTENT,
    }
    assert_forbidden_absent("puzzle 会话 new_game 之后")
    local ty = fresh_multi.new_game{
        game_id = "iso-ty-1", capabilities = { fresh_tycoon }, content = TYCOON_CONTENT,
    }
    assert_forbidden_absent("tycoon 会话 new_game 之后")

    local record = pz:save()
    assert_forbidden_absent("game:save 之后")
    local restored = fresh_multi.restore(record, { capabilities = { fresh_puzzle } })
    assert_forbidden_absent("multi.restore 之后")

    -- 正对照：新底座与白名单模块确实在场（防"空转通过"）；被禁键全为 nil 已在上面逐点断言。
    for _, name in ipairs(MULTI_MODULES) do
        H.truthy(package.loaded[name] ~= nil, "package.loaded 应含白名单模块 " .. name)
    end
    H.truthy(package.loaded["kernel.util"] ~= nil, "package.loaded 应含白名单 kernel.util")
    -- 会话可用性对照：两宿主业务 API 真实可用（隔离不等于空壳）。
    H.truthy(pz:capability("puzzle"):apply("turn").success, "隔离会话 puzzle apply 应成功")
    H.truthy(ty:capability("tycoon"):produce("log").success, "隔离会话 tycoon produce 应成功")
    H.eq("iso-pz-1", restored:game_id(), "restore 会话应保留存档 game_id")
end)

------------------------------------------------------------------
-- §5.2 注册期校验与能力门面
------------------------------------------------------------------

H.test("§5.2 重复注册 → duplicate_capability", function()
    H.expect_error_code("duplicate_capability", multi.new_game,
        { game_id = "dup-1", capabilities = { puzzle_def, puzzle_def } })
end)

H.test("§5.2 requires 引用未注册名 → unknown_capability", function()
    local ghost_need = { name = "needs_ghost", version = 1, requires = { "ghost" },
        setup = function() return {} end }
    H.expect_error_code("unknown_capability", multi.new_game,
        { game_id = "uk-1", capabilities = { ghost_need } })
end)

H.test("§5.2 自依赖环 → capability_cycle", function()
    local self_ref = { name = "ouro", version = 1, requires = { "ouro" },
        setup = function() return {} end }
    H.expect_error_code("capability_cycle", multi.new_game,
        { game_id = "cy-1", capabilities = { self_ref } })
end)

H.test("§5.2 registry.get 与 game:capability 门面未知能力 → unknown_capability", function()
    local registry = capability.new()
    capability.register(registry, puzzle_def)
    H.expect_error_code("unknown_capability", capability.get, registry, "nope")
    local game = multi.new_game{ game_id = "g-nope", capabilities = { puzzle_def } }
    H.expect_error_code("unknown_capability", function() return game:capability("nope") end)
end)

H.test("§3.4 new_game 参数校验：game_id 缺失/空串、content 非表", function()
    H.expect_error_code("invalid_argument", multi.new_game, { capabilities = { puzzle_def } })
    H.expect_error_code("invalid_argument", multi.new_game,
        { game_id = "", capabilities = { puzzle_def } })
    H.expect_error_code("invalid_argument", multi.new_game,
        { game_id = "x", capabilities = { puzzle_def }, content = "not-a-table" })
end)

------------------------------------------------------------------
-- §3.2/§5.3 模块依赖拓扑与生命周期
------------------------------------------------------------------

H.test("§3.2 setup_order 拓扑序：依赖先行 + 平局按注册序", function()
    local function mk(name, requires)
        return { name = name, version = 1, requires = requires or {},
            setup = function() return {} end }
    end
    local registry = capability.new()
    -- §3.2 注册期校验：requires 引用未注册名即 unknown_capability，故被依赖者先注册。
    capability.register(registry, mk("gamma"))
    capability.register(registry, mk("beta", { "gamma" }))
    capability.register(registry, mk("alpha", { "beta" }))
    capability.register(registry, mk("delta"))
    H.eq("gamma,beta,alpha,delta", table.concat(capability.setup_order(registry), ","),
        "依赖应先行，平局按注册序")
    local r2 = capability.new()
    capability.register(r2, mk("c"))
    capability.register(r2, mk("a"))
    capability.register(r2, mk("b"))
    H.eq("c,a,b", table.concat(capability.setup_order(r2), ","), "无依赖平局应按注册序")
end)

H.test("§5.3 依赖先行 setup、setup 期依赖注入、未就绪依赖拒绝、shutdown 逆序幂等", function()
    topo_log, teardown_log, di_probe, late_probe = {}, {}, {}, {}
    local game = multi.new_game{
        game_id = "topo-1",
        -- 注册序即依赖序（§3.2 注册期校验）；setup_order 仍应产出依赖先行拓扑序。
        capabilities = { topo_def("gamma"), topo_def("beta", { "gamma" }),
            topo_def("alpha", { "beta" }), topo_def("late") },
    }
    H.eq("gamma,beta,alpha,late", table.concat(topo_log, ","), "setup 应按依赖先行拓扑序")
    H.truthy(di_probe.ok == true, "alpha setup 期 ctx.capability(\"beta\") 应返回 beta handle")
    H.eq("unknown_capability", late_probe.code,
        "alpha setup 期取未 setup 的 late 应 unknown_capability")
    H.truthy(game:capability("gamma").handle_for == "gamma",
        "game:capability 应返回 setup 产物 handle")
    game:shutdown()
    H.eq("late,alpha,beta,gamma", table.concat(teardown_log, ","),
        "shutdown 应逆 setup 序 teardown")
    game:shutdown()
    H.eq(4, #teardown_log, "shutdown 应幂等（二次调用不重复 teardown）")
end)

H.test("§5.3 setup 抛错：逆序回滚已完成能力并原样重抛错误", function()
    topo_log, teardown_log = {}, {}
    local boom = { name = "boom", version = 1, requires = {},
        setup = function() error({ code = "setup_failed", message = "boom" }) end }
    local ok, err = pcall(multi.new_game, { game_id = "rb-1",
        capabilities = { topo_def("probe1"), boom } })
    H.falsy(ok, "boom setup 应使 new_game 失败")
    H.truthy(type(err) == "table" and err.code == "setup_failed",
        "应原样重抛 setup 错误表，实际 " .. tostring(err))
    H.eq("probe1", table.concat(teardown_log, ","), "已完成的 probe1 应被回滚 teardown")
end)

------------------------------------------------------------------
-- §5.4 通用事件（不绑 clock_changed）
------------------------------------------------------------------

H.test("§5.4 通用事件：options.listeners 与 game:on_event/publish 双宿主到达", function()
    local seen_pz, seen_ty = {}, {}
    local pz = multi.new_game{ game_id = "ev-pz", capabilities = { puzzle_def },
        content = PUZZLE_CONTENT,
        listeners = { function(e) seen_pz[#seen_pz + 1] = "opts:" .. e end } }
    local ty = multi.new_game{ game_id = "ev-ty", capabilities = { tycoon_def },
        content = TYCOON_CONTENT,
        listeners = { function(e) seen_ty[#seen_ty + 1] = "opts:" .. e end } }
    pz:on_event(function(e, p) seen_pz[#seen_pz + 1] = "on:" .. e .. "="
        .. tostring(p and p.step) end)
    pz:publish("puzzle_cmd_done", { step = 7 })
    ty:publish("tycoon_produced", { product = "log" })
    H.eq("opts:puzzle_cmd_done|on:puzzle_cmd_done=7", table.concat(seen_pz, "|"),
        "puzzle 会话事件应到达两类监听器并携带 payload")
    H.eq("opts:tycoon_produced", table.concat(seen_ty, "|"),
        "tycoon 会话事件应到达构造期监听器")
    -- 会话总线单元：session_state.on_event/publish 直连一致。
    local st = session_state.new()
    local got = {}
    session_state.on_event(st, function(e, p) got[#got + 1] = e .. "/" .. tostring(p.k) end)
    session_state.publish(st, "e1", { k = "v" })
    H.eq("e1/v", got[1], "session_state.publish 应通知监听器")
end)

H.test("§5.4 能力 setup 期经 ctx.state 总线发布，构造期即到达", function()
    local seen = {}
    local publisher = { name = "publisher", version = 1, requires = {},
        setup = function(ctx)
            session_state.publish(ctx.state, "cap_ready", { cap = "publisher" })
            return {}
        end }
    multi.new_game{ game_id = "ev-2", capabilities = { publisher },
        listeners = { function(e, p) seen[#seen + 1] = e .. ":" .. tostring(p.cap) end } }
    H.eq("cap_ready:publisher", seen[1], "setup 期发布应到达构造期监听器")
end)

------------------------------------------------------------------
-- §5.5 两宿主各自完整状态转换 / 存读往返
------------------------------------------------------------------

H.test("§5.5 puzzle 完整状态转换与存读往返（读档续玩 + fixture 调用序）", function()
    local game = multi.new_game{ game_id = "pz-001", capabilities = { puzzle_def },
        content = PUZZLE_CONTENT }
    local h = game:capability("puzzle")
    local r1 = h:apply("knock")
    H.truthy(r1.success and r1.state == "sealed", "knock 应为合法自环转移")
    local rb = h:apply("push")
    H.falsy(rb.success, "无去向命令应拒绝且不计步")
    H.eq("unknown_command", rb.code, "拒绝码应为 unknown_command")
    local r2 = h:apply("turn")
    H.truthy(r2.success and r2.state == "half", "turn: sealed→half")
    local r3 = h:apply("turn")
    H.truthy(r3.success and r3.state == "open", "turn: half→open")
    H.eq(3, r3.moves, "拒绝不计步：knock + 2×turn 后 moves=3")
    local view = h:state_view()
    H.truthy(view.state == "open" and view.moves == 3, "state_view 应反映 live 状态")

    local record = game:save()
    H.eq("multi-game", record.format, "record.format")
    H.eq(1, record.version, "record.version")
    H.eq("pz-001", record.game_id, "record.game_id")
    H.truthy(record.sections.puzzle ~= nil and record.sections.puzzle.version == 1,
        "sections.puzzle 节版本=能力当前 version")
    H.truthy(record.output == nil, "通用输出缓冲 output 不参与存档")

    -- 读档带 content（合同 §3.4 冻结形状 + 任务A options.content 扩展）：视图一致并续玩。
    local game2 = multi.restore(record,
        { capabilities = { puzzle_def }, content = PUZZLE_CONTENT })
    local h2 = game2:capability("puzzle")
    local view2 = h2:state_view()
    H.eq(view.state, view2.state, "restore 后状态一致")
    H.eq(view.moves, view2.moves, "restore 后步数一致")
    local r4 = h2:apply("reset")
    H.truthy(r4.success and r4.state == "sealed" and r4.moves == 4,
        "读档后可继续完整状态转换")
    H.eq("setup,validate,load_data", table.concat(h2.calls, ","),
        "restore 会话生命周期序 setup→validate→load_data（fixture 记录）")

    -- 读档不带 content（合同 §3.4 冻结签名原样）：视图一致；规则缺失按 fixture 降级。
    local game3 = multi.restore(record, { capabilities = { puzzle_def } })
    local view3 = game3:capability("puzzle"):state_view()
    H.eq(view.state, view3.state, "无 content 读档视图仍一致")
    local rb2 = game3:capability("puzzle"):apply("turn")
    H.falsy(rb2.success, "无 content 读档无法查转移表")
    H.eq("rules_missing", rb2.code, "降级码 rules_missing")

    game:shutdown()
    H.eq("setup,save_data,teardown", table.concat(game:capability("puzzle").calls, ","),
        "原会话生命周期序 setup→save_data→teardown（fixture 记录）")
end)

H.test("§5.5 tycoon 生产计数与存读往返（读档继续生产）", function()
    local game = multi.new_game{ game_id = "ty-001", capabilities = { tycoon_def },
        content = TYCOON_CONTENT }
    local h = game:capability("tycoon")
    local rbad = h:produce("plank")
    H.falsy(rbad.success, "缺料应拒绝")
    H.eq("insufficient_inputs", rbad.code, "拒绝码应为 insufficient_inputs")
    H.eq(0, h:counts_view().produced, "拒绝不改计数")
    H.eq("unknown_recipe", h:produce("widget").code, "未知配方拒绝")
    H.truthy(h:produce("log").success, "空输入配方 log 可采集")
    H.falsy(h:produce("plank").success, "log=1<2 仍缺料")
    H.truthy(h:produce("log").success, "二次采集")
    local rp = h:produce("plank")
    H.truthy(rp.success and rp.product == "plank", "2×log→plank 成功")
    local rg = h:produce("gear")
    H.truthy(rg.success and rg.product == "gear", "plank→gear 成功")
    local view = h:counts_view()
    H.eq(0, view.counts.log, "投入应扣减")
    H.eq(0, view.counts.plank, "plank 已消耗")
    H.eq(1, view.counts.gear, "gear 累加")
    H.eq(4, view.produced, "累计生产次数")

    local record = game:save()
    H.truthy(record.sections.tycoon ~= nil and record.sections.tycoon.version == 1,
        "sections.tycoon 节版本=能力当前 version")
    local game2 = multi.restore(record,
        { capabilities = { tycoon_def }, content = TYCOON_CONTENT })
    local view2 = game2:capability("tycoon"):counts_view()
    H.eq(view.counts.log, view2.counts.log, "restore 后 counts.log 一致")
    H.eq(view.counts.gear, view2.counts.gear, "restore 后 counts.gear 一致")
    H.eq(view.produced, view2.produced, "restore 后 produced 一致")
    local r5 = game2:capability("tycoon"):produce("log")
    H.truthy(r5.success and r5.produced == 5, "读档后继续生产并累计")

    local game3 = multi.restore(record, { capabilities = { tycoon_def } })
    H.eq(view.produced, game3:capability("tycoon"):counts_view().produced,
        "无 content 读档视图一致")
    H.eq("rules_missing", game3:capability("tycoon"):produce("log").code,
        "无 content 生产降级 rules_missing")
end)

H.test("混合会话：puzzle+tycoon 异构能力同会话并存、双节存读往返", function()
    local game = multi.new_game{ game_id = "mix-1",
        capabilities = { puzzle_def, tycoon_def },
        content = { puzzle = PUZZLE_CONTENT.puzzle, tycoon = TYCOON_CONTENT.tycoon } }
    game:capability("puzzle"):apply("turn")
    game:capability("tycoon"):produce("log")
    local view_p = game:capability("puzzle"):state_view()
    local view_t = game:capability("tycoon"):counts_view()
    local record = game:save()
    H.truthy(record.sections.puzzle ~= nil and record.sections.tycoon ~= nil,
        "异构双节俱在档中")
    local back = multi.restore(record,
        { capabilities = { puzzle_def, tycoon_def },
          content = { puzzle = PUZZLE_CONTENT.puzzle, tycoon = TYCOON_CONTENT.tycoon } })
    H.eq(view_p.state, back:capability("puzzle"):state_view().state, "puzzle 节回填一致")
    H.eq(view_t.produced, back:capability("tycoon"):counts_view().produced,
        "tycoon 节回填一致")
end)

H.test("会话隔离：同一 def 两会话互不串扰；跨 game_id 喂档必拒", function()
    local a = multi.new_game{ game_id = "iso-A", capabilities = { puzzle_def },
        content = PUZZLE_CONTENT }
    local b = multi.new_game{ game_id = "iso-B", capabilities = { puzzle_def },
        content = PUZZLE_CONTENT }
    a:capability("puzzle"):apply("turn")
    a:capability("puzzle"):apply("turn")
    b:capability("puzzle"):apply("turn")
    H.eq("open", a:capability("puzzle"):state_view().state, "会话 A 自行推进")
    H.eq("half", b:capability("puzzle"):state_view().state, "会话 B 不受 A 影响")
    H.eq(1, b:capability("puzzle"):state_view().moves, "会话 B 步数独立")
    local rec_a = a:save()
    H.eq("iso-A", rec_a.game_id, "存档应携带来源会话 game_id")
    H.expect_error_code("save_invalid", multi.restore, rec_a,
        { capabilities = { puzzle_def }, game_id = "iso-B", content = PUZZLE_CONTENT })
    local back = multi.restore(rec_a,
        { capabilities = { puzzle_def }, content = PUZZLE_CONTENT })
    H.eq("open", back:capability("puzzle"):state_view().state, "同 game_id 读回一致")
end)

------------------------------------------------------------------
-- §5.6/§3.5 坏档逐条拒绝（消息含字段名与实际值）
------------------------------------------------------------------

local function fresh_puzzle_record(game_id)
    local game = multi.new_game{ game_id = game_id, capabilities = { puzzle_def },
        content = PUZZLE_CONTENT }
    game:capability("puzzle"):apply("turn")
    return game:save()
end

H.test("§5.6 坏档：record 非表 / format / version / game_id 不匹配 → save_invalid", function()
    local rec = fresh_puzzle_record("bad-1")
    local e1 = H.expect_error_code("save_invalid", multi.restore, nil,
        { capabilities = { puzzle_def } })
    H.contains({ e1.message or "" }, "record", "消息应含字段名 record")
    local bad_format = util.deepcopy(rec)
    bad_format.format = "rpg-legacy"
    local e2 = H.expect_error_code("save_invalid", multi.restore, bad_format,
        { capabilities = { puzzle_def } })
    H.contains({ e2.message or "" }, "format", "消息应含字段名 format")
    local bad_version = util.deepcopy(rec)
    bad_version.version = 2
    local e3 = H.expect_error_code("save_invalid", multi.restore, bad_version,
        { capabilities = { puzzle_def } })
    H.contains({ e3.message or "" }, "version", "消息应含字段名 version")
    local e4 = H.expect_error_code("save_invalid", multi.restore, rec,
        { capabilities = { puzzle_def }, game_id = "other-game" })
    H.contains({ e4.message or "" }, "game_id", "消息应含字段名 game_id")
end)

H.test("§5.6 坏档：sections 非表 / 已注册节缺失 / 未知节 / 节非表 → save_invalid", function()
    local rec = fresh_puzzle_record("bad-2")
    local no_sections = util.deepcopy(rec)
    no_sections.sections = nil
    local e1 = H.expect_error_code("save_invalid", multi.restore, no_sections,
        { capabilities = { puzzle_def } })
    H.contains({ e1.message or "" }, "sections", "消息应含字段名 sections")
    local missing = util.deepcopy(rec)
    missing.sections.puzzle = nil
    local e2 = H.expect_error_code("save_invalid", multi.restore, missing,
        { capabilities = { puzzle_def } })
    H.contains({ e2.message or "" }, "缺失", "消息应含缺失语义")
    H.contains({ e2.message or "" }, "puzzle", "消息应含缺失节名")
    local unknown = util.deepcopy(rec)
    unknown.sections.ghost = { version = 1, data = {} }
    local e3 = H.expect_error_code("save_invalid", multi.restore, unknown,
        { capabilities = { puzzle_def } })
    H.contains({ e3.message or "" }, "ghost", "消息应含未知节名")
    local not_table = util.deepcopy(rec)
    not_table.sections.puzzle = 42
    local e4 = H.expect_error_code("save_invalid", multi.restore, not_table,
        { capabilities = { puzzle_def } })
    H.contains({ e4.message or "" }, "sections", "消息应含字段名 sections")
end)

H.test("§5.6 坏档：节 version 不符 / data 非表 / validate 拒绝 → save_invalid", function()
    local rec = fresh_puzzle_record("bad-3")
    local bad_sec_version = util.deepcopy(rec)
    bad_sec_version.sections.puzzle.version = 2
    local e1 = H.expect_error_code("save_invalid", multi.restore, bad_sec_version,
        { capabilities = { puzzle_def } })
    H.contains({ e1.message or "" }, "version", "消息应含字段名 version")
    local bad_data = util.deepcopy(rec)
    bad_data.sections.puzzle.data = "oops"
    local e2 = H.expect_error_code("save_invalid", multi.restore, bad_data,
        { capabilities = { puzzle_def } })
    H.contains({ e2.message or "" }, "data", "消息应含字段名 data")
    local bad_state = util.deepcopy(rec)
    bad_state.sections.puzzle.data = { moves = 0 } -- 缺 state 字段 → 能力 validate 拒绝
    local e3 = H.expect_error_code("save_invalid", multi.restore, bad_state,
        { capabilities = { puzzle_def } })
    H.contains({ e3.message or "" }, "state", "消息应含 validate 指出的字段名 state")

    local tyrec
    do
        local g = multi.new_game{ game_id = "bad-ty", capabilities = { tycoon_def },
            content = TYCOON_CONTENT }
        g:capability("tycoon"):produce("log")
        tyrec = g:save()
    end
    local bad_counts = util.deepcopy(tyrec)
    bad_counts.sections.tycoon.data = { counts = "x", produced = 0 }
    local e4 = H.expect_error_code("save_invalid", multi.restore, bad_counts,
        { capabilities = { tycoon_def } })
    H.contains({ e4.message or "" }, "counts", "消息应含 validate 指出的字段名 counts")
end)

H.test("§3.5 整体拒绝：任一节失败则全部不回填（白盒经 save_sections.restore）", function()
    local expose_def = { name = "expose", version = 1, requires = {},
        setup = function(ctx) return { state_ref = ctx.state } end }
    local game = multi.new_game{ game_id = "wb-1", capabilities = { expose_def } }
    local st = game:capability("expose").state_ref
    local sec = session_state.section_data(st, "expose")
    sec.marker = "before"
    local defs = { expose_def }
    local handles = { expose = game:capability("expose") }
    local bad = { format = "multi-game", version = 1, game_id = "wb-1",
        sections = { expose = { version = 1, data = { marker = "after" } },
            ghost = { version = 1, data = {} } } }
    H.expect_error_code("save_invalid", save_sections.restore, bad, st, "wb-1", defs,
        handles, nil)
    H.truthy(session_state.section_data(st, "expose") == sec, "坏档不得替换节表")
    H.eq("before", sec.marker, "坏档不得部分回填")
    local good = { format = "multi-game", version = 1, game_id = "wb-1",
        sections = { expose = { version = 1, data = { marker = "after" } } } }
    save_sections.restore(good, st, "wb-1", defs, handles, nil)
    H.eq("after", session_state.section_data(st, "expose").marker, "合法档回填生效")
end)

H.test("§3.5 导出回退：无 save_data 的能力以其私有节深拷贝入档", function()
    local expose_def2 = { name = "expose2", version = 1, requires = {},
        setup = function(ctx) return { state_ref = ctx.state } end }
    local game = multi.new_game{ game_id = "wb-2", capabilities = { expose_def2 } }
    local st = game:capability("expose2").state_ref
    session_state.section_data(st, "expose2").note = "fallback"
    local record = game:save()
    H.eq("fallback", record.sections.expose2.data.note, "无 save_data 应回退私有节")
    H.truthy(record.output == nil, "output 不参与存档")
end)

------------------------------------------------------------------
-- §3.3 session_state 单元 / §3.4 content 透传 / 并存
------------------------------------------------------------------

H.test("§3.3 session_state：懒建私有节 / output 400 限幅 / 非法节名", function()
    local st = session_state.new()
    H.truthy(type(st.sections) == "table" and type(st.output) == "table"
        and type(st.listeners) == "table", "new() 应返回 sections/output/listeners")
    local a = session_state.section_data(st, "capA")
    H.truthy(session_state.section_data(st, "capA") == a, "同能力重复取节应同表（懒建）")
    H.truthy(st.sections.capA == a, "节应挂在 sections 下")
    for i = 1, 405 do
        session_state.append_output(st, { "l" .. i })
    end
    H.eq(400, #st.output, "输出缓冲应限幅 400")
    H.eq("l6", st.output[1], "超限丢弃最旧行")
    H.eq("l405", st.output[400], "最新行保留")
    H.expect_error_code("invalid_argument", session_state.section_data, st, "")
end)

H.test("§3.4 content 原样入 ctx：不做三文档校验、按引用透传", function()
    local captured = {}
    local probe = { name = "probe", version = 1, requires = {},
        setup = function(ctx) captured.content = ctx.content; return {} end }
    local weird = { anything = true,
        note = "无 game_config/mud_rooms/story_segments 键，底座不校验" }
    local game = multi.new_game{ game_id = "ct-1", capabilities = { probe },
        content = weird }
    H.truthy(captured.content == weird, "content 应按引用原样透传（不复制不校验）")
    H.eq("ct-1", game:game_id(), "game:game_id 应返回会话 id")
end)

H.test("并存：legacy 门面 kernel.init 与新入口 kernel.multi.game 同进程共存", function()
    local rpg = require("kernel.init")
    H.truthy(type(rpg.new_session) == "function" and type(rpg.restore) == "function",
        "legacy 门面 new_session/restore 应在场（238 兼容回归由全套承担）")
    H.truthy(type(multi.new_game) == "function" and type(multi.restore) == "function",
        "新通用入口 new_game/restore 应在场")
    local g = multi.new_game{ game_id = "co-1", capabilities = { puzzle_def },
        content = PUZZLE_CONTENT }
    H.truthy(g:capability("puzzle"):apply("turn").success, "并存状态下新入口仍可建会话")
end)
