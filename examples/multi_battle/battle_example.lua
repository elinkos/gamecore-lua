-- examples/multi_battle/battle_example.lua -- battle 生产入口无 GUI 最小示例。
-- 直接运行（任选其一）：
--   python -I examples/multi_battle/run_example.py          -- lupa Lua 5.1 宿主（本仓库标准宿主）
--   lua examples/multi_battle/battle_example.lua            -- 任意 Lua 5.1 解释器（脚本自置 package.path）
-- 依赖面：只 require kernel/multi/game + kernel/multi/battle（生产入口）；零 tests.*
-- 依赖（不依赖 tests/helpers）、零 GUI、零 MUD/story/clock/resources 强制。
-- 示例覆盖：生产入口装配 → 创建/运行 → 中途存档 → 恢复续局 → 结算（缺省=显式零奖励）；
-- 另附 calculate 注入场景（奖励仅入账本）。资源奖励桥（reward_sink）注入方法见本目录
-- README.md「注入资源奖励桥」一节（本示例默认零奖励，不装配资源能力）。

-- 从本文件位置推导项目根（examples/multi_battle 的上两级），不依赖 CWD。
local src = debug.getinfo(1, "S").source:gsub("^@", "")
local here = src:match("^(.*)[/\\][^/\\]+$") or "."
local examples_dir = here:match("^(.*)[/\\][^/\\]+$") or ".."
local root = examples_dir:match("^(.*)[/\\][^/\\]+$") or "../.."
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

local multi = require("kernel.multi.game")
local battle_def = require("kernel.multi.battle") -- 生产入口：require 即取 def，直装直用

-- 本地最小断言（示例自检；失败即抛错，run_example.py 以退出码如实上报）。
local function expect(cond, msg)
    if not cond then
        error("示例断言失败: " .. tostring(msg), 0)
    end
end

local function say(text)
    io.write(text, "\n")
end

-- 1v1 标准阵：hero（速 3 力 7）对 slime（速 2 血 12）——缺省伤害=零随机直伤 power。
local function std_units()
    return {
        { id = "hero", team = 1, hp = 30, max_hp = 30, action_speed = 3, power = 7 },
        { id = "slime", team = 2, hp = 12, max_hp = 12, action_speed = 2, power = 3 },
    }
end

local function std_completion()
    return {
        win_conditions = { { kind = "all_enemies_defeated" } },
        lose_conditions = { { kind = "player_team_defeated" } },
    }
end

-- 有界驱动至终局：行动中当前行动者 attack、其余 wait 让位；等待态 advance。
local function drive_until_ended(handle, attacker, target)
    for _ = 1, 500 do
        local v = handle.view()
        if v ~= nil and v.phase == "ended" then
            return
        end
        if v.phase == "action" then
            local acting = v.acting_unit_id
            if acting == attacker then
                handle.act("attack", { unit_id = attacker, target_id = target })
            else
                handle.act("wait", { unit_id = acting })
            end
        else
            handle.advance()
        end
    end
    error("示例驱动 500 步未终局（有界防护）", 0)
end

------------------------------------------------------------------
-- 场景 A：缺省显式零奖励 + 中途存读续局（无资源能力、无奖励桥）
------------------------------------------------------------------

say("== 场景 A：生产入口装配 → 运行 → 中途存档 → 恢复续局 → 结算 ==")

local content_a = {
    battle = {
        units = std_units(),
        completion = std_completion(),
        seed = 20261122,
        -- 本场景不注入 calculate / reward_sink：缺省=显式零奖励（结算 {rewards={}}），
        -- 战斗仍完整可玩可结算——资源奖励桥纯属可选（README.md 有注入方法）。
    },
}

local game_a = multi.new_game{
    game_id = "example-battle",
    capabilities = { battle_def }, -- 只装 battle：零强制 MUD/story/clock/resources
    content = content_a,
    listeners = { function(event, _payload)
        say("  [事件] " .. tostring(event))
    end },
}

local handle_a = game_a:capability("battle")
local begun = handle_a:begin()
expect(begun.success == true, "begin 应成功: " .. tostring(begun and begun.message))
say("  战斗开始（begin 成功）")

-- 推进并攻击一次后中途中断存档。
handle_a:advance()
handle_a:act("attack", { unit_id = "hero", target_id = "slime" })
local record = game_a:save()
expect(record.format == "multi-game" and record.sections.battle.version == 1,
    "game:save 应产出 multi-game 存档（battle 节 version=1）")
say("  已存档（中途保存，game:save）")

-- 恢复到新会话并续局至终局。
local game_a2 = multi.restore(record, {
    game_id = "example-battle",
    capabilities = { battle_def },
    content = content_a,
    listeners = { function(event, _payload)
        say("  [事件·恢复会话] " .. tostring(event))
    end },
})
local handle_a2 = game_a2:capability("battle")
drive_until_ended(handle_a2, "hero", "slime")
local view = handle_a2:view()
expect(view.outcome == "win", "续局应 win，实际 " .. tostring(view.outcome))
say("  续局至终局：outcome=" .. tostring(view.outcome))

local settled = handle_a2:settle()
expect(settled.success == true, "结算应成功: " .. tostring(settled and settled.message))
expect(type(settled.run_id) == "string" and settled.run_id:find("^battle%-run%-") ~= nil,
    "run_id 应为注入源真实生成: " .. tostring(settled.run_id))
expect(settled.status == "completed", "结算应 completed")
expect(type(settled.rewards) == "table" and next(settled.rewards) == nil,
    "缺省结算应为显式零奖励空映射 {rewards={}}")
say("  结算完成: run_id=" .. tostring(settled.run_id)
    .. " status=" .. tostring(settled.status)
    .. " 奖励=零奖励（缺省显式零奖励 {rewards={}}，无桥不入账）")

------------------------------------------------------------------
-- 场景 B：calculate 注入（宿主结算器）——奖励仅入账本（仍未装配资源能力）
------------------------------------------------------------------

say("== 场景 B：calculate 注入 → 奖励入账本（无桥：不伪造已发放）==")

local game_b = multi.new_game{
    game_id = "example-battle-calc",
    capabilities = { battle_def },
    content = {
        battle = {
            units = std_units(),
            completion = std_completion(),
            seed = 20261122,
            calculate = function(_bctx) -- 宿主结算器注入点（缺省=显式零奖励）
                return { rewards = { coin = 7 } }
            end,
        },
    },
    listeners = {},
}
local handle_b = game_b:capability("battle")
handle_b:begin()
drive_until_ended(handle_b, "hero", "slime")
local settled_b = handle_b:settle()
expect(settled_b.success == true, "场景 B 结算应成功: " .. tostring(settled_b and settled_b.message))
local entry_b = handle_b:history_view().entry
expect(entry_b ~= nil and entry_b.status == "completed", "场景 B 应 completed")
expect(entry_b.rewards ~= nil and entry_b.rewards.coin == 7, "奖励应固化入账本 coin=7")
expect(entry_b.rewards_applied == false,
    "无桥 win 不得伪造 rewards_applied=true（外部发放未发生）")
say("  结算完成: 奖励仅入账本 coin=7（rewards_applied=false；装配资源能力后经"
    .. " reward_sink 桥真实发放——见 README.md）")

say("EXAMPLE-MULTI-BATTLE-PASS")
