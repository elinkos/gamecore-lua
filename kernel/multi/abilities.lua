-- kernel/multi/abilities.lua -- 跨品类类 UE GAS 技能、属性集与 Tag 裁决能力。
-- 支持：
--   * AttributeSet（base/current、动态 max_attr 上下限、与 status_effects 属性修饰器自动联动）
--   * Tag 激活门控、互斥阻塞（block_abilities_with_tags）与激活打断（cancel_abilities_with_tags）
--   * 原子消耗扣减 + 确定性冷却计数 + startup → active → recovery 多阶段时间轴
--   * Cue 与命中窗口事件（ability_activated / ability_phase_changed / ability_hitbox_window / ability_hit_confirmed / ability_ended / ability_cue）
--   * 完整分节存档与恢复

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "abilities"
local M = {}

local function is_finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function is_finite_int(n)
    return is_finite(n) and math.floor(n) == n
end

local function normalize_tag_list(raw, label)
    if raw == nil then
        return {}
    end
    if not util.is_array(raw) then
        util.fail("content_invalid", label .. " 必须是字符串数组。")
    end
    local out = {}
    local seen = {}
    for i, t in ipairs(raw) do
        if not util.is_nonempty_string(t) then
            util.fail("content_invalid", string.format("%s[%d] 必须是非空字符串。", label, i))
        end
        if not seen[t] then
            seen[t] = true
            out[#out + 1] = t
        end
    end
    return out
end

local function contains_tag(list, needle)
    for i = 1, #list do
        if list[i] == needle then
            return true
        end
    end
    return false
end

local function parse_attributes(raw_attrs)
    local out = {}
    if raw_attrs == nil then
        return out
    end
    if not util.is_table(raw_attrs) then
        util.fail("content_invalid", "abilities.attributes 必须是映射表。")
    end
    for id, spec in pairs(raw_attrs) do
        if not util.is_nonempty_string(id) then
            util.fail("content_invalid", "abilities.attributes 键必须是非空字符串。")
        end
        if is_finite(spec) then
            out[id] = { id = id, base = spec, min = 0, max = nil, max_attr = nil }
        elseif util.is_table(spec) and is_finite(spec.base) then
            local min_v = spec.min
            if min_v ~= nil and not is_finite(min_v) then
                util.fail("content_invalid", id .. ".min 必须是有限数。")
            end
            local max_v = spec.max
            if max_v ~= nil and not is_finite(max_v) then
                util.fail("content_invalid", id .. ".max 必须是有限数。")
            end
            local max_attr = spec.max_attr
            if max_attr ~= nil and not util.is_nonempty_string(max_attr) then
                util.fail("content_invalid", id .. ".max_attr 必须是非空字符串。")
            end
            out[id] = {
                id = id,
                base = spec.base,
                min = min_v == nil and 0 or min_v,
                max = max_v,
                max_attr = max_attr,
            }
        else
            util.fail("content_invalid", "abilities.attributes[" .. tostring(id) .. "] 需要数值或 {base=...}。")
        end
    end
    return out
end

local function parse_effect_specs(raw, label)
    if raw == nil then
        return {}
    end
    if not util.is_array(raw) then
        util.fail("content_invalid", label .. " 必须是数组。")
    end
    local out = {}
    for i, item in ipairs(raw) do
        if util.is_nonempty_string(item) then
            out[#out + 1] = { id = item, duration_ticks = nil }
        elseif util.is_table(item) and util.is_nonempty_string(item.id) then
            if item.duration_ticks ~= nil and (not is_finite_int(item.duration_ticks) or item.duration_ticks < 1) then
                util.fail("content_invalid", string.format("%s[%d].duration_ticks 必须是 >=1 整数或 nil。", label, i))
            end
            out[#out + 1] = { id = item.id, duration_ticks = item.duration_ticks }
        else
            util.fail("content_invalid", string.format("%s[%d] 需要效果 id 或 {id, duration_ticks}。", label, i))
        end
    end
    return out
end

local function parse_ability_catalog(raw_abilities)
    local out = {}
    if raw_abilities == nil then
        return out
    end
    if not util.is_table(raw_abilities) then
        util.fail("content_invalid", "abilities 定义表格式非法。")
    end
    for id, def in pairs(raw_abilities) do
        if not util.is_nonempty_string(id) or not util.is_table(def) then
            util.fail("content_invalid", "abilities 条目必须是 id -> 表。")
        end
        local cooldown_ticks = def.cooldown_ticks == nil and 0 or def.cooldown_ticks
        local startup_ticks = def.startup_ticks == nil and 0 or def.startup_ticks
        local active_ticks = def.active_ticks == nil and 1 or def.active_ticks
        local recovery_ticks = def.recovery_ticks == nil and 0 or def.recovery_ticks
        for _, pair in ipairs({
            { "cooldown_ticks", cooldown_ticks },
            { "startup_ticks", startup_ticks },
            { "active_ticks", active_ticks },
            { "recovery_ticks", recovery_ticks },
        }) do
            if not is_finite_int(pair[2]) or pair[2] < 0 then
                util.fail("content_invalid", string.format("abilities[%s].%s 必须是非负整数。", id, pair[1]))
            end
        end

        local costs = {}
        if def.costs ~= nil then
            if not util.is_array(def.costs) then
                util.fail("content_invalid", string.format("abilities[%s].costs 必须是数组。", id))
            end
            for i, c in ipairs(def.costs) do
                if not util.is_table(c) or not util.is_nonempty_string(c.attr) or not is_finite(c.amount) or c.amount < 0 then
                    util.fail("content_invalid", string.format("abilities[%s].costs[%d] 需要 attr 与非负 amount。", id, i))
                end
                costs[#costs + 1] = { attr = c.attr, amount = c.amount }
            end
        end

        out[id] = {
            id = id,
            tags = normalize_tag_list(def.tags, id .. ".tags"),
            activation_required_tags = normalize_tag_list(def.activation_required_tags, id .. ".activation_required_tags"),
            activation_blocked_tags = normalize_tag_list(def.activation_blocked_tags, id .. ".activation_blocked_tags"),
            activation_owned_tags = normalize_tag_list(def.activation_owned_tags, id .. ".activation_owned_tags"),
            cancel_abilities_with_tags = normalize_tag_list(def.cancel_abilities_with_tags, id .. ".cancel_abilities_with_tags"),
            block_abilities_with_tags = normalize_tag_list(def.block_abilities_with_tags, id .. ".block_abilities_with_tags"),
            costs = costs,
            cooldown_ticks = cooldown_ticks,
            startup_ticks = startup_ticks,
            active_ticks = active_ticks,
            recovery_ticks = recovery_ticks,
            can_cancel_in_recovery = def.can_cancel_in_recovery ~= false,
            self_effects_on_activate = parse_effect_specs(def.self_effects_on_activate, id .. ".self_effects_on_activate"),
            self_effects_on_hit = parse_effect_specs(def.self_effects_on_hit, id .. ".self_effects_on_hit"),
            cue_id = util.is_nonempty_string(def.cue_id) and def.cue_id or nil,
        }
    end
    return out
end

local setup

function M.def(options)
    if options ~= nil and type(options) ~= "table" then
        util.fail("invalid_argument", "abilities.def 需要 options 表或 nil。")
    end
    local opts = options or {}
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            return setup(ctx, opts)
        end,
    }
end

setup = function(ctx, opts)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "abilities setup 需要 ctx.state。")
    local session = ctx.state

    local content_raw = (type(ctx.content) == "table") and ctx.content.abilities or nil
    local raw = (opts.abilities ~= nil or opts.attributes ~= nil) and opts or content_raw

    local raw_attrs, raw_defs
    if util.is_table(raw) and (raw.attributes ~= nil or raw.abilities ~= nil) then
        raw_attrs = raw.attributes
        raw_defs = raw.abilities
    else
        raw_attrs = opts.attributes
        raw_defs = raw
    end

    local attr_specs = parse_attributes(raw_attrs)
    local catalog = parse_ability_catalog(raw_defs)

    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end
    sec.next_seq = 1
    sec.attr_bases = {}
    for id, sp in pairs(attr_specs) do
        sec.attr_bases[id] = sp.base
    end
    sec.loose_tags = {}
    sec.cooldowns = {}
    sec.active = {}

    local function data_tbl(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    local function resolve_status_effects()
        if type(ctx.capability) ~= "function" then
            return nil
        end
        local ok, fx = pcall(ctx.capability, "status_effects")
        if ok and type(fx) == "table" then
            return fx
        end
        return nil
    end

    local handle = {}

    local function arg1(a, b)
        if a == handle then return b end
        return a
    end
    local function arg2(a, b, c)
        if a == handle then return b, c end
        return a, b
    end

    local clamp_attr
    function clamp_attr(s, spec, raw_val, is_current_eval)
        local v = raw_val
        if spec.min ~= nil and v < spec.min then
            v = spec.min
        end
        local eff_max = spec.max
        if spec.max_attr ~= nil and spec.max_attr ~= spec.id and attr_specs[spec.max_attr] ~= nil then
            local ref_max = is_current_eval
                and handle.get_attr_current(spec.max_attr)
                or s.attr_bases[spec.max_attr]
            if ref_max ~= nil then
                eff_max = eff_max == nil and ref_max or math.min(eff_max, ref_max)
            end
        end
        if eff_max ~= nil and v > eff_max then
            v = eff_max
        end
        return v
    end

    -- 全部 base 已写入，按静态边界 + max_attr 做一遍初始钳制
    for id, spec in pairs(attr_specs) do
        sec.attr_bases[id] = clamp_attr(sec, spec, sec.attr_bases[id], false)
    end

    function handle.get_attr_base(first, second)
        local id = arg1(first, second)
        if not util.is_nonempty_string(id) or attr_specs[id] == nil then
            util.fail("invalid_argument", "未知属性：" .. tostring(id))
        end
        return data_tbl().attr_bases[id]
    end

    function handle.set_attr_base(first, second, third)
        local id, val = arg2(first, second, third)
        if not util.is_nonempty_string(id) or attr_specs[id] == nil then
            util.fail("invalid_argument", "未知属性：" .. tostring(id))
        end
        if not is_finite(val) then
            util.fail("invalid_argument", "属性值必须是有限数。")
        end
        local s = data_tbl()
        s.attr_bases[id] = clamp_attr(s, attr_specs[id], val, false)
    end

    function handle.modify_attr_base(first, second, third)
        local id, delta = arg2(first, second, third)
        if not is_finite(delta) then
            util.fail("invalid_argument", "属性增量必须是有限数。")
        end
        local next_v = handle.get_attr_base(id) + delta
        handle.set_attr_base(id, next_v)
        return handle.get_attr_base(id)
    end

    function handle.get_attr_current(first, second)
        local id = arg1(first, second)
        local base = handle.get_attr_base(id)
        local fx = resolve_status_effects()
        local evaluated = fx ~= nil and fx:evaluate_stat(base, id) or base
        return clamp_attr(data_tbl(), attr_specs[id], evaluated, true)
    end

    function handle.add_tag(first, second)
        local tag = arg1(first, second)
        if not util.is_nonempty_string(tag) then
            util.fail("invalid_argument", "abilities:add_tag 需要非空 tag。")
        end
        local s = data_tbl()
        local existed = s.loose_tags[tag] == true
        s.loose_tags[tag] = true
        return not existed
    end

    function handle.remove_tag(first, second)
        local tag = arg1(first, second)
        if not util.is_nonempty_string(tag) then
            util.fail("invalid_argument", "abilities:remove_tag 需要非空 tag。")
        end
        local s = data_tbl()
        local existed = s.loose_tags[tag] == true
        s.loose_tags[tag] = nil
        return existed
    end

    function handle.has_tag(first, second)
        local tag = arg1(first, second)
        if not util.is_nonempty_string(tag) then
            util.fail("invalid_argument", "abilities:has_tag 需要非空 tag。")
        end
        local s = data_tbl()
        if s.loose_tags[tag] then
            return true
        end
        for aid in pairs(s.active) do
            local def = catalog[aid]
            if def ~= nil and contains_tag(def.activation_owned_tags, tag) then
                return true
            end
        end
        local fx = resolve_status_effects()
        if fx ~= nil and fx:has_tag(tag) then
            return true
        end
        return false
    end

    function handle.cooldown(first, second)
        local id = arg1(first, second)
        if not util.is_nonempty_string(id) then
            util.fail("invalid_argument", "abilities:cooldown 需要非空 ability_id。")
        end
        return data_tbl().cooldowns[id] or 0
    end

    function handle.is_active(first, second)
        local id = arg1(first, second)
        if not util.is_nonempty_string(id) then
            util.fail("invalid_argument", "abilities:is_active 需要非空 ability_id。")
        end
        return data_tbl().active[id] ~= nil
    end

    function handle.active_phase(first, second)
        local id = arg1(first, second)
        local inst = data_tbl().active[id]
        if inst == nil then
            return nil, 0
        end
        return inst.phase, inst.remaining_phase_ticks
    end

    function handle.can_activate(first, second)
        local id = arg1(first, second)
        if not util.is_nonempty_string(id) then
            return { ok = false, reason = "unknown_ability", detail = tostring(id) }
        end
        local def = catalog[id]
        if def == nil then
            return { ok = false, reason = "unknown_ability", detail = id }
        end
        local s = data_tbl()
        if s.active[id] ~= nil then
            return { ok = false, reason = "already_active", detail = id }
        end
        if (s.cooldowns[id] or 0) > 0 then
            return { ok = false, reason = "cooldown_remaining", detail = id }
        end

        for running_id in pairs(s.active) do
            local rdef = catalog[running_id]
            if rdef ~= nil and #rdef.block_abilities_with_tags > 0 then
                for _, atag in ipairs(def.tags) do
                    if contains_tag(rdef.block_abilities_with_tags, atag) then
                        return { ok = false, reason = "blocked_by_tag", detail = atag }
                    end
                end
            end
        end

        for _, btag in ipairs(def.activation_blocked_tags) do
            if handle.has_tag(btag) then
                return { ok = false, reason = "blocked_by_tag", detail = btag }
            end
        end
        for _, rtag in ipairs(def.activation_required_tags) do
            if not handle.has_tag(rtag) then
                return { ok = false, reason = "missing_required_tag", detail = rtag }
            end
        end

        for _, cost in ipairs(def.costs) do
            if attr_specs[cost.attr] == nil or handle.get_attr_current(cost.attr) + 1e-9 < cost.amount then
                return { ok = false, reason = "insufficient_cost", detail = cost.attr }
            end
        end

        return { ok = true }
    end

    local function publish_cue(cue_id, ability_id, seq, trigger)
        if cue_id ~= nil then
            session_state.publish(session, "ability_cue", {
                cue_id = cue_id,
                ability_id = ability_id,
                instance_seq = seq,
                trigger = trigger,
            })
        end
    end

    local function apply_effects(specs)
        if #specs == 0 then return end
        local fx = resolve_status_effects()
        if fx == nil then return end
        for i = 1, #specs do
            fx:apply(specs[i].id, specs[i].duration_ticks)
        end
    end

    function handle.cancel(first, second, third)
        local id, honor_recovery = arg2(first, second, third)
        if not util.is_nonempty_string(id) then
            return false
        end
        local s = data_tbl()
        local inst = s.active[id]
        if inst == nil then
            return false
        end
        local def = catalog[id]
        if honor_recovery and (inst.phase ~= "recovery" or (def ~= nil and not def.can_cancel_in_recovery)) then
            return false
        end
        s.active[id] = nil
        session_state.publish(session, "ability_ended", {
            ability_id = id,
            instance_seq = inst.seq,
            was_canceled = true,
        })
        return true
    end

    local function cancel_by_tag_list(tag_list)
        local s = data_tbl()
        local keys = {}
        for aid in pairs(s.active) do
            keys[#keys + 1] = aid
        end
        table.sort(keys)
        local count = 0
        for _, aid in ipairs(keys) do
            local def = catalog[aid]
            if def ~= nil then
                local hit = false
                for _, t in ipairs(def.tags) do
                    if contains_tag(tag_list, t) then
                        hit = true
                        break
                    end
                end
                if hit and handle.cancel(aid) then
                    count = count + 1
                end
            end
        end
        return count
    end

    function handle.cancel_by_tag(first, second)
        local tag = arg1(first, second)
        if not util.is_nonempty_string(tag) then
            return 0
        end
        return cancel_by_tag_list({ tag })
    end

    local function emit_hitbox_window(def, inst)
        session_state.publish(session, "ability_hitbox_window", {
            ability_id = def.id,
            instance_seq = inst.seq,
            active_ticks = def.active_ticks,
            cue_id = def.cue_id,
        })
        publish_cue(def.cue_id, def.id, inst.seq, "hitbox_window")
    end

    function handle.activate(first, second)
        local id = arg1(first, second)
        local check = handle.can_activate(id)
        if not check.ok then
            return check
        end
        local s = data_tbl()
        local def = catalog[id]

        if #def.cancel_abilities_with_tags > 0 then
            cancel_by_tag_list(def.cancel_abilities_with_tags)
        end
        for _, cost in ipairs(def.costs) do
            handle.modify_attr_base(cost.attr, -cost.amount)
        end
        if def.cooldown_ticks > 0 then
            s.cooldowns[id] = def.cooldown_ticks
        end

        local seq = s.next_seq
        s.next_seq = seq + 1
        apply_effects(def.self_effects_on_activate)

        if def.startup_ticks == 0 and def.active_ticks == 0 and def.recovery_ticks == 0 then
            publish_cue(def.cue_id, id, seq, "instant")
            session_state.publish(session, "ability_activated", {
                ability_id = id, instance_seq = seq, initial_phase = "active", cue_id = def.cue_id,
            })
            session_state.publish(session, "ability_ended", {
                ability_id = id, instance_seq = seq, was_canceled = false,
            })
            return { ok = true, instance_seq = seq }
        end

        local phase, ticks
        if def.startup_ticks > 0 then
            phase, ticks = "startup", def.startup_ticks
        elseif def.active_ticks > 0 then
            phase, ticks = "active", def.active_ticks
        else
            phase, ticks = "recovery", def.recovery_ticks
        end

        local inst = { seq = seq, phase = phase, remaining_phase_ticks = ticks, elapsed_ticks = 0 }
        s.active[id] = inst
        session_state.publish(session, "ability_activated", {
            ability_id = id, instance_seq = seq, initial_phase = phase, cue_id = def.cue_id,
        })
        publish_cue(def.cue_id, id, seq, "activate")
        if phase == "active" then
            emit_hitbox_window(def, inst)
        end
        return { ok = true, instance_seq = seq }
    end

    local function next_phase(def, inst)
        local old_p = inst.phase
        if old_p == "startup" then
            if def.active_ticks > 0 then
                inst.phase = "active"
                inst.remaining_phase_ticks = def.active_ticks
                session_state.publish(session, "ability_phase_changed", {
                    ability_id = def.id, instance_seq = inst.seq, old_phase = old_p, new_phase = "active",
                })
                emit_hitbox_window(def, inst)
                return true
            elseif def.recovery_ticks > 0 then
                inst.phase = "recovery"
                inst.remaining_phase_ticks = def.recovery_ticks
                session_state.publish(session, "ability_phase_changed", {
                    ability_id = def.id, instance_seq = inst.seq, old_phase = old_p, new_phase = "recovery",
                })
                return true
            end
            return false
        elseif old_p == "active" and def.recovery_ticks > 0 then
            inst.phase = "recovery"
            inst.remaining_phase_ticks = def.recovery_ticks
            session_state.publish(session, "ability_phase_changed", {
                ability_id = def.id, instance_seq = inst.seq, old_phase = old_p, new_phase = "recovery",
            })
            return true
        end
        return false
    end

    function handle.tick(first, second)
        local dt = arg1(first, second)
        dt = dt == nil and 1 or dt
        if not is_finite_int(dt) or dt < 0 then
            util.fail("invalid_argument", "abilities:tick 需要非负整数。")
        end
        if dt == 0 then return 0 end

        local s = data_tbl()
        for id, rem in pairs(s.cooldowns) do
            local n = rem - dt
            if n <= 0 then
                s.cooldowns[id] = nil
            else
                s.cooldowns[id] = n
            end
        end

        local keys = {}
        for aid in pairs(s.active) do keys[#keys + 1] = aid end
        table.sort(keys)

        local completed = 0
        for _, aid in ipairs(keys) do
            local inst = s.active[aid]
            local def = catalog[aid]
            if inst ~= nil and def ~= nil then
                local rem_dt = dt
                while rem_dt > 0 do
                    local step = math.min(rem_dt, inst.remaining_phase_ticks)
                    inst.remaining_phase_ticks = inst.remaining_phase_ticks - step
                    inst.elapsed_ticks = inst.elapsed_ticks + step
                    rem_dt = rem_dt - step
                    if inst.remaining_phase_ticks > 0 then
                        break
                    end
                    if not next_phase(def, inst) then
                        s.active[aid] = nil
                        completed = completed + 1
                        session_state.publish(session, "ability_ended", {
                            ability_id = aid, instance_seq = inst.seq, was_canceled = false,
                        })
                        break
                    end
                end
            end
        end
        return completed
    end

    function handle.confirm_hit(first, second, third)
        local id, target_ids = arg2(first, second, third)
        if not util.is_nonempty_string(id) or catalog[id] == nil then
            util.fail("invalid_argument", "未知技能：" .. tostring(id))
        end
        if target_ids ~= nil and not util.is_array(target_ids) then
            util.fail("invalid_argument", "confirm_hit target_ids 必须是数组或 nil。")
        end
        local def = catalog[id]
        local inst = data_tbl().active[id]
        local seq = inst and inst.seq or 0
        apply_effects(def.self_effects_on_hit)
        session_state.publish(session, "ability_hit_confirmed", {
            ability_id = id,
            instance_seq = seq,
            target_ids = util.deepcopy(target_ids or {}),
        })
        publish_cue(def.cue_id, id, seq, "hit_confirmed")
    end

    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local s = data_tbl(st)
        local loose = {}
        for t in pairs(s.loose_tags) do loose[#loose + 1] = t end
        table.sort(loose)
        return {
            next_seq = s.next_seq,
            attr_bases = util.deepcopy(s.attr_bases),
            loose_tags = loose,
            cooldowns = util.deepcopy(s.cooldowns),
            active = util.deepcopy(s.active),
        }
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return "abilities 存档 data 必须是表。"
        end
        if not is_finite_int(data.next_seq) or data.next_seq < 1 then
            return "abilities.next_seq 非法。"
        end
        if not util.is_table(data.attr_bases) or not util.is_array(data.loose_tags)
            or not util.is_table(data.cooldowns) or not util.is_table(data.active) then
            return "abilities 存档缺少必需字段。"
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        util.expect(util.is_table(st) and util.is_table(data), "abilities load_data 需要表参数。")
        local s = data_tbl(st)
        s.next_seq = data.next_seq
        s.attr_bases = {}
        for id, spec in pairs(attr_specs) do
            local loaded_v = data.attr_bases[id]
            s.attr_bases[id] = is_finite(loaded_v) and loaded_v or spec.base
        end
        for id, spec in pairs(attr_specs) do
            s.attr_bases[id] = clamp_attr(s, spec, s.attr_bases[id], false)
        end
        s.loose_tags = {}
        for _, t in ipairs(data.loose_tags) do
            if util.is_nonempty_string(t) then
                s.loose_tags[t] = true
            end
        end
        s.cooldowns = {}
        for aid, rem in pairs(data.cooldowns) do
            if catalog[aid] ~= nil and is_finite_int(rem) and rem > 0 then
                s.cooldowns[aid] = rem
            end
        end
        s.active = {}
        for aid, inst in pairs(data.active) do
            if catalog[aid] ~= nil and util.is_table(inst) and is_finite_int(inst.remaining_phase_ticks) and inst.remaining_phase_ticks > 0 then
                s.active[aid] = util.deepcopy(inst)
            end
        end
    end

    return handle
end

return M
