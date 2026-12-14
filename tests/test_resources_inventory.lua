-- tests/test_resources_inventory.lua -- R2 独占单测：kernel/multi/resources/inventory.lua。
-- 依据：合同 lua-rpg/.zcode/resources-contract.md（R2 评审修订 2026-11-22）
--   §3.1 def 工厂 / §3.2 切片 / §3.4 handle 冻结 API / §3.6 存档 / §2.10 查询严格性 /
--   §4②-⑤ 单测硬约束。
-- 独立运行（§4③，不接入 run_tests.lua）：package.path 前置与 run_tests.lua:12 同法，
--   python -I scripts/run_tests.py 之外可单独：lua tests/test_resources_inventory.lua
--   （或经 lupa lua51 dofile 本文件；文件尾退出码守卫见下）。
-- 只测本任务模块 inventory（§4②）：会话装配/事件/存档/恢复须经底座（kernel/multi），
--   不 require 其他资源模块源码或其单测（跨模块语义归集成 tests/test_resources.lua）。
-- 不重置 tests/helpers.lua 共享统计（H.results 归 runner，本文件只增不 Reset）。
-- §4④ 隔离断言采用 test_multi_game_integration.lua 先例的"清缓存 → 重新加载 → 断言"法：
--   run_tests.lua 同状态串行 dofile，既有 legacy 测试可能已把被禁模块载入 package.loaded；
--   先移除 legacy 十键与本模块/底座键再 require，断言被禁键全程为 nil——该断言只可能因
--   本模块自身 require 链拉起 legacy 而失败（真独立、非外包一层）。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local inventory = require("kernel.multi.resources.inventory")

H.current_file = "tests/test_resources_inventory.lua" -- 文件级标注（runner 同值，幂等）

------------------------------------------------------------------
-- 探针与fixture
------------------------------------------------------------------

local MAX_SAFE = 9007199254740991 -- 2^53-1（§2.3）

local TEST_CONTENT = {
    inventory = {
        items = {
            herb = { name = "Herb", stack_limit = 10 },
            ore = { name = "Ore" }, -- 无 stack_limit 键 → nil = 无上限
            gem = { name = "Gem", stack_limit = 1 },
        },
    },
}

-- §4① legacy 十模块确切键名（package.loaded 键 = require 名）。
local LEGACY_KEYS = {
    "kernel.init", "kernel.state", "kernel.content_loader", "kernel.save_service",
    "kernel.mud_engine", "kernel.mud_conditions", "kernel.story_engine",
    "kernel.story_predicates", "kernel.clock", "kernel.time_keys",
}

local function new_session(content, listeners)
    return multi.new_game({
        game_id = "inventory-standalone",
        capabilities = { inventory.def() },
        content = content,
        listeners = listeners,
    })
end

local function recorder()
    local events = {}
    return events, function(event, payload)
        events[#events + 1] = { event = event, payload = payload }
    end
end

-- items_view 的确定性签名（id 字节序拼接），用于零改动/排序/往返断言。
local function view_signature(game)
    local parts = {}
    for _, entry in ipairs(game:capability("inventory"):items_view()) do
        parts[#parts + 1] = entry.id .. "=" .. tostring(entry.count)
    end
    return table.concat(parts, ",")
end

local function assert_blocked(res, code, where)
    H.truthy(type(res) == "table", where .. "：应返回 result 表")
    H.falsy(res.success, where .. "：success 应为 false")
    H.eq("blocked", res.outcome, where .. "：outcome")
    H.eq(code, res.code, where .. "：blocked code")
    H.truthy(util.is_nonempty_string(res.message), where .. "：message 应为非空字符串")
end

------------------------------------------------------------------
-- §3.1 def 形状
------------------------------------------------------------------

H.test("def 形状与工厂独立性：name/version=1/requires 空/setup 函数，两次 def() 独立", function()
    local def = inventory.def()
    H.eq("inventory", def.name)
    H.eq(1, def.version)
    H.truthy(type(def.requires) == "table" and #def.requires == 0, "requires 应为空数组")
    H.truthy(type(def.setup) == "function", "setup 应为函数")
    H.neq(inventory.def(), def, "两次 def() 应返回不同表（无模块级共享）")
end)

------------------------------------------------------------------
-- §3.2 content 切片
------------------------------------------------------------------

H.test("切片缺失 → 空物品集：content=nil 与 content 无 inventory 键均全 unknown_item（§3.2）", function()
    for _, content in ipairs({ nil, { misc = {} } }) do
        local game = new_session(content)
        local inv = game:capability("inventory")
        H.eq(0, inv:count("herb"))
        H.falsy(inv:has("herb", 1))
        H.eq(0, #inv:items_view())
        assert_blocked(inv:add("herb", 1), "unknown_item", "add 未声明物品")
        assert_blocked(inv:remove("herb", 1), "unknown_item", "remove 未声明物品")
        H.expect_error_code("unknown_item", inv.stack_limit, inv, "herb")
        H.eq(0, #inv:items_view(), "拒绝后零改动")
        game:shutdown()
    end
end)

H.test("切片自校验：content_invalid 各分支，消息含字段名与实际值（§3.2）", function()
    local cases = {
        { content = { inventory = "x" }, field = "content.inventory" },
        { content = { inventory = {} }, field = "content.inventory.items" }, -- items 缺失
        { content = { inventory = { items = "x" } }, field = "content.inventory.items" },
        { content = { inventory = { items = { [123] = { name = "X" } } } }, field = "item_id" },
        { content = { inventory = { items = { herb = "x" } } }, field = "items[herb]" },
        { content = { inventory = { items = { herb = { stack_limit = 10 } } } }, field = "name" },
        { content = { inventory = { items = { herb = { name = "" } } } }, field = "name" },
        { content = { inventory = { items = { herb = { name = "H", stack_limit = 0 } } } }, field = "stack_limit" },
        { content = { inventory = { items = { herb = { name = "H", stack_limit = -1 } } } }, field = "stack_limit" },
        { content = { inventory = { items = { herb = { name = "H", stack_limit = 1.5 } } } }, field = "stack_limit" },
        { content = { inventory = { items = { herb = { name = "H", stack_limit = "10" } } } }, field = "stack_limit" },
        -- 边界补齐批：stack_limit 越整数安全上限 → content_invalid（恰 MAX_SAFE 应通过，
        -- 边界专测归 tests/test_inventory_bounds.lua）
        { content = { inventory = { items = { herb = { name = "H", stack_limit = MAX_SAFE + 1 } } } }, field = "stack_limit" },
        { content = { inventory = { items = { herb = { name = "H", stack_limit = 2^60 } } } }, field = "stack_limit" },
    }
    for _, case in ipairs(cases) do
        local err = H.expect_error_code("content_invalid", new_session, case.content)
        H.truthy(util.is_nonempty_string(err.message), "应有 message")
        H.truthy(string.find(err.message, case.field, 1, true) ~= nil,
            "消息应含字段名 " .. case.field .. "，实际：" .. err.message)
    end
end)

H.test("setup 即快照：宿主事后改 content 不影响会话；快照白名单只认 name/stack_limit（§2.8）", function()
    local content = { inventory = { items = { herb = { name = "Herb", stack_limit = 10, price = 999 } } } }
    local events, listener = recorder()
    local game = new_session(content, { listener })
    local inv = game:capability("inventory")
    content.inventory.items.herb.stack_limit = 2
    content.inventory.items.herb.name = "Mutated"
    content.inventory.items.ghost = { name = "Ghost" }
    H.eq(10, inv:stack_limit("herb"), "stack_limit 用快照值")
    assert_blocked(inv:add("ghost", 1), "unknown_item", "事后新增物品不可见")
    H.truthy(inv:add("herb", 3).success == true, "快照下正常获得")
    local acquired
    for _, e in ipairs(events) do
        if e.event == "item_acquired" then
            acquired = e.payload
        end
    end
    H.truthy(acquired ~= nil, "应发出 item_acquired")
    H.eq("Herb", acquired.name, "payload.name 应为快照值（RPG 字段与事后改动均不入快照）")
    game:shutdown()
end)

------------------------------------------------------------------
-- §3.4 / §2.10 查询严格性
------------------------------------------------------------------

H.test("count：严格 number；已声明未持有/未声明均 0；形状非法 invalid_argument（§3.4/§2.10）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    H.eq("number", type(inv:count("herb")), "已声明未持有：type number")
    H.eq(0, inv:count("herb"))
    H.eq("number", type(inv:count("ghost")), "未声明：type number")
    H.eq(0, inv:count("ghost"), "未声明 → 0（数量类未知，不得返回 blocked 表）")
    H.truthy(inv:add("herb", 7).success == true)
    H.eq(7, inv:count("herb"))
    H.expect_error_code("invalid_argument", inv.count, inv, 123)
    H.expect_error_code("invalid_argument", inv.count, inv, nil)
    H.expect_error_code("invalid_argument", inv.count, inv, "")
    game:shutdown()
end)

H.test("has：严格 boolean；未声明 → false；count 必填整数≥1；形状先于未知（§3.4/§2.10）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    H.eq("boolean", type(inv:has("ghost", 1)), "未声明：type boolean")
    H.falsy(inv:has("ghost", 1), "未声明 → 严格 false（非 blocked 真值表）")
    H.truthy(inv:add("herb", 5).success == true)
    H.eq("boolean", type(inv:has("herb", 5)))
    H.truthy(inv:has("herb", 5) == true, "恰等 → true")
    H.truthy(inv:has("herb", 1) == true)
    H.falsy(inv:has("herb", 6), "不足 → false")
    -- 判定次序：形状先于未知——未声明物品配非法 count 仍 fail invalid_argument
    H.expect_error_code("invalid_argument", inv.has, inv, "ghost", 0)
    H.expect_error_code("invalid_argument", inv.has, inv, "ghost", 1.5)
    H.expect_error_code("invalid_argument", inv.has, inv, "ghost", "1")
    H.expect_error_code("invalid_argument", inv.has, inv, "ghost", nil) -- count 必填
    H.expect_error_code("invalid_argument", inv.has, inv, 123, 1)
    H.expect_error_code("invalid_argument", inv.has, inv, "", 1)
    game:shutdown()
end)

H.test("stack_limit：严格 number|nil（nil 仅=已声明无上限）；未声明 fail unknown_item（R2 修订）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    H.eq("number", type(inv:stack_limit("herb")))
    H.eq(10, inv:stack_limit("herb"))
    H.eq("nil", type(inv:stack_limit("ore")), "缺省无上限 → nil（type nil）")
    local err = H.expect_error_code("unknown_item", inv.stack_limit, inv, "ghost")
    H.truthy(util.is_nonempty_string(err.message), "unknown_item 应有消息")
    H.expect_error_code("invalid_argument", inv.stack_limit, inv, 123)
    H.expect_error_code("invalid_argument", inv.stack_limit, inv, "")
    game:shutdown()
end)

------------------------------------------------------------------
-- §3.4 add：成功路径与事件
------------------------------------------------------------------

H.test("add 成功：同 id 合并堆叠、items_view 字节序、事件 inventory_changed={} → item_acquired={item_id,name,count}", function()
    local events, listener = recorder()
    local game = new_session(TEST_CONTENT, { listener })
    local inv = game:capability("inventory")

    local res = inv:add("ore", 2)
    H.truthy(res.success == true, "首次 add 应成功")
    H.neq("blocked", res.outcome, "成功不应 blocked")
    H.eq(2, inv:count("ore"))

    H.truthy(inv:add("ore", 3).success == true)
    H.eq(5, inv:count("ore"), "同 id 合并堆叠")
    H.eq(1, #inv:items_view(), "合并后单条目")

    H.truthy(inv:add("herb", 1).success == true)
    H.eq("herb=1,ore=5", view_signature(game), "items_view 按 id 字节序")

    H.eq(6, #events, "三次 add 各发两事件（inventory_changed + item_acquired）")
    H.eq("inventory_changed", events[1].event)
    H.truthy(type(events[1].payload) == "table" and next(events[1].payload) == nil,
        "inventory_changed payload 应为空表 {}")
    H.eq("item_acquired", events[2].event)
    H.eq("ore", events[2].payload.item_id)
    H.eq("Ore", events[2].payload.name)
    H.eq(2, events[2].payload.count, "payload.count = 本次获得量")
    local keys = 0
    for _ in pairs(events[2].payload) do
        keys = keys + 1
    end
    H.eq(3, keys, "item_acquired payload 恰为 {item_id,name,count} 三键")
    H.eq("inventory_changed", events[3].event)
    H.eq("item_acquired", events[4].event)
    H.eq(3, events[4].payload.count)
    H.eq("item_acquired", events[6].event)
    H.eq("herb", events[6].payload.item_id)
    H.eq("Herb", events[6].payload.name)
    H.eq(1, events[6].payload.count)
    game:shutdown()
end)

H.test("先落账后通知：监听器回调内查询已见新值（§3.5 界定，publish 无捕获直调）", function()
    local observed = {}
    local game
    game = new_session(TEST_CONTENT, {
        function(event, payload)
            if event == "inventory_changed" or event == "item_acquired" then
                observed[#observed + 1] =
                    game:capability("inventory"):count(payload.item_id or "herb")
            end
        end,
    })
    H.truthy(game:capability("inventory"):add("herb", 4).success == true)
    H.eq(2, #observed, "两事件各观察一次")
    H.eq(4, observed[1], "inventory_changed 通知前已落账")
    H.eq(4, observed[2], "item_acquired 通知前已落账")
    game:shutdown()
end)

------------------------------------------------------------------
-- §3.4 add：预检 blocked（零改动零事件）与形状非法
------------------------------------------------------------------

H.test("add 预检 blocked：unknown_item / stack_limit / inventory_overflow 全部零改动零事件；恰等上限可过（§3.4/§2.5）", function()
    local events, listener = recorder()
    local game = new_session(TEST_CONTENT, { listener })
    local inv = game:capability("inventory")

    assert_blocked(inv:add("ghost", 1), "unknown_item", "未声明物品")
    H.eq(0, #inv:items_view(), "unknown_item 零改动")
    H.eq(0, #events, "blocked 不发事件")

    H.truthy(inv:add("herb", 8).success == true)
    assert_blocked(inv:add("herb", 3), "stack_limit", "8+3>10")
    H.eq(8, inv:count("herb"), "stack_limit 拒绝零改动")
    H.eq("herb=8", view_signature(game))
    H.eq(2, #events, "blocked 零事件")
    H.truthy(inv:add("herb", 2).success == true, "8+2=10 恰等上限可过")
    H.eq(10, inv:count("herb"))

    H.truthy(inv:add("ore", MAX_SAFE - 1).success == true, "无上限物品可到 2^53-1")
    assert_blocked(inv:add("ore", 2), "inventory_overflow", "越整数安全上限")
    H.eq(MAX_SAFE - 1, inv:count("ore"), "overflow 拒绝零改动")
    H.eq("herb=10,ore=" .. tostring(MAX_SAFE - 1), view_signature(game))
    game:shutdown()
end)

H.test("add 形状非法：invalid_argument（形状先于未知与量词），零改动（§2.10 判定次序）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    H.expect_error_code("invalid_argument", inv.add, inv, "ghost", 0) -- 未声明 + count 非法 → 形状优先
    H.expect_error_code("invalid_argument", inv.add, inv, "ghost", 1.5)
    H.expect_error_code("invalid_argument", inv.add, inv, "ghost", "1")
    H.expect_error_code("invalid_argument", inv.add, inv, "ghost", nil)
    H.expect_error_code("invalid_argument", inv.add, inv, 123, 1)
    H.expect_error_code("invalid_argument", inv.add, inv, "", 1)
    H.expect_error_code("invalid_argument", inv.add, inv, "herb", 0) -- 已声明 + count 非法
    H.expect_error_code("invalid_argument", inv.add, inv, "herb", 2.5)
    H.eq(0, #inv:items_view(), "形状非法零改动")
    game:shutdown()
end)

------------------------------------------------------------------
-- §3.4 remove：成功与 blocked
------------------------------------------------------------------

H.test("remove 成功：扣减、归零删条目、只发 inventory_changed={}（§3.4）", function()
    local events, listener = recorder()
    local game = new_session(TEST_CONTENT, { listener })
    local inv = game:capability("inventory")
    inv:add("herb", 6)
    inv:add("ore", 2)
    local base = #events
    local res = inv:remove("herb", 4)
    H.truthy(res.success == true, "部分移除应成功")
    H.eq(2, inv:count("herb"))
    H.eq(1, #events - base, "remove 成功只发一个事件")
    H.eq("inventory_changed", events[#events].event)
    H.truthy(next(events[#events].payload) == nil, "payload 为空表 {}")
    inv:remove("herb", 2)
    H.eq(0, inv:count("herb"))
    H.eq("ore=2", view_signature(game), "归零条目已删除（Inventory.cs:53-71 语义）")
    inv:add("herb", 1)
    H.eq("herb=1,ore=2", view_signature(game), "删后再获重新按字节序插入")
    game:shutdown()
end)

H.test("remove 预检 blocked：unknown_item 先于量词、insufficient_stock，全部零改动；形状非法 invalid_argument（§3.4）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    inv:add("herb", 3)
    assert_blocked(inv:remove("ghost", 5), "unknown_item", "未知先于不足（判定次序冻结）")
    assert_blocked(inv:remove("ore", 1), "insufficient_stock", "已声明未持有")
    assert_blocked(inv:remove("herb", 5), "insufficient_stock", "持有 3 需 5")
    H.eq("herb=3", view_signature(game), "blocked 零改动")
    H.expect_error_code("invalid_argument", inv.remove, inv, "herb", 0)
    H.expect_error_code("invalid_argument", inv.remove, inv, "herb", -1)
    H.expect_error_code("invalid_argument", inv.remove, inv, "herb", 1.5)
    H.expect_error_code("invalid_argument", inv.remove, inv, nil, 1)
    H.eq("herb=3", view_signature(game), "形状非法零改动")
    game:shutdown()
end)

------------------------------------------------------------------
-- §3.4 / §2.6 items_view：字节序与无别名
------------------------------------------------------------------

H.test("items_view：乱序 add 产出字节序视图、上限 1 边界、深拷贝无别名泄漏（§2.6/§3.4）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    inv:add("ore", 1)
    inv:add("gem", 1)
    inv:add("herb", 1)
    H.eq("gem=1,herb=1,ore=1", view_signature(game), "乱序 add 仍按 id 字节序")
    assert_blocked(inv:add("gem", 1), "stack_limit", "上限 1 已满")
    H.eq(1, inv:count("gem"), "上限 1 拒绝零改动")

    local view = inv:items_view()
    H.eq("table", type(view))
    H.eq(3, #view)
    H.eq("gem", view[1].id)
    H.eq(1, view[1].count)
    H.eq("herb", view[2].id)
    H.eq("ore", view[3].id)
    -- 改视图不触状态、两次调用无别名
    view[1].count = 999
    view[2] = { id = "hacked", count = 1 }
    table.insert(view, { id = "zz", count = 1 })
    H.eq("gem=1,herb=1,ore=1", view_signature(game), "视图修改不影响会话状态")
    local view2 = inv:items_view()
    H.neq(view, view2, "两次调用返回不同表（无别名）")
    H.eq("herb", view2[2].id)
    H.eq(1, view2[2].count)
    game:shutdown()
end)

------------------------------------------------------------------
-- §3.6 存档：save_data / validate / restore 往返 / load_data
------------------------------------------------------------------

H.test("save_data：entries 按 id 字节序、section version=1、深拷贝无别名；空库存导出空数组（§3.6）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    inv:add("ore", 2)
    inv:add("herb", 5)
    local record = game:save()
    local section = record.sections.inventory
    H.truthy(section ~= nil, "record.sections.inventory 应存在")
    H.eq(1, section.version)
    H.eq("table", type(section.data.entries))
    H.eq(2, #section.data.entries)
    H.eq("herb", section.data.entries[1].id)
    H.eq(5, section.data.entries[1].count)
    H.eq("ore", section.data.entries[2].id)
    H.eq(2, section.data.entries[2].count)
    -- 无别名：改 record 不影响会话
    section.data.entries[1].count = 999
    section.data.entries[2].id = "hacked"
    H.eq(5, inv:count("herb"))
    H.eq(2, inv:count("ore"))
    local empty = new_session(nil)
    H.eq(0, #empty:save().sections.inventory.data.entries, "空库存导出空 entries")
    empty:shutdown()
    game:shutdown()
end)

H.test("存档往返：restore 后视图/查询一致、恢复态参与预检、再往返一致（§3.6）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    inv:add("ore", 4)
    inv:add("herb", 9)
    local record = game:save()
    game:shutdown()

    local game2 = multi.restore(record, {
        game_id = "inventory-standalone",
        capabilities = { inventory.def() },
        content = TEST_CONTENT,
    })
    local inv2 = game2:capability("inventory")
    H.eq("herb=9,ore=4", view_signature(game2), "恢复后视图一致")
    H.eq(9, inv2:count("herb"))
    H.truthy(inv2:has("ore", 4) == true)
    H.truthy(inv2:add("herb", 1).success == true, "恢复态可继续变更（9+1=10 恰等上限）")
    H.eq(10, inv2:count("herb"))
    assert_blocked(inv2:add("herb", 1), "stack_limit", "恢复态参与预检")
    local record2 = game2:save()
    game2:shutdown()

    -- restore 无 content 只回填条目（§2.8）：count/has/items_view 可用，定义类操作 unknown_item
    local game3 = multi.restore(record2, {
        game_id = "inventory-standalone",
        capabilities = { inventory.def() },
    })
    local inv3 = game3:capability("inventory")
    H.eq("herb=10,ore=4", view_signature(game3), "再往返视图一致")
    H.eq(10, inv3:count("herb"))
    assert_blocked(inv3:add("ore", 1), "unknown_item", "无 content：定义缺失（§3.2 切片缺失语义）")
    game3:shutdown()
end)

H.test("validate：entries 非数组/条目非表/id 非空串/count 非整数≥1（零 count 拒绝）/id 重复，消息含字段名（§3.6）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    H.truthy(inv:validate({ entries = { { id = "herb", count = 2 } } }) == nil, "合法档应通过")
    H.truthy(inv:validate({ entries = {} }) == nil, "空 entries 应通过")

    local function expect_reject(data, field)
        local message = inv:validate(data)
        H.truthy(type(message) == "string" and message ~= "", "应返回坏档消息字符串")
        H.truthy(string.find(message, field, 1, true) ~= nil,
            "消息应含「" .. field .. "」，实际：" .. tostring(message))
    end

    -- 边界补齐批：恰上限应通过（herb 上限 10 恰等；ore 无上限恰 2^53-1）
    H.truthy(inv:validate({ entries = { { id = "herb", count = 10 } } }) == nil,
        "恰等 stack_limit 恢复可用")
    H.truthy(inv:validate({ entries = { { id = "ore", count = MAX_SAFE } } }) == nil,
        "无上限物品恰 2^53-1 恢复可用")

    expect_reject("x", "data")
    expect_reject(nil, "data")
    expect_reject({}, "entries") -- entries 缺失（非数组）
    expect_reject({ entries = "x" }, "entries")
    expect_reject({ entries = { herb = 1 } }, "entries") -- 字典非数组
    expect_reject({ entries = { "x" } }, "entries[1]") -- 条目非表
    expect_reject({ entries = { { count = 1 } } }, "id")
    expect_reject({ entries = { { id = "", count = 1 } } }, "id")
    expect_reject({ entries = { { id = 5, count = 1 } } }, "id")
    expect_reject({ entries = { { id = "herb" } } }, "count")
    expect_reject({ entries = { { id = "herb", count = 0 } } }, "count") -- 零 count 拒绝
    expect_reject({ entries = { { id = "herb", count = -1 } } }, "count")
    expect_reject({ entries = { { id = "herb", count = 1.5 } } }, "count")
    expect_reject({ entries = { { id = "herb", count = "2" } } }, "count")
    expect_reject({ entries = { { id = "herb", count = 1 }, { id = "herb", count = 2 } } }, "重复")
    -- 边界补齐批：恢复 count 越整数安全上限拒绝（与 content 无关）；已知定义超 stack_limit 拒绝
    expect_reject({ entries = { { id = "ore", count = MAX_SAFE + 1 } } }, "count")
    expect_reject({ entries = { { id = "herb", count = MAX_SAFE + 1 } } }, "count")
    expect_reject({ entries = { { id = "herb", count = 11 } } }, "stack_limit")
    game:shutdown()
end)

H.test("restore 坏档：validate 消息经底座逐条转 save_invalid；跨 game_id 档被拒（§3.6 复用底座 §3.5 分支）", function()
    local function record_with(data, game_id)
        return {
            format = "multi-game",
            version = 1,
            game_id = game_id or "inventory-standalone",
            sections = { inventory = { version = 1, data = data } },
        }
    end
    local opts = { capabilities = { inventory.def() } }
    local err1 = H.expect_error_code("save_invalid", multi.restore,
        record_with({ entries = { { id = "herb", count = 0 } } }), opts)
    H.truthy(string.find(err1.message, "count", 1, true) ~= nil, "消息应含字段名 count")
    local err2 = H.expect_error_code("save_invalid", multi.restore,
        record_with({ entries = { { id = "herb", count = 1 }, { id = "herb", count = 1 } } }), opts)
    H.truthy(string.find(err2.message, "重复", 1, true) ~= nil, "消息应含重复")
    local err3 = H.expect_error_code("save_invalid", multi.restore,
        record_with({ nope = true }), opts)
    H.truthy(string.find(err3.message, "entries", 1, true) ~= nil, "消息应含字段名 entries")
    -- 边界补齐批：恢复 count 越上限（无 content 也拒，上限与 content 无关）；
    -- 已知定义超 stack_limit（携带同源 content 时经底座逐条转 save_invalid）
    local err4 = H.expect_error_code("save_invalid", multi.restore,
        record_with({ entries = { { id = "herb", count = MAX_SAFE + 1 } } }), opts)
    H.truthy(string.find(err4.message, "count", 1, true) ~= nil, "消息应含字段名 count")
    local err5 = H.expect_error_code("save_invalid", multi.restore,
        record_with({ entries = { { id = "herb", count = 11 } } }),
        { capabilities = { inventory.def() }, content = TEST_CONTENT })
    H.truthy(string.find(err5.message, "stack_limit", 1, true) ~= nil,
        "消息应含字段名 stack_limit：" .. err5.message)
    -- 跨 game_id 隔离由底座承担：显式 options.game_id ≠ record.game_id → save_invalid
    -- （game.lua:242-258 缺省时从 record.game_id 派生身份，派生必自匹配，故须显式异名）
    local cross = record_with({ entries = {} }, "another-game")
    H.expect_error_code("save_invalid", multi.restore, cross,
        { game_id = "inventory-standalone", capabilities = { inventory.def() } })
end)

H.test("load_data：清-重填（旧条目清除）、深拷贝逐键、entries 归一按字节序（§3.6）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    inv:add("herb", 5)
    inv:load_data(nil, { entries = { { id = "ore", count = 3 }, { id = "gem", count = 1 } } })
    H.eq("gem=1,ore=3", view_signature(game), "清-重填：旧条目清除，新条目按字节序归一")
    local data = { entries = { { id = "herb", count = 7 } } }
    inv:load_data(nil, data)
    data.entries[1].count = 999
    H.eq(7, inv:count("herb"), "load_data 深拷贝逐键，改传入 data 不触状态")
    game:shutdown()
end)

------------------------------------------------------------------
-- 会话独立性与 §4④ 真独立断言
------------------------------------------------------------------

H.test("多会话独立：模块级无可变共享状态，定义与条目互不泄漏（§4）", function()
    local g1 = new_session({ inventory = { items = { herb = { name = "Herb", stack_limit = 5 } } } })
    local g2 = new_session(nil)
    g1:capability("inventory"):add("herb", 2)
    H.eq(2, g1:capability("inventory"):count("herb"))
    H.eq(0, g2:capability("inventory"):count("herb"), "另一会话条目不受影响")
    assert_blocked(g2:capability("inventory"):add("herb", 1), "unknown_item", "会话定义互不泄漏")
    H.expect_error_code("unknown_item", g2:capability("inventory").stack_limit,
        g2:capability("inventory"), "herb")
    g1:shutdown()
    g2:shutdown()
end)

H.test("§4④ require 本模块后 package.loaded 无 legacy 十模块键（清缓存重载法，setup/save/restore 全链路后复断言）", function()
    -- 先清：legacy 十键 + 本模块 + 底座键（test_multi_game_integration.lua 先例——runner
    -- 同状态串行 dofile 时既有 legacy 测试可能已载入被禁模块，须重载真链路再断言）。
    for _, key in ipairs(LEGACY_KEYS) do
        package.loaded[key] = nil
    end
    for _, key in ipairs({
        "kernel.util",
        "kernel.multi.capability", "kernel.multi.game",
        "kernel.multi.save_sections", "kernel.multi.session_state",
        "kernel.multi.resources.inventory",
    }) do
        package.loaded[key] = nil
    end
    local fresh = require("kernel.multi.resources.inventory")
    local fresh_multi = require("kernel.multi.game")
    H.truthy(type(fresh) == "table" and type(fresh.def) == "function", "重新 require 应返回模块表")
    for _, key in ipairs(LEGACY_KEYS) do
        if package.loaded[key] ~= nil then
            H.fail("require 本模块把 legacy 模块拉入 package.loaded：" .. key)
        end
    end
    -- 全链路后复断言（setup/publish/save/restore 均经底座）
    local game = fresh_multi.new_game({
        game_id = "inventory-isolation",
        capabilities = { fresh.def() },
        content = { inventory = { items = { herb = { name = "Herb", stack_limit = 3 } } } },
        listeners = { function(event, payload) end },
    })
    H.truthy(game:capability("inventory"):add("herb", 1).success == true)
    local record = game:save()
    game:shutdown()
    local game2 = fresh_multi.restore(record, {
        capabilities = { fresh.def() },
        content = { inventory = { items = { herb = { name = "Herb", stack_limit = 3 } } } },
    })
    H.truthy(game2:capability("inventory"):has("herb", 1) == true)
    game2:shutdown()
    for _, key in ipairs(LEGACY_KEYS) do
        if package.loaded[key] ~= nil then
            H.fail("会话链路把 legacy 模块拉入 package.loaded：" .. key)
        end
    end
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-RES-INVENTORY PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
