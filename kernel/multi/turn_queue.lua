-- kernel/multi/turn_queue.lua -- 跨品类通用回合队列、行动点与阶段状态机（覆盖回合制 RPG、棋牌、DBG、战棋）。
-- require 白名单：{ kernel.util, kernel.multi.session_state }。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "turn_queue"
local MAX_SAFE_INT = 9007199254740991
local DEF_OPT_KEYS = { phases = true, default_max_ap = true }

local M = {}

local function is_finite_int(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
        and math.floor(n) == n and math.abs(n) <= MAX_SAFE_INT
end

local function normalize_opts(options)
    if options ~= nil and type(options) ~= "table" then
        util.fail("invalid_argument", "turn_queue.def 需要 options 表或 nil。")
    end
    local opts = options or {}
    for k in pairs(opts) do
        if not DEF_OPT_KEYS[k] then
            util.fail("invalid_argument", "turn_queue.def 含未知键：" .. tostring(k))
        end
    end
    local phases = { "main" }
    if opts.phases ~= nil then
        if not util.is_array(opts.phases) or #opts.phases == 0 then
            util.fail("invalid_argument", "turn_queue.def phases 必须是非空数组。")
        end
        phases = {}
        local seen = {}
        for i, p in ipairs(opts.phases) do
            if not util.is_nonempty_string(p) or seen[p] then
                util.fail("invalid_argument", string.format("turn_queue.def phases[%d] 非法或重复。", i))
            end
            seen[p] = true
            phases[i] = p
        end
    end
    local default_max_ap = opts.default_max_ap == nil and 3 or opts.default_max_ap
    if not is_finite_int(default_max_ap) or default_max_ap < 0 then
        util.fail("invalid_argument", "turn_queue.def default_max_ap 必须是非负整数。")
    end
    return { phases = phases, default_max_ap = default_max_ap }
end

local function clone_actor(a)
    return {
        id = a.id,
        initiative = a.initiative,
        ap = a.ap,
        max_ap = a.max_ap,
        alive = a.alive,
    }
end

local function sort_order(s)
    local ids = {}
    for id, a in pairs(s.actors) do
        if a.alive then
            ids[#ids + 1] = id
        end
    end
    table.sort(ids, function(x, y)
        local ax, ay = s.actors[x], s.actors[y]
        if ax.initiative ~= ay.initiative then
            return ax.initiative > ay.initiative
        end
        return x < y
    end)
    s.order = ids
end

local function setup(ctx, opts)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "turn_queue setup 需要 ctx.state。")
    local session = ctx.state
    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end
    sec.actors = {}
    sec.order = {}
    sec.active = false
    sec.round = 0
    sec.cursor = 0
    sec.phase_index = 1

    local function data_tbl(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    local function emit_turn_start(s)
        local aid = s.order[s.cursor]
        local actor = s.actors[aid]
        actor.ap = actor.max_ap
        session_state.publish(session, "turn_started", {
            round = s.round,
            actor_id = aid,
            ap = actor.ap,
            phase = opts.phases[s.phase_index],
        })
        session_state.publish(session, "phase_changed", {
            round = s.round,
            actor_id = aid,
            phase = opts.phases[s.phase_index],
        })
    end

    local handle = {}
    local function arg1(a, b) if a == handle then return b end return a end
    local function arg2(a, b, c) if a == handle then return b, c end return a, b end

    function handle.add_actor(first, second, third)
        local id, aopts = arg2(first, second, third)
        if not util.is_nonempty_string(id) then
            util.fail("invalid_argument", "turn_queue:add_actor 需要非空字符串 id。")
        end
        local s = data_tbl()
        if s.actors[id] ~= nil then
            util.fail("invalid_argument", "turn_queue 角色已存在：" .. id)
        end
        local ao = type(aopts) == "table" and aopts or {}
        local init_val = ao.initiative == nil and 0 or ao.initiative
        if type(init_val) ~= "number" or init_val ~= init_val or init_val == math.huge or init_val == -math.huge then
            util.fail("invalid_argument", "turn_queue initiative 必须是有限数。")
        end
        local max_ap = ao.max_ap == nil and opts.default_max_ap or ao.max_ap
        if not is_finite_int(max_ap) or max_ap < 0 then
            util.fail("invalid_argument", "turn_queue max_ap 必须是非负整数。")
        end
        local ap = ao.ap == nil and max_ap or ao.ap
        if not is_finite_int(ap) or ap < 0 then
            util.fail("invalid_argument", "turn_queue ap 必须是非负整数。")
        end
        s.actors[id] = {
            id = id,
            initiative = init_val,
            ap = ap,
            max_ap = max_ap,
            alive = ao.alive ~= false,
        }
        if not s.active and s.actors[id].alive then
            sort_order(s)
        elseif s.active and s.actors[id].alive then
            s.order[#s.order + 1] = id
        end
    end

    function handle.remove_actor(first, second)
        local id = arg1(first, second)
        local s = data_tbl()
        if s.actors[id] == nil then
            return false
        end
        s.actors[id] = nil
        for i = #s.order, 1, -1 do
            if s.order[i] == id then
                table.remove(s.order, i)
                if s.active and i < s.cursor then
                    s.cursor = s.cursor - 1
                elseif s.active and i == s.cursor then
                    s.cursor = s.cursor - 1
                end
            end
        end
        if #s.order == 0 then
            s.active = false
            s.cursor = 0
        end
        return true
    end

    function handle.start()
        local s = data_tbl()
        sort_order(s)
        if #s.order == 0 then
            util.fail("invalid_argument", "turn_queue:start 至少需要一名存活角色。")
        end
        s.active = true
        s.round = 1
        s.cursor = 1
        s.phase_index = 1
        session_state.publish(session, "round_started", { round = 1, order = util.deepcopy(s.order) })
        emit_turn_start(s)
        return { round = s.round, actor_id = s.order[s.cursor], phase = opts.phases[s.phase_index] }
    end

    function handle.is_active()
        return data_tbl().active == true
    end

    function handle.round()
        return data_tbl().round
    end

    function handle.current_actor()
        local s = data_tbl()
        if not s.active or s.cursor < 1 or s.cursor > #s.order then
            return nil
        end
        return s.order[s.cursor]
    end

    function handle.current_phase()
        local s = data_tbl()
        if not s.active then
            return nil
        end
        return opts.phases[s.phase_index]
    end

    function handle.ap(first, second)
        local id = arg1(first, second) or handle.current_actor()
        local actor = id and data_tbl().actors[id] or nil
        return actor and actor.ap or 0
    end

    function handle.max_ap(first, second)
        local id = arg1(first, second) or handle.current_actor()
        local actor = id and data_tbl().actors[id] or nil
        return actor and actor.max_ap or 0
    end

    function handle.spend_ap(first, second, third)
        local amount, id = arg2(first, second, third)
        if not is_finite_int(amount) or amount < 0 then
            util.fail("invalid_argument", "turn_queue:spend_ap amount 必须是非负整数。")
        end
        local aid = id or handle.current_actor()
        local actor = aid and data_tbl().actors[aid] or nil
        if actor == nil then
            return { ok = false, reason = "unknown_actor" }
        end
        if actor.ap < amount then
            return { ok = false, reason = "insufficient_ap", remaining = actor.ap }
        end
        actor.ap = actor.ap - amount
        session_state.publish(session, "ap_changed", { actor_id = aid, ap = actor.ap, delta = -amount })
        return { ok = true, remaining = actor.ap }
    end

    function handle.grant_ap(first, second, third)
        local amount, id = arg2(first, second, third)
        if not is_finite_int(amount) or amount < 0 then
            util.fail("invalid_argument", "turn_queue:grant_ap amount 必须是非负整数。")
        end
        local aid = id or handle.current_actor()
        local actor = aid and data_tbl().actors[aid] or nil
        if actor == nil then
            util.fail("invalid_argument", "turn_queue 未知角色：" .. tostring(aid))
        end
        if actor.ap > MAX_SAFE_INT - amount then
            util.fail("invalid_argument", "turn_queue AP 溢出。")
        end
        actor.ap = actor.ap + amount
        session_state.publish(session, "ap_changed", { actor_id = aid, ap = actor.ap, delta = amount })
        return actor.ap
    end

    function handle.end_turn()
        local s = data_tbl()
        if not s.active then
            util.fail("invalid_argument", "turn_queue 尚未 start()。")
        end
        local prev_actor = s.order[s.cursor]
        if prev_actor ~= nil then
            session_state.publish(session, "turn_ended", { round = s.round, actor_id = prev_actor })
        end
        s.phase_index = 1
        s.cursor = s.cursor + 1
        while s.cursor <= #s.order do
            local aid = s.order[s.cursor]
            if s.actors[aid] ~= nil and s.actors[aid].alive then
                emit_turn_start(s)
                return { round = s.round, actor_id = aid, phase = opts.phases[s.phase_index] }
            end
            s.cursor = s.cursor + 1
        end
        -- 进入新一轮
        sort_order(s)
        if #s.order == 0 then
            s.active = false
            s.cursor = 0
            return nil
        end
        s.round = s.round + 1
        s.cursor = 1
        session_state.publish(session, "round_started", { round = s.round, order = util.deepcopy(s.order) })
        emit_turn_start(s)
        return { round = s.round, actor_id = s.order[s.cursor], phase = opts.phases[s.phase_index] }
    end

    function handle.advance_phase()
        local s = data_tbl()
        if not s.active then
            util.fail("invalid_argument", "turn_queue 尚未 start()。")
        end
        if s.phase_index < #opts.phases then
            s.phase_index = s.phase_index + 1
            local aid = s.order[s.cursor]
            local phase = opts.phases[s.phase_index]
            session_state.publish(session, "phase_changed", { round = s.round, actor_id = aid, phase = phase })
            return { round = s.round, actor_id = aid, phase = phase, ended_turn = false }
        end
        local next_info = handle.end_turn()
        if next_info == nil then
            return nil
        end
        return { round = next_info.round, actor_id = next_info.actor_id, phase = next_info.phase, ended_turn = true }
    end

    function handle.actors()
        local s = data_tbl()
        local out = {}
        for i = 1, #s.order do
            local a = s.actors[s.order[i]]
            if a then
                out[#out + 1] = clone_actor(a)
            end
        end
        return out
    end

    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local s = data_tbl(st)
        return {
            active = s.active,
            round = s.round,
            cursor = s.cursor,
            phase_index = s.phase_index,
            order = util.deepcopy(s.order),
            actors = util.deepcopy(s.actors),
        }
    end

    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return "turn_queue 存档 data 必须是表。"
        end
        for k in pairs(data) do
            if k ~= "active" and k ~= "round" and k ~= "cursor" and k ~= "phase_index"
                and k ~= "order" and k ~= "actors" then
                return "turn_queue 存档含未知键：" .. tostring(k)
            end
        end
        if type(data.active) ~= "boolean" then
            return "turn_queue.active 必须是 boolean。"
        end
        if not is_finite_int(data.round) or data.round < 0 then
            return "turn_queue.round 非法。"
        end
        if not is_finite_int(data.cursor) or data.cursor < 0 then
            return "turn_queue.cursor 非法。"
        end
        if not is_finite_int(data.phase_index) or data.phase_index < 1 or data.phase_index > #opts.phases then
            return "turn_queue.phase_index 越界。"
        end
        if not util.is_array(data.order) or not util.is_table(data.actors) then
            return "turn_queue.order / actors 类型非法。"
        end
        for id, a in pairs(data.actors) do
            if not util.is_nonempty_string(id) or not util.is_table(a) or a.id ~= id
                or type(a.initiative) ~= "number" or a.initiative ~= a.initiative
                or a.initiative == math.huge or a.initiative == -math.huge
                or not is_finite_int(a.ap) or a.ap < 0
                or not is_finite_int(a.max_ap) or a.max_ap < 0
                or type(a.alive) ~= "boolean" then
                return "turn_queue.actors 条目非法：" .. tostring(id)
            end
        end
        for i, oid in ipairs(data.order) do
            if not util.is_nonempty_string(oid) or data.actors[oid] == nil then
                return string.format("turn_queue.order[%d] 引用未知角色：%s。", i, tostring(oid))
            end
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        local err = handle.validate(data)
        if err ~= nil then
            util.fail("save_invalid", err)
        end
        local s = data_tbl(st)
        for k in pairs(s) do s[k] = nil end
        s.active = data.active
        s.round = data.round
        s.cursor = data.cursor
        s.phase_index = data.phase_index
        s.order = util.deepcopy(data.order)
        s.actors = util.deepcopy(data.actors)
    end

    return handle
end

function M.def(options)
    local opts = normalize_opts(options)
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            return setup(ctx, opts)
        end,
    }
end

return M
