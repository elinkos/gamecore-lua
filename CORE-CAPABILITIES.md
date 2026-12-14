# CORE-CAPABILITIES.md — 多游戏类型通用核心能力覆盖矩阵（截至 2026-11-22 本批）

核查口径（先声明，防误读）：
- 证据分三类标注：**[实读]**=本轮实读代码/文件；**[转述]**=各批 handoff/合同记录的既有验收实跑结论，本轮未复跑；**[未跑]**=本轮按 ask 未执行任何测试，1038 全绿（BATTLE-HANDOFF.md §4 最后一道全套门禁）只说明回归未破，**不构成能力全覆盖证明**。
- C#（`iml/src/...`）为行为参照，不逐细节强制一致；凡「能力子集/未实现」均以合同明令裁剪或在案缺口为准，不虚称迁移完成。
- 状态分级：**生产可用**（正式入口+存读+验收在案）／**仅测试装配**（def/接线只存在于 tests/fixtures，正式入口缺席）／**能力子集**（核心面可用，相对 C# 明确缺面）／**未实现**。

## 0. 一览矩阵

| 域 | 状态 | 正式入口 | 关键证据 [实读] |
| --- | --- | --- | --- |
| 通用底座（multi 四件） | 生产可用 | `multi.new_game/restore` | `kernel/multi/game.lua:210/232`；`capability/save_sections/session_state.lua`；回填拓扑序+整体回滚（MULTI-GAME-HANDOFF §7.2）；legacy 门面并存（`kernel/init.lua`） |
| 剧情表达式 | 生产可用，相对 C# 为能力子集 | `kernel/expr`+`story.def` | parser/evaluator/init；C# 二元算子全集对齐（EXPRESSION-HANDOFF §4 对证 `StoryCompiler.cs:359-369`）；story 装配 `kernel/multi/story_content.lua:132-157`（pred/expr 双格式）、`story.lua:86,101-102` |
| 资源事务 | 生产可用，子集 | `wallet/inventory/transact/rules/expression.def` | 原子三段 `resources/transact.lua`；PLAN_KEYS 四键 `transact.lua:99-101`；2^53-1 三写入口闭合（RESOURCES-HANDOFF §5）；负向条件 not_have_items（RESOURCE-CONSUMPTION §1） |
| 时钟限时 | 生产可用，子集 | `calendar/clock/time_keys/story_time_keys` | `kernel/calendar.lua` 冻结 8 常量 8 函数；`multi/time_keys.lua` requires={"clock"}；桥 `multi/story_time_keys.lua`（clock_changed 只清扫不排空+宿主 drain） |
| MUD 地图 | 生产可用，子集 | `mud.def`+三桥 | `multi/mud_machine.lua`（引擎体 verbatim 提取）、`mud_content.lua:45-58` 条件 3/效果 6/flow 1、`mud.lua:328` mud_reentry；旗标共享根 v2（`mud_story.lua`，OPTIONAL-MUD-HANDOFF §6） |
| 世界地图 | 生产可用，子集 | `map.def`+两桥 | `multi/map.lua:501-781` travel/unlock_zone/enter_map/move+move_receipt；move 三段一致（MAP-CONSISTENCY-HANDOFF §1）；`map_machine.lua` 两层图+记忆位 |
| 世界事件 | 生产可用核心，效果子集 | `world_events.def` | 确定性掷点 `multi/world_random.lua`；资格四闸+分支链预算 64（`world_events.lua:153-154`）、重入 8/512（`world_events.lua:167-168`）；效果白名单仅 set_attributes `world_events.lua:229` |
| 商店容器 | 生产可用 | `shop.def`/`chest.def` | buy 提交握手 `resources/shop.lua:541-588`（计数先递增+回执判定还原，SHOP-COMMIT §1）；chest 六步原子 `resources/chest.lua`；5 直写入口守卫（REENTRY-LOAD-GUARD §3） |
| 战斗 | **生产可用，能力子集**（正式入口已验证；终局恰 5/13，不宣称全部 C# 战斗） | `battle.def`（`kernel/multi/battle.lua`） | `multi/battle.lua` 生产入口（name="battle"/version=1/requires={}，通知/存读/资源奖励回执接线，BATTLE-HANDOFF §8）；`multi/battle_machine.lua`（5 终局白名单 :107-111）、`battle_random.lua`、`battle_settlement.lua`；fixture 降薄为单行委托 `tests/fixtures/multi_battle.lua`；battle 五专项接 `run_tests.lua:316-319,328`；验收 verify_battle_public.py（BATTLE-PUBLIC-PASS pass=1045，[转述] BATTLE-HANDOFF §8.3）+ verify_battle.py 修复后复跑 BATTLE-PASS 8/8 pass=1045（[实跑] 2026-11-22 修复批） |

## 1. 剩余 C# 剧情命令/谓词 [实读对证]

- 步型：C# 6 种 `StoryCompiler.cs:154-162`（dialogue/command/jump/choice/branch/**interaction**）；Lua 5 种（`story_content.lua:304` 支持清单）——**interaction 步型未实现**（C# `StoryRunner.cs:187-192` host 端口 `StoryInteraction`+outcomes）。
- C# 内建命令 `Game.Application/StoryStateCommands.cs`（26 注册）：item/cost_item/get_money/cost_money/yuanbao/cost_day/set_round/set_game_mode/life_origin/log/quest_accept/quest_advance/quest_complete/complete_beat/set_flag/set_time_key/clear_flag/world_trigger/daode/clear_time_key/haogan/rank/touch/menpai/nick。Lua 内建仅 set_flag/clear_flag/log（`story.lua:86,101-102`）+桥注入 set_time_key/clear_time_key（story_time_keys kit）与 transact（story_resources kit）。**item/money/quest_*/world_trigger/好感道德门派昵称等约 18 命名命令无 Lua 对应**（资源增减语义可经 transact 规则表达，但无命名命令、无 quest/beat 状态机）。
- C# 内建谓词 `StoryStatePredicates.cs:15-49`+`RomancePredicates.cs:16-28`（15）：always/should_finish/should_not_finish/beat_completed/beat_not_completed/follow_story/has_time_key/not_has_time_key/has_flag/not_has_flag/in_newbie_task/romance_*4。Lua 内建恰 4（`story_predicates.lua:15-20`：has_flag/not_has_flag/has_time_key/not_has_time_key）——**缺 ~11 谓词**。C# 命令/谓词本身是宿主注册面（`StoryCompiler.cs:374-377` RequireKnownCommands/Predicates），Lua 的桥注入机制等价，缺的是这批具名词条。
- 表达式库差异（在案非缺陷）：MaxNodes 256 vs C# 100_000（`StorySchema.cs:68`）、无算术（C# 亦无）、pred 实参全表达式（运行时超集）。

## 2. 事件效果缺口 [实读]

- C# 效果五面 `Game.Content/Loading/WorldEventJsonLoader.cs:96-130`：stats/resources/inventory/lifeAttributes/setFlag(+setFlagValue)。Lua：stats=引擎 attributes（set_attributes）；resources/inventory 经 `world_events_resources` 桥接 transact/rules（2026-11-30 批，`effects.resources.transact` 透传+恰一回执，WORLD-EVENTS-EFFECTS-HANDOFF）；setFlag 旗标面走既有「事件→剧情段」桥、lifeAttributes（LifeOrigin 专有）不迁（world-events-effects-contract §6）。
- 事件↔剧情/联动：story 桥（world_events_story，2026-11-22）与 mud explore 触发源桥（mud_world_events，2026-11-30：成功 explore 恰发 `mud_explored` → `try_trigger("explore")`）均已落地；事件↔地图（map）联动仍未建（WORLD-TRADE §5 缺口行保留）。

## 3. 地图交互与 flow 缺口 [实读]

- MUD flow 仅 `story` 一型（`mud_content.lua:58` ALL_FLOW_TYPES={story=true}）；交互对象生命周期（冷却/耗尽/hide）已全（mud_machine 提取面），但 C# `MapService.InteractWithLocation` 类**地图层交互**未迁（WORLD-TRADE §5 缺口行）。
- 世界地图缺：地图事件、zone→map 归属边、BFS 全图可达、NPC/商店/战斗投影、visited 时间戳（WORLD-TRADE §5；Phase 2 登记不实施）。
- MUD 条件缺 `has_time_key/not_has_time_key`（C# `MapConditionInvocationParser.cs:45-46`）——TIMEKEYS-HANDOFF 遗留项，`mud_content.lua:45-49` 现仅 3 条件。
- 已知边界在案：时间桥浮点超域不钳制、story_time_keys set 通知错误重放（无 receipt 钩子）、journal 无时钟戳（OPTIONAL-MUD §4/§6）。

## 4. 战斗：13 终局 5 子集；技能/buff/网格/AI [实读]

- C# 13 种终局条件 `Game.Core/Battle/BattleCompletionEvaluator.cs:66-113`：聚合队 4（AllEnemiesDefeated/PlayerTeamDefeated/TeamDefeated/TeamAlive）+个体系 4（CharacterDefeated/CharacterAlive/UnitDefeated/UnitAlive）+到达位置系 4（Character/Unit/TeamAny/TeamAll ReachedPosition）+ActionCountReached。Lua 迁移恰 5（`battle_machine.lua:107-111` 白名单=聚合 4+行动数 1），**个体系 4 与位置系 4 未迁**（依赖 Character/Unit 引用与 Grid.Topology；BATTLE-HANDOFF §6）。
- 未迁（合同 §6 非目标，在案）：技能/buff/移动/物品/反应/网格/布阵/AI/呈现/编排；伤害曲线（守护 0.5/友伤 0.25 `BattleDamageRules.cs:5-6` 与技能属性曲线）——Lua 缺省=显式零随机零修正直伤 attacker.power，宿主端口全权；奖励掷签曲线归宿主 calculate 注入。
- 恰一次边界（BATTLE-HANDOFF §5）：进程内/单会话恰一次已实现（txn_gate 回执+账本位）；**跨进程恰一次未实现且不宣称**。
- **正式入口状态（2026-11-22 生产化批更新）**：正式 `kernel/multi/battle` 能力已落地——def/通知/存档/资源奖励回执接线单源在 `kernel/multi/battle.lua`（原 fixture 装配降薄为单行委托适配，装配不复制两套；BATTLE-HANDOFF §8），状态由「仅测试装配」升为**生产可用**。仍为 C# 战斗的**能力子集**：终局恰 5/13（本节首行）、技能/buff/移动/网格/AI 等未迁（在案非目标）、跨进程恰一次不宣称。验收在案：verify_battle_public.py 六族（BATTLE-PUBLIC-PASS pass=1045，[转述] BATTLE-HANDOFF §8.3）+ verify_battle.py 修复后复跑 BATTLE-PASS checks=8/8 pass=1045 fail=0（[实跑] 2026-11-22 修复批：`python -I .zcode/verify_battle.py`，exit 0）。

## 5. 跨能力组合现状 [实读+转述]

已建成（有专项/集成测试在案 [转述]）：mud+story（flow/旗标双向 v2）、mud+clock（时辰/冷却）、mud+resources（transact 效果恰一次）、story+time_keys、story+resources（transact 命令+提交握手恢复）、resources+expr、map+clock/map+mud/map+三能力 move 三段、三桥齐全 mud 组合、story+resources+chest。
**未建成**：世界事件↔map 桥；battle↔story/mud/map 全部（battle↔resources 奖励 sink 已随正式入口建成：`kernel/multi/battle.lua` reward_sink 经 transact+txn_gate 提交回执，BATTLE-HANDOFF §8）；shop/chest 无 story 命令面（story 只能发 transact rule，不能 buy）；map 无 resources 桥（move 不触发资源变化）；资源族直连 legacy 门面不可见（RESOURCE-RULES §5，双轨并存是显式设计）。（2026-11-30 更新：世界事件↔story（world_events_story）、↔resources（world_events_resources）、↔mud explore 触发源（mud_world_events）三桥已建成，见 WORLD-EVENTS-EFFECTS-HANDOFF。）

## 6. 平台层范围 [实读]

- Defold 适配/GUI/HTML5 构建仅覆盖 **legacy 门面**：`adapters/defold/adapter.lua:5` require `kernel.init`，examples/guihe 全链路走 `rpg.new_session`；**multi 能力族无宿主 adapter/GUI/HTML5 验收**。
- PLAN.md §11 边界照旧：浏览器 390×844 窄屏渲染与真人键盘待复核、移动真机不在范围——本阶段不构成全平台验收。
- 测试宿主为 python+lupa（Lua 5.1），非运行时平台；内核零引擎 API 约束（PLAN §0.1）。

## 7. 下一批优先任务（按核心缺口排序，2-3 项）

1. **战斗正式入口落位与验证**（已完成，2026-11-22 生产化批 + 修复批复跑）：kernel/multi 正式 battle 能力 def（通知/存档/恢复/资源奖励回执接线，单源装配 `kernel/multi/battle.lua`，fixture 降薄委托；BATTLE-HANDOFF §8）。验收：verify_battle_public.py 六族 + verify_battle.py 修复后复跑 BATTLE-PASS 8/8（见 §4 战斗行）——战斗已从「仅测试装配」升级为「生产可用，能力子集」，下一战斗增量是 §4 在案缺口（个体系/位置系终局等），非入口落位。
2. **世界事件联动最小桥**（已完成，2026-11-30 批）：resources/inventory 效果经 `world_events_resources` 桥接 transact/rules（setFlag 走剧情段桥、lifeAttributes 不迁）；MUD explore 触发源消 stub（`mud_world_events`）。验收 WORLD-EVENTS-EFFECTS-PASS pass=1112。
3. **剧情命令面扩容**：C# 高频具名命令经桥词表落地（item/cost_item/get_money/cost_money→transact 语义别名、quest_* 状态面或明示不做）+ MUD 条件补 has_time_key/not_has_time_key（TIMEKEYS 在案遗留，改动面=mud_content 词表+桥）。

## 8. 证据与未跑声明

- 本轮执行：实读 lua-rpg 全部 24 份 handoff/PLAN、kernel/multi 关键模块注册表面、kernel/expr/story/content_loader 注册表、tests/run_tests.lua 接线（64 条目）、adapters/defold、fixtures/multi_battle；C# 侧实读 StoryCompiler/StoryRunner/StoryStateCommands/StoryStatePredicates/BattleCompletionEvaluator/WorldEventJsonLoader/MapConditionInvocationParser/adapter。
- 本轮未运行（按 ask）：任何测试、verify 编排、构建。文中全部 PASS 数字（270/419/458/587/635/655/666/728/769/783/846/894/1038 等）均为各 handoff 记录的当批实跑成绩转述，如需确认以各 `.zcode/verify_*.py` 复跑为准。
