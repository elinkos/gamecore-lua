-- kernel/multi/status_effects.lua -- 跨品类通用 Tag / Buff / 属性修饰器能力。
-- 支持 refresh / replace / stack 三种叠层策略，按 Tag 批量驱散，以及
-- flat / percent_add / mult / override 确定性属性求值与分节存档。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "status_effects"
local POLICIES = { refresh = true, replace = true, stack = true }
local OPS = { flat = true, percent_add = true, mult = true, override = true }
local DEF_KEYS = {
    tags = true,
    stack_policy = true,
    max_stacks = true,
    modifiers = true,
    period_ticks = true,
    periodic_attr = true,
    periodic_delta = true,
    trigger_on_apply = true,
    scale_by_stacks = true,
}
local MOD_KEYS = { stat = true, op = true, value = true }

local setup
local M = {}

local function is_finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function is_finite_int(n)
    return is_finite(n) and math.floor(n) == n
end

local function clear_array(arr)
    for i = #arr, 1, -1 do
        arr[i] = nil
    end
end

local function expand_single_tag(tag, dest, seen)
    local idx = 1
    while true do
        local sep = string.find(tag, ".", idx, true)
        local prefix = sep and string.sub(tag, 1, sep - 1) or tag
        if #prefix > 0 and not seen[prefix] then
            seen[prefix] = true
            dest[#dest + 1] = prefix
        end
        if not sep then
            break
        end
        idx = sep + 1
    end
end

local function inc_tag_counts(counts, expanded)
    for i = 1, #expanded do
        local t = expanded[i]
        counts[t] = (counts[t] or 0) + 1
    end
end

local function dec_tag_counts(counts, expanded)
    for i = 1, #expanded do
        local t = expanded[i]
        local n = counts[t]
        if n ~= nil then
            if n <= 1 then
                counts[t] = nil
            else
                counts[t] = n - 1
            end
        end
    end
end

local function load_catalog(raw)
    if raw == nil then
        return {}
    end
    if not util.is_table(raw) then
        util.fail("content_invalid", "content.status_effects 必须是定义映射表。")
    end
    local catalog = {}
    for id, def in pairs(raw) do
        if not util.is_nonempty_string(id) or not util.is_table(def) then
            util.fail("content_invalid", "status_effects 条目必须为非空 id -> 表。")
        end
        for k in pairs(def) do
            if not DEF_KEYS[k] then
                util.fail("content_invalid", string.format("status_effects[%s] 含未知键：%s。", id, tostring(k)))
            end
        end
        local policy = def.stack_policy or "refresh"
        if not POLICIES[policy] then
            util.fail("content_invalid", string.format("status_effects[%s].stack_policy 非法：%s。", id, tostring(policy)))
        end
        local max_stacks = def.max_stacks == nil and 1 or def.max_stacks
        if not is_finite_int(max_stacks) or max_stacks < 1 then
            util.fail("content_invalid", string.format("status_effects[%s].max_stacks 必须是 ≥1 整数。", id))
        end
        local tags = {}
        local raw_seen = {}
        local expanded_tags = {}
        local tag_set = {}
        if def.tags ~= nil then
            if not util.is_array(def.tags) then
                util.fail("content_invalid", string.format("status_effects[%s].tags 必须是数组。", id))
            end
            for i, tag in ipairs(def.tags) do
                if not util.is_nonempty_string(tag) then
                    util.fail("content_invalid", string.format("status_effects[%s].tags[%d] 必须是非空字符串。", id, i))
                end
                if not raw_seen[tag] then
                    raw_seen[tag] = true
                    tags[#tags + 1] = tag
                end
                expand_single_tag(tag, expanded_tags, tag_set)
            end
        end
        local period_ticks = def.period_ticks == nil and 0 or def.period_ticks
        if not is_finite_int(period_ticks) or period_ticks < 0 then
            util.fail("content_invalid", string.format("status_effects[%s].period_ticks 必须是非负整数。", id))
        end
        if def.trigger_on_apply ~= nil and type(def.trigger_on_apply) ~= "boolean" then
            util.fail("content_invalid", string.format("status_effects[%s].trigger_on_apply 必须是布尔值。", id))
        end
        if def.scale_by_stacks ~= nil and type(def.scale_by_stacks) ~= "boolean" then
            util.fail("content_invalid", string.format("status_effects[%s].scale_by_stacks 必须是布尔值。", id))
        end
        local periodic_attr = nil
        local periodic_delta = 0
        local trigger_on_apply = def.trigger_on_apply == true
        local scale_by_stacks = def.scale_by_stacks ~= false
        if period_ticks > 0 then
            if not util.is_nonempty_string(def.periodic_attr) or not is_finite(def.periodic_delta) then
                util.fail("content_invalid", string.format("status_effects[%s] period_ticks > 0 时需要 periodic_attr 与有限 periodic_delta。", id))
            end
            periodic_attr = def.periodic_attr
            periodic_delta = def.periodic_delta
        end
        local mods = {}
        if def.modifiers ~= nil then
            if not util.is_array(def.modifiers) then
                util.fail("content_invalid", string.format("status_effects[%s].modifiers 必须是数组。", id))
            end
            for i, m in ipairs(def.modifiers) do
                if not util.is_table(m) then
                    util.fail("content_invalid", string.format("status_effects[%s].modifiers[%d] 必须是表。", id, i))
                end
                for mk in pairs(m) do
                    if not MOD_KEYS[mk] then
                        util.fail("content_invalid", string.format("status_effects[%s].modifiers[%d] 含未知键 %s。", id, i, tostring(mk)))
                    end
                end
                if not util.is_nonempty_string(m.stat) or not OPS[m.op] or not is_finite(m.value) then
                    util.fail("content_invalid", string.format("status_effects[%s].modifiers[%d] 需要 stat/op/value。", id, i))
                end
                mods[#mods + 1] = { stat = m.stat, op = m.op, value = m.value }
            end
        end
        catalog[id] = {
            id = id,
            tags = tags,
            expanded_tags = expanded_tags,
            tag_set = tag_set,
            stack_policy = policy,
            max_stacks = max_stacks,
            modifiers = mods,
            period_ticks = period_ticks,
            periodic_attr = periodic_attr,
            periodic_delta = periodic_delta,
            trigger_on_apply = trigger_on_apply,
            scale_by_stacks = scale_by_stacks,
        }
    end
    return catalog
end

function M.def(options)
    if options ~= nil and (type(options) ~= "table" or next(options) ~= nil) then
        util.fail("invalid_argument", "status_effects.def 不接受配置参数。")
    end
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            return setup(ctx)
        end,
    }
end

setup = function(ctx)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "status_effects setup 需要 ctx.state。")
    local session = ctx.state
    local catalog = load_catalog(ctx.content and ctx.content.status_effects or nil)

    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end
    sec.next_seq = 1
    sec.active = {}
    sec.tag_counts = {}
    sec.periodic_count = 0

    local periodic_scratch = {}

    local function data_tbl(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    local function on_effect_deactivated(s, eff)
        local def = catalog[eff.id]
        if def then
            dec_tag_counts(s.tag_counts, def.expanded_tags)
            if def.period_ticks > 0 and s.periodic_count > 0 then
                s.periodic_count = s.periodic_count - 1
            end
        end
    end

    local function emit_periodic(def, eff)
        if def.period_ticks <= 0 then
            return
        end
        local total_delta = def.scale_by_stacks and (def.periodic_delta * eff.stacks) or def.periodic_delta
        session_state.publish(session, "status_effect_periodic", {
            effect_id = eff.id,
            attr = def.periodic_attr,
            delta = total_delta,
            stacks = eff.stacks,
        })
    end

    local handle = {}
    local function arg1(a, b) if a == handle then return b end return a end
    local function arg2(a, b, c) if a == handle then return b, c end return a, b end

    function handle.apply(first, second, third)
        local effect_id, duration = arg2(first, second, third)
        if not util.is_nonempty_string(effect_id) then
            util.fail("invalid_argument", "status_effects:apply 需要非空字符串 effect_id。")
        end
        local def = catalog[effect_id]
        if not def then
            util.fail("unknown_status_effect", "未知状态效果：" .. effect_id)
        end
        if duration ~= nil and (not is_finite_int(duration) or duration < 1) then
            util.fail("invalid_argument", "status_effects:apply duration 必须是 nil 或 ≥1 整数。")
        end

        local s = data_tbl()
        local is_perm = (duration == nil)
        local rem = duration or 0
        local existing = s.active[effect_id]

        if existing then
            local should_fire_initial = false
            if def.stack_policy == "refresh" then
                existing.permanent = existing.permanent and is_perm
                existing.remaining = existing.permanent and 0 or math.max(existing.remaining, rem)
            elseif def.stack_policy == "replace" then
                existing.stacks = 1
                existing.permanent = is_perm
                existing.remaining = rem
                existing.seq = s.next_seq
                s.next_seq = s.next_seq + 1
                existing.next_period_ticks = def.period_ticks
                should_fire_initial = (def.period_ticks > 0 and def.trigger_on_apply)
            elseif def.stack_policy == "stack" then
                existing.stacks = math.min(def.max_stacks, existing.stacks + 1)
                existing.permanent = existing.permanent and is_perm
                existing.remaining = existing.permanent and 0 or math.max(existing.remaining, rem)
            end
            session_state.publish(session, "status_effect_applied", {
                effect_id = effect_id,
                stacks = existing.stacks,
                remaining = existing.remaining,
                permanent = existing.permanent,
            })
            if should_fire_initial then
                emit_periodic(def, existing)
            end
            return existing.stacks
        end

        local created = {
            id = effect_id,
            stacks = 1,
            remaining = rem,
            permanent = is_perm,
            seq = s.next_seq,
            next_period_ticks = def.period_ticks,
        }
        s.active[effect_id] = created
        s.next_seq = s.next_seq + 1
        inc_tag_counts(s.tag_counts, def.expanded_tags)
        if def.period_ticks > 0 then
            s.periodic_count = s.periodic_count + 1
        end

        session_state.publish(session, "status_effect_applied", {
            effect_id = effect_id,
            stacks = created.stacks,
            remaining = created.remaining,
            permanent = created.permanent,
        })
        if def.period_ticks > 0 and def.trigger_on_apply then
            emit_periodic(def, created)
        end
        return created.stacks
    end

    function handle.remove(first, second)
        local effect_id = arg1(first, second)
        if not util.is_nonempty_string(effect_id) then
            util.fail("invalid_argument", "status_effects:remove 需要非空字符串 effect_id。")
        end
        local s = data_tbl()
        local removed = s.active[effect_id]
        if removed == nil then
            return false
        end
        s.active[effect_id] = nil
        on_effect_deactivated(s, removed)
        session_state.publish(session, "status_effect_removed", { effect_id = effect_id })
        return true
    end

    function handle.clear_tag(first, second)
        local tag = arg1(first, second)
        if not util.is_nonempty_string(tag) then
            util.fail("invalid_argument", "status_effects:clear_tag 需要非空字符串 tag。")
        end
        local s = data_tbl()
        if (s.tag_counts[tag] or 0) <= 0 then
            return {}
        end
        local removed = {}
        for id in pairs(s.active) do
            local def = catalog[id]
            if def and def.tag_set[tag] then
                removed[#removed + 1] = id
            end
        end
        table.sort(removed)
        for _, id in ipairs(removed) do
            local eff = s.active[id]
            if eff then
                s.active[id] = nil
                on_effect_deactivated(s, eff)
                session_state.publish(session, "status_effect_removed", { effect_id = id, tag = tag })
            end
        end
        return removed
    end

    function handle.tick(first, second)
        local delta = arg1(first, second)
        if delta == nil then delta = 1 end
        if not is_finite_int(delta) or delta < 0 then
            util.fail("invalid_argument", "status_effects:tick 需要非负整数。")
        end
        local s = data_tbl()
        if delta == 0 or next(s.active) == nil then return {} end

        if s.periodic_count > 0 then
            clear_array(periodic_scratch)
            for _, eff in pairs(s.active) do
                local def = catalog[eff.id]
                if def and def.period_ticks > 0 then
                    periodic_scratch[#periodic_scratch + 1] = eff
                end
            end
            if #periodic_scratch > 1 then
                table.sort(periodic_scratch, function(a, b)
                    if a.seq ~= b.seq then return a.seq < b.seq end
                    return a.id < b.id
                end)
            end
            for i = 1, #periodic_scratch do
                local eff = periodic_scratch[i]
                local def = catalog[eff.id]
                local period = def.period_ticks
                local rem = eff.permanent and delta or math.min(delta, eff.remaining)
                while rem > 0 and rem >= eff.next_period_ticks do
                    rem = rem - eff.next_period_ticks
                    eff.next_period_ticks = period
                    emit_periodic(def, eff)
                end
                if rem > 0 then
                    eff.next_period_ticks = eff.next_period_ticks - rem
                end
            end
        end

        local expired = {}
        for id, eff in pairs(s.active) do
            if not eff.permanent then
                eff.remaining = math.max(0, eff.remaining - delta)
                if eff.remaining == 0 then
                    expired[#expired + 1] = id
                end
            end
        end
        table.sort(expired)
        for _, id in ipairs(expired) do
            local eff = s.active[id]
            if eff then
                s.active[id] = nil
                on_effect_deactivated(s, eff)
                session_state.publish(session, "status_effect_expired", { effect_id = id })
            end
        end
        return expired
    end

    function handle.has(first, second)
        local effect_id = arg1(first, second)
        if not util.is_nonempty_string(effect_id) then
            util.fail("invalid_argument", "status_effects:has 需要非空字符串。")
        end
        return data_tbl().active[effect_id] ~= nil
    end

    function handle.has_tag(first, second)
        local tag = arg1(first, second)
        if not util.is_nonempty_string(tag) then
            util.fail("invalid_argument", "status_effects:has_tag 需要非空字符串。")
        end
        return (data_tbl().tag_counts[tag] or 0) > 0
    end

    function handle.stacks(first, second)
        local effect_id = arg1(first, second)
        if not util.is_nonempty_string(effect_id) then
            util.fail("invalid_argument", "status_effects:stacks 需要非空字符串。")
        end
        local eff = data_tbl().active[effect_id]
        return eff and eff.stacks or 0
    end

    function handle.evaluate_stat(first, second, third)
        local base_value, stat_id = arg2(first, second, third)
        if not is_finite(base_value) or not util.is_nonempty_string(stat_id) then
            util.fail("invalid_argument", "status_effects:evaluate_stat(base, stat_id) 参数非法。")
        end
        local s = data_tbl()
        local ordered = {}
        for _, eff in pairs(s.active) do
            ordered[#ordered + 1] = eff
        end
        table.sort(ordered, function(a, b)
            if a.seq ~= b.seq then return a.seq < b.seq end
            return a.id < b.id
        end)

        local flat = 0.0
        local percent_add = 0.0
        local mult = 1.0
        local override_val = nil

        for _, eff in ipairs(ordered) do
            local def = catalog[eff.id]
            if def then
                for _, mod in ipairs(def.modifiers) do
                    if mod.stat == stat_id then
                        if mod.op == "flat" then
                            flat = flat + mod.value * eff.stacks
                        elseif mod.op == "percent_add" then
                            percent_add = percent_add + mod.value * eff.stacks
                        elseif mod.op == "mult" then
                            for _ = 1, eff.stacks do
                                mult = mult * mod.value
                            end
                        elseif mod.op == "override" then
                            override_val = mod.value
                        end
                    end
                end
            end
        end

        if override_val ~= nil then
            return override_val
        end
        return (base_value + flat) * (1.0 + percent_add) * mult
    end

    function handle.active_view()
        local s = data_tbl()
        local out = {}
        for _, eff in pairs(s.active) do
            out[#out + 1] = {
                id = eff.id,
                stacks = eff.stacks,
                remaining = eff.remaining,
                permanent = eff.permanent,
                seq = eff.seq,
            }
        end
        table.sort(out, function(a, b)
            if a.seq ~= b.seq then return a.seq < b.seq end
            return a.id < b.id
        end)
        return out
    end

    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local s = data_tbl(st)
        local items = {}
        for _, eff in pairs(s.active) do
            local def = catalog[eff.id]
            local rec = {
                id = eff.id,
                stacks = eff.stacks,
                remaining = eff.remaining,
                permanent = eff.permanent,
                seq = eff.seq,
            }
            if def and def.period_ticks > 0 then
                rec.next_period_ticks = eff.next_period_ticks
            end
            items[#items + 1] = rec
        end
        table.sort(items, function(a, b)
            if a.seq ~= b.seq then return a.seq < b.seq end
            return a.id < b.id
        end)
        return { next_seq = s.next_seq, active = items }
    end

    function handle.validate(first, second, third)
        local data = arg2(first, second, third)
        if not util.is_table(data) then
            return "status_effects 存档 data 必须是表。"
        end
        for k in pairs(data) do
            if k ~= "next_seq" and k ~= "active" then
                return "status_effects 存档含未知键：" .. tostring(k)
            end
        end
        if not is_finite_int(data.next_seq) or data.next_seq < 1 then
            return "status_effects.next_seq 必须是 ≥1 整数。"
        end
        if not util.is_array(data.active) then
            return "status_effects.active 必须是数组。"
        end
        local seen = {}
        for i, item in ipairs(data.active) do
            if not util.is_table(item) or not util.is_nonempty_string(item.id) then
                return string.format("status_effects.active[%d].id 非法。", i)
            end
            if seen[item.id] then
                return string.format("status_effects.active[%d].id 重复。", i)
            end
            seen[item.id] = true
            local def = catalog[item.id]
            if not def then
                return string.format("status_effects.active[%d] 引用未知效果 %s。", i, item.id)
            end
            if not is_finite_int(item.stacks) or item.stacks < 1 or item.stacks > def.max_stacks then
                return string.format("status_effects.active[%d].stacks 越界。", i)
            end
            if type(item.permanent) ~= "boolean" or not is_finite_int(item.seq) or item.seq < 1 then
                return string.format("status_effects.active[%d] 字段类型非法。", i)
            end
            if not item.permanent and (not is_finite_int(item.remaining) or item.remaining < 1) then
                return string.format("status_effects.active[%d].remaining 必须是 ≥1 整数。", i)
            end
            if item.next_period_ticks ~= nil and (not is_finite_int(item.next_period_ticks) or item.next_period_ticks < 0) then
                return string.format("status_effects.active[%d].next_period_ticks 必须是非负整数。", i)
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
        local active = {}
        local tag_counts = {}
        local p_count = 0
        local max_seq = 0
        for _, item in ipairs(data.active) do
            local def = catalog[item.id]
            local next_p = 0
            if def.period_ticks > 0 then
                local loaded_p = item.next_period_ticks
                if loaded_p == nil or loaded_p <= 0 then
                    next_p = def.period_ticks
                else
                    next_p = math.min(def.period_ticks, loaded_p)
                end
                p_count = p_count + 1
            end
            active[item.id] = {
                id = item.id,
                stacks = item.stacks,
                remaining = item.permanent and 0 or item.remaining,
                permanent = item.permanent,
                seq = item.seq,
                next_period_ticks = next_p,
            }
            inc_tag_counts(tag_counts, def.expanded_tags)
            if item.seq > max_seq then max_seq = item.seq end
        end
        s.active = active
        s.tag_counts = tag_counts
        s.periodic_count = p_count
        s.next_seq = math.max(data.next_seq, max_seq + 1)
    end

    return handle
end

return M
