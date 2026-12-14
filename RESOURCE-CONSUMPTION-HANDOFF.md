# RESOURCE-CONSUMPTION-HANDOFF.md -- 资源消耗批交接（2026-11-22：remove_items 扩展 + not_have_items 扩展 + 集成接线与验收）

## 1. 批次定位与交付范围

本批是"资源消耗"能力批的**集成接线与验收批**，收拢前两个并行专项批各自留下的未接线
工作（两专项文件与实现面改动均已由并行执行者交付，本批不改其实现与断言）：

- transact remove_items 扩展批（tests/test_resource_consumption.lua 头注 F1-F7 冻结，
  transact.lua 头注同源）：transact.lua PLAN_KEYS 新增 remove_items 第四键（物品扣减），
  提交段次序 charge→grant_currencies→remove_items→grant_items（各资源先扣后加），预检
  与提交同序逐段判定、判定基准=中间状态（不采用净额检查），applied.removed_items 条件
  字段；独占专项 18 用例，当时按 ask 未接线、独立定向运行。
- rules not_have_items 负向条件扩展批（rules.lua 头注"负向条件"段，合同修订记录
  resource-rules-contract.md 2026-11-22）：conditions 新增 not_have_items（集合语义
  [item_id]=true），判定序 min_items → not_have_items → min_balances；未知定义经声明性
  探针 inventory:stack_limit 响亮 fail("unknown_item")（显式偏离 C# NotHaveItem 对未知
  静默 true）；独占专项 12 用例，同上未接线。

本批（集成者）按 ask 完成，**独占六文件改动**：

| 文件 | 动作 |
|---|---|
| tests/test_resource_rules.lua | 唯一旧断言精确更新：remove_items 未知键负证 → consume_items（§2），其余零改动 |
| tests/run_tests.lua | 仅追加三行接线（两专项 + 本批集成端到端，§3），只增不减 |
| tests/test_resource_consumption_integration.lua | 新建：无RPG宿主集成端到端 9 用例（§4 覆盖映射） |
| .zcode/verify_resource_consumption.py | 新建：最终验收编排（§5） |
| RESOURCE-CONSUMPTION-HANDOFF.md | 新建：本文件 |
| .zcode/resources-contract.md、.zcode/resource-rules-contract.md | 记本批修订（修订记录块 + §3.5/§0/§3.3/§4/§5.1/§5.2 对应条目更新，§5.10 新增） |

**零改动**（mtime 核查，2026-11-22 09:0x 前后：kernel/multi/resources/ 全部文件时间戳
早于本批首个写入）：kernel/ 全部（transact.lua 08:40、rules.lua 08:43 均为并行批产物；
wallet.lua/txn_gate.lua 06:25、inventory.lua 08:09、multi 底座四文件 ≤05:14）、
tests/helpers.lua、tests/lua_json.lua、两专项测试文件本体
（test_resource_consumption.lua 08:45 / test_resource_negative_conditions.lua 08:47，
未被本批触碰）、其余全部既有测试、legacy 十模块、GUI/adapters/examples/build/artifacts、
PLAN.md/README.md、.zcode/ 其余文件（含既有 verify_*.py）。无 git 仓，宿主如有基线可
对上述文件 diff/mtime 复核。

## 2. 旧断言更新记录（唯一真实行为变化用例，ask 要求记录）

tests/test_resource_rules.lua 原"effects 形状违规经 transact 显式失败"用例（改前 :345-354）
以 `remove_items` 充当**未知效果键**，断言 preview/apply 抛 invalid_argument 且消息点名
remove_items——即"transact 无物品移除组"（resource-rules-contract.md 原 §5.1 缺口）的负证。

remove_items 扩展批已将其冻结为 PLAN_KEYS 第四键（transact.lua:95-97）：该 plan 现走
业务预检（herb 已声明、持有 0）返回 blocked insufficient_stock，原 invalid_argument 负证
不再成立——改前定向实测 26/1，唯一失败即此用例（D:/proj/iml/.tmp-negcond/run_one.py，
2026-11-22）。集成批按 ask"只精确改成真正未知键，保留错误拒绝测试意图"：

- 键改为 `consume_items`（不在 PLAN_KEYS 四键表内，且不出现在错误消息的冻结键清单中，
  子串断言无歧义）；
- 断言不变：preview/apply 均抛 invalid_argument、消息点名该键（形状→未知判定次序冻结
  的负证）；注释记录修订缘由（指向本文件 §2 与合同修订记录）；
- 改后定向实测 27/0；全套验收实跑该分段 27 pass 0 fail（§5）。

该用例是本批唯一行为变化触发的旧断言更新；其余 419 基线用例（含
test_resources_transact/test_resources_integration 的旧"保守边界"断言——remove_items 扩展批
实测确认无一依赖旧原始状态判定边界）零削弱零更新。

静态核查附记：tests/test_resource_rules.lua:230 存在 `has_gold` 作为**未知条件键负例**
（前批遗留的故意非法键 fixture，非模块代码专名、非本批改动面）；按 ask"只精确改
remove_items 断言"未动，留待后续批次自行斟酌。

## 3. run_tests.lua 接线（追加段，三条目）

files 列表末尾追加三条（顺序：两专项在前，集成端到端最后，沿"集成端到端最后"惯例），
30 文件（419 基线）→ 33 文件：

```lua
"tests/test_resource_consumption.lua",
"tests/test_resource_negative_conditions.lua",
"tests/test_resource_consumption_integration.lua",
```

两专项文件本体零改动（其文件头"不接入 run_tests.lua / 接线归集成者"注释指当时 ask
约束，本批接线不改其内容与断言）。

## 4. 集成端到端覆盖映射（tests/test_resource_consumption_integration.lua，9 用例）

驱动真实公共 multi API 为主（真实 def/content/on_event/save/restore；提交调用序观测与
提交段缺陷注入用本文件内自建桩 def，状态存 "wallet"/"inventory" 私有节对齐
txn_gate.SNAP_SECTIONS）；经 rules 层端到端（apply/preview/check）；词表零专名零 RPG
语义（coin/gem/ore/part/seal/bolt 为宿主 content 声明名）；纯内存驱动。

| ask 覆盖项 | 用例 |
|---|---|
| 无RPG宿主消耗原料→得到产物和货币→存读继续 | ① 三会话消耗闭环：craft 规则（min_items+not_have_items 门 → remove_items 原料 + grant_items 产物 + grant_currencies 货币）→ applied/事件序列冻结 → 存读（content 初始故意 999 证以档为准）→ 负向门关（有产物 → condition_failed 零态零事件）→ 售出（归零删条目）→ 门开再产 → 二轮存读逆向消耗（产物→原料，delta 0 亦发）→ 再产；transact/rules 节 {version=1,data={}} |
| 库存不足/未知/容量/溢出全计划失败零状态零事件 | ② 经 rules 层四组 plan 逐类：insufficient_stock（remove 段失败拦截整计划）/unknown_item/unknown_currency/stack_limit（中间数量）/inventory_overflow（中间数量 1+2^53-1）/wallet_overflow（中间余额 6+2^53-1）+ 形状违规（含 consume_items 未知键）→ 全部零状态零事件；门闩复位（直接变更与 apply 即时可用）；中间余额放行正对照（charge 4 + grant 2^53-1-7 → 恰 MAX_SAFE，旧保守误拒边界改齐的端到端证明） |
| 同物品扣加顺序明确 | ③ 桩提交调用序数组精确断言（charge→grant_currencies→remove_items→grant_items，组内字节序）+ 事件序列=提交调用顺序双证；真实模块同物品"扣 5 加 5"（上限 5 恰满）按中间容量放行、"扣 1 加 5"中间 9>5 拒绝；净额反例（持有 2 扣 5 加 3）→ insufficient_stock 零改动 |
| 内部异常回滚 | ④ 经 rules.apply 桩注入两形态：被调抛错（原始字符串冒泡）/被调 blocked（invalid_argument）→ 快照回滚无半态（已扣款项与物品还原）、零通知、门闩复位（直接变更与再次 apply 可用） |
| 通知异常首回调见全态 | ⑤ 首个通知回调内四组效果全部可见（coin=8/gem=7/ore=2/part=1 同时读得）；⑥ 通知监听器异常：四组全部完整提交（10-3+4=11、ore=2、part=1）、原值冒泡、通知流中止零送达、门闩复位、异常后存档经 restore=已提交态、恢复会话继续 remove_items 消耗 |
| 重入与会话隔离 | ⑦ 通知回调内本会话嵌套 run 与 grant/spend/add/remove 四入口 pcall 捕获均 transact_reentry；只读 balance/count/check/preview 不受限且见完整新态；跨会话 B（含 remove_items 交易）在 A 通知段内不误拦、B 状态独立变化、B 事件即时送达；两会话状态互不串扰 |
| 负向条件四象限 | ⑧ 已声明缺少（seal 声明持有 0）→ check true + apply executed；有物品（part）→ check false + blocked condition_failed（消息点名键）零状态零事件；未知（ghost）→ check/preview/apply 均 fail unknown_item（不静默放行、不误当缺少）；复合条件（min_items+not_have_items+min_balances 第三组失败）→ condition_failed 零副作用、条件门先于 effects 形状（空 effects 仍 condition_failed 非 invalid_argument）、矛盾组合恒 false |
| 全程 legacy 十模块零加载 | ⑨ 文件末收尾断言（覆盖全部用例生命周期） |

## 5. 验收编排与实跑结果（.zcode/verify_resource_consumption.py）

结构对齐 .zcode/verify_resource_rules.py（同一宿主适配：lupa.lua51 + io.write 重定向 +
package.path；解析器与合成输出 --selftest 回归同款）。要点：

- 公共入口 tests/run_tests.lua **每次调用恰运行一次**（不重试不并行）；`python -I` 隔离
  模式，复用现有 tools/lupa-lua51，不安装任何东西；
- 检查六项：运行器正常结束；FAIL==0；PASS≥**419**（本批接线前基线：30 文件 = 375 基线
  27 文件 + 资源规则集成批 3 文件；前批验收实跑 TESTS-PASS 419 FAIL 0
  （.zcode/resource-rules-stdout.log），本批接线前定向实测同值）；419 基线 30 分段全在场
  且段内无真实加载失败标记；三个专项分段实际执行且 [PASS]≥各自本批实测下限
  （18/12/9）、段内 [FAIL]==0（只加载没跑也算失败）；输出无任何行首 "[FAIL]"；
- 失败识别为**行首锚定正则 `^\s*\[FAIL\]`**：helpers.lua:19/22 通过/失败行与运行器加载
  失败行皆行首锚定，成功用例名内含 "[FAIL]"/"加载失败" 字样的负例名不构成匹配
  （--selftest 含"未知 effect 类型加载失败"、"[FAIL] 伪装名称用例"两条负例名回归；
  另含基线缺失/缩水、专项缺席/零通过/缩水、运行器异常指认回归）；
- 退出码：0 当且仅当全部检查通过；1 = 测试/检查失败；2 = 环境问题（缺 lupa）——失败时
  逐条列出原因并逐行回显行首 [FAIL] 行（[FAIL-LINE] 前缀）；
- 成功输出机器可读汇总（不硬编码成功，全部结论来自对实际输出的解析）：
  `RESOURCE-CONSUMPTION-PASS pass=<p> fail=<f> baseline_min=419 baseline_segments=<k>/30 specials=<n>/3 specials_pass=<sp> specials_fail=<sf>`。

实跑记录（本会话，命令与输出如实）：

1. `python -I .zcode/verify_resource_consumption.py --selftest` → exit 0，SELFTEST-OK
   （负例名不误判/真实失败精确指认/基线缺失缩水与加载失败指认/专项缺席缩水与运行器
   异常指认）。
2. 定向实跑（仓库外临时驱动 D:/proj/iml/.tmp-negcond/run_one.py，只加载单文件、不跑
   全套件）：
   - 改前基线：test_resource_consumption.lua 18/0、test_resource_negative_conditions.lua
     12/0、test_resource_rules.lua 26/1（唯一失败即 §2 所述 remove_items 旧负证）；
   - test_resource_rules.lua 精确更新后复跑 → **27/0**；
   - 本批集成文件首跑 7/2——**两处均为本批集成文件自身用例缺陷，非被测实现缺陷**：
     ① `game.capability(...)` 点号调用漏 self（game.lua:106 `_handles` nil），修正为
     冒号调用（④⑥ 两用例内多处）；② ④ 用例事件计数漏计门闩复位后的直接 grant 事件
     （1→2）。修正后复跑 **9/0**。
3. `python -I .zcode/verify_resource_consumption.py` → **exit 0**：
   `RESOURCE-CONSUMPTION-PASS pass=458 fail=0 baseline_min=419 baseline_segments=30/30 specials=3/3 specials_pass=39 specials_fail=0`
   （458 = 419 基线 + 18 + 12 + 9；专项明细 tests/test_resource_consumption.lua 18 pass
   0 fail、tests/test_resource_negative_conditions.lua 12 pass 0 fail、
   tests/test_resource_consumption_integration.lua 9 pass 0 fail；基线 30/30 分段全保留；
   输出无任何行首 [FAIL] 行；stderr 为空）。

静态核查：grep 本批四文件（run_tests.lua/test_resource_rules.lua/集成文件/verify 脚本）
专名 silver/gold/银/元宝/yuanbao —— 唯一命中 test_resource_rules.lua:230 `has_gold`（§2
附记：前批遗留负例键 fixture，非模块代码、非本批改动面）；集成文件 require 面仅
tests.helpers + kernel.util + kernel.multi.game + kernel.multi.session_state + 资源族四
模块（无 legacy 十模块）；kernel/ 与两专项文件 mtime 均早于本批首个写入（§1）。

## 6. 通用入口与无RPG宿主约束（重申）

- rules 与 transact 均为**显式注册**可选能力：multi.new_game/restore 不默认加载（用例①
  等全部经 capabilities 数组显式装配）；本批零接入 legacy 剧情/MUD（has_item 等桥接属
  可选后批）；资源族与 rules 仅可经 kernel/multi 通用入口组合，与 kernel/init legacy
  路径互不可见（集成用例⑨全程 package.loaded 断言）。
- 负向条件语义偏离 C# 的取舍（合同修订记录 C）：未知物品在 not_have_items 下响亮
  fail("unknown_item") 而非静默 true——防"未声明即通过"漏洞；宿主若需 C# 行为可先
  显式声明再查询。

## 7. 维护说明

- 后续批次调整 tests/run_tests.lua 清单时，须同步 verify_resource_consumption.py 的
  BASELINE_FILES（须与"该批接线前"的 files 列表 33 文件一致）、SPECIAL_FILES、
  SPECIAL_MIN_PASS 与 BASELINE_MIN_TESTS（419 → 届时实跑值）；基线链条：362（R2 集成
  验收）→ 375（R3 原子批）→ 419（资源规则集成批）→ 458（本批，含三专项 39 用例）。
- remove_items 预检判定基准（中间状态）与提交次序（四组、先扣后加）为冻结合同
  （resources-contract.md 修订记录 A-C + §5.10；tests/test_resource_consumption.lua 头注
  F1-F7 同源）；后续修订 transact 预检/提交序须同步上述三处与本集成文件用例③。
- not_have_items 未知定义响亮失败语义（rules.lua 头注 + 合同修订记录 B）依赖冻结探针
  inventory:stack_limit 的 unknown_item 行为（resources-contract.md §2.10）；该探针语义
  变更须同步 test_resource_negative_conditions.lua 与集成文件用例⑧。
