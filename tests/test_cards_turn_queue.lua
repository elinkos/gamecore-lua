-- tests/test_cards_turn_queue.lua -- 牌堆/回合队列模块与 runtime 按需懒加载/零顶层旧内核引用验证。

local H = require("tests.helpers")

local source_info = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source_info:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT_DIR = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."

local function read_source(rel_path)
    if type(READER) == "table" and type(READER.read) == "function" then
        return READER.read(rel_path)
    end
    local f = io.open(ROOT_DIR .. "/" .. rel_path, "r")
    if not f then error("读取源码失败: " .. rel_path) end
    local txt = f:read("*a")
    f:close()
    return txt
end

local function assert_whitelist(rel_path, whitelist)
    local src = read_source(rel_path)
    for mod in src:gmatch('require%(%s*"([%w%._]+)"%s*%)') do
        local ok = false
        for _, a in ipairs(whitelist) do
            if mod == a then ok = true; break end
        end
        H.truthy(ok, rel_path .. " 越界 require: " .. mod)
    end
    for _, banned in ipairs({ "loadstring", "dofile", "io.", "os.", "sys.", "love.", "debug." }) do
        H.falsy(src:find(banned, 1, true) ~= nil, rel_path .. " 禁止访问: " .. banned)
    end
end

H.test("[cards & turn_queue] 静态隔离守卫与 runtime 零顶层旧内核耦合", function()
    assert_whitelist("kernel/multi/cards.lua", { "kernel.util", "kernel.multi.session_state" })
    assert_whitelist("kernel/multi/turn_queue.lua", { "kernel.util", "kernel.multi.session_state" })

    -- kernel/multi/* 不得再引用旧顶层 kernel.calendar / kernel.expr（已迁移至 kernel.common.*）
    for _, rel in ipairs({
        "kernel/multi/clock.lua",
        "kernel/multi/map_clock.lua",
        "kernel/multi/mud_clock.lua",
        "kernel/multi/story.lua",
        "kernel/multi/story_content.lua",
        "kernel/multi/resources/expression.lua",
    }) do
        local src = read_source(rel)
        H.falsy(src:find('require%("kernel%.calendar"%)') ~= nil, rel .. " 不得再引用 kernel.calendar")
        H.falsy(src:find('require%("kernel%.expr"%)') ~= nil, rel .. " 不得再引用 kernel.expr")
    end

    -- 验证 runtime.lua 按需懒加载：仅开启 cards + turn_queue 时不得加载 story / mud / map / battle
    for _, k in ipairs({
        "kernel.multi.story", "kernel.multi.mud", "kernel.multi.map", "kernel.multi.battle",
        "kernel.multi.cards", "kernel.multi.turn_queue",
    }) do
        package.loaded[k] = nil
    end

    local headless = require("adapters.headless.adapter")
    local rt = headless.new_runtime({
        content = { game_config = { version = 1, gameId = "lazy_card_check" } },
        enable = {
            cards = { seed = 11, deck = { "strike", "defend" } },
            turn_queue = { phases = { "draw", "main", "end" }, default_max_ap = 3 },
        },
    })
    rt:new_game()
    H.truthy(package.loaded["kernel.multi.cards"] ~= nil)
    H.truthy(package.loaded["kernel.multi.turn_queue"] ~= nil)
    H.eq(nil, package.loaded["kernel.multi.story"], "未启用 story 不得加载")
    H.eq(nil, package.loaded["kernel.multi.mud"], "未启用 mud 不得加载")
    H.eq(nil, package.loaded["kernel.multi.map"], "未启用 map 不得加载")
    H.eq(nil, package.loaded["kernel.multi.battle"], "未启用 battle 不得加载")
end)

H.test("[cards & turn_queue] 确定性洗抽打弃、自动重洗、先攻阶段轮转与存读恢复", function()
    local headless = require("adapters.headless.adapter")
    local rt = headless.new_runtime({
        content = {
            game_config = { version = 1, gameId = "card_slice_1" },
            cards = { deck = { "strike", "strike", "defend", "spark" } },
        },
        enable_cards = true,
        cards = { seed = 42, max_hand_size = 3, auto_reshuffle = true },
        enable_turn_queue = true,
        turn_queue = { phases = { "draw", "main", "end" }, default_max_ap = 3 },
    })
    rt:new_game()
    local cards = rt:capability("cards")
    local tq = rt:capability("turn_queue")

    -- 相同 seed 两次洗牌结果严格确定性一致
    cards:shuffle("draw")
    local order1 = cards:zone_cards("draw")
    local rt2 = headless.new_runtime({
        content = {
            game_config = { version = 1, gameId = "card_slice_1" },
            cards = { deck = { "strike", "strike", "defend", "spark" } },
        },
        enable_cards = true,
        cards = { seed = 42, max_hand_size = 3, auto_reshuffle = true },
    })
    rt2:new_game()
    local c2 = rt2:capability("cards")
    c2:shuffle("draw")
    local order2 = c2:zone_cards("draw")
    for i = 1, #order1 do
        H.eq(order1[i].def_id, order2[i].def_id)
    end

    -- 抽牌受 max_hand_size 限制
    local drawn = cards:draw(5)
    H.eq(3, #drawn)
    H.eq(1, cards:zone_count("draw"))
    H.eq(3, cards:zone_count("hand"))

    H.truthy(cards:play(drawn[1].id, "discard"))
    H.truthy(cards:play(drawn[2].id, "exhaust"))
    H.falsy(cards:play(drawn[1].id, "discard"), "不在手牌中不得重复打出")

    -- 回合与行动点
    tq:add_actor("enemy", { initiative = 5, max_ap = 2 })
    tq:add_actor("hero", { initiative = 10, max_ap = 3 })
    local started = tq:start()
    H.eq("hero", started.actor_id)
    H.eq("draw", started.phase)
    H.eq(1, tq:round())
    H.falsy(tq:advance_phase().ended_turn)
    H.eq("main", tq:current_phase())
    H.truthy(tq:spend_ap(2).ok)
    H.eq(1, tq:ap())
    H.falsy(tq:spend_ap(2).ok)

    -- JSON 存读往返
    rt:save("card_slot")
    local restored = rt:load("card_slot")
    local rc = restored:capability("cards")
    local rtq = restored:capability("turn_queue")
    H.eq(1, rc:zone_count("hand"))
    H.eq(1, rc:zone_count("discard"))
    H.eq(1, rc:zone_count("exhaust"))
    H.eq(1, rc:zone_count("draw"))
    H.eq("hero", rtq:current_actor())
    H.eq(1, rtq:ap())

    -- 抽空牌库触发自动重洗弃牌堆
    H.eq(2, #rc:draw(2))
    H.eq(0, rc:zone_count("discard"))
    H.eq(3, rc:zone_count("hand"))

    -- 结束 hero 回合 (main -> end -> enemy) -> round 2 hero (AP 恢复 3)
    H.falsy(rtq:advance_phase().ended_turn)
    H.eq("end", rtq:current_phase())
    H.truthy(rtq:advance_phase().ended_turn)
    H.eq("enemy", rtq:current_actor())
    H.eq(2, rtq:ap())
    rtq:end_turn()
    H.eq(2, rtq:round())
    H.eq("hero", rtq:current_actor())
    H.eq(3, rtq:ap())
end)
