# RESOURCE-EXPRESSION-HANDOFF.md -- 可选资源表达式桥接批交接（2026-11-22：expression 能力 + 专项 + 接线 + 验收）

## 1. 批次定位与交付范围

本批在 587 测试全绿基线上新增**可选**资源表达式桥接：把 kernel/expr 纯表达式库（冻结合同
.zcode/expression-contract.md）接到资源能力族 wallet/inventory 上，对外提供 check/preview/apply
式规则接口——条件文本用 expr 解析与求值，效果**全权委托**已有 rules/transact，桥本身零资源
存储、零事务、零 pcall。按 ask **独占四新增文件 + 一追加接线**：

| 文件 | 动作 |
|---|---|
| kernel/multi/resources/expression.lua | 新建：桥接能力（显式注册、依赖注入、只读词表、预算透传、存档节最小化） |
| tests/test_resource_expression.lua | 新建：专项 19 用例（覆盖映射见文件头） |
| tests/run_tests.lua | 仅追加专项条目 + 注释块（files 列表末尾，只增不减） |
| RESOURCE-EXPRESSION-HANDOFF.md | 新建：本文件 |
| .zcode/verify_resource_expression.py | 新建：验收编排（公共入口恰运行一次） |

**零改动**（mtime 核查 2026-11-22 11:05 前后）：kernel/expr 三文件（init 09:32 / parser 09:42 /
evaluator 10:26，均为本批之前的表达式批产物）、资源族其余五文件（wallet/txn_gate 06:25、
inventory 08:09、transact 08:40、rules 08:43）、multi 底座四文件（capability 05:12、
game 05:13、save_sections 05:14、session_state 11-21）、kernel/util.lua、tests/helpers.lua、
tests/lua_json.lua、其余全部既有测试、legacy 十模块、GUI/adapters/examples/build/artifacts、
PLAN.md/README.md、.zcode/ 其余文件（含既有 verify_*.py）。无 git 仓，宿主如有基线可对上述
文件 diff/mtime 复核。桥接对 wallet/inventory/rules/transact/expr 只做黑盒调用。

## 2. 小型契约（全部冻结；实现见 expression.lua 头注，此处列可依赖面）

- **显式注册**：通用入口 multi.new_game/restore 不默认注册本能力；不出现在 capabilities
  数组即完全不可见（game:capability("expression") → unknown_capability，用例②）。
- **依赖注入**：运行期只经 ctx.capability 取 handle；模块 require 白名单恰三项
  （kernel.util / kernel.multi.session_state / kernel.expr——ask 明示的唯一跨族链接，
  静态守卫用例⑱），不 require wallet/inventory/rules/transact 源文件，零 legacy。
- **工厂配置 requires**（接口简单、依赖明确）：
  - `expression.def()` → requires={inventory,wallet}，**纯查询桥**（缺省）；
  - `expression.def{effects=true}` → requires={inventory,wallet,rules}，效果通道开启，
    注册期先行校验兜底（rules 未先注册 → unknown_capability，用例③）；
  - 其它键/非表 → invalid_argument。
- **词表（冻结，零专名；币种/物品集合由宿主 content 声明）**：
  - 变量（number 通道）：`count_<item_id>`、`balance_<currency>`；其余名 → EXPRT_VAR_UNKNOWN；
  - 谓词（boolean 通道）：`has(item_id, count≥1)`、`not_have(item_id)`（"0 个为不持有"）、
    `can_spend(currency, amount≥0)`；arity 冻结 2/1/2（不符 → EXPRT_ARITY）；
  - 类型通道分离：数量/余额走变量（number），持有/充足走谓词（严格 boolean，恒由冻结查询
    返回）；数字不当谓词、谓词冒充数量均 EXPRT_TYPE_MISMATCH（用例④）。
- **声明性探针（本桥统一语义，显式偏离）**：桥词表对未声明 id 一律响亮拒绝
  （unknown_item / unknown_currency 原值冒泡），正/负向皆然——`not has("未知",1)` 绝不静默
  为 true（用例⑥）。对齐 rules not_have_items 负向门冻结哲学与 expr 未知变量哲学；
  **偏离只在桥接层**，wallet/inventory 原语冻结的宽松查询语义（未知 → 0/false）零改动。
- **判定次序**：rule 形状（未知键/condition 非空串）→ 条件求值（expr 错误原样冒泡）→
  false → blocked condition_failed（此刻 effects 未被触达，连形状校验都不发生，零状态零
  事件，用例⑫）→ true 才委托 `rules:preview/:apply({effects=plan})`。
- **预算透传**：check/preview/apply 的 opts 原样转发 expr（max_source_length/max_depth/
  max_nodes/max_eval_steps/max_scan_steps）；缺省即 expr 冻结保守默认（4096/64/256/1024/
  4096），本桥不放宽；source 缺省 "expression"（错误 location 可归属），宿主显式 source
  原样透传（用例⑧⑨）。
- **禁动态 Lua 执行**：桥文件无 loadstring/load/dofile（静态守卫用例⑱）；条件文本只吃
  expr 冻结文法（无算术、比较不结合），非代码注入面。
- **无状态无缓存**：模块级零可变状态；条件每次现解析（无 AST 缓存）、env 每次现建（无
  跨调用/跨会话共享表）；同文本跨会话/重复求值无污染（用例⑪）。
- **存档**：桥无状态 → 节 "expression" 恒 {version=1,data={}}；坏节（data 非表/非空/
  版本不符/缺节）→ save_invalid，消息点名 expression（用例⑰）。
- **调用约定**：冒号/点号均归一（家族 wallet.lua:137-149 先例）。

## 3. 实际支持（全部有测试实证）

- `handle:check(cond_text[, opts])` → 严格 boolean 纯查询（零状态零事件、可重入、不触达
  效果通道）。
- `handle:preview(rule[, opts])` → 条件门 + 透传 rules:preview（feasible/blocked 同码）。
- `handle:apply(rule[, opts])` → 条件门 + 透传 rules:apply（其内部 transact:run 三段：
  预检→提交→通知）。通知监听器异常/提交段错误/transact_reentry **原始值经桥原样冒泡**
  （桥无 pcall）；通知异常不回滚已提交状态、门闩复位由 txn_gate 承担（用例⑮）。
- rule 形状 = { condition=非空字符串, effects=表(校验归 rules/transact，桥零重复) }。
- 端到端：经营（balance 门→扣款得产权→save/restore→门关→再赚→数量门→再存读继续，桥接
  节最小化，用例⑬）与解谜（has+not_have 门→消耗钥匙开门→领赏→存读门关→继续；未声明效果
  委托预检 unknown_item 零改动，用例⑭）。
- 短路查询零多余调用（计数桩实证：and 左假/or 左真右子树零探针零查询；非短路恰"探针 1+
  查询 1"次，用例⑩）。
- 写 API 在表达式面不可达：grant/spend/add/remove → EXPRT_PRED_UNKNOWN，零副作用（用例⑤）。

## 4. 缺口与显式偏离（本批不做的，如实登记）

- **变量命名限制**：变量名即 expr 标识符（[A-Za-z_][A-Za-z0-9_]*），故 `count_`/`balance_`
  后缀只能引用标识符安全字符的 id；含其它字符的 id 请走谓词字符串实参通道
  `has("id")`/`can_spend("cur",n)`（"-" 等 id 在变量通道不可引用）。
- **无字符串变量通道**：变量只有 number（数量/余额）；字符串仅以字面量作谓词实参。
- **无算术**：expr 冻结文法无 + -（C# StoryCompiler.cs:359-369 同集）；"余额+奖励≥X"类
  复合量词须拆条件或走变更后复查。
- **无"首个失败子条件"定位**：expr 短路语义不报告哪个子条件失败；condition_failed 消息
  回带条件全文可归属，但不定位子句（如需定位，宿主可拆分多条件文本逐条 check）。
- **效果通道只委托 rules**：不暴露 transact 直连（rules:apply({effects}) 与 transact:run
  等价且已带条件门）；无自定义效果词表。
- **探针成本**：币种声明性探针经 wallet:balances_view()（深拷贝）实现——每个币种引用一次
  深拷贝；按 ask"缓存若无必要不做"，本桥不做任何缓存；高频大量币种引用的场景成本线性
  可观（后续如需可加显式按会话声明集快照，须另立契约）。
- **桥接面未知 id 拒绝 ≠ 原语宽松语义**：见 §2 声明性探针；宿主若需要"未知当 0"的报表式
  查询请直接用 wallet/inventory 原语，不走桥。
- **C# 对齐面（不宣称完成全部 C# 能力）**：本桥是 Lua 侧能力；只对齐 expression-contract
  冻结的 C# 语法子集（var/pred/not/and/or/==/!=/>/>=/</<=）与 RequireBoolean 严格三型
  语义。C# 侧 StoryRunner/StoryCompiler 的剧情条件编译管线、InventoryCurrencyPredicates
  的宿主 predicate 全集、以及任何 C# 宿主 UI/存档适配均**不在本批范围、未实现、未宣称**；
  负向门对未知定义的行为与 C# NotHaveItem（未知静默 true）显式偏离，沿用 rules.lua 已
  登记的决策（未知不静默满足负向门）。

## 5. 默认权限（缺省即安全面）

- 未显式注册 → 能力不存在；效果通道缺省关闭（`def()` 纯查询）→ apply/preview 响亮
  fail unknown_capability，不隐式解析 rules。
- 表达式上下文只读：env 只含词表变量/谓词/arity，无 handle 引用、无写 API、无动态执行
  通道；桥自身唯一"变更"路径是 effects 委托链（需 effects=true 显式开启 + rules 已注册）。
- 预算保守缺省（expr 冻结值），超限 EXPRT_LIMIT_EXCEEDED；未知变量/谓词/未知 id/类型错
  全部显式拒绝，无静默放行路径（负向含 not 组合）。
- 存档节恒空表；坏节拒绝（缺节/坏版本/坏 data → save_invalid）。

## 6. 后续剧情桥接建议（未实现，留给后续批次）

- 剧情系统若要消费本桥：推荐把同一词表经 ctx.capability("expression") 注入剧情条件求值
  （story_engine/story_predicates 侧另立装配点），**继续走 expr 冻结文法 + content_loader
  编译期限制，不引入动态 Lua**；本桥已保证的只读/声明性探针/预算语义可直接复用。
- 剧情高频调用注意：桥每次现解析（无缓存），若剧情条件循环调用同一文本，可由**调用方**
  显式做"文本→AST"缓存（expr.parse 一次 + evaluate 多次），但须按会话持有、不跨会话共享
  AST——本桥不提供、不代管（ask：缓存若无必要不做）。
- 剧情存档如需引用条件文本，建议文本归 content（不进存档节）；桥存档节保持恒空，坏节
  拒绝语义不变。

## 7. 验收记录（本会话实跑）

- 专项定向：`python -I .tmp-expr-bridge/run_one.py tests/test_resource_expression.lua`
  → TESTS-RESOURCE-EXPRESSION PASS 19 FAIL 0（19/19）。
- 验收编排：`python -I .zcode/verify_resource_expression.py`（公共入口 tests/run_tests.lua
  恰一次）→ 606 通过 / 0 失败；458 基线 33/33 分段在场无加载失败；表达式库批 4 专项
  28/22/50/13（=113）全过；预扫预算专项 16 过；本批专项 19 过 0 失败；
  **RESOURCE-EXPRESSION-PASS pass=606 fail=0 hist587_segments=38/38
  hist_specials_pass=113 hist_specials_fail=0 expression_bridge_pass=19
  expression_bridge_fail=0**，退出码 0（587 基线只增不减，+19=606）。
- 自检：`python -I .zcode/verify_resource_expression.py --selftest` → SELFTEST-OK
  （负例名不误判 / 真实行首 [FAIL] 精确指认 / 历史 587 分段缺失缩水与本批专项缺席缩水
  指认 / 运行器异常指认）。
- 完整套件编排级复跑归编排方；上述为本批 ask 范围内的实跑记录。
