-- kernel/multi/localization.lua -- 跨引擎通用多语言本地化解析能力。
-- 支持语种切换、回退链查找、{key} 与 $key$ 参数插值，以及当前语种随存档持久化。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "localization"
local DEF_OPT_KEYS = { locale = true, fallback_chain = true, strict = true }

local setup
local M = {}

local function normalize_opts(options)
    local out = { locale = nil, fallback_chain = nil, strict = false }
    if options == nil then return out end
    if type(options) ~= "table" then
        util.fail("invalid_argument", "localization.def 需要 options 表或 nil。")
    end
    for k in pairs(options) do
        if not DEF_OPT_KEYS[k] then
            util.fail("invalid_argument", "localization.def 含未知键：" .. tostring(k))
        end
    end
    if options.locale ~= nil then
        util.expect(util.is_nonempty_string(options.locale), "localization options.locale 必须是非空字符串。")
        out.locale = options.locale
    end
    if options.fallback_chain ~= nil then
        util.expect(util.is_array(options.fallback_chain), "localization options.fallback_chain 必须是数组。")
        for i, loc in ipairs(options.fallback_chain) do
            util.expect(util.is_nonempty_string(loc), string.format("localization options.fallback_chain[%d] 必须是非空字符串。", i))
        end
        out.fallback_chain = util.deepcopy(options.fallback_chain)
    end
    if options.strict ~= nil then
        util.expect(type(options.strict) == "boolean", "localization options.strict 必须是 boolean。")
        out.strict = options.strict
    end
    return out
end

-- 单遍扫描插值，防止参数值内含 $other$ / {other} 被二次展开造成注入
local function interpolate(template, params)
    if type(params) ~= "table" or (not string.find(template, "{", 1, true) and not string.find(template, "$", 1, true)) then
        return template
    end
    local parts = nil
    local len = #template
    local i = 1
    local plain_start = 1
    while i <= len do
        local ch = string.sub(template, i, i)
        if ch == "{" or ch == "$" then
            local close = (ch == "{") and "}" or "$"
            local s_end = string.find(template, close, i + 1, true)
            if s_end ~= nil and s_end > i + 1 then
                local key = string.sub(template, i + 1, s_end - 1)
                if string.match(key, "^[A-Za-z0-9_%.%-]+$") then
                    local v = params[key]
                    if v ~= nil then
                        if parts == nil then parts = {} end
                        if i > plain_start then
                            parts[#parts + 1] = string.sub(template, plain_start, i - 1)
                        end
                        parts[#parts + 1] = tostring(v)
                        i = s_end + 1
                        plain_start = i
                    else
                        i = i + 1
                    end
                else
                    i = i + 1
                end
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    if parts == nil then
        return template
    end
    if plain_start <= len then
        parts[#parts + 1] = string.sub(template, plain_start, len)
    end
    return table.concat(parts)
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

setup = function(ctx, opts)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "localization setup 需要 ctx.state。")
    local session = ctx.state
    local cfg = ctx.content and ctx.content.localization or nil
    if not util.is_table(cfg) or not util.is_table(cfg.locales) then
        util.fail("content_invalid", "content.localization 必须包含 locales 映射表。")
    end

    local locales = {}
    local available = {}
    for loc, entries in pairs(cfg.locales) do
        if not util.is_nonempty_string(loc) or not util.is_table(entries) then
            util.fail("content_invalid", "content.localization.locales 条目必须为语种名 -> 键值表。")
        end
        local copy = {}
        for k, v in pairs(entries) do
            if not util.is_nonempty_string(k) or type(v) ~= "string" then
                util.fail("content_invalid", string.format("localization[%s][%s] 必须是字符串。", loc, tostring(k)))
            end
            copy[k] = v
        end
        locales[loc] = copy
        available[#available + 1] = loc
    end
    table.sort(available)
    if #available == 0 then
        util.fail("content_invalid", "content.localization.locales 不能为空。")
    end

    local fallback_chain = opts.fallback_chain
    if fallback_chain == nil and cfg.fallback_chain ~= nil then
        if not util.is_array(cfg.fallback_chain) then
            util.fail("content_invalid", "localization.fallback_chain 必须是数组。")
        end
        for i, loc in ipairs(cfg.fallback_chain) do
            if not util.is_nonempty_string(loc) then
                util.fail("content_invalid", string.format("localization.fallback_chain[%d] 必须是非空字符串。", i))
            end
        end
        fallback_chain = util.deepcopy(cfg.fallback_chain)
    end
    fallback_chain = fallback_chain or {}

    local initial_locale = opts.locale or cfg.default_locale or available[1]
    if not locales[initial_locale] then
        util.fail("invalid_argument", "localization 初始语种不存在：" .. tostring(initial_locale))
    end

    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end
    sec.locale = initial_locale

    local function data_tbl(st)
        return session_state.section_data(st or session, CAP_NAME)
    end

    local function resolve_raw(active_locale, key)
        local primary = locales[active_locale]
        if primary and primary[key] ~= nil then
            return primary[key]
        end
        for _, fb in ipairs(fallback_chain) do
            if fb ~= active_locale and locales[fb] and locales[fb][key] ~= nil then
                return locales[fb][key]
            end
        end
        return nil
    end

    local handle = {}
    local function arg1(a, b) if a == handle then return b end return a end
    local function arg2(a, b, c) if a == handle then return b, c end return a, b end

    function handle.locale()
        return data_tbl().locale
    end

    function handle.available_locales()
        return util.deepcopy(available)
    end

    function handle.set_locale(first, second)
        local loc = arg1(first, second)
        if not util.is_nonempty_string(loc) or not locales[loc] then
            util.fail("unknown_locale", "未知语种：" .. tostring(loc))
        end
        data_tbl().locale = loc
        session_state.publish(session, "locale_changed", { locale = loc })
        return loc
    end

    function handle.has(first, second)
        local key = arg1(first, second)
        if not util.is_nonempty_string(key) then
            util.fail("invalid_argument", "localization:has 需要非空键。")
        end
        return resolve_raw(data_tbl().locale, key) ~= nil
    end

    function handle.t(first, second, third)
        local key, params = arg2(first, second, third)
        if not util.is_nonempty_string(key) then
            util.fail("invalid_argument", "localization:t 需要非空字符串键。")
        end
        local active = data_tbl().locale
        local raw = resolve_raw(active, key)
        if raw == nil then
            if opts.strict then
                util.fail("missing_localization_key", string.format("语种 %s 缺失键：%s。", active, key))
            end
            return "[" .. key .. "]"
        end
        return interpolate(raw, params)
    end

    function handle.save_data(first, second)
        local st = arg1(first, second) or session
        return { locale = data_tbl(st).locale }
    end

    function handle.validate(first, second)
        local data = arg1(first, second)
        if not util.is_table(data) then
            return "localization 存档 data 必须是表。"
        end
        for k in pairs(data) do
            if k ~= "locale" then
                return "localization 存档含未知键：" .. tostring(k)
            end
        end
        if not util.is_nonempty_string(data.locale) or not locales[data.locale] then
            return "localization.locale 引用了未定义语种：" .. tostring(data.locale)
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
        s.locale = data.locale
    end

    return handle
end

return M
