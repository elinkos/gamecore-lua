# RESOURCE-RULES-HANDOFF.md -- 资源规则集成批交接（2026-11-22 第三批：接线 + 集成端到端 + 验收编排）

## 1. 批次定位与交付范围

本批是资源规则能力（kernel/multi/resources/rules.lua，合同 .zcode/resource-rules-contract.md
2026-11-22）的**集成接线与验收批**。前两批各自留下未接线的独占专项：

- 边界补齐批（RESOURCES-HANDOFF.md §5）：tests/test_inventory_bounds.lua（8 用例，当时按
  ask 限定"不改公共入口"，仅独立定向运行）；
- 资源规则批（resource-rules-contract.md §4）：tests/test_resource_rules.lua（27 用例，合同
  原文"不接入 run_tests.lua，接线归集成者"）。

本批按 ask 完成四件事，**独占四文件改动**：

| 文件 | 动作 |
|---|---|
| tests/run_tests.lua | 仅追加三行接线（两专项 + 本批集成端到端，见 §2），只增不减，其余零改动 |
| tests/test_resource_rules_integration.lua | 新建：无RPG宿主集成端到端 9 用例（§3 覆盖映射） |
| .zcode/verify_resource_rules.py | 新建：最终验收编排（§4） |
| RESOURCE-RULES-HANDOFF.md | 新建：本文件 |

**零改动**（mtime 核查，2026-11-22 08:31：kernel/ 全部文件时间戳 ≤ 08:15，均为前两批产物）：
kernel/ 全部（含 multi 底座四文件 game/capability/save_sections/session_state 与
resources 族 wallet/inventory/transact/txn_gate/rules）、tests/helpers.lua、tests/lua_json.lua、
两专项测试文件本体、其余全部既有测试、legacy 十模块、GUI/adapters/examples/build/artifacts、
PLAN.md/README.md、.zcode/ 其余文件（含两份既有合同与 verify_resources*.py）。
无 git 仓，宿主如有基线可对上述文件 diff 复核。

## 2. run_tests.lua 接线（追加段，tests/run_tests.lua:75-84，三条目在 :82-84）

files 列表末尾追加三条（顺序：两专项在前，集成端到端最后，沿"集成端到端最后"惯例）：

```lua
"tests/test_inventory_bounds.lua",
"tests/test_resource_rules.lua",
"tests/test_resource_rules_integration.lua",
```

即 27 文件（375 基线）→ 30 文件。前两批专项文件本体零改动（其文件头"不接入 run_tests.lua /
独立运行"注释指当时 ask 约束，本批接线不改其内容与断言）。

## 3. 集成端到端覆盖映射（tests/test_resource_rules_integration.lua，9 用例）

真实公共 multi API（真实 def/content/on_event/save/restore，无桩）；词表零专名零 RPG 语义
（coin/ore/part/free/capped 为宿主 content 声明名）；不 require 其他测试文件；纯内存驱动。

| ask 覆盖项 | 用例 |
|---|---|
| 无RPG宿主闭环：条件→交易→存读→继续规则→再存读再继续 | ① 三会话闭环（restore content 初始余额故意给 999 证"以档为准"；rules 节 {version=1,data={}}；门关 condition_failed） |
| 失败无副作用 | ② 条件失败+insufficient_wallet/unknown_currency/unknown_item/stack_limit/wallet_overflow+形状违规逐类 → 零状态零事件，随后 apply 与直接变更即时可用（门闩复位） |
| 通知异常完整提交 | ③ 首监听器抛错原值冒泡（string 原值非 result 形状）、状态完整提交（R3 原子语义）、**异常后 save 的档经 restore 即已提交态**（跨存读持久）、原会话与恢复会话门闩均复位 |
| 规则/数量 | ④ rule 形状 invalid_argument 全分支、effects 数量形状（-1/0.5/0）、conditions 阈值边界（min_items≥1/min_balances≥0）、大数阈值不误判（MAX_SAFE 严格 false/true） |
| 未知定义 | ⑤ 条件查询未声明 → 严格 false 字面量（type boolean 断言）；rule 条件门未声明 → condition_failed 消息含键；效果未声明 → blocked 三码透传零改动零事件 |
| 缺依赖 | ⑥ 注册期 unknown_capability 三分支（仅 rules/缺 transact/rules 先于依赖）+ **restore 同面** + 四能力齐备对照 |
| 库存安全上限 | ⑦ 经 rules grant_items 无上限物品恰 2^53-1 executed（applied 形状冻结、大数阈值 true）、越上限 blocked inventory_overflow 零改动、恰堆叠上限封顶 stack_limit |
| 坏档拒绝 | ⑧ rules 节非空 data / inventory count 越 2^53-1（消息含 count 与范围）/ 超已知 stack_limit（超堆叠与范围两类消息可区分）三路 save_invalid；坏档尝试后好档（深拷贝隔离）仍恢复为已提交态 |
| 全程 legacy 十模块零加载 | ⑨ 文件末收尾断言（覆盖全部用例生命周期） |

## 4. 验收编排与实跑结果（.zcode/verify_resource_rules.py）

结构对齐 .zcode/verify_resources_atomic.py（同一宿主适配：lupa.lua51 + io.write 重定向 +
package.path；解析器与合成输出 --selftest 回归同款）。要点：

- 公共入口 tests/run_tests.lua **每次调用恰运行一次**（不重试不并行）；`python -I` 隔离模式，
  复用现有 tools/lupa-lua51，不安装任何东西；
- 检查六项：运行器正常结束；FAIL==0；PASS≥**375**（本批接线前基线：27 文件，2026-11-22 R3
  原子批验收实跑 TESTS-PASS 375 FAIL 0，.zcode/resources-atomic-stdout.log:427）；375 基线
  27 分段全在场且段内无真实加载失败标记；三个专项分段实际执行且 [PASS]≥1、段内 [FAIL]==0
  （只加载没跑也算失败）；输出无任何行首 "[FAIL]"；
- 失败识别为**行首锚定正则 `^\s*\[FAIL\]`**：helpers.lua:19/22 通过/失败行与运行器加载失败
  行皆行首锚定，成功用例名内含 "[FAIL]"/"加载失败" 字样的负例名不构成匹配（--selftest 含
  "未知 effect 类型加载失败"、"[FAIL] 伪装名称用例" 两条负例名回归）；
- 退出码：0 当且仅当全部检查通过；1 = 测试/检查失败；2 = 环境问题（缺 lupa）——运行器异常、
  缺分段、缩水、专项缺席/零通过均落 1；
- 成功输出机器可读汇总（不硬编码成功，全部结论来自对实际输出的解析）：
  `RESOURCE-RULES-PASS pass=<p> fail=<f> baseline_min=375 baseline_segments=<k>/27 specials=<n>/3 specials_pass=<sp> specials_fail=<sf>`。

实跑记录（本会话，命令与输出如实）：

1. `python -I .zcode/verify_resource_rules.py --selftest` → exit 0，SELFTEST-OK（负例名不误判/
   真实失败精确指认/基线缺失缩水与加载失败指认/专项缺席零通过与运行器异常指认）。
2. 定向实跑（仓库外临时驱动 D:/proj/iml/.tmp-rules-integ/run_integration_only.py，只加载
   本批集成文件、不跑全套件）：首跑 8/1——**本批集成文件自身一处用例预期错误**（wallet_overflow
   误用 2^53，实际走 transact 形状通道 invalid_argument，transact.lua:109 数量上限属形状），
   修正为冻结先例 2^53-1（数额形状合法、余额+数额越上限）后复跑 **9/0**。两批专项文件本体
   零改动零修复（8/0、27/0 由验收实跑确认）。
3. `python -I .zcode/verify_resource_rules.py` 第一次 → exit 1：Lua 套件已全绿
   （TESTS-PASS 419 FAIL 0、27/27、专项 8/0+27/0+9/0），但验收脚本自身 SUCCESS/FAILED 汇总行
   格式串缺 `specials_found` 实参（TypeError，verify 侧 bug，非测试失败）。修复格式串。
4. `python -I .zcode/verify_resource_rules.py` 第二次 → **exit 0**：
   `RESOURCE-RULES-PASS pass=419 fail=0 baseline_min=375 baseline_segments=27/27 specials=3/3 specials_pass=44 specials_fail=0`
   （419 = 375 基线 + 8 + 27 + 9；专项明细 tests/test_inventory_bounds.lua 8 pass 0 fail、
   tests/test_resource_rules.lua 27 pass 0 fail、tests/test_resource_rules_integration.lua
   9 pass 0 fail；输出无行首 [FAIL]）。日志：.zcode/resource-rules-stdout.log /
   resource-rules-stderr.log（stderr 为空）。

静态核查：grep 本批三新文件与 rules.lua 零专名（silver/gold/银/元宝，exit 1 零命中）；
集成文件 require 面仅 tests.helpers + kernel.util + kernel.multi.game + 资源族四模块（无
legacy 十模块）；两专项文件本体 mtime 08:10/08:19 未被本批触碰。

## 5. 通用入口与无RPG宿主约束（重申）

- rules 为**显式注册**可选能力：multi.new_game/restore 不默认加载（未注册时
  game:capability("rules") → unknown_capability，用例⑥对照）；无 RPG 宿主只装
  wallet/inventory（不装 transact）时 rules 注册期即 unknown_capability，底座四文件零改动。
- 本批零接入 legacy 剧情/MUD：has_item 等接入 story_engine/mud_engine 属**可选后批**（未做、
  未排期、未预留钩子）；资源族与 rules 当前仅可经 kernel/multi 通用入口组合，与 kernel/init
  legacy 路径互不可见（集成用例⑨全程 package.loaded 断言）。

## 6. 尚缺 C# 能力（防虚称全量完成；合同 §5 转引，本批未直读 C# 源树）

1. **remove_items 组缺失**：transact PLAN_KEYS 仅 charge/grant_currencies/grant_items
   （transact.lua:78），无物品移除组——C# remove_item 效果（MudRoomDefinition.cs:92-103，
   转引 resources-contract.md §1）无 Lua 对应；rules 不越界新增（负证：effects=
   {remove_items=…} → invalid_argument 且消息点名 remove_items，test_resource_rules.lua:347）。
   如需支持须先修订 transact（物品扣减组及其与堆叠合并/归零删条目/预检次序的原子语义），
   再扩 rules 词表并回归——本批未动 transact。
2. **负向/复合条件缺失**：not_have_item（InventoryCurrencyPredicates.cs:20-42 转引）与任意
   布尔组合未纳入；宿主可自行组合 check 结果表达。
3. **不宣称全量 C# 条件效果**：当前覆盖面 = 物品数量/余额阈值条件 + charge/grant_currencies/
   grant_items 三组增减效果；advance_time/set_story_flag 等其余动作效果属 RPG 批后续切片
   （PLAN.md §3.2），不属本批。
4. C# 侧资源条件效果的**宿主映射层**（MudRoomDefinition → rules rule 的适配器）未做——
   与 §5 legacy 桥接同属可选后批。

## 7. 维护说明

- 后续批次调整 tests/run_tests.lua 清单时，须同步 verify_resource_rules.py 的 BASELINE_FILES
  （须与"该批接线前"的 files 列表 30 文件一致）与 SPECIAL_FILES、BASELINE_MIN_TESTS
  （375 → 届时实跑值）；基线链条：362（R2 集成验收）→ 375（R3 原子批）→ 419（本批）。
- tests/test_inventory_bounds.lua 文件尾守卫（READER==nil 时 os.exit）在 run_tests.lua 宿主
  下不触发（READER 全局由 run_tests.lua:17 提供），独立 lupa 驱动失败时仍能非零退出，行为不变。
