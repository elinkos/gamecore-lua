-- tests/test_story_resources.lua -- 可选剧情资源组合桥验收（合同
-- .zcode/story-resources-contract.md 2026-11-22 §8）。
-- 验收组：①隔离与静态守卫 ②工厂/注册依赖面 ③查询面（谓词严格 boolean/变量严格
-- number/未知定义显式拒绝/when 只读）④效果命令（委托 rules/transact、事件序、复合
-- 条件、未知面）⑤游标语义核心（资源不足 blocked 游标停留/挂起存档不变量留证/
-- 通知异常完整提交与不重放/提交失败回滚）⑥组合 E2E 存档各节恢复续玩/双会话隔离
-- ⑦短路/预算 ⑧桥存档节与零写 API ⑨回归终检。
--
-- 共享 Lua 状态说明（同 test_multi_story.lua 口径）：既有 legacy 测试已把被禁模块
-- 载入 package.loaded，隔离断言采用"清缓存 → 重新加载新入口 → 断言被禁键仍为 nil"。
-- 游标语义留证依据（合同 §4，2026-11-22 实读）：
--   story_machine.lua:393-401（reply 先推进挂起步游标再 advance 执行命令）、
--   story_machine.lua:251-253（命令步增量在 exec_command 端口返回之后）、
--   story.lua:609-611（挂起存档必须有 pending——"已提交但游标未越过命令"不可入档）、
--   save_sections.lua:154-267（整记录快照回卷）、story.lua:425-434（错误路径 runtime
--   同步不丢）、txn_gate.lua:125-140（通知异常状态保持已提交、窗口必复位）。
--   2026-11-22 提交握手批修订：挂起存档不变量"pending 必须存在"由恢复标记严格校验
--   取代（pending=nil 的 mid-advance 态按 applied_command 可入档；机器消费标记跳过
--   重执行→恰一次；危险栈内 save 由桥 save_data 明确拒绝 save_in_transaction）。

local H = require("tests.helpers")
local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local multi = require("kernel.multi.game")
local story_cap = require("kernel.multi.story")
local wallet_cap = require("kernel.multi.resources.wallet")
local inventory_cap = require("kernel.multi.resources.inventory")
local transact_cap = require("kernel.multi.resources.transact")
local rules_cap = require("kernel.multi.resources.rules")
local bridge = require("kernel.multi.story_resources")

-- 项目根（同 run_tests.lua 推导方式）：本文件上一级是 lua-rpg/。
local ROOT_DIR = debug.getinfo(1, "S").source:gsub("^@", "")
    :match("^(.*)[/\\][^/\\]+$"):match("^(.*)[/\\][^/\\]+$") or "."

------------------------------------------------------------------
-- 静态守卫与隔离工具（test_multi_story.lua 同款）
------------------------------------------------------------------

local FORBIDDEN_LEGACY = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}
-- 资源族源文件（桥不 require；清缓存后单独 require 桥不得连带加载）。
local RESOURCE_FAMILY = {
    "kernel.multi.resources.wallet", "kernel.multi.resources.inventory",
    "kernel.multi.resources.transact", "kernel.multi.resources.rules",
    "kernel.multi.resources.txn_gate", "kernel.multi.resources.expression",
}
local STORY_SOURCES = {
    "kernel.multi.story_machine", "kernel.multi.story_content", "kernel.multi.story",
}
local MULTI_MODULES = {
    "kernel.multi.capability", "kernel.multi.game",
    "kernel.multi.save_sections", "kernel.multi.session_state",
    "kernel.multi.story_machine", "kernel.multi.story_content", "kernel.multi.story",
    "kernel.multi.story_resources",
}

local function clear_cache()
    for _, name in ipairs(FORBIDDEN_LEGACY) do package.loaded[name] = nil end
    for _, name in ipairs(RESOURCE_FAMILY) do package.loaded[name] = nil end
    for _, name in ipairs(STORY_SOURCES) do package.loaded[name] = nil end
    for _, name in ipairs(MULTI_MODULES) do package.loaded[name] = nil end
end

local function assert_forbidden_absent(where)
    for _, name in ipairs(FORBIDDEN_LEGACY) do
        if package.loaded[name] ~= nil then
            H.fail(where .. "：package.loaded 中出现被禁 legacy 模块 " .. name)
        end
    end
end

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
            H.fail(where .. "：require 越界 " .. mod)
        end
    end
end

local function read_source(path)
    -- 测试宿主层可用 io（run_tests.lua 先例）：不依赖 READER 全局（独立定向运行兼容）。
    local file = io.open(ROOT_DIR .. "/" .. path, "r")
    if not file then
        error("测试读取源码失败：找不到 " .. path)
    end
    local text = file:read("*a")
    file:close()
    return text
end

------------------------------------------------------------------
-- 文档与装配
------------------------------------------------------------------

-- E2E 主文档：对白 → 选择 → 资源条件（when 谓词/表达式）→ 消耗+奖励（transact 命令）
-- → 对白 → jump → 完成（无 MUD/clock：content 仅 story_segments/wallet/inventory 切片）。
local DOC_E2E = {
    version = 1,
    segments = {
        {
            name = "gate",
            steps = {
                { kind = "dialogue", speaker = "守门人", text = "你好，$player$。付 30 币可入。" },
                {
                    kind = "choice",
                    prompt = { speaker = "守门人", text = "怎么过？" },
                    options = {
                        {
                            text = "付钱换钥匙",
                            steps = {
                                {
                                    kind = "branch",
                                    cases = {
                                        {
                                            when = 'can_spend("coin",30)',
                                            steps = {
                                                { kind = "command", name = "transact", args = { {
                                                    effects = { charge = { coin = 30 }, grant_items = { key = 1 } },
                                                } } },
                                                { kind = "dialogue", speaker = "旁白", text = "钥匙到手。" },
                                                { kind = "jump", target = "inside" },
                                            },
                                        },
                                    },
                                    fallback = { { kind = "dialogue", speaker = "旁白", text = "钱不够。" } },
                                },
                            },
                        },
                        {
                            text = "用药草换盘缠",
                            steps = {
                                {
                                    kind = "branch",
                                    cases = {
                                        {
                                            when = { "pred", "has", "herb", 2 },
                                            steps = {
                                                { kind = "command", name = "transact", args = { {
                                                    effects = { remove_items = { herb = 2 }, grant_currencies = { coin = 5 } },
                                                } } },
                                                { kind = "jump", target = "inside" },
                                            },
                                        },
                                    },
                                    fallback = { { kind = "dialogue", speaker = "旁白", text = "药草不够。" } },
                                },
                            },
                        },
                    },
                },
            },
        },
        {
            name = "inside",
            steps = {
                { kind = "dialogue", speaker = "长老", text = "$player$，欢迎。" },
                { kind = "command", name = "set_flag", args = { "entered" } },
                { kind = "dialogue", speaker = "长老", text = "去而复返亦可。" },
            },
        },
    },
}

-- 命令直驱文档：对白 → transact 命令 → 对白（注册面/未知面显式拒绝的最小面；
-- blocked/通知异常/回滚游标留证用例内联构造同形文档）。
local DOC_CMD = { version = 1, segments = { {
    name = "b",
    steps = {
        { kind = "dialogue", speaker = "x", text = "d1" },
        { kind = "command", name = "transact",
          args = { { effects = { charge = { coin = 50 } } } } },
        { kind = "dialogue", speaker = "x", text = "d2" },
    },
} } }

local DOC_LOOP = {
    version = 1,
    segments = {
        { name = "loop_a", steps = { { kind = "jump", target = "loop_b" } } },
        { name = "loop_b", steps = { { kind = "jump", target = "loop_a" } } },
    },
}

local function content(doc, balances, items)
    return {
        story_segments = doc,
        wallet = { currencies = balances or { coin = 100 } },
        inventory = { items = items
            or { herb = { name = "药草" }, key = { name = "钥匙" }, gem = { name = "宝石" } } },
    }
end

-- 组合会话装配（合同 §2：kit 三件套进 story.def，桥排注册数组末位）。
local function compose(session_id, kit, doc, opts)
    opts = opts or {}
    local story_options = {
        predicates = kit.predicates,
        commands = kit.commands,
        variables = kit.variables,
    }
    if opts.placeholders then
        story_options.placeholders = opts.placeholders
    end
    if opts.step_budget then
        story_options.step_budget = opts.step_budget
    end
    local caps = {
        story_cap.def(story_options),
        wallet_cap.def(),
        inventory_cap.def(),
        transact_cap.def(),
        rules_cap.def(),
        bridge.def{ kit = kit, effects = true },
    }
    return multi.new_game{
        game_id = session_id,
        capabilities = caps,
        content = content(doc, opts.balances, opts.items),
        listeners = opts.listeners,
    }
end

-- 查询-only 会话（effects=false：无 transact 命令注入）。
local function compose_query(session_id, kit, doc, opts)
    opts = opts or {}
    local caps = {
        story_cap.def{
            predicates = kit.predicates,
            variables = kit.variables,
        },
        wallet_cap.def(),
        inventory_cap.def(),
        bridge.def{ kit = kit },
    }
    return multi.new_game{
        game_id = session_id,
        capabilities = caps,
        content = content(doc, opts.balances, opts.items),
        listeners = opts.listeners,
    }
end

local function section_names(record)
    local names = {}
    for name in pairs(record.sections) do
        names[#names + 1] = name
    end
    table.sort(names)
    return names
end

------------------------------------------------------------------
-- ① 隔离与静态守卫
------------------------------------------------------------------

H.test("①a 静态守卫：story_resources require 白名单恰三（util/session_state/txn_gate 回执共件，2026-11-22 提交握手批授权）、story require 白名单不变、无动态执行通道", function()
    local src_bridge = read_source("kernel/multi/story_resources.lua")
    scan_requires(src_bridge, { "kernel.util", "kernel.multi.session_state",
        "kernel.multi.resources.txn_gate" },
        "kernel/multi/story_resources.lua（txn_gate=明确提交回执读取面，模块级共件"
            .. "而非能力源文件依赖；2026-11-22 提交握手批修订，合同 §7）")
    local src_story = read_source("kernel/multi/story.lua")
    scan_requires(src_story, {
        "kernel.util", "kernel.multi.session_state", "kernel.multi.story_machine",
        "kernel.multi.story_content", "kernel.common.expr",
    }, "kernel/multi/story.lua（require 白名单冻结不变=story 零改动的源级证据）")
    for _, banned in ipairs({ "loadstring", "dofile", "io.open", "os.execute" }) do
        if src_bridge:find(banned, 1, true) then
            H.fail("story_resources.lua：源码含动态执行/IO 通道 " .. banned)
        end
    end
    -- 桥源码不出现资源族/story 源文件 require（黑盒依赖合同签名，合同 §7；txn_gate
    -- 为 2026-11-22 授权回执共件例外，已入白名单不再禁列）。
    for _, mod in ipairs({
        "kernel.multi.story", "kernel.multi.story_machine", "kernel.multi.story_content",
        "kernel.multi.resources.wallet", "kernel.multi.resources.inventory",
        "kernel.multi.resources.transact", "kernel.multi.resources.rules",
    }) do
        if src_bridge:find(mod, 1, true) then
            H.fail("story_resources.lua：源码出现依赖源文件 require " .. mod)
        end
    end
end)

H.test("①b 加载隔离：清缓存 require story + story_resources，legacy 与资源族能力源文件均不连带加载（txn_gate 回执共件为授权唯一例外，2026-11-22 提交握手批）", function()
    clear_cache()
    package.loaded["kernel.multi.story"] = nil
    package.loaded["kernel.multi.story_resources"] = nil
    local fresh_story = require("kernel.multi.story")
    local fresh_bridge = require("kernel.multi.story_resources")
    H.truthy(type(fresh_story.def) == "function" and type(fresh_bridge.wire) == "function",
        "require 两模块返回工厂表")
    assert_forbidden_absent("加载 story/story_resources 之后")
    for _, name in ipairs(RESOURCE_FAMILY) do
        if name == "kernel.multi.resources.txn_gate" then
            if package.loaded[name] == nil then
                H.fail("加载后 package.loaded 缺少授权回执共件 " .. name
                    .. "（桥 require 白名单恰三的运行期证据）")
            end
        elseif package.loaded[name] ~= nil then
            H.fail("加载后 package.loaded 出现资源族源文件 " .. name
                .. "（story 不加载 resources、桥仅连带 txn_gate 回执共件）")
        end
    end
end)

-- 纯 story 文档（无资源谓词/命令——纯 story 装载面只认内建谓词与内建命令）。
local DOC_PURE = { version = 1, segments = {
    { name = "intro", steps = {
        { kind = "dialogue", speaker = "引路者", text = "你好，$player$。" },
        { kind = "choice", prompt = { speaker = "引路者", text = "往哪走？" },
          options = {
              { text = "左", steps = { { kind = "command", name = "set_flag", args = { "went_left" } } } },
              { text = "右", steps = { { kind = "command", name = "set_flag", args = { "went_right" } } } } } },
        { kind = "dialogue", speaker = "旁白", text = "旅途继续。" } } } } }

H.test("①c 纯 story 隔离：仅 story.def 会话全程可用、不产生资源节、桥不可达", function()
    local game = multi.new_game{ game_id = "pure-1",
        capabilities = { story_cap.def{} },
        content = { story_segments = DOC_PURE } }
    local s = game:capability("story")
    local r = s:start("intro")
    H.eq("prompt", r.status, "纯 story 会话可推进")
    H.eq("你好，$player$。", r.prompt.text, "插值缺省原样（无占位符表）")
    s:reply(r.prompt.prompt_id)
    s:reply("intro#2", 1)
    H.truthy(s:flags_view().went_left == true, "内建命令旗标在位（无资源节参与）")
    local record = game:save()
    local names = section_names(record)
    H.eq(1, #names, "单能力会话仅一节")
    H.eq("story", names[1], "节为 story")
    H.truthy(record.sections.story.data.runtime ~= nil, "挂起态随档")
    local game2 = multi.restore(record, {
        capabilities = { story_cap.def{} }, content = { story_segments = DOC_PURE } })
    H.truthy(game2:capability("story"):is_busy(), "纯 story 恢复")
    H.expect_error_code("unknown_capability", game.capability, game, "story_resources")
end)

------------------------------------------------------------------
-- ② 工厂与注册依赖面
------------------------------------------------------------------

H.test("②a wire/def 工厂形状：查询/效果两模式、未知键/非表/kit 伪品与模式不一致显式拒绝", function()
    local kq = bridge.wire()
    H.truthy(kq.__wire == true and kq.__mode == false, "缺省查询模式")
    H.truthy(kq.predicates.has ~= nil and kq.predicates.not_have ~= nil
        and kq.predicates.can_spend ~= nil, "三谓词在位")
    H.eq(2, kq.predicates.has.arity, "has arity=2")
    H.eq(1, kq.predicates.not_have.arity, "not_have arity=1")
    H.eq(2, kq.predicates.can_spend.arity, "can_spend arity=2")
    local command_count = 0
    for _ in pairs(kq.commands) do
        command_count = command_count + 1
    end
    H.eq(0, command_count, "查询模式命令面为空（无 transact 注入）")
    H.truthy(type(kq.variables) == "function", "变量通道为函数")
    H.truthy(kq.__session == nil and kq.__impl == nil, "未绑定态干净")

    local ke = bridge.wire{ effects = true }
    H.truthy(ke.__mode == true, "效果模式")
    H.truthy(ke.commands.transact ~= nil, "effects 注入 transact 命令")
    H.truthy(util.is_integer(ke.commands.transact.arity[1])
        and ke.commands.transact.arity[1] == 1 and ke.commands.transact.arity[2] == 1,
        "transact arity={1,1}")

    H.expect_error_code("invalid_argument", bridge.wire, "x")
    H.expect_error_code("invalid_argument", bridge.wire, { nope = true })
    H.expect_error_code("invalid_argument", bridge.wire, { effects = "yes" })
    H.expect_error_code("invalid_argument", bridge.def, "x")
    H.expect_error_code("invalid_argument", bridge.def, { nope = true })
    H.expect_error_code("invalid_argument", bridge.def, { kit = { __wire = true } })
    H.expect_error_code("invalid_argument", bridge.def, { kit = kq, effects = true })

    local d = bridge.def{ effects = true, kit = ke }
    H.eq("story_resources", d.name, "能力名冻结")
    H.eq(1, d.version, "version=1")
    H.eq(4, #d.requires, "效果模式 requires 四依赖")
    local dq = bridge.def{ kit = bridge.wire() }
    H.eq(3, #dq.requires, "查询模式 requires 三依赖")
end)

H.test("②b 注册依赖面：缺 story/wallet/inventory/rules 任一 → 注册期 unknown_capability；全序正确即成", function()
    local kit = bridge.wire{ effects = true }
    local function caps_without(skip)
        local caps = {}
        local function push(name, def)
            if name ~= skip then caps[#caps + 1] = def end
        end
        push("story", story_cap.def{ predicates = kit.predicates,
            commands = kit.commands, variables = kit.variables })
        push("wallet", wallet_cap.def())
        push("inventory", inventory_cap.def())
        push("transact", transact_cap.def())
        push("rules", rules_cap.def())
        push("bridge", bridge.def{ kit = kit, effects = true })
        return caps
    end
    for _, skip in ipairs({ "story", "wallet", "inventory", "rules" }) do
        local err = H.expect_error_code("unknown_capability", multi.new_game, {
            game_id = "dep-" .. skip, capabilities = caps_without(skip),
            content = content(DOC_CMD), })
        H.truthy(type(err.message) == "string" and #err.message > 0,
            skip .. " 缺失消息含未注册名")
    end
    -- 全序正确（story 最先、桥最后）装配成功。
    local game = compose("dep-ok", bridge.wire{ effects = true }, DOC_E2E)
    H.truthy(game:capability("story_resources") ~= nil, "全序装配成功")
end)

------------------------------------------------------------------
-- ③ 查询面：谓词严格 boolean / 变量严格 number / 未知定义显式拒绝 / when 只读
------------------------------------------------------------------

H.test("③a 谓词与变量查询面：has/not_have/can_spend 命中与未命中、balance/count 严格 number 比较", function()
    -- 命中：can_spend(100) 与 balance==100 双通道
    local kit = bridge.wire()
    local doc_hit = { version = 1, segments = { { name = "q", steps = {
        { kind = "branch",
          cases = { { when = 'can_spend("coin",30) and balance_coin == 100',
                     steps = { { kind = "dialogue", speaker = "n", text = "HIT_COIN" } } },
                   { when = 'has("herb",2)',
                     steps = { { kind = "dialogue", speaker = "n", text = "HIT_HERB" } } } },
          fallback = { { kind = "dialogue", speaker = "n", text = "MISS" } } } } } } }
    local game = compose_query("q-hit", kit, doc_hit, { balances = { coin = 100 } })
    local r = game:capability("story"):start("q")
    H.eq("HIT_COIN", r.prompt.text, "can_spend+balance 变量（严格 number 比较）命中")

    -- 未命中：has(herb,2) 假（仅 1 株）→ 次支 can_spend(9999) 假 → fallback；not_have 命中
    local doc_miss = { version = 1, segments = { { name = "q2", steps = {
        { kind = "branch",
          cases = { { when = { "pred", "has", "herb", 2 },
                     steps = { { kind = "dialogue", speaker = "n", text = "HAS2" } } },
                   { when = { "pred", "not_have", "key" },
                     steps = { { kind = "dialogue", speaker = "n", text = "NOT_HAVE_KEY" } } },
                   { when = 'can_spend("coin",9999)',
                     steps = { { kind = "dialogue", speaker = "n", text = "RICH" } } } },
          fallback = { { kind = "dialogue", speaker = "n", text = "MISS2" } } } } } } }
    local game2 = compose_query("q-miss", bridge.wire(), doc_miss,
        { balances = { coin = 100 }, items = { herb = { name = "药草" }, key = { name = "钥匙" } } })
    game2:capability("inventory"):add("herb", 1) -- 持有 1 < 2 → has 假
    local r2 = game2:capability("story"):start("q2")
    H.eq("NOT_HAVE_KEY", r2.prompt.text, "has 未命中后次支 not_have（未持有→真）命中")
end)

H.test("③b 未知定义显式拒绝：未知物品/币种（正负向与变量）与未知变量名响亮失败、零状态", function()
    local function when_session(when, opts)
        opts = opts or {}
        local kit = bridge.wire()
        local doc = { version = 1, segments = { { name = "u", steps = {
            { kind = "branch", cases = { { when = when, steps = {} } },
              fallback = { { kind = "dialogue", speaker = "n", text = "FB" } } } } } } }
        return compose_query("u-" .. tostring(opts.tag), kit, doc, opts)
    end
    -- 未知物品：正向 has / 负向 not_have（不静默 true）/ 变量 count_
    local e1 = H.expect_error_code("unknown_item", function()
        return when_session({ "pred", "has", "ghost_item", 1 }):capability("story"):start("u")
    end)
    local e2 = H.expect_error_code("unknown_item", function()
        return when_session({ "pred", "not_have", "ghost_item" }):capability("story"):start("u")
    end)
    local e3 = H.expect_error_code("unknown_item", function()
        return when_session('count_ghost_item == 1', { tag = "cv" }):capability("story"):start("u")
    end)
    -- 未知币种：谓词 can_spend / 变量 balance_
    local e4 = H.expect_error_code("unknown_currency", function()
        return when_session({ "pred", "can_spend", "ghost_coin", 1 }):capability("story"):start("u")
    end)
    local e5 = H.expect_error_code("unknown_currency", function()
        return when_session('balance_ghost_coin == 1', { tag = "bv" }):capability("story"):start("u")
    end)
    -- 非 count_/balance_ 前缀的未知变量名 → EXPRT_VAR_UNKNOWN（未知变量显式拒绝）
    H.expect_error_code("EXPRT_VAR_UNKNOWN", function()
        return when_session('mystery_var == 1', { tag = "mv" }):capability("story"):start("u")
    end)
    for _, e in ipairs({ e1, e2, e3, e4, e5 }) do
        H.truthy(type(e.message) == "string" and #e.message > 0, "结构化错误含消息")
    end
end)

H.test("③c when 只读：谓词/变量求值后余额、库存、旗标零变化；桥面无写 API 可达", function()
    local kit = bridge.wire()
    local doc = { version = 1, segments = { { name = "ro", steps = {
        { kind = "branch",
          cases = { { when = 'can_spend("coin",1) and has("herb",1) and not_have("key")'
                     .. ' and balance_coin == 100 and count_herb == 1',
                     steps = { { kind = "dialogue", speaker = "n", text = "RO_HIT" } } } },
          fallback = { { kind = "dialogue", speaker = "n", text = "RO_MISS" } } } } } } }
    local game = compose_query("ro-1", kit, doc)
    local s = game:capability("story")
    local w, inv = game:capability("wallet"), game:capability("inventory")
    inv:add("herb", 1) -- 持有 1（初始库存为空：count_herb==1 需先入库）
    local before_i = inv:items_view()
    local r = s:start("ro")
    H.eq("RO_HIT", r.prompt.text, "只读条件命中")
    H.eq(100, w:balances_view().coin, "余额零变化")
    H.eq(#before_i, #inv:items_view(), "库存条目数零变化")
    local after_f = s:flags_view()
    for _ in pairs(after_f) do
        H.fail("when 求值不得写 story 旗标")
    end
    -- 桥 handle 零业务写 API：仅存档回调三面（合同 §5；查询在 when 面、效果只在命令面）。
    local handle = game:capability("story_resources")
    local methods = {}
    for name in pairs(handle) do
        methods[#methods + 1] = name
    end
    table.sort(methods)
    H.eq("load_data,save_data,validate", table.concat(methods, ","),
        "handle 面冻结为存档回调三面，无 grant/spend/add/remove/apply")
end)

------------------------------------------------------------------
-- ④ 效果命令（委托 rules/transact；事件序；复合条件；未知面）
------------------------------------------------------------------

H.test("④a 效果命令 transact：消耗+奖励原子提交、事件序=提交序、游标推进剧情继续", function()
    local kit = bridge.wire{ effects = true }
    local events = {}
    local game = compose("cmd-1", kit, DOC_E2E,
        { listeners = { function(ev) events[#events + 1] = ev end } })
    local s = game:capability("story")
    s:start("gate")
    s:reply("gate#1")
    local r = s:reply("gate#2", 1) -- 付钱路径：can_spend(30) 真 → transact → 对白
    H.eq("钥匙到手。", r.prompt.text, "命令执行后游标推进至后续对白")
    local w, inv = game:capability("wallet"), game:capability("inventory")
    H.eq(70, w:balance("coin"), "charge 30 已扣")
    H.eq(1, inv:count("key"), "grant_items 已发")
    H.eq("wallet_changed,inventory_changed,item_acquired",
        table.concat(events, ","), "事件序=提交序（charge→grant_items）")
    -- 事件 payload（冻结形状）
    local payloads = {}
    local kit2 = bridge.wire{ effects = true }
    local game2 = compose("cmd-1b", kit2, DOC_E2E, { listeners = {
        function(ev, p) payloads[#payloads + 1] = { ev, p } end } })
    local s2 = game2:capability("story")
    s2:start("gate")
    s2:reply("gate#1")
    s2:reply("gate#2", 1)
    H.eq(-30, payloads[1][2].delta, "wallet_changed delta 冻结面")
    H.eq(70, payloads[1][2].balance, "wallet_changed balance 冻结面")
    H.eq("key", payloads[3][2].item_id, "item_acquired item_id 冻结面")
end)

H.test("④b 复合规则命令：conditions 门先于 effects（过→执行 / 不过→story_command_blocked 零态零事件）", function()
    local rule_ok = { conditions = { min_balances = { coin = 20 } }, effects = { charge = { coin = 10 } } }
    local mk = function(initial)
        local kit = bridge.wire{ effects = true }
        local events = {}
        local d = { version = 1, segments = { { name = "b", steps = {
            { kind = "dialogue", speaker = "x", text = "d1" },
            { kind = "command", name = "transact", args = { rule_ok } },
            { kind = "dialogue", speaker = "x", text = "d2" } } } } }
        local game = compose("rule-" .. initial, kit, d,
            { balances = { coin = initial },
              listeners = { function(ev) events[#events + 1] = ev end } })
        return game, events
    end
    -- 门过：执行
    local game1, events1 = mk(100)
    local s1 = game1:capability("story")
    s1:start("b")
    s1:reply("b#1")
    H.eq(90, game1:capability("wallet"):balance("coin"), "条件门过→效果执行")
    -- 门不过：blocked condition_failed → story_command_blocked，零态零事件
    local game2, events2 = mk(5)
    local s2 = game2:capability("story")
    s2:start("b")
    local err = H.expect_error_code("story_command_blocked", s2.reply, s2, "b#1")
    H.eq("condition_failed", err.result.code, "blocked result 原样携带（含原码）")
    H.eq(5, game2:capability("wallet"):balance("coin"), "条件未过零扣款")
    H.eq(0, #events2, "条件未过零事件")
end)

H.test("④c 未知面显式拒绝：查询模式内容用 transact → content_invalid；未知命令 → content_invalid；未知效果键执行期 invalid_argument", function()
    -- 查询模式（无 transact 注入）内容用命令 → 装载期显式拒绝
    local kit_q = bridge.wire()
    H.expect_error_code("content_invalid", compose_query, "q-cmd", kit_q, DOC_CMD)
    -- 未知命令 → 装载期显式拒绝（kit 只注册 transact）
    local kit_e = bridge.wire{ effects = true }
    local doc_bad_cmd = { version = 1, segments = { { name = "bc", steps = {
        { kind = "command", name = "teleport", args = { "nowhere" } } } } } }
    H.expect_error_code("content_invalid", compose, "bc", kit_e, doc_bad_cmd)
    -- 未知谓词（桥面只有三谓词）→ 装载期显式拒绝
    local doc_bad_pred = { version = 1, segments = { { name = "bp", steps = {
        { kind = "branch", cases = { { when = { "pred", "has_gold", "coin" }, steps = {} } },
          fallback = {} } } } } }
    H.expect_error_code("content_invalid", compose, "bp", kit_e, doc_bad_pred)
    -- 未知效果键：rules/transact 冻结校验执行期 invalid_argument 原样冒泡（桥零转译）
    local kit = bridge.wire{ effects = true }
    local d = { version = 1, segments = { { name = "b", steps = {
        { kind = "dialogue", speaker = "x", text = "d1" },
        { kind = "command", name = "transact",
          args = { { effects = { consume_items = { herb = 1 } } } } },
        { kind = "dialogue", speaker = "x", text = "d2" } } } } }
    local game = compose("bad-key", kit, d)
    local s = game:capability("story")
    s:start("b")
    H.expect_error_code("invalid_argument", s.reply, s, "b#1")
end)

------------------------------------------------------------------
-- ⑤ 游标语义核心（合同 §4 留证）
------------------------------------------------------------------

H.test("⑤a 资源不足 blocked 游标语义：story_command_blocked、零状态零事件、游标停留命令步（未提交态可入档且恢复重执行）、恢复快照+充值后恰扣一次", function()
    local kit = bridge.wire{ effects = true }
    local events = {}
    local rule = { effects = { charge = { coin = 50 } } }
    local doc = { version = 1, segments = { { name = "b", steps = {
        { kind = "dialogue", speaker = "x", text = "d1" },
        { kind = "command", name = "transact", args = { rule } },
        { kind = "dialogue", speaker = "x", text = "d2" } } } } }
    local balances = { coin = 10 }
    local game = compose("blk-1", kit, doc,
        { balances = balances, listeners = { function(ev) events[#events + 1] = ev end } })
    local s = game:capability("story")
    s:start("b")
    local pre_record = game:save() -- 挂起于 d1（pending 在场）的合法快照
    -- 回应 d1 → advance 执行命令 → 预检 blocked → 桥抛 story_command_blocked
    local err = H.expect_error_code("story_command_blocked", s.reply, s, "b#1")
    H.eq("insufficient_wallet", err.result.code, "原 blocked result 携带（资源不足码）")
    H.eq(10, game:capability("wallet"):balance("coin"), "资源不足零扣款")
    H.eq(0, #events, "零成功事件")
    -- 游标停留命令步的会话态：busy、无挂起、无法重试
    H.truthy(s:is_busy(), "中断不吞运行时（runtime 保留）")
    H.falsy(s:pending_prompt() ~= nil, "pending=nil（游标停留命令步）")
    local r_retry = s:reply("b#1")
    H.eq("not_waiting", r_retry.code, "同会话重试无重放通道（not_waiting 拒绝）")
    -- 不变量修订留证（2026-11-22 提交握手批，原"restore 必拒"断言按新行为精确更新）：
    -- mid-advance 态（pending=nil、无恢复标记=未提交）可入档；restore 后 resume 重执行
    -- 命令——未提交不悄悄跳过：余额不足仍 blocked、零扣款（防护从"不可入档"升级为
    -- "重执行=恰一次"）。
    local mid_record = game:save()
    H.truthy(mid_record.sections.story.data.runtime ~= nil
        and mid_record.sections.story.data.runtime.pending == nil
        and mid_record.sections.story.data.runtime.applied_command == nil,
        "导出 record 的 runtime.pending=nil 且无恢复标记（游标停留命令步=未提交）")
    local kit_m = bridge.wire{ effects = true }
    local game_m = multi.restore(mid_record, {
        capabilities = { story_cap.def{ predicates = kit_m.predicates,
            commands = kit_m.commands, variables = kit_m.variables },
            wallet_cap.def(), inventory_cap.def(), transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = kit_m, effects = true } },
        content = content(doc, { coin = 10 }) })
    local s_m = game_m:capability("story")
    H.truthy(s_m:is_busy(), "恢复 mid-advance 态仍 busy")
    local err_m = H.expect_error_code("story_command_blocked", s_m.resume, s_m)
    H.eq("insufficient_wallet", err_m.result.code, "恢复重执行仍 blocked（回执=未提交）")
    H.eq(10, game_m:capability("wallet"):balance("coin"), "未提交态重执行零扣款（不悄悄跳过）")
    -- 恢复合法快照 + 充值 + 重试：恰好扣一次
    local kit2 = bridge.wire{ effects = true }
    local game2 = multi.restore(pre_record, {
        capabilities = { story_cap.def{ predicates = kit2.predicates,
            commands = kit2.commands, variables = kit2.variables },
            wallet_cap.def(), inventory_cap.def(), transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = kit2, effects = true } },
        content = content(doc, { coin = 10 }) })
    local s2 = game2:capability("story")
    H.truthy(s2:pending_prompt() ~= nil, "快照恢复回 d1 挂起")
    game2:capability("wallet"):grant("coin", 100) -- 余额 110
    local r = s2:reply("b#1")
    H.eq("prompt", r.status, "充值后重试通过")
    H.eq(60, game2:capability("wallet"):balance("coin"), "相对快照恰扣一次（110-50）")
end)

H.test("⑤b 通知异常完整提交与恢复：首回调见完整新态、原值冒泡、状态保持、门闩复位、栈内存档明确拒绝、resume 恰一次", function()
    local kit = bridge.wire{ effects = true }
    local game -- 先声明（监听器闭包引用；new_game 返回后赋值）
    local rule = { effects = { charge = { coin = 10 }, grant_items = { gem = 1 } } }
    local doc = { version = 1, segments = { { name = "b", steps = {
        { kind = "dialogue", speaker = "x", text = "d1" },
        { kind = "command", name = "transact", args = { rule } },
        { kind = "dialogue", speaker = "x", text = "d2" } } } } }
    local seen_first, save_refusal = nil, nil
    game = compose("ntf-1", kit, doc, { listeners = { function(ev)
        if ev == "wallet_changed" and seen_first == nil then
            seen_first = {
                coin = game:capability("wallet"):balance("coin"),
                gem = game:capability("inventory"):count("gem"),
            }
            -- 危险栈内 save 明确拒绝（2026-11-22 提交握手批，原"导出可产但 restore 必拒"
            -- 断言按新行为精确更新为拒绝面）：通知回调栈内导出会捕获"已提交但游标未
            -- 越过命令"的无恢复标记态（必坏档），save_data 显式拒绝。
            local ok, refusal = pcall(function() return game:save() end)
            H.falsy(ok, "通知回调栈内 save 被明确拒绝")
            H.eq("save_in_transaction", refusal.code, "拒绝码 save_in_transaction")
            save_refusal = refusal
            error({ code = "listener-boom", message = "监听器异常注入（首个通知回调）。" }, 0)
        end
    end } })
    local s = game:capability("story")
    s:start("b")
    local err = H.expect_error_code("listener-boom", s.reply, s, "b#1")
    H.truthy(err.result == nil, "监听器异常原值冒泡（非 story_command_blocked 包装）")
    H.truthy(seen_first ~= nil and seen_first.coin == 90 and seen_first.gem == 1,
        "首个通知回调可见完整交易新态（余额已扣+物品已发）")
    H.truthy(save_refusal ~= nil, "栈内拒绝已捕获（异常值不改形）")
    H.eq(90, game:capability("wallet"):balance("coin"), "完整提交：余额保持已扣态")
    H.eq(1, game:capability("inventory"):count("gem"), "完整提交：物品保持已发态")
    -- 不重放：同会话重试无通道；恢复点在位（2026-11-22 提交握手批）——已提交但通知
    -- 未完成 → runtime.applied_command=true（可持久化恢复标记）。
    local r = s:reply("b#1")
    H.eq("not_waiting", r.code, "重试同一命令 → not_waiting（不重放）")
    H.eq(1, game:capability("inventory"):count("gem"), "重试后物品不重复发放")
    local rt = game._state.sections.story.runtime
    H.truthy(rt ~= nil and rt.pending == nil and rt.applied_command == true,
        "已提交未越步恢复标记在位（pending=nil 恢复态可入档）")
    -- resume 恢复：机器消费标记跳过重执行 → 扣款/发放恰一次，剧情继续
    local r2 = s:resume()
    H.eq("prompt", r2.status, "resume 跳过已提交命令推进至 d2")
    H.eq(90, game:capability("wallet"):balance("coin"), "恢复后不重复扣款")
    H.eq(1, game:capability("inventory"):count("gem"), "恢复后不重复发放")
    -- 门闩复位：事务窗口异常路径必清，后续变更操作可用
    game:capability("wallet"):grant("coin", 1)
    H.eq(91, game:capability("wallet"):balance("coin"), "门闩复位（grant 正常）")
    -- 整记录快照回卷一致性：pre-reply 合法快照恢复后余额还原（无跨节脏残留）
    local kit2 = bridge.wire{ effects = true }
    local game_pre = compose("ntf-pre", kit2, doc, { balances = { coin = 100 } })
    game_pre:capability("story"):start("b")
    local pre_record = game_pre:save()
    local game3 = multi.restore(pre_record, {
        capabilities = { story_cap.def{ predicates = kit2.predicates,
            commands = kit2.commands, variables = kit2.variables },
            wallet_cap.def(), inventory_cap.def(), transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = bridge.wire{ effects = true }, effects = true } },
        content = content(doc, { coin = 100 }) })
    H.eq(100, game3:capability("wallet"):balance("coin"), "快照还原余额")
    H.falsy(game3:capability("inventory"):count("gem") > 0, "快照还原库存")
end)

H.test("⑤c 提交失败回滚：桩注入抛错/blocked 两形态 → 快照回滚无半态、原值冒泡、游标停留命令步", function()
    -- 桩 inventory（对齐 test_resource_consumption_integration.lua 先例：状态存
    -- "inventory" 私有节〔txn_gate.SNAP_SECTIONS 快照面〕；add 注入缺陷）
    local function make_inventory_stub(defect)
        return {
            name = "inventory", version = 1, requires = {},
            setup = function(ctx)
                local section = session_state.section_data(ctx.state, "inventory")
                for key in pairs(section) do
                    section[key] = nil
                end
                section.declared = { potion = { name = "药水", stack_limit = nil } }
                section.entries = {}
                local function find(id)
                    for _, e in ipairs(session_state.section_data(ctx.state, "inventory").entries) do
                        if e.id == id then return e end
                    end
                    return nil
                end
                local handle = {}
                function handle:count(id)
                    local e = find(id)
                    return e and e.count or 0
                end
                function handle:has(id, n)
                    return handle:count(id) >= n
                end
                function handle:stack_limit(id)
                    local item = session_state.section_data(ctx.state, "inventory").declared[id]
                    if item == nil then
                        util.fail("unknown_item", "物品「" .. tostring(id) .. "」未声明（桩）。")
                    end
                    return item.stack_limit
                end
                function handle:add(id, cnt)
                    if defect == "raise" then
                        error("stub-boom-add", 0) -- 提交段中途抛错（非 result 形状）
                    end
                    if defect == "blocked" then
                        return { success = false, outcome = "blocked", code = "stack_limit",
                            message = "注入缺陷（add blocked）", lines = { "注入缺陷" } }
                    end
                    local sec = session_state.section_data(ctx.state, "inventory")
                    local entry = find(id)
                    if entry ~= nil then
                        entry.count = entry.count + cnt
                    else
                        sec.entries[#sec.entries + 1] = { id = id, count = cnt }
                    end
                    session_state.publish(ctx.state, "inventory_changed", {})
                    session_state.publish(ctx.state, "item_acquired",
                        { item_id = id, name = "药水", count = cnt })
                    return { success = true, outcome = "added", message = "已入库。",
                        lines = { "已入库。" } }
                end
                function handle:remove(id, cnt)
                    error("stub-remove-unused", 0)
                end
                function handle:items_view()
                    local out = {}
                    for _, e in ipairs(session_state.section_data(ctx.state, "inventory").entries) do
                        out[#out + 1] = { id = e.id, count = e.count }
                    end
                    return out
                end
                return handle
            end,
        }
    end

    local rule = { effects = { charge = { coin = 10 }, grant_items = { potion = 1 } } }
    local doc = { version = 1, segments = { { name = "b", steps = {
        { kind = "dialogue", speaker = "x", text = "d1" },
        { kind = "command", name = "transact", args = { rule } },
        { kind = "dialogue", speaker = "x", text = "d2" } } } } }

    -- A. 提交段被调抛错：charge 已扣后 add 抛错 → 快照回滚无半态、原值冒泡
    local kit = bridge.wire{ effects = true }
    local function caps_with_stub(k, stub)
        return {
            story_cap.def{ predicates = k.predicates, commands = k.commands,
                variables = k.variables },
            wallet_cap.def(), stub, transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = k, effects = true },
        }
    end
    local game = multi.new_game{ game_id = "rbm-1",
        capabilities = caps_with_stub(kit, make_inventory_stub("raise")),
        content = content(doc, { coin = 100 }) }
    local s = game:capability("story")
    s:start("b")
    local ok, raw = pcall(function() return s:reply("b#1") end)
    H.falsy(ok, "提交段被调抛错使 reply 中止")
    H.eq("stub-boom-add", raw, "原值冒泡（非 result 形状、非桥包装）")
    H.eq(100, game:capability("wallet"):balance("coin"), "快照回滚：已扣款项还原")
    H.falsy(s:pending_prompt() ~= nil, "游标停留命令步（pending=nil）")
    game:capability("wallet"):grant("coin", 1) -- 门闩复位证
    H.eq(101, game:capability("wallet"):balance("coin"), "回滚后门闩复位（grant 正常）")

    -- B. 提交段被调 blocked：transact 视为底座缺陷 fail invalid_argument（原值冒泡、零半态）
    local kit2 = bridge.wire{ effects = true }
    local game2 = multi.new_game{ game_id = "rbb-1",
        capabilities = caps_with_stub(kit2, make_inventory_stub("blocked")),
        content = content(doc, { coin = 100 }) }
    local s2 = game2:capability("story")
    s2:start("b")
    local err2 = H.expect_error_code("invalid_argument", s2.reply, s2, "b#1")
    H.contains({ err2.message }, "底座缺陷", "transact expect_committed 文案透传")
    H.eq(100, game2:capability("wallet"):balance("coin"), "底座缺陷路径快照回滚")
end)

------------------------------------------------------------------
-- ⑥ 组合 E2E 存档各节恢复续玩 / 双会话隔离
------------------------------------------------------------------

H.test("⑥a E2E 存档各节恢复续玩：对白→选择→资源条件→消耗+奖励→对白→jump→完成；各节形状核验；扣发恰一次", function()
    local kit = bridge.wire{ effects = true }
    local game = compose("e2e-1", kit, DOC_E2E, { placeholders = { player = "旅人" } })
    local s = game:capability("story")
    local r = s:start("gate")
    H.eq("你好，旅人。付 30 币可入。", r.prompt.text, "组合会话插值生效")
    s:reply(r.prompt.prompt_id)
    local r2 = s:reply("gate#2", 1) -- 付钱路径
    H.eq("钥匙到手。", r2.prompt.text, "消耗+奖励命令后剧情继续")
    local mid = game:save() -- 挂起于"钥匙到手"（jump 前对白）
    -- 各节形状核验（组合会话存档各节）
    local names = section_names(mid)
    H.eq("inventory,rules,story,story_resources,transact,wallet", table.concat(names, ","),
        "组合会话六节齐备")
    local st = mid.sections.story.data
    H.truthy(type(st.variables) == "table", "story.variables 对象")
    H.eq(70, mid.sections.wallet.data.balances.coin, "wallet 节=已扣态")
    H.truthy(#mid.sections.inventory.data.entries == 1
        and mid.sections.inventory.data.entries[1].id == "key"
        and mid.sections.inventory.data.entries[1].count == 1, "inventory 节=已发态")
    H.truthy(next(mid.sections.transact.data) == nil
        and next(mid.sections.rules.data) == nil
        and next(mid.sections.story_resources.data) == nil,
        "transact/rules/story_resources 协调节恒空（桥不转存资源）")
    H.truthy(st.runtime ~= nil and st.runtime.pending ~= nil, "story 节挂起在场")
    -- 恢复（新 kit）→ 续玩 → 完成
    local kit2 = bridge.wire{ effects = true }
    local game2 = multi.restore(mid, {
        capabilities = { story_cap.def{ predicates = kit2.predicates,
            commands = kit2.commands, variables = kit2.variables,
            placeholders = { player = "旅人" } },
            wallet_cap.def(), inventory_cap.def(), transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = kit2, effects = true } },
        content = content(DOC_E2E, { coin = 100 }) })
    local s2 = game2:capability("story")
    local p = s2:pending_prompt()
    H.truthy(p ~= nil and p.prompt_id == r2.prompt.prompt_id, "恢复后原 prompt_id 续推")
    local r3 = s2:reply(p.prompt_id)
    H.eq("旅人，欢迎。", r3.prompt.text, "jump 换段后插值生效（恢复会话内）")
    H.truthy(game2:capability("wallet"):balance("coin") == 70, "恢复不重放扣款（余额保持 70）")
    H.truthy(game2:capability("inventory"):count("key") == 1, "恢复不重放奖励（钥匙恰 1）")
    local fin = s2:reply(r3.prompt.prompt_id) -- set_flag entered → 末对白
    H.eq("去而复返亦可。", fin.prompt.text, "旗标命令执行后末对白挂起")
    local done = s2:reply(fin.prompt.prompt_id)
    H.eq("completed", done.status, "完成")
    H.truthy(s2:is_segment_completed("gate"), "jump 源段已标完成")
    H.truthy(s2:is_segment_completed("inside"), "目标段完成")
    H.eq("inside", s2:last_story_id(), "last_story_id")
    H.truthy(s2:flags_view().entered == true, "节内旗标随续玩置位")
    -- 完成态存读：桥节仍恒空、资源态一致
    local done_record = game2:save()
    local kit3 = bridge.wire{ effects = true }
    local game3 = multi.restore(done_record, {
        capabilities = { story_cap.def{ predicates = kit3.predicates,
            commands = kit3.commands, variables = kit3.variables },
            wallet_cap.def(), inventory_cap.def(), transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = kit3, effects = true } },
        content = content(DOC_E2E, { coin = 100 }) })
    H.falsy(game3:capability("story"):is_busy(), "完成态不忙")
    H.eq(70, game3:capability("wallet"):balance("coin"), "完成态余额随档")
end)

H.test("⑥b 双会话隔离与 kit 耗材守卫：会话互不串；kit 复用/restore 旧 kit 显式拒绝", function()
    local events_a, events_b = {}, {}
    local kit_a = bridge.wire{ effects = true }
    local kit_b = bridge.wire{ effects = true }
    local game_a = compose("iso-a", kit_a, DOC_E2E,
        { listeners = { function(ev) events_a[#events_a + 1] = ev end } })
    local game_b = compose("iso-b", kit_b, DOC_E2E,
        { listeners = { function(ev) events_b[#events_b + 1] = ev end } })
    local sa, sb = game_a:capability("story"), game_b:capability("story")
    sa:start("gate")
    sa:reply("gate#1")
    sa:reply("gate#2", 1) -- A：扣 30 发钥匙
    H.truthy(#events_a >= 3, "A 会话有资源事件")
    H.eq(0, #events_b, "B 会话零事件（监听器互不串）")
    H.eq(100, game_b:capability("wallet"):balance("coin"), "B 余额不受 A 事务影响")
    H.eq(0, game_b:capability("inventory"):count("key"), "B 库存不受影响")
    H.eq(70, game_a:capability("wallet"):balance("coin"), "A 自己的提交在位")
    -- kit 耗材守卫：同一 kit 绑定第二会话 → setup fail invalid_argument
    local kit_shared = bridge.wire{ effects = true }
    compose("shared-1", kit_shared, DOC_E2E)
    H.expect_error_code("invalid_argument", compose, "shared-2", kit_shared, DOC_E2E)
    -- restore 用旧 kit → invalid_argument（桥 setup 绑定守卫）
    local kit_old = bridge.wire{ effects = true }
    local game_old = compose("old-1", kit_old, DOC_E2E)
    game_old:capability("story"):start("gate")
    local record = game_old:save()
    H.expect_error_code("invalid_argument", multi.restore, record, {
        capabilities = { story_cap.def{ predicates = kit_old.predicates,
            commands = kit_old.commands, variables = kit_old.variables },
            wallet_cap.def(), inventory_cap.def(), transact_cap.def(), rules_cap.def(),
            bridge.def{ kit = kit_old, effects = true } },
        content = content(DOC_E2E) })
end)

------------------------------------------------------------------
-- ⑦ 短路与预算
------------------------------------------------------------------

H.test("⑦a branch 短路：首个真 case 命中后死分支未知物品谓词零求值；首假次真正对照", function()
    local kit = bridge.wire()
    local doc = { version = 1, segments = { { name = "sc", steps = {
        { kind = "branch",
          cases = { { when = 'can_spend("coin",100)',
                     steps = { { kind = "dialogue", speaker = "n", text = "SC_HIT" } } },
                   { when = { "pred", "has", "ghost_item", 1 },
                     steps = { { kind = "dialogue", speaker = "n", text = "NEVER" } } } },
          fallback = { { kind = "dialogue", speaker = "n", text = "SC_MISS" } } } } } } }
    local game = compose_query("sc-1", kit, doc, { balances = { coin = 100 } })
    local r = game:capability("story"):start("sc")
    H.eq("SC_HIT", r.prompt.text, "短路：死分支未知物品未求值（否则 unknown_item 响亮失败）")
    -- 正对照：首假（9999）→ 次真（100）求值命中
    local doc2 = { version = 1, segments = { { name = "sc2", steps = {
        { kind = "branch",
          cases = { { when = 'can_spend("coin",9999)',
                     steps = { { kind = "dialogue", speaker = "n", text = "RICH" } } },
                   { when = 'can_spend("coin",100)',
                     steps = { { kind = "dialogue", speaker = "n", text = "ENOUGH" } } } },
          fallback = { { kind = "dialogue", speaker = "n", text = "MISS" } } } } } } }
    local game2 = compose_query("sc-2", bridge.wire(), doc2, { balances = { coin = 100 } })
    local r2 = game2:capability("story"):start("sc2")
    H.eq("ENOUGH", r2.prompt.text, "首假次真顺序求值命中")
end)

H.test("⑦b 预算：step_budget 覆写截断 jump 自环、资源零变化、会话态完好", function()
    local kit = bridge.wire{ effects = true }
    local game = compose("budget-1", kit, DOC_LOOP, { step_budget = 3 })
    local s = game:capability("story")
    H.expect_error_code("story_budget_exceeded", s.start, s, "loop_a")
    H.eq(100, game:capability("wallet"):balance("coin"), "预算截断零资源变化")
    game:capability("wallet"):grant("coin", 1) -- 会话/门闩完好证
    H.eq(101, game:capability("wallet"):balance("coin"), "预算异常后变更操作可用")
end)

------------------------------------------------------------------
-- ⑧ 桥存档节与未绑定面
------------------------------------------------------------------

H.test("⑧a 桥存档回调：save_data 恒空 / validate 拒非表非空 / load_data 清-重填；未绑定 kit 被调响亮失败", function()
    local kit = bridge.wire()
    local game = compose_query("cb-1", kit, DOC_PURE)
    local handle = game:capability("story_resources")
    H.truthy(next(handle:save_data()) == nil, "save_data 恒空表")
    H.truthy(handle:validate({}) == nil, "空表通过")
    H.truthy(handle.validate({ x = 1 }) ~= nil, "非空表拒绝（点号约定）")
    H.truthy(handle:validate("x") ~= nil, "非表拒绝")
    -- load_data 清-重填（save_sections 同形 dot 调用：load_data(state, data)）
    handle.load_data(game._state, { kept = 1 })
    H.truthy(game._state.sections.story_resources.kept == 1, "load_data 逐键回填")
    handle.load_data(game._state, {})
    H.truthy(next(game._state.sections.story_resources) == nil, "load_data 先清后填")
    -- 未绑定 kit：闭包直接被调 → invalid_argument（桥未就绪响亮失败，不静默）
    local loose = bridge.wire()
    H.expect_error_code("invalid_argument", loose.predicates.has.fn, { "herb", 1 })
    H.expect_error_code("invalid_argument", loose.variables, "count_herb")
end)

------------------------------------------------------------------
-- ⑨ 回归终检
------------------------------------------------------------------

H.test("⑨ 全文件终检：legacy 十模块键不在 package.loaded；组合桥面零新增事件", function()
    assert_forbidden_absent("本文件全部用例之后")
    -- 事件面零新增：组合会话事件名集合 ⊆ 冻结并集（story 三件 + 资源族三件）
    local kit = bridge.wire{ effects = true }
    local names = {}
    local game = compose("evt-final", kit, DOC_E2E,
        { listeners = { function(ev) names[ev] = true end } })
    local s = game:capability("story")
    s:start("gate")
    s:reply("gate#1")
    s:reply("gate#2", 1)
    s:reply(s:pending_prompt().prompt_id) -- 钥匙到手 → jump → 欢迎
    local frozen = {
        story_state_changed = true, story_log = true,
        wallet_changed = true, inventory_changed = true, item_acquired = true,
    }
    for ev in pairs(names) do
        if not frozen[ev] then
            H.fail("出现桥新增事件 " .. tostring(ev) .. "（合同 §6：桥零自有事件）")
        end
    end
end)

io.write("-- tests/test_story_resources.lua 用例执行完毕\n")
