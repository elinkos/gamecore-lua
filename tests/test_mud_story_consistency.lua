-- tests/test_mud_story_consistency.lua -- mud_story 组合旗标一致性契约 v2 专项
-- （合同 .zcode/optional-mud-contract.md §4.4 v2 修订 2026-11-22；
-- OPTIONAL-MUD-HANDOFF.md 修订节）。
-- 五组验收：①静态守卫（require 白名单零新依赖 + v2 机制在场）②跨入口双向置清
-- ③语义区分保持（严格/宽松读点不动、非 boolean 不进根、校验不削弱）
-- ④恢复一致（同档一致/矛盾档并集不丢状态/恢复零事件/链接存活）
-- ⑤韧性（监听器异常/重入不半同步、重复事件幂等、双会话隔离、纯模块私有不变）。
-- 装配约定：每会话每桥恰一只 wire() kit；restore 重新 wire（test_multi_mud_bridges 同款）。

local H = require("tests.helpers")
local util = require("kernel.util")
local F = require("tests.fixtures.multi_mud")
local multi = require("kernel.multi.game")
local mud_cap = require("kernel.multi.mud")
local mud_story = require("kernel.multi.mud_story")
local story_cap = require("kernel.multi.story")

------------------------------------------------------------------
-- 静态扫描助手（test_multi_mud.lua:48-61 同款）
------------------------------------------------------------------

local function scan_requires(src, whitelist, where)
    for mod in src:gmatch("require%(%s*\"([%w%.]+)\"%s*%)") do
        local ok = false
        for _, allowed in ipairs(whitelist) do
            if mod == allowed then
                ok = true
                break
            end
        end
        if not ok then
            H.fail(where .. "：require 白名单外模块 " .. mod)
        end
    end
end

------------------------------------------------------------------
-- 剧情文档（v2 专项；branch 双分支用 pending 提示文本断言分支命中）
------------------------------------------------------------------

local function dialogue(text)
    return { kind = "dialogue", speaker = "旁白", text = text }
end

local DOC = {
    version = 1,
    segments = {
        -- mud→story 可见性：分支谓词严格读节内 variables（共享根）。
        { name = "lever_pred", steps = { { kind = "branch", cases = {
            { when = { "pred", "has_flag", "lever_pulled" },
              steps = { dialogue("PRED_HIT") } },
            { when = { "pred", "not_has_flag", "lever_pulled" },
              steps = { dialogue("PRED_MISS") } },
        } } } },
        -- mud→story 可见性：表达式 when 通道（has_flag 谓词严格 ==true）。
        { name = "lever_expr", steps = { { kind = "branch", cases = {
            { when = 'has_flag("lever_pulled")', steps = { dialogue("EXPR_HIT") } },
            { when = 'not_has_flag("lever_pulled")', steps = { dialogue("EXPR_MISS") } },
        } } } },
        -- story 驱动置/清（shrine_seg=F.shrine flow 目标段、set shrine_blessed；
        -- lever 供 story→mud 清方向）。
        { name = "shrine_seg", steps = {
            { kind = "command", name = "set_flag", args = { "shrine_blessed" } } } },
        { name = "combo_set", steps = {
            { kind = "command", name = "set_flag", args = { "combo_flag" } } } },
        { name = "combo_clear", steps = {
            { kind = "command", name = "clear_flag", args = { "combo_flag" } } } },
        { name = "lever_set", steps = {
            { kind = "command", name = "set_flag", args = { "lever_pulled" } } } },
        { name = "lever_clear", steps = {
            { kind = "command", name = "clear_flag", args = { "lever_pulled" } } } },
        -- 重复事件幂等：同旗标两次 set_flag（源侧逐次发布）。
        { name = "repeat_set", steps = {
            { kind = "command", name = "set_flag", args = { "combo_flag" } },
            { kind = "command", name = "set_flag", args = { "combo_flag" } } } },
        -- 非 boolean 严格语义：宿主 number 基础变量 gold 不入 has_flag（严格 ==true）。
        { name = "strict_pred", steps = { { kind = "branch", cases = {
            { when = { "pred", "has_flag", "gold" }, steps = { dialogue("STRICT_HIT") } },
            { when = { "pred", "not_has_flag", "gold" }, steps = { dialogue("STRICT_MISS") } },
        } } } },
        -- 表达式变量通道仍读宿主只读基础变量（gold=5 > 3 命中）。
        { name = "strict_expr", steps = { { kind = "branch", cases = {
            { when = 'gold > 3', steps = { dialogue("EXPR_NUM_HIT") } },
            { when = 'gold <= 3', steps = { dialogue("EXPR_NUM_MISS") } },
        } } } },
    },
}

------------------------------------------------------------------
-- 会话装配助手（每会话每桥一只 kit；restore 重新 wire）
------------------------------------------------------------------

local function new_combo(game_id, story_opts, listeners)
    local kit = mud_story.wire()
    local game = multi.new_game({
        game_id = game_id,
        capabilities = {
            story_cap.def(story_opts or {}),
            mud_cap.def({ story_kit = kit, initial_room_id = "hall" }),
            mud_story.def({ kit = kit }),
        },
        content = { mud_rooms = F.rooms_flow(), story_segments = DOC },
        listeners = listeners,
    })
    return game, kit
end

local function restore_combo(record, listeners)
    local kit = mud_story.wire()
    return multi.restore(record, {
        capabilities = {
            story_cap.def({}),
            mud_cap.def({ story_kit = kit, initial_room_id = "hall" }),
            mud_story.def({ kit = kit }),
        },
        content = { mud_rooms = F.rooms_flow(), story_segments = DOC },
        listeners = listeners,
    })
end

-- 存档面读旗标（export 深拷副本，只读观察不污染会话）。
local function mud_flags_of(game)
    return game:save().sections.mud.data.flags
end

local function story_flags_of(game)
    return game:save().sections.story.data.variables
end

-- 两侧旗标键集一致且值恒 boolean true（v2 共享根不变式）。
local function assert_same_flag_sets(a, b, msg)
    H.truthy(util.is_table(a) and util.is_table(b), msg .. "（两侧均为表）")
    for name, value in pairs(a) do
        H.truthy(b[name] == true,
            string.format("%s：mud 侧键「%s」在 story 侧应为 boolean true", msg, tostring(name)))
        H.eq(true, value, msg .. "：mud 侧值恒 true")
    end
    for name, value in pairs(b) do
        H.truthy(a[name] == true,
            string.format("%s：story 侧键「%s」在 mud 侧应为 boolean true", msg, tostring(name)))
        H.eq(true, value, msg .. "：story 侧值恒 true")
    end
end

local function find_action(view, action_id)
    for _, action in ipairs(view.actions or {}) do
        if action.id == action_id then
            return action
        end
    end
    return nil
end

-- 播完当前挂起对白（branch 命中后停于 dialogue 步）。
local function finish_pending(story)
    local prompt = story:pending_prompt()
    H.truthy(prompt ~= nil, "应有挂起提示")
    local reply = story:reply(prompt.prompt_id)
    H.truthy(reply.success, "回应应成功: " .. tostring(reply.message))
end

------------------------------------------------------------------
-- ① 静态守卫
------------------------------------------------------------------

H.test("①a 静态守卫：mud_story require 白名单恰 {kernel.util, kernel.multi.session_state}"
    .. "（v2 零新依赖）+ 纯模块零互相 require + 事件面零参与", function()
    local src_bridge = READER.read("kernel/multi/mud_story.lua")
    scan_requires(src_bridge, { "kernel.util", "kernel.multi.session_state" }, "mud_story")
    -- v2 机制在场：共享根链接 + 恢复并集对账；事件面零参与（桥不再监听/发布旗标）。
    H.truthy(src_bridge:find("link_flag_root", 1, true) ~= nil, "共享根链接函数在场")
    H.truthy(src_bridge:find("mud_section.flags = story_section.variables", 1, true) ~= nil,
        "mud 节 flags 重指向 story 根（共享根链接）")
    H.truthy(src_bridge:find("story_section.variables[name] = true", 1, true) ~= nil,
        "恢复并集对账（mud 独有键并入 story 根）")
    H.truthy(src_bridge:find("on_event", 1, true) == nil,
        "桥零监听（事件面零参与：无 on_event 调用）")
    -- 纯模块无新增依赖（ask 明令）：mud/story 源文件 require 清单零变化、互不 require。
    local src_mud = READER.read("kernel/multi/mud.lua")
    scan_requires(src_mud, { "kernel.util", "kernel.multi.session_state",
        "kernel.multi.mud_machine", "kernel.multi.mud_content" }, "mud")
    local src_story = READER.read("kernel/multi/story.lua")
    scan_requires(src_story, { "kernel.util", "kernel.multi.session_state",
        "kernel.multi.story_machine", "kernel.multi.story_content", "kernel.common.expr" }, "story")
    -- 互不 require 由上方白名单扫描保证（任何桥/跨模块 require 均触发白名单外失败；
    -- 源码字符串检索不可用——mud 使能门文案「需组合 mud_story 桥」含专名）。
end)

------------------------------------------------------------------
-- ② 跨入口双向一致
------------------------------------------------------------------

H.test("②a mud 置旗标 → story 谓词/表达式分支可见（跨入口 mud→story）", function()
    local game = new_combo("msc-m2s")
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    H.truthy(story:flags_view().lever_pulled == nil, "初始 story 侧无旗标")
    -- mud set_story_flag 效果（hall 拉杆）
    local res = mud:execute("pull 杆")
    H.truthy(res.success, "拉杆应成功: " .. tostring(res.message))
    -- story 谓词严格读点可见（branch has_flag 命中）
    local start = story:start("lever_pred")
    H.eq("prompt", start.status, "分支段挂起于对白")
    H.eq("PRED_HIT", story:pending_prompt().text, "has_flag 谓词命中镜像旗标")
    finish_pending(story)
    -- story 表达式 when 通道可见（has_flag("...") 经表达式求值）
    start = story:start("lever_expr")
    H.eq("prompt", start.status, "表达式分支段挂起")
    H.eq("EXPR_HIT", story:pending_prompt().text, "表达式 has_flag 命中镜像旗标")
    finish_pending(story)
end)

H.test("②b story 置旗标 → mud 条件/视图/执行可见（跨入口 story→mud）", function()
    local game = new_combo("msc-s2m")
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud:execute("go east").success, "进入密室")
    -- 视图面：镜像门初始不可用（条件未满足）
    local view = mud:build_room_view("vault")
    local action = find_action(view, "interact:mirror:mirror_gate")
    H.truthy(action ~= nil, "视图含镜像门行动")
    H.falsy(action.is_available, "镜像门初始视图不可用")
    H.contains({ action.blocked_reason }, "祭坛的祝福尚未降临。", "视图条件文案")
    -- story set_flag 命令（story 置旗标）
    local start = story:start("shrine_seg")
    H.eq("completed", start.status, "shrine_seg 同步完成")
    -- 视图面翻转为可用 + 执行面成功（mud 条件读共享根）
    view = mud:build_room_view("vault")
    action = find_action(view, "interact:mirror:mirror_gate")
    H.truthy(action.is_available, "镜像门视图翻转可用")
    local res = mud:execute("mirror mirror")
    H.truthy(res.success, "镜像门执行成功（story→mud 可见）: " .. tostring(res.message))
    H.contains(res.lines, "镜像门应声而开。", "镜像门文案")
end)

H.test("②c 双向清旗标：mud 清→story 不可见；story 清→mud 不可见", function()
    local game = new_combo("msc-clear")
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    -- mud 置→清：story 侧同步消失
    H.truthy(mud:execute("pull 杆").success, "拉杆置旗标")
    H.truthy(mud:execute("release release").success, "复位杆清旗标（clear_story_flag）")
    H.truthy(story:flags_view().lever_pulled == nil, "mud 清→story 侧不可见")
    local start = story:start("lever_pred")
    H.eq("PRED_MISS", story:pending_prompt().text, "story 谓词读不到已清旗标")
    finish_pending(story)
    -- story 置→清：mud 条件面同步翻转
    start = story:start("lever_set")
    H.eq("completed", start.status, "story 置 lever_pulled")
    H.truthy(mud:execute("open 机关").success, "story 置→mud 机关门可用")
    start = story:start("lever_clear")
    H.eq("completed", start.status, "story 清 lever_pulled（clear_flag 命令）")
    H.truthy(story:flags_view().lever_pulled == nil, "story 节已清")
    H.truthy(mud:execute("unseal seal").success, "story 清→mud 封印门（missing 条件）可用")
end)

------------------------------------------------------------------
-- ③ 语义区分保持
------------------------------------------------------------------

H.test("③a 共享根只存 boolean true：混合来源旗标两侧键集一致、值恒 true", function()
    local game = new_combo("msc-bool")
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud:execute("pull 杆").success, "mud 置 lever_pulled")
    H.eq("completed", story:start("shrine_seg").status, "story 置 shrine_blessed")
    H.eq("completed", story:start("combo_set").status, "story 置 combo_flag")
    local view = story:flags_view()
    H.eq(true, view.lever_pulled, "story 侧 lever_pulled 恒 true")
    H.eq(true, view.shrine_blessed, "story 侧 shrine_blessed 恒 true")
    H.eq(true, view.combo_flag, "story 侧 combo_flag 恒 true")
    assert_same_flag_sets(mud_flags_of(game), story_flags_of(game),
        "混合来源后两侧键集一致")
end)

H.test("③b 严格语义不破：宿主非 boolean 基础变量不进共享根、has_flag 仍严格 ==true"
    .. "、表达式变量通道不受影响", function()
    local game = new_combo("msc-strict", { variables = { gold = 5, tag = "yes" } })
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud:execute("pull 杆").success, "mud 置 lever_pulled")
    -- has_flag 严格 ==true：number 宿主变量 gold 不命中（story.lua:26-28 语义冻结）
    local start = story:start("strict_pred")
    H.eq("STRICT_MISS", story:pending_prompt().text, "has_flag 严格不认 number 变量")
    finish_pending(story)
    -- 表达式变量通道仍读宿主只读基础变量（gold=5 > 3 命中；不进旗标根）
    start = story:start("strict_expr")
    H.eq("EXPR_NUM_HIT", story:pending_prompt().text, "表达式变量通道读宿主变量")
    finish_pending(story)
    -- 非 boolean 值不进共享根（两侧旗标不含 gold/tag）
    local view = story:flags_view()
    H.truthy(view.gold == nil and view.tag == nil, "宿主基础变量不入旗标根")
    local flags = mud_flags_of(game)
    H.truthy(flags.gold == nil and flags.tag == nil, "mud 节旗标不含宿主基础变量")
    H.truthy(flags.lever_pulled == true, "mud 节镜像旗标在场")
end)

H.test("③c 存档校验不削弱：两侧节非 boolean 旗标仍被冻结校验拒绝（save_invalid）", function()
    local game = new_combo("msc-validate")
    local mud = game:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud:execute("pull 杆").success, "拉杆置旗标")
    local rec = game:save()
    -- story 节 variables 值非 boolean true → 拒（story.lua:643-649 冻结校验）
    local bad_story = util.deepcopy(rec)
    bad_story.sections.story.data.variables.lever_pulled = 1
    local err = H.expect_error_code("save_invalid", restore_combo, bad_story)
    H.contains({ err.message }, "必须为 boolean true", "story 节严格校验消息")
    -- mud 节 flags 值非 boolean true → 拒（mud.lua:492-497 冻结校验）
    local bad_mud = util.deepcopy(rec)
    bad_mud.sections.mud.data.flags.lever_pulled = "yes"
    err = H.expect_error_code("save_invalid", restore_combo, bad_mud)
    H.contains({ err.message }, "必须为 boolean true", "mud 节严格校验消息")
end)

------------------------------------------------------------------
-- ④ 恢复一致
------------------------------------------------------------------

H.test("④a 同档一致恢复：两侧以档为准一致、恢复零事件、链接存活（新写入继续双向）",
function()
    local game = new_combo("msc-restore")
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud:execute("pull 杆").success, "mud 置 lever_pulled")
    H.eq("completed", story:start("shrine_seg").status, "story 置 shrine_blessed")
    local rec = game:save()
    -- 恢复零事件：restore 期注册监听器（函数数组）先于回填，story_state_changed 计数必须为 0
    local events = {}
    local restored = restore_combo(rec, { function(ev, payload)
        if ev == "story_state_changed" then
            events[#events + 1] = payload
        end
    end })
    H.eq(0, #events, "恢复期零旗标事件（无事件重放）")
    local mud2 = restored:capability("mud")
    local story2 = restored:capability("story")
    -- 同档一致：两侧键集一致且与档一致（flags/variables 以档为准）
    assert_same_flag_sets(mud_flags_of(restored), story_flags_of(restored),
        "恢复后两侧键集一致")
    local view = story2:flags_view()
    H.eq(true, view.lever_pulled, "恢复后 story 侧 lever_pulled")
    H.eq(true, view.shrine_blessed, "恢复后 story 侧 shrine_blessed")
    -- 链接存活：恢复后新写入继续双向（mud 清→story 不可见；story 置→mud 可用）
    H.truthy(mud2:execute("release release").success, "恢复后 mud 清旗标")
    H.truthy(story2:flags_view().lever_pulled == nil, "恢复后 mud 清→story 不可见（链接存活）")
    H.eq("completed", story2:start("lever_set").status, "恢复后 story 置旗标")
    H.truthy(mud2:execute("open 机关").success, "恢复后 story 置→mud 条件面可用")
end)

H.test("④b 矛盾档并集修复：mud 独有键（旧单向档遗留）并入 story 根不丢状态、"
    .. "story 独有键补进 mud 侧（确定来源不静默丢弃，恢复后两侧一致）", function()
    -- 形态一：v1 期旧单向档——mud 置旗标 story 不可见（story.variables 为空）
    local game = new_combo("msc-legacy-a")
    local mud = game:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud:execute("pull 杆").success, "拉杆置旗标")
    local rec = game:save()
    rec.sections.story.data.variables = {}
    local restored = restore_combo(rec)
    local story2 = restored:capability("story")
    local mud2 = restored:capability("mud")
    H.eq(true, story2:flags_view().lever_pulled, "mud 独有键并入 story 根（不丢状态）")
    assert_same_flag_sets(mud_flags_of(restored), story_flags_of(restored),
        "并集修复后两侧一致")
    H.truthy(mud2:execute("open 机关").success, "修复后 mud 条件面可用")
    -- 形态二：反向缺镜像——story 有 mud 无
    local game2 = new_combo("msc-legacy-b")
    local story3 = game2:capability("story")
    H.truthy(game2:capability("mud"):ensure_initial_room().success, "初始化应成功")
    H.eq("completed", story3:start("lever_set").status, "story 置旗标")
    local rec2 = game2:save()
    rec2.sections.mud.data.flags = {}
    local restored2 = restore_combo(rec2)
    local mud3 = restored2:capability("mud")
    H.truthy(mud3:execute("open 机关").success, "story 独有键补进 mud 侧（条件面可用）")
    assert_same_flag_sets(mud_flags_of(restored2), story_flags_of(restored2),
        "反向并集修复后两侧一致")
    -- 形态三：两侧互有独有键——并集保全（零丢弃）
    local game3 = new_combo("msc-legacy-c")
    local mud4 = game3:capability("mud")
    local story4 = game3:capability("story")
    H.truthy(mud4:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud4:execute("pull 杆").success, "mud 置 lever_pulled")
    H.eq("completed", story4:start("combo_set").status, "story 置 combo_flag")
    local rec3 = game3:save()
    rec3.sections.mud.data.flags = { lever_pulled = true, mud_only = true }
    rec3.sections.story.data.variables = { combo_flag = true, story_only = true }
    local restored3 = restore_combo(rec3)
    local view3 = restored3:capability("story"):flags_view()
    H.eq(true, view3.lever_pulled, "story 侧并入 mud 独有键 lever_pulled")
    H.eq(true, view3.mud_only, "story 侧并入 mud 独有键 mud_only")
    H.eq(true, view3.combo_flag, "story 侧保留自身 combo_flag")
    H.eq(true, view3.story_only, "story 侧保留自身 story_only")
    assert_same_flag_sets(mud_flags_of(restored3), story_flags_of(restored3),
        "互有独有键并集后两侧一致")
end)

------------------------------------------------------------------
-- ⑤ 韧性
------------------------------------------------------------------

H.test("⑤a 监听器异常不半同步：options.listeners 先注册抛错 → 错误原样冒泡、"
    .. "两侧状态仍一致（写先于发布+共享根，异常只中断通知不中断状态）", function()
    -- 方向一：mud 置旗标，监听器在 story_state_changed 上抛错
    local function thrower(ev)
        if ev == "story_state_changed" then
            error("msc-boom")
        end
    end
    local game = new_combo("msc-throw-m", nil, { thrower })
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    local ok, err = pcall(function() return mud:execute("pull 杆") end)
    H.falsy(ok, "监听器异常应原样冒泡（publish 无 pcall 吞噬）")
    H.truthy(tostring(err):find("msc-boom", 1, true) ~= nil, "异常值不改形")
    H.eq(true, story:flags_view().lever_pulled, "异常后 story 侧旗标已在（不半同步）")
    local start = story:start("lever_pred")
    H.eq("PRED_HIT", story:pending_prompt().text, "异常后 story 谓词可见（跨入口一致）")
    -- 方向二：story 置旗标，监听器抛错 → mud 条件面仍可见。注：失败的 story:start
    -- 保留 mid-advance runtime（story.lua:468-491「中断不吞运行时」既有语义）→ story
    -- 忙，推进面 execute 被忙门拦截；跨入口可见性以只读视图断言（忙态只读不受限），
    -- 再以一次性监听器（首次抛错后续行）resume 走完恢复段后执行面复核。
    local fired = false
    local function thrower_once(ev)
        if ev == "story_state_changed" and not fired then
            fired = true
            error("msc-boom-once")
        end
    end
    local game2 = new_combo("msc-throw-s", nil, { thrower_once })
    local mud2 = game2:capability("mud")
    local story2 = game2:capability("story")
    H.truthy(mud2:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud2:execute("go east").success, "进入密室")
    local ok2, err2 = pcall(function() return story2:start("shrine_seg") end)
    H.falsy(ok2, "story 侧监听器异常同样冒泡")
    H.truthy(tostring(err2):find("msc-boom-once", 1, true) ~= nil, "异常值不改形（story 方向）")
    H.truthy(story2:is_busy(), "失败 start 保留 mid-advance runtime（既有语义）")
    local view2 = mud2:build_room_view("vault")
    local action2 = find_action(view2, "interact:mirror:mirror_gate")
    H.truthy(action2 ~= nil and action2.is_available,
        "异常后 mud 只读视图条件面可见（不半同步；忙态只读不受限）")
    local resumed = story2:resume()
    H.eq("completed", resumed.status, "一次性监听器后 resume 走完恢复段")
    local res2 = mud2:execute("mirror mirror")
    H.truthy(res2.success, "恢复后 mud 执行面可见: " .. tostring(res2.message))
end)

H.test("⑤b 重入不半同步：同步推进栈内监听器再入 → 重入门闩响亮拒绝、"
    .. "首次写入两侧已一致（先写后发布）", function()
    -- mud 方向：mud 发布栈内监听器再入 mud:execute → mud_reentry 拒绝（编程错误显式化），
    -- 外层旗标写入先于发布已落共享根 → 异常后两侧一致。
    local game = new_combo("msc-reenter-m")
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    game:on_event(function(ev, payload)
        if ev == "story_state_changed" and payload ~= nil
            and payload.flag == "lever_pulled" then
            mud:execute("pull 杆") -- 推进栈内再入（mud_reentry）
        end
    end)
    local err = H.expect_error_code("mud_reentry", function()
        return mud:execute("pull 杆")
    end)
    H.truthy(err.message ~= nil and err.message ~= "", "mud_reentry 携带消息")
    H.eq(true, story:flags_view().lever_pulled, "异常后 story 侧旗标已在（不半同步）")
    local start = story:start("lever_pred")
    H.eq("PRED_HIT", story:pending_prompt().text, "异常后跨入口一致")
    -- story 方向：story 发布栈内监听器再入 story:start → story_reentry 拒绝，
    -- combo_flag 先写后发布已两侧一致。
    local game2 = new_combo("msc-reenter-s")
    local story2 = game2:capability("story")
    H.truthy(game2:capability("mud"):ensure_initial_room().success, "初始化应成功")
    game2:on_event(function(ev, payload)
        if ev == "story_state_changed" and payload ~= nil
            and payload.flag == "combo_flag" then
            story2:start("combo_set") -- 推进栈内再入（story_reentry）
        end
    end)
    H.expect_error_code("story_reentry", function()
        return story2:start("combo_set")
    end)
    H.eq(true, story2:flags_view().combo_flag, "异常后 story 节旗标已在")
    assert_same_flag_sets(mud_flags_of(game2), story_flags_of(game2),
        "重入异常后两侧一致")
end)

H.test("⑤c 重复事件幂等：story 重复 set_flag / mud 重复效果逐次发布、桥零附加事件、"
    .. "终态两侧一致", function()
    local game = new_combo("msc-repeat")
    local mud = game:capability("mud")
    local story = game:capability("story")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    local counts = { combo_flag = 0, lever_pulled = 0 }
    local total = 0
    game:on_event(function(ev, payload)
        if ev == "story_state_changed" and payload ~= nil and payload.flag ~= nil then
            counts[payload.flag] = (counts[payload.flag] or 0) + 1
            total = total + 1
        end
    end)
    H.eq("completed", story:start("repeat_set").status, "同旗标两次 set_flag 同步完成")
    H.truthy(mud:execute("pull 杆").success, "拉杆一次")
    H.truthy(mud:execute("release release").success, "复位一次（clear 亦发布）")
    H.truthy(mud:execute("pull 杆").success, "再拉一次")
    -- 恰按源发布次数：桥零监听零附加（story 2 次 + mud 置/清/置 3 次）
    H.eq(2, counts.combo_flag, "story 重复 set_flag 恰 2 次发布")
    H.eq(3, counts.lever_pulled, "mud 置/清/置恰 3 次发布")
    H.eq(5, total, "story_state_changed 旗标事件总数恰 5（无桥致重复）")
    local view = story:flags_view()
    H.eq(true, view.combo_flag, "终态 combo_flag")
    H.eq(true, view.lever_pulled, "终态 lever_pulled")
    assert_same_flag_sets(mud_flags_of(game), story_flags_of(game), "重复事件后两侧一致")
end)

H.test("⑤d 双会话隔离：各自 kit/各自共享根互不串（状态与存档面双向核查）", function()
    local game_a, _ = new_combo("msc-iso-a")
    local game_b, _ = new_combo("msc-iso-b")
    local mud_a = game_a:capability("mud")
    local story_a = game_a:capability("story")
    local mud_b = game_b:capability("mud")
    local story_b = game_b:capability("story")
    H.truthy(mud_a:ensure_initial_room().success, "A 初始化")
    H.truthy(mud_b:ensure_initial_room().success, "B 初始化")
    H.truthy(mud_a:execute("pull 杆").success, "A mud 置旗标")
    H.eq("completed", story_a:start("shrine_seg").status, "A story 置旗标")
    -- B 侧零污染（story 视图与 mud 存档面均空）
    local view_b = story_b:flags_view()
    H.truthy(view_b.lever_pulled == nil and view_b.shrine_blessed == nil,
        "B story 侧零污染")
    local flags_b = mud_flags_of(game_b)
    H.truthy(flags_b.lever_pulled == nil and flags_b.shrine_blessed == nil,
        "B mud 存档面零污染")
    -- B 自身写入不回渗 A（combo_flag 仅 B 可见）
    H.eq("completed", story_b:start("combo_set").status, "B story 置 combo_flag")
    H.truthy(story_a:flags_view().combo_flag == nil, "B 写入不回渗 A story 侧")
    H.truthy(mud_flags_of(game_a).combo_flag == nil, "B 写入不回渗 A mud 侧")
    H.eq(true, story_b:flags_view().combo_flag, "B 自身可见")
    H.truthy(mud_flags_of(game_b).combo_flag == true, "B mud 侧自身可见")
end)

H.test("⑤e 纯模块私有不变：未组合桥的 mud-only / story-only 会话行为零变"
    .. "（旗标各自私持、存档节恰各自一个）", function()
    -- mud-only：set_story_flag 效果写 mud 节私持（无桥无 story）
    local mud_only = multi.new_game({
        game_id = "msc-pure-mud",
        capabilities = { mud_cap.def({ initial_room_id = "hall" }) },
        content = F.content(F.rooms_base()),
    })
    local mud = mud_only:capability("mud")
    H.truthy(mud:ensure_initial_room().success, "初始化应成功")
    H.truthy(mud:execute("pull 杆").success, "拉杆置旗标")
    H.truthy(mud:execute("open 机关").success, "mud 节私持旗标条件面可用")
    local rec = mud_only:save()
    for name in pairs(rec.sections) do
        H.truthy(name == "mud", "mud-only 存档节恰 mud：实际含 " .. tostring(name))
    end
    -- story-only：set_flag 写 story 节私持
    local story_only = multi.new_game({
        game_id = "msc-pure-story",
        capabilities = { story_cap.def({}) },
        content = { story_segments = DOC },
    })
    local story = story_only:capability("story")
    H.eq("completed", story:start("combo_set").status, "story-only set_flag 完成")
    H.eq(true, story:flags_view().combo_flag, "story 节私持可见")
    local rec2 = story_only:save()
    for name in pairs(rec2.sections) do
        H.truthy(name == "story", "story-only 存档节恰 story：实际含 " .. tostring(name))
    end
end)
