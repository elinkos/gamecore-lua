# REENTRY-LOAD-GUARD-HANDOFF.md — 重入守卫×加载写入口守卫集成批（2026-11-22）

## 0. 批次与 ask

- ask：读取 world-events-reentry 与 trade-load-guard 两交付；允许本批文件最小修复、
  wallet/inventory 加载写入口必要守卫、`tests/run_tests.lua` 只追加两专项；旧有限重入
  断言仅在明确新契约下精准更新并记录、不能删除失败防护；新增
  `.zcode/verify_reentry_load_guard.py` 与本 handoff；基线 872 所有分段保留、专项
  实际执行、预算用调用次数证明而非栈溢出；全部危险写入口守卫需专项覆盖；验收脚本
  `python -I` 现有 lupa 公共入口恰一次，FAIL0 且分段完整才输出
  REENTRY-LOAD-GUARD-PASS，行首 [FAIL]/异常/缺段非零退出。集成只定向调试，不跑全套
  （唯一一次全套运行 = 验收脚本对公共入口的正式运行）。

## 1. 两交付现状核验（集成动工前，定向实跑）

- `tests/test_world_events_reentry.lua` → TESTS-WORLD-EVENTS-REENTRY **PASS 11 FAIL 0**；
  守卫实现在 `kernel/multi/world_events.lua`（MAX_REENTRY_DEPTH=8 / MAX_CALL_EVENTS=512、
  run_top_level 双闸、全出口复位 pcall），与 WORLD-EVENTS-REENTRY-HANDOFF.md 一致。
- `tests/test_trade_load_guard.lua` → TESTS-TRADE-LOAD-GUARD **PASS 8 FAIL 0**；守卫在
  `shop.lua:716-721`（load_data）、`chest.lua:389-393`（set_capacity）、
  `chest.lua:664-673`（load_data），与 TRADE-LOAD-GUARD-HANDOFF.md 一致。
- 公共入口 `tests/run_tests.lua` 两批均未接线（files 列表 57 条目，含 shop-commit/
  bounds 两行）——本批唯一共享写面。

## 2. 本批改动清单（恰三改两新，快照 diff 硬约束见 §6）

1. **`kernel/multi/resources/wallet.lua`**（TRADE-LOAD-GUARD-HANDOFF.md §3.1 处方）：
   - `handle.load_data`（现 wallet.lua:338-393）加事务窗口守卫：目标会话
     `txn_gate.active(target)`（target = 实际被写入会话 `(util.is_table(st) and st) or
     session`，与下方 `section_data(st)` 同一目标；chest.lua 同款写法）在途 →
     `util.fail("transact_reentry", ...)`；**守卫先于形状校验**（grant/spend 的
     check_mutation 入口纪律同款）。st 非表跳过守卫——由 section_data 对非表 state
     的原始错误兜底，直接误用面不变（chest/shop 同款边界）。
   - **上限镜像**（§3.1 第二缺口：load_data 纯清-重填零校验，validate 的 [0,2^53-1]
     上限面 wallet.lua:304-308 只保护 restore 底座路径）：`data.balances` 逐键核验
     （balances 非表 → invalid_argument「应为表」；键非空串、值整数∈[0, MAX_SAFE]，
     消息含字段名与实际值，镜像 validate 同面）——在清-重填【前】预检，坏数据响亮
     失败且节零改动。restore 路径 validate 先行拦截同面数据 → 行为不变。
   - 文件头 §3.5 重入守卫段补两行（守卫面 + 镜像面披露）。
2. **`kernel/multi/resources/inventory.lua`**（TRADE-LOAD-GUARD-HANDOFF.md §3.2 处方）：
   - `handle.load_data`（现 inventory.lua:503-562）加事务窗口守卫（target 解析与
     wallet 同款；先于形状校验）。
   - **stack_limit 交叉核验**（第二缺口：原只校验结构与 count∈[1,2^53-1]，无 validate
     的 inventory.lua:460-469 交叉面——实证注入 potion=100 绕 stack_limit=5）：在
     清-重填【前】预检，对 `util.is_array(data.entries)` 中形状合法条目（table 且
     count 为整数）按 setup 快照 `items` 核验：已知定义且声明上限且 count 超限 →
     invalid_argument（消息含条目下标/物品 id/上限/实际值）；**节零改动**（否则
     「报错后仍留下超限状态」比缺口本身更糟：此后 add/remove 因超限拒绝、状态不可经
     正常通道修正）。形状非法条目不进本面（交给既有逐条 expect，消息面不变）；未声明
     id/未声明上限/无 content 快照维持结构校验（§2.8 不对称边界，restore 无 content
     时快照空集同理，与 validate 同面）。既有清-重填后逐条 expect 面零改动。
   - 文件头 §3.5 重入守卫段补两行（守卫面 + 交叉核验面披露）。
3. **`tests/run_tests.lua`**：只追加不删——第 58/59 条目恰为
   `tests/test_world_events_reentry.lua`、`tests/test_trade_load_guard.lua`
   （run_tests.lua:275、289），前 57 条目与基线逐项同序（验收判据钉死）。
4. **`tests/test_trade_load_guard.lua`**（ask 授权扩展：「全部危险写入口守卫需专项
   覆盖」+ run_tests 只追加两专项 ⇒ 第三测试文件不可接线，守卫覆盖并入本专项文件；
   ①-⑧ 交付组零改动）：新增 ⑨⑩⑪ 三组（见 §4）+ 文件头集成扩展注记。
5. **新增 `.zcode/verify_reentry_load_guard.py`**（§6）与
   **`.zcode/reentry_load_guard_baseline_files.json`**（2026-11-22 集成动工前全仓
   sha256 快照，434 文件——快照时点=两交付已落盘、本集成未动工）。
6. 本 `REENTRY-LOAD-GUARD-HANDOFF.md`。

其余一切文件字节级不变（含 world_events.lua/shop.lua/chest.lua/txn_gate.lua/
world_random.lua/`tests/test_world_events_reentry.lua`/两交付 handoff）。

## 3. 守卫语义（五入口统一面）

- 五个危险直写私节写入口（shop:load_data、chest:set_capacity、chest:load_data、
  wallet:load_data、inventory:load_data）统一：目标会话窗口在途（`txn_gate.active`
  公开只读查询，提交段+通知段一并覆盖）→ fail("transact_reentry")，守卫先于形状
  校验、先于任何写入。提交段也拒绝的论证同 TRADE-LOAD-GUARD-HANDOFF.md §2：transact/
  chest 提交段只调用 handle 的 grant/spend/add/remove（transact.lua:321-350、
  chest.lua:308-338），从不回调任何 load_data/set_capacity——栈内到达者必非事务自身
  提交调用（wallet/inventory ⑪ 组桩注入实证提交段拒绝：扣款/库存按快照回滚、
  receipt committed=false、窗口复位）。
- 守卫跟随被写会话（弱键窗口表按会话隔离）：恢复期/无窗口单独调用 no-op（save→
  multi.restore 真实回填路径 ⑤⑨ 组钉住）；A 通知段内写 B 会话合法、B handle 写 A
  会话被拒（⑥⑪ 组）。
- 异常门闩复位：通知异常路径窗口复位由 txn_gate.notify:185 承担、提交段内部错误由
  cancel 承担；复位后五入口立即恢复可用（⑦⑪ 组）。
- wallet/inventory 的守卫只闭合「窗口在途」绕过面；「无窗口直接误用」面由镜像校验
  闭合（上限/stack_limit），两层相互独立、缺一即有绕过（⑨⑩ 组 (a)(b) 两段分别钉住）。

## 4. 守卫专项覆盖矩阵（tests/test_trade_load_guard.lua，11 组全绿）

| 危险写入口 | 通知段拒绝 | 提交段拒绝 | 无窗口合法/误用面 | 恢复期 | 跨会话 | 异常复位 | 静态接线 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| shop:load_data | ② | ⑧ | ⑤ | ⑤ | ⑥ | ⑦ | ① |
| chest:set_capacity | ③④ | ⑧ | ⑤ | ⑤ | ⑥ | ⑦ | ① |
| chest:load_data | ③④ | ⑧ | ⑤ | ⑤ | ⑥ | ⑦ | ① |
| wallet:load_data | ⑨(a) | ⑪(b) | ⑨(b)(c) | ⑨(c) | ⑪(a) | ⑪(b) | ⑨ |
| inventory:load_data | ⑩(a) | ⑪(c) | ⑩(b) | ⑨(c)（restore 整 record 含 inventory 节真实回填 potion=1，交叉核验放行）+⑤（空 entries 回填） | ⑪(a) | ⑪(c) | ⑩ |

⑨ 组新增断言：通知段三形态（清空载荷/2^60 注入/坏形状）全 transact_reentry 且守卫
先于上限镜像（越上限载荷也报 transact_reentry 而非 invalid_argument）；余额保留
（970）；无窗口逐面误用（越上限/负值/非整数/空键/balances 非表/缺 balances/缺 data）
全 invalid_argument 且节零改动；dot/colon 合法清-重填；save→restore 回填。
⑩ 组新增断言：通知段 potion=100 整箱注入（修复前实证成功）被拒、库存保留；无窗口
超限 invalid_argument（消息含 stack_limit 与 potion）且节零改动；恰 stack_limit=5 与
无上限物品恰 MAX_SAFE 合法；零 count/entries 非数组/缺 data 仍走既有 invalid_argument
面。⑪ 组新增断言：A 通知段内写 B 会话 wallet/inventory load_data 成功、B handle 写
A 会话被拒（守卫跟随被写会话）；提交段桩注入（stub inventory:add 钩子调真实
wallet:load_data / stub wallet:spend 钩子调真实 inventory:load_data，test_shop_commit
.lua:140-236 先例）→ transact_reentry 原值冒泡、快照回滚、receipt committed=false、
窗口复位、复位后入口恢复可用。

**负控（TEMP-REVERT，真实实跑）**：把 wallet.lua/inventory.lua 两处守卫+镜像/交叉
核验整体剥离后复跑 → **PASS 8 FAIL 3**——恰 ⑨⑩⑪ 三组失败、①-⑧ 全过（证明新断言
真实钉住新守卫，且对交付批 ①-⑧ 断言零扰动）；随后按字节备份恢复（sha256 逐一相等
复核），复跑 **11/0**。

## 5. 旧有限重入断言核验（如实记录：零更新需求）

- 旧「有限重入」断言面（test_world_events_bounds ⑩⑩b⑩c：良性重入/多级重入/外链 64
  帧+监听器内重触发 64 帧子链 total=128；test_multi_world_events；once 环 total=2）：
  定向复跑 **全部保持通过**（bounds 16/0、multi_world_events 22/0、world_random 8/0、
  world_events_integration 11/0）——新契约（深度 8/总量 512）是旧合法形状的纯上界
  收紧，⑩c total=128 与全部旧形状恰在新预算内，**无一断言需要更新、无一防护被删**。
- 旧 load_data 直接误用面（test_inventory_bounds ⑧「响亮失败…不断言零改动」、
  test_resources_wallet §3.6、test_resources_inventory §3.6）：复跑全过
  （inventory_bounds 8/0、resources_wallet 29 [PASS] 0 [FAIL]、resources_inventory
  21/0）——镜像/交叉核验只在「validate 同面数据」上拒绝，旧合法载荷（free 无上限恰
  MAX_SAFE、gem=1≤limit、herb=7≤10、restore 载荷）全部放行，消息面/错误码零变化。
- 定向回归共 30 个既有专项全绿（wallet/inventory/bounds/atomic/transact/integration/
  shop 三件/world_events 四件/consumption 两件/rules 两件/expression/multi_game 两件/
  time_keys 族/story_time_keys/clock/map 两件/mud 族/mud_story_consistency/
  story_command_recovery/story_resources，逐文件 [FAIL] 行计数=0；收尾行见 §7 表；
  未逐一列举的本批未触碰模块由验收运行统一覆盖）。

## 6. 验收编排 .zcode/verify_reentry_load_guard.py（已实跑）

与 verify_trade_event_bounds.py 同范式：`python -I` 现有 lupa 公共入口
（tests/run_tests.lua，宿主适配与 scripts/run_tests.py 完全同一）**恰运行一次**，
从真实输出与仓库文件状态解析判据：① 运行器正常结束且 FAIL=0；② PASS ≥ 872
（ask 给定基线）；③ 872 基线 57 分段逐段在场、段内无真实加载失败标记（行首
`^\s*\[FAIL\] 测试文件加载失败:`，不用裸子串防误伤）；④ 本批两专项段实际执行且
足额（reentry [PASS]≥11、trade [PASS]≥11、段内 [FAIL]=0、收尾行在场）；⑤ 全输出无
任何行首 [FAIL]（CRLF 归一后行首锚定）；⑥ 快照 diff（run_tests.lua 只追加不删：
前 57 条目逐项同序+第 58-59 条目恰为本批 2 行；三集成自有授权面豁免并显式报告；
其余 430 文件字节级不变）。`--selftest` 对合成输出/清单做 20 项判据回归（正样本
通过 + 各拒绝规则触发 + CRLF 形态）。退出码 0/1/2；成功行
`REENTRY-LOAD-GUARD-PASS pass=.. fail=.. baseline_min=872 baseline_segments=k/57
batch=../.. manifest=../..`。

**正式验收实跑结果（本 ask 唯一一次全套运行）**：
`python -I .zcode/verify_reentry_load_guard.py` →
`REENTRY-LOAD-GUARD-PASS pass=894 fail=0 baseline_min=872 baseline_segments=57/57
batch=11+11/11+11 manifest=430/434`，退出码 0（894 = 872 基线 + reentry 11 +
trade 11；快照 434 = 430 不变 + 3 自有授权面 + run_tests.lua 特例核验）。

## 7. 验证记录汇总（全部真跑，python -I + lupa Lua 5.1；驱动脚本在仓库外
.wk-integ-rlg/，单文件定向运行器与 run_tests 宿主同口径含 READER 表）

| 检查 | 结果 |
| --- | --- |
| tests/test_world_events_reentry.lua（交付态复核） | PASS 11 FAIL 0 |
| tests/test_trade_load_guard.lua（交付态复核） | PASS 8 FAIL 0 |
| 同文件（集成扩展后） | **PASS 11 FAIL 0** |
| TEMP-REVERT 剥离 wallet/inventory 新守卫复跑 | PASS 8 FAIL 3（恰 ⑨⑩⑪）；恢复后 sha256 相等、11/0 |
| test_world_events_bounds（旧有限重入 ⑩⑩b⑩c） | PASS 16 FAIL 0 |
| test_multi_world_events / test_world_random / test_world_events_integration | 22 / 8 / 11，FAIL 0 |
| test_resources_wallet（29 [PASS]） / test_resources_inventory 21 / test_inventory_bounds 8 | FAIL 0 |
| test_resources_atomic 13 / test_resources_transact 13 / test_resources_integration 29 | FAIL 0 |
| test_shop_chest 6 / test_shop_chest_integration 5 / test_shop_commit 9 | FAIL 0 |
| test_resource_consumption 18 / _integration 9 / rules（0 [FAIL] 行）/ rules_integration 9 / expression 19 | FAIL 0 |
| test_multi_game_integration（0 [FAIL] 行）/ hardening（0 [FAIL] 行）/ story_time_keys 30 / multi_clock 10 / multi_time_keys（0 [FAIL] 行）/ multi_map 7 / map_bridges 5 / multi_mud（0 [FAIL] 行）/ mud_bridges（0 [FAIL] 行）/ mud_story_consistency（0 [FAIL] 行）/ story_command_recovery（0 [FAIL] 行）/ story_resources（0 [FAIL] 行） | FAIL 0 |
| 其余基线专项（clock/save/mud/story/gui/expr/time_keys/multi_story 等本批未触碰模块） | 未逐一定向跑（按 ask 只定向调试）；由验收运行统一覆盖——57 分段全部在场执行且全输出 0 行首 [FAIL]（§6 判据③⑤，TESTS-PASS 894 FAIL 0） |
| **.zcode/verify_reentry_load_guard.py --selftest** | **REENTRY-LOAD-GUARD-SELFTEST-OK criteria=20**，退出码 0 |
| **.zcode/verify_reentry_load_guard.py（正式验收，公共入口恰一次）** | **REENTRY-LOAD-GUARD-PASS pass=894 fail=0 baseline_segments=57/57 batch=11+11 manifest=430/434**，退出码 0 |

## 8. 明确未做 / 边界如实声明

- 未改 txn_gate.lua/transact.lua/world_events.lua/shop.lua/chest.lua/world_random.lua
  及两交付测试文件 test_world_events_reentry.lua（快照判据钉死）；未改任何合同文件
  （shop-chest/resources 合同的守卫清单补记仍为 TRADE-LOAD-GUARD-HANDOFF.md §6.3
  遗留，本批同样无权改合同文本）。
- inventory load_data 既有「清-重填后逐条 expect」（形状非法误用可能已改节后响亮
  失败，inventory_bounds ⑧ 注记的已披露边界）保持原样——本批只前置了 stack_limit
  交叉核验面；wallet load_data 新增校验全部前置（坏数据节零改动），两文件面差异
  如实保留（inventory 既有面未动）。
- `TESTS-TRADE-LOAD-GUARD PASS <累计值>` 收尾行在公共入口下打印的是运行器累计通过数
  （894），单文件定向运行为 11——收尾协议既有行为（H.results 跨文件共享），验收
  判据只核对段内行首 [PASS] 计数与收尾行在场，不读收尾行数值。
- wallet/inventory 深拷贝逐键清-重填语义、data 中 balances 以外键的拷贝行为
  （既有实现）未改动；镜像校验只覆盖 validate 同面的 balances 键值。
- 深度/总量常数（8/512）与五入口守卫常数均为静态值；如需调整属后续批授权。
