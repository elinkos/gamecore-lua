-- OPTIONAL-TIME-HANDOFF.md -- 可选 clock/time_keys 能力与限时剧情组合桥批交接
-- （2026-11-22，最终集成者）。
-- 合同：.zcode/optional-time-contract.md（唯一规划源；§8/§9 为集成者串行范围）。
-- 状态：已交付并验收。终版编排实跑 `python -I .zcode/verify_optional_time.py` →
--   `OPTIONAL-TIME-PASS pass=728 fail=0 baseline_min=666 baseline_segments=42/42`（exit 0）；
--   全量公共入口实跑 `python -I scripts/run_tests.py` → `TESTS-PASS 728 FAIL 0`（exit 0）。

## 0. 批次概述

把 kernel/clock.lua（逻辑时钟）与 kernel/time_keys.lua（限时剧情）接入 kernel/multi 通用
底座为可选能力，并补齐组合桥：任务 A 提取零依赖纯日历 kernel/calendar.lua（反分叉单源，
先例 kernel.expr）+ kernel/clock.lua 委托化（行为零变化）+ kernel/multi/clock.lua 可选
clock 能力（requires={}，clock-only 会话独立运行）；任务 B kernel/multi/time_keys.lua 可选
限时能力（requires={"clock"} 显式依赖，运行态/清扫/确认/存档转换逐条对齐 legacy）；集成者
串行补 kernel/multi/story_time_keys.lua 组合桥（story.def 词表注入 + clock_changed 只清扫
不排空 + 宿主显式 drain）与接线/验收编排。日历配置本批不支持（def 拒一切 options），
12/30/12 与起始辰时为既有冻结语义（kernel/clock.lua:9-12/32-39）。

## 1. 交付物（确切文件）

任务 A（并行批，文件集独占）：
- kernel/calendar.lua（新）—— 纯日历算术单源，零 require（连 util 都不 require）。
  冻结面=常量 8 项（TIME_SLOTS_PER_DAY/DAYS_PER_MONTH/MONTHS_PER_YEAR/DAYS_PER_YEAR/
  SLOT_NAMES/SLOT_NAMES_CN/SLOT_INDEX/DEFAULT_START_SLOT）+函数 8 项（total_days/
  absolute_slots/set_total_days/advance_days/advance_time_slots/advance_years/slot_name/
  slot_name_cn），语义逐行对齐 kernel/clock.lua:58-107；set_total_days 自 legacy 局部助手
  升公共；专名「江湖」零出现。
- kernel/clock.lua（委托化，合同 §2.3 授权的唯一 legacy 改动）—— 常量/SLOT 数据引用
  calendar 单源，17 个公共成员/错误码 save_invalid·invalid_argument/全部消息逐字保留；
  from_record/new/record/view 原样。legacy 消费方（state/story_engine/time_keys/mud_engine/
  init/save_service/content_loader）零改动。
- kernel/multi/clock.lua（新）—— 可选 clock 能力：def 拒一切 options（nil/空表通过）；
  requires={}；节 "clock" 持四字段记录；handle 冻结面=离线 5 面（snapshot/view/
  from_record/advance_days_copy/absolute_slots，零事件）+ 活时钟三入口（advance_days/
  advance_time_slots/advance_years，每次成功恰发一次 clock_changed {}，amount=0 亦发）+
  save/validate/load（load 期零事件零副作用）；require 白名单恰 {kernel.util,
  kernel.multi.session_state, kernel.calendar}。
- tests/test_multi_clock.lua（新，任务期独立定向运行，本批接线）—— 10 用例。

任务 B（并行批，文件集独占）：
- kernel/multi/time_keys.lua（新）—— 可选限时能力：requires={"clock"} 缺注册即
  unknown_capability；setup 经 ctx.capability("clock") 捕获冻结面；节 "time_keys" 持
  key→entry 映射（节表每调用现取防 restore 整节替换失效）；set（started_at=snapshot、
  deadline=from_record+advance_days_copy 整日推进时辰不变、同 key 整体替换、零事件）/
  remove/has（零事件）/check_expired（严格 >、deadline 总时辰数+key 字节序稳定排序、
  空白 target 就地删+恰一次 cleared、有目标可重复返回）/acknowledge（三元组、重设后旧
  确认失效）/entries_view/save_data/validate/load_data（不重算 deadline、零发布零副作用）
  逐条对齐 kernel/time_keys.lua:80-287；require 白名单恰 {kernel.util,
  kernel.multi.session_state}（禁 calendar/clock/time_keys）。
- tests/test_multi_time_keys.lua（新，任务期独立定向运行，本批接线）—— 22 用例。

集成者串行批（本批）：
- kernel/multi/story_time_keys.lua（新）—— 限时剧情组合桥（合同 §8；装配范式=
  story_resources.lua:1-15/315-356，kit 一次会话耗材守卫）。require 白名单恰
  {kernel.util, kernel.multi.session_state}（story/clock/time_keys 经 ctx.capability
  黑盒注入，零源文件 require）。wire() 产 kit（predicates：has_time_key/not_has_time_key
  arity 1 严格 boolean 直 delegate time_keys:has；commands：set_time_key{arity={2,3}}
  目标段存在性校验→time_keys:set→无条件发布 {time_key,set=true}、clear_time_key
  {arity={1,1}} remove 成功才发布；两命令不设 receipt 钩子=幂等重执行安全）。桥 def
  requires={"story","time_keys"} 排注册数组末位。handle：check_expired（清扫+按序入队+
  同 key 去重，init.lua:55-64 parity）、drain（先收集；story:is_busy()→不抢即停；按序
  story:start→completed→acknowledge（真实完成才确认）→prompt/blocked→键保留停→抛错→
  status="failed" 键保留，init.lua:349-380 逐条 parity，返回 {ran,pending}）、acknowledge
  （透传三元组）。订阅 clock_changed 只清扫入队禁自动排空（init.lua:66-71 parity）；
  setup 期不做初始清扫——读档后首次清扫由宿主首个 drain/check_expired 前置收集实现
  （§8.4，load_data 零事件约束下的等价口径）。待处理队列仅在 handle 闭包内存不入档
  （legacy _pending_timed 同径）；无状态节 "story_time_keys" 恒空（save_data→{} /
  validate 拒非空 / load_data 清-重填，范式 story_resources.lua:401-447）。
- tests/test_story_time_keys.lua（新）—— 组合端到端 30 用例（见 §4）。
- tests/run_tests.lua —— 只追加接线三行（test_multi_clock/test_multi_time_keys/
  test_story_time_keys，清单末位），旧 42 条目逐字未动。
- .zcode/verify_optional_time.py（新）—— 验收编排（对齐 verify_optional_story.py 模式：
  公共入口恰一次运行 + 解析检查，见 §4）。
- 本文件。

## 2. 禁改文件 diff 为空证据

非 git 仓库，以本批工作窗口 mtime 界定（本批窗口：任务 A/B 13:41-13:50、集成者
14:13-14:18，2026-11-22；更早的当日改动属 optional-story/story-resources/
story-command-recovery 前序批）：
- kernel/legacy：仅 kernel/clock.lua 在窗口内被改（13:41:49，合同 §2.3 委托化授权）；
  kernel/calendar.lua 为窗口内新文件。kernel/{time_keys,init,state,mud_engine,
  mud_conditions,save_service,story_predicates,util}.lua mtime 均 ≤ 2026-11-21；
  kernel/{story_engine,content_loader}.lua 窗口前最后一次改动为 11:42/11:45（前序批），
  本批零改动。行为级证据：全量 728 绿含 test_clock/test_time_keys×4/test_story×5 等
  legacy 回归段（委托化零行为变化）。
- kernel/multi 既有文件：capability/game/save_sections（05:12-05:14，multi-game 批）、
  session_state（11-21）、story_machine/story_content/story/story_resources（前序批
  11:44-12:48）均不在本批窗口 → 零改动。
- 十键守卫零改动：tests/test_multi_game_integration.lua:31-36 与 tests/test_multi_story.lua:
  22-28 的 FORBIDDEN_LEGACY 恰为十键（kernel.calendar 不在其列），本轮实读原文一致，
  且两文件 mtime 均在本批窗口外。
- 任务互证：任务 A/B 报告确认双方未改对方文件集与 run_tests.lua；run_tests.lua 三条
  新增行外逐字未动（只追加）。

## 3. 合同偏差登记（§A 增补；均为实现期真实发现，非削弱）

- §A1（§8.2 必要适配，已实现并测试）目标段存在性检查的 multi 形状适配：合同原文
  "ctx.content.story_segments[target] 必须存在（story_engine.lua:76-80 parity）"按
  legacy 形状（name→segment 映射直查）书写；multi story 的 ctx.content.story_segments
  实为原始剧情文档 {version=1, segments=[…]}（name→segment 装载注册表在 story setup
  内部、不经 handle 外露）。若按字面直查，任何 set_time_key 带目标都误报「目标段不存在」
  （定向调试实测复现：err.code=invalid_argument）。桥实现 segment_exists(story_time_keys
  .lua)：doc.segments 为表时按 seg.name 扫描数组判存在（与装载器接受的段名集合精确
  一致），否则兼容 name→segment 映射直查形态——语义等价 legacy story_segments[target]，
  消息逐字保留「set_time_key 的目标剧情段「%s」不存在。」。测试 ⑤/⑥/⑥b 覆盖正负向。
- §A2（§1.3 范式沿用，非偏差）桥存档节：合同 §8 未显式规定桥自身节；按 §1.3 指明的
  story_resources.lua:401-447 "无状态节存档" 范式实现恒空节（save_data→{}/validate 拒
  非空/load_data 清-重填），坏节拒绝有测试（⑰ 桥节非空 → save_invalid）。
- §A3（任务 A 建议，静态扫描口径）require 静态扫描须用 "([%w%._]+)"——旧
  "([%w%.]+)" 模式对下划线模块（session_state）整条 require 漏扫；本批 ①a/任务 B ①c
  均已按此口径。
- 无削弱：666 基线断言逐项保留（verify 编排 BASELINE_FILES 42 段 + BASELINE_MIN_TESTS
  666 + 精确行首 [FAIL]/加载失败标记匹配，全部拒绝规则自 verify_optional_story.py 原样
  移植）。

## 4. 验收证据（全部本会话实跑）

- 定向调试（lupa 单文件驱动，run_tests.lua 同款宿主适配：io.write 重定向 + 双模式
  package.path + READER.read 注入）：tests/test_multi_clock.lua → 10 pass 0 fail；
  tests/test_multi_time_keys.lua → 22 pass 0 fail；tests/test_story_time_keys.lua →
  30 pass 0 fail。
- 组合端到端 30 用例覆盖 ask 清单：静态守卫与加载隔离（legacy 十键/资源族/story 源文件/
  clock 族零连带；专名 grep=0）；三种会话（clock-only / clock+time_keys / 四能力组合）；
  查询与命令注入可选未装显式拒绝（content_invalid×3 + 纯 story 对照）；谓词 E2E
  （pred 数组 + expr 字符串双向）；命令语义（started_at=快照/deadline 整日推进/set 无条件
  发布/clear 存在才发布/target 缺失 invalid_argument 不写键零事件）；clock_changed 只清扫
  不排空；严格 >（相等不过/+1 触发，能力面与 drain 面与恢复面三处）；稳定排序（deadline
  序 + key 字节序平局）；无目标就地删+恰一次 cleared（字节序）+有目标保留可重复；
  busy 不抢（提示不被打断）；失败保留可重试；挂起确认（drain 不删键、宿主回应完成后
  显式 acknowledge 恰删）；三元组与重设旧确认失效；通知异常不误删（set 通知抛错=键已
  提交保留+游标停留；ack 通知抛错=真实完成删除不回滚、挂起键不受影响）；防重入
  （segment_completed 回调栈内 drain→story_reentry、键保留、空闲后重试成功）；重复排队
  去重（两次 clock_changed 恰派发一次）；存读往返（恢复全程零事件、先全节恢复再扫描
  派发、恢复期间不执行剧情、deadline 不重算证据）；坏档逐条（limit_days/重复 key/
  started_at 范围/target 类型/clock 未知键/范围/桥节非空/节 version/record version/
  未知节/缺节/game_id）；加载回调失败整体弃置（探针 load_data 抛错原样重抛、同档正常
  复原）；时钟溢出（负数/小数/NaN 拒绝零事件、2^60 整数推进往返保形、1e10 年级期限
  严格 > 成立、超双精度往返保形）；双会话隔离（共享 def 实例 + kit 耗材守卫 + 跨
  game_id 拒绝）。
- 全量公共入口恰一次：`python -I scripts/run_tests.py` → exit 0，
  `TESTS-PASS 728 FAIL 0`（666 基线 + 62 新增 = 728，只增不减）。
- 编排验收：`python -I .zcode/verify_optional_time.py` → exit 0，
  `OPTIONAL-TIME-PASS pass=728 fail=0 baseline_min=666 baseline_segments=42/42`，
  batch 三行 10/22/30 pass 0 fail。
- 验收拒绝路径非零证据（合成输出解析回归，不运行 Lua）：空输出喂 evaluate() →
  problems=45（42 缺段+缺汇总+低于基线+无专项）、found=0 → OPTIONAL-TIME-FAILED 路径
  exit 1；行首 [FAIL] 与「测试文件加载失败」均为精确行首正则匹配。

## 5. 宿主用法与维护说明

- clock-only：`multi.new_game{game_id=…, capabilities={clock.def{}}}`；限时无 story：
  capabilities={clock.def{}, time_keys.def{}}；组合：先 `kit = story_time_keys.wire()`，
  注册数组 `{clock.def{}, story.def{predicates=kit.predicates, commands=kit.commands},
  time_keys.def{}, story_time_keys.def{kit=kit}}`（桥末位；kit 一次会话耗材，restore
  重新 wire）。清扫排空宿主驱动：时钟推进/读档后调
  `game:capability("story_time_keys"):drain()`；挂起剧情回应完成后
  `:acknowledge(item.expired)`；事件回调内禁 drain（clock_changed 只入队）。
- 维护：后续批次调整 tests/run_tests.lua 清单须同步 .zcode/verify_optional_time.py 的
  BASELINE_FILES/BATCH_FILES/BASELINE_MIN_TESTS（BASELINE_MIN_TESTS 同步集成前实测基线）。
- 遗留：无。本批无未解决阻塞。
