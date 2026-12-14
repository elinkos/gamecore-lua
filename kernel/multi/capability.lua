-- kernel/multi/capability.lua -- 能力注册表（多游戏通用底座，任务 A）。
-- 合同：.zcode/multi-game-contract.md §3.1（def 形状）/ §3.2（注册期校验与拓扑序）。
-- 硬约束（§3.4）：本目录只允许 require kernel/multi/* 与 kernel/util.lua，禁止引入
-- kernel/init、state、content_loader、save_service、mud_engine、mud_conditions、
-- story_engine、story_predicates、clock、time_keys 等 legacy RPG 模块。

local util = require("kernel.util")

local M = {}

------------------------------------------------------------------
-- 注册表
------------------------------------------------------------------

-- new() -> registry。_defs: name -> def；_order: 注册序（拓扑平局依据）。
function M.new()
    return {
        _defs = {},
        _order = {},
    }
end

-- def 形状校验（§3.1）。形状不符属能力作者 API 用错 → invalid_argument；
-- 语义冲突（重复/未注册/环）才用 §3.2 的三个专用错误码。
local function check_def(def)
    if type(def) ~= "table" then
        util.fail("invalid_argument", "register 需要 def 表。")
    end
    if not util.is_nonempty_string(def.name) then
        util.fail("invalid_argument", "def.name 必须是非空字符串。")
    end
    if not util.is_integer(def.version) or def.version < 1 then
        util.fail("invalid_argument", "def.version 必须是正整数。")
    end
    if def.requires ~= nil and type(def.requires) ~= "table" then
        util.fail("invalid_argument", "def.requires 必须是能力名数组或 nil。")
    end
    if type(def.setup) ~= "function" then
        util.fail("invalid_argument", "def.setup 必须是函数（setup(ctx)->handle）。")
    end
end

-- 环守卫：沿已注册能力的 requires 链回走，判断能否回到 target。
-- 注册期 requires 只能引用更早已注册的名字，除自依赖外理论上构不成环；
-- 此守卫保证任何注册序列下"环 → capability_cycle"都成立。
local function chain_reaches(registry, target, name, visited)
    if name == target then
        return true
    end
    if visited[name] then
        return false
    end
    visited[name] = true
    local def = registry._defs[name]
    if def == nil then
        return false
    end
    for _, dep in ipairs(def.requires or {}) do
        if chain_reaches(registry, target, dep, visited) then
            return true
        end
    end
    return false
end

-- register(registry, def)：注册期即校验（§3.2）。
-- name 重复 fail("duplicate_capability")；requires 引用未注册名 fail("unknown_capability")；
-- 自依赖/环 fail("capability_cycle")。注册即对 def 结构字段快照（加固，见下），
-- registry.get 返回快照而非原 def 表。
function M.register(registry, def)
    if type(registry) ~= "table" then
        util.fail("invalid_argument", "register 需要 registry 表（先 capability.new()）。")
    end
    check_def(def)
    if registry._defs[def.name] ~= nil then
        util.fail("duplicate_capability", "能力重复注册：" .. def.name)
    end

    local deps = {}
    local seen = {}
    for _, dep in ipairs(def.requires or {}) do
        if not util.is_nonempty_string(dep) then
            util.fail("invalid_argument", "def.requires 条目必须是非空字符串：" .. tostring(dep))
        end
        if dep == def.name then
            util.fail("capability_cycle", "能力自依赖构成环：" .. def.name)
        end
        if not seen[dep] then
            seen[dep] = true
            deps[#deps + 1] = dep
        end
    end
    for _, dep in ipairs(deps) do
        if registry._defs[dep] == nil then
            util.fail("unknown_capability", "requires 引用未注册能力：" .. dep)
        end
        if chain_reaches(registry, def.name, dep, {}) then
            util.fail("capability_cycle",
                "能力依赖构成环：" .. def.name .. " 经 " .. dep .. " 回指自身")
        end
    end

    -- 注册即快照（加固）：registry 只持有结构字段（name/version/requires）的注册时
    -- 副本，setup 保持函数引用（ask：函数引用可接受）。宿主在注册后改动原 def 表，
    -- 不再影响注册表的 requires 读取（setup_order/环检测/回填拓扑）或下游
    -- save_sections 对 name/version 的读取——现有会话与其存档不被污染。
    registry._defs[def.name] = {
        name = def.name,
        version = def.version,
        requires = util.deepcopy(def.requires),
        setup = def.setup,
    }
    registry._order[#registry._order + 1] = def.name
end

-- get(registry, name)：未注册 fail("unknown_capability")，返回 def。
function M.get(registry, name)
    if type(registry) ~= "table" then
        util.fail("invalid_argument", "get 需要 registry 表。")
    end
    local def = registry._defs[name]
    if def == nil then
        util.fail("unknown_capability", "能力未注册：" .. tostring(name))
    end
    return def
end

-- setup_order(registry) -> {name...}：依赖先行拓扑序，平局按注册序（§3.2）。
-- Kahn 变体：每轮按注册序扫描取第一个入度 0 的能力，天然满足平局规则。
function M.setup_order(registry)
    if type(registry) ~= "table" then
        util.fail("invalid_argument", "setup_order 需要 registry 表。")
    end

    local indegree = {}
    local dependents = {} -- dep -> 依赖它的能力名数组
    for _, name in ipairs(registry._order) do
        local seen = {}
        local count = 0
        for _, dep in ipairs(registry._defs[name].requires or {}) do
            if not seen[dep] then
                seen[dep] = true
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

    local order = {}
    local placed = {}
    while #order < #registry._order do
        local picked = nil
        for _, name in ipairs(registry._order) do
            if not placed[name] and indegree[name] == 0 then
                picked = name
                break
            end
        end
        if picked == nil then
            util.fail("capability_cycle", "能力依赖图存在环，无法产出 setup 序。")
        end
        placed[picked] = true
        order[#order + 1] = picked
        for _, next_name in ipairs(dependents[picked] or {}) do
            indegree[next_name] = indegree[next_name] - 1
        end
    end
    return order
end

return M
