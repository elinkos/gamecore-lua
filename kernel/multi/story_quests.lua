-- kernel/multi/story_quests.lua -- 可选 story ↔ quests 联动桥。
-- 把 quests 能力注入 story.def options.predicates/commands，提供：
--   谓词：in_quest(quest_id), quest_completed(quest_id), quest_ready(quest_id)
--   命令：quest_accept(quest_id), quest_advance(quest_id, obj_id[, delta]), quest_complete(quest_id)
-- 若 quest_complete 触发奖励事务，使用 txn_gate 提交回执防重放。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "story_quests"
local DEF_OPT_KEYS = { kit = true }

local setup
local M = {}

local function impl_of(kit, what)
    local impl = kit.__impl
    if impl == nil then
        util.fail("invalid_argument", string.format(
            "story_quests 桥尚未绑定会话：%s 被调时 kit 未传入 story_quests.def。", what))
    end
    return impl
end

local function expect_id(v, label, what)
    if not util.is_nonempty_string(v) then
        util.fail("invalid_argument", string.format("%s 的 %s 必须是非空字符串。", what, label))
    end
    return v
end

local function check_kit(kit)
    if not util.is_table(kit) or kit.__wire ~= true or kit.__kind ~= CAP_NAME
        or not util.is_table(kit.predicates) or not util.is_table(kit.commands) then
        util.fail("invalid_argument", "story_quests.def options.kit 必须是 story_quests.wire 产物。")
    end
end

function M.wire(opts)
    if opts ~= nil then
        util.fail("invalid_argument", "story_quests.wire 不接受参数。")
    end
    local kit = { __wire = true, __kind = CAP_NAME, __session = nil, __impl = nil }

    kit.predicates = {
        in_quest = {
            arity = 1,
            fn = function(args)
                local impl = impl_of(kit, "谓词 in_quest")
                return impl.quests:is_active(expect_id(args[1], "quest_id", "in_quest"))
            end,
        },
        quest_completed = {
            arity = 1,
            fn = function(args)
                local impl = impl_of(kit, "谓词 quest_completed")
                return impl.quests:is_completed(expect_id(args[1], "quest_id", "quest_completed"))
            end,
        },
        quest_ready = {
            arity = 1,
            fn = function(args)
                local impl = impl_of(kit, "谓词 quest_ready")
                local qid = expect_id(args[1], "quest_id", "quest_ready")
                if not impl.quests:is_active(qid) then
                    return false
                end
                local view = impl.quests:quest_view(qid)
                for _, o in ipairs(view.objectives) do
                    if o.current < o.target_count then
                        return false
                    end
                end
                return true
            end,
        },
    }

    kit.commands = {
        quest_accept = {
            arity = { 1, 1 },
            fn = function(args)
                local impl = impl_of(kit, "命令 quest_accept")
                local qid = expect_id(args[1], "quest_id", "quest_accept")
                local res = impl.quests:accept(qid)
                if type(res) ~= "table" or res.success ~= true then
                    error({
                        code = "story_command_blocked",
                        message = tostring(res and res.message or "quest_accept 被拒绝"),
                        result = res,
                    }, 0)
                end
            end,
        },
        quest_advance = {
            arity = { 2, 3 },
            fn = function(args)
                local impl = impl_of(kit, "命令 quest_advance")
                local qid = expect_id(args[1], "quest_id", "quest_advance")
                local oid = expect_id(args[2], "objective_id", "quest_advance")
                local res = impl.quests:advance(qid, oid, args[3])
                if type(res) ~= "table" or res.success ~= true then
                    error({
                        code = "story_command_blocked",
                        message = tostring(res and res.message or "quest_advance 被拒绝"),
                        result = res,
                    }, 0)
                end
            end,
        },
        quest_complete = {
            arity = { 1, 1 },
            fn = function(args)
                local impl = impl_of(kit, "命令 quest_complete")
                local qid = expect_id(args[1], "quest_id", "quest_complete")
                txn_gate.clear_receipt(impl.session)
                local res = impl.quests:complete(qid)
                if type(res) ~= "table" or res.success ~= true then
                    error({
                        code = "story_command_blocked",
                        message = tostring(res and res.message or "quest_complete 被拒绝"),
                        result = res,
                    }, 0)
                end
            end,
            receipt = function()
                local impl = impl_of(kit, "命令 quest_complete 回执")
                return txn_gate.receipt(impl.session)
            end,
        },
    }

    return kit
end

function M.def(opts)
    if type(opts) ~= "table" then
        util.fail("invalid_argument", "story_quests.def 需要包含 kit 的 options 表。")
    end
    for k in pairs(opts) do
        if not DEF_OPT_KEYS[k] then
            util.fail("invalid_argument", "story_quests.def 含未知键：" .. tostring(k))
        end
    end
    check_kit(opts.kit)
    local kit = opts.kit
    return {
        name = CAP_NAME,
        version = 1,
        requires = { "story", "quests" },
        setup = function(ctx)
            return setup(ctx, kit)
        end,
    }
end

setup = function(ctx, kit)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "story_quests setup 需要 ctx.state。")
    local session = ctx.state
    if kit.__session ~= nil then
        util.fail("invalid_argument", "story_quests kit 不可跨会话复用。")
    end
    kit.__session = session
    kit.__impl = {
        story = ctx.capability("story"),
        quests = ctx.capability("quests"),
        session = session,
    }

    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end

    local handle = {}
    function handle.save_data()
        if txn_gate.active(session) then
            util.fail("save_in_transaction", "story_quests 事务窗口在途禁止保存。")
        end
        return {}
    end
    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) or next(data) ~= nil then
            return "story_quests 存档 data 必须为空表。"
        end
        return nil
    end
    function handle.load_data(first, second, third)
        local st, data = first, second
        if first == handle then st, data = second, third end
        util.expect(util.is_table(st) and util.is_table(data), "story_quests load_data 需要表。")
        local s = session_state.section_data(st, CAP_NAME)
        for k in pairs(s) do s[k] = nil end
    end
    return handle
end

return M
