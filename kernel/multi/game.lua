-- kernel/multi/game.lua -- 多游戏类型通用会话入口（新底座，任务 A）。
-- 合同：.zcode/multi-game-contract.md §3.4（入口与生命周期）/ §3.5（存档格式与坏档契约）。
-- 硬约束（§3.4）：只 require kernel/multi/* 与 kernel/util.lua；禁止 require kernel/init、
-- state、content_loader、save_service、mud_engine、mud_conditions、story_engine、
-- story_predicates、clock、time_keys。content 原样入 ctx，不做三文档校验。
-- 验收基线：require 本模块后 package.loaded 中上述 legacy 模块键均为 nil（真独立）。
--
-- 存档组包与坏档校验委托 save_sections（任务 B，签名见其文件头）：
--   game:save()    -> save_sections.export(state, game_id, defs, handles)
--   multi.restore  -> save_sections.restore(record, state, game_id, defs, handles, content)
--     逐条 fail("save_invalid")，校验全过后由其回填 state.sections（节深拷贝替换 +
--     可选 load_data 对账），game.lua 不再二次回填。

local util = require("kernel.util")
local capability = require("kernel.multi.capability")
local session_state = require("kernel.multi.session_state")
local save_sections = require("kernel.multi.save_sections")

local M = {}

------------------------------------------------------------------
-- 内部工具
------------------------------------------------------------------

local function noop() end

-- 归一 log 为 {info,warn,error}（缺级补 noop，不改动调用方传入的表）。
local function normalize_log(log)
    local out = {}
    for _, level in ipairs({ "info", "warn", "error" }) do
        local fn = nil
        if type(log) == "table" then
            fn = log[level]
        end
        if type(fn) ~= "function" then
            fn = noop
        end
        out[level] = fn
    end
    return out
end

local function check_content(content)
    if content ~= nil and type(content) ~= "table" then
        util.fail("invalid_argument", "options.content 必须是表或 nil（底座不校验内容结构）。")
    end
    return content
end

local function check_listeners(listeners)
    if listeners == nil then
        return {}
    end
    if not util.is_array(listeners) then
        util.fail("invalid_argument", "options.listeners 必须是函数数组或 nil。")
    end
    for _, fn in ipairs(listeners) do
        if type(fn) ~= "function" then
            util.fail("invalid_argument", "options.listeners 条目必须是函数。")
        end
    end
    return listeners
end

-- 注册全部 def（注册期校验：duplicate/unknown/cycle）。def_list 收 capability.register
-- 的注册快照（加固）：save_sections.export/restore 对 name/version/requires 的读取与
-- 宿主后续对原 def 表的改动隔离；setup 等函数字段保持引用（ask：函数引用可接受）。
local function register_defs(defs)
    if type(defs) ~= "table" or not util.is_array(defs) then
        util.fail("invalid_argument", "options.capabilities 必须是 def 数组。")
    end
    local registry = capability.new()
    local def_list = {}
    for _, def in ipairs(defs) do
        capability.register(registry, def)
        def_list[#def_list + 1] = registry._defs[def.name]
    end
    return registry, def_list
end

-- 逆 setup 序逐能力 teardown；单个 teardown 抛错不中断其余，返回首个错误（或 nil）。
local function teardown_all(game)
    local first_err = nil
    for i = #game._order, 1, -1 do
        local handle = game._handles[game._order[i]]
        if type(handle) == "table" and type(handle.teardown) == "function" then
            local ok, err = pcall(handle.teardown)
            if not ok and first_err == nil then
                first_err = err
            end
        end
    end
    return first_err
end

------------------------------------------------------------------
-- 会话对象
------------------------------------------------------------------

local Game = {}
Game.__index = Game

-- 依赖注入门面（§3.1 ctx.capability 与本方法同源）。未注册/未完成 setup 一律
-- unknown_capability（§5.2：capability("nope") → unknown_capability）。
function Game:capability(name)
    local handle = self._handles[name]
    if handle == nil then
        util.fail("unknown_capability", "能力未注册或尚未完成 setup：" .. tostring(name))
    end
    return handle
end

function Game:game_id()
    return self._game_id
end

function Game:on_event(fn)
    if type(fn) ~= "function" then
        util.fail("invalid_argument", "on_event 需要监听函数。")
    end
    session_state.on_event(self._state, fn)
end

-- 通用事件：直走 session_state 总线，不绑任何 RPG 事件名（§5.4）。
function Game:publish(event, payload)
    session_state.publish(self._state, event, payload)
end

-- 关停：逆 setup 序逐能力 teardown（§5.3 验收项）。幂等；teardown 抛错在全部
-- 跑完后重抛首个，保证记录调用序的 fixture 能观察到完整逆序。
function Game:shutdown()
    if self._closed then
        return
    end
    self._closed = true
    local first_err = teardown_all(self)
    if first_err ~= nil then
        error(first_err, 0)
    end
end

-- 导出存档（§3.5）：委托 save_sections.export 组包（record 形状、能力名字节序、
-- data 深拷贝自持；缺 save_data 的能力回退为其私有节深拷贝，仍缺省为空表）。
function Game:save()
    return save_sections.export(self._state, self._game_id, self._def_list, self._handles)
end

------------------------------------------------------------------
-- 会话装配
------------------------------------------------------------------

-- 注册 → session_state → 登记 listeners → 按 setup_order 逐能力 setup（§3.4）。
-- 某 setup 抛错：逆序 teardown 已完成者后重抛原始错误。
local function build_session(defs, game_id, content, log_options, listeners)
    local registry, def_list = register_defs(defs)
    local state = session_state.new()
    local log = normalize_log(log_options)

    local game = setmetatable({
        _def_list = def_list, -- 注册快照数组（save_sections 按其取 name/version/requires）
        _handles = {},        -- name -> setup 返回的 handle
        _order = {},          -- setup 完成序（= setup_order；teardown 逆序依据）
        _state = state,
        _content = content,   -- 原样持有，不复制不校验（§3.4）
        _log = log,
        _game_id = game_id,
        _closed = false,
    }, Game)

    -- ctx（§3.1）：capability 门面只可见已完成 setup 的能力
    -- （setup_order 保证 requires 先行，依赖方 setup 时其依赖必然就绪）。
    local ctx = {
        state = state,
        content = content,
        log = log,
        capability = function(name)
            return game:capability(name)
        end,
    }

    for _, fn in ipairs(listeners) do
        session_state.on_event(state, fn)
    end

    local order = capability.setup_order(registry)
    for _, name in ipairs(order) do
        local def = capability.get(registry, name)
        local ok, result = pcall(def.setup, ctx)
        if not ok then
            teardown_all(game)
            error(result, 0) -- 重抛 setup 原始错误（保持 {code,message} 原样）
        end
        if type(result) ~= "table" then
            teardown_all(game)
            util.fail("invalid_argument", "能力 " .. name .. " 的 setup 必须返回 handle 表。")
        end
        game._handles[name] = result
        game._order[#game._order + 1] = name
    end

    return game
end

------------------------------------------------------------------
-- 公开入口（§3.4）
------------------------------------------------------------------

-- multi.new_game{ game_id=非空串, capabilities={def...}, content=表或nil, log=或nil,
--   listeners={fn...} } -> game。game_id 缺失/非非空串 fail("invalid_argument")。
function M.new_game(options)
    if type(options) ~= "table" then
        util.fail("invalid_argument", "new_game 需要 options 表。")
    end
    if not util.is_nonempty_string(options.game_id) then
        util.fail("invalid_argument", "new_game 需要 options.game_id（非空字符串）。")
    end
    return build_session(
        options.capabilities,
        options.game_id,
        check_content(options.content),
        options.log,
        check_listeners(options.listeners))
end

-- multi.restore(record, { capabilities, log, listeners }) -> game。
-- 会话身份（加固归一）：显式 options.game_id 优先且必须是非空字符串（调用方参数
-- 错误 → invalid_argument）；缺省派生自 record.game_id，缺失或非法属坏档 →
-- save_invalid（§3.5，坏档与调用方错误不再混用错误码）。options.content 同为可选
-- （validate(data, content) 用；缺省 nil，与 §3.4 冻结签名兼容）。流程：身份归一 →
-- 注册+setup 完成 handles 后调 save_sections.restore 做 §3.5 全部坏档校验并按依赖
-- 拓扑序回填；失败则回滚 teardown 全部已 setup 能力后重抛。
function M.restore(record, options)
    if type(options) ~= "table" then
        util.fail("invalid_argument", "restore 需要 options 表。")
    end
    if type(record) ~= "table" then
        -- §3.5 首分支"record 非表 → save_invalid"。会话身份默认派生自
        -- record.game_id，record 非表时无从派生；若不在此拦截，该分支会被
        -- save_sections.restore 的 game_id 前置校验以 invalid_argument 抢先。
        util.fail("save_invalid", "存档 record 必须是表，实际 " .. type(record) .. "。")
    end
    local game_id = options.game_id
    if game_id == nil then
        -- 缺省派生自存档（加固）：record.game_id 缺失或非非空字符串属坏档，
        -- 统一 save_invalid（§3.5），不再落入 save_sections.restore 的
        -- game_id 前置 util.expect 以 invalid_argument 抢先、混淆坏档与调用方错误。
        if not util.is_nonempty_string(record.game_id) then
            util.fail("save_invalid", string.format(
                "存档 game_id 必须是非空字符串（record.game_id），实际 %s。",
                tostring(record.game_id)))
        end
        game_id = record.game_id
    elseif not util.is_nonempty_string(game_id) then
        -- 显式 options.game_id 是调用方参数：非法仍 invalid_argument（调用方用错，
        -- 与坏档 save_invalid 分开；在 build_session 之前拦截，避免无谓装配）。
        util.fail("invalid_argument", string.format(
            "options.game_id 必须是非空字符串，实际 %s。", tostring(game_id)))
    end

    local game = build_session(
        options.capabilities,
        game_id,
        check_content(options.content),
        options.log,
        check_listeners(options.listeners))

    -- save_sections.restore 的回填把同一张深拷贝表既放入 state.sections[name]、又作为
    -- data 传给 handle.load_data(state, data)。清空-重填型 load_data（任务C fixture 即
    -- 如此：先清节再逐键拷贝 data）会把共享表连同 data 一起清空。此处在 game.lua 侧
    -- 打断别名：load_data 收到独立深拷贝（内容不变、身份独立），validate 原样透传。
    -- 传参形状仍是 { [能力名]=handle 形表 }，save_sections 的取值逻辑不受影响。
    local restore_handles = {}
    for name, handle in pairs(game._handles) do
        local entry = {}
        if type(handle.validate) == "function" then
            entry.validate = handle.validate
        end
        if type(handle.load_data) == "function" then
            local load = handle.load_data
            entry.load_data = function(st, d)
                return load(st, util.deepcopy(d))
            end
        end
        restore_handles[name] = entry
    end

    local ok, err = pcall(save_sections.restore,
        record, game._state, game._game_id, game._def_list, restore_handles, game._content)
    if not ok then
        teardown_all(game)
        error(err, 0)
    end
    return game
end

return M
