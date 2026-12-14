# WORLD-EVENTS-EFFECTS-HANDOFF.md -- 世界事件资源效果桥 + MUD explore 触发源批交付记录（2026-11-30）

合同：`.zcode/world-events-effects-contract.md`（2026-11-30，冻结面 §2/§3/§5/§6）。本文只记录实改文件与实跑结果，不预写结论。

## 1. 实改文件

| 文件 | 动作 | 说明 |
| --- | --- | --- |
| `kernel/multi/world_events.lua` | 最小改（合同 §2） | ① `EFFECT_KEY_WHITELIST` 增加 `resources=true`（透传面登记）；② `build_event` 效果段对 `effects.resources` 仅表形状检查后原样带入 `event.effects`（零解释零应用）；③ 触发应用段 `set_attributes` 迭代加缺席守卫（事件只带 resources 键时引擎零属性写入，两遍式语义不变）。载荷/发布/预算/存档形状零变化（§6.3 保持）。 |
| `kernel/multi/mud.lua` | 最小改（合同 §2） | `handle.execute`/`handle.execute_action` 包装层：机器结果 `success` 且命令为 explore（动词 `explore`/`search` 或动作 kind/id=="explore"）时恰发一次 `mud_explored{room_id}`（能力层 `session_state.publish`，机器零改动；发布异常原样冒泡，battle_started 同径）。 |
| `kernel/multi/world_events_resources.lua` | 新建 | 资源效果桥：订阅 `world_event_triggered` → 事件 `effects.resources.transact` 规则经 `rules:apply`（黑盒三段冻结）→ `txn_gate.receipt` 真实回执判定；未提交 → `fail("world_event_effects_blocked")`（事件已触发不回滚，资源侧零副作用）。setup 期内容自校验（恰 `{transact=rule}`、rule 恰 `{conditions?,effects?}`）；无状态节 `world_events_resources` 恒空（事务窗口在途 `save_in_transaction` 拒导出）；require 白名单恰 `{kernel.util, kernel.multi.session_state, kernel.multi.resources.txn_gate}`。 |
| `kernel/multi/mud_world_events.lua` | 新建 | explore 触发源桥：订阅 `mud_explored` → `world_events:try_trigger("explore")` 恰一次；无状态节 `mud_world_events` 恒空；require 白名单恰 `{kernel.util, kernel.multi.session_state}`。 |
| `tests/test_world_events_resources.lua` | 新建 | 9 项：静态守卫/形状/恰一次应用/blocked 响亮零副作用/无映射零操作/双会话隔离/存档节空+恢复续接/未装桥透传/非法键装配期拒绝。 |
| `tests/test_mud_world_events.lua` | 新建 | 8 项：静态守卫/形状隔离/无合格事件零副作用/explore 命中恰一次/look 不触发/search 别名/三桥 E2E（explore→事件→资源恰一次）/存档节空+恢复续接。 |
| `tests/run_tests.lua` | 接线 | 末位追加两专项（只追加不删）。 |
| `.zcode/verify_world_events_effects.py` | 新建 | 验收编排：公共入口恰一次，FAIL=0、PASS≥1112、专项 9+8 实跑、无 [FAIL] → `WORLD-EVENTS-EFFECTS-PASS`。 |
| 本文件 | 新建 | 交付记录。 |

## 2. 实跑记录（2026-11-30，全部本会话实跑）

- `python -I scripts/run_tests.py` → **TESTS-PASS 1112 FAIL 0**（基线 1095 + 本批 17）。
- `python -I .zcode/verify_world_events_effects.py` → **WORLD-EVENTS-EFFECTS-PASS pass=1112（门槛=1112, 专项 9+8）fail=0**，exit 0。
- 回归：`python -I .zcode/verify_battle.py` → **BATTLE-PASS checks=8/8 pass=1112 fail=0**，exit 0。
- 开发过程修正（测试侧）：事件 `description` 必须非空白；`mud_rooms` 必须数组；mud 需显式 `ensure_initial_room()`（setup 不自动进场）；`H.eq(a, b)` 断言方向（期望=第一实参）。

## 3. 已知边界与登记项（如实）

- **`verify_world_trade.py` 禁改快照陈旧（既有状态，非本批引入）**：其 sha256 快照含 `mud.lua`/`mud_content.lua`/`mud_machine.lua`/`inventory.lua`/`wallet.lua`/`main.gui_script` 等，自后续授权批（mud-time-conditions、interaction 等，均早于本批）起即报「禁改文件被改动」14 项，且该脚本在存在未过项时仍退出 0（未打印 WORLD-TRADE-PASS）——门禁脚本自身的缺陷与陈旧一并登记为维护项，本批不越权改它。本批回归以 `verify_battle.py`（PASS）与全套 `TESTS-PASS 1112 FAIL 0` 为准。
- `mud_explored` 载荷当前仅 `{room_id}`；逐房间 trigger 词表、explore 冷却/消耗语义在合同 §6 非目标（另立合同）。
- 旗标面（C# setFlag/lifeAttributes）不迁：旗标联动走既有 `world_events_story` 桥（合同 §6）。
- 资源效果恰一次为进程内/单会话口径（transact 回执 + 无重放结构）；跨进程恰一次不宣称（与 BATTLE-HANDOFF §5 同口径）。

## 4. 能力矩阵同步

`CORE-CAPABILITIES.md` §2/§3/§5/§7 已随本批更新（效果桥/explore 触发源落地；世界事件↔resources/mud 桥从未建成转已建成；下一优先级顺延）。
