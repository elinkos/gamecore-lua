# TRADE-LOAD-GUARD-HANDOFF.md — shop/chest 状态重载与 set_capacity 写入口事务窗口守卫批（2026-11-22）

## 0. 批次与改动清单

- ask：核实「通知回调内 `shop:load_data` 能清空限购次数」；给 shop/chest 的状态重载及
  set_capacity 等写入口加事务窗口守卫，复用 `txn_gate.active`，不改底座或 txn_gate；
  恢复期无窗口正常 load、单独调用保持合法、通知期危险写明确拒绝且不能清外层回执、
  跨会话正常、异常门闩复位；检查 wallet/inventory 已有 load_data 是否也可绕过通知守卫
  （如需改这两文件先仅列问题供集成者，不并发修改）；定向测试真实 multi/API；不改
  run_tests.lua 与旧测试。
- 本批改动文件（恰两改两新）：
  1. `kernel/multi/resources/shop.lua`（load_data 写入口守卫 + 文件头批注）；
  2. `kernel/multi/resources/chest.lua`（set_capacity/load_data 写入口守卫 + 文件头批注）；
  3. 新增 `tests/test_trade_load_guard.lua`（8 组专项，收尾行 TESTS-TRADE-LOAD-GUARD）；
  4. 本 `TRADE-LOAD-GUARD-HANDOFF.md`。
- 其余文件（txn_gate.lua、transact.lua、wallet.lua、inventory.lua、底座四文件、
  run_tests.lua、全部旧测试、合同文件）零改动。

## 1. 缺陷核实（修复前，真实 multi API 实证，非文档推断）

宿主：`python -I` + lupa Lua 5.1（tools/lupa-lua51）；真实装配
`multi.new_game`（inventory/wallet/transact/shop/chest 真实 def）+ 监听器，通知回调内
直调（临时脚本 /tmp/trade_guard/verify_bug.lua、verify_bug_b.lua，tests 外）：

| 场景（通知段窗口在途） | 修复前观察 |
| --- | --- |
| `shop:load_data(state,{purchases={}})` 后重买 | load_data **成功**清空计数（purchased 1→0），再买 ×2 **绕过 purchase_limit**（purchased 0→2）——缺陷核心实锤 |
| `chest:set_capacity(999)`（deposit 通知段内） | **成功**直改容量（10→999），已提交转移的可观察一致性被破坏 |
| `chest:load_data(state,{capacity=0,entries={}})` | **成功**清空箱内存量与容量（stored 2→0） |
| `wallet:load_data(state,{balances={coin=2^60}})` | **成功**改写余额（绕过 grant/spend 的 check_mutation 与 validate 上限） |
| `inventory:load_data(state,{entries={{id="potion",count=100}}})` | **成功**注入（绕过 add/remove 守卫与 stack_limit=5） |

根因：txn_gate 重入门闩覆盖面 = transact:run 重入（txn_gate.lua:114-126）＋wallet/inventory
变更入口（check_mutation，txn_gate.lua:199-204，仅通知段）＋chest deposit/withdraw
（begin 重入）——而 shop:load_data（旧 shop.lua:687-703）、chest:load_data（旧
chest.lua:633-667）、chest:set_capacity（旧 chest.lua:369-376）三个直写私节的入口无守卫。

## 2. 修复机制（shop.lua / chest.lua）

三个写入口统一加事务窗口守卫：目标会话窗口在途（`txn_gate.active`，公开只读查询
txn_gate.lua:64-66，写入面 begin/mark_*/cancel/notify 零触碰）→
`util.fail("transact_reentry", ...)`；**守卫先于形状校验**（wallet grant/spend 的
check_mutation 入口纪律同款，wallet.lua:209-210）——窗口内任何参数形态一律
transact_reentry，错误消息指名入口；守卫目标=实际被写入的会话：

- `shop.lua:716-721 load_data`：守卫 `txn_gate.active(st)`（st 非表跳过，由原
  expect 兜 invalid_argument——直接误用面不变）；
- `chest.lua:389-393 set_capacity`：守卫 `txn_gate.active(session)`（写本会话节，
  第一条语句）；
- `chest.lua:664-673 load_data`：守卫 `txn_gate.active(st or session)`（与实际写目标
  `section_data(st or session, ...)` 同一目标）。

设计要点：

- **为何用 `active` 而非 `check_mutation`**：check_mutation 放行提交段（txn_gate.lua:
  196-204——那是 wallet/inventory 自身提交调用所需）；而 transact/chest 提交段只调用
  wallet/inventory handle（transact.lua:321-350、chest.lua:308-338），从不回调 shop/chest
  写入口——栈内到达本批三入口者必非事务自身提交调用，故提交段也拒绝（更严、无合法
  调用方受损）。⑧ 组以桩注入实证提交段拒绝路径（计数还原/快照回滚/receipt
  committed=false）。
- **不能清外层回执**：守卫在任何写操作前失败（节零触碰、回执零触碰）；嵌套
  deposit/withdraw 路径由 begin 的既有重入检查保证（重入检查先于清回执，
  txn_gate.lua:114-126）。②③④ 组钉住外层回执 committed/notified 全形态。
- **恢复期/单独调用/跨会话**：弱键窗口表按会话隔离（txn_gate.lua:44）；restore 流程
  （game.lua:280-283 经 load_data 回填）与无窗口 dot/colon 单独调用无窗口 → 守卫
  no-op，行为逐字节不变；A 会话窗口不影响对无窗口 B 会话的合法写入，反向写入在途
  会话则被拒（守卫跟随被写会话而非 handle 归属，⑥ 组）。
- **异常门闩复位**：通知异常路径窗口复位由 txn_gate.notify 自身承担（txn_gate.lua:
  185）；复位后三入口立即恢复可用（⑦ 组，无卡死窗口）。
- buy（shop-commit 批的 active 守卫，shop.lua:566-569）与 deposit/withdraw 的 begin
  重入机制不变。

## 3. wallet/inventory load_data 绕过面核实（只列问题，未并发修改）

**结论：两者均可绕过通知守卫，且各有超出守卫面的第二处缺口。** 按 ask 未改这两文件，
逐条列给集成者（§1 表后两行为本会话实证）：

1. `wallet.lua:315-326 handle.load_data`：无任何 txn_gate 守卫（grant/spend 有
   check_mutation，wallet.lua:210/244）→ 通知段栈内清-重填 balances 可改写任意余额
   （实证注入 2^60）。**第二缺口**：load_data 纯清-重填零校验（validate 的
   [0,2^53-1] 上限面在 wallet.lua:304-308 只保护 restore 底座路径）——直接误用即可
   破坏 §2.3 不变量。最小修复处方：入口加 `if util.is_table(st) and
   txn_gate.active(st) then util.fail("transact_reentry",...) end`（先于形状校验）+
   load_data 逐键上限校验镜像 validate。
2. `inventory.lua:478-507 handle.load_data`：无任何 txn_gate 守卫（add/remove 有
   check_mutation，inventory.lua:288/344）→ 通知段栈内可整箱替换 entries。**第二
   缺口**：load_data 只校验结构与 count∈[1,2^53-1]（inventory.lua:488-503），不做
   validate 的 stack_limit 交叉核验（inventory.lua:460-469）——实证注入
   potion=100（stack_limit=5），且此后 add/remove 因超限拒绝、状态不可经正常通道修正。
   最小修复处方：同上守卫 + load_data 对已知定义核验 stack_limit（与 validate 同面）。
3. 对照核查（无需处理）：`transact.lua:502-518 load_data`——协调者无状态、节运行期
   不读（transact.lua:401-405），且 validate 拒非空档，无可观测绕过面；
   `chest:save_data`/`shop:save_data` 只读不设门闩（chest.lua:61-62 既有披露）；shop/chest
   只读查询零门闩为合同冻结面（shop.lua:27-28）。
4. 注意：两文件修复后，其既有专项（test_resources_wallet/test_resources_inventory/
   test_resources_atomic 等）不受影响（守卫仅通知段/提交段在途生效）；新守卫面建议
   并入集成者自己的回归或参照本批 tests/test_trade_load_guard.lua ②③④⑤⑥⑦⑧ 组
   形状补专项。

## 4. 新专项覆盖（tests/test_trade_load_guard.lua，8 组全过）

① 静态守卫（require 白名单恰三模块、legacy 十键 nil、写入口真实调用 txn_gate.active、
装配 smoke）；② 缺陷回归核心（通知段 shop:load_data 三形态——清空载荷/合法存档载荷/
坏形状——全拒、计数保留、外层完成后限购仍拦、回执完整完成）；③ chest 两入口在外层
事务通知段拒绝 + 箱态不动 + (a)吞错外层完成 (b)重抛外层中止回执保持
committed=true/notified=false；④ deposit 自身通知段三写入口（含嵌套 deposit begin 重入）
全拒、已提交态完整、回执边界（begin 清回执）不变；⑤ 恢复期无窗口正常 load（save→
multi.restore 真实回填 purchased/capacity/entries）+ 无窗口 dot/colon 单独调用合法 +
直接误用仍 invalid_argument；⑥ 跨会话（B 会话合法写不被误拦、守卫跟随被写会话、A 态
分毫不动）；⑦ 异常门闩复位（中止后三入口恢复可用、后续 buy 正常）；⑧ 提交段拒绝
（桩注入 wallet:spend/inventory:add 钩子调守卫入口 → transact_reentry、计数还原、
快照回滚、receipt committed=false、窗口复位）。桩注入镜像 test_shop_commit.lua:140-236
先例（仅测试文件内构造，不触碰基础源文件）。

## 5. 验证记录（本 ask 实跑；全套未跑，按 ask 定向）

宿主：`python -I` + lupa Lua 5.1；单文件定向运行器 /tmp/trade_guard/run_one.py
（tests 外临时脚本，镜像 scripts/run_tests.py 装配并注入 READER）。

| 命令（`python -I /tmp/trade_guard/run_one.py <file>`） | 结果 |
| --- | --- |
| tests/test_trade_load_guard.lua（修复后新专项） | **TESTS-TRADE-LOAD-GUARD PASS 8 FAIL 0** |
| TEMP-REVERT（还原修复前 shop/chest 两文件复跑新专项） | PASS 1 FAIL 7——恰 ①②③④⑥⑦⑧ 守卫断言处失败（⑤ 无窗口面仍过），证明断言真实钉住守卫；随后按字节备份恢复（sha256 逐一相等复核），复跑 8/8 |
| tests/test_shop_chest.lua | PASS 6 FAIL 0 |
| tests/test_shop_chest_integration.lua | PASS 5 FAIL 0 |
| tests/test_shop_commit.lua | PASS 9 FAIL 0 |
| tests/test_resources_atomic.lua | PASS 13 FAIL 0 |
| tests/test_resources_inventory.lua | PASS 21 FAIL 0 |
| tests/test_resources_transact.lua | R3-STANDALONE PASS=13 FAIL=0 |
| tests/test_resource_consumption.lua | STANDALONE PASS=18 FAIL=0 |
| tests/test_world_events_bounds.lua | PASS 16 FAIL 0 |
| tests/test_inventory_bounds.lua | PASS 8 FAIL 0 |
| tests/test_multi_story.lua | 0 [FAIL] 行 |
| test_multi_mud / _bridges / test_multi_map / _bridges / test_multi_world_events / test_world_events_integration / test_story_command_recovery / test_story_time_keys / test_multi_clock / test_multi_time_keys / test_mud_story_consistency | 全部 0 [FAIL] 行 |

缺陷核实（§1 表）与 wallet/inventory 绕过实证均为真实 API 运行输出，非推测。

## 6. 集成者待办

1. **run_tests.lua 接线**（本批按 ask 未改公共入口）：追加
   `"tests/test_trade_load_guard.lua"`（只追加不删旧条目）。
2. **wallet/inventory 修复**（§3 两文件两缺口；ask 明示本批不并发修改）。若按本批
   处方加守卫，两文件 require 面不变（txn_gate 已在 require 中）。
3. **合同文本**（本批无权改合同文件）：.zcode/shop-chest-contract.md §5/§6 与
   .zcode/resources-contract.md §3.5 重入守卫清单应补「shop:load_data、chest:load_data、
   chest:set_capacity 写入口经 txn_gate.active 守卫（提交段+通知段一律拒绝，守卫先于
   形状校验）」；§1 shop/chest require 白名单无变化。
4. 无其他待办：txn_gate/transact/底座零改动、零接口变更（active 为既有公开查询）。

## 7. 语义边界（如实声明）

- 守卫拒绝发生在「窗口在途」的任何时刻（含提交段）；「恢复期」与「单独调用」窗口
  不在途，行为逐字节不变——⑤ 组以真实 save→restore 流程验证，非手工调用替代。
- 通知异常后「已送达通知引发的宿主外部副作用不承诺回滚」（resources-contract §6）
  边界不变；本批只保证守卫写入口在窗口内零写入、零回执触碰。
- 守卫消息为新增文案（transact_reentry 族码不变）；旧错误码/返回形状/事件序零变化。
- 全套 run_tests.lua 未复跑（ask 明示定向；唯一接线影响=§6.1 追加一行）。
