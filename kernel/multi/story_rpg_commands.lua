-- kernel/multi/story_rpg_commands.lua -- 可选 RPG 具名剧情命令桥（addon 模块，2026-12）。
--
-- 定位：响应 CORE-CAPABILITIES §7.3（剧情命令面扩容），在不修改冻结模块
-- story_resources.lua / story.lua 的前提下，通过 story.def options.commands
-- 注入数据驱动的高频具名资源命令：
--   item(item_id[, count])          -> rules:apply { effects = { grant_items = { [id]=n } } }
--   cost_item(item_id[, count])     -> rules:apply { effects = { remove_items = { [id]=n } } }
--   get_money(amount[, currency])   -> rules:apply { effects = { grant_currencies = { [cur]=n } } }
--   cost_money(amount[, currency])  -> rules:apply { effects = { charge = { [cur]=n } } }
--   give_currency(currency, amount) -> rules:apply { effects = { grant_currencies = { [cur]=n } } }
--   cost_currency(currency, amount) -> rules:apply { effects = { charge = { [cur]=n } } }
--
-- 通用与安全约束：
--   * 无任何硬编码游戏专名或默认币种名称（1 参 get_money/cost_money 仅当宿主在
--     wire options 中显式配置 default_currency 时可用，否则可通过 2 参指定币种）；
--   * 全额走 rules:apply + txn_gate 提交回执（clear_receipt / receipt 钩子），
--     与 story_resources.lua 保持同一游标停留、story_command_blocked 与恰一次恢复语义；
--   * 禁止 require legacy 十模块与 wallet/inventory/rules/transact 源文件；
--   * wire 产出的 kit 为单会话耗材，跨会话复用明确拒绝 invalid_argument。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "story_rpg_commands"
local MAX_SAFE_INT = 9007199254740991 -- 2^53 - 1
local WIRE_OPT_KEYS = { default_currency = true, commands = true }
local DEF_OPT_KEYS = { kit = true }
local ALL_COMMAND_NAMES = {
    item = true,
    cost_item = true,
    get_money = true,
    cost_money = true,
    give_currency = true,
    cost_currency = true,
}

local setup
local M = {}

local function show(value)
    if type(value) == "string" then
        return string.format("「%s」", value)
    end
    return tostring(value)
end

local function is_finite_int(v)
    return type(v) == "number" and v == v
        and v ~= math.huge and v ~= -math.huge
        and math.floor(v) == v
end

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "story_rpg_commands 桥尚未绑定会话：%s 被调时 kit 未传入 story_rpg_commands.def。", what))
    end
    return impl
end

local function parse_positive_count(value, what, default_one)
    if value == nil and default_one then
        return 1
    end
    if not is_finite_int(value) or value < 1 or value > MAX_SAFE_INT then
        util.fail("invalid_argument", string.format(
            "%s 数量必须是 [1, 2^53-1] 整数，实际 %s。", what, show(value)))
    end
    return value
end

local function expect_nonempty_id(value, label, what)
    if not util.is_nonempty_string(value) then
        util.fail("invalid_argument", string.format(
            "%s 的 %s 必须是非空字符串，实际 %s。", what, label, show(value)))
    end
    return value
end

local function resolve_currency(args_cur, default_currency, what)
    local cur = args_cur ~= nil and args_cur or default_currency
    if not util.is_nonempty_string(cur) then
        util.fail("invalid_argument", string.format(
            "%s 未指定币种且未配置 wire options.default_currency（请传 2 参或显式配置默认币种）。",
            what))
    end
    return cur
end

local function exec_rules_plan(kit, cmd_name, effects)
    local impl = impl_of(kit, "命令 " .. cmd_name)
    txn_gate.clear_receipt(impl.session)
    local res = impl.rules:apply({ effects = effects })
    if type(res) ~= "table" or res.success ~= true then
        local detail = type(res) == "table" and tostring(res.message) or tostring(res)
        local code = type(res) == "table" and tostring(res.code) or "blocked"
        error({
            code = "story_command_blocked",
            message = string.format(
                "剧情 RPG 命令 %s 未执行（业务失败 %s，零状态变更，游标停留于命令步）：%s",
                cmd_name, code, detail),
            result = res,
        }, 0)
    end
end

local function make_command(kit, arity, executor)
    return {
        arity = arity,
        fn = executor,
        receipt = function()
            local impl = impl_of(kit, "命令回执")
            return txn_gate.receipt(impl.session)
        end,
    }
end

function M.wire(opts)
    local default_currency = nil
    local enabled = util.deepcopy(ALL_COMMAND_NAMES)
    if opts ~= nil then
        if type(opts) ~= "table" then
            util.fail("invalid_argument",
                "story_rpg_commands.wire 需要 opts 表或 nil，实际 " .. type(opts) .. "。")
        end
        for key in pairs(opts) do
            if not WIRE_OPT_KEYS[key] then
                util.fail("invalid_argument",
                    "story_rpg_commands.wire opts 含未知键：" .. show(key))
            end
        end
        if opts.default_currency ~= nil then
            if not util.is_nonempty_string(opts.default_currency) then
                util.fail("invalid_argument",
                    "story_rpg_commands.wire opts.default_currency 必须是非空字符串，实际 "
                        .. show(opts.default_currency))
            end
            default_currency = opts.default_currency
        end
        if opts.commands ~= nil then
            if type(opts.commands) ~= "table" then
                util.fail("invalid_argument",
                    "story_rpg_commands.wire opts.commands 必须是 {[name]=boolean} 表。")
            end
            for k, v in pairs(opts.commands) do
                if not ALL_COMMAND_NAMES[k] or type(v) ~= "boolean" then
                    util.fail("invalid_argument", string.format(
                        "story_rpg_commands.wire opts.commands[%s] 非法（支持键：%s，值为 boolean）。",
                        show(k), "item/cost_item/get_money/cost_money/give_currency/cost_currency"))
                end
                enabled[k] = v
            end
        end
    end

    local kit = {
        __wire = true,
        __kind = CAP_NAME,
        __session = nil,
        __impl = nil,
        commands = {},
    }

    if enabled.item then
        kit.commands.item = make_command(kit, { 1, 2 }, function(args)
            local item_id = expect_nonempty_id(args[1], "item_id", "命令 item")
            local count = parse_positive_count(args[2], "命令 item", true)
            exec_rules_plan(kit, "item", { grant_items = { [item_id] = count } })
        end)
    end
    if enabled.cost_item then
        kit.commands.cost_item = make_command(kit, { 1, 2 }, function(args)
            local item_id = expect_nonempty_id(args[1], "item_id", "命令 cost_item")
            local count = parse_positive_count(args[2], "命令 cost_item", true)
            exec_rules_plan(kit, "cost_item", { remove_items = { [item_id] = count } })
        end)
    end
    if enabled.get_money then
        kit.commands.get_money = make_command(kit, { 1, 2 }, function(args)
            local amount = parse_positive_count(args[1], "命令 get_money", false)
            local cur = resolve_currency(args[2], default_currency, "命令 get_money")
            exec_rules_plan(kit, "get_money", { grant_currencies = { [cur] = amount } })
        end)
    end
    if enabled.cost_money then
        kit.commands.cost_money = make_command(kit, { 1, 2 }, function(args)
            local amount = parse_positive_count(args[1], "命令 cost_money", false)
            local cur = resolve_currency(args[2], default_currency, "命令 cost_money")
            exec_rules_plan(kit, "cost_money", { charge = { [cur] = amount } })
        end)
    end
    if enabled.give_currency then
        kit.commands.give_currency = make_command(kit, { 2, 2 }, function(args)
            local cur = expect_nonempty_id(args[1], "currency", "命令 give_currency")
            local amount = parse_positive_count(args[2], "命令 give_currency", false)
            exec_rules_plan(kit, "give_currency", { grant_currencies = { [cur] = amount } })
        end)
    end
    if enabled.cost_currency then
        kit.commands.cost_currency = make_command(kit, { 2, 2 }, function(args)
            local cur = expect_nonempty_id(args[1], "currency", "命令 cost_currency")
            local amount = parse_positive_count(args[2], "命令 cost_currency", false)
            exec_rules_plan(kit, "cost_currency", { charge = { [cur] = amount } })
        end)
    end

    return kit
end

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__kind ~= CAP_NAME
        or not util.is_table(kit.commands) then
        util.fail("invalid_argument",
            "story_rpg_commands.def options.kit 必须是 story_rpg_commands.wire 的产物表。")
    end
end

function M.def(opts)
    if type(opts) ~= "table" then
        util.fail("invalid_argument",
            "story_rpg_commands.def 需要包含 kit 的 options 表，实际 " .. type(opts) .. "。")
    end
    for key in pairs(opts) do
        if not DEF_OPT_KEYS[key] then
            util.fail("invalid_argument",
                "story_rpg_commands.def options 含未知键：" .. show(key))
        end
    end
    check_kit(opts.kit)
    local kit = opts.kit
    return {
        name = CAP_NAME,
        version = 1,
        requires = { "story", "wallet", "inventory", "rules" },
        setup = function(ctx)
            return setup(ctx, kit)
        end,
    }
end

setup = function(ctx, kit)
    util.expect(util.is_table(ctx), "story_rpg_commands setup 需要 ctx 表。")
    util.expect(util.is_table(ctx.state), "story_rpg_commands setup：ctx.state 应为会话状态表。")
    util.expect(type(ctx.capability) == "function",
        "story_rpg_commands setup 需要 ctx.capability 门面。")
    local session = ctx.state
    if kit.__session ~= nil then
        util.fail("invalid_argument",
            "story_rpg_commands kit 已绑定会话，不可跨会话复用（restore 请重新 wire）。")
    end
    kit.__session = session
    kit.__impl = {
        story = ctx.capability("story"),
        wallet = ctx.capability("wallet"),
        inventory = ctx.capability("inventory"),
        rules = ctx.capability("rules"),
        session = session,
    }

    local section = session_state.section_data(session, CAP_NAME)
    for k in pairs(section) do
        section[k] = nil
    end

    local handle = {}

    function handle.save_data()
        if txn_gate.active(session) then
            util.fail("save_in_transaction",
                "story_rpg_commands 存档导出拒绝：本会话事务窗口在途。")
        end
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return string.format("story_rpg_commands 存档 data 必须是表，实际 %s。", show(data))
        end
        local count = 0
        for _ in pairs(data) do
            count = count + 1
        end
        if count > 0 then
            return string.format(
                "story_rpg_commands 存档 data 必须为空表，实际 data 含 %d 个键。", count)
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data
        if first == handle then
            st, data = second, third
        else
            st, data = first, second
        end
        util.expect(util.is_table(st), "story_rpg_commands load_data 需要 state 表。")
        util.expect(util.is_table(data), "story_rpg_commands load_data 需要 data 表。")
        local current = session_state.section_data(st, CAP_NAME)
        for k in pairs(current) do
            current[k] = nil
        end
        for k, v in pairs(data) do
            current[k] = util.deepcopy(v)
        end
    end

    return handle
end

return M
