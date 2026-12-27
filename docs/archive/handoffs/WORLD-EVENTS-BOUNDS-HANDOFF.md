-- WORLD-EVENTS-BOUNDS-HANDOFF.md -- world_events 有界性补齐批（2026-11-22）
--
-- 范围：kernel/multi/world_events.lua 六点核查（分支递归/互环/自环/条件深度/数值累计/
-- 通知重入）＋有界修复；新增 tests/test_world_events_bounds.lua（16 组，不接 run_tests）。
-- world_random.lua 零改动（其 NaN/±Inf 防护与「超域输入仍确定截断 mod 2^32」已是冻结
-- 契约，本批直接沿用为数值契约来源）；商店/地图/resources/公共入口/run_tests.lua 零改动。

====================================================================
0. 修复前实证（有界探针，全部真跑；探针留存于会话，不复现巨循环）
====================================================================
① 非 once 互环 A→B→A / ② 自环 A→A：trigger_required → `util.lua:20: stack overflow`
  （string 错误，无预算、无路径、无状态说明）。
③ once 环 A(once)→B→A：正常终止 total=2（基线，必须保持——已保持）。
④ 条件嵌套 30000 层 not：setup 期 `world_events.lua:78: stack overflow`。
⑤ weight=math.huge：装配期放行，try_trigger 运行期才在 world_random.hash 以误导性
  消息炸出（`world_random.hash：bound 必须是正整数（实际 inf）`）。
⑥ delta=math.huge → 属性 inf；**validate(save_data) 放行 inf**（返回 nil）。
⑦ set_now(math.huge)/min_age=math.huge 放行；now=inf 且 validate 放行。
⑧ 属性累计 2^53 后 +1：结果静默停在 2^53（double 精度失真，无任何错误）。
⑨ 两条 weight=2^53 事件（Σ=2^54）：roll<2^32<2^53 恒真 → 首事件 100% 吞掉等权对手。
⑩ 监听器内 trigger_required（良性重入）：发布 2 次、total/counts/属性/种子全部一致
  （基线正确，必须保持——已保持）。
⑪ 监听器内 load_data：链中整体换状态基（counts.A 被清、链在新基上继续）——宿主误用
  语义，见 §4。
⑫ 双会话隔离正常；⑬ 默认源（os.time 播种）跨运行序列不同属预期（同秒同种子）。

====================================================================
1. 修复一：分支链工作预算（分支递归/互环/自环）world_events.lua MAX_CHAIN_EVENTS=64
====================================================================
环策略＝确定性工作预算，不做装配期静态环检测（理由：条件分支环可合法终止——once&&seen
终止、when=never 等；静态拒环会误伤合法内容，预算对所有情形给出确定上界且不改变
64 帧内任何行为）。
语义：单次顶层调用（try_trigger/trigger_required）内允许应用的 RecordAndApply 总帧数
≤64（含全部分支级联帧）。每帧入口检查：第 65 帧未应用即
fail("invalid_argument")，消息携带完整链路径（如 `A → B → A → …`）、上限值，并明示
「已应用事件不回滚（链非原子），计数器与随机序列已按已应用前缀推进」。
失败时已发生状态精确可见：互环失败后 total=64、counts A/B 各 32、seen 已登记（探针①
断言）。预算按次复位、无粘滞残留：同会话连续两次进环，各恰好 64 帧后失败（total=128，
探针③）。边界：64 帧链全部成功；65 帧链第 65 帧拒绝且 c65 计数 0（探针④）。
once&&seen 终止环不受影响（探针③ total=2 基线保持）。
缺省 64 对齐仓库先例 kernel/expr/evaluator.lua DEFAULT_MAX_DEPTH=64；不设 options 覆写
（§3.2 冻结 def options 仅接受 random 键）。

====================================================================
2. 修复二：条件表达式装配期深度上限 MAX_EXPR_DEPTH=64
====================================================================
深度语义对齐 kernel/expr：最深路径节点数（叶计 1）。build_expr 递归带 depth，>64 装配期
fail("invalid_argument")，消息含 owner 路径、「预期 ≤64」「实际 N」。修复前超深嵌套在
setup 期 stack overflow（探针④）。64 节点内装配+求值行为逐值不变；运行期 eval_expr
递归深度被构建期同一上限约束（无第二套限制）。not×62+叶（63 节点、偶数层恒真）可装配
可触发；not×64+叶（65 节点）拒绝——注意奇数层 not 使 include 恒假（事件永不合格），
写深度探针时取偶数层。

====================================================================
3. 修复三：数值精确域（数值累计）——契约决定与说明
====================================================================
决定（按现有数值契约，两处先例）：
  A. NaN/±Inf 显式排除——沿用 world_random.lua:28-40 口径（math.floor 对 inf 恒等返回，
     单靠 floor 判定会漏；NaN 由 v==v 自反性排除）。修复前 util.is_integer 的 floor 判定
     放行 ±Inf（探针⑤⑥⑦）。
  B. 整数精确域 ±(2^53-1)——沿用同族 multi 能力 wallet.lua:31 / chest.lua:76 /
     inventory.lua:53 的 MAX_SAFE 契约（Defold/Lua 5.1 数值为 double，2^53-1 内加减
     精确，越界静默失真）。不取 C# int32 域：仓库 multi 族既有契约为 2^53-1。
闸口（消息一律含字段名、域界、实际值）：
  装配期：weight/cooldown/max_occurrences（[0,2^53-1]）、condition.min_age/max_age、
  delta（±(2^53-1) 且非零）、attribute 比较 value；
  运行期：Σweight>2^53-1 在掷点前拒绝（零应用，探针⑧b：2×(2^53-1) 与 1+(2^53-1)=2^53
  均拒）；属性累计结果越 ±(2^53-1) 写入前拒绝（属性保持原值，本事件计数器已登记，
  消息明示——探针⑧）；
  调用面：set_now（[0,2^53-1]）、context.age（±(2^53-1)，负值仍按契约放行，§3.2
  只约束「整数」）；
  存档面：validate 的 seed/total/action_seq/now/counts/last_days（非负）、attributes
  （带符号）与运行域一致（修复前 inf 全放行，探针⑥⑦）；load_data 直调坏种子
  （±Inf/越域/非正）同视未播种走 restore_seed 兜底。
例外（有意不设上限）：total/action_seq/counts 三个纯计数器每触发恒 +1，越 2^53-1 需
  2^52 量级连续触发，物理不可达；world_random.hash 对超域输入仍确定截断 mod 2^32
  （world_random.lua:90-91 冻结语义）。
确定性保持：以上全部为「域外拒绝」，域内路径逐值不变（探针⑫固定种子六掷独立重推互证；
既有三文件固定向量全绿）。

====================================================================
4. 修复四：通知重入——语义与失败可见性
====================================================================
良性重入（监听器内 try_trigger/trigger_required/查询）：计数与随机状态一致——每帧
RecordAndApply 自洽自增（seen/counts/total/action_seq/last_days 恰一次），种子不被触碰；
多级重入顺序确定（探针⑩/⑩b）；重入子链预算独立、互不串账（探针⑩c：外链+重入链
total=128、各事件恰 2 次）。
失败可见性：监听器抛错 → 原样冒泡不吞不转译（§3.6；探针⑤）；失败时已应用前缀不回滚
（先变更后发布冻结顺序所致），消息/断言明示非原子。监听器↔引擎无限互重入属宿主缺陷：
每层链各有 64 帧预算，整体以 Lua 栈溢出响亮失败（string 错误原样冒泡），引擎不 pcall。
监听器内 load_data（探针⑪）：整体替换状态基，链在新基上继续（counts/seen 被换）——
行为确定、无机制损坏、错误不吞；不设重入门：load_data 为 §3.2 冻结面与 save_sections
回调，加错误路径超出本批授权，属宿主误用，特此记录语义。

====================================================================
5. 验证（全部真跑，lupa Lua 5.1 单文件定向；未跑全套、未接 run_tests）
====================================================================
命令（驱动脚本在会话工作目录，不在仓库）：
  python -I run_one.py D:/proj/iml/lua-rpg tests/test_world_random.lua        → PASS 8 FAIL 0
  python -I run_one.py D:/proj/iml/lua-rpg tests/test_multi_world_events.lua  → PASS 22 FAIL 0
  python -I run_one.py D:/proj/iml/lua-rpg tests/test_world_events_integration.lua → PASS 11 FAIL 0
  python -I run_one.py D:/proj/iml/lua-rpg tests/test_world_events_bounds.lua → PASS 16 FAIL 0
新专项 16 组：互环/自环预算与状态可见、once 环基线、64/65 边界与预算复位、监听器错误
冒泡、条件深度 63/65 节点、装配期数值域矩阵、域内边界放行、属性累计闸、Σweight 闸、
set_now/age/validate/load 兜底、良性重入一致性、多级重入、重入预算独立、双会话隔离、
固定种子序列独立重推互证。全部探针有界（≤65 事件、≤65 层嵌套、≤8 次触发循环）。

====================================================================
6. 明确未做 / 边界
====================================================================
未改 world_random.lua；未扩 def options（限制缺省即生效，无运行时覆写键）；未改节数据
形状与 save_sections 组包；未做装配期静态环检测（理由见 §1）；未迁移 traitany/set_flag
等（合同 §2 不做项）；未跑全套测试与构建发布（按 ask）。
