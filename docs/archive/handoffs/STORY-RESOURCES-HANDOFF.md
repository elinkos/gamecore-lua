# STORY-RESOURCES-HANDOFF.md -- 可选剧情资源组合桥批交接（2026-11-22：story_resources 桥 + 专项 + 接线 + 验收；§3 提交握手修订 2026-11-22 剧情命令恢复批——见文末修订标注与 .zcode/story-resources-contract.md §A）

## 1. 批次定位与交付范围

本批在 **635 测试全绿基线**（2026-11-22 实跑 `python -I scripts/run_tests.py -q` →
`TESTS-PASS 635 FAIL 0`）上新增**可选**剧情资源组合桥：把资源族（wallet/inventory/
rules/transact）接到可选 story 能力的宿主扩展端口上——资源条件进 when（谓词/变量通道）、
声明式效果进 story 命令 "transact"（全权委托 rules/transact 原子三段），桥本身零剧情
执行器复制、零资源存储、零事务、零 pcall。story 能力与资源族源文件**零改动**（见 §4
mtime 证据；story.require 白名单冻结不变即桥接入面零改动的源级证据——kit 三件套恰好
全部走既有 `story.def{predicates,commands,variables}` 冻结端口，story.lua:153-205）。

| 文件 | 动作 |
|---|---|
| kernel/multi/story_resources.lua | 新建：组合桥能力（显式注册、wire()/def() 工厂、kit 耗材绑定、查询词表、transact 命令委托、游标语义、存档节最小化）；**提交握手批修订**：require 白名单增补 txn_gate（回执读取）、transact 命令入口清回执 + receipt 钩子、save_data 事务窗口在途明确拒绝（save_in_transaction） |
| tests/test_story_resources.lua | 新建：专项 20 用例（覆盖映射见 §6）；**提交握手批精确更新**：①a/①b（白名单恰三+加载隔离授权例外）、⑤a（未提交态可入档且恢复重执行）、⑤b（栈内 save 明确拒绝+resume 恰一次）——原"restore 必拒"断言按新明确行为加强，无削弱 |
| tests/run_tests.lua | 仅追加专项条目 + 注释块（files 列表末尾，只增不减）；提交握手批追加 tests/test_story_command_recovery.lua |
| STORY-RESOURCES-HANDOFF.md | 新建：本文件（§3.1 提交握手修订） |
| .zcode/story-resources-contract.md | 新建：冻结合同（§2 装配/§3 查询词表/§4 游标语义/§5 存档）；**§A 提交握手修订** |
| .zcode/verify_story_resources.py | 新建：验收编排（公共入口恰运行一次） |
| kernel/multi/resources/txn_gate.lua | **提交握手批修改**：明确提交回执五 API（clear_receipt/mark_uncommitted/mark_committed/mark_notified/receipt，begin 清空；窗口/回执语义零变化） |
| kernel/multi/resources/transact.lua | **提交握手批修改**：run 三段按序写回执（返回值/异常值语义零变化） |
| kernel/multi/story_machine.lua | **提交握手批修改**：exec_step 命令步消费 runtime.applied_command 恢复标记跳过重执行（legacy runtime 恒无此键 → legacy 行为零变化） |
| kernel/multi/story.lua | **提交握手批修改**：commands 桥可选 receipt 钩子校验、exec_command 异常路径回执咨询置恢复标记、resume()、start/reply/resume 推进重入门闩（story_reentry）、save_data 导出 applied_command、validate 挂起存档不变量修订 |
| tests/test_story_command_recovery.lua | **提交握手批新增**：专项 11 用例（覆盖映射见 §6） |
| tests/test_multi_story.lua | **提交握手批精确更新**：⑥c pending 缺失坏档用例 → 恢复标记三坏形逐条拒绝（坏档检查不削弱） |
| .zcode/verify_story_command_recovery.py | **提交握手批新增**：验收编排（公共入口恰运行一次；655 基线三段 + 本批 11 → STORY-COMMAND-RECOVERY-PASS） |

**零改动**（mtime 核查 2026-11-22 12:26，均早于本批 12:17 起）：story 三文件
（story.lua 11:47 / story_content.lua 11:44 / story_machine.lua 11:40，可选 story 批
产物）、资源族五文件（txn_gate/wallet 06:25、inventory 08:09、transact 08:40、rules
08:43、expression 11:00）、multi 底座四文件（capability 05:12 / game 05:13 /
save_sections 05:14 / session_state 11-21）、kernel/util.lua、tests/helpers.lua、
tests/fixtures/*、其余全部既有测试、legacy 十模块、GUI/adapters/examples/build/
artifacts、.zcode/ 其余文件（含既有 verify_*.py）。无 git 仓，宿主可对上述清单
diff/mtime 复核。桥对 story 装载面与资源族只做黑盒调用（require 白名单恰
{kernel.util, kernel.multi.session_state}，专项用例①a 静态扫描）。

## 2. 小型契约（全部冻结；实现见 story_resources.lua 头注与合同，此处列可依赖面）

- **显式注册**：通用入口 multi.new_game/restore 不默认注册本能力；capabilities 缺席即
  完全不可见（game:capability("story_resources") → unknown_capability，用例①c）。
- **装配（合同 §2，唯一接线面，story 零改动）**：宿主先 `bridge.wire{effects=…}` 产
  kit，三件套传入 story.def：`story.def{ predicates=kit.predicates,
  commands=kit.commands, variables=kit.variables }`；桥 `bridge.def{kit=kit, effects=…}`
  排注册数组末位。kit 闭包经 kit 表惰性解析（story.def 对表深拷贝、函数引用穿越，
  util.lua:51-60）；kit 是一次会话装配的耗材——绑定第二会话/restore 旧 kit → setup
  fail invalid_argument（用例⑥b）。
- **依赖注入**：运行期只经 ctx.capability 取 handle；require 白名单恰二（静态守卫用例
  ①a/①b：require 桥与 story 均不连带加载资源族源文件，package.loaded 零 legacy 键）。
- **工厂配置 requires**：查询（缺省）`{story,inventory,wallet}`；effects=true 增补
  `rules`；注册期先行校验兜底（缺任一依赖 → unknown_capability，用例②b）。
- **查询词表（合同 §3，对齐 resource-expression 先例）**：
  - 谓词（严格 boolean）：`has(item,count≥1)`、`not_have(item)`（"0 为不持有"）、
    `can_spend(cur,amount≥0)`，arity 冻结 2/1/2；返回值恒来自冻结查询/纯比较，
    story 机器另行强制 boolean（story.lua:368-374）；
  - 变量（严格 number）：`count_<item_id>`、`balance_<currency>`；其余名 nil →
    EXPRT_VAR_UNKNOWN；节内 flags 优先（story 既有次序）；
  - **声明性探针**（偏离只在桥面，原语零改动）：未声明 id/币一律响亮拒绝
    （unknown_item / unknown_currency 原值冒泡），正负向与变量皆然——`not_have(未知)`
    绝不静默 true、`count_/balance_` 绝不静默 0（用例③b）。
- **when 只读**：谓词/变量通道零状态零事件；桥 handle 冻结为存档回调三面
  （save_data/validate/load_data），无 grant/spend/add/remove/apply 可达（用例③c/⑧a）；
  效果写路径只存在于 transact 命令面且需显式 effects=true。
- **效果词表（合同 §4）**：story 命令 "transact"（arity {1,1}），args[1]=rules rule 表
  `{conditions?,effects}`，原样委托 `rules:apply`（其冻结校验/条件门/transact:run
  预检→提交→通知三段原样生效）；查询模式不注入该命令 → 内容用之 → content_invalid
  （未知命令显式拒绝，用例④c）。
- **判定次序**：内容装载期按注入面校验（未知谓词/命令 → content_invalid）→ when 只读
  求值 → 命令执行委托（blocked → story_command_blocked，见 §3）→ 监听器异常/提交段
  错误原值冒泡（桥零 pcall 零转译）。

## 3. 游标语义（ask 核心项；**§3.1 提交握手修订 2026-11-22 剧情命令恢复批——本节旧
"存档不变量闭合"结论已被 §3.1 取代**）

### 3.0 既有机器证据链（2026-11-22 实读 + 专项测试留证，仍成立）

1. **机器先推进游标**：reply 先推进挂起步游标并清 pending，再 advance 执行命令
   （story_machine.lua）——提示步游标先耗；
2. **命令步游标增量滞后于端口返回**：exec_step 在 `ports.exec_command` 正常返回后才
   `frame.index += 1`——业务 blocked/执行异常时游标停留命令步、pending=nil（错误路径
   runtime 同步不丢）；
3. **业务 blocked**（资源不足/未知定义/条件未满足/容量上限…）：桥抛
   `error({code="story_command_blocked", message=…, result=<原 blocked result>},0)`
   ——资源不足**不悄悄当成功跳过奖励/扣款**；此刻零状态零事件；
4. **整记录快照回卷**：restore 校验全过后按依赖拓扑序整节替换（save_sections.lua），
   多能力节同源自一条 record；
5. **监听器异常**发生在**完整提交之后**（txn_gate.notify 先恢复监听器再按提交序送达，
   首个异常中止通知流、状态保持已提交、原值冒泡、窗口必复位）；
6. **提交段内部错误**：transact:run 按提交前快照回滚无半态 + 原值原样冒泡。

### 3.1 提交握手（2026-11-22 剧情命令恢复批，取代旧"无需接线修正"结论）

**旧口径的恢复能力缺口**：blocked/内部错误与"已提交但通知中断"在命令异常路径上
不可凭异常类型区分（通知监听器异常原值任意；桥零 pcall 零转译）；"已提交但游标未
越过命令"的会话态（资源完整提交、游标停留命令步、pending=nil）save 可产 record 而
restore 必拒——**无持久化恢复点**，仅以"不可恢复防重复"防重复扣款，恢复面未闭合。
本批以**最小提交握手**闭合（选择"明确提交回执 + 恢复标记"路线，不做事务通知分离/
全局事件重写）：

- **明确提交回执（txn_gate 弱键按会话，transact:run 按段写入）**：
  blocked/内部错误回滚 → committed=false；提交段成功（通知段开始前）→
  committed=true, notified=false；通知完整送达 → notified=true。begin 与桥命令入口
  各清一次（回执只反映最近一次运行）。命令异常后由 story 适配层**显式查询回执**
  判定——禁止凭异常类型猜测。
- **恢复标记 runtime.applied_command**：回执=已提交但通知未完成 → story exec_command
  端口（pcall 仅服务于回执咨询，异常原值不改形）在 runtime 置 true——可持久化恢复
  点，随游标入档/校验/恢复；未提交不置标记（恢复=重执行，不悄悄跳过）。机器
  exec_step 消费标记跳过重执行（**恰一次**）；legacy 适配器 runtime 恒无此键 →
  legacy 行为零变化（共享执行器唯一改动点）。
- **story:resume()**：从游标重驱机器的恢复入口（同 start 返回形；无运行时 →
  not_waiting result；挂起中原样重发当前提示）。
- **推进重入门闩 story_reentry**：start/reply/resume 在同步命令桥回调/事务通知回调
  栈内再入 → fail("story_reentry")；跨会话互不误拦（弱键按会话）、只读查询允许、
  正常与错误路径同点复位。
- **危险栈内 save 明确拒绝**：事务窗口在途（提交/通知段）时桥 save_data →
  fail("save_in_transaction")——不导出无恢复标记的"已提交未越步"必坏档（旧口径
  "栈内导出可产但 restore 必拒"升级为导出面拒绝）。
- **存档不变量修订**：pending=nil 的 mid-advance 恢复态可入档；validate 按恢复标记
  严格校验（applied_command 只允许 true/缺省、与 pending 互斥、游标末端必须为命令步
  ——三坏形逐条 save_invalid）；原 pending.kind/prompt_id 重算/游标各分支坏档检查
  原样保留不削弱。桥存档节仍恒空（标记在 story 节）。

**三条路径的恢复语义（专项 tests/test_story_command_recovery.lua 留证）**：

| 路径 | 回执 | 恢复标记 | restore/resume 语义 |
|---|---|---|---|
| 业务 blocked（资源不足/条件门…） | committed=false | 无 | resume **重执行**（不悄悄跳过）——充值后恰扣一次；或回卷 pre-start 快照=明确取消 |
| 提交段内部错误（快照回滚） | committed=false | 无 | resume **重执行**——错误消除后恰一次 |
| 已提交但通知中断（首/中回调抛错） | committed=true, notified=false | applied_command=true | 档内资源=已提交态；resume **消费标记跳过**（恰一次），剧情继续 |

**例外界面与能力边界（如实记录）**：桥主体仍零 pcall（回执咨询 pcall 在 story 适配
端口且异常原值不改形）；事务通知已送达的外部副作用不回滚、不承诺崩溃时磁盘原子性；
无桥纯资源会话窗口内 save 不拒绝（无必坏档面）；in-session resume 沿用 in-session
executed_steps 预算计数（restore 后从 0 重计）。

## 4. 实际运行的命令与结果（全部本会话实跑）

| 命令 | 结果 |
|---|---|
| `python -I scripts/run_tests.py -q`（批前基线） | `TESTS-PASS 635 FAIL 0` |
| `python -I .zcode/run_smoke.py tests/test_story_resources.lua`（临时冒烟运行器，交付前已删除） | 20/20 [PASS]（调试期逐轮收敛） |
| `python -I scripts/run_tests.py -q`（接线后全套） | `TESTS-PASS 655 FAIL 0` |
| `python -I .zcode/verify_story_resources.py --selftest` | `SELFTEST-OK 负例名不误判 / 真实失败精确指认 / 历史635分段缺失缩水与本批专项缺席缩水指认 / 运行器异常指认`，退出码 0 |
| `python -I .zcode/verify_story_resources.py`（正式验收，公共入口恰一次） | `STORY-RESOURCES-PASS pass=655 fail=0 hist635_segments=40/40 hist_specials_pass=177 hist_specials_fail=0 story_resources_pass=20 story_resources_fail=0`，退出码 0 |

### 4.1 提交握手批（2026-11-22 剧情命令恢复批）实跑

| 命令 | 结果 |
|---|---|
| `python -I scripts/run_tests.py -q`（655 基线复核） | `TESTS-PASS 655 FAIL 0` |
| 内核改动后全套（未更新旧断言前） | `TESTS-PASS 650 FAIL 5`——恰为本批新行为涉及的 5 处旧断言（test_multi_story ⑥c pending 缺失、test_story_resources ①a/①b/⑤a/⑤b），无其他回归 |
| 定向冒烟（临时脚本，交付前已删除） | 提交握手五路径全 PASS（正常提交/通知中断恢复/blocked 恢复/窗口内 save 拒绝/重入拒绝） |
| `python -I .zcode/verify_story_command_recovery.py --selftest` | `SELFTEST-OK 负例名不误判 / 真实失败精确指认 / 历史655三段分段缺失缩水与本批专项缺席缩水指认 / 运行器异常指认`，退出码 0 |
| `python -I .zcode/verify_story_command_recovery.py`（正式验收，公共入口恰一次） | `STORY-COMMAND-RECOVERY-PASS pass=666 fail=0 hist655_segments=40/40 hist_specials_pass=177 hist_specials_fail=0 story_resources_pass=20 story_resources_fail=0 recovery_pass=11 recovery_fail=0`，退出码 0 |

verify 脚本失败路径（行首 [FAIL] 指认/缺段/缩水/运行器异常 → 非零退出）由 --selftest
合成输出回归覆盖（负例名不误判 + 注入真实失败行精确指认 + 异常指认）。

## 5. 未支持能力与登记缺口（不宣称全量覆盖；C# 迁移状态见既有交接，本批不涉及）

- **C# 对应性未核**：本批未直读 C# 源树；story/资源族既有合同冻结面未扩展——
  新增面（kit/wire/transact 命令/story_command_blocked）为本桥 Lua 侧设计，无 C# 参照
  对象，勿据此宣称迁移完成度。
- **story 预算耗尽/防御失败后的会话态**：runtime 保留（pending=nil），同 story 批既有
  语义；**提交握手批修订**：mid-advance 恢复态现可入档（无标记=未提交，恢复重执行），
  会话内 resume 沿用 in-session executed_steps 预算计数（restore 后从 0 重计），
  循环保护仍在（resume 再遇预算错误）。
- **命令 args 形状延迟校验**：story 命令桥仅 arity 装载校验（story 冻结面无 check 透传），
  rule/effect 形状错误在**执行期**经 rules/transact invalid_argument 显式拒绝（用例④c），
  非装载期。
- **命令内联 conditions 的未知定义语义**=rules 冻结面（min_items/min_balances 未声明
  → false → blocked condition_failed，不误报 unknown_*）；桥面"未知显式拒绝"探针语义
  只覆盖 when 谓词/变量通道（合同 §3/§4 边界）。
- **同一内容文档跨会话共享**：story 装载共享 args 原表（只读约定，桥与 rules/transact
  均不改写 plan）；宿主若在会话间改写内容文档属宿主责任——**提交握手批边界**：恢复
  标记与游标一致性依赖 restore 使用相同内容文档（标记校验按当时内容重建游标，内容
  漂移属既有宿主责任边界）。
- **通知段内 story 重入**（监听器内调 reply/start/resume）：**提交握手批已守卫**——
  story 推进门闩 fail("story_reentry")（跨会话互不误拦、只读允许）；资源变更与嵌套
  run 仍由 transact_reentry 门闩拦截。
- **事务通知外部副作用**：已送达通知引发的宿主外部副作用不回滚、不承诺崩溃时磁盘
  原子性（resources-contract §6 冻结口径，本批不变）。
- **无桥纯资源会话**：事务窗口内 save 不拒绝（拒绝面在 story_resources 桥；无 story
  runtime 即无必坏档面）。
- **restore 必须用新 kit**（kit 耗材语义，合同 §2）；宿主误用旧 kit → invalid_argument
  响亮失败（用例⑥b），无静默回退。

## 6. 专项覆盖映射（tests/test_story_resources.lua，20 用例）

| 用例 | 覆盖 |
|---|---|
| ①a/①b | 静态守卫：require 白名单恰二、story 五项不变、无动态执行通道、加载隔离（story 不加载 resources、桥不 require 资源族源文件、零 legacy） |
| ①c | 纯 story 隔离：仅 story.def 会话推进/存读、单节存档、桥不可达 |
| ②a/②b | wire/def 工厂形状（查询/效果两模式、伪 kit/模式不一致拒绝）、注册依赖面（缺依赖 unknown_capability、全序装配成功） |
| ③a | 谓词命中/未命中（pred+expr 双形式）、balance/count 严格 number 比较 |
| ③b | 未知定义显式拒绝：未知物品正/负向、未知币种谓词/变量、count_/balance_ 未知、裸名 EXPRT_VAR_UNKNOWN |
| ③c | when 只读（余额/库存/旗标零变化）、桥 handle 零写 API（方法面枚举） |
| ④a | 效果命令：消耗+奖励原子提交、事件序=提交序、payload 冻结形状、游标推进 |
| ④b | 复合规则：conditions 门先于 effects（过→执行；不过→story_command_blocked 携带 condition_failed、零态零事件） |
| ④c | 未知面：查询模式 transact/未知命令/未知谓词 → content_invalid；未知效果键执行期 invalid_argument |
| ⑤a | **资源不足 blocked 游标语义**：零态零事件、游标停留（busy/pending=nil）、重试 not_waiting；**提交握手批修订**：mid-advance 存档（无标记=未提交）可入档且 restore 后 resume 重执行零扣款（不悄悄跳过）、快照恢复+充值后恰扣一次 |
| ⑤b | **通知异常**：首回调见完整新态、原值冒泡、完整提交保留、不重放、门闩复位；**提交握手批修订**：栈内 save 明确拒绝（save_in_transaction）、恢复标记在位、resume 恰一次、快照回卷一致 |
| ⑤c | **提交失败回滚**：桩注入抛错/blocked 两形态 → 快照回滚无半态、原值冒泡、门闩复位 |
| ⑥a | **组合 E2E**：对白→选择→资源条件→消耗+奖励→对白→jump→完成；六节存档形状核验；恢复（新 kit）续玩不重放；completed/last_story_id/flags |
| ⑥b | 双会话隔离（余额/库存/事件互不串）、kit 耗材守卫（复用/restore 旧 kit → invalid_argument） |
| ⑦a/⑦b | branch 短路（死分支未知物品零求值）、预算截断（step_budget=3、零资源变化、会话完好） |
| ⑧a | 桥存档回调三面 + 未绑定 kit 响亮失败 |
| ⑨ | 回归终检：零 legacy 键、桥零新增事件（事件名集合 ⊆ 冻结并集） |

**提交握手批专项（tests/test_story_command_recovery.lua，11 用例）**：

| 用例 | 覆盖 |
|---|---|
| ① | 正常提交握手：回执三段生命周期（committed/notified）、事件序=提交序、游标推进、无恢复标记、def 校验 receipt 形状 |
| ② | blocked 恢复/明确取消路径：回执=未提交、零态零事件、充值后 resume 重执行恰一次、快照回卷=明确取消不静默跳过 |
| ③ | 内部错误回滚：提交段桩抛错原值冒泡、快照回滚无半态、回执=未提交无标记、restore+治愈桩后 resume 重执行恰一次 |
| ④ | 提交后首/中通知抛错：原值恒等传播（字符串/表）、状态完整、已送达外部副作用不回滚、resume 恰一次 |
| ⑤ | save→restore→继续剧情：恢复标记随档（pending=nil+applied_command）、restore+resume 跳过已提交命令恰一次、双恢复幂等、完成态干净 |
| ⑥ | 回调栈内 reply/start/resume 重入拒绝（story_reentry）：通知回调与命令桥栈内均拒、只读允许、无回执钩子命令不置标记（恢复=重执行） |
| ⑦ | 跨会话不误拦：A 推进栈内 B 全可用、回执按会话隔离、A 正常完成后自身可用 |
| ⑧ | 门闩异常复位：blocked/通知异常/重入/预算各路径后 grant 与 reply/resume 可用、窗口与门闩不残留 |
| ⑨ | 原 prompt/游标版本坏档检查保留（prompt_id 重算/kind 一致/游标各分支）+ 恢复标记坏形逐条（非 true/共存/末端非命令步）+ pending=nil 无标记恢复合法 |
| ⑩ | 危险栈内 save 明确拒绝：窗口内 save_in_transaction、窗口关闭后可存且记录形状正确（标记随档/桥节恒空）、无桥纯资源会话不受影响 |
| ⑪ | 机器标记消费单元：legacy 形状 runtime（无键）命令照常执行、有标记跳过且端口零调用、游标越过、标记消费清空 |

## 7. 后续集成者注意

- run_tests.lua 条目**只增不减**（本轮追加 test_story_resources.lua 及注释块于列表末尾；
  提交握手批追加 test_story_command_recovery.lua）；
  verify 脚本维护说明见其 docstring（后续批次调整清单/用例数需同步
  HIST_BASELINE_FILES/HIST_SPECIAL_FILES/THIS_ROUND_*，两段合计=历史 635；
  .zcode/verify_story_command_recovery.py 三段合计=历史 655 + 本批 11）。
- 桥合同已冻结于 .zcode/story-resources-contract.md（§A 提交握手修订 2026-11-22）；
  改动桥面（词表/错误码/kit 形状/receipt 钩子语义/恢复标记校验）需先改合同并同步专项。
- **提交握手接线点速查**：回执写入=transact.lua handle:run（按段 mark_*）+ txn_gate
  begin 清空；回执读取=story_resources 桥 receipt 钩子（入口 clear_receipt）；
  标记置位=story.lua exec_command 端口异常路径；标记消费=story_machine exec_step
  命令步；恢复入口=story.lua handle.resume；重入门闩=story.lua machine_call
  （advancing 弱键按会话）；save 拒绝=story_resources handle.save_data（txn_gate.active）。
