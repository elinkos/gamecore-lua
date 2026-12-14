-- tests/test_multi_game_hardening.lua -- multi_game 通用底座三项加固回归（加固批）。
-- 依据：本批加固 ask（三项缺陷上轮已独立复现，改码前探针证据记录于
-- MULTI-GAME-HANDOFF.md §7；合同 .zcode/multi-game-contract.md 冻结不动，必要契约
-- 澄清同见 handoff，不伪造冻结）。
--   H1 restore 坏档缺 game_id 曾以 invalid_argument 抢先（save_sections.restore 的
--      game_id 前置 util.expect），混淆"坏档"与"调用方参数错误"两类失败；
--   H2 回填按节名字典序（save_sections.restore 回填循环 ipairs(sorted names)）而非
--      依赖拓扑序，依赖方 load_data 读不到前置已恢复状态；且 load_data 中途失败
--      无整体回滚（已替换节残留）；
--   H3 def 结构字段未快照（capability.register 原表入册、game.lua def_list 持原表
--      引用），宿主注册后改 name/version/requires 污染现有会话存档。
-- 标注约定：[回归] 用例在加固前代码上必 FAIL（缺陷证明）；[守卫] 用例在加固前后
-- 均应 PASS（钉住既有语义，防加固回退）。加固前实际 FAIL 输出见 handoff §7.1。
--
-- 共享 Lua 状态说明：本文件在 run_tests.lua 清单中位于 test_multi_game_integration.lua
-- 之后，package.loaded 为暖态；本文件不做加载隔离断言（§5.1 归集成文件承担），
-- 各用例自建 def/record，不共享会话。

local H = require("tests.helpers")
local util = require("kernel.util")
local capability = require("kernel.multi.capability")
local multi = require("kernel.multi.game")
local session_state = require("kernel.multi.session_state")
local save_sections = require("kernel.multi.save_sections")
local puzzle_def = require("tests.fixtures.multi_puzzle")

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

local function puzzle_record(game_id)
    local game = multi.new_game{ game_id = game_id, capabilities = { puzzle_def },
        content = PUZZLE_CONTENT }
    game:capability("puzzle"):apply("turn")
    return game:save()
end

------------------------------------------------------------------
-- H1 restore 坏档缺 game_id 统一 save_invalid；显式 options 参数错误仍 invalid_argument
------------------------------------------------------------------

H.test("[回归] §H1 坏档 record.game_id 缺失/空串/非字符串 → save_invalid", function()
    local rec = puzzle_record("hb-id-1")
    local rec_no_id = util.deepcopy(rec)
    rec_no_id.game_id = nil
    local e1 = H.expect_error_code("save_invalid", multi.restore, rec_no_id,
        { capabilities = { puzzle_def } })
    H.contains({ e1.message or "" }, "game_id", "消息应含字段名 game_id")
    local rec_blank = util.deepcopy(rec)
    rec_blank.game_id = ""
    local e2 = H.expect_error_code("save_invalid", multi.restore, rec_blank,
        { capabilities = { puzzle_def } })
    H.contains({ e2.message or "" }, "game_id", "消息应含字段名 game_id")
    local rec_bad_type = util.deepcopy(rec)
    rec_bad_type.game_id = 42
    local e3 = H.expect_error_code("save_invalid", multi.restore, rec_bad_type,
        { capabilities = { puzzle_def } })
    H.contains({ e3.message or "" }, "game_id", "消息应含字段名 game_id 与实际值")
    H.contains({ e3.message or "" }, "42", "消息应含实际值 42")
end)

H.test("[守卫] §H1 显式 options 参数错误仍 invalid_argument；显式覆盖缺档仍 save_invalid", function()
    local rec = puzzle_record("hb-id-2")
    -- 显式 options.game_id 非非空字符串 → 调用方参数错误 → invalid_argument（语义保持）
    local e1 = H.expect_error_code("invalid_argument", multi.restore, rec,
        { capabilities = { puzzle_def }, game_id = 42 })
    H.contains({ e1.message or "" }, "game_id", "消息应含字段名 game_id")
    H.expect_error_code("invalid_argument", multi.restore, rec,
        { capabilities = { puzzle_def }, game_id = "" })
    H.expect_error_code("invalid_argument", multi.restore, rec, nil)
    -- options 表缺失 → invalid_argument（语义保持）
    -- 显式覆盖 + 存档缺 game_id → 不匹配分支 → save_invalid（语义保持）
    local rec_no_id = util.deepcopy(rec)
    rec_no_id.game_id = nil
    local e2 = H.expect_error_code("save_invalid", multi.restore, rec_no_id,
        { capabilities = { puzzle_def }, game_id = "override-x" })
    H.contains({ e2.message or "" }, "game_id", "不匹配消息应含字段名 game_id")
    -- 显式正确 game_id 正常读档（防线：新前置校验不误伤合法路径）
    local back = multi.restore(rec, { capabilities = { puzzle_def }, game_id = "hb-id-2" })
    H.eq("hb-id-2", back:game_id(), "显式 game_id 应成为会话身份")
end)

------------------------------------------------------------------
-- H2 回填按依赖拓扑序（非字典序）；先校验后加载；load_data 失败整体弃置
------------------------------------------------------------------

-- 拓扑探针能力工厂：记录 validate/load_data 调用序到共享 topo_log；
-- load_data 将 data 拷入能力私有节后可选执行 extra(st, section)。
local topo_log = {}

local function topo_cap(name, requires, extra)
    return {
        name = name, version = 1, requires = requires or {},
        setup = function(ctx)
            local handle = {}
            function handle.validate(data)
                topo_log[#topo_log + 1] = "validate:" .. name
                if not util.is_table(data) or not util.is_nonempty_string(data.marker) then
                    return name .. " 存档缺少 marker 字段（应为非空字符串）"
                end
                return nil
            end
            function handle.load_data(st, data)
                topo_log[#topo_log + 1] = "load:" .. name
                local section = session_state.section_data(st, name)
                for key in pairs(section) do section[key] = nil end
                for key, value in pairs(data) do section[key] = util.deepcopy(value) end
                if extra ~= nil then extra(st, section) end
            end
            function handle.view()
                return util.deepcopy(session_state.section_data(ctx.state, name))
            end
            return handle
        end,
    }
end

local function load_entries()
    local loads = {}
    for _, entry in ipairs(topo_log) do
        if string.sub(entry, 1, 5) == "load:" then
            loads[#loads + 1] = string.sub(entry, 6)
        end
    end
    return loads
end

H.test("[回归] §H2 回填拓扑序：反字典序依赖 + load_data 读取前置已恢复状态", function()
    topo_log = {}
    local zbase = topo_cap("zbase", {})
    local adep = topo_cap("adep", { "zbase" }, function(st, section)
        section.derived = (st.sections.zbase or {}).marker
    end)
    -- 注册期 requires 校验要求被依赖者先注册（数组序 [zbase, adep]）；
    -- 节名字典序则是 adep < zbase，与拓扑序相反（反字典序依赖）。
    local record = { format = "multi-game", version = 1, game_id = "hb-topo-1",
        sections = { adep = { version = 1, data = { marker = "A" } },
                     zbase = { version = 1, data = { marker = "Z" } } } }
    local game = multi.restore(record, { capabilities = { zbase, adep } })
    H.eq("zbase,adep", table.concat(load_entries(), ","),
        "load_data 应按依赖拓扑序（zbase 先行），而非节名字典序（adep,zbase）")
    local validates = 0
    for _, entry in ipairs(topo_log) do
        if string.sub(entry, 1, 9) == "validate:" then
            validates = validates + 1
        end
    end
    H.eq(2, validates, "两节 validate 均应执行")
    local first_load = nil
    for i, entry in ipairs(topo_log) do
        if string.sub(entry, 1, 5) == "load:" and first_load == nil then
            first_load = i
        end
    end
    H.truthy(first_load ~= nil and first_load > 2, "全部节校验应先于首次 load_data")
    local view = game:capability("adep").view()
    H.eq("Z", view.derived, "adep 的 load_data 应读到前置 zbase 已恢复的 marker")
    H.eq("A", view.marker, "adep 自身 data 原样回填")
    H.eq("Z", game:capability("zbase").view().marker, "zbase data 原样回填")
end)

H.test("[守卫] §H2 所有节先校验后加载：任一节校验失败则零次 load_data", function()
    topo_log = {}
    local zbase = topo_cap("zbase", {})
    local adep = topo_cap("adep", { "zbase" })
    local record = { format = "multi-game", version = 1, game_id = "hb-topo-2",
        sections = { adep = { version = 1, data = { marker = 42 } }, -- 校验失败
                     zbase = { version = 1, data = { marker = "Z" } } } }
    local e = H.expect_error_code("save_invalid", multi.restore, record,
        { capabilities = { zbase, adep } })
    H.contains({ e.message or "" }, "marker", "消息应含能力 validate 指出的字段")
    for _, entry in ipairs(topo_log) do
        H.neq("load", string.sub(entry, 1, 4), "校验失败不得进入任何 load_data")
    end
    H.truthy(#topo_log >= 1, "validate 应至少被调用（先校验）")
end)

H.test("[回归] §H2 load_data 失败整体弃置：错误原样抛出、会话状态无部分回填残留", function()
    topo_log = {}
    local state_probe = {}
    -- a_ok 正常回填；z_boom 的 load_data 注入抛错（失败发生在回填中段）。
    -- 两能力 setup 均捕获 ctx.state（失败会话被弃置，仍可断言其状态无残留）。
    local a_ok_def = topo_cap("a_ok", {})
    local inner_setup = a_ok_def.setup
    a_ok_def.setup = function(ctx)
        state_probe[#state_probe + 1] = ctx.state
        return inner_setup(ctx)
    end
    local z_boom_def = { name = "z_boom", version = 1, requires = { "a_ok" },
        setup = function(ctx)
            state_probe[#state_probe + 1] = ctx.state
            local handle = {}
            function handle.validate(data)
                topo_log[#topo_log + 1] = "validate:z_boom"
                if not util.is_table(data) or not util.is_nonempty_string(data.marker) then
                    return "z_boom 存档缺少 marker 字段"
                end
                return nil
            end
            function handle.load_data(st, data)
                topo_log[#topo_log + 1] = "load:z_boom"
                error({ code = "load_failed", message = "z_boom load_data 注入失败" })
            end
            return handle
        end }
    local record = { format = "multi-game", version = 1, game_id = "hb-topo-3",
        sections = { a_ok = { version = 1, data = { marker = "A" } },
                     z_boom = { version = 1, data = { marker = "B" } } } }
    local ok, err = pcall(multi.restore, record,
        { capabilities = { a_ok_def, z_boom_def } })
    H.falsy(ok, "z_boom load_data 抛错应使 restore 整体失败")
    H.truthy(type(err) == "table" and err.code == "load_failed",
        "应原样重抛 load_data 错误，实际 " .. tostring(err))
    H.truthy(type(state_probe[1]) == "table" and state_probe[1] == state_probe[2],
        "两能力 setup 应共享同一会话 state")
    -- 整体弃置：失败会话的状态无任何节回填残留（setup 期未建节，回填须已回滚）。
    for name in pairs(state_probe[1].sections) do
        H.fail("restore 失败后 state.sections 不应残留节：" .. tostring(name))
    end
    local joined = table.concat(topo_log, ",")
    H.truthy(string.find(joined, "load:a_ok", 1, true) ~= nil,
        "a_ok 的 load_data 应已执行（失败发生在回填中段，非校验期）")
    H.truthy(string.find(joined, "load:z_boom", 1, true) ~= nil,
        "z_boom 的 load_data 应已执行并抛错")
end)

H.test("[回归] §H2 白盒：load_data 中途失败回滚已替换节（save_sections.restore 直调）", function()
    local load_calls = {}
    local ok_cap = { name = "a_ok", version = 1, requires = {},
        setup = function()
            return { load_data = function(st)
                load_calls[#load_calls + 1] = "a_ok"
                session_state.section_data(st, "a_ok").loaded = true
            end }
        end }
    local boom_cap = { name = "z_boom", version = 1, requires = { "a_ok" },
        setup = function()
            return { load_data = function()
                load_calls[#load_calls + 1] = "z_boom"
                error({ code = "load_failed", message = "z_boom load_data 注入失败" })
            end }
        end }
    local st = session_state.new()
    session_state.section_data(st, "a_ok").origin = "keep"
    session_state.section_data(st, "z_boom").origin = "keep"
    local a_ok_before = st.sections.a_ok
    local z_boom_before = st.sections.z_boom
    local defs = { ok_cap, boom_cap }
    local handles = { a_ok = ok_cap.setup({ state = st }),
                      z_boom = boom_cap.setup({ state = st }) }
    local record = { format = "multi-game", version = 1, game_id = "hb-topo-4",
        sections = { a_ok = { version = 1, data = { marker = "A" } },
                     z_boom = { version = 1, data = { marker = "B" } } } }
    local ok, err = pcall(save_sections.restore, record, st, "hb-topo-4", defs, handles, nil)
    H.falsy(ok, "z_boom load_data 抛错应使 restore 失败")
    H.truthy(type(err) == "table" and err.code == "load_failed", "应原样重抛 load_data 错误")
    H.eq("a_ok,z_boom", table.concat(load_calls, ","),
        "回填序应拓扑（a_ok 先行），失败发生在已成功回填一节之后")
    H.truthy(st.sections.a_ok == a_ok_before, "失败后 a_ok 节应回滚为原表")
    H.eq("keep", st.sections.a_ok.origin, "失败后 a_ok 节内容应回滚（不得残留回填值）")
    H.truthy(st.sections.z_boom == z_boom_before, "失败后 z_boom 节应回滚为原表")
    H.eq("keep", st.sections.z_boom.origin, "失败后 z_boom 节内容应回滚")
end)

------------------------------------------------------------------
-- H3 def 结构字段注册即快照（函数保持引用；content 透传约定不擅改）
------------------------------------------------------------------

H.test("[回归] §H3 def 结构字段快照：注册后改 name/version 不污染现有会话存档", function()
    local snap_def = { name = "snap", version = 1, requires = {},
        setup = function(ctx) return { state_ref = ctx.state } end }
    local game = multi.new_game{ game_id = "hb-snap-1", capabilities = { snap_def } }
    session_state.section_data(game:capability("snap").state_ref, "snap").origin = "ok"
    -- 注册后篡改结构字段（宿主误用场景）
    snap_def.name = "hijack"
    snap_def.version = 9
    snap_def.requires = { "ghost-missing" }
    local record = game:save()
    H.truthy(record.sections.snap ~= nil, "存档节应保持注册时能力名 snap")
    H.eq(1, record.sections.snap.version, "存档节版本应为注册时 version=1")
    H.eq("ok", record.sections.snap.data.origin, "存档 data 不受 def 篡改影响")
    H.truthy(record.sections.hijack == nil, "存档不得出现篡改后的节名")
    -- 现有会话继续可用：门面、身份与关停不受 def 篡改影响
    H.eq("hb-snap-1", game:game_id(), "会话身份不变")
    H.truthy(game:capability("snap") ~= nil, "game:capability 应仍按注册名取 handle")
    game:shutdown()
    -- 快照存档可用原始形状 def 正常读档
    local back = multi.restore(record, { capabilities = { { name = "snap", version = 1,
        requires = {}, setup = function(ctx) return { state_ref = ctx.state } end } } })
    H.eq("ok", session_state.section_data(back:capability("snap").state_ref, "snap").origin,
        "快照存档可被原始形状 def 读档")
end)

H.test("[回归] §H3 def.requires 快照：注册后篡改 requires 不入注册表、不影响存档", function()
    local req_def = { name = "req", version = 1, requires = {},
        setup = function(ctx) return { state_ref = ctx.state } end }
    local registry = capability.new()
    capability.register(registry, req_def) -- 注册时 requires={}
    req_def.requires = { "req" }           -- 注册后篡改为自依赖
    local stored = capability.get(registry, "req")
    H.eq(0, #stored.requires, "注册表应持有注册时 requires 快照（篡改不入册）")
    H.truthy(stored.requires ~= req_def.requires, "requires 应为注册时独立副本（非原表引用）")
    req_def.requires = {} -- 还原原表，避免影响后续用例
    -- 现有会话存档不受 requires 篡改影响
    local game = multi.new_game{ game_id = "hb-snap-2", capabilities = { req_def } }
    session_state.section_data(game:capability("req").state_ref, "req").note = "n"
    req_def.requires = { "ghost-missing" }
    local record = game:save()
    H.truthy(record.sections.req ~= nil and record.sections.req.version == 1,
        "存档节不受 requires 篡改影响")
end)

H.test("[守卫] §H3 约定守卫：setup 保持函数引用、content 仍按引用透传", function()
    local captured = {}
    local probe_def = { name = "probe", version = 1, requires = {},
        setup = function(ctx) captured.content = ctx.content; return {} end }
    local registry = capability.new()
    capability.register(registry, probe_def)
    local stored = capability.get(registry, "probe")
    H.truthy(stored.setup == probe_def.setup, "setup 应保持函数引用（ask：函数引用可接受）")
    local weird = { anything = true,
        note = "无 game_config/mud_rooms/story_segments 键，底座不校验" }
    local game = multi.new_game{ game_id = "hb-snap-3", capabilities = { probe_def },
        content = weird }
    H.truthy(captured.content == weird, "content 应按引用原样透传（既有约定不擅改）")
    H.eq("hb-snap-3", game:game_id(), "会话身份可用")
end)
