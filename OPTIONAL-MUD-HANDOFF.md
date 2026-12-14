-- OPTIONAL-MUD-HANDOFF.md -- 可选 mud 能力与三桥批交接（2026-11-22，集成执行者）。
-- 合同：.zcode/optional-mud-contract.md（唯一规划源；评审 approved，见 ask 证据）。
-- 状态：已交付并验收。终版编排实跑 `python -I .zcode/verify_optional_mud.py` →
--   `OPTIONAL-MUD-PASS pass=769 fail=0 baseline_min=728 baseline_segments=45/45`（exit 0）；
--   全量公共入口实跑 `python -I scripts/run_tests.py` → `TESTS-PASS 769 FAIL 0`（exit 0）。
-- 修订（2026-11-22 第二批，见 §6）：mud_story 组合旗标一致性契约 v2（单向镜像 →
--   共享根双向一致 + 恢复并集对账）；终版编排实跑
--   `python -I .zcode/verify_mud_story_consistency.py` →
--   `MUD-STORY-CONSISTENCY-PASS pass=783 fail=0 baseline_min=769 baseline_segments=47/47`
--   （exit 0）；全量公共入口实跑 `python -I scripts/run_tests.py` →
--   `TESTS-PASS 783 FAIL 0`（exit 0）。

## 0. 批次概述

把 legacy MUD（kernel/mud_engine.lua 房间/出口/交互/生命周期引擎体 + kernel/content_loader.lua
mud 装载子集）接入 kernel/multi 通用底座为可选 mud 能力：提取而非复制——引擎体（含
mud_conditions.lua:20-59 条件评估）verbatim 提取至 kernel/multi/mud_machine.lua（仅
require kernel.util，RPG 触点收敛为注入端口），mud 子集提取至 kernel/multi/mud_content.lua
（使能词表注入 + 复用 story_content.Checker），kernel/multi/mud.lua 组装可选能力
（name="mud"、requires={}，房间-only 独立会话无 clock/story/resources 可跑）；三桥
（mud_story/mud_clock/mud_resources，kit 范式=story_resources，requires 显式）显式组合
才解锁对应词表，未组合桥而内容引用 → 装载期 content_invalid（消息含「需组合 X 桥」）。
legacy 三文件降为委托适配器（公共面签名与语义零变，728 测试零改动零回退）。

## 1. 交付物（确切文件）

新增（合同 §3 允许清单逐项落地）：
- kernel/multi/mud_machine.lua（新，任务 A）—— 房间引擎内核：tokenize/parse 与
  ALIAS_COMMANDS（mud_engine.lua:22-91）、result/blocked/failed（:97-118）、生命周期
  evaluate_lifecycle/record_execution（:141-188，冷却数学 slots_per_day 取端口常量）、
  find_exit/matches_interactable/find_interactable（:199-234）、build_action/
  build_interactable_action/build_room_view（:240-351）、room_lines（:357-382）、
  enter_room（:388-402）、apply_effects（:408-434 + transact 新词表 §7 恰一次恢复）、
  interact（:459-522，run_story_flow :440-457 全语义归 story 端口 flow_start）、
  look/look_at/go/explore（:528-601）、execute（:607-663）、execute_action（:669-695）、
  ensure_initial_room（:701-716，初始房间取 options.initial_room_id）、enter_room 公开
  （:718-726）+ mud_conditions.lua:20-59 条件评估全量；返回值/错误码/中文文案零变。
  require 白名单恰 {kernel.util}。M.new(ports) 端口形状校验：append_output/publish/
  flags.has/set/clear/journal.add 必须为函数；clock/story/rules 可 nil（nil 运行期触达
  防御 fail("mud_port_missing")）；clear_output 可选（"clear" 命令触达缺失 → mud_port_missing）。
- kernel/multi/mud_content.lua（新，任务 B）—— mud 装载子集单源：parse_time_slot_list/
  load_condition/load_effect/load_execution/load_flow/forbid_pipe/load_interactable/
  load_mud_rooms/mud 引用解析（exit 目标 + flow 目标经 opts.flow_target_exists；config
  引用留守 content_loader），文案逐字保留；ALL_CONDITION_TYPES/ALL_EFFECT_TYPES（=
  legacy 全集+transact）/ALL_FLOW_TYPES；EXHAUSTED_BEHAVIORS/COOLDOWN_BEHAVIORS 单源
  迁入（content_loader 委托引用）。使能门：全集内未使能 → 「类型 X 需组合 <bridge> 桥」；
  全集外 → 既有「不支持」文案；cooldown>0 而 allow_cooldown=false → 「execution 冷却>0
  需组合 mud_clock 桥」。transact 效果装载形状 {type="transact", rule={conditions?,
  effects}}（结构门；词表/预检/原子性全权委托 rules:apply）。require 白名单恰
  {kernel.util, kernel.multi.story_content}；时辰数据经 opts.clock 注入（slots_per_day/
  slot_names/slot_index——不 require kernel.clock/calendar）。
- kernel/multi/mud.lua（新，任务 C）—— 能力 def/setup/handle：def(options{initial_room_id,
  story_kit/clock_kit/resources_kit}) 未知键 invalid_argument；setup 校验
  content.mud_rooms 数组（story.lua:262-264 同径）→ 使能词表=基座∪{kit 所拓} →
  mud_content.load（content_invalid 冒泡）→ 节 "mud"={current_room_id,interactions,
  cooldowns,flags,journal}（闭包每次现取节——restore 整节替换后节表身份变化）→
  端口装配（flags.set/clear 发布 story_state_changed parity state.lua:94,100；
  journal.add 发布 journal_changed {entry={text}} 无 clock 戳；clear_output 就地清缓冲）
  → mud_machine.new。推进重入门闩（弱键按会话，story.lua:72-77 同型）：execute/
  execute_action/enter_room/ensure_initial_room 在途再入 → fail("mud_reentry")；只读
  build_room_view/current_room_id 不受限；pcall 后同点复位。存档回调 §8（见 §3 偏差
  A2）；handle 冻结面 execute/execute_action/build_room_view（深拷只读）/
  ensure_initial_room/enter_room/current_room_id（冒号/点号双支持）。require 白名单恰
  {kernel.util, kernel.multi.session_state, kernel.multi.mud_machine,
  kernel.multi.mud_content}。
- kernel/multi/mud_story.lua（新，任务 D）—— story 组合桥：wire() 产 kit（__kind=
  "mud_story"，story_port={is_busy,segment_exists,flow_start}）；flow_start 实现
  mud_engine.lua:440-457 全语义（story:start 委托、busy→blocked story_busy、res.story
  字段、story_prompt 发布、completed 行）；segment_exists 按段名扫描 story 文档
  （story_time_keys.lua:66-91 同径）；镜像监听 story_state_changed {flag,set} 静默写/清
  mud 节 flags（不再发布防回声；segment_completed 等其它载荷忽略；restore 期零事件——
  镜像靠 mud 节自身持久化）。def{kit} requires={"mud","story"}；kit 耗材守卫；无状态节
  "mud_story" 恒空（story_resources.lua:401-447 范式）。require 白名单恰 {kernel.util,
  kernel.multi.session_state}。
- kernel/multi/mud_clock.lua（新，任务 D）—— clock 组合桥：kit.clock_port={slots_per_day,
  slot_names,time_slot,absolute_slots,advance} + kit.slot_data（装载时辰解析数据面）；
  slots_per_day/slot_names/slot_index 取 kernel.calendar 冻结常量（纯库不在
  FORBIDDEN_LEGACY，optional-time 合同 §1.4）；time_slot/absolute_slots 经 clock handle
  snapshot/absolute_slots；advance(ds,dd)：dd>0→advance_days、ds>0→advance_time_slots
  （各入口自发布 clock_changed；ds、dd 均正→两次事件，legacy 一次——有意 diverge §A）。
  def{kit} requires={"mud","clock"}；无状态节 "mud_clock" 恒空。require 白名单恰
  {kernel.util, kernel.multi.session_state, kernel.calendar}。
- kernel/multi/mud_resources.lua（新，任务 D）—— resources 组合桥：wire({effects}) 产
  kit（effects=true 产 rules_port={apply,receipt}；false 仅查询面 rules_port=nil）；
  apply 先 txn_gate.clear_receipt（回执自此起算，story_resources.lua:229-230 先例）再
  全权委托 rules:apply（黑盒冻结签名）；receipt=txn_gate.receipt。def{kit,effects}
  requires={mud,inventory,wallet[,rules]}（注册期缺依赖 unknown_capability）；save_data
  事务窗口在途 fail("save_in_transaction")（story_resources.lua:401-409 范式，合同 §12
  验收项；见 §3 偏差 A3）；无状态节 "mud_resources" 恒空。require 白名单恰 {kernel.util,
  kernel.multi.session_state, kernel.multi.resources.txn_gate}（txn_gate 模块级共件
  先例 story_resources.lua:58-60）。
- tests/fixtures/multi_mud.lua（新）—— 纯数据 fixture：基座房间三间（石厅/密室/壁龛，
  零受限词表）+ 受限词表交互对象（时辰门/沙漏/日晷/冷却闸 show+hide/祭坛/镜像门/
  捐纳门/免费匣）+ BAD_* 坏内容（使能门逐条/全集外/引用解析/结构门/空对象）+
  DOC_SHRINE（纯命令段同步完成）/DOC_GATE（choice 挂起段）+ content 组装助手（深拷贝
  防测试间共享变异）。
- tests/test_multi_mud.lua（新）—— 23 用例：①a 独立性（清缓存 mud-only 全链路十键 nil）
  /①b 六新文件 require 白名单静态扫描 + legacy 三委托转调在场 + 公共面冻结 +
  词表常量（legacy 不含 transact）/①c def 形状；② 纯谜题端到端（init 幂等与无配置/
  no_room 门/look·look_at·exits/go·方向·中文别名·单词出口快路径/l·search·引号转义·
  explore stub·clear 零事件/交互与条件与 execute_action 视图一致性·深拷只读·
  story_state_changed 事件/journal 效果与事件无戳）；③ 生命周期（可用次数行/exhausted
  拦截与恰一次计数/hide 不可见/disable 可见不可用/被拒不计数四路径）；④ 词表拒绝逐条
  （time_slot/advance_time/cooldown → 需组合 mud_clock 桥 含路径/flow → mud_story 桥/
  transact → mud_resources 桥/全集外既有文案/引用解析两侧/时辰解析正负向含 clock kit
  数据面）；⑤ 存读往返（房间/计数/旗标/日志以档为准、恢复零事件、计数继续）+ 坏档
  逐条 20 项（键格式/未知房/未知对象/负数与小数计数/cooldown 无时钟非空/flags 非
  boolean/journal 形状/current_room_id/pending_rule 三态/未知键）；⑥ mud_reentry
  （通知回调栈内再入 fail、只读不受限、跨会话互不误拦、异常路径复位）+
  mud_port_missing 六条防御路径（nil clock 冷却/time_slot/advance_time、nil story flow、
  nil rules transact、nil clear_output——手搭规范化内容绕装载门直测机器）+
  M.new 端口形状校验。
- tests/test_multi_mud_bridges.lua（新）—— 18 用例：①story 桥（completed 全语义+
  镜像门消费/挂起+忙态四入口+视图预览行/镜像单向性 mud→story 不可见/未注册 story →
  unknown_capability/def 形状）；②clock 桥（time_slot 命中与默认文案逐字/冷却数学
  absolute_slots+3 与二次截止/show-hide 可见性/advance consumed=2·13 与事件恰 1·2 次
  diverge/clock-only 组合+存读冷却保持）；③resources 桥（blocked 零改动携原码
  condition_failed+零计数+后行文本不应用/成功提交声明序+事件送达/回执恢复恰一次：
  通知异常原值冒泡→pending_rule 持久化→restore 跳过重执行钥匙不翻倍→未提交不置标记/
  save_in_transaction 事务窗口拒绝/unknown_item 响亮拒绝+查询面）；④kit 耗材守卫三桥
  逐一+双会话隔离（状态/事件/存档互不串）；⑤三桥齐全端到端+存读往返（冷却/余额/库存/
  镜像旗标以档为准、冷却解除后继续）。
- tests/run_tests.lua —— 只追加接线两行（test_multi_mud/test_multi_mud_bridges，
  清单末位），旧 45 条目逐字未动。
- .zcode/verify_optional_mud.py（新）—— 验收编排（对齐 verify_optional_time.py 模式：
  公共入口恰一次运行 + 解析检查：45 基线分段保留/BASELINE_MIN_TESTS=728/专项实际
  PASS·FAIL0/行首 [FAIL] 精确匹配，全部拒绝规则自 verify_optional_time.py 原样移植）。
- 本文件。

允许修改（合同 §3 仅此三处 legacy 委托改造）：
- kernel/mud_engine.lua —— 引擎体移出，降为 legacy 端口适配器：五公共函数
  （execute/execute_action/build_room_view/ensure_initial_room/enter_room）签名零变；
  build_ports(state,content,engine_ctx) 端口闭包（append_output/publish/clear_output/
  flags/journal=state_mod、clock=clock_mod、story=story_engine 含 :440-457 flow_start
  全语义、rules=nil）；adapter_for 弱键按 engine_ctx 缓存；M.build_room_view 保留
  (state, content, room_id) 冻结签名（init.lua:210 调用形状；无 engine_ctx 的 story
  端口 flow_start 防御兜底 mud_port_missing——视图路径不执行剧情流）。
- kernel/mud_conditions.lua —— evaluate/evaluate_all 转调机器 condition_reason（签名
  零变）；按 state 弱键缓存端口适配（flags.has=state_mod.has_flag 宽松语义、clock=
  state.clock；其余必选端口 no-op 满足形状校验、条件面纯读不触达）。
- kernel/content_loader.lua —— mud 子集移出，降为 mud_content 委托（词表传现全集、
  allow_cooldown=true、注入共享 Checker、时辰数据面传 kernel.clock 冻结常量、
  flow_target_exists 读取已装载段映射）；EXHAUSTED_BEHAVIORS/COOLDOWN_BEHAVIORS 单源
  委托 mud_content；config 装载与 config 引用解析留守；公共常量
  M.CONDITION_TYPES/EFFECT_TYPES/FLOW_TYPES/STORY_PREDS/STORY_COMMANDS(+TEXT)/
  STORY_PREDS_TEXT/M.load 签名零变。

## 2. 禁改文件 diff 为空证据

非 git 仓库，以本批工作窗口 mtime 界定（本批窗口：2026-11-22 15:03-15:40；当日更早
改动属 optional-story/story-resources/story-command-recovery/optional-time 前序批）。
实跑 `ls --full-time` 证据：本批全部产出文件 mtime ∈ [15:03, 15:34]（mud_machine 15:13、
mud_content 15:03、mud.lua 15:08、三桥 15:05-15:13、legacy 三委托 15:09-15:10、
run_tests.lua 15:33）；禁改文件 mtime 全部 ≤ 14:17（当日 14:17 为前序批
story_time_keys.lua，其余 kernel/init、state、calendar、story_engine、story_predicates、
time_keys、save_service、util、kernel/expr/*、kernel/multi 既有全部文件（capability/
game/session_state/save_sections/story*/resources*/clock/time_keys/story_time_keys）、
examples/* 均在本批窗口外）→ 零改动。行为级证据：全量 769 绿含 legacy 全部 728 项
（三委托公共面零变化）。

## 3. 合同偏差登记（实现期真实发现，非削弱；均为「必要行为修订精确记录」）

- A1（§4.1 clock 端口形状增补，必要）端口增 slot_names 字段：机器 time_slot 条件的
  默认拦截文案（mud_conditions.lua:37-41 逐字保留「当前时辰必须为：%s。」）需要时辰名
  数据，而 mud_machine require 白名单仅 kernel.util、不可 require calendar——时辰名经
  clock 端口 slot_names（与 slots_per_day 等长校验）注入：legacy 适配器传
  clock_mod.SLOT_NAMES、mud_clock kit 传 calendar.SLOT_NAMES。装载侧同一数据经
  opts.clock.slot_index 注入（mud_clock kit.slot_data）。机器提取的
  SLOT_NAMES[slot+1] 查表形状原样保留，仅数据来源改端口。
- A2（§8 save_data 形状增补，必要）pending_rule 随档导出：合同 §8 的 save_data 五键
  清单与 §7「mud 节置 pending_rule 持久化」+ §8 validate「pending_rule 为 nil 或
  {key=…}」联合读 —— 恢复标记须跨存读存活才满足恰一次；save_data 在 pending_rule 非
  nil 时导出第六键（深拷），validate 对应三态校验（非表/key 非串/键引用不存在），
  ⑤b 全覆盖。五键清单按「=save_service.lua:40-62 超集 + 新增」口径含此增项。
- A3（§4.4 mud_resources save_data 增补，§12 验收项）事务窗口在途拒绝导出
  （fail save_in_transaction，story_resources.lua:401-409 范式）：§12 resources 桥
  验收清单显式列 save_in_transaction；通知回调栈内导出会捕获「已提交但 pending_rule
  未置」的无恢复标记态（restore 重执行=重复扣款风险），拒绝是保守且明确的统一口径。
  ③d 实测：事务通知监听器内 game:save() → save_in_transaction 原值冒泡。
- A4（§4.5 legacy 行为修订，精确记录）legacy 内容引用 transact 效果的失败文案变化：
  旧文案「不支持的行动效果类型「transact」。支持：text / advance_time / …」→ 新文案
  「效果类型「transact」需组合 mud_resources 桥。」——ALL_EFFECT_TYPES 按合同 §4.2
  含 transact，legacy 使能词表（现全集五效果）不含 → 命中使能门而非全集外分支。
  错误码同为 content_invalid、聚合行为不变；728 中无该输入用例（grep 实证 transact
  零出现于 legacy mud 测试），零回退。
- A5（§4.5 装载次序调整，精确记录）content_loader.load 次序 config → story → mud →
  config 引用（原 config → mud → story → 引用）：mud flow 目标存在性需段映射，经
  mud_content.flow_target_exists 回调读取先装载的 story_segments。跨类别错误的记录
  次序随之变化（story 错误先于 mud 记录），聚合「内容校验失败，共 N 处」行为与
  content_invalid 码不变；grep 实证无测试断言跨类别错误次序。
- A6（§4.1 端口必选清单最小增补）clear_output 可选端口：execute 的 "clear" 命令
  （:621-624 parity）需要清空输出缓冲的端口面；合同必选清单未列（session_state 无
  clear_output 公共函数）。机器校验 clear_output 可选（非函数 → invalid_argument），
  运行期触达缺失 → fail("mud_port_missing")；两侧适配器均提供（legacy=state_mod.
  clear_output、multi=就地清 session.output，行为对齐 state.lua:58-62 零事件）。
  ⑥b 正负向实测。
- 无削弱：728 基线断言逐项保留（verify 编排 BASELINE_FILES 45 段 + BASELINE_MIN_TESTS
  728 + 精确行首 [FAIL]/加载失败标记匹配，全部拒绝规则自 verify_optional_time.py 原样
  移植）；FORBIDDEN_LEGACY 十键清单未动（kernel.calendar/mud_machine 等不在其列）。

## 4. 验收证据（全部本会话实跑）

- 定向调试（lupa 单文件驱动，run_tests.py 同款宿主适配：io.write 重定向 + package.path
  + READER.read 注入）：tests/test_multi_mud.lua → 23 pass 0 fail；
  tests/test_multi_mud_bridges.lua → 18 pass 0 fail。
- 全量公共入口（集成后）：`python -I scripts/run_tests.py` → 逐文件分段全绿 →
  `通过: 769  失败: 0` / `TESTS-PASS 769 FAIL 0`（exit 0）＝ 728 基线零回退 + 本批
  新增 41（23+18）。
- 终版编排：`python -I .zcode/verify_optional_mud.py` →
  `OPTIONAL-MUD-PASS pass=769 fail=0 baseline_min=728 baseline_segments=45/45`
  （batch tests/test_multi_mud.lua: 23 pass 0 fail；batch
  tests/test_multi_mud_bridges.lua: 18 pass 0 fail；exit 0；日志
  .zcode/optional-mud-stdout.log / optional-mud-stderr.log）。
- 禁改 diff 为空：§2 mtime 窗口证据（实跑 ls --full-time）+ 769 全绿行为级证据。
- 三组合真实运行（ask 明令）：房间-only 无 clock/story/resources（test_multi_mud ①a
  及②③④⑤⑥ 全部基座会话，FORBIDDEN_LEGACY 十键 nil）；房间+story 流程（bridges ①a-
  ①c flow 启动/忙态/镜像）；房间+clock 冷却（bridges ②a-②e 时辰/冷却数学/advance）；
  资源桥在合同范围内实现未留后续（bridges ③a-③e），且 mud-only 会话零硬绑定。
- 已知边界（合同 §11）登记不修，本轮复认：时间桥浮点超域（clock 年域无上界
  kernel/clock.lua:49（合同引 :46 系沿 multi/clock.lua:63 源内注释的行漂）、
  multi/clock.lua:69，advance 可越 2^53——mud_clock 不加钳制）；set 通知错误重放
  （story_time_keys.lua:163-168 无 receipt 钩子无条件发布——本批不改 time_keys 族）；
  mud→story 旗标方向不可见（内建冻结 story.lua:27-28；桥单向 story→mud，①c 正向实测
  反向不可见）。

## 5. 宿主用法与维护说明

- 房间-only：
  `multi.new_game{game_id=…, capabilities={mud.def{initial_room_id="hall"}},
  content={mud_rooms=…}}` → `game:capability("mud"):ensure_initial_room()` →
  execute/execute_action/build_room_view/enter_room/current_room_id。
- +剧情：`local kit=mud_story.wire()` 同传 `mud.def{story_kit=kit}` 与
  `mud_story.def{kit=kit}`（requires={"mud","story"}，排注册数组末位）；每会话每桥
  恰一只 kit（耗材；restore 重新 wire）。
- +时钟：`mud_clock.wire()` 同传 mud.def{clock_kit=…} 与 mud_clock.def{kit=…}；
  时辰条件/冷却/advance_time 经 clock 能力冻结面，clock_changed 由 clock 入口发布。
- +资源：`mud_resources.wire{effects=true}` 同传 mud.def{resources_kit=…} 与
  mud_resources.def{kit=…,effects=true}（requires={mud,inventory,wallet,rules}）；
  transact 效果 {type="transact", rule={conditions?,effects}} 全权委托 rules:apply；
  blocked → interact blocked 携原码；通知异常 → pending_rule 恰一次恢复。
- 后续批登记（Phase 2，不实施）：浮点域钳制、time_keys receipt 补齐、mud→story 旗标
  回写（已于 §6 v2 修订实施——共享根双向一致，登记移除）、journal 时钟戳、世界事件
  （explore 保持 stub）、多 transact 同交互对象的恢复
  标记按首个 transact 计（pending_rule 形状仅 {key}，合同 §7/§8 冻结）。
- 维护：run_tests.lua 清单变更须同步 verify_optional_mud.py 的 BASELINE_FILES/
BATCH_FILES/BASELINE_MIN_TESTS（当前 728）。

## 6. 修订（2026-11-22 第二批：mud_story 组合旗标一致性契约 v2）

修订原因（ask 复核结论）：§4 已知边界「mud→story 旗标方向不可见（桥单向 story→mud，
①c 正向实测反向不可见）」与组合游戏同一旗标语义矛盾，且核查确证属缺陷而非命名
空间差异——legacy 单根 state.story.variables（kernel/state.lua:92-104：mud
set_story_flag/clear_story_flag 效果经 ports.flags.set/clear=state_mod.set_flag/
clear_flag 写 story 根并发布 story_state_changed；story has_flag 谓词严格读与 mud
条件宽松读同根异读，kernel/story_predicates.lua:3-7 对齐 C# StoryStatePredicates.cs
/MudActionRuleService.cs 的共享状态语义）在 multi 分节化（mud 节 flags/story 节
variables）后丢失 mud→story 方向；旗标语义所有者即 story（效果名 set_story_flag），
不存在「独立旗标本属不同命名空间」的约定证据，故按最小一致性契约强对齐（合同
§B 修订，唯一规划源以合同 §B 为准）。

契约 v2 内容（合同 .zcode/optional-mud-contract.md §B 逐条）：
- B1 组合会话旗标共享根链接：桥 setup 期把 mud 节 flags 重指向 story 节 variables
  同一张表（story 节=语义所有者根）；mud 置/清→story 谓词/表达式/分支可见，story
  置/清→mud 条件/视图/执行可见。纯 mud/纯 story（未组合桥）节内私持零变；
  mud/story 纯模块零改动零互相 require，桥 require 白名单不变。
- B2 事件面零参与：v1 的 story_state_changed 镜像监听器移除（源侧发布行为零变，
  恰一次）→ 零递归零重复通知；监听器异常（含 options.listeners 先注册）与重入
  不半同步（旗标写先于发布+同表结构共享，异常只中断通知不中断状态）。
- B3 语义区分保持：story 严格 ==true 读点与 mud 条件适配器读点不动；共享根只存
  boolean true（两侧存档校验冻结，非 boolean 仍 save_invalid）；宿主非 boolean
  只读基础变量走 story 表达式变量通道不进根。
- B4 恢复并集对账：桥 load_data（回填拓扑序最后执行）两侧旗标并集后重建链接；
  同档一致档恢复后两侧一致、恢复零事件（无事件重放）；矛盾档（v1 期旧单向档）
  并集修复不丢状态（来源=story 语义所有者，mud 独有键并入、story 独有键补齐，
  不拒绝——搁浅合法旧档与静默丢状态均不可取）。
- B5 原单向断言精确更新并记录：tests/test_multi_mud_bridges.lua ①c「镜像单向性…
  mud set_story_flag 效果不回写 story 节」→「镜像双向性…mud set_story_flag 效果
  回写 story 节（v2 共享根修订）」（flags_view().lever_pulled == nil → == true，
  用例数不变）；fixture tests/fixtures/multi_mud.lua F.mirror_gate 注释中「镜像
  单向可见性」措辞随之过时（数据与断言不涉方向，零行为影响；fixture 属本批禁改
  清单，仅在此记录措辞漂移）。tests/test_multi_mud.lua ①b mud_story require
  白名单静态扫描不变仍绿（桥 require 零变化）。

交付物（本批确切文件）：kernel/multi/mud_story.lua（v2 独占改造：setup 链接
link_flag_root + load_data 并集对账重建，wire/def/story_port 形状零变）、
tests/test_mud_story_consistency.lua（新，14 用例：①a 静态守卫零新依赖/事件面零
参与；②a mud→story 谓词与表达式分支可见；②b story→mud 条件/视图/执行可见；
②c 双向清旗标；③a 共享根恒 boolean true 两侧键集一致；③b 严格语义不破+宿主
非 boolean 变量不进根；③c 存档校验不削弱；④a 同档一致恢复+恢复零事件+链接存活；
④b 矛盾档并集修复三形态；⑤a 监听器异常不半同步双向；⑤b 重入门闩拒绝不半同步
双向；⑤c 重复事件幂等恰按源发布数；⑤d 双会话隔离；⑤e 纯模块私有不变）、
tests/run_tests.lua（只追加接线一行+批注，旧 47 条目逐字未动）、
tests/test_multi_mud_bridges.lua（仅 ①c 按新契约精确更新）、
.zcode/verify_mud_story_consistency.py（新）、.zcode/optional-mud-contract.md（§B
修订追加）、本文件（头部状态+§6）。其余 kernel/multi/mud.lua、kernel/multi/story.lua
及全部禁改文件零改动（mtime 窗口证据：本批窗口 2026-11-22 16:0x 起，基线快照
全部文件 mtime ≤ 15:38）。

验收证据（全部本会话实跑）：
- 集成前基线复认：`python -I scripts/run_tests.py` → `TESTS-PASS 769 FAIL 0`。
- 定向调试：lupa 单文件驱动复刻 ④a 恢复全链路与 ②a 装载门（发现 DOC 缺
  F.shrine flow 目标段 shrine_seg → content_invalid，补段后绿；监听器传参须为
  函数数组），tests/test_mud_story_consistency.lua 14/14 绿。
- 全量公共入口（集成后）：`python -I scripts/run_tests.py` → `TESTS-PASS 783
  FAIL 0`（exit 0）＝ 769 基线零回退 + 本批新增 14。
- 终版编排：`python -I .zcode/verify_mud_story_consistency.py` →
  `MUD-STORY-CONSISTENCY-PASS pass=783 fail=0 baseline_min=769
  baseline_segments=47/47`（batch tests/test_mud_story_consistency.lua: 14 pass
  0 fail；exit 0；日志 .zcode/mud-story-consistency-stdout.log/-stderr.log）。
- 编排拒绝规则负向复核（合成输出，evaluate 纯函数）：行首 [FAIL]/缺段/FAIL>0/
  低于基线 769/专项未执行/运行器异常退出六类全部非零拒绝。

已知边界（更新 §4 末条登记）：「mud→story 旗标方向不可见」已由 v2 取代（组合
会话双向一致）；余项不变（时间桥浮点超域、set 通知错误重放、journal 时钟戳、
世界事件 stub）。§5 后续批登记中「mud→story 旗标回写」已标注移除（§6 v2 实施）。
