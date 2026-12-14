-- kernel/story_predicates.lua -- 剧情分支谓词（严格旗标语义；A 批新增）。
--
-- 与 MUD 条件的宽松旗标语义分离：剧情侧仅认 boolean true（对齐 C#
-- StoryStatePredicates.cs:40-44 的 TryGetVariable && Kind==Boolean && Boolean；
-- not_has_flag 为其反，:46-47）。MUD 条件仍走宽松 state_mod.has_flag
-- （kernel/state.lua:81-90，对齐 MudActionRuleService.cs:283-291 的非布尔视为真），
-- 两侧互不影响。本模块纯读状态：不发事件、不写状态。

local util = require("kernel.util")
local time_keys = require("kernel.time_keys")

local M = {}

-- 谓词名 -> 参数个数（冻结接口；任务 C 接线 content_loader.M.STORY_PREDS）。
M.REGISTRY = {
    has_flag = 1,
    not_has_flag = 1,
    has_time_key = 1,
    not_has_time_key = 1,
}

-- 严格旗标：仅 boolean true 为真；nil / number / string / false 均为假。
-- （对齐 StoryStatePredicates.cs:40-44。save_service.lua:102-112 恢复接受
-- number/string 变量，恢复后剧情 branch has_flag 由真变假，属契约内缺陷修正；
-- MUD 条件对同一状态仍宽松为真——分离对照见 tests/test_story_flags_jump.lua。）
function M.has_flag(state, name)
    return state.story.variables[name] == true
end

-- when 为规范化条件表 {kind="pred", name=..., args={...}}（content_loader.load_when
-- 装配；手搭内容同形）。非 pred 形式一律为假（同原 story_engine.evaluate_when 的
-- nil / 非 pred 防御）。
function M.evaluate(when, state)
    if type(when) ~= "table" or when.kind ~= "pred" then
        return false
    end
    local name = when.name
    if name == "has_flag" then
        return M.has_flag(state, when.args[1])
    elseif name == "not_has_flag" then
        return not M.has_flag(state, when.args[1])
    elseif name == "has_time_key" then
        -- 谓词仅按键存在性判断（对齐 C# StoryStatePredicates.cs:34-38）。
        return time_keys.has(state, when.args[1])
    elseif name == "not_has_time_key" then
        return not time_keys.has(state, when.args[1])
    end
    -- 未知谓词在加载期已拒绝（加载器接线后 REGISTRY 收 not_has_flag/jump 等）；
    -- 到达此处属于内核缺陷或宿主误用。
    util.fail("invalid_argument", "未知谓词：" .. tostring(name))
end

return M
