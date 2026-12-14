# RESOURCES-HANDOFF.md -- 资源批（wallet/inventory/transact）集成交接

批次：resources-contract.md（R3 原子提交修订 2026-11-22）；底座：multi-game-contract.md
（capability/game/save_sections/session_state，本批依旧零改动）。本文件为 R3 修订后
的交接，R2 集成内容（接线、R1-R3 单测、集成 29 用例、坏档/往返验收）仍然有效。

## 0. 本批修复的缺陷（R3 修订动机）

R2 交付的 transact:run 逐步骤调用 wallet/inventory 公开变更并随调用内联发通知：监听器
在提交段中途抛错会留下"只扣钱未发物品"的跨资源状态半提交（旧边界：已执行步骤不回滚、
后续提交步骤不再执行）。R3 修订将其作为缺陷修复，而非文档披露。同时修复：wallet 初始
余额与恢复余额超 2^53-1 仍被接受（旧校验只查 ≥0）；重入门闩原为模块级（多会话误拦）
且不覆盖直接 wallet/inventory 变更重入。

## 1. 已实现（R3 原子提交修订）

### 1.1 机制（最小 Lua 实现：事件缓冲 + 内部准备/提交快照，共件 txn_gate）
- `kernel/multi/resources/txn_gate.lua`（新增共件，非能力 def，三资源模块共同 require，
  仍互不 require 彼此）：
  - 事务窗口按会话隔离（弱键表，键=会话状态表）：提交段+通知段全程在途；
  - 事件缓冲：begin 时把 `session.listeners` 暂换为采集器——被依赖能力经
    session_state.publish 发出的事件按序缓冲、不即时送达；提交段结束后 notify 恢复真实
    监听器数组并按提交序统一送达（事件序列=提交调用顺序不变，payload 不变）；
  - 内部准备/提交：begin 后深拷贝 wallet/inventory 私有节（snapshot）；提交段内部错误时
    清-重填原节表对象（restore）——无部分状态残留；
  - 重入门闩：窗口在途期间本会话 transact:run 与直接变更（check_mutation 守卫）
    fail("transact_reentry")；只读与 preview 不受限；跨会话不受影响；
    cancel/notify 保证全部退出路径（正常/业务失败/内部错误/通知异常）门闩复位。
- `kernel/multi/resources/transact.lua`（改）：run 冻结为「预检段 → 提交段 → 通知段」；
  主体 pcall 仅用于"提交段内部错误按快照回滚 + 原始错误值原样重抛"；删除旧模块级
  run_in_flight 门闩；preview 不变；提交段次序冻结不变（charge→grant_currencies→
  grant_items，组内字节序）；applied 形状不变。
- `kernel/multi/resources/wallet.lua`（改）：grant/spend 入口接 txn_gate.check_mutation；
  content 初始余额与 validate 恢复余额加 [0, 2^53-1] 上限（content_invalid / 坏档消息，
  消息含字段名、币名、范围与实际值）。发布路径零改动（缓冲由 txn_gate 在会话侧完成）。
- `kernel/multi/resources/inventory.lua`（改）：add/remove 入口接 txn_gate.check_mutation。
  其余零改动。（边界补齐批后续又改动本文件：数量安全整数边界三面补齐，见 §5。）
- 通用底座（session_state/game/capability/save_sections）与 kernel/ 其余文件零改动：
  session_state.publish 语义、事件名、payload 形状、on_event 契约全部不变；txn_gate 只
  改写本会话自有字段（listeners 数组引用与 sections 下 wallet/inventory 节）。

### 1.2 冻结语义（合同 §3.5 R3 修订文本为准）
- 预检段业务失败（blocked）：零改动、零成功事件（原语义保持）。
- 提交段：全部资源状态变更一次性完成；段内任何内部错误（被调返回 blocked 的底座缺陷
  fail("invalid_argument") 或被调抛错）→ 快照回滚、无部分状态残留、缓冲事件丢弃
  （通知未发出，不存在需回滚的宿主外部副作用）、原始错误值原样冒泡、门闩复位。
  **修订 R2 的"提交段缺陷已执行步骤不回滚"。**
- 通知段：提交全部成功后按提交序统一送达；**首个通知回调即可见完整交易新态**；
  首个监听器异常即中止通知流（其后缓冲事件不再送达），已提交状态保持完整（不回滚
  状态），异常原值冒泡、禁止误报 blocked；已送达通知引发的宿主外部副作用不承诺回滚。
- 重入门闩：按会话隔离（**修订 R2 的模块级**）；覆盖 transact:run 嵌套与直接
  wallet/inventory 变更重入（grant/spend/add/remove）；编程错误 fail("transact_reentry")，
  非 blocked；全部退出路径复位。

### 1.3 测试与验收
- `tests/test_resources_atomic.lua`（新增，13 用例）：首/中途监听器抛错全提交保留、首
  通知完整态观测、预检失败全分支零改动零事件+门闩未卡死、plan 形状非法、提交段被调
  blocked/抛错（桩注入）快照回滚无半态零通知、通知段直接 API 重入守卫（grant/spend/
  add/remove/run 全拒绝、只读与 preview 可用、无重复提交）、通知段重入不 pcall 冒泡、
  跨会话嵌套事务不误拦、门闩异常复位、wallet 初始/恢复余额上限（恰 2^53-1 接受、越界
  content_invalid/save_invalid 含范围）、单独使用零行为变化对照。桩 def 仅用于提交段
  缺陷注入（状态存 "wallet"/"inventory" 节，对齐 transact 单测桩先例）。
- `tests/run_tests.lua`：只增 1 条接线（tests/test_resources_atomic.lua），26 旧条目未删。
- 旧"不原子边界"测试针对性更新（依据合同 R3 修订 E 条记录）：
  - tests/test_resources_transact.lua 2 例：「提交段被调 blocked」与「监听器抛错」——
    旧断言断言"charge 已落账不回滚/grant_items 未执行/后续提交步骤不再执行/仅首步通知
    已发出"，描述的正是半提交窗口；改为快照回滚无半态+零通知、全部提交保留+通知流
    首异常即中止。其余 11 例未动。
  - tests/test_resources_integration.lua §5a/§5b/§5d：同因更新（gear/herb 计数从
    "未执行"改为"已提交保留"，§5a 增加首通知完整态观测器）；§5c/§5e 及其余 26 例未动。
  - 未削弱任何既有断言：362 项（R2 验收量）全部保留，总数 375 = 362 + 13。
- `.zcode/verify_resources_atomic.py`（新增）：python -I 现有 tools/lupa-lua51，经公共
  入口 tests/run_tests.lua 恰一次（宿主适配与 scripts/run_tests.py 完全一致），解析检查：
  运行器正常结束 / FAIL==0 / PASS>=362 / 原 362 基线 26 文件分段全保留（无行首
  "[FAIL] 测试文件加载失败"）/ 专项分段实际执行且段内零 FAIL / 全输出无行首 [FAIL]。
  失败识别行首锚定 `^\s*\[FAIL\]`，成功用例名含 "[FAIL]"/"加载失败"字样不误伤；
  `--selftest` 对合成输出回归（负例名不误判、注入真实失败行精确指认、基线缺失/缩水
  指认、专项缺席指认）。成功输出 RESOURCES-ATOMIC-PASS；失败输出
  RESOURCES-ATOMIC-FAILED + 逐条原因。

### 1.4 验收结果（本会话实跑，2026-11-22）
- `python -I .zcode/verify_resources_atomic.py --selftest`：exit=0，SELFTEST-OK。
- `python -I .zcode/verify_resources_atomic.py` 恰一次：exit=0，**RESOURCES-ATOMIC-PASS
  pass=375 fail=0 baseline_min=362 baseline_segments=26/26**，专项段
  tests/test_resources_atomic.lua 13 pass 0 fail。
- 定向调试实跑（逐文件独立与全套）：test_resources_wallet 29/0、
  test_resources_inventory 50/0、test_resources_transact 13/0、
  test_resources_integration 29/0（计满段内）、test_resources_atomic 13/0；
  scripts/run_tests.py 全套 375/0。
- 静态核查：资源四模块 require 面仅 kernel.util / kernel.multi.session_state /
  kernel.multi.resources.txn_gate；grep 资源模块与新增测试无 silver/gold/银两/元宝。

## 2. 待验收（留给编排/宿主）

1. 宿主环境复跑 `python -I .zcode/verify_resources_atomic.py`（预期
   RESOURCES-ATOMIC-PASS 375/0；专项 13/0；26/26 基线段保留）。
2. 原验收 `python -I .zcode/verify_resources.py` 已被本批取代（其基线常量停在 270/22
   段，仍会通过但不含原子专项），后续编排建议只跑 verify_resources_atomic.py。
3. §5.8"kernel/ 既有文件 diff 为空"本批继续以零改动约束执行（无 git 仓，宿主若有基线
   仓建议 diff 复核；本批 kernel/ 改动仅 kernel/multi/resources/ 四文件）。

## 3. 能力边界（R3 修订后公开界定，均有专测）

1. **状态原子提交 ≠ 全面回滚**（合同 §3.5/§6）：本合同唯一回滚面 = 提交段内部错误时
   按提交前快照回滚 wallet/inventory 资源状态（无部分状态残留）。预检业务失败零改动；
   通知段异常不回滚已提交状态；任何路径不承诺回滚已送达通知引发的宿主外部副作用。
2. **通知流"首异常即中止"**：通知段首个监听器异常后，其后缓冲事件不再送达（状态已
   完整提交）。需要"全部事件必达"的宿主须保证监听器不抛错（自行 pcall）。与 R2 的
   差异：R2 是提交段中止（半提交），R3 是通知流中止（状态完整）。
3. **缓冲窗口只覆盖资源家族事件通道**：txn_gate 经暂换 session.listeners 缓冲"提交段
   期间本会话经 session_state.publish 发出的全部事件"；提交段期间宿主代码不可能在栈上
   （无监听器回调执行），实际缓冲内容即事务自身提交事件。若未来有第三方能力绕过
   session_state.publish 自行触达监听器（不存在的公共通道），不在本保证范围。
4. **重入门闩按会话**（合同 §3.5）：窗口=提交段+通知段全程；直接变更与嵌套 run 拒绝、
   只读与 preview 放行；跨会话互不影响。监听器义务（不抛错、不在通知回调内变更资源）
   现由门闩强制（违约调用 fail("transact_reentry")）。
5. **restore 后的声明集不对称**（沿 R2，§2e 专测）：wallet 声明集=balances 键；inventory
   声明集=物品定义（restore 携带同源 content 方可继续变更）。
6. **越 2^53-1 的路径分岔**（沿 R2 并扩展）：wallet 初始/恢复余额越上限 →
   content_invalid / save_invalid（R3 修复的缺口）；wallet 直接 grant 越上限 →
   blocked wallet_overflow；transact plan 金额越上限 → 形状 fail invalid_argument。
   各入口通道均有单测。
7. **数值范围未覆盖面（R3 时如实披露；已由边界补齐批收口，见 §5）**：R3 批上限修复仅
   wallet 初始余额与恢复余额（ask 指定面），inventory 恢复条目 count/stack_limit 当时无
   [1, 2^53-1] 上限校验。该缺口已按后续 ask 补齐：content stack_limit 越上限
   content_invalid、恢复 count 越上限与已知定义超 stack_limit 坏档拒绝（save_invalid）、
   load_data 越上限响亮失败——运行期数量恒 ∈[1, 2^53-1] 三写入口闭合。历史设计并未
   "明确允许超堆叠恢复"，此为披露在案的未覆盖面而非许可语义；不可核验面（restore 无
   content/未声明 id/未声明上限）维持 §2.8 结构校验，取舍见 §5。
8. **不做**：监听器调度器/错误聚合、通知段状态回滚/补偿、槽位容量、商店限购、剧情/
   MUD 桥接、迁移链——合同 §6 非目标。

## 4. 文件清单（R3 批动过的全部文件）

| 文件 | 动作 |
|---|---|
| kernel/multi/resources/txn_gate.lua | 新建（事务原子性门闩共件） |
| kernel/multi/resources/transact.lua | 改：run 三段化、门闩交 txn_gate、注释同步 |
| kernel/multi/resources/wallet.lua | 改：初始/恢复余额上限、grant/spend 重入守卫 |
| kernel/multi/resources/inventory.lua | 改：add/remove 重入守卫 |
| tests/test_resources_atomic.lua | 新建（13 用例专项） |
| tests/test_resources_transact.lua | 更新 2 例旧不原子边界断言（记录见文件内注释） |
| tests/test_resources_integration.lua | 更新 §5a/§5b/§5d 与文件头边界注释 |
| tests/run_tests.lua | 只增 1 条接线（test_resources_atomic.lua） |
| .zcode/resources-contract.md | R3 原子提交修订（修订记录/§2.3/§3.1-§3.6/§4/§5.9/§6） |
| .zcode/verify_resources_atomic.py | 新建（验收程序，含 --selftest） |
| RESOURCES-HANDOFF.md | 重写（本文件） |

零改动：kernel/multi/ 底座四文件、kernel/ 其余全部、tests/helpers.lua、
tests/test_resources_wallet.lua、tests/test_resources_inventory.lua（边界补齐批已增补
断言，见 §5）、legacy/GUI/adapters/examples/build/artifacts/PLAN.md/README.md、
.zcode/ 其余文件（含 verify_resources.py 原样保留）。

## 5. 边界补齐批（2026-11-22 第二批：inventory 数量安全整数边界 2^53-1）

### 5.1 动机与依据（按实际现有契约核查，非新发明规则）
- R3 交接 §3.7（原文本）披露：inventory 恢复条目 count/stack_limit 无 [1, 2^53-1] 上限
  校验，"如需同范围约束属后续小修"。本批即该后续小修；历史设计（合同 §3.6 冻结的
  validate 结构面 + §2.8 fixture 先例）只是未覆盖此面，**并未明确允许超堆叠恢复**。
- 合同 §2.3 冻结"所有数量/金额必须整数且处于 [0, 2^53-1]"；R3 修订 D 已对 wallet 初始/
  恢复余额确立"仅查下限属缺陷须拒"的先例（content_invalid / 坏档消息含字段名、范围与
  实际值）。inventory 同面同法。

### 5.2 实现（仅 kernel/multi/resources/inventory.lua，其余源码与公共入口零改动）
1. **content stack_limit 上限**（load_items）：stack_limit 由"正整数或 nil"收紧为
   "[1, 2^53-1] 内正整数或 nil"，越上限 content_invalid（消息含字段名、范围与实际值；
   恰 2^53-1 接受）。死配置（上限 > 2^53-1 永不可堆满）随之消除。
2. **恢复 count 上限**（validate）：entries[].count 由"整数≥1"收紧为"整数∈[1, 2^53-1]"，
   越上限返回坏档消息（经底座 save_sections.restore 转 save_invalid）——该核验与 content
   无关（restore 无 content 亦拒）。
3. **恢复核验已知物品定义 stack_limit**（validate）：setup 定义快照在场（restore 携带
   同源 content 时快照即其声明集）且该物品声明上限时，条目 count 须 ≤stack_limit：
   恰上限可用，超上限坏档拒绝（消息含字段名、上限与实际值）。**不静默截断、不裁剪**。
4. **load_data 直接误用同面**：entries[].count 须 ∈[1, 2^53-1]，越界 fail
   invalid_argument（编程错误通道，响亮失败；清-重填型对账回调不做零改动承诺，恢复路径
   状态保护由 validate + 底座回填承担——沿既有 §3.6 界定，未重做事务机制）。
5. 运行期不变量至此三写入口闭合：add 预检 blocked inventory_overflow（R2 原有）、恢复
   count 上限（本批 validate）、load_data 越界响亮失败（本批）——运行期 entries count 恒
   ∈[1, 2^53-1]，remove 扣减恒 held-count≥0（预检 insufficient_stock），has 大数比较无
   浮点溢出误判。

### 5.3 恢复核验的取舍界定（ask 指定须先说明）
- **可核验面拒绝**：restore 携带 content 且条目 id 为已声明物品、该物品声明 stack_limit
  时，count 超上限属坏档 save_invalid（恰上限可用）。依据：超限档是 §3.7 在案缺陷面，
  且 add 运行期同类请求本就 blocked stack_limit——恢复态与运行态同规则。
- **不可核验面放行（结构性维持 §2.8）**：restore 无 content、条目 id 未声明、或该物品
  未声明上限时，validate 维持纯结构校验（条目原样恢复，不截断不裁剪）。保证不产生负
  增量/溢出：这些条目此后**无任何变更通道可达**——add/remove 均因声明集缺失
  blocked unknown_item（§2e 既有冻结语义），count/has 只读；count 本身已受 2^53-1 上限
  （与 content 无关），故即便不可核验 stack_limit，坏档大数也进不了运行期。
- 声明集不对称边界（§3.5 第 5 条）与跨 game_id/缺节/版本等底座坏档分支全部不变。

### 5.4 通道归一（调用参数错误与业务 blocked 分清，本批未改变任何既有通道）
- 形状非法（非整数/非非空串/count<1）→ fail invalid_argument（原样）；
- count 整数但越 2^53-1 的直接 add → blocked inventory_overflow（原样，与 wallet grant
  越上限同型，走量词不走形状）；
- content 越界 → content_invalid；坏档（恢复条目越界/超已知定义 stack_limit）→ 底座转
  save_invalid；load_data 直接误用越界 → invalid_argument（编程错误）。

### 5.5 测试与验收结果（本会话实跑）
- tests/test_resources_inventory.lua（增补断言，21 用例 0 失败）：切片 content_invalid 增
  stack_limit 越上限（2^53、2^60）两例；validate 增恰上限可用（herb=10、ore=2^53-1）与
  拒绝（ore/herb count=2^53、herb=11 超 stack_limit）断言；restore 坏档增两条经底座
  save_invalid 断言（count 越上限无 content 亦拒；携带 content 时超 stack_limit）。
- tests/test_inventory_bounds.lua（新建，8 用例 0 失败，独立定向运行不接入 run_tests.lua
  ——ask 限定不改公共入口）：content stack_limit 恰上限可用/越上限 content_invalid、
  add 恰 2^53-1 可用/越上限 blocked 零改动、remove 恰等归零/越请求 insufficient_stock、
  has 大数严格 boolean 不误判、恢复 count 恰上限好档往返（真实 add→save→restore→再
  往返）与越上限 save_invalid、恢复已知定义恰上限可用/超上限拒绝、无 content 不可核验
  条目放行且变更通道全 unknown_item、load_data 越界 invalid_argument/恰上限合法。
- 定向实跑（lupa lua51 独立 runtime 逐文件）：test_resources_inventory 21/0、
  test_inventory_bounds 8/0。
- 完整验收编排：`python -I .zcode/verify_resources_atomic.py` 恰一次 → exit=0，
  **RESOURCES-ATOMIC-PASS pass=375 fail=0 baseline_min=362 baseline_segments=26/26**（专项
  13/0；改动前基线亦为 375/0，本批全部既有断言零削弱）。
- 静态核查：inventory.lua require 面不变（kernel.util / kernel.multi.session_state /
  kernel.multi.resources.txn_gate）；grep 本批三文件无 silver/gold/银两/元宝；kernel/ 内
  仅 inventory.lua 含本批改动。

### 5.6 本批文件清单
| 文件 | 动作 |
|---|---|
| kernel/multi/resources/inventory.lua | 改：三面数值边界（§5.2）+ 文件头边界说明 |
| tests/test_resources_inventory.lua | 增补：切片/validate/restore 坏档边界断言 |
| tests/test_inventory_bounds.lua | 新建：边界定向专测（8 用例，独立运行） |
| RESOURCES-HANDOFF.md | 改：§1.1/§3.7 交叉引用 + 新增 §5 |

零改动：kernel/ 其余全部（含 multi 底座四文件与 txn_gate）、wallet.lua、transact.lua、
tests/run_tests.lua 与其余测试文件、tests/helpers.lua、.zcode/ 全部（含
resources-contract.md——本批为合同 §2.3 既定范围纪律在 inventory 面的落地，不改合同
文本；validate 的 content 形参本就是底座冻结签名 save_sections.lua:221）、examples/
adapters/build/artifacts。
