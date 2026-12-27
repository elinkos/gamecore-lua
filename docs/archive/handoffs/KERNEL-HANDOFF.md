# KERNEL-HANDOFF — 内核修复与扩展测试交接（2026-11-20）

本文由收尾工作流的交接执行者基于上轮落盘文件撰写，只描述文件现状与既有命令，不预写任何运行结论；§6 为对编排方既有运行日志的转述，非本轮复跑。文中计数均为读文件所得的测试用例个数，不是运行成绩。

2026-11-21 文档同步更新（收尾执行者）：仅修订 §2 标注与 §7 公共入口状态——新增 23 项测试已接入公共入口 tests/run_tests.lua，本轮验收（2026-11-21）实跑公共入口 138 项全绿（TESTS-PASS 138 FAIL 0、stderr 0 行，日志 lua-rpg/.zcode/public-tests-integration-stdout.log），据此如实回填；115 与 23+82 均为历史成绩。浏览器/真机未测边界不变（§8 范围边界照旧）。

## 1. 本轮 2 项内核修复

**修复 1 — `kernel/save_service.lua`（mtime 2026-11-20 07:38；代码内标注「2026-11-20 补齐」：save_service.lua:8、:101）：恢复侧引用完整性 + 快照范围校验补齐**
- `story.completed` 每个键必须存在于当前内容 `content.story_segments`，未知段拒绝（`check_completed`，save_service.lua:103-119）。
- `story.last_story_id` 非空时必须指向内容中存在的剧情段（save_service.lua:326-334）。
- `journal` 每条快照的时钟字段与主时钟同规则逐字段校验：year≥1、1≤month≤12、1≤day≤30、0≤time_slot≤11，缺失/类型错/越界均拒绝（save_service.lua:188-212）。
- 上述失败统一抛 `{code="save_invalid"}`，消息含段 id / 条目下标 / 字段名 / 实际值。

**修复 2 — `kernel/content_loader.lua`（mtime 2026-11-20 07:40）：加载侧防线（两项修复归属不同轮次，分列如下）**
- `forbid_pipe`：房间与交互对象 id 加载期禁止包含「|」（交互键 `mud:<room>|<interactable>` 的分隔符），违者报 `content_invalid`（content_loader.lua:264-271，应用于 :314、:369）。**归属：此前修复** —— PLAN.md:247-248 将其记为 2026-11-19 交互键引用完整性修复的配套条款，本轮仅在 content_loader.lua 中随同落盘。
- 出口 `exits` 不白名单 `conditions`：出口条件走 `unknown_keys` 告警路径，加载成功但宿主可见，防静默吞键（content_loader.lua:348-352；PLAN §0.5）。**归属：本轮修复**，由本轮新增测试钉住（见 §2 第 8/9 项）。
- 依据与局限：项目无版本控制，无法逐 hunk 比对；以上以文件当前内容、代码内日期标注与 mtime 为据。

## 2. 23 项新增测试及用途（独立文件；已接入公共入口，2026-11-21 本轮验收实跑 138 项全绿）

**tests/test_save_validation.lua（6 项）— 存档恢复校验补齐：**
| # | 用例（行号） | 用途 |
|---|---|---|
| 1 | 篡改1（:62） | `story.completed` 未知剧情段 ⇒ save_invalid，消息含段 id |
| 2 | 篡改2（:85） | `story.last_story_id` 未知剧情段 ⇒ save_invalid，消息含段 id |
| 3 | 篡改3（:109） | journal 快照时钟字段越界/类型非法 ⇒ save_invalid，消息含字段名与实际值 |
| 4 | 篡改4（:142） | journal 快照缺时钟字段 ⇒ save_invalid，消息含缺失字段名 |
| 5 | 对照（:168） | 合法 completed/last_story_id/journal 放行且数据保留 |
| 6 | 对照（:206） | 真实存档往返恢复零改动 |

**tests/test_mud_lifecycle.lua（9 项）— MUD 冷却生命周期 + 出口未知键告警（纯验收，内核未改）：**
| # | 用例（行号） | 用途 |
|---|---|---|
| 1 | :105 | 冷却拦截：blocked code=cooldown + 自定义文案 |
| 2 | :139 | 行动视图冷却标记 is_available=false，截止后恢复 |
| 3 | :165 | maxExecutions=0 = 不限，可无限重复 |
| 4 | :179 | cooldownDays=1 跨日 12 时辰数学 |
| 5 | :205 | 冷却入档公式 `cooldowns[key]=执行时绝对时辰+cooldownTimeSlots+cooldownDays*12` |
| 6 | :225 | 存档→读档后冷却仍拦截、截止解除（恢复后行为连续性） |
| 7 | :252 | 冷却 + exhaustedBehavior=hide 期间行动与 look 均不可见 |
| 8 | :285 | 出口带 conditions：加载成功，log.warn 收到含字段名与路径的告警 |
| 9 | :314 | 对照：出口真正未知键同样告警（证明告警来自未知键路径） |

**tests/test_story_cursor.lua（8 项）— 剧情游标边界（文件头自述「纯验收，无内核改动」）：**
| # | 用例（行号） | 用途 |
|---|---|---|
| ① | :150 | branch case 内挂起（via=1）存读往返，原 prompt_id 回应至完成 |
| ② | :198 | branch fallback 内挂起（via=0）存读往返 |
| ③a | :249 | 篡改：branch via=0 但父 branch 无 fallback ⇒ save_invalid |
| ③b | :259 | 篡改：via 超出 cases 范围 ⇒ save_invalid |
| ③c | :275 | 篡改：父步骤为 dialogue 时出现第 2 层 ⇒ save_invalid |
| ④ | :291 | choice 空 steps 选项回应后推进根帧下一步 |
| ⑤ | :323 | 全假 case 且无 fallback：branch 跳过 |
| ⑥ | :344 | restore 后 stale_prompt / invalid_choice / not_waiting 仍正确拒绝 |

合计 6+9+8 = **23**。

## 3. 旧 integration 断言更正

tests/test_integration.lua「[反例] 存档字段校验汇总索引」（test_integration.lua:122-136）按新契约更正：向 `record.story.completed["not_a_segment"]` 写入未知段后，`restore` 必须抛 `save_invalid` 且消息含该段 id（:127-132）；文件内注释（:128-129）标注该拒绝为「2026-11-20 补齐」，并指向 test_save_validation.lua 的详细用例。更正前的断言原文无版本历史可查（无 git），此处以当前文件与注释为据。

## 4. 存档兼容性影响

- **行为收紧：原先接受的非法记录现在拒绝**（restore 抛 `save_invalid`）：
  - `story.completed` / `story.last_story_id` 引用内容中不存在的剧情段（test_save_validation.lua:62/:85；save_service.lua:103-119/:326-334）；
  - journal 快照时钟字段缺失、类型错误或越界（test_save_validation.lua:109/:142；save_service.lua:188-212）。
- 影响面：手工编辑或旧构建产出的含未知段/越界快照的存档将无法恢复；正常游玩产生的合法存档不受影响（对照项 test_save_validation.lua:168/:206 验证合法记录往返零改动）。
- 附带影响：内容中的剧情段被改名/删除后，引用它的旧存档 restore 时即 save_invalid（按当前内容校验引用）。宿主应把 `save_invalid` 当作「存档不可恢复」的显式错误处理，不得静默清档重置。

## 5. 现有独立复跑命令（本轮未运行，结论以实际运行为准）

宿主均为现有 `tools/lupa-lua51`（lupa 2.8 / Lua 5.1）；三个 verify 脚本以 `__file__` 定位项目根，CWD 无关。

```
python -I .zcode/verify_save_validation.py    # 步骤1 独立跑 test_save_validation.lua，要求 SAVE-VALIDATION-PASS n FAIL 0
                                              #（汇总行由 test_save_validation.lua:230 自写）；
                                              # 步骤2 隔离回归 test_save.lua + test_integration.lua
                                              #（汇总行 ISOLATED-SAVE-REGRESSION-PASS 实写于
                                              #  verify_save_validation.py:105-106；:81-84 为步骤2模块清单）
python -I .zcode/verify_mud_lifecycle.py      # 阶段1 test_mud_lifecycle.lua（MUD-LIFECYCLE PASS n FAIL 0，:104）；
                                              # 阶段2 完整公共回归 tests/run_tests.lua（TESTS-PASS，含 GUI 测试）
python -I .zcode/verify_story_cursor.py       # 阶段A test_story_cursor.lua（STORY-CURSOR PASS n FAIL 0，n≥8，:109-110）；
                                              # 阶段B 完整公共回归（TESTS-PASS，脚本内基线 p≥115，:115-131）
python -I scripts/run_tests.py                # 公共全套（现 9 个测试文件，含 GUI；23 项接入后
                                              #  预期 12 个文件 / 138 项，以本轮验收为准）；-q 只显汇总
```

注意：verify_mud_lifecycle / verify_story_cursor 的第二阶段会顺带执行含 GUI 的完整公共回归；下述统一入口特意不这样做。

## 6. 统一入口（既有运行记录；本收尾轮次未复跑）

`python -I .zcode/verify_kernel_extensions.py` 已由编排方创建并运行。设计范围：
- 23 项新增：test_save_validation.lua（6）+ test_mud_lifecycle.lua（9）+ test_story_cursor.lua（8）；
- 原有纯内核回归：test_clock.lua / test_content_loader.lua / test_mud.lua / test_story.lua / test_save.lua / test_integration.lua / test_acceptance_semantics.lua。

设计约束：不调用 tests/run_tests.lua，也不调用会顺带全量回归的现有 verify 脚本；不加载 test_gui_input.lua / test_gui_tap.lua；每个测试模块独立 LuaRuntime 与合适宿主，按真实计算统计通过/失败，不硬编码成功；异常、缺模块、缺汇总或任何失败均非零退出。

**既有运行记录（非本收尾轮次复跑，本文仅转述落盘日志）：编排方于 2026-11-20 08:15 生成 `lua-rpg/.zcode/kernel-extensions-stdout.log`（分组统计见 :161-174）与同目录 `kernel-extensions-stderr.log`（0 字节）。10 个模块汇总行全部 PASS：新增 6+9+8=23、回归 9+20+14+10+17+4+8=82，末三行 `KERNEL-EXT-NEW PASS 23 FAIL 0` / `KERNEL-EXT-REG PASS 82 FAIL 0` / `KERNEL-EXTENSIONS-PASS 23 FAIL 0`（stdout.log:172-174；末行 PASS 23 为新增组实算数，verify_kernel_extensions.py:260 打印 new_pass，仅累加 NEW 组 :244-247）；日志中无任何 test_gui 行。上述为既有记录的转述而非本轮成绩，如需确认请以该日志或实际复跑为准。**

## 7. 公共入口状态

撰写本文时（2026-11-20）tests/run_tests.lua:37-47 的清单为 9 个文件，不含
test_save_validation.lua / test_mud_lifecycle.lua / test_story_cursor.lua；当时新增 23 项
只能经统一入口 verify_kernel_extensions.py 或各自 verify 脚本运行。

**2026-11-21 验收回填（本轮实跑结果，非预写）：上述 23 项已接入公共入口
tests/run_tests.lua（run_tests.lua:37-50 清单现为 12 个测试文件，含
test_save_validation / test_mud_lifecycle / test_story_cursor）。本轮验收（2026-11-21）
实跑 138 项全绿：TESTS-PASS 138 FAIL 0，stderr 0 行，日志落盘
lua-rpg/.zcode/public-tests-integration-stdout.log / stderr.log；本节 6+9+8=23 项
均 PASS（日志中途累计汇总行 SAVE-VALIDATION-PASS 93 FAIL 0 为截至
test_save_validation 的累计通过数）。既有成绩——公共入口 115、统一入口 23+82
（KERNEL-EXT-NEW/REG）——保持为历史记录；本轮仅覆盖纯 Lua 公共入口，HTML5
浏览器/移动端真机未测边界不变（§8）。**

## 8. 不在本轮验收范围

- HTML5 / 触摸 / GUI / 浏览器验收（test_gui_input.lua、test_gui_tap.lua、网页服务等，属此前 HTML5/触摸工作）；
- 引擎重新构建与产物验收（build/、artifacts/ 下各目标）；
- 本文除 §6 转述的统一入口既有运行记录（明示非本轮复跑）外，不引用任何历史运行输出作为当前成绩；所有历史验收结果请以上列命令复跑为准。
