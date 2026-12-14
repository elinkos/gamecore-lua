# examples/multi_battle -- battle 生产入口无 GUI 最小示例

演示非测试宿主如何**直接使用** battle 生产入口 `kernel/multi/battle.lua` 完成
「装配 → 创建/运行 → 中途存档 → 恢复续局 → 结算」闭环。示例默认**显式零奖励**
（`content.battle` 不注入 `calculate`/`reward_sink` 时，缺省结算即 `{rewards={}}`），
不装配任何资源能力，零强制 MUD/story/clock/resources。

## 运行

```bash
# 本仓库标准宿主（lupa Lua 5.1，隔离安装于 tools/lupa-lua51，CWD 任意）
python -I examples/multi_battle/run_example.py

# 或任意 Lua 5.1 解释器（脚本自置 package.path，从自身位置推导项目根）
lua examples/multi_battle/battle_example.lua
```

成功输出以 `EXAMPLE-MULTI-BATTLE-PASS` 结尾（`run_example.py` 退出码 0；断言失败
退出码 1；缺 lupa 退出码 2）。

## 示例覆盖

- 场景 A：`multi.new_game{ capabilities = { battle_def }, ... }` → `handle:begin()` →
  `advance/act` 推进 → 中途 `game:save()` → `multi.restore(...)` 续局至终局 →
  `handle:settle()`。缺省零奖励（`{rewards={}}`）；`run_id` 由注入随机源真实生成
  （`battle-run-…`）；`battle_started` / `battle_ended` / `battle_settled` 恰一次。
- 场景 B：注入 `calculate`（宿主结算器）——奖励 `{coin=7}` **仅固化入账本**
  （无桥不伪造 `rewards_applied`，仍可 `completed`）。

## 注入资源奖励桥（reward_sink，可选）

battle 能力不静态依赖资源族；需要真实发放时由宿主**显式注入** `reward_sink` 桥，
并把 wallet/inventory/transact 三件显式装入同一会话：

```lua
local multi      = require("kernel.multi.game")
local battle_def = require("kernel.multi.battle")
local wallet_def    = require("kernel.multi.resources.wallet")
local inventory_def = require("kernel.multi.resources.inventory")
local transact_def  = require("kernel.multi.resources.transact")

local transact -- 前置声明：sink 闭包经 upvalue 捕获（Lua 作用域纪律）

local game = multi.new_game{
    game_id = "host-game",
    capabilities = { battle_def, wallet_def.def(), inventory_def.def(), transact_def.def() },
    content = {
        battle = {
            units = { -- 形状由 battle_machine.new_battle 校验
                { id = "hero",  team = 1, hp = 30, max_hp = 30, action_speed = 3, power = 7 },
                { id = "slime", team = 2, hp = 12, max_hp = 12, action_speed = 2, power = 3 },
            },
            completion = {
                win_conditions  = { { kind = "all_enemies_defeated" } },
                lose_conditions = { { kind = "player_team_defeated" } },
            },
            seed = 20261122,
            -- ① 结算器注入（缺省 = 显式零奖励 {rewards={}}；曲线全归宿主）：
            calculate = function(_bctx) return { rewards = { coin = 7 } } end,
            -- ② 资源奖励桥注入（有桥 win 才触发外部发放）：
            reward_sink = function(settlement)
                -- 经 transact 事务发放（结算拿到的是已固化快照，重试不重掷）
                return transact:run{
                    grant_currencies = {
                        coin = (settlement.rewards or {}).coin or 0,
                    },
                }
            end,
        },
        wallet    = { currencies = { coin = 0 } },
        inventory = { items = {} },
    },
    listeners = {},
}
transact = game:capability("transact")
```

握手语义（`settle()` 内建，宿主无需自己处理幂等）：

- `settle()` 对 win + 有桥：`pcall` 调用 `reward_sink(固化快照)` 后**必须查真实提交
  回执**（`kernel.multi.resources.txn_gate.receipt`，能力内已完成）——`committed=true`
  才置账本 `rewards_applied=true`，重试结算按位跳过 sink **禁止重发**（恰一次）；
- `committed=false`（业务 blocked）或回执 nil（sink 未触达事务）→ 不置位、外部零副作用，
  `settle` 返回 `blocked(rewards_not_committed)`，可重试重调 sink；
- 「先置 completed 丢奖励」路径被账本门禁（`battle_rewards_missing`）结构性封死；
- **恰一次边界如实声明**：恰一次保证以 `transact` 背书的 sink 为前提（事务回执为证）；
  非事务 sink 回执恒 nil，表现为「未提交、可重调」；跨进程分布式恰一次不在能力保证
  范围（由宿主外部系统幂等键承接）。

不注入 `reward_sink`（或不装资源能力）时：奖励仅入账本（场景 B 形态），
`rewards_applied=false`、不伪造已发放。

## 面速查

| 面 | 入口 |
|---|---|
| 生产入口 def | `require("kernel.multi.battle")`（模块表即 def：name="battle"/version=1/requires={}） |
| 装配会话 | `multi.new_game{ game_id=…, capabilities={…}, content={ battle={…} }, listeners={…} }` |
| content.battle 冻结键 | `units / completion / seed / max_ticks / calculate / reward_sink`（未知键响亮拒绝） |
| handle api | `begin / advance / act(kind,args) / view / settle / history_view`（冒号或点号皆可） |
| 存档 | `game:save()` / `multi.restore(record, { capabilities, content, … })`（节 "battle"） |
| 事件 | `battle_started` / `battle_ended{outcome}` / `battle_settled{run_id,outcome,settlement}` |
