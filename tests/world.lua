-- tests/world.lua -- 共享测试夹具：加载真实示例内容并构造引擎实例。

local H = require("tests.helpers")
local rpg = require("kernel.init")

local W = {}

function W.load_content()
    return {
        game_config = READER.decode("examples/guihe/content/game-config.json"),
        mud_rooms = READER.decode("examples/guihe/content/mud-rooms.json"),
        story_segments = READER.decode("examples/guihe/content/story/zyty-guihe.story.json"),
    }
end

-- 默认引擎：未初始化房间（ensure_initial_room 由各测试显式调用）。
function W.new_engine(opts)
    opts = opts or {}
    return rpg.new_session({
        content = opts.content or W.load_content(),
        placeholders = opts.placeholders,
        elapsed_years = opts.elapsed_years,
        listeners = opts.listeners,
    })
end

-- 完整走查到剧情 choice 提示的快捷路径：喝汤 + 问阿芦。
function W.walk_to_aflu_choice(engine)
    local res = engine:execute("go east")            -- 汤摊
    H.truthy(res.success, "移动到汤摊应成功: " .. tostring(res.message))
    res = engine:execute("drink drink_soup")         -- 喝汤（一次性，消耗 1 时辰）
    H.truthy(res.success, "喝汤应成功: " .. tostring(res.message))
    res = engine:execute("ask ask_soup_girl")        -- ask 命令 + id 目标
    H.truthy(res.success, "询问阿芦应成功: " .. tostring(res.message))
    H.truthy(res.story ~= nil and res.story.status == "prompt", "应进入剧情提示")
    local prompt = engine:get_pending_prompt()
    H.eq(prompt.kind, "dialogue", "第一提示是对白")
    res = engine:story_reply(prompt.prompt_id) -- 回应对白
    H.truthy(res.success, "回应对白应成功: " .. tostring(res.message))
    prompt = engine:get_pending_prompt()
    H.eq(prompt.kind, "choice", "第二提示是选择")
    return prompt
end

-- 回应直到剧情结束（choice 一律用 choice_index，默认 1）。返回最后一次 result。
function W.finish_story(engine, choice_index)
    choice_index = choice_index or 1
    local res = nil
    while engine:is_busy() do
        local prompt = engine:get_pending_prompt()
        if prompt == nil then
            H.fail("busy 状态但没有 pending 提示（内核不变式被破坏）")
        end
        if prompt.kind == "choice" then
            res = engine:story_reply(prompt.prompt_id, choice_index)
        else
            res = engine:story_reply(prompt.prompt_id)
        end
        H.truthy(res.success,
            "剧情回应应成功: code=" .. tostring(res.code) .. " msg=" .. tostring(res.message))
    end
    return res
end

return W
