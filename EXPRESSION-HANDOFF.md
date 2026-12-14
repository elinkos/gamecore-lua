# EXPRESSION-HANDOFF.md -- 表达式库批交接（2026-11-22：A/B 接线 + 注入上下文端到端 + 最终验收）

## 1. 批次定位与交付范围

本批是"纯 Lua 5.1 表达式库"（合同 `.zcode/expression-contract.md`，冻结）的**最终集成
接线与验收批**。任务 A（parser）、任务 B（evaluator）、前序集成批（facade +
test_expr_integration.lua）此前已按各自 ask 交付且均未接线（合同 §2"接线归集成者"）；
本批收拢接线、补齐 ask 验收清单剩余项、落最终验收编排。合同文件零改动（09:45 后无写入，
§A/§B 交接段为前序批追加）。

本批（集成者）**独占五文件改动**：

| 文件 | 动作 |
|---|---|
| tests/run_tests.lua | 仅追加 4 行接线（§3），只增不减，旧条目零改动 |
| tests/test_expression_integration.lua | 新建：端到端 13 用例（§4 覆盖映射） |
| tests/test_expr_integration.lua | 唯一旧断言更新：NaN五恰界预期修正（§5，前序批新文件联调修复，非 458 基线内） |
| .zcode/verify_expression.py | 新建：最终验收编排（§6） |
| EXPRESSION-HANDOFF.md | 新建：本文件 |

**零改动**（mtime 核查，2026-11-22：全部早于本批首个写入 09:55）：kernel/ 现有文件
（content_loader.lua 11-21 19:24、story_predicates.lua 11-21 19:13、util.lua 11-19 07:07
——旧 `["pred",…]` 剧情格式与 REGISTRY 零触碰）、kernel/expr/parser.lua / evaluator.lua
（A/B 产物 09:42，本批不改其实现）、kernel/expr/init.lua（前序集成批产物 09:32）、
contract（09:45，本批未写）、tests/helpers.lua / lua_json.lua、458 基线 33 个测试文件
（全部 ≤08:56）、其余 .zcode/ 文件（含既有 verify_*.py）、legacy/GUI/adapters/examples/
build/artifacts、PLAN.md/README.md。无 git 仓，宿主可对上述文件 diff/mtime 复核。

## 2. 接线（tests/run_tests.lua 仅追加）

追加于 files 列表末尾（原 33 条目与注释逐字保留）：

1. `tests/test_expr_parser.lua`（任务 A 专项，合同 §2 顺序 A 最先）
2. `tests/test_expr_evaluator.lua`（任务 B 专项）
3. `tests/test_expr_integration.lua`（前序集成批端到端）
4. `tests/test_expression_integration.lua`（本批新增端到端，最后）

## 3. 本批新增端到端（tests/test_expression_integration.lua，13 用例）

定位：不重复 test_expr_integration.lua 已覆盖面（facade 三签名/求值语义/词法语法精选/
§8 三文件守卫/限制触发/NaN-Inf 拒绝），补齐 ask 验收清单剩余项：

| 组 | 用例 | 对应 ask 验收项 |
|---|---|---|
| 上下文一 | RPG 解谜变量条件：variables 函数形态（getter 按名查会话表，nil=未知）+ 谓词读会话，门条件 `(door_open or (has_key and torch_lit)) or (tries > 2)` 四路判定 + 代码串 `code == '7391'` | 至少两个注入上下文（RPG 解谜），纯 facade 注入 |
| 上下文一 | 短路使右侧解谜谓词零调用（and 左假 / or 左真，谓词计数=0、宿主状态零变更） | 短路右侧不调用 |
| 上下文二 | 经营余额条件：`can_afford` 谓词（算术在宿主侧——表达式无算术 §9.6）+ 余额序比较 + 谓词实参按序传入（串/数值/布尔） | 注入上下文（经营余额）；比较类型 |
| 上下文二 | `false and withdraw(999)` → 余额不变、账本零记录 | 短路右侧不调用（副作用零发生） |
| 副作用边界 | 失败求值中已执行谓词的副作用**保留**（`withdraw(200) and audited == true` → VAR_UNKNOWN 但扣款/记账不撤销）+ 全真路径按序对照 | 外部回调副作用不能回滚、边界明确（§5"谓词副作用属宿主，库不提供写通道"） |
| 隔离 | 同一 AST 两会话交错求值互不影响（B 宿主状态多轮演化不影响 A） | 会话上下文隔离 |
| 隔离 | 求值不写会话 env：会话表与 env.variables 深快照前后一致；getter 恰收到表达式变量名（不越面查询） | 会话上下文隔离；AST 重复求值无污染 |
| 无污染 | 同一 AST 经成功/失败（VAR_UNKNOWN、TYPE_MISMATCH）/异常（宿主 getter 抛错）路径多次求值后深快照（含 pos）逐字段一致；同 env 重复求值稳定；重解析深一致 | AST 重复求值无污染 |
| 恶意AST | 自引用环（unary/binary）→ EXPRT_LIMIT_EXCEEDED 深度有界终止（非挂起；预扫深度单调递增必达上限），含 max_depth=4 覆写 | 恶意 AST 防御 |
| 恶意AST | 根非表（string/number/nil）/ args 元素非节点 / 未知 kind / 未知 op → EXPRT_VALUE_INVALID | 恶意 AST 防御 |
| 恶意AST | pos 非法（非表/缺字段）仍产出合法 location（宽容缺省 1/1/0，source 取 options.source） | 恶意 AST 防御 |
| 绑定 | 本文件 require 白名单自扫（恰 2 处：tests.helpers + kernel.expr；去注释/字符串后无资源/legacy 模块名；单遍扫描器：注释/串内提及不误报、动态/拼接参数判越权） | 不直接 require 资源模块硬绑定 |
| 绑定 | kernel/expr 三文件 require 复扫仅白名单（kernel.util + 两兄弟模块，§8 同准则） | 不做任意 Lua 执行（依赖面复认） |

所有错误用例同时核对 code 与 location.source/line/col/offset（合同 §7 末行）。绑定组
扫描器与 test_expr_integration.lua §8 守卫同准则（词边界 require + 括号形态兼容 +
非字面量参数判越权），以支持本文件独立运行。

## 4. C# 语法覆盖与未覆盖（交接注明；本会话一手对证）

**已覆盖（全集，无遗漏）**——`iml/src/StoryDsl.Runtime/StoryCompiler.cs:359-369` 一手
复读确证二元算子全集 `and/or/==/!=/>/>=/</<=`（arity 3）、:358 `not`（arity 2）、
:357 前 `pred`（arity≥2）、var（arity 2）；本库八符号+not/var/pred 全部实现并有测试：

| C# 结构 | C# 位置 | 本库 | 测试锚点 |
|---|---|---|---|
| var（变量引用） | StoryCompiler.cs:328-335 | var 节点，未知→EXPRT_VAR_UNKNOWN | parser 专测 + eval 专测 |
| pred（谓词调用） | :342-357 | call 节点，恒布尔 | evaluator 专测（恒布尔/arity/实参按序） |
| not | :358-361 | unary not，操作数须 boolean | 双侧专测 |
| and/or | :362-366 | binary，短路且先校左型 | StoryRunner.cs:237-238 一手对证；短路步数计测（右节点访问数=0 双证） |
| ==/!= | :362-366 | binary，跨型抛 | StoryRunner.cs:253-256 一手对证（Equal Kind 不符即 throw）；跨型五例 |
| > >= < <= | :362-366 | binary，仅 number | StoryRunner.cs:265-268 一手对证（Number() 否则 throw）；序比较四例 |
| 字面量 string/bool/number | ReadLiteral :519-526 | literal 节点 | parser 专测（转义/数字形状全集） |
| 顶层须 boolean | StoryRunner.cs:180 | EXPRT_TYPE_MISMATCH | 双侧专测 |

**未覆盖 / 明示差异（合同 §1/§9 冻结取舍，非遗漏）**：

1. **算术**：C# 全集本就无算术（:359-369 完整清单，本会话一手复读确证）——本库零纳入，
   `1 + 1` → EXPRT_LEX_INVALID（专测锁定）；负号属数字字面量词法。
2. **优先级/比较不结合**：C# 输入是显式 JSON 树、无优先级概念；文本层文法（or < and <
   not、同级左结合、`a<b<c` 拒）为新增冻结选择（§3），C# 无对应物可对齐。
3. **pred 参数编译期限制**：C# 编译期 valueOnly 限 literal|var（:337-341）；本库为
   **运行时层**，实参全表达式（§9.5 明示超集）；剧情 JSON 编译期限制仍在
   content_loader（旧 `["pred",…]` 格式不迁移不重写）。
4. **MaxNodes**：C# 默认 100_000（StorySchema.cs:68）；本库 256 为新增保守值，合同
   §9.8 明示不宣称对齐（MaxDepth 64 对齐 StorySchema.cs:67）。
5. **NaN 自等角**：C# `double.Equals(NaN,NaN)==true`；本库求值前与每步拒绝 NaN/Inf
   （含死分支字面量），该角落不可达（§6）。
6. **字符串序比较**：两侧一致不支持（C# :265-268 仅 Number）；本库跨型 == 抛错与 C#
   Equal 同为抛异常而非 false。

## 5. 旧断言更新记录（唯一行为变化用例）

- **tests/test_expr_integration.lua "NaN五：有限小数正常通过（边界对照组）"**：原断言
  `gold=0.5 时 gold > 0.5 == true`（"恰界有限数放行"）。联调首跑（接线后
  `python -I scripts/run_tests.py`）暴露为**新测试 bug**：`>` 恰界语义应为假，求值器
  行为正确（任务 B 独立专测 22 例含边界全过、458 基线不受影响）。修正为两侧断言：
  `gold=0.6 → true`（有限小数不误拒）+ `gold=0.5 → falsy`（恰界 > 为假）。用例数不变，
  修正前后均核对不抛 EXPRT_VALUE_INVALID（对照组原意）。属本批 ask 允许的
  "新测试必要修复"；非 458 基线内断言，无旧基线断言弱化。

## 6. 实跑结果（2026-11-22，全部本会话实跑，非预写）

| 检查 | 命令 | 结果 |
|---|---|---|
| 接线前基线 | `python -I scripts/run_tests.py` | `TESTS-PASS 458 FAIL 0` |
| 本批新文件独立运行 | lupa.lua51 dofile（绝对路径，同 run_tests.py 宿主适配） | `TESTS-EXPR-CONTEXTS PASS 13 FAIL 0`，退出码 0 |
| 接线后全量 | `python -I scripts/run_tests.py` | `TESTS-PASS 571 FAIL 0`（分段实测：parser 28 / evaluator 22 / integration 50 / contexts 13；非表达式合计恰 458） |
| 验收编排自检 | `python -I .zcode/verify_expression.py --selftest` | `SELFTEST-OK`（负例名不误判/真实失败行首精确指认/基线缺失缩水与加载失败指认/专项缺席缩水与运行器异常指认） |
| 正式验收（公共入口恰一次） | `python -I .zcode/verify_expression.py` | `EXPRESSION-PASS pass=571 fail=0 baseline_min=458 baseline_segments=33/33 specials=4/4 specials_pass=113 specials_fail=0`，退出码 0 |

注：test_expr_integration.lua 分段实测 50 用例 = 48 个 H.test 调用点 + §8 文件守卫按
3 文件循环执行（+2），与交接"48 用例"（调用点口径）一致。verify 编排失败识别为行首
锚定 `^\s*\[FAIL\]`（不用裸子串，防成功负例名误伤）；异常退出或专项缺席 → 非零退出码。

## 7. 边界与取舍（本批新增部分）

1. **副作用边界（ask：外部回调副作用不能回滚）**：库无写通道无回滚（合同 §5）。求值
   中途失败时已执行谓词的宿主副作用保留——回滚/补偿是宿主事务职责（如 resources 批
   独立机制），不属本库；本批用"失败求值 + 副作用保留 + 全真对照"锁定该边界。
2. **恶意 AST 环**：§4 冻结 AST 由 parser 产出必为无环树；外部恶意构造的自引用环经
   evaluator 预扫深度单调递增，有界终止于 EXPRT_LIMIT_EXCEEDED（默认 64 或覆写值），
   不会挂起——本批专测锁定。
3. **pos 宽容**：求值器对节点 pos 缺省宽容（缺字段/非表 → location 1/1/0）；缺 pos 的
   形状合法 AST 可求值。§4 冻结形状（五 kind/字段集）由预扫强校验（未知 kind/op、
   args 非节点、根非表 → EXPRT_VALUE_INVALID）。
4. **注入上下文不硬绑定**：两上下文 env 均由纯表/纯函数构造，getter 恰收到表达式
   变量名；本文件 require 白名单自扫（恰 tests.helpers + kernel.expr）+ 去注释/字符串
   后无 kernel.resources/kernel.multi/content_loader/story_predicates/kernel.init
   模块名——资源/游戏桥接应走 kernel/multi/game.lua 能力注入点（:208-223，合同 §1），
   本库不感知宿主。

---

# §8 预扫预算批交接（2026-11-22 第二轮；与历史 571 明确区分）

**与历史 571 的边界**：§1-§7 记录的是表达式库批（历史 571 = 458 基线 + 表达式库批
113 项，`TESTS-PASS 571 FAIL 0`）——该轮冻结不动。本节（§8）是其后**独立缺陷修复轮**
（scan_ast DAG 安全重写），只增不减：历史 571 分段保留（验收 `hist571_segments=37/37`，
四个表达式专项分段实测恰 28/22/50/13），历史用例零改动、零削弱。

## 8.1 缺陷与证据（修复前实探，本会话实跑）

`kernel/expr/evaluator.lua` 旧 `scan_ast`（§B 版）按"根→叶路径"逐条枚举子树（显式栈
无 visited 集）：共享子树 DAG 被按路径重复枚举，K 层菱形共享（`n_k = and(n_{k-1},n_{k-1})`
同一表引用）产生 2^K 条路径；且预扫不受 max_eval_steps 约束。lupa Lua 5.1 实探
（`max_eval_steps=1` 下）：

| 构造 | 节点数 | 路径数 | 耗时 |
|---|---|---|---|
| 菱形 d=20 | 21 | 2^20≈105 万 | 1.030s |
| 菱形 d=22 | 23 | 2^22≈419 万 | 4.061s（每 +2 层 ≈3.94 倍，指数确认） |

按此外推缺省深度 64 量级为 2^64（挂起）——巨大 DAG 挂起复现按 ask 不运行（小构造
+ 外推即可定证指数；验收以计数证明，不用超时/微基准作断言）。

## 8.2 修法（本轮独占改动）

| 文件 | 动作 |
|---|---|
| kernel/expr/evaluator.lua | scan_ast 重写（§8.3）+ parse_options 增 max_scan_steps；其余求值路径零改动 |
| tests/test_expr_scan_budget.lua | 新建：本轮独占专项 16 用例（§8.4） |
| tests/run_tests.lua | 仅追加 1 条接线 + 注释块（原条目逐字保留） |
| .zcode/verify_expr_scan_budget.py | 新建：本轮验收编排（§8.5） |
| .zcode/expression-contract.md | 追加 §C 修订记录（§5 options 增量 + §6"求值前"细化） |
| EXPRESSION-HANDOFF.md | 追加本节 §8 |

**零改动核验（mtime，2026-11-22）**：kernel/expr/parser.lua（09:42 A/B 原值）、
kernel/expr/init.lua（09:32 前序集成批原值）——max_scan_steps 经 facade 透传零改动
（parser 未知 options 键忽略，§A 取舍 6）；kernel 其余文件、legacy/GUI/adapters、
历史 38 个测试文件全部未触。evaluate 侧 max_nodes 仍只做形状校验（§B 取舍 1 保持），
仅参与 max_scan_steps 缺省量级推导。

## 8.3 scan_ast 重写要点（实现取舍记录）

1. **唯一节点记忆化**：显式栈 + 灰/黑双色侧表（`state`/`f`），每唯一节点访问一次、
   收尾一次；局部校验（形状/字段/有限字面量）为节点自身属性、与到达路径无关，
   记忆化不丢任何校验；死分支节点同样覆盖。记账全用侧表，**不改写 AST 节点**
   （历史"重复求值无污染"用例保持绿）。
2. **路径环检测**：子边回指当前 DFS 路径中节点（灰）→ 环 → `EXPRT_LIMIT_EXCEEDED`
   （沿历史批次恶意 AST 交接 §7.2 锁定口径；五种环形态专测锁定，环在预扫即拒、
   谓词零调用）。
3. **精确最大路径深度**：后序 f[n]=1+max(f[子])（父帧累计最大子值），共享节点按
   **最深到达路径**计量——不因共享跳过更深路径校验；f(root)>max_depth 时沿最大 f
   子链回走定位深度恰为 max_depth+1 的节点（与旧实现链形 AST 的报错位置/"实际"值
   一致，历史深度边界用例 63 过/65 拒零改动通过）。
4. **重复帧贡献修复（实现期发现）**：同父多条边指向同一未访问子节点（菱形/跨父
   重复引用）时子节点被压入多个栈帧；子树仅由首个出栈帧处理一次，其余帧弹出时
   向各自父帧并入已定 f 值——保证每条 (父,子) 边恰一次贡献。否则跨父重复引用下
   先完成父的 best 漏掉子树贡献、f 偏小、漏报深路径越限（⑧用例锁定：共享 X 浅
   引用 + 深 58 层引用，max_depth=62 必拒"实际 63"）。
5. **独立预扫预算 max_scan_steps**（新可选 options 键，§C 修订 1）：计费单位 =
   节点首次访问 +1 / 子边检视 +1 / 收尾计深 +1 / 深度回走子边 +1；全部循环按计费
   单位推进，任一单位越限 → `EXPRT_LIMIT_EXCEEDED`（"预扫工作量超限：预期 ≤N，
   实际 M"）。缺省 4096；显式 max_nodes 时缺省放大 4×max_nodes+8；显式
   max_scan_steps 优先；覆写必须正整数。**求值语义零改动**：eval_node 按实际访问
   计步、短路右子树零访问、宿主回调（variables/predicates 函数）结果不缓存——
   ⑫用例锁定共享 call 两次访问谓词调用两次、共享 var getter 两次。
6. 错误优先序变化（记录）：形状错误按遍历先到先报；深度越限在完整计量后统一判定
   （f 需后序完成）。历史用例无"形状错 + 超深"复合输入，零冲突。

## 8.4 本轮专项（tests/test_expr_scan_budget.lua，16 用例）

工作上界证明法：预扫计费 W = 2U+E（成功路径；U=唯一节点数、E=子边数，常规树
W=3U-1），对每个构造断言 max_scan_steps=W 恰过 / =W-1 恰拒 → 预扫计费**实测恰为
线性于唯一结构规模**，与路径数 2^K 无关（精确计数证明；os.clock 仅 <1s 软界佐证，
硬界是计费恰界）。覆盖映射：

| 用例 | 对应 ask 项 |
|---|---|
| ②③ 单节点 W=2、3 节点树 W=8 恰界 | 恰预算 |
| ④ 菱形 k=20：低=10 拒 / W=82 过 / W-1=81 拒 / 缺省放行 + 求值恰 21 步 | 低/恰/求值预算 |
| ⑤ 菱形 k=30（2^30 路径）毫秒级 false | 深共享 DAG 快速有界 |
| ⑥ max_eval_steps=1：预扫放行、求值第 2 步拦下（两预算分工锁定） | 求值预算/缺陷原话 |
| ⑦ 环五形态 + max_depth=4 覆写、谓词零调用 | 环 |
| ⑧ 共享 X 浅+深引用 f=63（62 拒/63 过）+ 同父双引用 f=5 | 重复节点不同深度 |
| ⑨ 共享 NaN/Inf 死分支 → VALUE_INVALID（location=共享节点 pos） | 死分支非法字面量 |
| ⑩ call 5000 实参：缺省第 4097 单位拒 / 显式 15002 放行传全参 / 求值恰 5001 | 巨大数组/超宽 |
| ⑪ 共享合法节点夹非节点表 → call.args[2] 形状错 | 畸形 args |
| ⑫ 共享 call 谓词两次调用、共享 var getter 两次（步数 3/2/1 恰界） | 宿主回调不缓存 |
| ⑬ max_scan_steps 0/-1/1.5/"x" → VALUE_INVALID | options 形状 |
| ⑭ 2047 节点树：缺省拒 / max_nodes 放大放行 / 显式 6140 恰界 | max_nodes 缺省放大 |
| ⑮ facade 语义不变 + 255 节点近上限 + 解析树手工共享节点求值如常 | 正常 parse 树兼容 |
| ⑯ 共享 DAG 每唯一节点键集快照两次求值前后一致 | AST 无污染 |
| ① evaluator.lua 四标识原文自查 | §8 自足守卫 |

## 8.5 实跑结果（2026-11-22，全部本会话实跑，非预写）

| 检查 | 命令 | 结果 |
|---|---|---|
| 修复前缺陷探针 | lupa dofile 菱形 d=20/d=22（max_eval_steps=1） | 1.030s / 4.061s（指数确认） |
| 修复后同探针 | 同上 d=20/d=24 | 0.000s / 0.000s（LIMIT 有界终止） |
| 历史四专项独立回归（改动前） | lupa dofile 各文件 | 28/22/50/13 全绿（合计 113） |
| 历史四专项独立回归（改动后） | 同上 | 28/22/50/13 全绿（零改动零削弱） |
| 本轮专项独立运行 | lupa dofile test_expr_scan_budget.lua | `TESTS-EXPR-SCAN-BUDGET PASS 16 FAIL 0`，退出码 0 |
| 验收编排自检 | `python -I .zcode/verify_expr_scan_budget.py --selftest` | `SELFTEST-OK`（负例名不误判/真实失败精确指认/历史571分段缺失缩水与本批专项缺席缩水指认/运行器异常指认） |
| 正式验收（公共入口恰一次） | `python -I .zcode/verify_expr_scan_budget.py` | `EXPR-SCAN-BUDGET-PASS pass=587 fail=0 hist571_segments=37/37 hist_specials_pass=113 hist_specials_fail=0 scan_budget_pass=16 scan_budget_fail=0`，退出码 0 |
| §8 禁用标识复核 | grep -e loadstring -e 'load(' -e dofile -e require evaluator.lua | 零命中 |

587 = 历史 571（458 基线 33 分段 + 表达式库批 113）+ 本轮 16，只增不减。§10.2 的
`python -I scripts/run_tests.py` 口径与验收脚本同宿主适配（lupa.lua51 + io.write
重定向 + package.path），本轮验收已含全套；后续编排复跑沿用验收脚本即可。
