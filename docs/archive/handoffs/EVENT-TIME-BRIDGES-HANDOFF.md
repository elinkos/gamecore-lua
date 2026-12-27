# EVENT-TIME-BRIDGES-HANDOFF.md

日期：2026-11-24（event/time 两桥最终集成批）
范围：把前两批已完成、按 ask 明确「接线归集成者」的两份独占模块/专项接入公共入口，
并补一份组合端到端验收；不重做两桥语义，不扩世界事件/剧情系统，不修改
GUI/adapters/examples/build/artifacts/资源事务。

## 1. 本批交付

新增：

- `tests/test_event_time_integration.lua`：7 用例组合端到端（见 §3）。
- `.zcode/verify_event_time_bridges.py`：验收编排（EVENT-TIME-BRIDGES-PASS）。
- 本文件。

修改（均为本批直接必需）：

- `tests/run_tests.lua`：files 清单末尾**只追加**两条专项
  `tests/test_world_events_story.lua`、`tests/test_mud_time_conditions.lua`
  （65 → 67 条；原条目一字未动）。
- `kernel/multi/world_events_story.lua`：drain 对账最小修复（见 §4），并加源码注释。
- `.zcode/test_battle_verifier_regression.py`：清单快照常量 65 → 67（只追加的必然
  同步；见 §5），文档串同步。

两桥源模块 `kernel/multi/mud_time_keys.lua`、`kernel/multi/world_events_story.lua`
的语义/存档/白名单均未改动；`kernel/multi/world_events.lua`、`kernel/multi/story.lua`、
`kernel/multi/mud*.lua`、`kernel/multi/time_keys.lua`、`kernel/multi/clock.lua` 零改动。
未新增任何 world_events/story 公开完成查询 hook——`story:is_segment_completed` 既有
公开面已足够（修复只消费它）。

## 2. 接线与验收口径

- 公共入口 `tests/run_tests.lua` 本批**只追加两专项**（ask 原文）。新增组合端到端
  文件**不占** files 清单，由验收脚本以独立 Lua VM 运行——因此本批追加数恰为 2。
- 验收命令（执行一次）：

  ```
  python -I .zcode/verify_event_time_bridges.py
  ```

  该脚本对 `tests/run_tests.lua` 只运行一次；五族检查：§A 静态接线、§B 公共入口
  逐文件基线、§C 两专项实际 PASS、§D 组合端到端、§E 旧战斗器纯解析负控。

## 3. 组合端到端用例面（tests/test_event_time_integration.lua，7/7 PASS）

1. 静态守卫（两桥 require 白名单）与加载隔离（组合会话全程无 legacy 十键）。
2. 无 RPG：事件只入队 → drain 挂起 → save/restore 后 drain 不抢跑 → 回应完成 →
   drain 仅确认；确认后重复 drain 零派发，剧情段完成事件不增。
3. 同一 `event_id` 两次真实发生：两条实例 id（`#1`/`#2`）各自派发完成，确认账本
   两条，不合并不丢失。
4. 资源提交异常（挂起路径）：`transact` 已提交、监听器抛错 → `applied_command`
   恢复标记 → save/restore → `story:resume` 消费标记 → drain 仅确认；
   余额 90 / 物品 1 恰一次，段完成事件恰一次。
5. 资源提交异常（同步派发路径）：异常发生在 bridge drain 的 `story:start` 内 →
   条目 `failed`；宿主 `resume` 完成后 drain 必须确认而非重跑（本批修复，见 §4）。
6. MUD 时间条件只读 + 三入口一致：无键时 `build_room_view` / `execute` /
   `execute_action` 同径 `condition_not_met` + 同文案；`time_keys`/`mud` 私有节
   逐字段不变、零事件；宿主置键后三入口同径放行。

## 4. 集成期发现并修复的缺陷（world_events_story）

现象（修复前实跑证据）：同步派发路径中，`transact` 已完整提交后通知监听器抛错，
`story:start` 抛错 → bridge 将条目记 `failed`（正确）。宿主 `story:resume` 消费
恢复标记完成该段后，再次 drain 时旧实现进入 `failed` 分支直接 `story:start`
重跑整段——集成用例 ⑤ 实测 `ran[1].status` 为 `prompt`（剧情被重新启动），
而非 `completed`。该重跑会再次执行已提交的 `transact` 命令，即「异常恢复后重复
派发」。用既有 `story:is_segment_completed` 即可判定。

修复（`kernel/multi/world_events_story.lua` drain 的 `else` 分支）：仅当
`item.status == "failed"` 且其剧情段已真实完成时，直接 `confirm_at` 确认移除，
不再 `story:start`。`queued` 不受影响——同段映射的多个事件实例仍各自重放
（第 3 条用例守住）。修复后 ⑤ 由 FAIL 转 PASS，专项 `test_world_events_story.lua`
21/21 零回归。

归因安全性：`failed` 只可能由该条目自身的 `story:start` 抛错产生；此时剧情
runtime 处于 mid-advance，后续条目因 `is_busy` 不会抢跑，故该段之后的完成只能
来自本实例的恢复（宿主 resume），不会误认其它实例。

## 5. 旧战斗器判据与纯解析负控

- 本批把 files 清单 65 → 67，`verify_battle.py` 的 `RUNNER_FILE_LIST_MIN=65`
  仍成立（只增不减），无需改。
- `.zcode/test_battle_verifier_regression.py` 的真实清单快照常量同步为 67
  （只追加的必然结果；否则 A6 会按旧 65 误报）。其 A6 仍复证旧「首个 `}`」
  截断法在真实文件上只有 39 条（< 67），负控保持有效。
- 实跑：`python -I .zcode/test_battle_verifier_regression.py` → `Ran 21 tests … OK`。

## 6. 验收实际输出（2026-11-24）

```
§A 静态（桥在场/白名单/清单 67/两专项/集成不占清单）: PASS
§B 公共入口: PASS (TESTS-PASS 1084 FAIL 0)
§C 两专项实际执行（world_events_story=21 / mud_time_conditions=18）: PASS
§D 集成端到端（独立 Lua VM 7 用例）: PASS (PASS 7 FAIL 0)
§E 旧战斗器纯解析负控（21 tests OK，快照 67）: PASS
EVENT-TIME-BRIDGES-PASS checks=5/5 pass=1084 fail=0 integration=7
```

逐文件核对（脚本 §B 自动校验 + 事后解析 stdout）：本批前 65 个文件逐文件
`[PASS]` 数与基线**完全相同**（无一处下降；合计 1045）；新增两专项 21 / 18；
总计 1084，FAIL 0。基线表内嵌于验收脚本（来源：`.zcode/battle-verify-rerun.log`
的 1045 实跑分段）。日志留痕：`.zcode/event-time-bridges-stdout.log`、
`.zcode/event-time-bridges-stderr.log`（stderr 为空）。

## 7. 未做/未验证（如实）

- 未运行构建、打包、examples、GUI/adapters 交互验证（不在本批范围）。
- 未修改 `tests/test_world_events_story.lua` / `tests/test_mud_time_conditions.lua`
  的内容；两文件作为既有专项原样接线（21 / 18 用例全过）。
- 验收脚本第一次运行曾因脚本自身的两处解析错误（集成汇总行下标、Windows
  `\r\n` 下 `^OK$`）报 FAIL；修正后重跑通过。公共入口自身在该次与最终次均
  `TESTS-PASS 1084 FAIL 0`。

---

# 修复批（2026-11-24，独立复核对抗探针）

上一批 §4 的对账修复被验收判为**未通过**：其“归因安全性”论证不成立。本节记录
两处缺陷、修法与实证。只改 `kernel/multi/world_events_story.lua`、
`tests/test_world_events_story.lua`（精确增强）并新增
`tests/test_world_events_story_edges.lua` 与本文件；未改 story/world_events/mud/
资源事务/地图/战斗/GUI/examples/build/artifacts，未改 `tests/run_tests.lua`
（归本批收尾统一追加）。

## 8. D1（阻断）：failed + is_segment_completed 捷径吞实例

复现（探针，已在本机实跑）：先真实完成段（命令计数 1）→ 同事件第二实例入队 →
在 `story_state_changed` 回调内 drain → 推进门闩抛 `story_reentry`，条目 failed →
空闲 drain 旧实现走 `failed and is_segment_completed` 捷径：`dispatched=0`、
`status=completed`、`ack=true`，实例被零派发确认移除。`is_segment_completed` 是
段级、跨多次 start 与存档永久粘滞（story.lua:452-455/585-589/612），故“完成只能
来自本实例”不成立，违反合同 §3.2（N 次发生各占实例）与 §3.7（failed 保留）。

修法（实例级判据，非段级）：pending 条目新增可选第七键 `dispatch_started=true`，
在 `story:start` 之前写入并随条目入档；仅当“本实例标记在场且段已完成”才确认移除。
标记语义：
- 派发前该段已完成 → **不留标记**（后续观察到的完成无法归因于本实例）；
- 派发被 `story_reentry` 门闩拒绝（进入剧情机器之前即抛错）→ **撤回标记**；
- 本实例运行中途失败、宿主 resume/rescue 使段完成 → 标记保留，对账确认。
因此“段已完成”被观察到时必来自本实例这次运行；无标记的 failed 一律重新派发。
queued/prompt 分支不变（prompt 状态本身即本实例挂起证据，见合同 §3.5①“busy 亦可
确认”，本批未改其语义）。

## 9. D2：failed→prompt 未清 error → save 后 restore 判 save_invalid

复现（实跑）：failed 条目空闲重试转 prompt 时旧实现只改 `status`，`error` 残留 →
save→restore 经 validate 拒绝：`world_events_story.pending[1].error 仅 failed 条目
可携带，实际 status=prompt`（`save_invalid`）。修法：转 prompt 时 `item.error = nil`；
validate 仍保持“error 仅 failed 可携带”并新增 `dispatch_started` 若在场必须为
true 的校验；load_data 原样深拷贝回填，与新形状一致。

## 10. 新增专项与实证结果

`tests/test_world_events_story_edges.lua`（9 用例，真实桥+真实 story 会话，无计时/
无栈溢出判据）：

- A 同段预先完成 → 第二实例空闲派发仍真跑一遍（计数 2）不被吞。
- B D1 探针：回调内 `story_reentry` → failed 且**无标记**；空闲 drain
  `dispatched=1`、计数 2、确认 `ev_a#2`（不再零派发确认）。
- C 本实例已开始（标记在场）→ 宿主 resume 完成 → drain `dispatched=0` 确认且
  段不重跑（bump 仍为 1）。
- D D2 探针：failed（无标记）→ 重试转 prompt（error 清空、标记在场）→
  save→restore 成功 → 回复完成 → drain 确认。
- E prompt+queued 跨档：恢复先即停保留、回应后同轮确认+续派；再存再读
  confirm=false、drain 零派发（不重复确认、不丢待派发）。
- F/F2 派发预算 64/65 与重入边界不退化（65→64+1；回调内两条均失败保留，
  空闲全清且各执行一次）。
- G validate 新形状（`dispatch_started` 非 true 拒绝；prompt 带 error 仍拒）。
- H 桥 require 白名单恰二、无 IO/动态执行通道不回退。

负控实证（临时撤销修复后在本机实跑，随后原样恢复）：
- 去掉捷径的 `dispatch_started` 条件 → B 失败于“dispatched=1 期望 1 实际 0”，
  F2 失败于“两次真实派发 期望 2 实际 1”，与缺陷 1 报告一致。
- 注释掉 `item.error = nil` → D 失败于“转 prompt 时清空 error”；另以独立探针
  实跑 save→restore，得到
  `restore_ok=false code=save_invalid`、消息
  `pending[1].error 仅 failed 条目可携带，实际 status=prompt`，与缺陷 2 报告一致。

定向实跑（未跑完整套件）：
- `tests/test_world_events_story_edges.lua` 独立 Lua 5.1 VM：PASS 9 FAIL 0。
- `tests/test_world_events_story.lua`：PASS 21 FAIL 0（含精确增强：⑥ prompt 条目
  断言标记在场；⑨ 断言门闩失败条目无标记且重试 `dispatched=1`）。
- `tests/test_event_time_integration.lua`：PASS 7 FAIL 0（⑤ 同步派发对账不变）。

## 11. 未做/已知边界（如实）

- 未运行完整回归、构建、打包、examples、GUI（由后续脚本统一运行）。
- 存档形状由“pending 条目恰六键”变为“六键 + 可选 `dispatch_started`”；合同
  `.zcode/world-events-story-contract.md` 不在本批允许修改范围，故未改动，需合同
  维护方同步 §4.1（本条为待办，不影响运行期校验）。
- 修复前产生、未带 `dispatch_started` 的旧档：failed+段已完成 不再被自动确认，
  会重新派发一次（保守取向：宁可重跑也不吞实例）。新档携带标记，不受影响。
- 挂起（prompt）分支沿用“段完成即对账”语义（合同 §3.5① 明示 busy 亦可确认）；
  同段预先完成后再以对白段重放时，该分支的段级完成判据存在同类理论风险，本批
  未改（不在两处上报缺陷内，且改之会动 §3.5① 契约语义）。

---

# 追加：实例归属修复批（2026-11-25）

## 12. 阻断缺陷：`dispatch_started` 在“段预先完成”时撤标 → 重复执行

上一批 §8 的实例级标记仍以段级状态做前置条件：
`item.dispatch_started = (not story:is_segment_completed(seg)) or nil`。段级完成态
永久粘滞（story.lua:585-589），于是“段在派发前已完成”的第二实例虽然真的要再跑
一遍段体，却拿不到标记。复现（本机实跑探针 `/tmp` 临时脚本，不改仓库）：

- 事件第 1 次 → drain 完成，段体计数 1；
- 同事件第 2 次 → 完成通知监听器抛错 → 段体计数 2、条目 failed、标记 nil；
- 宿主 resume 完成 → 再 drain：无标记 → 重新派发 → **段体计数 3**。

实测 `initial RUNS 1 → after second RUNS 2 → FINAL RUNS 3`，确认与上报一致
（1→2→3）。根因不是“是否派发过”，而是“这次派发造成的完成”无法与历史完成区分。

## 13. 修法：运行身份 + 本次运行完成事件（ask ②+① 组合）

不使用 `is_segment_completed` 做任何归属/确认判据（仅保留 busy 门闩）。条目携带
两个可选派发标记键（合同 §4.1 已同步）：

- `dispatch_run`（正整数）：每次 `story:start` 之前自增写入并随条目入档，是本实例
  本次运行的唯一身份；`story_reentry` 在进入剧情机器前抛错 → 撤回身份（该次派发
  未开始），空闲后重新派发。
- `run_completed=true`：桥监听 `story_state_changed` 的 `segment_completed`
  （story.lua:452-456），只归属“当前在途实例”（`segment_id` 匹配 + `dispatch_run`
  在场 + 未记录）。该事件只在本运行真的执行到完成步时发布，故历史完成无法冒充。

drain 对账：failed/prompt 仅当 `run_completed=true` 时直接确认（`dispatched=0`），
绝不重跑；无证据的 failed 一律重新派发。宿主监听器先于桥监听器抛错中断完成发布
（§8.1 既有边界）时，条目保持 failed/prompt，不确认也不重派，下一次成功完成发布
（典型=resume）再归属确认。

## 14. 专项与负控（tests/test_world_events_story_edges.lua，重写为 11 用例）

全部以“段体执行计数”为唯一证据，无计时、无栈溢出判据：

- A 同 event_id 两次真实发生 → 段体恰 2 次、两实例各确认。
- B 单实例跨 `story_reentry` 重试与存读：拒绝无证据 → save/restore → 空闲 drain
  真派发 → 段体恰 1 次。
- C 段预先完成 + 完成通知抛错（上游监听器先抛）：本实例恰 1 次（总 2）→ resume
  再发布后 `run_completed` 归属 → drain `dispatched=0`，总仍 2（原缺陷为 3）。
- C2 桥先于抛错监听器观测完成（同步捕获）：`run_completed` 当场在场 → 零派发确认。
- D failed→prompt 清 error（D2 保持）→ save/restore → reply → 段体恰 1 次、不重确认。
- E prompt+queued 跨档；再存再读 confirm=false、drain 零派发。
- F 派发预算 64/65 不退化。
- G validate：`dispatch_run` 正整数、`run_completed` 须 true 且有 `dispatch_run`；
  prompt 带 error 仍拒、未知键仍拒。
- H 静态守卫：require 恰二、无 IO/动态执行，且代码面不再出现
  `is_segment_completed`。
- J 同段预先完成后新实例挂起重放：挂起未完成（`run_completed` 空）时零确认零派发
  （旧段级判据会在此提前确认、零执行吞实例）；reply 后恰再执行 1 次（总 2）。
- I **负控**（运行时改载源码副本，不改仓库文件）：把唯一写入点
  `item.run_completed = true` 替换为 `nil` → C 场景退化为 `dispatched=1`、段体
  **3 次**。即被撤掉的“完成证据写入”正是 C 中
  `dispatched=0` 与 `总 2` 两条断言的承载者（若该条件不承载，负控断言
  `3 次` 会失败，测试即报错）。

## 15. 验收（本机实跑）

- `python -I .zcode/verify_event_time_bridges.py` → `EVENT-TIME-BRIDGES-PASS
  checks=5/5 pass=1095 fail=0 integration=7`
  （§A 清单 68/三专项、§B TESTS-PASS 1095 FAIL 0、§C 专项 21/18/11、
  §D 集成 7、§E 旧战斗器负控 21 tests OK）。
- `python -I .zcode/test_battle_verifier_regression.py` → `Ran 21 tests ... OK`
  （快照常量 67→68，仅此一处数值，经编排者授权）。
- `tests/run_tests.lua` 只追加 `tests/test_world_events_story_edges.lua` 一条，
  全文件该路径字面恰出现一次（65+2+1=68）。

## 16. 边界（如实）

- 完成事件经 `session_state.publish` 同步分发；桥监听器注册晚于构造期 host
  listeners（game.lua:181-183）。若更早注册的 host 监听器在完成通知栈内抛错，
  该轮桥无法观测（§8.1 既有边界）——条目保持 failed/prompt，不重派；待下一次
  成功完成发布再归属。若宿主对同一事件永久抛错，剧情无法完成，条目长期保留
  （宁可挂账也不重复执行或零派发吞掉）。
- 未运行构建/打包/GUI/examples；完整回归已由上述验收脚本执行。
