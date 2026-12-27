-- kernel/multi/abilities.lua -- 跨品类类 UE GAS 通用技能、属性集、充能与 Tag 裁决能力。
-- 设计原则：
--   * 默认瞬发（startup_ticks=0, active_ticks=0, recovery_ticks=0），零动作包袱，自然契合回合/战棋/卡牌与肉鸽；
--   * 需要前摇/执行/后摇时间轴的动作或引导技，按需声明非零分段即可进入 phased 状态机；
--   * 支持 max_charges 充能/每战限次（cooldown_ticks > 0 自动回充，= 0 代表限次需手动 restore_charges）；
--   * 稳态 tick(dt) 零临时表分配，跨 Lua 5.1..5.5 / LuaJIT 字典序确定性执行；
--   * 完整分节存档与两段安全钳制恢复。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "abilities"
local M = {}

local function is_finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local MAX_SAFE_INT = 9007199254740991

local function is_finite_int(n)
    return is_finite(n) and math.abs(n) <= MAX_SAFE_INT and math.floor(n) == n
end

local function clear_array(arr)
    for i = #arr, 1, -1 do
        arr[i] = nil
    end
end

local function expand_single_tag(tag, dest, seen)
    local idx = 1
    local len = #tag
    while idx <= len do
        local sep = string.find(tag, ".", idx, true)
        if not sep then
            break
        end
        if sep > idx then
            local prefix = string.sub(tag, 1, sep - 1)
            if not seen[prefix] then
                seen[prefix] = true
                dest[#dest + 1] = prefix
            end
        end
        idx = sep + 1
    end
    if len > 0 and not seen[tag] then
        seen[tag] = true
        dest[#dest + 1] = tag
    end
end

local function expand_tag_list(raw_list)
    local expanded = {}
    local tag_set = {}
    for i = 1, #raw_list do
        expand_single_tag(raw_list[i], expanded, tag_set)
    end
    return expanded, tag_set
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
    -- 检测 max_attr 互环依赖（避免运行期 get_attr_current 无限递归）
    local visit = {}
    for id in pairs(out) do
        if visit[id] == nil then
            local cur = id
            while cur ~= nil do
                local st = visit[cur]
                if st == 1 then
                    util.fail("content_invalid", "abilities.attributes 检测到 max_attr 循环引用：" .. tostring(cur))
                elseif st == 2 then
                    break
                end
                visit[cur] = 1
                local next_id = out[cur].max_attr
                if next_id == nil or out[next_id] == nil then
                    break
                end
                cur = next_id
            end
            local mark = id
            while mark ~= nil and visit[mark] == 1 do
                visit[mark] = 2
                local next_id = out[mark].max_attr
                if next_id == nil or out[next_id] == nil then
                    break
                end
                mark = next_id
            end
        end
    end
    return out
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
    -- 检测 max_attr 互环依赖（避免运行期 get_attr_current 无限递归）
    local visit = {}
    for id in pairs(out) do
        if visit[id] == nil then
            local cur = id
            while cur ~= nil do
                local st = visit[cur]
                if st == 1 then
                    util.fail("content_invalid", "abilities.attributes 检测到 max_attr 循环引用：" .. tostring(cur))
                elseif st == 2 then
                    break
                end
                visit[cur] = 1
                local next_id = out[cur].max_attr
                if next_id == nil or out[next_id] == nil then
                    break
                end
                cur = next_id
            end
            local mark = id
            while mark ~= nil and visit[mark] == 1 do
                visit[mark] = 2
                local next_id = out[mark].max_attr
                if next_id == nil or out[next_id] == nil then
                    break
                end
                mark = next_id
            end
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
    -- 检测 max_attr 互环依赖（避免运行期 get_attr_current 无限递归）
    local visit = {}
    for id in pairs(out) do
        if visit[id] == nil then
            local cur = id
            while cur ~= nil do
                local st = visit[cur]
                if st == 1 then
                    util.fail("content_invalid", "abilities.attributes 检测到 max_attr 循环引用：" .. tostring(cur))
                elseif st == 2 then
                    break
                end
                visit[cur] = 1
                local next_id = out[cur].max_attr
                if next_id == nil or out[next_id] == nil then
                    break
                end
                cur = next_id
            end
            local mark = id
            while mark ~= nil and visit[mark] == 1 do
                visit[mark] = 2
                local next_id = out[mark].max_attr
                if next_id == nil or out[next_id] == nil then
                    break
                end
                mark = next_id
            end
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
        local max_charges = def.max_charges == nil and 0 or def.max_charges
        local startup_ticks = def.startup_ticks == nil and 0 or def.startup_ticks
        -- 默认 active_ticks = 0（瞬发），仅在显式配置时进入多阶段时间轴
        local active_ticks = def.active_ticks == nil and 0 or def.active_ticks
        local recovery_ticks = def.recovery_ticks == nil and 0 or def.recovery_ticks
        for _, pair in ipairs({
            { "cooldown_ticks", cooldown_ticks },
            { "max_charges", max_charges },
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

        local exec_effects = def.self_effects_on_execution
        if exec_effects == nil then
            exec_effects = def.self_effects_on_hit
        end

        local norm_tags = normalize_tag_list(def.tags, id .. ".tags")
        local _, tag_set = expand_tag_list(norm_tags)
        local owned_tags = normalize_tag_list(def.activation_owned_tags, id .. ".activation_owned_tags")
        local expanded_owned_tags = expand_tag_list(owned_tags)

        out[id] = {
            id = id,
            tags = norm_tags,
            tag_set = tag_set,
            activation_required_tags = normalize_tag_list(def.activation_required_tags, id .. ".activation_required_tags"),
            activation_blocked_tags = normalize_tag_list(def.activation_blocked_tags, id .. ".activation_blocked_tags"),
            activation_owned_tags = owned_tags,
            expanded_owned_tags = expanded_owned_tags,
            cancel_abilities_with_tags = normalize_tag_list(def.cancel_abilities_with_tags, id .. ".cancel_abilities_with_tags"),
            block_abilities_with_tags = normalize_tag_list(def.block_abilities_with_tags, id .. ".block_abilities_with_tags"),
            costs = costs,
            cooldown_ticks = cooldown_ticks,
            max_charges = max_charges,
            startup_ticks = startup_ticks,
            active_ticks = active_ticks,
            recovery_ticks = recovery_ticks,
            can_cancel_in_recovery = def.can_cancel_in_recovery ~= false,
            self_effects_on_activate = parse_effect_specs(def.self_effects_on_activate, id .. ".self_effects_on_activate"),
            self_effects_on_execution = parse_effect_specs(exec_effects, id .. ".self_effects_on_execution"),
            cue_id = util.is_nonempty_string(def.cue_id) and def.cue_id or nil,
        }
    end
    -- 检测 max_attr 互环依赖（避免运行期 get_attr_current 无限递归）
    local visit = {}
    for id in pairs(out) do
        if visit[id] == nil then
            local cur = id
            while cur ~= nil do
                local st = visit[cur]
                if st == 1 then
                    util.fail("content_invalid", "abilities.attributes 检测到 max_attr 循环引用：" .. tostring(cur))
                elseif st == 2 then
                    break
                end
                visit[cur] = 1
                local next_id = out[cur].max_attr
                if next_id == nil or out[next_id] == nil then
                    break
                end
                cur = next_id
            end
            local mark = id
            while mark ~= nil and visit[mark] == 1 do
                visit[mark] = 2
                local next_id = out[mark].max_attr
                if next_id == nil or out[next_id] == nil then
                    break
                end
                mark = next_id
            end
        end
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
    sec.loose_tag_counts = {}
    sec.owned_tag_counts = {}
    sec.cooldowns = {}
    sec.charges = {}
    sec.charge_cooldowns = {}
    for id, def in pairs(catalog) do
        if def.max_charges > 0 then
            sec.charges[id] = def.max_charges
        end
    end
    sec.active = {}

    -- 热路径复用缓冲：非重入稳态下零临时表分配，重入时回退至局部缓冲避免相互覆写
    local key_scratch = {}
    local expired_scratch = {}
    local tag_scratch = {}
    local tag_seen_scratch = {}
    local tick_depth = 0
    local cancel_depth = 0
    local tag_scratch_busy = false

    local function with_expanded_tag(tag, fn)
        local buf, seen
        local own = not tag_scratch_busy
        if own then
            tag_scratch_busy = true
            buf = tag_scratch
            seen = tag_seen_scratch
            clear_array(buf)
            for k in pairs(seen) do
                seen[k] = nil
            end
        else
            buf = {}
            seen = {}
        end
        expand_single_tag(tag, buf, seen)
        local ok, err = pcall(fn, buf)
        if own then
            tag_scratch_busy = false
        end
        if not ok then
            error(err, 0)
        end
    end

    local function data_tbl(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    local function add_loose_tag_internal(s, tag)
        if s.loose_tags[tag] == true then
            return false
        end
        s.loose_tags[tag] = true
        with_expanded_tag(tag, function(expanded)
            inc_tag_counts(s.loose_tag_counts, expanded)
        end)
        return true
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

    local function clamp_attr(s, spec, raw_val, is_current_eval)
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
        return add_loose_tag_internal(data_tbl(), tag)
    end

    function handle.remove_tag(first, second)
        local tag = arg1(first, second)
        if not util.is_nonempty_string(tag) then
            util.fail("invalid_argument", "abilities:remove_tag 需要非空 tag。")
        end
        local s = data_tbl()
        if s.loose_tags[tag] ~= true then
            return false
        end
        s.loose_tags[tag] = nil
        with_expanded_tag(tag, function(expanded)
            dec_tag_counts(s.loose_tag_counts, expanded)
        end)
        return true
    end

    function handle.has_tag(first, second)
        local tag = arg1(first, second)
        if not util.is_nonempty_string(tag) then
            util.fail("invalid_argument", "abilities:has_tag 需要非空 tag。")
        end
        local s = data_tbl()
        if (s.loose_tag_counts[tag] or 0) > 0 or (s.owned_tag_counts[tag] or 0) > 0 then
            return true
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
        local s = data_tbl()
        local def = catalog[id]
        if def ~= nil and def.max_charges > 0 then
            return s.charge_cooldowns[id] or 0
        end
        return s.cooldowns[id] or 0
    end

    function handle.charges(first, second)
        local id = arg1(first, second)
        if not util.is_nonempty_string(id) or catalog[id] == nil then
            util.fail("invalid_argument", "未知技能：" .. tostring(id))
        end
        local def = catalog[id]
        if def.max_charges <= 0 then
            return nil
        end
        return data_tbl().charges[id] or 0
    end

    function handle.restore_charges(first, second, third)
        local id, amount = arg2(first, second, third)
        if not util.is_nonempty_string(id) or catalog[id] == nil then
            util.fail("invalid_argument", "未知技能：" .. tostring(id))
        end
        if not is_finite_int(amount) or amount < 0 then
            util.fail("invalid_argument", "abilities:restore_charges amount 必须是非负整数。")
        end
        local def = catalog[id]
        if def.max_charges <= 0 then
            return nil
        end
        local s = data_tbl()
        local cur = s.charges[id] or 0
        local next_c = math.min(def.max_charges, cur + amount)
        s.charges[id] = next_c
        if next_c >= def.max_charges then
            s.charge_cooldowns[id] = nil
        end
        return next_c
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
        if def.max_charges > 0 then
            if (s.charges[id] or 0) <= 0 then
                return { ok = false, reason = "no_charges_remaining", detail = id }
            end
        elseif (s.cooldowns[id] or 0) > 0 then
            return { ok = false, reason = "cooldown_remaining", detail = id }
        end

        if next(def.tag_set) ~= nil then
            for running_id in pairs(s.active) do
                local rdef = catalog[running_id]
                if rdef ~= nil then
                    local blocks = rdef.block_abilities_with_tags
                    for i = 1, #blocks do
                        local btag = blocks[i]
                        if def.tag_set[btag] then
                            return { ok = false, reason = "blocked_by_tag", detail = btag }
                        end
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

    local function publish_cue(cue_id, ability_id, seq, trigger, target_ids)
        if cue_id ~= nil then
            session_state.publish(session, "ability_cue", {
                cue_id = cue_id,
                ability_id = ability_id,
                instance_seq = seq,
                trigger = trigger,
                target_ids = target_ids,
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
        if def ~= nil then
            dec_tag_counts(s.owned_tag_counts, def.expanded_owned_tags)
        end
        session_state.publish(session, "ability_ended", {
            ability_id = id,
            instance_seq = inst.seq,
            was_canceled = true,
        })
        return true
    end

    local function cancel_by_tag_list(tag_list)
        local s = data_tbl()
        if next(s.active) == nil or #tag_list == 0 then
            return 0
        end
        local reentrant = (cancel_depth > 0 or tick_depth > 0)
        cancel_depth = cancel_depth + 1
        local keys = reentrant and {} or key_scratch
        clear_array(keys)
        for aid in pairs(s.active) do
            keys[#keys + 1] = aid
        end
        if #keys > 1 then
            table.sort(keys)
        end
        local count = 0
        local ok, err = pcall(function()
            for i = 1, #keys do
                local aid = keys[i]
                local def = catalog[aid]
                if def ~= nil and next(def.tag_set) ~= nil then
                    local hit = false
                    for j = 1, #tag_list do
                        if def.tag_set[tag_list[j]] then
                            hit = true
                            break
                        end
                    end
                    if hit and handle.cancel(aid) then
                        count = count + 1
                    end
                end
            end
        end)
        cancel_depth = cancel_depth - 1
        if not ok then
            error(err, 0)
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

    local function emit_execution_window(def, inst)
        session_state.publish(session, "ability_execution_window", {
            ability_id = def.id,
            instance_seq = inst.seq,
            active_ticks = def.active_ticks,
            target_ids = inst.target_ids,
            cue_id = def.cue_id,
        })
        publish_cue(def.cue_id, def.id, inst.seq, "execution_window", inst.target_ids)
    end

    function handle.activate(first, second, third)
        local id, raw_targets = arg2(first, second, third)
        if raw_targets ~= nil and not util.is_array(raw_targets) then
            util.fail("invalid_argument", "abilities:activate target_ids 必须是数组或 nil。")
        end
        local check = handle.can_activate(id)
        if not check.ok then
            return check
        end
        local s = data_tbl()
        local def = catalog[id]
        local targets = raw_targets ~= nil and util.deepcopy(raw_targets) or {}

        if #def.cancel_abilities_with_tags > 0 then
            cancel_by_tag_list(def.cancel_abilities_with_tags)
            check = handle.can_activate(id)
            if not check.ok then
                return check
            end
        end
        for _, cost in ipairs(def.costs) do
            handle.modify_attr_base(cost.attr, -cost.amount)
        end
        if def.max_charges > 0 then
            s.charges[id] = (s.charges[id] or 0) - 1
            if def.cooldown_ticks > 0 and s.charge_cooldowns[id] == nil then
                s.charge_cooldowns[id] = def.cooldown_ticks
            end
        elseif def.cooldown_ticks > 0 then
            s.cooldowns[id] = def.cooldown_ticks
        end

        local seq = s.next_seq
        s.next_seq = seq + 1
        apply_effects(def.self_effects_on_activate)

        if def.startup_ticks == 0 and def.active_ticks == 0 and def.recovery_ticks == 0 then
            apply_effects(def.self_effects_on_execution)
            session_state.publish(session, "ability_activated", {
                ability_id = id, instance_seq = seq, is_instant = true, initial_phase = "active", target_ids = targets, cue_id = def.cue_id,
            })
            publish_cue(def.cue_id, id, seq, "instant", targets)
            session_state.publish(session, "ability_execution_confirmed", {
                ability_id = id, instance_seq = seq, target_ids = targets,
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

        local inst = { seq = seq, phase = phase, remaining_phase_ticks = ticks, elapsed_ticks = 0, target_ids = targets }
        local prev = s.active[id]
        if prev ~= nil then
            local prev_def = catalog[id]
            if prev_def ~= nil then
                dec_tag_counts(s.owned_tag_counts, prev_def.expanded_owned_tags)
            end
        end
        s.active[id] = inst
        inc_tag_counts(s.owned_tag_counts, def.expanded_owned_tags)
        session_state.publish(session, "ability_activated", {
            ability_id = id, instance_seq = seq, is_instant = false, initial_phase = phase, target_ids = targets, cue_id = def.cue_id,
        })
        publish_cue(def.cue_id, id, seq, "activate", targets)
        if phase == "active" then
            emit_execution_window(def, inst)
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
                emit_execution_window(def, inst)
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
        if next(s.cooldowns) == nil and next(s.charge_cooldowns) == nil and next(s.active) == nil then
            return 0
        end

        local completed = 0
        local reentrant = (tick_depth > 0 or cancel_depth > 0)
        tick_depth = tick_depth + 1
        local ok, err = pcall(function()
            local expired = reentrant and {} or expired_scratch
            if next(s.cooldowns) ~= nil then
                clear_array(expired)
                for id, rem in pairs(s.cooldowns) do
                    local n = rem - dt
                    if n <= 0 then
                        expired[#expired + 1] = id
                    else
                        s.cooldowns[id] = n
                    end
                end
                for i = 1, #expired do
                    s.cooldowns[expired[i]] = nil
                end
            end

            if next(s.charge_cooldowns) ~= nil then
                clear_array(expired)
                for id, rem_cd in pairs(s.charge_cooldowns) do
                    local def = catalog[id]
                    local cur_c = s.charges[id] or 0
                    if def == nil or def.cooldown_ticks <= 0 or cur_c >= def.max_charges then
                        expired[#expired + 1] = id
                    else
                        local rem = dt
                        local cur_cd = rem_cd
                        while rem > 0 and cur_c < def.max_charges do
                            if rem < cur_cd then
                                cur_cd = cur_cd - rem
                                rem = 0
                            else
                                rem = rem - cur_cd
                                cur_c = cur_c + 1
                                cur_cd = (cur_c < def.max_charges) and def.cooldown_ticks or 0
                            end
                        end
                        s.charges[id] = cur_c
                        if cur_c >= def.max_charges or cur_cd <= 0 then
                            expired[#expired + 1] = id
                        else
                            s.charge_cooldowns[id] = cur_cd
                        end
                    end
                end
                for i = 1, #expired do
                    s.charge_cooldowns[expired[i]] = nil
                end
            end

            if next(s.active) == nil then
                return
            end

            local keys = reentrant and {} or key_scratch
            clear_array(keys)
            for aid in pairs(s.active) do
                keys[#keys + 1] = aid
            end
            if #keys > 1 then
                table.sort(keys)
            end

            for i = 1, #keys do
                local aid = keys[i]
                local inst = s.active[aid]
                local def = catalog[aid]
                if inst ~= nil and def ~= nil then
                    local rem_dt = dt
                    while rem_dt > 0 do
                        if s.active[aid] ~= inst then
                            break
                        end
                        local step = math.min(rem_dt, inst.remaining_phase_ticks)
                        inst.remaining_phase_ticks = inst.remaining_phase_ticks - step
                        inst.elapsed_ticks = inst.elapsed_ticks + step
                        rem_dt = rem_dt - step
                        if inst.remaining_phase_ticks > 0 then
                            break
                        end
                        if not next_phase(def, inst) then
                            if s.active[aid] == inst then
                                s.active[aid] = nil
                                dec_tag_counts(s.owned_tag_counts, def.expanded_owned_tags)
                                completed = completed + 1
                                session_state.publish(session, "ability_ended", {
                                    ability_id = aid, instance_seq = inst.seq, was_canceled = false,
                                })
                            end
                            break
                        end
                    end
                end
            end
        end)
        tick_depth = tick_depth - 1
        if not ok then
            error(err, 0)
        end
        return completed
    end

    function handle.confirm_execution(first, second, third)
        local id, target_ids = arg2(first, second, third)
        if not util.is_nonempty_string(id) or catalog[id] == nil then
            util.fail("invalid_argument", "未知技能：" .. tostring(id))
        end
        if target_ids ~= nil and not util.is_array(target_ids) then
            util.fail("invalid_argument", "confirm_execution target_ids 必须是数组或 nil。")
        end
        local def = catalog[id]
        local inst = data_tbl().active[id]
        local seq = inst and inst.seq or 0
        local eff_targets = target_ids ~= nil and util.deepcopy(target_ids)
            or (inst ~= nil and util.deepcopy(inst.target_ids) or {})
        apply_effects(def.self_effects_on_execution)
        session_state.publish(session, "ability_execution_confirmed", {
            ability_id = id,
            instance_seq = seq,
            target_ids = eff_targets,
        })
        publish_cue(def.cue_id, id, seq, "execution_confirmed", eff_targets)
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
            charges = util.deepcopy(s.charges),
            charge_cooldowns = util.deepcopy(s.charge_cooldowns),
            active = util.deepcopy(s.active),
        }
    end

    local VALID_SAVE_KEYS = {
        next_seq = true,
        attr_bases = true,
        loose_tags = true,
        cooldowns = true,
        charges = true,
        charge_cooldowns = true,
        active = true,
    }

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) then
            return "abilities 存档 data 必须是表。"
        end
        for k in pairs(data) do
            if not VALID_SAVE_KEYS[k] then
                return "abilities 存档含未知键：" .. tostring(k)
            end
        end
        if not is_finite_int(data.next_seq) or data.next_seq < 1 then
            return "abilities.next_seq 非法。"
        end
        if not util.is_table(data.attr_bases) or not util.is_array(data.loose_tags)
            or not util.is_table(data.cooldowns) or not util.is_table(data.active) then
            return "abilities 存档缺少必需字段。"
        end
        for k, v in pairs(data.attr_bases) do
            if not util.is_nonempty_string(k) or not is_finite(v) then
                return "abilities.attr_bases 条目非法：" .. tostring(k)
            end
        end
        for i, t in ipairs(data.loose_tags) do
            if not util.is_nonempty_string(t) then
                return string.format("abilities.loose_tags[%d] 必须是非空字符串。", i)
            end
        end
        for aid, rem in pairs(data.cooldowns) do
            if not util.is_nonempty_string(aid) or not is_finite_int(rem) or rem < 0 then
                return "abilities.cooldowns 条目非法：" .. tostring(aid)
            end
        end
        if data.charges ~= nil then
            if not util.is_table(data.charges) then
                return "abilities.charges 必须是表。"
            end
            for aid, cnt in pairs(data.charges) do
                if not util.is_nonempty_string(aid) or not is_finite_int(cnt) or cnt < 0 then
                    return "abilities.charges 条目非法：" .. tostring(aid)
                end
            end
        end
        if data.charge_cooldowns ~= nil then
            if not util.is_table(data.charge_cooldowns) then
                return "abilities.charge_cooldowns 必须是表。"
            end
            for aid, rcd in pairs(data.charge_cooldowns) do
                if not util.is_nonempty_string(aid) or not is_finite_int(rcd) or rcd < 0 then
                    return "abilities.charge_cooldowns 条目非法：" .. tostring(aid)
                end
            end
        end
        for aid, inst in pairs(data.active) do
            if not util.is_nonempty_string(aid) or not util.is_table(inst) then
                return "abilities.active 条目非法：" .. tostring(aid)
            end
            if not is_finite_int(inst.seq) or inst.seq < 1 then
                return "abilities.active[" .. aid .. "].seq 非法。"
            end
            if inst.phase ~= "startup" and inst.phase ~= "active" and inst.phase ~= "recovery" then
                return "abilities.active[" .. aid .. "].phase 非法。"
            end
            if not is_finite_int(inst.remaining_phase_ticks) or inst.remaining_phase_ticks < 1 then
                return "abilities.active[" .. aid .. "].remaining_phase_ticks 非法。"
            end
            if inst.elapsed_ticks ~= nil and (not is_finite_int(inst.elapsed_ticks) or inst.elapsed_ticks < 0) then
                return "abilities.active[" .. aid .. "].elapsed_ticks 非法。"
            end
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        util.expect(util.is_table(st) and util.is_table(data), "abilities load_data 需要表参数。")
        local err = handle.validate(data)
        if err ~= nil then
            util.fail("save_invalid", err)
        end
        local s = data_tbl(st)
        for k in pairs(s) do s[k] = nil end
        s.attr_bases = {}
        for id, spec in pairs(attr_specs) do
            local loaded_v = data.attr_bases[id]
            s.attr_bases[id] = is_finite(loaded_v) and loaded_v or spec.base
        end
        for id, spec in pairs(attr_specs) do
            s.attr_bases[id] = clamp_attr(s, spec, s.attr_bases[id], false)
        end
        s.loose_tags = {}
        s.loose_tag_counts = {}
        for _, t in ipairs(data.loose_tags) do
            if util.is_nonempty_string(t) then
                add_loose_tag_internal(s, t)
            end
        end
        s.cooldowns = {}
        for aid, rem in pairs(data.cooldowns) do
            local def = catalog[aid]
            if def ~= nil and def.max_charges == 0 and is_finite_int(rem) and rem > 0 then
                s.cooldowns[aid] = rem
            end
        end
        s.charges = {}
        s.charge_cooldowns = {}
        for aid, def in pairs(catalog) do
            if def.max_charges > 0 then
                local loaded_c = type(data.charges) == "table" and data.charges[aid] or def.max_charges
                if not is_finite_int(loaded_c) then loaded_c = def.max_charges end
                if loaded_c < 0 then loaded_c = 0 end
                if loaded_c > def.max_charges then loaded_c = def.max_charges end
                s.charges[aid] = loaded_c
                local loaded_rcd = type(data.charge_cooldowns) == "table" and data.charge_cooldowns[aid] or nil
                if loaded_c < def.max_charges and def.cooldown_ticks > 0 then
                    if is_finite_int(loaded_rcd) and loaded_rcd > 0 then
                        s.charge_cooldowns[aid] = math.min(loaded_rcd, def.cooldown_ticks)
                    else
                        s.charge_cooldowns[aid] = def.cooldown_ticks
                    end
                end
            end
        end
        s.active = {}
        s.owned_tag_counts = {}
        local max_seq = 0
        for aid, inst in pairs(data.active) do
            local def = catalog[aid]
            if def ~= nil and util.is_table(inst) and is_finite_int(inst.remaining_phase_ticks) and inst.remaining_phase_ticks > 0 then
                s.active[aid] = util.deepcopy(inst)
                inc_tag_counts(s.owned_tag_counts, def.expanded_owned_tags)
                if is_finite_int(inst.seq) and inst.seq > max_seq then
                    max_seq = inst.seq
                end
            end
        end
        s.next_seq = math.max(data.next_seq, max_seq + 1)
    end

    session_state.on_event(session, function(event, p)
        if event == "status_effect_periodic" and type(p) == "table" and p.attr ~= nil and attr_specs[p.attr] ~= nil then
            local before = handle.get_attr_base(p.attr)
            local next_v = handle.modify_attr_base(p.attr, p.delta)
            session_state.publish(session, "ability_periodic_applied", {
                effect_id = p.effect_id,
                attr = p.attr,
                applied_delta = next_v - before,
                new_base = next_v,
                stacks = p.stacks,
            })
        end
    end)

    return handle
end

return M
