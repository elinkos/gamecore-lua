# MAP-CONSISTENCY-HANDOFF.md — map move 跨能力一致性契约批（2026-11-22）

## 0. 批次与动机

- 缺陷（修复前）：`kernel/multi/map.lua` 的 `handle.move` 在含 mud_room 绑定地点上
  **map 层先提交**（耗时/记忆位/visited/事件）再委托 `mud_port.enter_room`；mud 返回
  blocked/failed → 整体 `mud_blocked` 而 map 层不回滚（旧 world-map 合同 §4.3/§A
  有意 diverge）。且三能力事件**同步直发**：通知异常可打断在途提交——clock 已推进而
  map 未提交（异常后重试重复耗时）、map 已提交而 mud 未进入（异常后状态不一致），
  调用方无回执可查、只能凭异常类型猜测。
- 修复契约（本批 ask）：①业务拒绝（mud blocked）**不移动、不耗时、不新增 visited**；
  ②成功时 map/mud/clock 状态一致；③通知异常不伪报业务失败、不导致重试重复耗时；
  ④不能完全原子处提供**明确提交回执/可恢复状态**；⑤先研究真实端口调用与通知次序、
  最小 Lua 设计、不凭异常类型猜提交、不复制 MUD 引擎。
- 本批改动文件（恰七件）：`kernel/multi/map.lua`、`kernel/multi/map_mud.lua`、
  `kernel/multi/map_clock.lua`、`tests/test_multi_map.lua`（stub 增补端口面）、
  `tests/test_multi_map_bridges.lua`（②按新契约反转）、新增
  `tests/test_map_consistency.lua`、`tests/run_tests.lua`（仅追加一行）。
  另新增验收编排 `.zcode/verify_map_consistency.py` 与本文件。
  **mud.lua/clock.lua/mud_machine.lua/session_state/save_sections/game/capability
  及一切 resources/story/world-events/GUI/examples/build/artifacts 文件零改动。**

## 1. 修复机制（map.lua 三段式 move；范式 = resources/txn_gate.lua R3 资源事务）

`handle.move` 冻结为「预检段 → 提交段 → 通知段」，全程在既有 `advance_call` 门闩内
（通知回调栈内再入 travel/enter_map/move 仍 `map_reentry`）：

| 段 | 行为 | 失败出口 | 回执 |
| --- | --- | --- | --- |
| 预检段（只读） | no_map/unknown_location 判定 + cost 计算，零触达 | blocked result 原样返回，三能力零改动 | `{committed=false}` |
| 提交段（listeners 暂换采集器，txn_gate.begin:114-127 同径——段内无宿主代码在栈） | **mud 业务门先行**（真实 `mud_port.enter_room`）→ map 层提交（记忆位/visited/current_location_id）→ `clock_port.advance(cost,0)`（cost>0 且端口在场）→ 缓冲发布 `map_location_changed` | mud 拒绝 → 整体 `mud_blocked`，**三能力零改动零事件**（拒绝路径在 mud 机器内部先于其任何状态写——mud_machine.lua:890-898 story_busy/:504-518 room_not_found 实读；缓冲为空）；内部错误 → 按提交前快照回滚已触达节（map 本地 + 两桥端口 snapshot/restore），原始错误 `error(err,0)` 原样冒泡 | 两者均 `{committed=false}`（回滚后即为真） |
| 通知段 | 先写回执 `committed=true/notified=false`，恢复真实 listeners，按提交序统一送达缓冲事件（事件序=提交序，txn_gate §3.5 parity；`map_location_changed` 恒最后=提交完成哨兵） | 首个监听器异常中止通知流：三能力已提交状态保持完整（不回滚），异常原值冒泡（不伪报业务失败），回执保持 notified=false | `{committed=true, notified=false}`；完整送达后 `{committed=true, notified=true}` |

配套点：

- **明确提交回执**（txn_gate.lua:18-24 同径）：模块级会话弱键表 `move_receipts`
  （`advancing` 门闩同型），查询面 `handle.move_receipt()`（只读、不受门闩）。
  形态四值：`nil`=本会话未记录 move 运行（restore 新会话亦 nil——**回执不持久化，
  已提交节状态即持久事实**，无需挂起恢复标记）；`{committed=false}`=业务拒绝/内部
  错误（后者已回滚，零改动）；`{committed=true, notified=false}`=已提交但通知未
  完成；`{committed=true, notified=true}`=完整完成。提交与否只读回执/返回值，
  **不凭异常类型猜测**（shop.lua:19-20 同径）。重入的 move 在门闩检查即失败，
  不清外层回执（txn_gate.begin 先查重入同径）。
- **可恢复状态与重试零耗时**：通知异常后状态已完整提交；重试同地点经**已提交记忆位**
  重算 `move_cost(记忆位, position)=0` → clock 只回执零推进 → **不重复耗时**；
  visited 不重复、mud 重入同房幂等。回执不持久化的论证：提交段后不存在"待完成半态"
  （通知是 best-effort 事件面），save/restore 携带的是一致已提交三态
  （test_map_consistency ⑨ 变体 2 实证）。
- **提交段内部错误回滚**（"必要 mud/clock 最小内部准备/提交接线"的落点）：快照=
  map 节本地 deepcopy + 将触达节的桥端口 `snapshot()`；回滚=清-重填（txn_gate.
  restore:141-153 同径）。**mud.lua/clock.lua 零改动**，接线理由记录：
  (a) 真实 `enter_room` 业务门先于 mud 机器内部任何状态写 → 无需 mud 准备面
  （prepare 探针反而引入 prepare/commit 分叉风险——真实门即门）；
  (b) clock 无业务拒绝门（amount 由 map 侧 cost 整数保证、calendar 算术对非负整数
  无失败路径）→ 无需 clock 准备面；
  (c) 回滚只需**不透明整节拷贝**——经桥以 `session_state.section_data(impl.session,
  节名)` 深拷贝/清-重填实现（桥 require 白名单不变恰 util+session_state；桥不解析
  节内部）。契约顺带修订：两桥端口冻结面增补 `snapshot/restore`（map.def kit 形状
  校验同步增补——缺面 invalid_argument）。
- **travel/enter_map/unlock_zone 不入三段**：单能力推进（零耗时、零委托），保持
  同步单事件语义；门闩照旧。一致性契约范围=move（唯一跨能力操作）。
- **listener 暂换机制**（txn_gate 同款）：提交段 `session.listeners` 暂换采集器
  （事件 deepcopy 按序缓冲、不即时送达），通知段恢复原数组后统一送达；拒绝/回滚
  路径缓冲一并丢弃。与外层窗口（transact/txn_gate）组合安全：换/还原对称，嵌套时
  事件仍按序到达各层缓冲。

## 2. 不可兼容点（如实记录；无伪称零破坏）

1. **旧 §A diverge 反转（本批目的）**：mud 拒绝时 map 层从"已提交不回滚"改为
   "零改动"。旧断言反转：`tests/test_multi_map_bridges.lua` ②
   `h2:current_location_id()=="gate"`/`visited==1` → `==nil`/`==0` 并新增零事件与
   回执 committed=false 断言（本批唯一既有断言改动）。
2. **事件序（ mud 委托成功路径）**：旧同步次序
   `[clock_changed?, map_location_changed, room_changed]` → 新提交序
   `[room_changed?, clock_changed?, map_location_changed]`（事件序=提交序；
   `map_location_changed` 恒为该次 move 最后事件=提交完成哨兵）。单能力相对次序
   不变：map-only `[map_location_changed]`、map+clock `[clock_changed,
   map_location_changed]`、map+mud 中 room_changed 与 map_location_changed 相对次序
   改变（旧 map_location 先发）。无既有测试钉死受影响次序（实核
   test_multi_map_bridges ①② 仅计数/包含断言）。
3. **通知投递时点**：move 的事件从"提交过程中逐个同步送达"改为"提交全部成功后统一
   送达"——通知回调可见的恒为完整提交态（对齐 txn_gate"首通知见完整新态"）。
4. **绑定 move 中 mud 房视图的 clock 基准**：mud 门先行 → `room_lines` 冷却评估用
   **推进前**时刻（旧：clock 先推进后 enter_room 用推进后时刻）。仅当绑定房含冷却
   交互对象且冷却边界恰落在本次 move 耗时窗口内可观测（行文案"还需 N 时辰"差值）。
5. **kit 冻结面增补**：`map.def` 的 clock_kit/mud_kit 形状校验要求端口含
   `snapshot/restore` 函数——旧手搓替身 kit 缺面即 invalid_argument（本批已同步
   更新 test_multi_map.lua stub 与 test_multi_map_bridges.lua ② 替身）。
6. **合同文本**（本批无权改 `.zcode/world-map-contract.md`，集成者待办）：§4.3
   委托语义段与 §A 首条 diverge 自本批失效，应改为"map.move 三段式（本文件 §1）：
   mud 业务门先行、拒绝三能力零改动、内部错误快照回滚、通知段统一送达"；§4.2 handle
   冻结面增补 `move_receipt()`；§4.3 两桥端口面增补 snapshot/restore。

## 3. 新专项覆盖（tests/test_map_consistency.lua，10 组全过）

① map-only（未运行回执 nil/成功回执完整/拒绝零改动零事件/kit 增补面形状拒绝）；
② map+clock 桥（恰一次推进+事件提交序/拒绝零耗时）；③ map+mud 桥（真实委托事件
提交序/**真实业务拒绝 story_busy** 经 mud:enter_room 冻结面前置门——非替身——三能力
零改动零事件）；④ 三能力组合（一次 move 三态一致+三事件提交序/**提交段内部错误
缺陷注入**：map 回滚零改动、mud 房间还原 vault（真实桥 restore 生效）、clock 桥
restore 被调、原始错误原样冒泡、回执 committed=false、门闩复位可继续）；⑤ 首中通知
异常三变体（map+clock 表哨兵/map+mud 字符串哨兵/三组合：原值恒等冒泡、三态一致、
首个通知回调查询回执在途形态、中止后续通知）；⑥ 通知异常后重试零耗时（记忆位重算
cost=0、clock 零推进、visited 不重复）；⑦ 回调重入（通知栈内 move 再入 →
map_reentry 原样冒泡为通知异常、首次 move 已提交、门闩复位；pcall 吞掉则外层完整、
内层零状态、外层回执不清）；⑧ 跨会话隔离（A 异常回执不影响 B、回执按会话独立、
clock 各自推进、A 复位后重试零耗时）；⑨ 存读继续（成功存读三态一致续用 cost=4/
通知异常后存读=已提交状态一致、恢复回执 nil、重试零耗时）；⑩ 静态守卫（恰 require
白名单三文件/桥零代发零动态执行/十键 nil/桥 snapshot-restore 真实节往返/未绑定 kit
惰性解析兜底）。

**回归有效性验证**（防"测试永不失败"）：临时把 `commit_body` 还原为旧"map 层先提交、
mud 门随后、拒绝不回滚"时序 → test_map_consistency PASS 9 FAIL 1（恰 ③"map 层零
改动（业务拒绝不移动）"）、test_multi_map_bridges PASS 4 FAIL 1（恰 ② 同名断言）
——失败恰为本批缺陷症状；随后从字节级备份恢复修复版（`diff` 全等复核），复跑
10/10 与 5/5。临时还原未留残迹（备份文件仅存于临时调试目录）。

## 4. 验证记录（本 ask 实跑）

宿主：`python -I` + lupa Lua 5.1（tools/lupa-lua51）。定向调试用临时单文件运行器
`.tmp-map-consistency/run_one.py`（镜像 scripts/run_tests.py 装配 + READER runner
环境）；最终全套以 `.zcode/verify_map_consistency.py` 经公共入口恰运行一次。

| 命令 | 结果 |
| --- | --- |
| 基线（改前）：`python -I scripts/run_tests.py` | TESTS-PASS 894 FAIL 0 |
| tests/test_multi_map.lua（改后定向） | PASS 7 FAIL 0 |
| tests/test_multi_map_bridges.lua（改后定向） | PASS 5 FAIL 0 |
| tests/test_map_consistency.lua（新专项定向） | PASS 10 FAIL 0 |
| 变异回归（旧时序注入）两文件 | 9/1、4/1（恰缺陷症状断言） |
| 恢复后复跑 + `diff` 备份全等 | 10/0、5/0、IDENTICAL-RESTORE |
| `.zcode/verify_map_consistency.py --selftest` | MAP-CONSISTENCY-SELFTEST-OK criteria=10 |
| 最终验收：`python -I .zcode/verify_map_consistency.py` | 见文末运行行（MAP-CONSISTENCY-PASS 才通过） |

## 5. 语义边界（如实声明）

- 通知异常后"已送达通知引发的宿主外部副作用不承诺回滚"（resources-contract §6 同
  边界）——本批不改；三能力**状态**恒一致，事件面 best-effort（回执 notified=false
  即其明确回执）。
- 回执不持久化：restore 后 `move_receipt()==nil`——已提交节状态即持久事实，无挂起
  恢复标记需求（通知非待完成业务步）；持久"可恢复状态"由三节一致性本身承担（⑨
  实证）。
- 提交段内部错误回滚防的是底座缺陷/缺陷 kit（真实装配下提交段门后各步不可失败：
  map 节纯表写、clock 对非负整数 cost 无失败路径、mud 门后为纯视图+缓冲发布）——
  回滚接线使 `{committed=false}` 回执在一切路径下为真，不伪报。
- kit 为一次会话耗材、map.def 深拷贝快照、闭包经原 kit 惰性解析——均沿旧设计零变；
  本批只增端口面，未改 require 白名单、未改存档节形状（回执不入档）。
- 专项独立运行收尾行 `TESTS-MAP-CONSISTENCY PASS n FAIL n`（READER 存在即 runner
  环境，不 os.exit）；接线归本批 run_tests.lua 追加行。
