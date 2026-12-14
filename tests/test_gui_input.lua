-- tests/test_gui_input.lua -- GUI 输入路径测试（PLAN §7.3）。
-- 验证 input_controller.lua 的输入逻辑：真实内核引擎 + mock adapter ops；
-- 不 mock gui（controller 不含任何 Defold API）。覆盖：
-- 对白空行/非空行继续、choice 空行与非数字拦截、0 基→1 基映射、越界拒绝、
-- 非剧情空行忽略（spy 引擎）、文本输入/退格（UTF-8）、空格翻页（多页/末页）、
-- 宿主 save 成功与 sys.save=false 失败、busy 存档拒绝、load 有效/无效记录。

local H = require("tests.helpers")
local controller = require("examples.guihe.main.input_controller")
local rpg = require("kernel.init")
local W = require("tests.world")

-- mock adapter ops：记录调用，允许按用例改写行为
local function make_ops()
    local state = { writes = {}, restore_calls = 0, save_result = nil, read_result = nil }
    local ops = {
        save_slot_path = function(slot) return "mock://save" .. slot end,
        write_save = function(slot, record)
            state.writes[#state.writes + 1] = { slot = slot, record = record }
            if state.save_result == nil then return true end
            return state.save_result
        end,
        read_save = function(slot)
            if state.read_result == nil then return nil end
            return state.read_result
        end,
        restore = function(record)
            state.restore_calls = state.restore_calls + 1
            return rpg.restore(record, { content = W.load_content() })
        end,
    }
    return ops, state
end

-- spy 引擎：委托真实引擎并统计 execute 调用（证明空行被忽略）
local function spy_engine(real)
    local spy = { calls = 0 }
    function spy:get_pending_prompt() return real:get_pending_prompt() end
    function spy:story_reply(id, payload) return real:story_reply(id, payload) end
    function spy:execute(line) spy.calls = spy.calls + 1; return real:execute(line) end
    function spy:save(options) return real:save(options) end
    function spy:is_busy() return real:is_busy() end
    function spy:get_clock() return real:get_clock() end
    function spy:get_output() return real:get_output() end
    return spy
end

-- 走查到阿芦 choice 挂起（对白已回应一次）
local function controller_at_choice(engine, ops)
    local c = controller.new(engine, ops)
    W.walk_to_aflu_choice(engine)
    return c
end

H.test("[输入] 对白挂起时空行回车继续（剧情优先于空行检查）", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("ask ask_soup_girl")
    local before_id = engine:get_pending_prompt().prompt_id
    local c = controller.new(engine, make_ops())
    c.input = ""
    controller.submit(c, "")            -- 空行：dialogue 应继续
    H.eq("", c.input, "输入行清空")
    H.contains({ c.status }, "剧情已推进", "状态为推进成功")
    local prompt = engine:get_pending_prompt()
    H.truthy(prompt ~= nil and prompt.kind == "choice", "已推进到选择")
    H.neq(prompt.prompt_id, before_id, "提示已变化")
end)

H.test("[输入] 对白挂起时非空行回车同样继续", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("ask ask_soup_girl")
    local c = controller.new(engine, make_ops())
    controller.submit(c, "好的")
    local prompt = engine:get_pending_prompt()
    H.truthy(prompt ~= nil and prompt.kind == "choice", "非空行也继续剧情")
end)

H.test("[输入] choice 空行回车仅提示序号，不提交", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local c = controller_at_choice(engine, make_ops())
    local before_id = engine:get_pending_prompt().prompt_id
    controller.submit(c, "")
    H.contains({ c.status }, "请输入选项序号", "空行提示序号")
    local prompt = engine:get_pending_prompt()
    H.eq(before_id, prompt.prompt_id, "剧情未推进")
    H.truthy(engine:is_busy(), "仍挂起")
end)

H.test("[输入] choice 非数字回车仅提示序号，不提交", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local c = controller_at_choice(engine, make_ops())
    controller.submit(c, "abc")
    H.contains({ c.status }, "请输入选项序号", "非数字提示")
    H.truthy(engine:is_busy(), "剧情未推进")
end)

H.test("[输入] choice 序号 0 → 内核选项 1（hostage），0 基→1 基映射", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local c = controller_at_choice(engine, make_ops())
    controller.submit(c, "0")
    W.finish_story(engine)
    H.truthy(engine:get_flags().zyty_guihe_answer_hostage ~= nil, "UI 序号 0 = 内核选项 1")
end)

H.test("[输入] choice 越界序号被内核拒绝并显示", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local c = controller_at_choice(engine, make_ops())
    controller.submit(c, "9")
    H.contains({ c.status }, "invalid_choice", "显示内核拒绝码")
    H.contains({ c.status }, "[拒绝]", "带拒绝标记")
    H.truthy(engine:is_busy(), "剧情未推进")
end)

H.test("[输入] 非剧情空行被忽略（不调用引擎）", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    local spy = spy_engine(real)
    local c = controller.new(spy, make_ops())
    controller.submit(c, "")
    H.eq(0, spy.calls, "execute 未被调用")
    H.eq("", c.input, "输入行清空")
    -- 非空行正常下达
    controller.submit(c, "look")
    H.eq(1, spy.calls, "非空行调用 execute 一次")
end)

H.test("[输入] 文本输入追加与退格（UTF-8 安全）", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local c = controller.new(engine, make_ops())
    controller.handle_action(c, "text", { text = "汤摊" })
    controller.handle_action(c, "text", { text = "喝汤" })
    H.eq("汤摊喝汤", c.input, "追加")
    controller.handle_action(c, "backspace", { pressed = true })
    H.eq("汤摊喝", c.input, "退格删除一个 UTF-8 字符")
    controller.handle_action(c, "backspace", { pressed = true })
    controller.handle_action(c, "backspace", { pressed = true })
    H.eq("汤", c.input, "继续退格")
end)

H.test("[输入] 空格翻页：多页对白前进，末页提交继续", function()
    local content = W.load_content()
    -- 500 字对白（56 列折行 ≈ 9 行 → 2 页）
    table.insert(content.story_segments.segments, {
        name = "test_paged_dialogue",
        steps = {
            { kind = "dialogue", speaker = "说书人", text = string.rep("书", 500) },
        },
    })
    table.insert(content.mud_rooms[5].interactables,
        { id = "probe_paged", name = "长回书", command = "paged",
          flow = { type = "story", targetId = "test_paged_dialogue" } })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    engine:execute("go south")
    local res = engine:execute("paged probe_paged")
    H.truthy(res.success, "长对白剧情启动")
    local prompt = engine:get_pending_prompt()
    H.truthy(controller.prompt_total_pages(prompt) >= 2, "确为多页")
    local c = controller.new(engine, make_ops())
    local before_id = prompt.prompt_id
    H.truthy(controller.handle_action(c, "continue", { pressed = true }), "空格翻页")
    H.eq(2, c.prompt_page, "翻到第 2 页")
    H.truthy(engine:is_busy(), "仍在同一剧情")
    H.eq(before_id, engine:get_pending_prompt().prompt_id, "翻页不推进剧情")
    -- 末页空格：dialogue 提交继续
    H.truthy(controller.handle_action(c, "continue", { pressed = true }), "末页空格提交")
    H.falsy(engine:is_busy(), "对白末页空格推进剧情（单步段完成）")
end)

H.test("[输入] 空格翻页：choice 末页不提交", function()
    local content = W.load_content()
    table.insert(content.story_segments.segments, {
        name = "test_paged_choice",
        steps = {
            { kind = "choice",
              prompt = { speaker = "$MALE$", text = string.rep("问", 500) },
              options = {
                  { text = "甲", steps = {} },
                  { text = "乙", steps = {} },
              } },
        },
    })
    table.insert(content.mud_rooms[5].interactables,
        { id = "probe_paged_choice", name = "长问", command = "pagedc",
          flow = { type = "story", targetId = "test_paged_choice" } })
    local engine = W.new_engine({ content = content })
    engine:ensure_initial_room()
    engine:execute("go south")
    local res = engine:execute("pagedc probe_paged_choice")
    H.truthy(res.success, "长题面选择启动")
    local before_id = engine:get_pending_prompt().prompt_id
    local c = controller.new(engine, make_ops())
    controller.handle_action(c, "continue", { pressed = true })  -- 翻页
    H.eq(2, c.prompt_page, "翻页")
    controller.handle_action(c, "continue", { pressed = true })  -- 末页
    H.eq(2, c.prompt_page, "已在末页")
    H.truthy(engine:is_busy(), "choice 末页空格不提交")
    H.eq(before_id, engine:get_pending_prompt().prompt_id, "提示未变")
end)

H.test("[宿主命令] save 成功：sys.save 返回 true 显示已存档", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local ops, state = make_ops()
    local c = controller.new(engine, ops)
    controller.submit(c, "save 2")
    H.eq(1, #state.writes, "write_save 调用一次")
    H.eq("2", state.writes[1].slot, "槽位")
    H.eq(1, state.writes[1].record.version, "record 为有效存档")
    H.contains({ c.status }, "已存档到槽位 2", "成功状态")
end)

H.test("[宿主命令] save 时 sys.save 返回 false 必须显示存档失败", function()
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local ops, state = make_ops()
    state.save_result = false
    local c = controller.new(engine, ops)
    controller.submit(c, "save 2")
    H.eq(1, #state.writes, "write_save 已调用")
    H.not_contains({ c.status }, "已存档", "不得显示已存档")
    H.contains({ c.status }, "存档失败", "显示失败")
end)

H.test("[宿主命令] busy 期宿主命令被剧情提示接管（busy 存档在 GUI 层不可达）", function()
    -- 剧情提示优先于一切输入（PLAN §7.1.1）：busy 期输入 save/load 会被
    -- dialogue 继续消费，而非进入宿主 save 分支 —— 默认禁止 busy 存档因此
    -- 在 GUI 层结构性地成立；内核层 save() 抛 story_busy 已由 test_save 覆盖。
    local engine = W.new_engine()
    engine:ensure_initial_room()
    engine:execute("go east")
    engine:execute("ask ask_soup_girl")
    local before_id = engine:get_pending_prompt().prompt_id
    local ops, state = make_ops()
    local c = controller.new(engine, ops)
    controller.submit(c, "save 1")
    H.eq(0, #state.writes, "未写盘")
    H.not_contains({ c.status }, "已存档", "不得显示已存档")
    H.contains({ c.status }, "剧情已推进", "输入被对白继续消费")
    H.neq(engine:get_pending_prompt().prompt_id, before_id, "剧情确实前进了")
end)

H.test("[宿主命令] load 有效记录：恢复引擎与一次性状态", function()
    local source = W.new_engine()
    source:ensure_initial_room()
    source:execute("go east")
    source:execute("drink drink_soup")
    local record = source:save()

    local ops, state = make_ops()
    state.read_result = record
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local c = controller.new(engine, ops)
    controller.submit(c, "load 1")
    H.eq(1, state.restore_calls, "restore 调用一次")
    H.contains({ c.status }, "已读档", "成功状态")
    H.eq("zyty_guihe_soup_stall", c.engine:get_current_room_id(), "恢复到汤摊")
    local replay = c.engine:execute("drink drink_soup")
    H.eq("exhausted", replay.code, "读档后一次性不可重放")
end)

H.test("[宿主命令] load 无效记录：状态提示且引擎不变", function()
    local ops, state = make_ops()
    state.read_result = "garbage"
    local engine = W.new_engine()
    engine:ensure_initial_room()
    local c = controller.new(engine, ops)
    local before_engine = c.engine
    controller.submit(c, "load 3")
    H.eq(0, state.restore_calls, "未调用 restore")
    H.contains({ c.status }, "为空或损坏", "状态提示")
    H.truthy(c.engine == before_engine, "引擎未变")
end)

return H
