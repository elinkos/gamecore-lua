-- kernel/multi/utility_ai.lua -- 确定性效用 AI 决策选择器（可单独调用或作为 multi 能力装配）。
-- 特点：零系统随机、归一化考量乘积、最低门槛 veto 与字节序确定性破平。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "utility_ai"
local M = {}

local function is_finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function clamp01(x)
    if x < 0 then return 0 end
    if x > 1 then return 1 end
    return x
end

function M.evaluate(candidates, context)
    if not util.is_array(candidates) then
        util.fail("invalid_argument", "utility_ai.evaluate 需要候选动作数组。")
    end
    local out = {}
    for i, cand in ipairs(candidates) do
        if not util.is_table(cand) or not util.is_nonempty_string(cand.id) then
            util.fail("invalid_argument", string.format("utility_ai candidates[%d] 必须含非空字符串 id。", i))
        end
        local base_weight = cand.base_weight == nil and 1.0 or cand.base_weight
        if not is_finite(base_weight) or base_weight < 0 then
            util.fail("invalid_argument", string.format("utility_ai candidates[%d].base_weight 非法。", i))
        end

        local considerations = cand.considerations or {}
        if not util.is_array(considerations) then
            util.fail("invalid_argument", string.format("utility_ai candidates[%d].considerations 必须是数组。", i))
        end

        local score = base_weight
        local eligible = base_weight > 0
        if eligible then
            for j, c in ipairs(considerations) do
                if not util.is_table(c) then
                    util.fail("invalid_argument", string.format("utility_ai[%s].considerations[%d] 必须是表。", cand.id, j))
                end
                local raw = type(c.eval) == "function" and c.eval(context) or c.score
                if not is_finite(raw) then
                    util.fail("invalid_argument", string.format("utility_ai[%s] consideration[%d] 返回非有限数。", cand.id, j))
                end
                local min_score = c.min_score == nil and 0 or c.min_score
                local weight = c.weight == nil and 1.0 or c.weight
                if not is_finite(min_score) or not is_finite(weight) or weight < 0 then
                    util.fail("invalid_argument", string.format("utility_ai[%s] consideration[%d] 参数非法。", cand.id, j))
                end
                local clamped = clamp01(raw)
                if clamped < min_score or clamped == 0 then
                    eligible = false
                    score = 0
                    break
                end
                local factor = (weight == 1.0) and clamped or (clamped ^ weight)
                score = score * factor
            end
        end

        out[#out + 1] = {
            id = cand.id,
            score = eligible and score or 0,
            eligible = eligible and score > 0,
        }
    end

    table.sort(out, function(a, b)
        if a.eligible ~= b.eligible then return a.eligible end
        if a.score ~= b.score then return a.score > b.score end
        return a.id < b.id
    end)
    return out
end

function M.decide(candidates, context)
    local ranked = M.evaluate(candidates, context)
    local top = ranked[1]
    if top and top.eligible then
        return top
    end
    return nil
end

function M.def(options)
    if options ~= nil and (type(options) ~= "table" or next(options) ~= nil) then
        util.fail("invalid_argument", "utility_ai.def 不接受配置参数。")
    end
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            util.expect(util.is_table(ctx) and util.is_table(ctx.state), "utility_ai setup 需要 ctx.state。")
            local session = ctx.state
            local sec = session_state.section_data(session, CAP_NAME)
            for k in pairs(sec) do sec[k] = nil end
            local handle = {}
            function handle.evaluate(first, second, third)
                local cands, cctx = first, second
                if first == handle then cands, cctx = second, third end
                return M.evaluate(cands, cctx)
            end
            function handle.decide(first, second, third)
                local cands, cctx = first, second
                if first == handle then cands, cctx = second, third end
                return M.decide(cands, cctx)
            end
            function handle.save_data() return {} end
            function handle.validate(first, second)
                local data = (first == handle) and second or first
                if not util.is_table(data) or next(data) ~= nil then
                    return "utility_ai 存档 data 必须为空表。"
                end
                return nil
            end
            function handle.load_data(first, second, third)
                local st, data = first, second
                if first == handle then st, data = second, third end
                util.expect(util.is_table(st) and util.is_table(data), "utility_ai load_data 需要表参数。")
                local s = session_state.section_data(st, CAP_NAME)
                for k in pairs(s) do s[k] = nil end
            end
            return handle
        end,
    }
end

return M
