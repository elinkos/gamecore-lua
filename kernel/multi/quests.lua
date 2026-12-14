-- kernel/multi/quests.lua -- 跨引擎通用任务/目标状态机能力（支持前置条件、多目标计数与原子奖励发奖）。
-- require 白名单：{ kernel.util, kernel.multi.session_state, kernel.multi.resources.txn_gate }。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")
local txn_gate = require("kernel.multi.resources.txn_gate")

local CAP_NAME = "quests"
local MAX_SAFE_INT = 9007199254740991
local DEF_OPT_KEYS = { allow_rewards = true }
local QUEST_DEF_KEYS = { title = true, prerequisites = true, objectives = true, rewards = true }
local OBJ_DEF_KEYS = { id = true, target_count = true, description = true }
local QUEST_STATUSES = { active = true, completed = true, failed = true }

local setup
local M = {}

local function is_finite_int(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge and math.floor(n) == n
end

local function blocked(code, message, extra)
    local out = { success = false, outcome = "blocked", code = code, message = message }
    if type(extra) == "table" then
        for k, v in pairs(extra) do out[k] = v end
    end
    return out
end

local function load_catalog(raw, allow_rewards)
    if raw == nil then
        return {}
    end
    if not util.is_table(raw) then
        util.fail("content_invalid", "content.quests 必须是 {[quest_id]=def} 表。")
    end
    local catalog = {}
    for qid, qdef in pairs(raw) do
        if not util.is_nonempty_string(qid) or not util.is_table(qdef) then
            util.fail("content_invalid", "quests 条目必须是 non-empty id -> 表。")
        end
        for k in pairs(qdef) do
            if not QUEST_DEF_KEYS[k] then
                util.fail("content_invalid", string.format("quests[%s] 含未知键：%s。", qid, tostring(k)))
            end
        end
        local prereqs = {}
        if qdef.prerequisites ~= nil then
            if not util.is_array(qdef.prerequisites) then
                util.fail("content_invalid", string.format("quests[%s].prerequisites 必须是数组。", qid))
            end
            for i, p in ipairs(qdef.prerequisites) do
                if not util.is_nonempty_string(p) then
                    util.fail("content_invalid", string.format("quests[%s].prerequisites[%d] 必须是非空字符串。", qid, i))
                end
                prereqs[i] = p
            end
        end
        local objectives = {}
        local obj_by_id = {}
        if qdef.objectives ~= nil then
            if not util.is_array(qdef.objectives) then
                util.fail("content_invalid", string.format("quests[%s].objectives 必须是数组。", qid))
            end
            for i, o in ipairs(qdef.objectives) do
                if not util.is_table(o) or not util.is_nonempty_string(o.id) then
                    util.fail("content_invalid", string.format("quests[%s].objectives[%d] 需要非空 id。", qid, i))
                end
                for ok in pairs(o) do
                    if not OBJ_DEF_KEYS[ok] then
                        util.fail("content_invalid", string.format("quests[%s].objectives[%d] 含未知键：%s。", qid, i, tostring(ok)))
                    end
                end
                if obj_by_id[o.id] then
                    util.fail("content_invalid", string.format("quests[%s].objectives 重复 id：%s。", qid, o.id))
                end
                local target = o.target_count == nil and 1 or o.target_count
                if not is_finite_int(target) or target < 1 or target > MAX_SAFE_INT then
                    util.fail("content_invalid", string.format("quests[%s].objectives[%s].target_count 非法。", qid, o.id))
                end
                local entry = {
                    id = o.id,
                    target_count = target,
                    description = type(o.description) == "string" and o.description or o.id,
                }
                objectives[#objectives + 1] = entry
                obj_by_id[o.id] = entry
            end
        end
        local rewards = nil
        if qdef.rewards ~= nil then
            if not util.is_table(qdef.rewards) then
                util.fail("content_invalid", string.format("quests[%s].rewards 必须是表。", qid))
            end
            for rk in pairs(qdef.rewards) do
                if rk ~= "transact" then
                    util.fail("content_invalid", string.format("quests[%s].rewards 含未知键：%s。", qid, tostring(rk)))
                end
            end
            if qdef.rewards.transact ~= nil then
                if not allow_rewards then
                    util.fail("content_invalid",
                        string.format("quests[%s] 声明了 rewards.transact，需组合 rules 并传 quests.def{allow_rewards=true}。", qid))
                end
                if not util.is_table(qdef.rewards.transact) then
                    util.fail("content_invalid", string.format("quests[%s].rewards.transact 必须是规则表。", qid))
                end
                rewards = { transact = util.deepcopy(qdef.rewards.transact) }
            end
        end
        catalog[qid] = {
            id = qid,
            title = type(qdef.title) == "string" and qdef.title or qid,
            prerequisites = prereqs,
            objectives = objectives,
            obj_by_id = obj_by_id,
            rewards = rewards,
        }
    end
    for qid, qdef in pairs(catalog) do
        for _, p in ipairs(qdef.prerequisites) do
            if not catalog[p] then
                util.fail("content_invalid", string.format("quests[%s] 引用了未知前置任务：%s。", qid, p))
            end
        end
    end
    return catalog
end

function M.def(options)
    local allow_rewards = false
    if options ~= nil then
        if type(options) ~= "table" then
            util.fail("invalid_argument", "quests.def 需要 options 表或 nil。")
        end
        for k in pairs(options) do
            if not DEF_OPT_KEYS[k] then
                util.fail("invalid_argument", "quests.def 含未知键：" .. tostring(k))
            end
        end
        if options.allow_rewards ~= nil then
            util.expect(type(options.allow_rewards) == "boolean", "quests options.allow_rewards 必须是 boolean。")
            allow_rewards = options.allow_rewards
        end
    end
    return {
        name = CAP_NAME,
        version = 1,
        requires = allow_rewards and { "rules" } or {},
        setup = function(ctx)
            return setup(ctx, allow_rewards)
        end,
    }
end

setup = function(ctx, allow_rewards)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "quests setup 需要 ctx.state。")
    local session = ctx.state
    local rules = allow_rewards and ctx.capability("rules") or nil
    local catalog = load_catalog(ctx.content and ctx.content.quests or nil, allow_rewards)

    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end
    sec.entries = {}

    local function data_tbl(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    local function expect_known_quest(quest_id)
        if not util.is_nonempty_string(quest_id) then
            util.fail("invalid_argument", "quests 参数 quest_id 必须是非空字符串。")
        end
        local def = catalog[quest_id]
        if not def then
            util.fail("unknown_quest", "未知任务：" .. quest_id)
        end
        return def
    end

    local function clone_objectives(qdef)
        local out = {}
        for _, o in ipairs(qdef.objectives) do
            out[o.id] = 0
        end
        return out
    end

    local handle = {}
    local function arg1(a, b) if a == handle then return b end return a end
    local function arg2(a, b, c) if a == handle then return b, c end return a, b end
    local function arg3(a, b, c, d) if a == handle then return b, c, d end return a, b, c end

    function handle.accept(first, second)
        local quest_id = arg1(first, second)
        local qdef = expect_known_quest(quest_id)
        local entries = data_tbl().entries
        local cur = entries[quest_id]
        if cur then
            return blocked("quest_already_" .. cur.status, "任务状态已为 " .. cur.status .. "：" .. quest_id)
        end
        for _, prereq in ipairs(qdef.prerequisites) do
            local pe = entries[prereq]
            if not pe or pe.status ~= "completed" then
                return blocked("prerequisite_not_met",
                    string.format("任务 %s 需先完成前置任务 %s。", quest_id, prereq))
            end
        end
        entries[quest_id] = {
            status = "active",
            objectives = clone_objectives(qdef),
            rewards_applied = false,
        }
        session_state.publish(session, "quest_accepted", { quest_id = quest_id })
        return { success = true, outcome = "accepted", quest_id = quest_id }
    end

    local function update_objective(quest_id, obj_id, new_val, is_delta)
        local qdef = expect_known_quest(quest_id)
        if not util.is_nonempty_string(obj_id) then
            util.fail("invalid_argument", "objective_id 必须是非空字符串。")
        end
        local odef = qdef.obj_by_id[obj_id]
        if not odef then
            util.fail("unknown_objective", string.format("任务 %s 不存在目标 %s。", quest_id, obj_id))
        end
        if not is_finite_int(new_val) or (is_delta and new_val < 1) or (not is_delta and new_val < 0) then
            util.fail("invalid_argument", "目标计数参数非法。")
        end
        local entries = data_tbl().entries
        local entry = entries[quest_id]
        if not entry or entry.status ~= "active" then
            return blocked("quest_not_active", "任务未处于激活状态：" .. quest_id)
        end
        local cur = entry.objectives[obj_id] or 0
        local target = is_delta and math.min(odef.target_count, cur + new_val)
            or math.min(odef.target_count, new_val)
        entry.objectives[obj_id] = target
        session_state.publish(session, "quest_objective_updated", {
            quest_id = quest_id,
            objective_id = obj_id,
            current = target,
            target = odef.target_count,
        })
        return {
            success = true,
            outcome = "updated",
            quest_id = quest_id,
            objective_id = obj_id,
            current = target,
            target = odef.target_count,
        }
    end

    function handle.advance(first, second, third, fourth)
        local qid, oid, delta = arg3(first, second, third, fourth)
        return update_objective(qid, oid, delta == nil and 1 or delta, true)
    end

    function handle.set_objective(first, second, third, fourth)
        local qid, oid, val = arg3(first, second, third, fourth)
        return update_objective(qid, oid, val, false)
    end

    function handle.complete(first, second)
        local quest_id = arg1(first, second)
        local qdef = expect_known_quest(quest_id)
        local entries = data_tbl().entries
        local entry = entries[quest_id]
        if not entry or entry.status ~= "active" then
            return blocked("quest_not_active", "任务未处于激活状态：" .. quest_id)
        end
        for _, o in ipairs(qdef.objectives) do
            if (entry.objectives[o.id] or 0) < o.target_count then
                return blocked("objectives_incomplete",
                    string.format("任务 %s 目标 %s 尚未完成。", quest_id, o.id))
            end
        end
        if qdef.rewards and qdef.rewards.transact and not entry.rewards_applied then
            txn_gate.clear_receipt(session)
            local ok, res = pcall(rules.apply, rules, util.deepcopy(qdef.rewards.transact))
            if not ok then
                local receipt = txn_gate.receipt(session)
                if type(receipt) == "table" and receipt.committed == true then
                    entry.rewards_applied = true
                    entry.status = "completed"
                end
                error(res, 0)
            end
            if type(res) ~= "table" or res.success ~= true then
                local code = type(res) == "table" and res.code or "rewards_blocked"
                local msg = type(res) == "table" and res.message or "任务奖励发放被拒绝。"
                return blocked(code, msg, { rules = res })
            end
            entry.rewards_applied = true
        end
        entry.status = "completed"
        session_state.publish(session, "quest_completed", { quest_id = quest_id })
        return { success = true, outcome = "completed", quest_id = quest_id }
    end

    function handle.fail(first, second)
        local quest_id = arg1(first, second)
        expect_known_quest(quest_id)
        local entries = data_tbl().entries
        local entry = entries[quest_id]
        if not entry or entry.status ~= "active" then
            return blocked("quest_not_active", "任务未处于激活状态：" .. quest_id)
        end
        entry.status = "failed"
        session_state.publish(session, "quest_failed", { quest_id = quest_id })
        return { success = true, outcome = "failed", quest_id = quest_id }
    end

    function handle.status(first, second)
        local quest_id = arg1(first, second)
        expect_known_quest(quest_id)
        local entry = data_tbl().entries[quest_id]
        return entry and entry.status or "not_started"
    end

    function handle.is_active(first, second)
        return handle.status(first, second) == "active"
    end

    function handle.is_completed(first, second)
        return handle.status(first, second) == "completed"
    end

    function handle.quest_view(first, second)
        local quest_id = arg1(first, second)
        local qdef = expect_known_quest(quest_id)
        local entry = data_tbl().entries[quest_id]
        local objs = {}
        for _, o in ipairs(qdef.objectives) do
            objs[#objs + 1] = {
                id = o.id,
                description = o.description,
                current = entry and (entry.objectives[o.id] or 0) or 0,
                target_count = o.target_count,
            }
        end
        return {
            id = qdef.id,
            title = qdef.title,
            status = entry and entry.status or "not_started",
            objectives = objs,
        }
    end

    local function list_by_status(status)
        local out = {}
        for qid, entry in pairs(data_tbl().entries) do
            if entry.status == status then
                out[#out + 1] = qid
            end
        end
        table.sort(out)
        return out
    end

    function handle.active_quests() return list_by_status("active") end
    function handle.completed_quests() return list_by_status("completed") end

    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local entries = data_tbl(st).entries
        local out = {}
        local keys = {}
        for qid in pairs(entries) do keys[#keys + 1] = qid end
        table.sort(keys)
        for _, qid in ipairs(keys) do
            local e = entries[qid]
            out[qid] = {
                status = e.status,
                objectives = util.deepcopy(e.objectives),
                rewards_applied = e.rewards_applied == true,
            }
        end
        return { entries = out }
    end

    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return "quests 存档 data 必须是表。"
        end
        for k in pairs(data) do
            if k ~= "entries" then return "quests 存档含未知键：" .. tostring(k) end
        end
        if not util.is_table(data.entries) then
            return "quests.entries 必须是映射表。"
        end
        for qid, entry in pairs(data.entries) do
            local qdef = catalog[qid]
            if not qdef then return "quests.entries 引用未知任务：" .. tostring(qid) end
            if not util.is_table(entry) or not QUEST_STATUSES[entry.status] then
                return "quests.entries[" .. qid .. "].status 非法。"
            end
            if type(entry.rewards_applied) ~= "boolean" then
                return "quests.entries[" .. qid .. "].rewards_applied 必须是 boolean。"
            end
            if not util.is_table(entry.objectives) then
                return "quests.entries[" .. qid .. "].objectives 必须是表。"
            end
            for oid, cnt in pairs(entry.objectives) do
                local odef = qdef.obj_by_id[oid]
                if not odef or not is_finite_int(cnt) or cnt < 0 or cnt > odef.target_count then
                    return string.format("quests.entries[%s].objectives[%s] 越界或未知。", qid, tostring(oid))
                end
            end
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        st = st or session
        local err = handle.validate(data)
        if err ~= nil then
            util.fail("save_invalid", err)
        end
        local s = data_tbl(st)
        for k in pairs(s) do s[k] = nil end
        s.entries = {}
        for qid, entry in pairs(data.entries) do
            local objs = clone_objectives(catalog[qid])
            for oid, cnt in pairs(entry.objectives) do
                objs[oid] = cnt
            end
            s.entries[qid] = {
                status = entry.status,
                objectives = objs,
                rewards_applied = entry.rewards_applied == true,
            }
        end
    end

    return handle
end

return M
