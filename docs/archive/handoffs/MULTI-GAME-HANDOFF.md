# MULTI-GAME-HANDOFF.md — 多游戏类型通用底座批集成交接（集成执行者撰写）

撰写：2026-11-21。上游：契约 `lua-rpg/.zcode/multi-game-contract.md`（§1-§6，冻结）+ scope 审查（approved）+ 任务 A/B/C 三执行者交付摘要。本文记录通用/legacy 现状、设计差异与实际运行记录；**不预写任何未运行结论**（全套 238 回归归编排执行）。

## 1. 本批交付清单（全部实改文件）

| 文件 | 动作 | 说明 |
| --- | --- | --- |
| `tests/test_multi_game_integration.lua` | 新建 | 23 项端到端验收：§5.1-§5.6 全覆盖 + 模块依赖拓扑、会话隔离、legacy 并存（§3 表格逐项映射） |
| `tests/run_tests.lua` | 接线 | `files` 清单末位追加 `tests/test_multi_game_integration.lua` 1 条 + 1 行注释（本批唯一对共享文件的改动；基线 20 条目未删未改未移位，清单核对=基线20+本批1） |
| `.zcode/verify_multi_game.py` | 新建 | 验收脚本：`python -I` 复用现有 tools/lupa-lua51，公共入口 `tests/run_tests.lua` 恰执行**一次**；原 238 基线 20 文件分段全部保留、本批专项分段实际有 PASS 且段内无 FAIL、FAIL=0 且 PASS≥238 全部满足才输出 `MULTI-GAME-PASS`，否则非零退出（1=检查失败，2=缺 lupa 等环境问题） |
| `MULTI-GAME-HANDOFF.md` | 新建 | 本文 |

**各执行者文件零接线修复**（mtime 快照核对：kernel/multi/ 四文件、tests/fixtures/ 两文件在集成期间未被触碰）：A/B/C 交付按合同签名直接对接成功，集成测试首轮仅 2 处失败且均为测试用例自身缺陷（见 §4.5），未改任何交付文件。本轮实改文件集 = 上表 4 项，其余（kernel/ 全部 12 个既有文件、既有 20 个测试文件、scripts/、examples/、PLAN.md、README.md）mtime 与内容均未变。

## 2. 公开入口与通用/legacy 现状

**新通用公开入口（路径以合同 §3.4 为准，唯一）：**
```lua
local multi = require("kernel.multi.game")
local game  = multi.new_game{ game_id=非空串, capabilities={def...}, content=表或nil,
                              log=或nil, listeners={fn...} }
local game2 = multi.restore(record, { capabilities, log, listeners })
-- game:capability(name) 依赖注入门面 / game:game_id / game:on_event / game:publish /
-- game:save / game:shutdown
```
底座四文件：`kernel/multi/capability.lua`（注册/拓扑序/三错误码）、`game.lua`（通用会话与生命周期）、`session_state.lua`（sections/output(限400,不入档)/listeners，无任何 RPG 语义）、`save_sections.lua`（record={format="multi-game",version=1,game_id,sections=[能力字节序]} 与九类坏档拒绝）。两异构验收宿主：`tests/fixtures/multi_puzzle.lua`（状态机转移 rules）、`tests/fixtures/multi_tycoon.lua`(配方计数 rules)。

**legacy 现状（并存，未合并）：** `kernel/init.lua` 的 `rpg.new_session/restore` 与归鹤渡行为零改动；既有 238 项测试的 20 个文件在 run_tests.lua 清单中原样保留，兼容路径由全套回归承担。legacy 门面与新入口同进程并存有专项断言（§3 末行）。

**明确声明：现有 MUD 未插件化。** MUD 房间/出口/条件、剧情引擎、旗标/journal、时钟均仍在 kernel/init 单体聚合内提供；multi 底座是与之并列的通用分节机制，不含也未替换任何 RPG 语义。不宣称"现有 MUD 已完全插件化"。

## 3. 验收覆盖映射（ask 语义 ↔ 本批测试）

| ask 语义 | 测试（tests/test_multi_game_integration.lua） |
| --- | --- |
| 新入口加载时 package.loaded 无 RPG/story/mud/clock 依赖（确切模块名） | [§5.1] 清缓存→require kernel.multi.game→new_game×2/save/restore 全链路后，断言 `kernel.init/state/content_loader/save_service/mud_engine/mud_conditions/story_engine/story_predicates/clock/time_keys` 十键全程为 nil；正对照 kernel.multi.* 与 kernel.util 在场、两会话业务 API 可用 |
| 两个宿主不同规则与能力集合，完整状态转换/事件/存读往返 | [§5.5 puzzle] knock/turn/reset 全转移 + 未知命令拒绝 + save→restore(带content)→视图一致→续玩 sealed；[§5.5 tycoon] 缺料/未知配方拒绝→采集→2×log→plank→gear 全链 + save→restore→续产 produced=5；[§5.4] 双宿主各自 listeners+on_event/publish 到达、setup 期 ctx.state 总线发布构造期到达；[混合会话] puzzle+tycoon 异构能力同会话双节往返 |
| 模块依赖拓扑 | [§3.2 单元] gamma←beta←alpha 拓扑序 + 无依赖平局按注册序；[§5.3 端到端] setup 序 gamma,beta,alpha,late、setup 期 ctx.capability("beta") 注入成功、取未 setup 的 late 拒 unknown_capability、shutdown 逆序 late,alpha,beta,gamma 且幂等 |
| 重复/未知能力 | [§5.2×4] duplicate_capability / requires 未注册 unknown_capability / 自依赖 capability_cycle / registry.get 与 game:capability("nope") |
| 跨 game_id | [会话隔离] iso-A 档喂 game_id=iso-B 会话 save_invalid；同 id 读回视图一致；[§5.6] game_id 不匹配分支消息含字段名 |
| 缺节/版本错误/坏状态 | [§5.6×3] sections 非表/已注册节缺失/未知节(ghost)/节非表；节 version=2/data 非表/能力 validate 拒绝（puzzle 缺 state、tycoon counts 非表），消息均含字段名与实际值；[§3.5 白盒] 任一节失败整体不回填、合法档回填生效；导出无 save_data 回退私有节 |
| 会话隔离 | 同一 def 两会话互不串扰（state/moves 独立） |
| legacy 并存 | [并存] require("kernel.init") 门面与 multi 入口同进程在场且新入口仍可建会话 |

## 4. 设计差异与对接决策（如实记录）

1. **测试文件名偏离合同 §2**：合同原名单 `tests/test_multi_game.lua`，本批 ask 指定端到端文件 `tests/test_multi_game_integration.lua`（沿用 test_*_integration.lua 命名先例），已按 ask 执行并在测试头注标明。
2. **multi.restore 可选扩展（任务 A 记录）**：冻结签名 `{capabilities, log, listeners}` 之外支持 `options.game_id`（缺省取 record.game_id）与 `options.content`（传 setup 与 validate(data,content)）。冻结调用形状不变；本批测试同时覆盖带/不带 content 两种读档。
3. **restore 无 content 时 fixture 降级（任务 C 记录）**：apply/produce 返回 blocked `rules_missing`，视图与往返不受影响；带 content 读档则可续玩（§5.5 两宿主均验证）。
4. **B 回填别名由 game.lua 侧打断（任务 A 记录）**：load_data 收独立深拷贝；本批白盒测试（§3.5 整体拒绝）确认回填/替换语义正确。
5. **注册期依赖序（集成时发现，属测试自身缺陷而非交付缺陷）**：§3.2 注册期即校验 requires 引用未注册名 → 被依赖者必须**先注册**，拓扑重排只发生在 setup_order。集成测试初版先注册 alpha(依赖 beta) 被 unknown_capability 正确拒绝（21/2），修正用例注册顺序后 23/0；交付四文件与 fixture 零改动。
6. **坏档分支实测 11 条**：合同 §3.5 九类 + record 非表（game.lua 前置拦截，否则会被 game_id 校验以 invalid_argument 抢先）+ 节非表防御分支，全部断言 code=save_invalid 且消息含字段名。
7. **验证口径**：§5.1 隔离断言采用"清缓存→重载→断言"——run_tests.lua 同状态 dofile 各文件，此前 legacy 测试已把被禁模块载入 package.loaded，清缓存后重载新入口再断言，失败只可能由新入口自身 require 链引起（本文件为清单末位，被禁键此后无再消费者）。

## 5. 实际运行记录（本轮实跑，非预写）

- `python -I D:/tmp/mg_check/run_one.py`（仓库外临时驱动，与 scripts/run_tests.py 同宿主适配：tools/lupa-lua51 + io.write 重定向 + package.path；**单独 dofile 本批专项文件，未运行全套**）：23 PASS 0 FAIL，`STANDALONE-MULTI-GAME-PASS`；同脚本内 `loadfile("tests/run_tests.lua")` 编译检查 OK（只编译未执行）。
- `python -I D:/tmp/mg_check/check_verify_logic.py`：verify_multi_game.py 语法 OK；常量核对（基线 20 文件/基线 238/专项 1 文件）；run_tests.lua 清单==基线20+专项1（只追加）；合成输出 10 用例判定全对（含伪分段头不切断、基线加载失败识别、专项零 PASS/段内 FAIL 拒绝）→ `CHECK-VERIFY-LOGIC-PASS`。检查后已删除 importlib 产生的 `.zcode/__pycache__/verify_multi_game.cpython-314.pyc`。
- 静态基线核对：20 个基线文件 `grep -c "H.test("` 合计恰 **238**（逐文件计数见编排记录），verify 脚本 BASELINE_MIN_TESTS=238 由此而来。
- **未运行（归编排）**：`python -I .zcode/verify_multi_game.py` 全套——本脚本对公共入口恰一次运行核验基线 20 分段保留 + FAIL 0 + PASS≥238 + 专项实际 PASS 后才输出 `MULTI-GAME-PASS`；本轮任何文字均不预写该结论。
- 改动面证据：集成前后全树 mtime 快照比对，差异恰为 §1 表中前 3 项（新增 2 + run_tests.lua 修改），无其他文件变化。

## 6. 待运行 / 遗留 / 未迁能力

- **待编排运行**：`python -I .zcode/verify_multi_game.py`（CWD 任意）。预期本批追加 23 项后总数 261≥238、FAIL 0——此为预期，非结论；脚本退出码与 `MULTI-GAME-PASS` 行为唯一裁决。
- **未迁能力清单（multi 底座不含，均为 legacy 现状）**：①时钟与限时剧情（clock、time_keys、attach_timed_story_driver、clock_changed）；②旗标/journal 变量与剧情引擎（story_engine/story_predicates）；③MUD 房间/出口/条件（mud_engine/mud_conditions）；④content_loader 三固定文档契约（multi 侧 content 原样透传、能力自校验）；⑤save_service RPG schema 与任何迁移链（multi 节版本不符整体拒绝，无迁移）；⑥通用事件未绑定任何 RPG 事件名。
- **后续迁移路径（建议，不在本批）**：按能力逐个把 mud/story/clock 包成 def（requires 表达依赖拓扑）迁入 multi；legacy 门面在整个兼容期并存，迁移完一批再收缩对应用法；期间 238 基线保持只增不减。迁移完成前不宣称 MUD 插件化。
- 若后续批次调整 run_tests.lua 清单或本批文件名，需同步 `.zcode/verify_multi_game.py` 的 `BASELINE_FILES`/`BATCH_FILES`（脚本头部有维护说明）。

## 7. 加固批（2026-11-22，加固执行者撰写）

上轮已独立复现的三项缺陷本轮落实。**合同 `.zcode/multi-game-contract.md`（冻结）文件零改动**；以下为语义钉死与澄清，均不改 §3 冻结签名，仅消除合同未定/实现偏差点，如实记录于此。

### 7.1 缺陷证据（改码前实测，非推断）

- 缺陷1（坏档 game_id 错误码混淆）：`record.game_id=nil`、options 未给 game_id 时，`multi.restore` 抛 `code=invalid_argument, msg="restore: game_id 必须是非空字符串。"`——坏档被当成调用方参数错误（根源：`save_sections.restore` 的 game_id 前置 `util.expect` 以 invalid_argument 抢先）。
- 缺陷2（回填字典序+无回滚）：反字典序依赖 zbase←adep 时 `load_log=adep,zbase`（按节名字节序回填），依赖方 load_data 读前置已恢复状态得 nil（应=Z）；load_data 中途抛错后已替换节残留（`sections.boom` 被替换为回填值，无整体回滚）。
- 缺陷3（def 未快照）：注册后改 `def.name="hijack"/version=9`，`game:save()` 产出 `sections: hijack(v=9)`——存档被宿主后续改动污染（根源：`capability.register` 原 def 表入册、game.lua def_list 持原表引用）。
- 测试级回归证明：`tests/test_multi_game_hardening.lua` 在加固前代码上 6 个 [回归] 用例全 FAIL（H1×1、H2×3、H3×2）、3 个 [守卫] PASS；加固后 9/9 PASS。

### 7.2 修复内容（实改文件）

| 文件 | 修复 |
| --- | --- |
| `kernel/multi/game.lua` | ① `M.restore` 会话身份归一：显式 `options.game_id` 非非空字符串 → `invalid_argument`（调用方参数错误，build_session 前拦截）；缺省派生时 `record.game_id` 缺失/空串/非字符串 → `save_invalid`（坏档，消息含字段名与实际值）。② `register_defs` 的 def_list 改收 `capability.register` 的注册快照。 |
| `kernel/multi/capability.lua` | `register` 注册即快照：registry 只存 `{name, version, requires=deepcopy(注册时), setup=函数引用}`；宿主注册后改动原 def 表不再影响 setup_order/环检测/回填拓扑与存档 name/version。 |
| `kernel/multi/save_sections.lua` | ① 新增 `backfill_order`：Kahn 拓扑序，平局按 defs 数组序（=注册序，镜像 `capability.setup_order` 平局规则）；game 流程注册期即校验 requires 先行注册，故回填序与 setup 序一致；requires 引用不在 defs 中的名字忽略该边，真环 fail(`capability_cycle`)。② 回填循环按拓扑序执行；任一 load_data 抛错：回滚已替换节（恢复原节表，原无节者移除键）并移除回填期间新增节键后原样重抛——整体弃置，不部分回填（load_data 对前置节表内部既有内容的改动不作深回滚，game 驱动的失败会话由 game.lua teardown 整体弃置兜底）。导出与坏档校验仍按节名字节序（合同 §3.5 原文不动），校验全过才回填不变。 |
| `tests/test_multi_game_hardening.lua` | 新建 9 项：[回归]6 + [守卫]3（守卫钉住"先校验后加载零 load_data""setup 函数引用""content 按引用透传"既有语义）。 |
| `tests/run_tests.lua` | 仅接线：files 清单末位追加专项文件 1 条（基线 20 + 集成 1 原样保留）。 |
| `.zcode/verify_multi_game_hardening.py` | 新建：`python -I` 复用 tools/lupa-lua51，公共入口 `tests/run_tests.lua` 恰执行一次；检查 FAIL=0、PASS≥261（"原 261"=基线 20 文件 238 项 + 集成批 1 文件 23 项，加固批前 grep -c "H.test(" 核对）、21 个基线分段保留且无真实加载失败标记、本批专项实际执行（[PASS]≥1 且段内 [FAIL]=0）、输出无 [FAIL] 行；全部通过输出 `MULTI-GAME-HARDENING-PASS`，否则非零退出（1=检查失败，2=环境问题）。 |

### 7.3 契约澄清（必要契约变化；合同文件冻结不动）

1. **§3.5 game_id 错误码分派（钉死）**：存档自身 `record.game_id` 缺失/非非空字符串（options 未显式给定时）属坏档 → `save_invalid`，与"game_id 与会话不匹配"分支同类；显式 `options.game_id` 非法属调用方 API 用错 → `invalid_argument`（与 `new_game` 的 game_id 校验同码）。合同只写了"game_id 与会话不匹配"分支，未定缺档情形的错误码归属，此为补充而非改写。
2. **§3.5 回填顺序（钉死）**：合同写"校验通过后逐节 load_data 回填"未定顺序，原实现取节名字典序；现钉死为依赖拓扑序（平局=注册序）。此为依赖能力 load_data 读取前置已恢复状态的必要前提。
3. **§3.5 回填失败语义（补充）**：任一 load_data 抛错 → save_sections 层回滚节回填 + game.lua 层 teardown 整体弃置、错误原样重抛。合同只写了"校验全过才回填"，未写回填中段失败的弃置语义。
4. **§3.1 def 生命周期语义（钉死）**：注册即快照结构字段（name/version/requires）；setup 与 handle 回调（save_data/validate/load_data/teardown）保持函数引用（ask 明示函数引用可接受）——宿主注册后改动 def 结构字段不影响现有会话或其存档，改动函数字段的行为沿用引用语义。content 透传约定原样未动。

### 7.4 实跑记录（本轮实跑，非预写）

- 加固前：`python -I D:/tmp/mg_hard_check/run_one.py`（仓库外驱动）跑 `tests/test_multi_game_hardening.lua` → 6 FAIL 3 PASS（缺陷级回归证明）；`tests/test_multi_game_integration.lua` → 23/0。
- 加固后：同驱动专项文件 9/0；集成文件 23/0。
- 验收：`python -I .zcode/verify_multi_game_hardening.py`（公共入口恰一次）→ `TESTS-PASS 270 FAIL 0`、`batch tests/test_multi_game_hardening.lua: 9 pass 0 fail`、`基线分段：21/21`、`MULTI-GAME-HARDENING-PASS pass=270 fail=0 baseline_min=261 baseline_segments=21/21`、退出码 0、stderr 空。
- 判定敏感性自检：验收脚本 `evaluate()` 对 8 组合成输出（段内 FAIL/专项未执行/FAIL>0/低于 261/基线分段缺失/运行器异常退出/加载失败标记/正常）判定全部正确（`CHECK-VERIFY-LOGIC-PASS`）；旧 `verify_multi_game.py` 的 `evaluate()` 对本批真实输出判定 problems=0（兼容，未重复运行整套）。
- `.zcode/__pycache__` 无本批新增 pyc（import 检查均 `dont_write_bytecode`）。
- 本轮对公共入口 tests/run_tests.lua 的整套运行恰为上述验收脚本那一次（ask 要求"跑一次"）；全套最终裁决归编排，本节不预写编排之外的结论。
