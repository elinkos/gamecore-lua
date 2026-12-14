-- tests/fixtures/multi_puzzle.lua -- 验收宿主 fixture「机关匣」（合同 .zcode/multi-game-contract.md §4）。
-- 回合制状态机解谜：content.puzzle 给出 initial 与 transitions（状态={命令=次态}），
-- handle:apply(command) 按转移表推进状态并累计步数；不含房间/时钟/剧情字段（§4 禁项）。
--
-- 冻结形状（§3.1）：def = { name="puzzle", version=1, requires={}, setup(ctx)->handle }，
-- ctx = { state, content, log, capability }。requires 为空，不消费 capability 门面。
-- 本文件只 require kernel/multi/* 与 kernel/util.lua，不触碰 legacy RPG 模块。
--
-- 业务 API（§4）：handle:apply(command)->result、handle:state_view()。
-- 可选回调（§3.1）：handle.save_data / handle.load_data / handle.validate / handle.teardown。
--
-- data（纯可序列化）：{ state=非空字符串, moves=非负整数 }，live 数据存于能力私有节
-- （§3.3 section_data 懒建）；state_view/save_data 均为该节深拷贝。
--
-- handle.calls：记录生命周期回调调用序（"setup"/"validate"/"load_data"/"save_data"/"teardown"），
-- 供 §5.3 生命周期断言（依赖先行 setup、shutdown 逆序 teardown）；不含业务调用。
--
-- 注入失败开关（§5.3 回滚测试）：content.puzzle.fail_setup 为真值时 setup 抛
-- {code="setup_failed", message=...}，由 new_game 逆序 teardown 已完成能力后重抛（§3.4）；
-- restore 不注入 content，开关不影响读档。
--
-- restore 降级说明：§3.4 的 multi.restore 签名无 content 槽，读档会话查不到 transitions，
-- apply 此时返回 blocked 结果（code="rules_missing"）；state_view 与存档往返不受影响（§5.5）。
--
-- result 表对齐 kernel/mud_engine.lua 约定 { success, outcome, message, lines, ... }
-- （失败附 code：not_initialized / rules_missing / unknown_command）；
-- 契约违规抛 {code="invalid_argument", message=...}（kernel/util 语义）。
-- 调用约定兼容：合同未写明 handle 方法以冒号还是点号调用，两种写法均支持
-- （首参为 handle 本身即冒号约定，左移取业务参数）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "puzzle"

------------------------------------------------------------------
-- 结果构造（对齐 mud_engine 的 result/blocked 形状）
------------------------------------------------------------------

local function result(success, outcome, message, code)
    local res = {
        success = success,
        outcome = outcome,
        message = message,
        lines = { message },
    }
    if code ~= nil then
        res.code = code
    end
    return res
end

local function blocked(code, message)
    return result(false, "blocked", message, code)
end

------------------------------------------------------------------
-- 内容自校验（§3.4：底座不校验 content，各能力自校验）
------------------------------------------------------------------

local function check_content(cap_content)
    util.expect(util.is_table(cap_content), "content.puzzle 应为表或 nil。")
    -- 注入失败开关先于内容校验：回滚测试允许只传开关。
    if cap_content.fail_setup then
        util.fail("setup_failed", "puzzle setup 注入失败：" .. tostring(cap_content.fail_setup))
    end
    util.expect(util.is_nonempty_string(cap_content.initial),
        "content.puzzle.initial 应为非空字符串。")
    util.expect(util.is_table(cap_content.transitions),
        "content.puzzle.transitions 应为表（状态={命令=次态}）。")
    for state_name, row in pairs(cap_content.transitions) do
        util.expect(util.is_nonempty_string(state_name),
            "content.puzzle.transitions 的状态名应为非空字符串。")
        util.expect(util.is_table(row),
            "content.puzzle.transitions[" .. state_name .. "] 应为表（命令=次态）。")
        for command, next_state in pairs(row) do
            util.expect(util.is_nonempty_string(command),
                "content.puzzle.transitions[" .. state_name .. "] 的命令名应为非空字符串。")
            util.expect(util.is_nonempty_string(next_state),
                "content.puzzle.transitions[" .. state_name .. "][" .. command
                    .. "] 的次态应为非空字符串。")
        end
    end
end

------------------------------------------------------------------
-- 能力 def
------------------------------------------------------------------

local def = {
    name = CAP_NAME,
    version = 1,
    requires = {},
    setup = function(ctx)
        local calls = { "setup" } -- 生命周期调用序记录起点

        util.expect(util.is_table(ctx), "setup 需要 ctx 表。")
        util.expect(util.is_table(ctx.state), "ctx.state 应为会话状态表。")

        -- content 形如 { puzzle={ initial=..., transitions={ 状态={命令=次态} } } }；
        -- restore 流程不注入 content（§3.4 签名无 content 槽），此时跳过内容校验与初始化，
        -- 数据由 load_data 回填（§3.5）。
        local content = ctx.content
        local cap_content = nil
        if content ~= nil then
            util.expect(util.is_table(content), "ctx.content 应为表或 nil。")
            cap_content = content.puzzle
        end
        if cap_content ~= nil then
            check_content(cap_content)
        end

        -- 能力私有节（§3.3）：live 数据存放处，save/load 直接搬运。
        local session = ctx.state
        local section = session_state.section_data(session, CAP_NAME)
        for key in pairs(section) do
            section[key] = nil
        end
        if cap_content ~= nil then
            section.state = cap_content.initial
            section.moves = 0
        end

        local handle = { calls = calls }

        -- 每次经 section_data 取节（§3.3 懒建）：不闭包持有，避免外部替换节表后读到旧表。
        local function current_section()
            return session_state.section_data(session, CAP_NAME)
        end

        -- 调用约定归一：首参为 handle 本身（冒号约定）则左移取业务参数。
        local function arg1(first, second)
            if first == handle then
                return second
            end
            return first
        end

        local function arg2(first, second, third)
            if first == handle then
                return second, third
            end
            return first, second
        end

        ------------------------------------------------------------------
        -- 业务 API（§4）
        ------------------------------------------------------------------

        -- 回合制推进：transitions[当前状态][命令] = 次态；无去向即拒绝（不计步）。
        function handle.apply(first, second)
            local command = arg1(first, second)
            if not util.is_nonempty_string(command) then
                util.fail("invalid_argument", "apply 需要 command（非空字符串）。")
            end
            local sec = current_section()
            if not util.is_nonempty_string(sec.state) then
                return blocked("not_initialized",
                    "机关匣尚未初始化（缺少 content.puzzle.initial 且数据尚未回填）。")
            end
            local transitions = nil
            if util.is_table(content) and util.is_table(content.puzzle) then
                transitions = content.puzzle.transitions
            end
            if not util.is_table(transitions) then
                return blocked("rules_missing",
                    "机关匣规则未注入（restore 流程不注入 content，无法查 transitions）。")
            end
            local row = transitions[sec.state]
            local next_state = util.is_table(row) and row[command] or nil
            if not util.is_nonempty_string(next_state) then
                return blocked("unknown_command",
                    string.format("命令 %s 在状态 %s 下不可用。", command, sec.state))
            end
            sec.state = next_state
            sec.moves = (sec.moves or 0) + 1
            local message =
                string.format("机关匣切换到状态 %s（第 %d 步）。", next_state, sec.moves)
            local res = result(true, "state_changed", message)
            res.state = next_state
            res.moves = sec.moves
            return res
        end

        -- 状态视图：节深拷贝（restore 后与存档前一致，§5.5）。
        function handle.state_view()
            return util.deepcopy(current_section())
        end

        ------------------------------------------------------------------
        -- 可选回调（§3.1）：save_data/load_data/validate/teardown
        ------------------------------------------------------------------

        -- 导出 data（game.lua 据此组装 record.sections.puzzle = { version=1, data=... }）。
        function handle.save_data(first, second)
            calls[#calls + 1] = "save_data"
            local st = arg1(first, second) or session
            return util.deepcopy(session_state.section_data(st, CAP_NAME))
        end

        -- 回填会话节（§3.5：校验通过后逐节 load_data 回填 session_state.sections）。
        -- 坏档拦截在 game.lua（save_invalid）；此处只对直接误用保持响亮失败。
        function handle.load_data(first, second, third)
            calls[#calls + 1] = "load_data"
            local st, data = arg2(first, second, third)
            st = st or session
            util.expect(util.is_table(data), "load_data 需要 data 表。")
            local section = session_state.section_data(st, CAP_NAME)
            for key in pairs(section) do
                section[key] = nil
            end
            for key, value in pairs(data) do
                section[key] = util.deepcopy(value)
            end
        end

        -- 存档数据校验（§3.5 分支「能力 validate 返回消息」）：nil 通过，字符串即坏档消息
        -- （消息含字段名，供 §5.6 断言）。只做 data 结构校验；restore 无 content，不做交叉校验。
        function handle.validate(first, second, third)
            calls[#calls + 1] = "validate"
            local data = arg2(first, second, third)
            if not util.is_table(data) then
                return "puzzle 存档 data 非表"
            end
            if not util.is_nonempty_string(data.state) then
                return "puzzle 存档缺少 state 字段（应为非空字符串）"
            end
            if not util.is_integer(data.moves) or data.moves < 0 then
                return "puzzle 存档 moves 字段应为非负整数"
            end
            return nil
        end

        -- 关停（§3.4 shutdown 逆序 teardown）：纯 Lua 表无资源，只记调用序。
        function handle.teardown()
            calls[#calls + 1] = "teardown"
        end

        return handle
    end,
}

return def
