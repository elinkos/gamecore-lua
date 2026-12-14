-- tests/test_gui_tap.lua -- GUI 点击/触摸路径与自适应布局测试（PLAN §11.3）。
-- 验证 input_controller.lua 的 tap 分派、compute_layout 与 build_room_action_rows：
-- 真实内核引擎 + mock ops（screen_to_local 恒等换算）+ 手工登记的命中矩形。
-- 不 mock gui（controller 不含任何 Defold API）。全部规则由内核裁决。

local H = require("tests.helpers")
local controller = require("examples.guihe.main.input_controller")
local rpg = require("kernel.init")
local W = require("tests.world")

-- mock adapter ops：记录调用，允许按用例改写行为；screen_to_local 为恒等换算。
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
        screen_to_local = function(sx, sy) return sx, sy end,
    }
    return ops, state
end

-- spy 引擎：委托真实引擎并统计 execute/execute_action 调用（证明点击路径正确分派）。
local function spy_engine(real)
    local spy = { action_calls = {}, execute_calls = 0 }
    function spy:get_pending_prompt() return real:get_pending_prompt() end
    function spy:story_reply(id, payload) return real:story_reply(id, payload) end
    function spy:execute(line)
        spy.execute_calls = spy.execute_calls + 1
        return real:execute(line)
    end
    function spy:execute_action(id)
        spy.action_calls[#spy.action_calls + 1] = id
        return real:execute_action(id)
    end
    function spy:get_room_view(room_id) return real:get_room_view(room_id) end
    function spy:save(options) return real:save(options) end
    function spy:is_busy() return real:is_busy() end
    function spy:get_clock() return real:get_clock() end
    function spy:get_output() return real:get_output() end
    function spy:get_current_room_id() return real:get_current_room_id() end
    return spy
end

-- 登记一行命中区（场景坐标 y 自底向上），返回该行中心的点击坐标。
local function register_row(c, target, x0, x1, y0, y1)
    controller.add_tap_rect(c, target, x0, x1, y0, y1)
    return (x0 + x1) / 2, (y0 + y1) / 2
end

local function find_room(content, room_id)
    for _, room in ipairs(content.mud_rooms) do
        if room.id == room_id then
            return room
        end
    end
    H.fail("内容中不存在房间: " .. tostring(room_id))
end

------------------------------------------------------------------
-- 房间行动点击
------------------------------------------------------------------

H.test("[点击] 房间行动行 → execute_action 分派一次", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    local spy = spy_engine(real)
    local c = controller.new(spy, make_ops())
    local look_target
    for _, row in ipairs(controller.build_room_action_rows(real:get_room_view())) do
        if row.target.action_id == "look" then look_target = row.target end
    end
    H.truthy(look_target, "入口房间存在 look 行动行")
    local x, y = register_row(c, look_target, 24, 500, 660, 687)
    H.truthy(controller.handle_click(c, x, y), "点击被消费")
    H.eq(1, #spy.action_calls, "execute_action 恰好一次")
    H.eq("look", spy.action_calls[1], "action id 为 look")
    H.not_contains({ c.status }, "[拒绝]", "成功结果不带拒绝标记")
    H.eq(0, spy.execute_calls, "未走文本命令路径")
end)

H.test("[点击] 出口行动行 → 房间变化", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    local before = real:get_current_room_id()
    local c = controller.new(real, make_ops())
    local exit_target
    for _, row in ipairs(controller.build_room_action_rows(real:get_room_view())) do
        if row.target.action_id:sub(1, 3) == "go:" then exit_target = row.target end
    end
    H.truthy(exit_target, "存在出口行动行")
    local x, y = register_row(c, exit_target, 24, 500, 600, 627)
    H.truthy(controller.handle_click(c, x, y), "点击被消费")
    H.neq(before, real:get_current_room_id(), "点击出口移动了房间")
end)

H.test("[点击] 不可用行动行 → 显示内核拒绝原因，不抛错不启动剧情", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    H.truthy(real:execute("go west").success, "移动到栈桥")
    local c = controller.new(real, make_ops())
    local blocked_row
    for _, row in ipairs(controller.build_room_action_rows(real:get_room_view())) do
        if row.color == "muted" then blocked_row = row end
    end
    H.truthy(blocked_row, "存在灰显的不可用行动（阵眼需先看告示）")
    H.contains({ blocked_row.text }, "（", "灰显文本带内核原因括注")
    local x, y = register_row(c, blocked_row.target, 24, 500, 600, 627)
    H.truthy(controller.handle_click(c, x, y), "点击被消费")
    H.contains({ c.status }, "[拒绝]", "显示内核拒绝结果")
    H.falsy(real:is_busy(), "未误启动剧情")
end)

H.test("[点击] 行命中带 ±10px 垂直容差（触屏友好）", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    local spy = spy_engine(real)
    local c = controller.new(spy, make_ops())
    -- 行带 y0=660..y1=687，中心 673.5，容差半带 23.5；点击 683（行内偏下）与 701（容差外）
    controller.add_tap_rect(c, { type = "room_action", action_id = "look" }, 24, 500, 660, 687)
    H.truthy(controller.handle_click(c, 100, 683), "行内偏下命中")
    H.eq(1, #spy.action_calls, "execute_action 调用一次")
    H.falsy(controller.handle_click(c, 100, 701), "超出容差不命中")
    H.eq(1, #spy.action_calls, "未额外调用")
end)

H.test("[点击] 空白处不消费且引擎零调用", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    local spy = spy_engine(real)
    local c = controller.new(spy, make_ops())
    register_row(c, { type = "save_slot", slot = "1" }, 1000, 1100, 600, 620)
    H.falsy(controller.handle_click(c, 30, 100), "未命中返回 false")
    H.eq(0, #spy.action_calls, "execute_action 未调用")
    H.eq(0, spy.execute_calls, "execute 未调用")
end)

H.test("[点击] 未注入 screen_to_local 时点击不消费", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    local c = controller.new(real, {})
    controller.add_tap_rect(c, { type = "room_action", action_id = "look" }, 24, 500, 660, 687)
    H.falsy(controller.handle_click(c, 100, 673), "无换算能力则不消费")
end)

------------------------------------------------------------------
-- 剧情提示点击（选项 / 翻页 / 继续）
------------------------------------------------------------------

-- 走查到阿芦 choice（与 test_gui_input 相同路径）
local function to_choice(real)
    real:ensure_initial_room()
    real:execute("go east")
    real:execute("drink drink_soup")
    real:execute("ask ask_soup_girl")
    real:story_reply(real:get_pending_prompt().prompt_id)
    local prompt = real:get_pending_prompt()
    H.eq("choice", prompt.kind, "处于 choice 提示")
    return prompt
end

H.test("[点击] 选项行 → 0 基序号映射到内核选项 1", function()
    local real = W.new_engine()
    local prompt = to_choice(real)
    local c = controller.new(real, make_ops())
    local opt_target
    for _, row in ipairs(controller.build_prompt_rows(prompt)) do
        if row.target and row.target.type == "prompt_option" then
            opt_target = opt_target or row.target
        end
    end
    H.truthy(opt_target, "选项行带 prompt_option target")
    H.eq(0, opt_target.option_index, "第一项为 0 基")
    local x, y = register_row(c, opt_target, 24, 500, 500, 526)
    H.truthy(controller.handle_click(c, x, y), "点击被消费")
    W.finish_story(real)
    H.truthy(real:get_flags().zyty_guihe_answer_hostage ~= nil, "点击选项 0 = 内核选项 1（hostage）")
end)

H.test("[点击] 提示区：多页点按翻页，末页对白继续", function()
    local content = W.load_content()
    table.insert(content.story_segments.segments, {
        name = "test_paged_dialogue",
        steps = {
            { kind = "dialogue", speaker = "说书人", text = string.rep("书", 500) },
        },
    })
    table.insert(content.mud_rooms[5].interactables,
        { id = "probe_paged", name = "长回书", command = "paged",
          flow = { type = "story", targetId = "test_paged_dialogue" } })
    local real = W.new_engine({ content = content })
    real:ensure_initial_room()
    real:execute("go south")
    H.truthy(real:execute("paged probe_paged").success, "长对白剧情启动")
    local before_id = real:get_pending_prompt().prompt_id
    local c = controller.new(real, make_ops())
    c.per_page = 8
    H.truthy(controller.prompt_total_pages(real:get_pending_prompt(), c.per_page) >= 2, "确为多页")
    local x, y = register_row(c, { type = "prompt_area" }, 24, 500, 400, 600)
    H.truthy(controller.handle_click(c, x, y), "点按被消费")
    H.eq(2, c.prompt_page, "翻到第 2 页")
    H.eq(before_id, real:get_pending_prompt().prompt_id, "翻页不推进剧情")
    H.truthy(controller.handle_click(c, x, y), "末页点按")
    H.falsy(real:is_busy(), "对白末页点按继续剧情（单步段完成）")
end)

H.test("[点击] 提示区：choice 翻页点按不提交", function()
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
    local real = W.new_engine({ content = content })
    real:ensure_initial_room()
    real:execute("go south")
    H.truthy(real:execute("pagedc probe_paged_choice").success, "长题面选择启动")
    local before_id = real:get_pending_prompt().prompt_id
    local c = controller.new(real, make_ops())
    c.per_page = 8
    local x, y = register_row(c, { type = "prompt_area" }, 24, 500, 400, 600)
    controller.handle_click(c, x, y)
    H.eq(2, c.prompt_page, "翻页")
    controller.handle_click(c, x, y)
    H.eq(2, c.prompt_page, "已在末页")
    H.truthy(real:is_busy(), "choice 末页点按不提交")
    H.eq(before_id, real:get_pending_prompt().prompt_id, "提示未变")
end)

------------------------------------------------------------------
-- 存读档槽位点击（复用宿主命令路径）
------------------------------------------------------------------

H.test("[点击] 存档槽位 → 复用宿主 save 路径", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    local ops, state = make_ops()
    local c = controller.new(real, ops)
    local x, y = register_row(c, { type = "save_slot", slot = "2" }, 24, 120, 90, 110)
    H.truthy(controller.handle_click(c, x, y), "点击被消费")
    H.eq(1, #state.writes, "write_save 调用一次")
    H.eq("2", state.writes[1].slot, "槽位 2")
    H.eq(1, state.writes[1].record.version, "record 为有效存档")
    H.contains({ c.status }, "已存档到槽位 2", "成功状态")
end)

H.test("[点击] 存档槽位 sys.save=false → 显示存档失败", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    local ops, state = make_ops()
    state.save_result = false
    local c = controller.new(real, ops)
    local x, y = register_row(c, { type = "save_slot", slot = "1" }, 24, 120, 90, 110)
    controller.handle_click(c, x, y)
    H.eq(1, #state.writes, "write_save 已调用")
    H.not_contains({ c.status }, "已存档", "不得显示已存档")
    H.contains({ c.status }, "存档失败", "显示失败")
end)

H.test("[点击] 读档槽位：有效记录恢复引擎与一次性状态", function()
    local source = W.new_engine()
    source:ensure_initial_room()
    source:execute("go east")
    source:execute("drink drink_soup")
    local record = source:save()

    local ops, state = make_ops()
    state.read_result = record
    local real = W.new_engine()
    real:ensure_initial_room()
    local c = controller.new(real, ops)
    local x, y = register_row(c, { type = "load_slot", slot = "1" }, 24, 120, 90, 110)
    H.truthy(controller.handle_click(c, x, y), "点击被消费")
    H.eq(1, state.restore_calls, "restore 调用一次")
    H.contains({ c.status }, "已读档", "成功状态")
    H.eq("zyty_guihe_soup_stall", c.engine:get_current_room_id(), "恢复到汤摊")
    local replay = c.engine:execute("drink drink_soup")
    H.eq("exhausted", replay.code, "读档后一次性不可重放")
end)

H.test("[点击] 读档槽位：无效记录拒绝恢复", function()
    local ops, state = make_ops()
    state.read_result = "garbage"
    local real = W.new_engine()
    real:ensure_initial_room()
    local c = controller.new(real, ops)
    local before_engine = c.engine
    local x, y = register_row(c, { type = "load_slot", slot = "3" }, 24, 120, 90, 110)
    controller.handle_click(c, x, y)
    H.eq(0, state.restore_calls, "未调用 restore")
    H.contains({ c.status }, "为空或损坏", "状态提示")
    H.truthy(c.engine == before_engine, "引擎未变")
end)

------------------------------------------------------------------
-- 自适应布局与行动行构建
------------------------------------------------------------------

H.test("[布局] 1280x800 桌面基准", function()
    local layout = controller.compute_layout(1280, 800)
    H.eq(56, layout.columns, "满列数（沿用 §7.1 折行预算）")
    H.falsy(layout.narrow, "非窄屏")
    H.truthy(layout.bottom_limit <= layout.status_y, "内容底界不侵入状态行")
    H.truthy(layout.prompt_per_page >= 3 and layout.prompt_per_page <= 8, "分页预算钳制 3..8")
    H.truthy(layout.content_top < layout.bottom_limit, "内容区为正")
end)

H.test("[布局] 390x844 手机竖屏（HTML5 Stretch）", function()
    local layout = controller.compute_layout(390, 844)
    H.truthy(layout.narrow, "窄屏")
    H.truthy(layout.columns >= 8 and layout.columns < 56, "列数收缩且有下界")
    H.truthy(layout.prompt_per_page >= 3 and layout.prompt_per_page <= 8, "分页预算")
    H.truthy(layout.bottom_limit <= layout.status_y, "底界不侵入状态行")
    H.truthy(layout.content_top < layout.bottom_limit, "内容区为正")
end)

H.test("[布局] 极小屏钳制（120x200 → 下界）", function()
    local layout = controller.compute_layout(120, 200)
    H.eq(controller.MIN_WIDTH, layout.width, "宽度下界钳制")
    H.eq(controller.MIN_HEIGHT, layout.height, "高度下界钳制")
    H.truthy(layout.columns >= 8, "列数下界")
    H.truthy(layout.bottom_limit <= layout.status_y, "底界不侵入状态行")
    H.truthy(layout.content_top < layout.bottom_limit, "内容区为正")
end)

H.test("[布局] 行动行：含 look/explore/出口/交互对象", function()
    local real = W.new_engine()
    real:ensure_initial_room()
    real:execute("go east")   -- 汤摊：出口 + 喝汤/问阿芦交互
    local rows = controller.build_room_action_rows(real:get_room_view())
    local kinds = {}
    for _, row in ipairs(rows) do
        local id = row.target.action_id
        if id == "look" or id == "explore" then kinds[id] = true end
        if id:sub(1, 3) == "go:" then kinds.exit = true end
        if id:sub(1, 9) == "interact:" then kinds.interact = true end
        H.truthy(row.target and row.target.type == "room_action", "行动行带 room_action target")
    end
    H.truthy(kinds.look and kinds.explore and kinds.exit and kinds.interact,
        "四类行动齐备: " .. H.keys(kinds))
end)

H.test("[布局] 行动行：exhaustedBehavior=hide 的耗尽交互从视图消失", function()
    local content = W.load_content()
    local cfg_room_id = content.game_config.initialMudRoomId
    local room = find_room(content, cfg_room_id)
    table.insert(room.interactables, {
        id = "probe_hidden", name = "隐匿物", command = "peek",
        effects = { { type = "text", text = "你摸了摸。" } },
        execution = { maxExecutions = 1, exhaustedBehavior = "hide",
                      exhaustedMessage = "已无痕迹。" },
    })
    local real = W.new_engine({ content = content })
    real:ensure_initial_room()
    local before = #controller.build_room_action_rows(real:get_room_view())
    local res = real:execute("peek probe_hidden")
    H.truthy(res.success, "首次执行成功")
    local after = #controller.build_room_action_rows(real:get_room_view())
    H.eq(1, before - after, "耗尽后 hide 行动不可见")
end)

return H
