-- TRADE-EVENT-BOUNDS-HANDOFF.md -- 交易事件加固集成批（shop-commit + world-events-bounds）
-- 集成者交付（2026-11-22）。上游两交付：SHOP-COMMIT-HANDOFF.md（商店执行者）、
-- WORLD-EVENTS-BOUNDS-HANDOFF.md（事件执行者）。本文件记录集成核查、接线、验收器与实跑。

====================================================================
0. 集成改动清单（恰 3 改 + 3 新；其余全仓字节级不变，机器复核见 §4/§5）
====================================================================
改：
  1. tests/run_tests.lua —— files 列表只追加 2 行（:250 test_shop_commit.lua、
     :263 test_world_events_bounds.lua，各带出处注释）；前 55 条目与基线逐项同序零改动
     （验收器 run_tests 条目判据强制）。唯一共享写文件，只追加不删。
  2. tests/test_shop_chest.lua —— ① 组 require 白名单恰二模块 → 恰三模块
     （shop scan 调用 :152-155 加入 kernel.multi.resources.txn_gate，镜像 chest 行
     :155-158；头注 :8-10 同步）+ 新增 ⑥ 组（:513-557，见 §2）。
  3. .zcode/shop-chest-contract.md —— §1 白名单条目（:31-34）与 §4 buy 递增表述
     （:99-105）按 SHOP-COMMIT-HANDOFF.md §2.2 处方最小修订（带「修订 2026-11-22
     shop-commit 批」标记，仓库合同修订先例同款）；其余合同条目零改动。
新：
  4. .zcode/trade_event_bounds_baseline_files.json —— 集成动工前一次性快照（405 文件；
     时点=两执行者交付已落盘、集成接线未动工，故 shop.lua/world_events.lua 交付态入
     快照；tools/、__pycache__、*.pyc 排除，同 world_trade 快照口径）。
  5. .zcode/verify_trade_event_bounds.py —— 本批最终验收器（§3）。
  6. 本 TRADE-EVENT-BOUNDS-HANDOFF.md。
禁改面机器证明：transact.lua / txn_gate.lua / world_random.lua / 地图（multi/map*）/
旗标路线（mud_story 等）/其余合同与测试 —— sha256 与快照逐一相等（402/405，见 §4）。
resources/transact/txn_gate 内部提交 hook：**判定为不必要，零改动**——txn_gate.active/
receipt 为既有公开只读查询（txn_gate.lua:64-66/100-104），begin 重入检查先于清回执
（txn_gate.lua:114-126），transact.lua:446-470 三段冻结与 mark_committed 先于 notify
（transact.lua:466）原样满足 shop 修复所需；两文件 sha256 与快照一致（§1 实测）。

====================================================================
1. 交付核查（逐项实跑/实读，均在本会话完成）
====================================================================
- 动工前全套基线：`python -I scripts/run_tests.py` → TESTS-PASS 845 FAIL 1（=846 项），
  唯一失败恰为 SHOP-COMMIT-HANDOFF.md §2.1 预测的旧 test_shop_chest.lua ① 白名单 scan
  （:71 越界报错 kernel.multi.resources.txn_gate）——两执行者对全套的唯一预期影响，实锤。
- 执行者「零改动」声明核验：对 world_trade_baseline_files.json（2026-11-22 world-trade
  集成前 295 文件快照）逐文件 sha256 对比——txn_gate.lua/transact.lua/world_random.lua
  均字节级不变；当前差异恰为 map.lua（world-trade 批自身授权修复）、shop.lua、
  world_events.lua、run_tests.lua（该批接线），无第四例。
- shop 修复实现核验（shop.lua:541-588）：商店侧 blocked 先于递增（:546-548）；
  txn_gate.active 窗口守卫保持旧 transact_reentry 冒泡与外层回执（:555-560）；
  计数先于 run 递增（saved 原值备份，:561-566）；run 抛错只读 txn_gate.receipt 判定
  committed（:567-578），不凭异常类型猜测，error(res,0) 原值冒泡；blocked 还原（:584-587）。
  **无 finally 型无条件递增**——ask 红线核验通过。
- 事件修复实现核验：world_events.lua:128-129 MAX_CHAIN_EVENTS=64 / MAX_EXPR_DEPTH=64；
  数值域闸与失败可见性按 WORLD-EVENTS-BOUNDS-HANDOFF.md §1-§4 落地（16 组专项全过，
  见 §4）。
- 新专项文件：tests/test_shop_commit.lua（9 组，:595 收尾行 TESTS-SHOP-COMMIT）与
  tests/test_world_events_bounds.lua（16 组，:495 收尾行 TESTS-WORLD-EVENTS-BOUNDS），
  收尾协议与既有文件一致；两文件均自声明「接线归集成者」。

====================================================================
2. 旧 shop 测试按新契约增强（ask 指定项，并记录）
====================================================================
执行者核查确认旧测试中不存在「通知时落后次数」的旧断言（②-⑤ 行为断言与旧时序兼容，
修复后逐值不变）——故「增强」落地为**新增 ⑥ 组**钉住新契约（旧测试此前对该契约零覆盖）：
- ⑥(a) 首个通知回调（wallet_changed）内同步读：purchased=3（旧时序此处=0，缺陷回归
  核心断言）且余额 910/库存 3 同刻完整一致（shop.lua:561-566 计数先于 run）。
- ⑥(b) 通知段异常（表哨兵 error(boom,0)）：原值恒等冒泡、计数保留 5、扣款/入包完整
  已提交（850/5）、receipt committed=true/notified=false、窗口复位——判定=明确提交
  回执，非异常类型（shop.lua:567-578）。
- 组名与组内注释就地记录出处（SHOP-COMMIT-HANDOFF.md §1/§2.3），本文件 §0.2 为集成
  记录；测试计入后旧文件 5→6 组。
回归有效性实跑：TEMP-REVERT 把 shop.lua buy 临时还原为旧「run 返回后递增」时序 →
⑥ 恰在缺陷症状处 FAIL（首通知见 0/异常丢计数），test_shop_commit 恰 ③④⑤⑦⑧ 失败
（5/9，与执行者 §4 记录一致）；随后从字节备份还原（sha256 与快照相等复核），复跑
全绿。探针临时改动零残留。

====================================================================
3. 验收器 .zcode/verify_trade_event_bounds.py（判据与实现）
====================================================================
只运行公共入口 tests/run_tests.lua 恰一次（与 scripts/run_tests.py 同一宿主适配，
lupa Lua 5.1 隔离复用 tools/lupa-lua51，不安装任何东西）。判据：
  1) 运行器正常结束且 FAIL==0（FAIL0 才输出 TRADE-EVENT-BOUNDS-PASS，否则
     TRADE-EVENT-BOUNDS-FAILED + 退出码 1）；
  2) PASS >= 846（动工前基线 846 项全部保留，唯一既有失败由本集成修复，零削弱）；
  3) 55 个基线文件分段逐段在场、段内无行首「[FAIL] 测试文件加载失败」；
  4) 两专项分段足额执行：shop_commit [PASS]>=9、bounds [PASS]>=16、段内行首
     [FAIL]==0、段内收尾行 TESTS-SHOP-COMMIT / TESTS-WORLD-EVENTS-BOUNDS 在场；
  5) 全输出行首 [FAIL] 计数==0（精确 ^\s*\[FAIL\] 锚定；**解析前 \r\n→\n 归一**——
     集成期发现 lupa 宿主经 Windows C stdio 文本模式写出 \r\n，不归一则行首判据失效，
     该归一为判据前提并经 selftest 专项验证）；
  6) 清单核验：run_tests.lua 前 55 条目与基线逐项同序、第 56-57 条目恰为两专项、总数
     57（只追加不删）；除集成自有面（test_shop_chest.lua、shop-chest-contract.md，
     变更显式报告）外全部快照文件 sha256 字节级不变；快照缺失/异源（snapshot_note
     校验）即拒绝。
异常/缺段非零：运行器异常退出、汇总行缺失、分段缺失、收尾行缺失、清单异常均计为
problems → 退出码 1；环境问题（缺 lupa）→ 退出码 2。
--selftest：20 项判据回归（好样本通过 + 12 类合成负样本逐项触发拒绝 + CRLF 形态
样本 + 清单注入核验），输出 TRADE-EVENT-BOUNDS-SELFTEST-OK criteria=20。
ask 验收点 → 专项用例组映射（详见验收器 docstring）：通知异常资源/次数完整一致 =
shop_commit ③④⑤⑧ + shop_chest ⑥；内部失败回滚 = shop_commit ⑥；限购不可绕过/
存读恢复 = shop_commit ⑤ + shop_chest ⑥(b)；事件环/预算有界 = bounds ①②③④⑩c；
条件深度 = bounds ⑥；数值精确域 = bounds ⑦⑦b⑧⑧b⑨；重入一致/确定性/双会话恢复 =
bounds ⑩⑩b⑩c⑪⑫ + shop_commit ⑦⑧。

====================================================================
4. 实跑记录（本会话全部真跑；完整套件由验收器编排恰一次，见 §5）
====================================================================
| 命令 | 结果 |
| --- | --- |
| python -I scripts/run_tests.py（动工前） | TESTS-PASS 845 FAIL 1（基线 846 项实锤） |
| python -I scripts/run_tests.py（接线后定向复核） | TESTS-PASS 872 FAIL 0；分段 shop_chest 6/0、shop_commit 9/0、bounds 16/0 |
| python -I .zcode/verify_trade_event_bounds.py --selftest | TRADE-EVENT-BOUNDS-SELFTEST-OK criteria=20，exit 0 |
| python -I .zcode/verify_trade_event_bounds.py（正式验收） | **TRADE-EVENT-BOUNDS-PASS pass=872 fail=0 baseline_min=846 baseline_segments=55/55 batch=9/0+16/0 manifest=402/405 owned_changed=2，exit 0** |
| TEMP-REVERT 旧时序全套（回归有效性） | shop_chest ⑥ FAIL + shop_commit 5/9 恰 ③④⑤⑦⑧；还原后 sha256 相等、复跑 PASS |

====================================================================
5. 边界与披露
====================================================================
- ask「你只定向调试，完整套件编排执行」：全套执行收敛为验收器单次编排（判据 3/4/6
  即全套编排结果）；本集成者的其余运行均为定向复核/判据回归。
- verify_world_trade.py 为 world-trade 批一次性验收：其 manifest 快照先于本批，本批
  合同修订/run_tests 追加不在其授权面——其维护注已声明「后续批次如需复用须重新快照」，
  本批验收以 verify_trade_event_bounds.py 接棒，不回溯改写旧验收器。
- 本验收快照含动工前已存在的 .tmp-*/scratch 目录，属时点快照语义；后续批次复用须重快照。
- 未安装/未构建/未发布；872 = 846 基线（含本集成修复的 1 项旧 scan）+ 旧测试新增 ⑥
  1 项 + 9 + 16，逐项可对账。
- 集成者待办清零：SHOP-COMMIT-HANDOFF.md §2.1（白名单）、§2.2（合同）、§2.3（接线）
  三项全部完成于本批；无遗留阻塞、无基础接口变更。
