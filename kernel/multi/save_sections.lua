-- kernel/multi/save_sections.lua -- 多游戏分节存档导出与恢复校验（合同 multi-game-contract.md §3.5）。
-- 存档格式：record = { format="multi-game", version=1, game_id=...,
--   sections={ [能力名]={ version=能力当前version, data=表 } } }
-- 导出与恢复校验均按能力名字节序遍历（table.sort，Lua 字符串 < 即字节序，对齐 time_keys.lua:142）。
-- 恢复逐条 fail("save_invalid")，消息含字段名与实际值（风格对齐 kernel/save_service.lua:98-100,
-- :283-317）；无迁移链：节 version ≠ 能力当前 version 整体拒绝（对齐 save_service.lua:22-29 版本策略）。
-- 回填（加固）：全部节校验通过后，load_data 按能力依赖拓扑序执行（非节名字典序）——
-- 被依赖方先回填，依赖方 load_data 可读取前置已恢复状态；平局按 defs 数组序（=注册序，
-- game 流程注册期即校验 requires 先行注册，故回填序与 capability.setup_order 一致）。
-- 任一 load_data 抛错：回滚已替换节与回填期间新增节键后原样重抛——整体弃置，不部分回填。
-- 本模块只 require kernel/util.lua；供 kernel/multi/game.lua 调用：
--   game:save() 调 export(state, game_id, defs, handles)
--     defs = {def...}（同 multi.new_game 的 capabilities 数组，含 name/version）；
--     handles = { [能力名]=handle }（setup 产物，save_data/validate/load_data 为可选回调）。
--   multi.restore() 在 setup 完成的新会话上调用 restore(record, state, game_id, defs, handles, content)
--     回填 state.sections。

local util = require("kernel.util")

local M = {}

M.FORMAT = "multi-game"
M.VERSION = 1

local function invalid(message)
    util.fail("save_invalid", message)
end

-- 实际值文本（消息契约：含字段名与实际值；nil 显示为 "nil"）。
local function actual(value)
    return type(value) == "string" and string.format("「%s」", value) or tostring(value)
end

-- 注册能力名按字节序数组 + 名字索引（defs：{def...}，合同 §3.1 name/version 为必填契约字段）。
local function sorted_defs(defs, where)
    util.expect(util.is_table(defs), where .. ": defs 必须是数组。")
    local by_name = {}
    local names = {}
    for _, def in ipairs(defs) do
        util.expect(util.is_table(def), where .. ": defs 条目必须是表。")
        util.expect(util.is_nonempty_string(def.name),
            string.format("%s: 能力名必须是非空字符串，实际 %s。", where, actual(def.name)))
        util.expect(util.is_integer(def.version) and def.version >= 1,
            string.format("%s: 能力「%s」的 version 必须是正整数，实际 %s。",
                where, def.name, actual(def.version)))
        if by_name[def.name] == nil then
            names[#names + 1] = def.name
        end
        by_name[def.name] = def
    end
    table.sort(names) -- 字节序（对齐 time_keys.lua:142 先例）
    return names, by_name
end

------------------------------------------------------------------
-- 回填拓扑序（加固）
------------------------------------------------------------------

-- backfill_order(defs, by_name) -> {name...}：依赖先行拓扑序，平局按 defs 数组序
-- （=注册序，镜像 capability.setup_order 的平局规则）。requires 引用不在 defs 中的
-- 名字时忽略该边（该名字无节可回填，defs 自持完整能力集时不发生）；真环（含自依赖，
-- 仅 defs 数组序非拓扑时可达）fail("capability_cycle")。game 流程注册期即校验
-- requires 先行注册，故回填序与 setup 序一致；此函数同时对 save_sections.restore
-- 的直调用例保持正确（defs 序任意时仍按依赖重排）。
local function backfill_order(defs, by_name)
    local order_names, seen_name = {}, {}
    for _, def in ipairs(defs) do
        if not seen_name[def.name] then
            seen_name[def.name] = true
            order_names[#order_names + 1] = def.name
        end
    end
    local indegree, dependents = {}, {}
    for _, name in ipairs(order_names) do
        local row_seen, count = {}, 0
        for _, dep in ipairs(by_name[name].requires or {}) do
            if not row_seen[dep] and by_name[dep] ~= nil then
                row_seen[dep] = true
                count = count + 1
                local list = dependents[dep]
                if list == nil then
                    list = {}
                    dependents[dep] = list
                end
                list[#list + 1] = name
            end
        end
        indegree[name] = count
    end
    local order, placed = {}, {}
    while #order < #order_names do
        local picked = nil
        for _, name in ipairs(order_names) do
            if not placed[name] and indegree[name] == 0 then
                picked = name
                break
            end
        end
        if picked == nil then
            util.fail("capability_cycle", "存档回填：能力依赖构成环，无法产出回填序。")
        end
        placed[picked] = true
        order[#order + 1] = picked
        for _, next_name in ipairs(dependents[picked] or {}) do
            indegree[next_name] = indegree[next_name] - 1
        end
    end
    return order
end

------------------------------------------------------------------
-- 导出（game:save() -> record）
------------------------------------------------------------------

-- sections 每节 data：优先能力 handle.save_data(state)（结果须为表，深拷贝使 record 自持）；
-- 未提供 save_data 时回退为会话私有节（state.sections[name]）的深拷贝，仍缺省为空表。
function M.export(state, game_id, defs, handles)
    util.expect(util.is_table(state), "export: state 必须是表。")
    util.expect(util.is_nonempty_string(game_id), "export: game_id 必须是非空字符串。")
    local names, by_name = sorted_defs(defs, "export")

    local sections = {}
    for _, name in ipairs(names) do
        local handle = handles and handles[name] or nil
        local data
        if util.is_table(handle) and type(handle.save_data) == "function" then
            data = handle.save_data(state)
            util.expect(util.is_table(data),
                string.format("export: 能力「%s」的 save_data 必须返回表，实际 %s。",
                    name, type(data)))
            data = util.deepcopy(data)
        else
            local raw = state.sections[name]
            data = util.is_table(raw) and util.deepcopy(raw) or {}
        end
        sections[name] = { version = by_name[name].version, data = data }
    end

    return {
        format = M.FORMAT,
        version = M.VERSION,
        game_id = game_id,
        sections = sections,
    }
end

------------------------------------------------------------------
-- 恢复校验（逐条 save_invalid，合同 §3.5 顺序；校验全过才回填）
------------------------------------------------------------------

-- 校验全过后按依赖拓扑序（backfill_order，加固）回填 session_state.sections：
-- 每节先以存档 data 的深拷贝整体替换（恢复语义=以档为准），再回调
-- handle.load_data(state, data)（可选）供能力对账重建；任一 load_data 抛错整体回滚。
function M.restore(record, state, game_id, defs, handles, content)
    util.expect(util.is_table(state), "restore: state 必须是表。")
    util.expect(util.is_nonempty_string(game_id), "restore: game_id 必须是非空字符串。")
    local names, by_name = sorted_defs(defs, "restore")

    -- record 非表
    if type(record) ~= "table" then
        invalid(string.format("存档 record 必须是表，实际 %s。", type(record)))
    end
    -- format ≠ "multi-game"
    if record.format ~= M.FORMAT then
        invalid(string.format("存档 format 必须是「%s」，实际 %s。", M.FORMAT, actual(record.format)))
    end
    -- version ≠ 1（无迁移链，整体拒绝）
    if record.version ~= M.VERSION then
        invalid(string.format("存档 version 必须是 %d，实际 %s。", M.VERSION, actual(record.version)))
    end
    -- game_id 与会话不匹配（跨游戏隔离：puzzle 档喂 tycoon 必拒）
    if record.game_id ~= game_id then
        invalid(string.format("存档 game_id %s 与当前会话 game_id「%s」不匹配。",
            actual(record.game_id), game_id))
    end
    -- sections 非表
    if type(record.sections) ~= "table" then
        invalid(string.format("存档 sections 必须是对象，实际 %s。", type(record.sections)))
    end

    -- 已注册能力节缺失（字节序遍历）
    for _, name in ipairs(names) do
        if record.sections[name] == nil then
            invalid(string.format("存档 sections[\"%s\"] 缺失：已注册能力必须有节。", name))
        end
    end

    -- 未知节（存档有而会话未注册；字节序遍历；非字符串键也属未知节）
    local saved_names = {}
    for name in pairs(record.sections) do
        if type(name) ~= "string" then
            invalid(string.format("存档 sections 键 %s 未注册：存档含会话未注册的能力节。",
                actual(name)))
        end
        saved_names[#saved_names + 1] = name
    end
    table.sort(saved_names)
    for _, name in ipairs(saved_names) do
        if by_name[name] == nil then
            invalid(string.format("存档 sections[\"%s\"] 未注册：存档含会话未注册的能力节。", name))
        end
    end

    -- 逐节：节非表 / 节 version ≠ 能力 version / data 非表 / validate 拒绝（字节序遍历）
    for _, name in ipairs(names) do
        local section = record.sections[name]
        if type(section) ~= "table" then
            invalid(string.format("存档 sections[\"%s\"] 必须是对象，实际 %s。",
                name, type(section)))
        end
        if section.version ~= by_name[name].version then
            invalid(string.format("存档 sections[\"%s\"].version 必须是 %d，实际 %s。",
                name, by_name[name].version, actual(section.version)))
        end
        if type(section.data) ~= "table" then
            invalid(string.format("存档 sections[\"%s\"].data 必须是表，实际 %s。",
                name, type(section.data)))
        end
        local handle = handles and handles[name] or nil
        if util.is_table(handle) and type(handle.validate) == "function" then
            local message = handle.validate(section.data, content)
            if message ~= nil then
                invalid(string.format("存档 sections[\"%s\"] 未通过能力校验：%s。",
                    name, tostring(message)))
            end
        end
    end

    -- 校验全过：按依赖拓扑序回填（加固）。先整备全部节深拷贝，再逐节
    -- "替换私有节 + 可选 load_data 对账"——被依赖方 load_data 先执行，
    -- 依赖方可读取前置已恢复状态。任一 load_data 抛错：回滚已替换节
    -- （恢复原节表，原无节者移除键）并移除回填期间新增的节键，然后原样
    -- 重抛——整体弃置，不部分回填。load_data 对前置节表内部的既有内容改动
    -- 不作深回滚（game 驱动的失败会话经 game.lua teardown 整体弃置）。
    local prepared = {}
    for _, name in ipairs(backfill_order(defs, by_name)) do
        prepared[#prepared + 1] = {
            name = name,
            data = util.deepcopy(record.sections[name].data),
        }
    end
    local pre_keys = {}
    for name in pairs(state.sections) do
        pre_keys[name] = true
    end
    local replaced = {}
    local ok, err = pcall(function()
        for _, item in ipairs(prepared) do
            replaced[#replaced + 1] = { name = item.name, prev = state.sections[item.name] }
            state.sections[item.name] = item.data
            local handle = handles and handles[item.name] or nil
            if util.is_table(handle) and type(handle.load_data) == "function" then
                -- 独立深拷贝 data 作为入参，既保留原地型 load_data 的前置节视图，又避免清空型 load_data 踩踏自身输入
                handle.load_data(state, util.deepcopy(item.data))
            end
        end
    end)
    if not ok then
        for i = #replaced, 1, -1 do
            state.sections[replaced[i].name] = replaced[i].prev
        end
        for name in pairs(state.sections) do
            if not pre_keys[name] then
                state.sections[name] = nil
            end
        end
        error(err, 0)
    end

    return state
end

return M
