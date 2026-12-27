# INTERACTION-STORY-HANDOFF.md — 交互/剧情批集成交接（集成执行者撰写）

撰写：2026-11-21。上游：契约 `lua-rpg/.zcode/interaction-story-contract.md`（§0-§7）+ scope 审查（approved）+ A/B/C 三执行者交付摘要。本文写设计差异与实际运行记录，不预写任何未运行结论。

## 1. 本批交付清单（全部实改文件）

| 文件 | 动作 | 说明 |
| --- | --- | --- |
| `tests/test_interaction_story_integration.lua` | 新建 | 9 项集成端到端验收，全部经 `kernel.init` 公共 API + 真实加载器（探针内容挂示例初始房间，模式同 test_story_cursor.lua:38-50） |
| `tests/run_tests.lua` | 接线 | `files` 清单 interaction 段追加 `tests/test_interaction_story_integration.lua`（本批唯一对共享文件的改动，3 行） |
| `.zcode/verify_interaction_story.py` | 新建 | 验收脚本：`python -I` 复用 tools/lupa-lua51，公共入口 `tests/run_tests.lua` 恰执行一次，FAIL=0 且 190 基线 16 文件分段俱在、本批专项 4 文件分段实际有 PASS，才输出 `INTERACTION-STORY-PASS`；任何异常/缺分段/失败退出码非零 |
| `INTERACTION-STORY-HANDOFF.md` | 新建 | 本文 |

未触碰（实核 mtime 与内容）：A/B/C 全部交付物（story_predicates.lua、story_engine.lua、test_story_flags_jump.lua、mud_conditions.lua、mud_engine.lua、test_mud_exit_cooldown.lua、test_mud_lifecycle.lua、content_loader.lua、test_story_mud_batch.lua、test_content_loader.lua）、kernel/state.lua、kernel/init.lua、kernel/save_service.lua、kernel/time_keys.lua、examples/、历史日志（.zcode/*-stdout.log / *-stderr.log）。调试用临时宿主脚本放在系统临时目录（仓库外），未入库。

## 2. 验收覆盖映射（任务书语义 ↔ 测试）

| 语义 | 本批测试 | 补充覆盖（上游批） |
| --- | --- | --- |
| 严格剧情旗标 ↔ MUD 宽松各有独立入口 | [集成①] 同一 number 变量（经空闲存档篡改+restore）：剧情 branch `has_flag` 假/`not_has_flag` 命中 jump ↔ 同旗标 MUD 出口 `has_story_flag` 放行；含旗标缺失对照 | A [分离⑥]（state 层）、A [旗标②③]、B mud_conditions 单元 |
| jump 缺目标 | [集成②] 加载器嵌套路径（choice options / branch cases / fallback）content_invalid 且消息含各嵌套 target 路径与缺失段 id | C [负例①②]（根级）、A jump⑫⑬（运行期防御） |
| 循环/跨段预算 | [集成③] A→B→A 经公共 API 被默认 100000 截断（错误冒泡出 execute；截断本身即跨段累计证据——按段重置则单段 1 步永不终止） | A [预算⑮-⑲]（小值 step_budget、执行前顺序、恢复重置） |
| 合法长流程 | [集成④] A→B→C→D 三连 jump：逐段挂起推进、全段恰一次完成、last=末段、中段 set_flag/末段 log 副作用保留 | A jump⑪（引擎层双段链） |
| 挂起恢复 | [集成⑤] jump 落入目标段后 `save{allow_busy=true}`→`rpg.restore`→原 prompt_id 回应至完成；[集成⑨] 挂起 busy 状态随档（读档后 MUD 命令 story_busy） | A jump⑭（save_service 层）、test_story_cursor（非 jump 游标） |
| 出口 blocked 视图与 execute 一致 | [集成⑥] 视图 `condition_not_met` 码 = execute_action 码 = go 码、文案 = blocked_reason、置旗后三路放行、拒绝均不移动房间 | B（2×2 视图矩阵）、C [出口①] |
| disable/cooldownBehavior 缺省、隐藏/不可用 | [集成⑦] 三值端到端：缺省(show)/disable 可见不可用且 execute_action 拒绝码=cooldown（非 action_not_available）、hide 从视图与 look 消失但原始命令仍拒、截止恰恢复；[集成⑧] 旧内容耗尽期缺省 show 不变 | B 2×2 矩阵、C [冷却①] |
| 旧内容兼容 | [集成⑧] 无任何新键的示例内容零告警、四出口全可用、observe_ferry 耗尽语义不变、既有剧情（has_flag branch）全链路走完 | 190 基线全套（238 全绿含回归） |
| 存档连续性 | [集成⑨] 冷却截止绝对时辰+旗标+jump 后挂起同档往返；读档续完剧情后冷却按绝对时辰连续到期、旗标出口放行、空闲档读回 not_waiting | B（冷却公式往返）、test_save/test_story_cursor（游标往返） |

## 3. 设计差异（如实记录；均已在测试头注/注释标明依据）

1. **加载器 fail-fast 比 C# 世界载入更严**（契约 §2.2 授权的"更好实现"）：jump 目标与出口 targetRoomId 缺失在加载期即 `content_invalid`。后果：公共 API 层不可触达运行期缺段防御（invalid_argument）与 room_not_found 出口行动/「先条件后房间存在性」顺序——两层覆盖保留在 A jump⑫⑬ 与 B（引擎层手搭内容）。C# 依据：StoryContentDocumentLoader.cs:14 `ValidateJumpTargets=false`、MudCommandService.cs:449-461。
2. **`engine_ctx.step_budget` 不经 init.lua 接线**（契约 §2.3/§4 明文"init.lua 不动"）：公共 API 层只有默认 100000；小值预算的执行前检查顺序/恢复重置/非法值覆盖保留在 A [预算⑮⑯⑲]。集成层以默认预算循环截断证明计数为 runtime 级跨段累计（[集成③] 注释）。
3. **非布尔旗标只能经存档注入**：内核 `set_flag`/MUD `set_story_flag` 效果恒产 `boolean true`，number/string 变量仅来自宿主侧存档（save_service.lua:102-112 接受、restore 不重算）。故严格/宽松分离验收必须走"空闲存档→篡改变量→restore"链路（[集成①⑨] 注释）。
4. **C# 默认 "disable" 与 Lua 缺省 "show"**：C# InteractionExecutionPolicyDefinition.cs:11,13 缺省 disable，Lua 加载缺省 show——两者行为等价（引擎 is_hide 只认 "hide"，disable/show 均可见），契约 §2.5 已裁定不改。
5. **大小写/空白差异（已知项，不动）**：C# IsHideBehavior 做 Trim+OrdinalIgnoreCase（InteractionLifecycleService.cs:129-130），Lua is_hide 大小写敏感——加载层仅放行字面量 show/hide/disable，无行为差异；time_keys 空白键分歧按契约 §2.6 记录为已知项（有独立合同 timekeys-contract.md）。
6. **外观差异**：C# 冷却/耗尽预览行「Cooldown:/Available at:」（InteractionLifecycleService.cs:48-52,:69）未迁（契约 §7 范围外）。
7. **room_not_found 的 outcome 因路径而异**：go 命令路径经 enter_room 为 `failed`、execute_action 路径为 `blocked`，code 一致——一致性验收按 code+房间未移动断言，不钉 outcome（[集成⑥] 注释）。
8. **预算不入档**：runtime.executed_steps 不入档、restore 后从 0 重计（C# 无中途存档语义，契约 §2.3 取近似）；jump 仅整栈替换 frames+segment_id，不重置计数（A/B/集成三层各自钉住）。

## 4. 实际运行记录（本轮实跑，非预写）

- 验收命令：`python -I .zcode/verify_interaction_story.py`（CWD=lua-rpg）→ **EXIT=0**，输出含
  `TESTS-PASS 238 FAIL 0`、`基线分段：16/16  专项分段：4/4  专项 [PASS] 合计：45`、
  `INTERACTION-STORY-PASS 公共入口一次全绿（TESTS-PASS 238 FAIL 0；190 基线 16 文件全保留，本批专项 4 文件实际有 PASS）`。
  238 = 190 基线 + A 19 + B 10 + C 7 + C 加载补例 3 + 本批集成 9，与 run_tests.lua 清单一致。
- 调试过程（如实）：新测试文件先经仓库外临时 lupa 宿主单文件运行修复两处测试自身缺陷（⑧缺 ensure_initial_room；⑥的缺失目标房间出口被加载器 fail-fast 拒绝，属内容非法而非引擎缺陷，已改为引擎层可触达的用例并记录设计差异），修后单文件 9 PASS 0 FAIL；verify 脚本首版分段解析把部分测试文件自打印的模块内标题误判为分段结束（三基线文件误报无 PASS），修正解析（仅 `== 结果 ==` 终止分段）后复跑通过。两次 verify 调用完整输出均在本轮 stdout 由编排保存。
- 本轮未修改任何历史日志文件；未自行跑 `scripts/run_tests.py` 全套（全套仅经 verify 脚本对公共入口的一次只读调用触达）。

## 5. 待运行 / 遗留

- 无未运行的验收命令：任务书要求的 verify 脚本口径已按上节实跑达标。
- 已知项（不属本批、不改）：§3.5 两处语义级已知项；time_keys 三项审视结论（契约 §2.6）；预览行外观差异（§3.6）。
- 若后续批次调整 run_tests.lua 清单或测试文件名，需同步 `.zcode/verify_interaction_story.py` 内 `BASELINE_FILES`/`SPECIALIZED_FILES` 清单（脚本头部有说明）。
