# BATTLE-HANDOFF.md -- 可选 battle 能力批最终集成交接（2026-11-22：跨任务缺陷①联调修复 + fixture 回折 + 终态验收）

## 1. 批次定位与终态

可选 battle 能力批（合同 .zcode/battle-contract.md §3 冻结面）五个交付面均已落地：

| 面 | 文件 | 单独定向验证 |
|---|---|---|
| A 纯规则状态机 | kernel/multi/battle_machine.lua + tests/test_battle_machine.lua | TESTS-BATTLE-MACHINE PASS 57 FAIL 0 |
| B 随机源 | kernel/multi/battle_random.lua + tests/test_battle_random.lua | TESTS-BATTLE-RANDOM PASS 8 FAIL 0 |
| C 结算账本 | kernel/multi/battle_settlement.lua + tests/test_battle_settlement.lua | TESTS-BATTLE-SETTLEMENT PASS 51 FAIL 0 |
| D fixture/集成 | tests/fixtures/multi_battle.lua + tests/test_battle_integration.lua | TESTS-BATTLE-INTEGRATION PASS 18 FAIL 0 |
| 集成编排 | tests/run_tests.lua（仅追加 4 条接线）+ .zcode/verify_battle.py + 合同 §0 I/J/K | 见 §4 |

本批（最终集成员）只做**最小联调修复**：合同 §0.J① 记录的跨任务缺陷（create_run_id
抽取域失配）在 kernel/multi/battle_settlement.lua 内修复，fixture 临时绕行随之回折；
其余 A/B/C/D 面零改动。终态官方门禁（本会话实跑，命令与退出码见 §4）：

    python -I .zcode/verify_battle.py                → BATTLE-PASS checks=8/8 pass=1038 fail=0（exit 0）
    python -I .zcode/verify_multi_game_hardening.py  → MULTI-GAME-HARDENING-PASS pass=1038 fail=0（exit 0）

## 2. 本批独占改动（三文件 + 本文件）

| 文件 | 动作 |
|---|---|
| kernel/multi/battle_settlement.lua | 唯一实现修复：create_run_id 单块抽取域 next_int(0,2^32) → next_int(0,2147483647)（C# int 入参域，[0,2147483647) 含下不含上；4 块＝124bit 源熵；返回值域校验同步收窄）。唯一性仍完全由注入源驱动，格式 battle-run-XXXXXXXX-… 不入契约（§3.3）。见 :61-67 常量注释与 :141-157。 |
| tests/test_battle_settlement.lua | 三处必要同步（必要联调，非断言削弱）：③组头注补域修正记录；③"固定序列源精确格式"域边界值 4294967295→2147483646（battle-run-7ffffffe-…，原值在新域下属越界负例）；③"源返回越界"补 2147483647（＝宽上界，[0,2147483647) 不含）→ invalid_argument。 |
| tests/fixtures/multi_battle.lua | 回折（合同 §0.J①"修复后应回折"、§3.3"本地仅经 create_run_id(random)"字面主路径）：撤销临时 derive_run_id（原两块 next_int(1,2^31-1) 本地派生，系域缺陷期间的已声明偏差），settle 本地生成改为恰经 battle_settlement.create_run_id(bctx.random)（multi_battle.lua:473）；存档恢复后 run_id 复用优先序不变（sec.run_id → 账本 entry 扫描 → 派生）。 |
| BATTLE-HANDOFF.md | 新建：本文件。 |

**零改动面**（本批未触碰）：kernel/multi/battle_machine.lua、battle_random.lua，
tests/test_battle_machine.lua、test_battle_random.lua、test_battle_integration.lua，
tests/run_tests.lua（集成批已追加 4 条接线，本批无需再动），.zcode/verify_battle.py
（上批交付，本批复跑未改），.zcode/battle-contract.md（不在本批 ask 允许清单，§0.J①
修复终态记录改由本文件承接），kernel/ 其余全部、kernel/multi/resources/ 事务五件
（wallet/inventory/transact/txn_gate/rules）、地图/世界事件/MUD/story/time_keys/legacy
十模块、GUI/adapters/examples/build/artifacts、其余全部既有测试与 verify_*.py。
无 git 仓，可按 mtime（本批三文件 2026-11-22 21:5x 之后）+ 内容 diff 复核。

## 3. 缺陷① 修复证据链

- 缺陷（合同 §0.J① 原记录）：battle_settlement.lua 旧 :144 `random.next_int(0, U32)`，
  U32=2^32=4294967296，超出 A/B 冻结源 next_int 入参域（C# int，max ≤ 2147483647；
  battle_random.lua:151-156、battle_machine.lua:194-199）→ 凡走 create_run_id 的缺省源
  端到端必 fail("invalid_argument")；C 专项单测因内联 duck-typing 桩无域界而未暴露。
- 本会话复现实证（lupa Lua5.1，verbose 探针驱动 D:/proj/iml/.tmp-final-i/debug54.py，
  仓库外 scratch）：PROBE_LEDGER 在 `SETTLE.create_run_id(RANDOM.make(31))` 处抛表错误
  {code="invalid_argument", message="battle_random.next_int 需要整数区间 [min, max) 且
  min < max、限 C# int 域（实际 0, 4294967296）"}——即官方门禁 §5.4 "探针异常:
  LuaError('')" 的真实根因（错误值为 Lua 表，lupa 无法字符串化，外层只显示空串）。
- 修复后复跑：§5.4 探针 PROBE-OK（同 seed 31 双源 run_id 逐值一致、无源 invalid_argument
  均经真实缺省源驱动），官方门禁整体转 BATTLE-PASS（§4）。

## 4. 验收证据（全部本会话实跑）

独立定向（单文件，lupa Lua5.1；D:/proj/iml/.tmp-battle-d/run_one.py 仓库外 scratch，
绝对路径入参）：

    run_one.py tests/test_battle_machine.lua      → TESTS-BATTLE-MACHINE PASS 57 FAIL 0
    run_one.py tests/test_battle_random.lua       → TESTS-BATTLE-RANDOM PASS 8 FAIL 0
    run_one.py tests/test_battle_settlement.lua   → TESTS-BATTLE-SETTLEMENT PASS 51 FAIL 0
    run_one.py tests/test_battle_integration.lua  → TESTS-BATTLE-INTEGRATION PASS 18 FAIL 0
    （合计 134 PASS 0 FAIL；修复后先定向再进全套）

官方门禁（项目根 D:\proj\iml\lua-rpg）：

    python -I .zcode/verify_battle.py
      → 12/12 冻结接口探针 PROBE-OK（§5.1B 白名单运行期/§5.2 确定性重放/§5.2修订随机
        存读/§5.3 行动拒绝与终局恰一次/§5.4 账本恰一次/§5.6S1 无桥/§5.6S2 calculate
        注入/§5.4S3 committed=true,notified=false 不重发/§5.4S4 blocked 可重调/
        §5.4S5 回执 nil 可重调且"先置 completed 丢奖励"构造不出/§5.5 分节存档+坏档
        矩阵/§5.7 预算有界）
      → §5.8 公共入口恰一次：TESTS-PASS 1038 FAIL 0（≥904 门槛；行首 [FAIL] 计数=0）
      → 八族 §5.1–§5.8 全 PASS；BATTLE-PASS checks=8/8 pass=1038 fail=0；exit=0
    python -I .zcode/verify_multi_game_hardening.py
      → TESTS-PASS 1038 FAIL 0；batch test_multi_game_hardening 777/0；基线分段 21/21；
        MULTI-GAME-HARDENING-PASS pass=1038 fail=0；exit=0

全套输出另存 D:/proj/iml/.tmp-final-i/vb_after_fix.txt、vmgh_after.txt（仓库外 scratch）。

## 5. 恰一次与 reward_sink 外部边界（如实声明，不虚称）

- **进程内/单会话恰一次（已实现并验证）**：外部发放恰一次由"账本阶段位 + 真实回执"
  双守卫承接——settle apply 段 pcall reward_sink 后必读
  kernel.multi.resources.txn_gate.receipt(session)（禁凭异常类型猜测）：
  committed=true（含 notified=false 通知中断形态）→ mark_rewards_applied 置位，重试按
  位跳过 sink 禁止重发；committed=false/nil → 不置位（外部零副作用）可重调；
  mark_completed 门禁使"先置 completed 丢奖励"在握手结构上无路径（§5.4S3/S4/S5 +
  integration 18 用例 + settlement 51 用例实证）。
- **reward_sink 外部不可回滚边界**：sink 一旦在宿主侧真实提交（回执 committed=true），
  账本侧只标记不撤销；"未提交"的判定完全依赖 txn_gate 回执的真实读取，账本自身不
  回滚、也不能替宿主回滚外部状态。若宿主 sink 在事务已提交但回执尚未落 gate 的窗口
  崩溃（回执读取不到），系统表现为"未提交、可重调"——此时防重发责任在宿主
  transact:run 的幂等键/事务回执，不在账本；本批不掩盖该宿主侧前提。
- **跨进程恰一次（未实现，不宣称）**：txn_gate 回执为本进程会话内状态，账本为纯可
  序列化表；跨进程/跨实例的分布式恰一次（外部账务系统去重、跨机 receipt 共享、
  两阶段提交）不在本批实现范围，合同亦未冻结。凡涉跨进程部署，恰一次保证由宿主
  外部系统的幂等键承接；任何"跨进程恰一次"表述均不成立。

## 6. 迁移边界（不假称全部 C# 战斗已迁）

本批为合同 §1.1/§6 冻结的 5 种子集：终局条件 5 种（聚合 4：all_enemies_defeated/
player_team_defeated/team_defeated/team_alive + 行动数 1：action_count_reached；C#
BattleCompletionEvaluator.cs:66-113 实读 13 种，个体系 4 依赖 Character/Unit 引用、
位置系 4 依赖 Grid.Topology 不迁）；damage 双来源：宿主端口全权，未注入缺省＝显式
"零随机零修正直伤 attacker.power"（C# BattleDamageCalculator/BattleDamageRules.cs:5-6
守护 0.5/友伤 0.25 曲线不迁）；奖励掷签曲线（OrdinaryBattleVictorySettlementCalculator）
全归宿主 calculate 注入，缺省＝显式零奖励 {rewards={}}。AI/技能/位置/布阵等 §6 扩展位
原样留白。

## 7. 已知边界提示（后续接手注意）

- run_id 唯一性由注入源驱动：同 seed 源同序列位置 → 同 run_id（可重放语义，非安全
  语义）；宿主要求全局唯一需自备唯一源或宿主提供 run_id（主路径优先）。
- seed=0＝未播种标记：抽取 fail（禁时钟自播种）；宿主必须显式注入正种子。
- battle_machine 的 M.default_random 为 §3.5 恢复配方增补导出（与 battle_random 递推
  逐值互证），存档 bctx.random 为纯 {seed,seq}，恢复经 make(state)/default_random
  就地重绑。
- 合同 §0.J① 的"待修"状态由本批完成修复与回折；如需在 battle-contract.md §0 内落
  终态标记，属后续合同批权限（本批 ask 未授权改合同文件）。

## 8. 生产化批（2026-11-22 第二批）：通用装配迁至生产入口 kernel/multi/battle.lua

### 8.1 批次定位与核查结论

核查（本批开工实查）：battle 通用能力装配（def/setup/handle 全套能力层）此前**只存在**
于 tests/fixtures/multi_battle.lua（706 行，任务 D fixture），kernel/multi/ 下仅有冻结三件
（battle_machine/battle_random/battle_settlement）而无 battle.lua。按本批 ask，装配整体
迁至生产入口 kernel/multi/battle.lua；fixture 降薄为单行委托适配，装配单源化（不复制
两套装配）。生产入口硬约束逐项达成：

- **不 require tests.\***：生产入口全文零 `tests.<标识符>` 字面（静态+运行期双重守卫，
  见 .zcode/verify_battle_public.py §A2/§C 与 tests/test_battle_public.lua ①/③）；
- **零强制 MUD/story/clock/resources**：def.requires={} 独立可装；§B 探针证明 require
  生产入口后 package.loaded 无 legacy 十键、无可选能力模块（mud/story/clock/time_keys/
  map/world_events/wallet/inventory/transact）；
- **资源奖励桥显式注入**：content.battle.reward_sink（缺省 nil=无桥，奖励仅入账本），
  回执握手不变（pcall sink 后必读 txn_gate.receipt，committed 才置位，重试禁重发）；
- **冻结行为零变化**：battle_machine/battle_random/battle_settlement 三件零改动；
  handle api（begin/advance/act/view/settle/history_view/save_data/load_data/validate/
  teardown）、通知边界、settle 握手、run_id 双来源、存档节形状全部逐语义迁移。

### 8.2 本批独占改动

| 文件 | 动作 |
|---|---|
| kernel/multi/battle.lua | **新增**（生产入口）：装配自 fixture 迁入，def=模块表本体；require 恰 kernel.util + kernel.multi.session_state/battle_machine/battle_settlement/resources.txn_gate（capability.lua §3.4 白名单内）；文件头记录迁移来源与全部合同口径。 |
| tests/fixtures/multi_battle.lua | **降薄**（706→15 行）：单行委托 `return require("kernel.multi.battle")`，零装配残留（verify_battle_public.py §A3 守卫：剥注释 require 恰该一条、行数≤60、无装配标识）。 |
| tests/test_battle_integration.lua | **必要最小伴随调整（1 处）**：FIXTURE_ALLOWED_REQUIRES 增补 `["kernel.multi.battle"] = true`——fixture 薄化后其 require 集由"五件自含"变为"恰委托生产入口"，集成测试的 Lua 侧静态扫描（:222-227，含注释不剥）必须跟踪该变化，否则允许的 fixture 薄化与原 1038 回归不可兼得。其余断言零改动（18 用例原样通过）。 |
| tests/test_battle_public.lua | **新增**（7 用例）：生产入口 def 形状/require 白名单/零 tests.* 字面静态守卫；fixture 薄化保真；**禁用 tests.* require 命名空间**（替换全局 require + 清生产入口缓存强制重入）后的 创建/运行/存读/结算 闭环；真实源 run_id 重放一致（同 seed 同序列→同 run_id）；资源桥显式注入回执恰一次/重试不重发/未提交可重调不丢奖；恢复恰一次（applied 未 completed 中间态续结算零重发）。 |
| tests/run_tests.lua | **仅追加**（1 条接线 + 注释）：test_battle_public.lua。原条目零改动。 |
| .zcode/verify_battle_public.py | **新增**（验收编排，六族 §A–§F）：静态（在场/白名单/零tests字面/薄化/接线）+ 四探针（独立性/禁命名空间闭环/资源桥回执/恢复恰一次，全新 VM）+ 公共入口恰一次。成功输出 `BATTLE-PUBLIC-PASS checks=6/6 pass=<n> fail=0`（exit 0），失败 `BATTLE-PUBLIC-FAILED`（exit 1），缺 lupa exit 2。 |
| examples/multi_battle/ | **新增**（三件）：battle_example.lua（无 GUI 最小示例：场景 A 零奖励缺省+中途存读续局+结算；场景 B calculate 注入奖励仅入账本；只 require kernel/*，零 tests 依赖零 helpers）+ run_example.py（lupa 启动器，`python -I examples/multi_battle/run_example.py`，exit 0/1/2）+ README.md（运行方法 + reward_sink/calculate 注入文档 + 恰一次边界如实声明）。 |
| BATTLE-HANDOFF.md | 新增本节。 |

**未触碰**：kernel/multi/battle_machine.lua / battle_random.lua / battle_settlement.lua
（冻结行为零变化）、tests/test_battle_machine.lua / test_battle_random.lua /
test_battle_settlement.lua、kernel/ 其余全部、.zcode/battle-contract.md、
.zcode/verify_battle.py（见 8.4 如实记录）、其余全部既有测试与 verify_*.py。

### 8.3 验收证据（全部本会话实跑，命令与退出码如实）

    python -I .zcode/verify_battle_public.py
      → §A 静态 PASS / §B 独立性 PROBE-OK / §C 禁tests命名空间闭环 PROBE-OK /
        §D 资源桥回执 PROBE-OK / §E 恢复恰一次 PROBE-OK / §F 公共入口 PASS
      → BATTLE-PUBLIC-PASS checks=6/6 pass=1045 fail=0（exit 0）
    python -I scripts/run_tests.py
      → TESTS-PASS 1045 FAIL 0（=原 1038 全量保留 + 本批新增 7；exit 0）
    python -I examples/multi_battle/run_example.py
      → EXAMPLE-MULTI-BATTLE-PASS（exit 0；run_id=battle-run-650f56ea-… 实例）
    python -I .zcode/verify_multi_game_hardening.py
      → MULTI-GAME-HARDENING-PASS pass=1045 fail=0（exit 0；不受本批影响）

### 8.4 既有门禁的如实状态（不掩盖）

- **.zcode/verify_battle.py 本批复跑为 BATTLE-FAILED checks=7/8（exit 1）**，唯一失败族
  是 §5.8 代理检查："kernel/ 既有面出现新 battle 文件名: kernel\multi\battle.lua"——
  该检查的前提（kernel/ 下 battle 专名只允许三个源文件）被本批生产入口**有意**打破
  （ask 明确授权新增 kernel/multi/battle.lua）。其余 12 探针全 PROBE-OK、§5.1 fixture
  白名单（kernel.multi.* 前缀规则）覆盖委托适配 PASS、公共回归 1045 PASS。更新该前提
  属后续批次权限（本批 ask 未授权改 verify_battle.py）；生产入口面的守卫由
  verify_battle_public.py 完整承接。
- **发现 verify_battle.py:279 既有解析缺陷**（本批调试中实查）：parse_runner_file_list
  以 `text.find("}", start)` 取表闭合，而 files 清单注释含 `requires={}` 等花括号
  （run_tests.lua story 批注释），实际截断清单至 ~40 条——其 §5.8 的"battle 专项分段
  实际执行"检查因此**空转**（分段缺失/battle [PASS] 检查均对被截断条目静默跳过），
  上一批"BATTLE-PASS"结论的该项守卫形同虚设。verify_battle_public.py 不沿用该写法
  （以行首 `}` 定位闭合），§F 对全部 65 个接线文件（原记 79 系误记，2026-11-22 修复批
  实数勘正：run_tests.lua files 清单快照=65 条，只追加不删）做真实分段在场检查 + battle 五专项
  [PASS]≥1 实查。

### 8.5 宿主使用面（非测试宿主）

    local multi      = require("kernel.multi.game")
    local battle_def = require("kernel.multi.battle")  -- 生产入口：require 即取 def
    local game = multi.new_game{ game_id=…, capabilities={ battle_def },
        content={ battle={ units=…, completion=…, seed=… } }, listeners={…} }

可直接运行的最小示例见 examples/multi_battle/（README.md 含资源奖励桥注入方法与
恰一次边界声明：恰一次以 transact 背书的 sink 为前提；跨进程恰一次不在能力保证范围）。
