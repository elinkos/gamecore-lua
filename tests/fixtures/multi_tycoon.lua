-- tests/fixtures/multi_tycoon.lua -- 验收宿主 fixture「工坊计数」（合同 .zcode/multi-game-contract.md §4）。
-- 无剧情无背包的资源经营计数模拟：content.tycoon 给出 recipes（产物=输入计数表），
-- handle:produce(recipe) 按配方校验并扣减输入计数、累加产物计数。只做计数与配方
-- （§6 非目标：禁提前开发完整经济系统）；不含剧情/背包/房间字段（§4 禁项）。
--
-- 冻结形状（§3.1）：def = { name="tycoon", version=1, requires={}, setup(ctx)->handle }，
-- ctx = { state, content, log, capability }。requires 为空，不消费 capability 门面。
-- 本文件只 require kernel/multi/* 与 kernel/util.lua，不触碰 legacy RPG 模块。
--
-- 业务 API（§4）：handle:produce(recipe)->result、handle:counts_view()。
-- 可选回调（§3.1）：handle.save_data / handle.load_data / handle.validate / handle.teardown。
--
-- data（纯可序列化）：{ counts={物资名=非负整数}, produced=非负整数 }，live 数据存于能力
-- 私有节（§3.3 section_data 懒建）；counts_view/save_data 均为该节深拷贝。
--
-- content 形状无初始库存（§4 只有 recipes）；空输入表配方（如 recipes.log={}）即计数
-- 模拟的引导手段，否则计数恒为零、无法生产。
--
-- handle.calls：记录生命周期回调调用序（"setup"/"validate"/"load_data"/"save_data"/"teardown"），
-- 供 §5.3 生命周期断言（依赖先行 setup、shutdown 逆序 teardown）；不含业务调用。
--
-- 注入失败开关（§5.3 回滚测试）：content.tycoon.fail_setup 为真值时 setup 抛
-- {code="setup_failed", message=...}，由 new_game 逆序 teardown 已完成能力后重抛（§3.4）；
-- restore 不注入 content，开关不影响读档。
--
-- restore 降级说明：§3.4 的 multi.restore 签名无 content 槽，读档会话查不到 recipes，
-- produce 此时返回 blocked 结果（code="rules_missing"）；counts_view 与存档往返不受影响（§5.5）。
--
-- result 表对齐 kernel/mud_engine.lua 约定 { success, outcome, message, lines, ... }
-- （失败附 code：rules_missing / unknown_recipe / insufficient_inputs）；
-- 契约违规抛 {code="invalid_argument", message=...}（kernel/util 语义）。
-- 调用约定兼容：合同未写明 handle 方法以冒号还是点号调用，两种写法均支持
-- （首参为 handle 本身即冒号约定，左移取业务参数）。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "tycoon"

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
    util.expect(util.is_table(cap_content), "content.tycoon 应为表或 nil。")
    -- 注入失败开关先于内容校验：回滚测试允许只传开关。
    if cap_content.fail_setup then
        util.fail("setup_failed", "tycoon setup 注入失败：" .. tostring(cap_content.fail_setup))
    end
    util.expect(util.is_table(cap_content.recipes),
        "content.tycoon.recipes 应为表（产物=输入计数表）。")
    for product, recipe in pairs(cap_content.recipes) do
        util.expect(util.is_nonempty_string(product),
            "content.tycoon.recipes 的产物名应为非空字符串。")
        util.expect(util.is_table(recipe),
            "content.tycoon.recipes[" .. product .. "] 应为输入计数表（可为空表=无原料配方）。")
        for input, count in pairs(recipe) do
            util.expect(util.is_nonempty_string(input),
                "content.tycoon.recipes[" .. product .. "] 的输入名应为非空字符串。")
            util.expect(util.is_integer(count) and count >= 1,
                "content.tycoon.recipes[" .. product .. "][" .. input .. "] 应为正整数。")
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

        -- content 形如 { tycoon={ recipes={ 产物={输入计数表} } } }；
        -- restore 流程不注入 content（§3.4 签名无 content 槽），此时跳过内容校验与初始化，
        -- 数据由 load_data 回填（§3.5）。
        local content = ctx.content
        local cap_content = nil
        if content ~= nil then
            util.expect(util.is_table(content), "ctx.content 应为表或 nil。")
            cap_content = content.tycoon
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
            section.counts = {}
            section.produced = 0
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

        -- 按配方生产：校验各输入计数充足 → 扣减输入、累加产物与累计生产次数。
        -- 计数不足即拒绝（不改任何计数）。
        function handle.produce(first, second)
            local recipe_name = arg1(first, second)
            if not util.is_nonempty_string(recipe_name) then
                util.fail("invalid_argument", "produce 需要 recipe（非空字符串配方名）。")
            end
            local recipes = nil
            if util.is_table(content) and util.is_table(content.tycoon) then
                recipes = content.tycoon.recipes
            end
            if not util.is_table(recipes) then
                return blocked("rules_missing",
                    "工坊配方未注入（restore 流程不注入 content，无法查 recipes）。")
            end
            local recipe = recipes[recipe_name]
            if not util.is_table(recipe) then
                return blocked("unknown_recipe", "配方不存在：" .. recipe_name .. "。")
            end
            local sec = current_section()
            -- 短缺清单按输入名字节序输出，保证消息可复现。
            local shortage = {}
            for input, need in pairs(recipe) do
                local have = sec.counts[input] or 0
                if have < need then
                    shortage[#shortage + 1] = string.format("%s 需 %d 有 %d", input, need, have)
                end
            end
            table.sort(shortage)
            if #shortage > 0 then
                return blocked("insufficient_inputs",
                    "库存不足，无法生产 " .. recipe_name .. "：" .. table.concat(shortage, "；") .. "。")
            end
            for input, need in pairs(recipe) do
                sec.counts[input] = (sec.counts[input] or 0) - need
            end
            sec.counts[recipe_name] = (sec.counts[recipe_name] or 0) + 1
            sec.produced = (sec.produced or 0) + 1
            local message =
                string.format("已生产 %s（累计生产 %d 次）。", recipe_name, sec.produced)
            local res = result(true, "produced", message)
            res.product = recipe_name
            res.produced = sec.produced
            return res
        end

        -- 计数视图：节深拷贝（restore 后与存档前一致，§5.5）。
        function handle.counts_view()
            return util.deepcopy(current_section())
        end

        ------------------------------------------------------------------
        -- 可选回调（§3.1）：save_data/load_data/validate/teardown
        ------------------------------------------------------------------

        -- 导出 data（game.lua 据此组装 record.sections.tycoon = { version=1, data=... }）。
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
                return "tycoon 存档 data 非表"
            end
            if not util.is_table(data.counts) then
                return "tycoon 存档缺少 counts 字段（应为表）"
            end
            for item, count in pairs(data.counts) do
                if not util.is_nonempty_string(item) then
                    return "tycoon 存档 counts 的键应为非空字符串"
                end
                if not util.is_integer(count) or count < 0 then
                    return "tycoon 存档 counts[" .. item .. "] 应为非负整数"
                end
            end
            if not util.is_integer(data.produced) or data.produced < 0 then
                return "tycoon 存档 produced 字段应为非负整数"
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
