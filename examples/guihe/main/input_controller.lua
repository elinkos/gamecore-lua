-- examples/guihe/main/input_controller.lua -- GUI 输入路径纯逻辑模块。
-- 不引用任何 Defold API：adapter 能力以 ops 注入（save_slot_path/write_save/read_save/
-- restore/screen_to_local）。screen_to_local(sx, sy) -> x, y（场景坐标），由
-- gui_script 用 gui.screen_to_local 于持久参考节点实现；纯 Lua 测试注入恒等变换。
-- 引擎为注入的内核会话实例（真实引擎或测试替身）。
-- 输入语义（PLAN §7.1.1）：
--   1) 剧情提示优先于空行检查：dialogue 下空行/任意内容都继续；choice 下空行/非数字
--      仅提示序号不提交；
--   2) 非剧情状态下空行被忽略（不调用引擎）；
--   3) 空格（continue）：提示区多页时翻页；dialogue 单页/末页等价回车继续；
--      choice 不提交；
--   4) sys.save 返回值必须检查：false/nil 显示「存档失败」，busy 抛 story_busy 捕获为失败。
-- 点击/触摸（PLAN §11.2）：
--   gui_script 渲染期登记 c.tap_rects（场景坐标行矩形 + target），handle_click 命中
--   最近/最小矩形后分派：room_action→execute_action；prompt_option→submit(序号)；
--   prompt_area→continue 语义；save_slot/load_slot→submit("save/load N")。
--   全部游戏规则仍由内核裁决（不可用行动同样调用内核，UI 只显示结果）。
-- 自适应布局（PLAN §11.2）：compute_layout(width, height) 纯函数按实际宽高产出
--   列数/字号/各区行数与分页预算，窄屏（<720）缩字号、各区行数有下界钳制。

local M = {}

M.COLUMNS = 56          -- 折行字符预算（供渲染与分页共用，gui_script 读取）
M.CONTENT_PER_PAGE = 8  -- 每页内容行数（页尾另有恒置提示行）
M.MIN_COLUMNS = 8       -- 自适应列数下界（PLAN §11.2，compute_layout 钳制）
M.MAX_COLUMNS = M.COLUMNS

local function fmt_result(res)
    return (res.success and "" or "[拒绝] ") .. tostring(res.message) ..
        (res.code and (" (" .. res.code .. ")") or "")
end

-- 按 UTF-8 字符折行，不拆碎中文序列。
function M.wrap(value, columns)
    local out, row, count = {}, "", 0
    for ch in tostring(value or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        if ch == "\n" then
            out[#out + 1], row, count = row, "", 0
        else
            if count >= columns then
                out[#out + 1], row, count = row, "", 0
            end
            row, count = row .. ch, count + 1
        end
    end
    out[#out + 1] = row
    return out
end

-- 删除一个 UTF-8 字符（退格）。
function M.delete_one_char(text)
    local chars = {}
    for ch in tostring(text or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        chars[#chars + 1] = ch
    end
    table.remove(chars)
    return table.concat(chars)
end

function M.new(engine, ops)
    return {
        engine = engine,
        ops = ops or {},
        input = "",
        status = "",
        render_dirty = true,
        last_prompt_id = nil,
        prompt_page = 1,
        per_page = M.CONTENT_PER_PAGE,  -- gui_script 按 compute_layout 更新
        tap_rects = {},                 -- 渲染期登记：{x0,x1,y0,y1,target}
    }
end

function M.mark_dirty(c)
    c.render_dirty = true
end

function M.get_prompt(c)
    return c.engine and c.engine:get_pending_prompt()
end

-- 剧情提示内容行（不含页尾提示行）：speaker + 折行正文 + 选项行。
function M.build_prompt_rows(prompt)
    local rows = {}
    if prompt.speaker then
        rows[#rows + 1] = { text = prompt.speaker .. "：", color = "green" }
    end
    for _, line in ipairs(M.wrap(prompt.text, M.COLUMNS)) do
        rows[#rows + 1] = { text = line, color = "white" }
    end
    if prompt.kind == "choice" then
        for i, option in ipairs(prompt.options) do
            rows[#rows + 1] = { text = string.format("[%d] %s", i - 1, option),
                color = "gold",
                target = { type = "prompt_option", option_index = i - 1 } }
        end
    end
    return rows
end

function M.prompt_total_pages(prompt, per_page)
    per_page = per_page or M.CONTENT_PER_PAGE
    return math.max(1, math.ceil(#M.build_prompt_rows(prompt) / per_page))
end

------------------------------------------------------------------
-- 自适应布局（纯函数，PLAN §11.2）
-- y 坐标为「自顶部向下」的距离；render 侧换算到 Defold 自底向上坐标。
------------------------------------------------------------------

M.MIN_WIDTH = 200      -- 极小屏下界钳制
M.MIN_HEIGHT = 320
M.NARROW_WIDTH = 720   -- 低于该宽度视为窄屏（缩字号、短文案）
M.OUTPUT_MIN_ROWS = 3
M.PROMPT_MIN_PAGE_ROWS = 3
M.PROMPT_MAX_PAGE_ROWS = 8

function M.compute_layout(width, height)
    width = math.max(M.MIN_WIDTH, tonumber(width) or 1280)
    height = math.max(M.MIN_HEIGHT, tonumber(height) or 800)
    local narrow = width < M.NARROW_WIDTH
    local margin = 24

    local font_title = narrow and 18 or 26
    local font_clock = narrow and 14 or 20
    local font_body = narrow and 16 or 20
    local font_small = narrow and 13 or 18
    local font_input = narrow and 16 or 22

    -- CJK 字宽 ≈ 字号（HarmonyOS Sans 等宽近似），列数按可排字符数钳制
    local columns = math.floor((width - margin * 2) / font_body)
    columns = math.max(M.MIN_COLUMNS, math.min(M.MAX_COLUMNS, columns))

    local body_row_h = font_body + 7            -- 桌面 20 → 27（沿用 §7.1 行距）
    local prompt_row_h = font_body + 6          -- 桌面 20 → 26

    -- 头部：标题 / 时钟 / 存读档槽位，共 3 行
    local title_y = 16
    local clock_y = title_y + font_title + 10
    local slots_y = clock_y + font_clock + 10
    local content_top = slots_y + font_small + 12

    -- 底部固定：状态行 + 输入行（恒可见）
    local status_y = height - 92
    local input_y = height - 52
    local bottom_limit = height - 104           -- 内容区不得侵入状态行

    local region_h = math.max(0, bottom_limit - content_top)
    local actions_max = math.max(3, math.floor(region_h * 0.4 / body_row_h))
    local output_rows = math.max(M.OUTPUT_MIN_ROWS,
        math.floor((region_h - 2 * body_row_h) / body_row_h))

    -- 提示区分页预算：留 2 行（标签+提示行）与最少输出行，行数钳制在 3..8
    local prompt_per_page = math.max(M.PROMPT_MIN_PAGE_ROWS,
        math.min(M.PROMPT_MAX_PAGE_ROWS,
            math.floor((region_h - 2 * prompt_row_h - M.OUTPUT_MIN_ROWS * body_row_h)
                / prompt_row_h)))

    return {
        width = width, height = height, margin = margin,
        narrow = narrow,
        columns = columns,
        font_title = font_title, font_clock = font_clock,
        font_body = font_body, font_small = font_small, font_input = font_input,
        body_row_h = body_row_h, prompt_row_h = prompt_row_h,
        title_y = title_y, clock_y = clock_y, slots_y = slots_y,
        content_top = content_top,
        status_y = status_y, input_y = input_y, bottom_limit = bottom_limit,
        actions_max = actions_max,
        output_rows = output_rows,
        prompt_per_page = prompt_per_page,
    }
end

------------------------------------------------------------------
-- 房间行动行（PLAN §11.2）：内核视图 → 可渲染/可点按行；UI 不写规则
------------------------------------------------------------------

-- 把 get_room_view 的 actions 转为行：available 白色可点，blocked 灰显带内核原因。
function M.build_room_action_rows(view)
    local rows = {}
    if not view or not view.actions then
        return rows
    end
    for _, action in ipairs(view.actions) do
        local row
        if action.is_available then
            local prefix = (action.kind == "travel") and "→ " or "· "
            row = { text = prefix .. tostring(action.name), color = "white" }
        else
            row = { text = "× " .. tostring(action.name)
                .. "（" .. tostring(action.blocked_reason or "不可用") .. "）",
                color = "muted" }
        end
        row.target = { type = "room_action", action_id = action.id }
        rows[#rows + 1] = row
    end
    return rows
end

------------------------------------------------------------------
-- 点击/触摸命中与分派（PLAN §11.2）
------------------------------------------------------------------

M.TAP_TOLERANCE = 10  -- 行矩形上下各加 10px 命中容差

-- 渲染期由 gui_script 登记命中区（场景坐标 y 自底向上）。
function M.add_tap_rect(c, target, x0, x1, y0, y1)
    c.tap_rects[#c.tap_rects + 1] = { x0 = x0, x1 = x1, y0 = y0, y1 = y1, target = target }
end

function M.clear_tap_rects(c)
    for i = #c.tap_rects, 1, -1 do c.tap_rects[i] = nil end
end

-- 点击分派：全部经由既有 submit/handle_action 路径或 engine:execute_action，
-- 与键盘输入共享同一语义（含 busy 接管、0 基映射、sys.save 失败显示）。
function M.dispatch_tap(c, target)
    target = target or {}
    if target.type == "room_action" then
        c.status = fmt_result(c.engine:execute_action(target.action_id))
        c.render_dirty = true
    elseif target.type == "prompt_option" then
        M.submit(c, tostring(target.option_index))
    elseif target.type == "prompt_area" then
        M.handle_action(c, "continue", { pressed = true })
    elseif target.type == "save_slot" then
        M.submit(c, "save " .. tostring(target.slot))
    elseif target.type == "load_slot" then
        M.submit(c, "load " .. tostring(target.slot))
    end
end

-- screen_x/screen_y 为 on_input 的 action.screen_x/screen_y；经注入的
-- ops.screen_to_local 换算到场景坐标后命中。命中优先级行：矩形更小者（更具体）
-- 胜过更大者；同大小取中心最近。无命中返回 false（不消费）。
function M.handle_click(c, screen_x, screen_y)
    local to_local = c.ops and c.ops.screen_to_local
    if type(to_local) ~= "function" then
        return false
    end
    local ok, x, y = pcall(to_local, screen_x, screen_y)
    if not ok or type(x) ~= "number" or type(y) ~= "number" then
        return false
    end

    local best = nil
    local best_area, best_dist = nil, nil
    for _, rect in ipairs(c.tap_rects or {}) do
        if x >= rect.x0 and x <= rect.x1 then
            local cy = (rect.y0 + rect.y1) / 2
            local half = (rect.y1 - rect.y0) / 2 + M.TAP_TOLERANCE
            local dist = math.abs(y - cy)
            if dist <= half then
                local area = (rect.x1 - rect.x0) * (rect.y1 - rect.y0)
                if not best
                    or area < best_area
                    or (area == best_area and dist < best_dist) then
                    best, best_area, best_dist = rect, area, dist
                end
            end
        end
    end
    if not best then
        return false
    end
    M.dispatch_tap(c, best.target)
    return true
end

-- 提交一行输入。剧情提示优先于空行检查（见模块头注）。
function M.submit(c, line)
    local cmd = tostring(line or "")
    c.input = ""
    local prompt = M.get_prompt(c)

    if prompt then
        if prompt.kind == "choice" then
            if cmd == "" then
                c.status = "请输入选项序号（0.." .. (#prompt.options - 1) .. "）"
                c.render_dirty = true
                return
            end
            local index = tonumber(cmd)
            if index then
                -- UI 用 0 基序号展示；内核 1 基
                c.status = fmt_result(c.engine:story_reply(prompt.prompt_id, index + 1))
            else
                c.status = "请输入选项序号（0.." .. (#prompt.options - 1) .. "）"
            end
        else
            -- dialogue：空行/任意内容都继续
            c.status = fmt_result(c.engine:story_reply(prompt.prompt_id))
        end
        c.render_dirty = true
        return
    end

    -- 非剧情空行忽略（不调用引擎）
    if cmd == "" then
        return
    end

    -- 宿主命令：save <槽位>
    local slot = cmd:match("^save%s+([1-3])$")
    if slot then
        local ok_export, record_or_err = pcall(c.engine.save, c.engine)
        if not ok_export then
            c.status = "存档失败: " .. tostring(record_or_err and record_or_err.message or record_or_err)
                .. (record_or_err and record_or_err.code and (" (" .. record_or_err.code .. ")") or "")
            c.render_dirty = true
            return
        end
        local written = c.ops.write_save(slot, record_or_err)
        if written == true then
            c.status = "已存档到槽位 " .. slot
        else
            c.status = "存档失败: 存储返回 " .. tostring(written)
        end
        c.render_dirty = true
        return
    end

    -- 宿主命令：load <槽位>
    slot = cmd:match("^load%s+([1-3])$")
    if slot then
        local ok_read, record = pcall(c.ops.read_save, slot)
        if ok_read and type(record) == "table" and record.version then
            local ok_restore, engine_or_err = pcall(c.ops.restore, record)
            if ok_restore then
                c.engine = engine_or_err
                c.last_prompt_id = nil
                c.prompt_page = 1
                c.status = "已读档（槽位 " .. slot .. "）"
            else
                c.status = "读档失败: " .. tostring(engine_or_err)
            end
        else
            c.status = "槽位 " .. slot .. " 为空或损坏"
        end
        c.render_dirty = true
        return
    end

    -- 内核命令
    c.status = fmt_result(c.engine:execute(cmd))
    c.render_dirty = true
end

-- 动作处理入口。action_name ∈ "text"|"backspace"|"enter"|"continue"；
-- action 为宿主动作表（{text=?, pressed=?, released=?}）。返回是否消费该输入。
function M.handle_action(c, action_name, action)
    action = action or {}
    if action_name == "text" and action.text then
        c.input = c.input .. action.text
        c.render_dirty = true
        return true
    elseif action_name == "backspace" and action.pressed then
        c.input = M.delete_one_char(c.input)
        c.render_dirty = true
        return true
    elseif action_name == "enter" and action.pressed then
        M.submit(c, c.input)
        c.render_dirty = true
        return true
    elseif action_name == "continue" and action.pressed then
        -- 空格/点击提示区：多页翻页；dialogue 单页/末页等价回车继续；choice 不提交
        local prompt = M.get_prompt(c)
        if prompt then
            local total = M.prompt_total_pages(prompt, c.per_page)
            if total > 1 and (c.prompt_page or 1) < total then
                c.prompt_page = c.prompt_page + 1
                c.render_dirty = true
                return true
            end
            if prompt.kind == "dialogue" then
                M.submit(c, c.input)
                c.render_dirty = true
                return true
            end
            return true
        end
        return false
    end
    return false
end

return M
