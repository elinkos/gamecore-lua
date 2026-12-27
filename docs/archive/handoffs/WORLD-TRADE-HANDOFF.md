-- WORLD-TRADE-HANDOFF.md -- 世界交易批（世界事件 A/B/C + 世界地图 A/B/C + 商铺箱柜
-- S1/S2/S3）交接（2026-11-22，最终集成者）。
-- 合同：.zcode/world-events-contract.md / world-map-contract.md / shop-chest-contract.md
--   （唯一规划源）；调度与集成顺序：.zcode/parallel-core-batches.md。
-- 状态：已交付并验收。终版编排实跑 `python -I .zcode/verify_world_trade.py` →
--   `WORLD-TRADE-PASS pass=846 fail=0 baseline_min=783 baseline_segments=48/48
--   manifest=293/286 owned_changed=1`（exit 0）；全量公共入口实跑
--   `python -I scripts/run_tests.py` → `TESTS-PASS 846 FAIL 0`（exit 0）；
--   `python -I .zcode/verify_shop_chest.py` → `SHOP-CHEST-PASS pass=846 fail=0
--   baseline_min=783 baseline_segments=48/48`（exit 0）。

## 0. 批次概述

按三合同把三组可选能力接入 kernel/multi 通用底座：世界事件（确定性随机源 world_random +
事件引擎 world_events：同 seed 掷点哈希、资格四闸、权重线性选区、分支链、分节存档）；
世界地图（纯图内核 map_machine + map 能力：区域 travel/解锁、enter_map/move 大图位移耗时
floor(dist/10)、使能门、map_reentry 门闩 + map_clock/map_mud 两桥）；商铺箱柜（shop
报价/购买/出售全委托 transact 三段冻结 + chest 两端原子六步转移）。C# 工程仅为语义参照
（逐文件行号见各合同 §1），Lua 侧按合同裁剪——见 §5 支持与缺口，不宣称 C# 全部完成。

## 1. 交付物（确切文件）

第一波（并行批交付，集成者未重写；仅一处授权缺陷修复见 §3）：
- kernel/multi/world_random.lua（任务 A）+ tests/test_world_random.lua（8 用例，
  不接 run_tests 至本批接线）。
- kernel/multi/world_events.lua（任务 B）+ tests/test_multi_world_events.lua（22 用例，
  并行期夹具 stub 已由 B 收尾隔离，本集成期真实 world_random 互证）。
- kernel/multi/map_machine.lua（地图 A）、kernel/multi/map.lua（地图 B）。
- kernel/multi/resources/shop.lua（S1）、kernel/multi/resources/chest.lua（S2）。

第二波/顺延（本集成批新交付）：
- kernel/multi/map_clock.lua、kernel/multi/map_mud.lua（地图 C 两桥；kit 范式=
  mud_clock.lua，桥无状态节恒空、惰性解析 __impl、一次会话耗材）。
- tests/fixtures/multi_map.lua、tests/test_multi_map.lua（7 用例）、
  tests/test_multi_map_bridges.lua（5 用例）。
- 世界事件 C：tests/fixtures/world_events.lua（合法包+34 项坏包矩阵+三事件权重场景）、
  tests/test_world_events_integration.lua（11 用例，真实 A+B 实体）。
- 商铺箱柜 S3：tests/test_shop_chest.lua（5 用例组）、
  tests/test_shop_chest_integration.lua（5 用例组，含 story+resources+chest 组合回归）。

集成接线与验收（本集成批）：
- tests/run_tests.lua：唯一写者，一次合并追加 7 行（事件 3+地图 2+商铺 2），注册表
  48→55 条目，只追加不删（verify 断言前 48 条目与基线逐项同序）。
- .zcode/verify_shop_chest.py（SHOP-CHEST-PASS 编排，公共入口恰一次 + --selftest
  10 判据）；.zcode/verify_world_trade.py（WORLD-TRADE-PASS 终版编排，公共入口恰一次
  + --selftest 17 判据 + 禁改文件 diff 为空复验）。
- .zcode/world_trade_baseline_files.json（2026-11-22 集成动工前全仓 295 文件 sha256
  快照，verify §6 判据的数据面；后续批次复用须重新快照）。

## 2. 验收证据（全部本会话实跑）

- 接线前基线：`python -I scripts/run_tests.py` → `TESTS-PASS 783 FAIL 0`（48 文件段，
  含旗标一致性批另增条目；ask 给定 769 为历史下限，实际以本实跑为准）。
- 接线后全量回归：`python -I scripts/run_tests.py -q` → `TESTS-PASS 846 FAIL 0`
  （=783 基线不回退 + 本批 7 文件 63 用例）。
- `python -I .zcode/verify_shop_chest.py` → SHOP-CHEST-PASS（batch 商铺两段 5+5 pass
  0 fail；基线 48/48 段保留）。
- `python -I .zcode/verify_world_trade.py` → WORLD-TRADE-PASS（7 段批内明细：
  8/22/11/7/5/5/5 pass、0 fail；基线 48/48 段保留；禁改核验 286 个禁改文件
  字节级不变、293 文件整体未动、本批独占文件改动 1 项=§3 授权修复）。
- 两个 verify 均 `--selftest` 全过（判据覆盖：运行器异常退出/缺汇总行/FAIL>0/计数
  回退/基线段缺失/基线段真实加载失败/专项未执行/零通过/段内失败/行首 [FAIL] 锚定
  不误伤负例名/清单文件被改/缺失/run_tests 条目被删与被换）。

## 3. 集成者对本批文件的唯一改动（授权修复披露）

kernel/multi/map.lua move 的 mud 委托判据修复（map.lua 原 :587）：
- 缺陷：原判据 `mud_result.ok == false` 对真实 mud result 形状恒不可达——mud_machine
  result/blocked/failed 携带的是 `success` 字段（mud_machine.lua:127-136/:156-158），
  无 ok 字段；Lua 中 `nil == false` 为假，mud_blocked 分支对真实 blocked/failed 结果
  永不触发（返回假成功 ok=true）。
- 修复：改判 `type(mud_result) ~= "table" or mud_result.success ~= true` → 整体
  {ok=false, code="mud_blocked", message, mud=原 result}（world-map-contract §4.3
  冻结语义）。tests/test_multi_map_bridges.lua ② 实证透传与 map 层已提交不回滚
  （§A diverge；真实 mud 房 enter_room 对已知房恒成功，分支判定面以 kit 形状替身
  定向，文件头注明）。
- 其余五个第一波文件经 sha256 快照核验零改动。

## 4. 三条能力链验证（ask 指定，均实跑）

- 事件链：同 (seed,action_seq,total) 跨会话/跨存档序列逐值一致（集成 ③④⑤——存档
  断点续跑与不存档对照 12 值逐值一致，重放确定性门=parallel-core-batches 阻塞项 3）；
  资格四闸含 age 缺省 0/999 边界、cooldown now-last==cooldown 下界、required_flag、
  include/exclude（集成 ⑧）；权重掷点与真实 world_random.hash 逐点重推互证（③）；
  坏包 34 项矩阵 + 坏档逐条 + seed=0 档 restore_seed 兜底（⑩⑪）。
- 地图链：可达性（travel 直达/已解锁/zone_not_reachable/no_zone，③）；访问状态
  （unlocked/visited/记忆位重进恢复，④⑥）；恢复零副作用与重入（restore 期零事件、
  load_data 对账 current 并入 unlocked，⑥；map_reentry 推进回调内再入 fail、查询
  不受限、正常与错误路径同点复位，⑦；map_clock 耗时恰一次推进/clock_changed 事件源=
  clock 能力，map_mud 委托与 mud_blocked 透传，桥测 ①②）。
- 商铺箱柜链：buy/sell 同事务原子与事件缓冲序=提交序；数量价格溢出（price_overflow
  2^53-1 判据，quote/buy/sell 三面）；inventory↔chest 转移原子六步（notify 段监听器
  抛错→双端完整已提交+窗口复位+receipt=nil；窗口双向重入 transact_reentry 三向；
  未送达缓冲不重放）；回执生命周期（transact committed/notified 精确、chest 清回执
  披露面、blocked→committed=false）；story 恢复既有回归——组合 story+resources+chest
  会话 story 命令回执/存档/restore/回执机制恢复（集成 ⑤），story 命令恢复深度回归由
  套件既有 test_story_command_recovery.lua/test_story_resources.lua 承担（全量 846/0
  复验零回归，txn_gate.begin 清回执披露面未破坏恢复语义）。

## 5. 支持与缺口（如实；不宣称 C# 全部完成）

支持（已实跑验证）：
- 事件：trigger 串匹配自由词表、once/cooldown/max_occurrences/required_flag/age 闸、
  include/exclude 复合条件（traitany 不迁移）、set_attributes 效果、分支链级联恰一次
  发布、确定性序列跨存档、节数据字节序、坏档逐条。确定性语义对齐 C#
  EventDefinitions.cs:136-187（Lua 5.1 自实现 32 位 xor/分块乘法，无位库依赖）。
- 地图：两层图、travel/unlock/enter_map/move、大图 floor(dist/10)、记忆位、visited、
  投影计数、使能门三支、map_reentry、分节存档坏档逐条、map_clock/map_mud 显式桥
  （无桥 map-only 零副作用可跑）。C# 参照 WorldMapService/MapService/
  WorldLocationCatalogService/WorldLocationProjectionService 的合同 §1 列明子集。
- 商铺箱柜：offers/quote/buy/sell 判定次序冻结（形状→未知→量词）、plan 冻结四键
  原样委托 transact、chest 六步原子、容量按件计、禁存清单、set_capacity、存档回环。

缺口/裁剪（合同明令不迁移，非缺陷）：
- 事件：C# 效果面 stat/resource/inventory/life_attribute/set_flag 与 InteractionFlow、
  worldview 特性开关层（装配即开关）不迁移；与 story/mud 的旗标联动仅经订阅
  "world_event_triggered"，后批另立合同。
- 地图：地图事件/交互生命周期（MapService InteractWithLocation）、zone→map 归属边、
  BFS 全图可达、NPC/商店/战斗投影、visited 时间戳（Phase 2 登记不实施）；C# 地图
  flow 的其余面不在本批。
- 商铺箱柜：C# ShopService 半价卖出系数/ChestService Round 容量成长为宿主策略不进
  内核；装备实例（非堆叠件）不支持；C# Sell「先删后加银」非原子序已被同事务原子修复
  （有意 diverge，合同 §4 冻结）。
- 事务窗口在途时 game:save 的拒绝面归桥层（story_resources 先例），能力级 save_data
  不设门闩（合同 §6，与资源族现状一致）。

## 6. 禁改复验与并发条目保护

- .zcode/world_trade_baseline_files.json 快照（295 文件）逐文件 sha256 复验：
  286 个禁改文件字节级不变——kernel/multi 既有全部、kernel/ 其余、tests/ 既有
  （run_tests.lua 除外的既有测试）、旗标一致性工作流文件（mud_story.lua/story.lua/
  kernel/{story_engine,mud_engine,mud_conditions,story_predicates,story_resources}.lua
  及其测试）、十键 legacy（kernel/{init,state,content_loader,save_service,mud_engine,
  mud_conditions,story_engine,story_predicates,clock,time_keys}）、kernel/expr。
- tests/run_tests.lua：唯一共享写文件，只追加不删——verify 断言 files 列表前 48 条目
  与接线前基线逐项同序、第 49-55 条目恰为本批 7 行；旗标批并发条目
  test_mud_story_consistency.lua 原位保留。
- 十键 FORBIDDEN_LEGACY package.loaded 守卫进 test_multi_world_events.lua /
  test_world_events_integration.lua / test_multi_map.lua / test_multi_map_bridges.lua /
  test_shop_chest.lua（清缓存加载后十键全 nil）；require 白名单恰集合静态扫描
  （world_random=util；world_events=util+world_random；map_machine=util；
  map=util+session_state+map_machine；map_clock=util+session_state+calendar；
  map_mud=util+session_state；shop=util+session_state；chest=util+session_state+
  txn_gate）。

## 7. 维护说明

- run_tests.lua 清单变更须同步 verify_world_trade.py/verify_shop_chest.py 的
  BASELINE_FILES/BATCH_FILES 与 BASELINE_MIN_TESTS（783 为本批接线前实测）。
- 后续批次若再启用禁改 diff 复验，须重新快照（snapshot_note 防误用校验在
  verify_world_trade.check_manifest）。
- 事件 C 夹具字段命名（snake_case、content.world_events、cooldown/max_occurrences）
  与 world_events.lua 头注一致；宿主接入样例见 tests/test_world_events_integration.lua
  new_events_session / test_multi_map_bridges.lua 组合装配（map def 先注册、桥排
  capabilities 末位、restore 重新 wire）。
