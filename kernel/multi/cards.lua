-- kernel/multi/cards.lua -- 跨品类通用确定性牌堆/手牌/弃牌/消耗管理能力（覆盖棋牌、DBG 肉鸽、卡牌战棋）。
-- require 白名单：{ kernel.util, kernel.multi.session_state }。
-- 零全局 math.random 依赖：优先消费注入的 random.next_int(min, max) 端口，缺省使用内置确定性 LCG。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "cards"
local ZONES = { "draw", "hand", "discard", "exhaust" }
local ZONE_SET = { draw = true, hand = true, discard = true, exhaust = true }
local MAX_SAFE_INT = 9007199254740991
local DEF_OPT_KEYS = { max_hand_size = true, auto_reshuffle = true, random = true, seed = true, deck = true }

local M = {}

local function is_finite_int(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
        and math.floor(n) == n and math.abs(n) <= MAX_SAFE_INT
end

-- 纯 Lua 5.1..5.5 / LuaJIT 确定性 LCG（模 2^31，乘数 1103515245 在 2^53 double 精度内无溢出）。
local function next_lcg(state)
    local nxt = (state * 1103515245 + 12345) % 2147483648
    return nxt
end

local function normalize_opts(options)
    if options ~= nil and type(options) ~= "table" then
        util.fail("invalid_argument", "cards.def 需要 options 表或 nil。")
    end
    local opts = options or {}
    for k in pairs(opts) do
        if not DEF_OPT_KEYS[k] then
            util.fail("invalid_argument", "cards.def 含未知键：" .. tostring(k))
        end
    end
    local max_hand = opts.max_hand_size
    if max_hand ~= nil and (not is_finite_int(max_hand) or max_hand < 1) then
        util.fail("invalid_argument", "cards.def max_hand_size 必须是 >=1 的整数或 nil。")
    end
    local auto_reshuffle = opts.auto_reshuffle ~= false
    local seed = opts.seed == nil and 1 or opts.seed
    if not is_finite_int(seed) or seed < 0 then
        util.fail("invalid_argument", "cards.def seed 必须是非负整数。")
    end
    local rng = opts.random
    if rng ~= nil and (type(rng) ~= "table" or type(rng.next_int) ~= "function") then
        util.fail("invalid_argument", "cards.def random 端口需要含 next_int(min, max) 的表。")
    end
    local deck = {}
    if opts.deck ~= nil then
        if not util.is_array(opts.deck) then
            util.fail("content_invalid", "cards.deck 必须是数组。")
        end
        for i, item in ipairs(opts.deck) do
            if util.is_nonempty_string(item) then
                deck[i] = { def_id = item }
            elseif util.is_table(item) and util.is_nonempty_string(item.def_id) then
                deck[i] = { def_id = item.def_id, meta = item.meta ~= nil and util.deepcopy(item.meta) or nil }
            else
                util.fail("content_invalid", string.format("cards.deck[%d] 需要非空字符串或 {def_id, meta}。", i))
            end
        end
    end
    return {
        max_hand_size = max_hand,
        auto_reshuffle = auto_reshuffle,
        seed = seed % 2147483648,
        random = rng,
        deck = deck,
    }
end

local function clone_card(c)
    return {
        id = c.id,
        def_id = c.def_id,
        meta = c.meta ~= nil and util.deepcopy(c.meta) or nil,
    }
end

local function find_in_zones(s, card_id)
    for zi = 1, #ZONES do
        local z = ZONES[zi]
        local arr = s.zones[z]
        for i = 1, #arr do
            if arr[i].id == card_id then
                return z, i, arr[i]
            end
        end
    end
    return nil, nil, nil
end

local function setup(ctx, opts)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "cards setup 需要 ctx.state。")
    local session = ctx.state
    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end
    sec.next_id = 1
    sec.rng_state = opts.seed
    sec.zones = { draw = {}, hand = {}, discard = {}, exhaust = {} }

    local content_deck = nil
    if type(ctx.content) == "table" and ctx.content.cards ~= nil then
        local c = ctx.content.cards
        if type(c) ~= "table" then
            util.fail("content_invalid", "content.cards 必须是表。")
        end
        if c.deck ~= nil then
            if not util.is_array(c.deck) then
                util.fail("content_invalid", "content.cards.deck 必须是数组。")
            end
            content_deck = {}
            for i, item in ipairs(c.deck) do
                if util.is_nonempty_string(item) then
                    content_deck[i] = { def_id = item }
                elseif util.is_table(item) and util.is_nonempty_string(item.def_id) then
                    content_deck[i] = { def_id = item.def_id, meta = item.meta ~= nil and util.deepcopy(item.meta) or nil }
                else
                    util.fail("content_invalid", string.format("content.cards.deck[%d] 非法。", i))
                end
            end
        end
    end

    local initial_deck = content_deck or opts.deck
    for i = 1, #initial_deck do
        local spec = initial_deck[i]
        local cid = sec.next_id
        sec.next_id = cid + 1
        sec.zones.draw[#sec.zones.draw + 1] = {
            id = cid,
            def_id = spec.def_id,
            meta = spec.meta ~= nil and util.deepcopy(spec.meta) or nil,
        }
    end

    local function data_tbl(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    -- 返回 [min_inc, max_exc) 内整数，兼容外部 random 端口或内置确定性 LCG。
    local function rand_int(s, min_inc, max_exc)
        if max_exc <= min_inc then
            return min_inc
        end
        if opts.random ~= nil then
            local v = opts.random.next_int(min_inc, max_exc)
            if not is_finite_int(v) or v < min_inc or v >= max_exc then
                util.fail("invalid_argument", "cards random.next_int 返回越界值：" .. tostring(v))
            end
            return v
        end
        s.rng_state = next_lcg(s.rng_state)
        local span = max_exc - min_inc
        return min_inc + (s.rng_state % span)
    end

    local function check_zone(zone)
        if not ZONE_SET[zone] then
            util.fail("invalid_argument", "cards 未知区域：" .. tostring(zone))
        end
    end

    local handle = {}
    local function arg1(a, b) if a == handle then return b end return a end
    local function arg2(a, b, c) if a == handle then return b, c end return a, b end
    local function arg3(a, b, c, d) if a == handle then return b, c, d end return a, b, c end

    function handle.add_card(first, second, third, fourth)
        local def_id, zone, meta = arg3(first, second, third, fourth)
        if not util.is_nonempty_string(def_id) then
            util.fail("invalid_argument", "cards:add_card 需要非空字符串 def_id。")
        end
        local z = zone == nil and "draw" or zone
        check_zone(z)
        local s = data_tbl()
        local cid = s.next_id
        s.next_id = cid + 1
        local card = { id = cid, def_id = def_id, meta = meta ~= nil and util.deepcopy(meta) or nil }
        s.zones[z][#s.zones[z] + 1] = card
        session_state.publish(session, "cards_added", { card = clone_card(card), zone = z })
        return cid
    end

    function handle.remove_card(first, second)
        local card_id = arg1(first, second)
        local s = data_tbl()
        local z, idx, card = find_in_zones(s, card_id)
        if z == nil then
            return false
        end
        table.remove(s.zones[z], idx)
        session_state.publish(session, "cards_removed", { card = clone_card(card), zone = z })
        return true
    end

    function handle.shuffle(first, second)
        local zone = arg1(first, second)
        local z = zone == nil and "draw" or zone
        check_zone(z)
        local s = data_tbl()
        local arr = s.zones[z]
        for i = #arr, 2, -1 do
            local j = rand_int(s, 1, i + 1)
            arr[i], arr[j] = arr[j], arr[i]
        end
        session_state.publish(session, "cards_shuffled", { zone = z, count = #arr })
        return #arr
    end

    function handle.draw(first, second, third)
        local count, draw_opts = arg2(first, second, third)
        local n = count == nil and 1 or count
        if not is_finite_int(n) or n < 0 then
            util.fail("invalid_argument", "cards:draw count 必须是非负整数。")
        end
        local auto_reshuffle = opts.auto_reshuffle
        if type(draw_opts) == "table" and draw_opts.auto_reshuffle ~= nil then
            auto_reshuffle = draw_opts.auto_reshuffle == true
        end
        local s = data_tbl()
        local draw_pile = s.zones.draw
        local hand = s.zones.hand
        local discard = s.zones.discard
        local drawn = {}

        for _ = 1, n do
            if opts.max_hand_size ~= nil and #hand >= opts.max_hand_size then
                break
            end
            if #draw_pile == 0 then
                if auto_reshuffle and #discard > 0 then
                    for i = 1, #discard do
                        draw_pile[#draw_pile + 1] = discard[i]
                        discard[i] = nil
                    end
                    handle.shuffle("draw")
                else
                    break
                end
            end
            local card = table.remove(draw_pile)
            hand[#hand + 1] = card
            drawn[#drawn + 1] = clone_card(card)
        end

        if #drawn > 0 then
            session_state.publish(session, "cards_drawn", { cards = util.deepcopy(drawn), count = #drawn })
        end
        return drawn
    end

    function handle.move(first, second, third)
        local card_id, target_zone = arg2(first, second, third)
        check_zone(target_zone)
        local s = data_tbl()
        local from_z, idx, card = find_in_zones(s, card_id)
        if from_z == nil then
            return false
        end
        if from_z == target_zone then
            return true
        end
        table.remove(s.zones[from_z], idx)
        s.zones[target_zone][#s.zones[target_zone] + 1] = card
        session_state.publish(session, "card_moved", {
            card = clone_card(card),
            from_zone = from_z,
            to_zone = target_zone,
        })
        return true
    end

    function handle.play(first, second, third)
        local card_id, target_zone = arg2(first, second, third)
        local dest = target_zone == nil and "discard" or target_zone
        if dest ~= "discard" and dest ~= "exhaust" then
            util.fail("invalid_argument", "cards:play target_zone 仅支持 'discard' 或 'exhaust'。")
        end
        local s = data_tbl()
        local from_z, idx, card = find_in_zones(s, card_id)
        if from_z ~= "hand" then
            return false
        end
        table.remove(s.zones.hand, idx)
        s.zones[dest][#s.zones[dest] + 1] = card
        session_state.publish(session, "card_moved", {
            card = clone_card(card),
            from_zone = "hand",
            to_zone = dest,
        })
        return true
    end

    function handle.discard_hand()
        local s = data_tbl()
        local hand = s.zones.hand
        local discard = s.zones.discard
        local count = #hand
        for i = 1, count do
            discard[#discard + 1] = hand[i]
            hand[i] = nil
        end
        if count > 0 then
            session_state.publish(session, "hand_discarded", { count = count })
        end
        return count
    end

    function handle.peek(first, second, third)
        local zone, n = arg2(first, second, third)
        check_zone(zone)
        local count = n == nil and 1 or n
        if not is_finite_int(count) or count < 0 then
            util.fail("invalid_argument", "cards:peek count 必须是非负整数。")
        end
        local arr = data_tbl().zones[zone]
        local out = {}
        local lim = math.min(count, #arr)
        for i = 0, lim - 1 do
            out[#out + 1] = clone_card(arr[#arr - i])
        end
        return out
    end

    function handle.zone_cards(first, second)
        local zone = arg1(first, second)
        check_zone(zone)
        local arr = data_tbl().zones[zone]
        local out = {}
        for i = 1, #arr do
            out[i] = clone_card(arr[i])
        end
        return out
    end

    function handle.zone_count(first, second)
        local zone = arg1(first, second)
        check_zone(zone)
        return #data_tbl().zones[zone]
    end

    function handle.counts()
        local z = data_tbl().zones
        return { draw = #z.draw, hand = #z.hand, discard = #z.discard, exhaust = #z.exhaust }
    end

    function handle.find(first, second)
        local card_id = arg1(first, second)
        local z, _, card = find_in_zones(data_tbl(), card_id)
        if z == nil then
            return nil, nil
        end
        return clone_card(card), z
    end

    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        local s = data_tbl(st)
        return {
            next_id = s.next_id,
            rng_state = s.rng_state,
            zones = util.deepcopy(s.zones),
        }
    end

    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return "cards 存档 data 必须是表。"
        end
        for k in pairs(data) do
            if k ~= "next_id" and k ~= "rng_state" and k ~= "zones" then
                return "cards 存档含未知键：" .. tostring(k)
            end
        end
        if not is_finite_int(data.next_id) or data.next_id < 1 then
            return "cards.next_id 非法。"
        end
        if not is_finite_int(data.rng_state) or data.rng_state < 0 then
            return "cards.rng_state 非法。"
        end
        if not util.is_table(data.zones) then
            return "cards.zones 必须是表。"
        end
        for zk in pairs(data.zones) do
            if not ZONE_SET[zk] then
                return "cards.zones 含未知区域：" .. tostring(zk)
            end
        end
        local seen_ids = {}
        for zi = 1, #ZONES do
            local z = ZONES[zi]
            local arr = data.zones[z]
            if not util.is_array(arr) then
                return "cards.zones." .. z .. " 必须是数组。"
            end
            for i = 1, #arr do
                local item = arr[i]
                if not util.is_table(item) or not is_finite_int(item.id) or item.id < 1
                    or not util.is_nonempty_string(item.def_id) then
                    return string.format("cards.zones.%s[%d] 字段非法。", z, i)
                end
                if seen_ids[item.id] then
                    return string.format("cards 存在重复卡牌 id：%d。", item.id)
                end
                seen_ids[item.id] = true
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
        s.next_id = data.next_id
        s.rng_state = data.rng_state % 2147483648
        s.zones = { draw = {}, hand = {}, discard = {}, exhaust = {} }
        local max_id = 0
        for zi = 1, #ZONES do
            local z = ZONES[zi]
            local arr = data.zones[z]
            for i = 1, #arr do
                local c = clone_card(arr[i])
                s.zones[z][i] = c
                if c.id > max_id then max_id = c.id end
            end
        end
        if s.next_id <= max_id then
            s.next_id = max_id + 1
        end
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
