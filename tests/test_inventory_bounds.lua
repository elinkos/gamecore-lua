-- tests/test_inventory_bounds.lua -- 边界补齐批专测：inventory 数量安全整数边界（2^53-1）。
-- 依据：合同 resources-contract.md §2.3（所有数量处于 [0, 2^53-1]，越界属缺陷须拒，对齐
--   wallet R3 修订先例）+ RESOURCES-HANDOFF.md 边界补齐批说明；修复 R3 交接 §3.7 披露的
--   "inventory 恢复条目 count/stack_limit 无上限校验"缺口（历史设计并未明确允许超堆叠
--   恢复，是未覆盖面：已知定义超 stack_limit 恢复改拒，不可核验面维持 §2.8 结构校验并
--   界定后续无变更通道，见用例 7）。
-- 范围（不重复完整套件）：只测 inventory 数值边界面——content stack_limit 上限、恢复
--   count 上限与已知定义 stack_limit 核验、运行期 add/remove/has 封顶与负增量、load_data
--   直接误用。查询严格性/事件/存档往返一般语义归 tests/test_resources_inventory.lua（该
--   文件已含 §4④ 独立断言，本文件不重复）。
-- 独立定向运行（不接入 run_tests.lua：ask 限定不改公共入口；文件尾守卫同族先例）：
--   python -I scripts/run_tests.py 之外可单独经 lupa lua51 dofile 本文件。

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
local ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local H = require("tests.helpers")
local util = require("kernel.util")
local multi = require("kernel.multi.game")
local inventory = require("kernel.multi.resources.inventory")

H.current_file = "tests/test_inventory_bounds.lua"

local MAX_SAFE = 9007199254740991 -- 2^53-1（§2.3）

local TEST_CONTENT = {
    inventory = {
        items = {
            herb = { name = "Herb", stack_limit = 10 },
            free = { name = "Free" }, -- 无 stack_limit 键 → nil = 无上限
        },
    },
}

local function new_session(content, listeners)
    return multi.new_game({
        game_id = "inventory-bounds",
        capabilities = { inventory.def() },
        content = content,
        listeners = listeners,
    })
end

-- 手工组坏档/边界档 record（save 形状对齐 save_sections.M.FORMAT/VERSION 与底座 §3.5）。
local function record_with(data, game_id)
    return {
        format = "multi-game",
        version = 1,
        game_id = game_id or "inventory-bounds",
        sections = { inventory = { version = 1, data = data } },
    }
end

local function restore_opts(extra)
    local opts = { capabilities = { inventory.def() } }
    for key, value in pairs(extra or {}) do
        opts[key] = value
    end
    return opts
end

local function assert_blocked(res, code, where)
    H.truthy(type(res) == "table", where .. "：应返回 result 表")
    H.falsy(res.success, where .. "：success 应为 false")
    H.eq("blocked", res.outcome, where .. "：outcome")
    H.eq(code, res.code, where .. "：blocked code")
    H.truthy(util.is_nonempty_string(res.message), where .. "：message 应为非空字符串")
end

local function view_signature(game)
    local parts = {}
    for _, entry in ipairs(game:capability("inventory"):items_view()) do
        parts[#parts + 1] = entry.id .. "=" .. tostring(entry.count)
    end
    return table.concat(parts, ",")
end

------------------------------------------------------------------
-- ① content stack_limit：恰 2^53-1 可用（声明+获得到恰上限），越上限 content_invalid
------------------------------------------------------------------

H.test("content stack_limit 恰 MAX_SAFE 接受并可堆到恰上限；越上限 content_invalid（消息含范围）", function()
    local game = new_session({ inventory = {
        items = { tall = { name = "Tall", stack_limit = MAX_SAFE } } } })
    local inv = game:capability("inventory")
    H.eq(MAX_SAFE, inv:stack_limit("tall"), "恰上限声明可查询")
    H.truthy(inv:add("tall", MAX_SAFE).success == true, "一次获得到恰上限可用")
    H.eq(MAX_SAFE, inv:count("tall"))
    assert_blocked(inv:add("tall", 1), "stack_limit", "恰上限后再加 1 → 上限先于溢出")
    H.eq(MAX_SAFE, inv:count("tall"), "拒绝零改动")
    game:shutdown()

    for _, limit in ipairs({ MAX_SAFE + 1, 2^60 }) do
        local err = H.expect_error_code("content_invalid", new_session, { inventory = {
            items = { tall = { name = "Tall", stack_limit = limit } } } })
        H.truthy(string.find(err.message, "stack_limit", 1, true) ~= nil,
            "消息应含字段名 stack_limit：" .. err.message)
        H.truthy(string.find(err.message, "9007199254740991", 1, true) ~= nil,
            "消息应含合法范围 [1, 2^53-1]：" .. err.message)
    end
end)

------------------------------------------------------------------
-- ② add 运行期封顶：无上限物品恰 MAX_SAFE 可用；越上限 blocked inventory_overflow
--    （参数越上限走 blocked 量词通道，与 wallet grant 越上限同型，非 invalid_argument）
------------------------------------------------------------------

H.test("add：无上限物品到恰 MAX_SAFE 可用，越上限 blocked inventory_overflow 零改动", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    H.truthy(inv:add("free", MAX_SAFE).success == true, "恰 2^53-1 可用")
    H.eq(MAX_SAFE, inv:count("free"))
    assert_blocked(inv:add("free", 1), "inventory_overflow", "恰上限后再加 → 溢出拒绝")
    H.eq(MAX_SAFE, inv:count("free"), "溢出拒绝零改动")
    H.eq("free=" .. tostring(MAX_SAFE), view_signature(game), "状态保持恰上限")
    game:shutdown()

    -- 参数本身越上限：形状只看整数≥1（对齐 wallet amount 形状先例），越界由量词 blocked
    local game2 = new_session(TEST_CONTENT)
    local inv2 = game2:capability("inventory")
    assert_blocked(inv2:add("free", MAX_SAFE + 1), "inventory_overflow",
        "count 越上限 → blocked（非 invalid_argument）")
    assert_blocked(inv2:add("free", 2^60), "inventory_overflow", "远超上限同通道")
    H.eq(0, #inv2:items_view(), "blocked 零改动")
    game2:shutdown()
end)

------------------------------------------------------------------
-- ③ remove 恒不产生负增量：恰等持有量移除归零删条目；超持有/超上限 blocked
------------------------------------------------------------------

H.test("remove：恰等移除归零删条目；超持有与越上限请求 blocked insufficient_stock 零改动", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    H.truthy(inv:add("free", MAX_SAFE).success == true)
    assert_blocked(inv:remove("free", MAX_SAFE + 1), "insufficient_stock",
        "请求量越上限 > 持有 → 不足拒绝（held < count，无负增量）")
    H.eq(MAX_SAFE, inv:count("free"), "拒绝零改动")
    H.truthy(inv:remove("free", MAX_SAFE).success == true, "恰等移除可用")
    H.eq(0, inv:count("free"), "归零")
    H.eq(0, #inv:items_view(), "归零删条目")
    assert_blocked(inv:remove("free", 1), "insufficient_stock", "空库存拒绝")
    game:shutdown()
end)

------------------------------------------------------------------
-- ④ has 大数不误判：need 越上限时严格 false（比较不因浮点溢出翻转）
------------------------------------------------------------------

H.test("has：need=恰 MAX_SAFE 严格 true，need 越上限严格 false（type boolean）", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    H.truthy(inv:add("free", MAX_SAFE).success == true)
    H.eq("boolean", type(inv:has("free", MAX_SAFE)))
    H.truthy(inv:has("free", MAX_SAFE) == true, "恰等 → true")
    H.eq("boolean", type(inv:has("free", MAX_SAFE + 1)))
    H.falsy(inv:has("free", MAX_SAFE + 1), "越上限 need → 严格 false")
    H.falsy(inv:has("free", 2^60), "远超上限 need → 严格 false")
    game:shutdown()
end)

------------------------------------------------------------------
-- ⑤ 恢复 count 上限（缺口修复）：恰 MAX_SAFE 好档恢复可用，越上限 save_invalid；
--    真实 add→save→restore→再往返在 MAX_SAFE 档无损
------------------------------------------------------------------

H.test("restore count：恰 MAX_SAFE 恢复可用并可继续变更；MAX_SAFE+1/2^60 坏档 save_invalid（消息含范围）", function()
    -- 真实链路：add 到恰上限 → save → restore → 查询/变更 → 再往返
    local game = new_session(TEST_CONTENT)
    H.truthy(game:capability("inventory"):add("free", MAX_SAFE).success == true)
    local record = game:save()
    game:shutdown()
    local game2 = multi.restore(record, restore_opts({ content = TEST_CONTENT }))
    local inv2 = game2:capability("inventory")
    H.eq(MAX_SAFE, inv2:count("free"), "恰上限档恢复可用")
    assert_blocked(inv2:add("free", 1), "inventory_overflow", "恢复态参与封顶预检")
    H.eq(MAX_SAFE, inv2:count("free"), "拒绝零改动")
    H.truthy(inv2:remove("free", 1).success == true, "恢复态可继续移除")
    H.eq(MAX_SAFE - 1, inv2:count("free"), "扣减精确无精度损失")
    local record2 = game2:save()
    game2:shutdown()
    local game3 = multi.restore(record2, restore_opts())
    H.eq("free=" .. tostring(MAX_SAFE - 1), view_signature(game3), "再往返视图一致")
    game3:shutdown()

    -- 坏档：count 越上限（手工组档，与 content 无关）
    for _, value in ipairs({ MAX_SAFE + 1, 2^60 }) do
        local err = H.expect_error_code("save_invalid", multi.restore,
            record_with({ entries = { { id = "free", count = value } } }), restore_opts())
        H.truthy(string.find(err.message, "count", 1, true) ~= nil,
            "消息应含字段名 count：" .. err.message)
        H.truthy(string.find(err.message, "9007199254740991", 1, true) ~= nil,
            "消息应含合法范围 [1, 2^53-1]：" .. err.message)
    end
end)

------------------------------------------------------------------
-- ⑥ 恢复核验已知物品定义 stack_limit：恰上限可用，超上限坏档拒绝（不静默截断）
------------------------------------------------------------------

H.test("restore 已知定义 stack_limit：count=恰上限恢复可用并受预检；count 超上限 save_invalid", function()
    -- 恰上限（herb 上限 10）：恢复可用，后续 add 受预检、remove 可清空
    local full = record_with({ entries = { { id = "herb", count = 10 } } })
    local game = multi.restore(full, restore_opts({ content = TEST_CONTENT }))
    local inv = game:capability("inventory")
    H.eq(10, inv:count("herb"), "恰等 stack_limit 恢复可用")
    assert_blocked(inv:add("herb", 1), "stack_limit", "恢复态参与上限预检")
    H.eq(10, inv:count("herb"), "拒绝零改动")
    H.truthy(inv:remove("herb", 10).success == true, "恢复态可移除")
    H.eq(0, inv:count("herb"))
    game:shutdown()

    -- 超上限：坏档拒绝，消息含字段名与两个实际值（不静默截断、不裁剪条目）
    local err = H.expect_error_code("save_invalid", multi.restore,
        record_with({ entries = { { id = "herb", count = 11 } } }),
        restore_opts({ content = TEST_CONTENT }))
    H.truthy(string.find(err.message, "stack_limit", 1, true) ~= nil,
        "消息应含字段名 stack_limit：" .. err.message)
    H.truthy(string.find(err.message, "9007199254740991", 1, true) == nil,
        "超 stack_limit 消息非范围分支（区分两类越界）")

    -- 未声明上限的物品（free）大值条目不受 stack_limit 核验，仍受 count 上限约束
    H.truthy(multi.restore(
        record_with({ entries = { { id = "free", count = MAX_SAFE } } }),
        restore_opts({ content = TEST_CONTENT })) ~= nil, "无上限物品恰 MAX_SAFE 恢复可用")
end)

------------------------------------------------------------------
-- ⑦ 恢复无 content 的取舍界定：结构校验放行不可核验条目（非静默截断、原样保留），
--    且此后无变更通道可达（add/remove 因声明集缺失 unknown_item）→ 不产生负增量/溢出；
--    count 越上限仍拒（该核验与 content 无关）
------------------------------------------------------------------

H.test("restore 无 content：不可核验条目结构放行原样保留，变更通道全 unknown_item；越上限仍 save_invalid", function()
    local game = multi.restore(
        record_with({ entries = { { id = "mystery", count = 999999 } } }), restore_opts())
    local inv = game:capability("inventory")
    H.eq(999999, inv:count("mystery"), "条目原样恢复（无定义可核验，不截断）")
    H.eq("mystery=999999", view_signature(game))
    assert_blocked(inv:add("mystery", 1), "unknown_item",
        "声明集缺失 → add 不可达（零改动）")
    assert_blocked(inv:remove("mystery", 1), "unknown_item",
        "声明集缺失 → remove 不可达（无负增量通道）")
    H.eq(999999, inv:count("mystery"), "两分支零改动")
    game:shutdown()

    local err = H.expect_error_code("save_invalid", multi.restore,
        record_with({ entries = { { id = "mystery", count = MAX_SAFE + 1 } } }), restore_opts())
    H.truthy(string.find(err.message, "count", 1, true) ~= nil,
        "count 上限核验与 content 无关（无 content 亦拒）")
end)

------------------------------------------------------------------
-- ⑧ load_data 直接误用：count 越上限响亮失败（invalid_argument，编程错误通道）；
--    恰上限合法。注：load_data 为清-重填型对账回调，误用属编程错误（合同 §3.6
--    "响亮失败"），不断言零改动；恢复路径状态保护由 validate + 底座回填承担
------------------------------------------------------------------

H.test("load_data：count 越上限 fail invalid_argument（消息含范围）；恰 MAX_SAFE 合法可查", function()
    local game = new_session(TEST_CONTENT)
    local inv = game:capability("inventory")
    local err = H.expect_error_code("invalid_argument", inv.load_data, inv, nil,
        { entries = { { id = "free", count = MAX_SAFE + 1 } } })
    H.truthy(string.find(err.message, "9007199254740991", 1, true) ~= nil,
        "消息应含合法范围 [1, 2^53-1]：" .. err.message)
    inv:load_data(nil, { entries = { { id = "free", count = MAX_SAFE } } })
    H.eq(MAX_SAFE, inv:count("free"), "恰上限 load_data 合法")
    game:shutdown()
end)

------------------------------------------------------------------
-- 独立运行收尾（接入 run_tests.lua 后由 runner 统一汇总；READER 全局存在即 runner 环境）
------------------------------------------------------------------

io.write(string.format("TESTS-INV-BOUNDS PASS %d FAIL %d\n",
    H.results.passed, H.results.failed))
if H.results.failed > 0 and READER == nil and type(os) == "table"
    and type(os.exit) == "function" then
    os.exit(1)
end
