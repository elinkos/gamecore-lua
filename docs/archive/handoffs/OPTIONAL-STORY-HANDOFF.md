-- OPTIONAL-STORY-HANDOFF.md -- 可选 story 能力批交接（2026-11-22，GLM剧情模块执行者）。
-- 合同：.zcode/optional-story-contract.md（评审 approved，评审保留意见①②已按下文处置）。
-- 状态：已交付并验收。终版编排实跑 `python -I .zcode/verify_optional_story.py` →
--   `OPTIONAL-STORY-PASS pass=635 fail=0 baseline_min=606 baseline_segments=39/39`（exit 0）。

## 0. 批次概述

把 legacy 剧情（对白/选择/分支/jump/旗标/挂起恢复）接入 kernel/multi 为可选 story 能力：
执行内核 verbatim 提取、装载子集提取、能力组装，legacy 两侧降为适配器/委托（单源，非复制）。
multi 侧会话独立无 mud/clock/time_keys/resources（内容仅 story 文档）；requires={}。

## 1. 交付物（确切文件）

新增：
- kernel/multi/story_machine.lua —— 提取的剧情执行内核（仅 require kernel.util）。
  常量/纯函数 verbatim：MAX_EXECUTED_STEPS=100000(:31)、interpolate(:37)、
  frames_to_cursor(:56)、prompt_id_for(:65)、frames_from_cursor(:78)。
  machine.new(ports)(:418) 五端口校验缺一 invalid_argument（PORT_NAMES :151）；when 分派
  dispatch_when(:174)：nil/非表→false、kind="pred"→evaluate_when 端口、kind="expr"→
  eval_expr 端口（返回 nil→fail invalid_argument"本引擎不支持表达式 when"）、其余→false。
  exec_step(:198)：机器只拦 "log" 走 on_log(:246)，其余整支交 exec_command 端口(:251)；
  jump 防御复查后 mark_completed(:292) + 整栈换段。advance(:302)：预算每步执行前检查计数、
  超限 fail("story_budget_exceeded")；栈空 mark_completed(:341) + ectx.runtime=nil(:343)。
  M.start(:351)/M.reply(:371)/M.advance(:410) 均校验 ectx.ports。机器零事件零状态写入
  （唯一写入面=ectx.runtime）；senv 原样透传不读不写。
- kernel/multi/story_content.lua —— story 文档装载 + 注入式注册表（仅 require
  kernel.util+kernel.expr）。Checker(:42 供委托方复用)、load_when(:132 双格式：字符串
  when 且 allow_expr=true → pcall(expr.parse,{source="story_when"}) 归一 {kind="expr",
  ast}，失败折叠 "expr 解析失败：…（位置）"；旧 ["pred",…] 路径 verbatim)、
  load_step(s)(:194/:215，命令注册表化)、load_story(:312)、check_jump_targets(:352)、
  M.load(:382 唯一入口：opts.preds/preds_text/commands/commands_text/allow_expr 必注，
  opts.checker 可选外部收集器；无外部 checker 时聚合 fail("content_invalid")，
  消息格式=原 content_loader.lua:742-746）。
- kernel/multi/story.lua —— story 能力（require 白名单：util/session_state/story_machine/
  story_content/expr）。M.def(:96)：name="story"、version=1、requires={}；options 六冻结键
  之外未知键 invalid_argument；step_budget def() 期校验；表入参深拷贝快照；宿主桥与内建
  同名拒绝（内建语义冻结）。setup(:229)：content.story_segments 缺失/非表 invalid_argument；
  装载注册表=内建+桥（支持清单文本=内建声明序+桥名字节序）；挂起节 {variables,completed,
  last_story_id,runtime}；warnings 经 ctx.log.warn。五端口：evaluate_when（内建严格
  boolean true 读节内 variables / 桥严格 boolean）、eval_expr（build_expr_env：节内 flags
  覆盖宿主 variables，predicates/arity=内建+桥，零写 API；EXPRT_* 原样冒泡）、
  exec_command（set_flag/clear_flag 落节+发布 story_state_changed；其余交桥；未知
  invalid_argument）、mark_completed（completed+last_story_id+发布）、on_log（文本写通用
  输出缓冲+发布 story_log {segment_id,text}，segment_id 经闭包 ectx.runtime 读机器独占
  活表——jump 换段后即新段）。machine_call：pcall 包裹+ectx.runtime 同步回私有节+原样
  error(outcome,0) 重抛（错误路径同步不丢——"中断不吞运行时"，见 §3.5）。
  handle API：start/reply/pending_prompt/is_busy/is_segment_completed/last_story_id/
  flags_view（深拷贝只读）；save_data/validate/load_data（见 §3.2）。
- tests/fixtures/multi_story.lua —— 剧情文档（DOC_MAIN/PRED_FORM/EXPR_HOST/BRIDGE/
  TIMEKEY/LOOP/LONG + DOC_BAD_*×5）与桥工厂（跨会话谓词桥/命令桥/异常注入桥），纯数据。
- tests/test_multi_story.lua —— 29 用例（分组见 §4）。
- tests/run_tests.lua —— 只追加（注释块 + "tests/test_multi_story.lua" 一条，无删改）。
- .zcode/verify_optional_story.py —— 终验收编排（本文件 §4）。

允许修改（委托改造，公共面冻结）：
- kernel/story_engine.lua —— 降为 legacy 端口适配器：M.MAX_EXECUTED_STEPS/interpolate/
  frames_to_cursor/prompt_id_for/frames_from_cursor 直接转发机器；五端口 per-call 装配
  （set_time_key 分支需闭包 content 做目标段校验；log 分支保留仅为原五支完整复刻，经机器
  拦截后不可达）；eval_expr 端口返回 false（§3.4）；machine_call pcall+同步+原样重抛。
  M.start/M.reply 签名与语义零变；init.lua:223,268-275,364、save_service.lua:83,255,268、
  mud_engine.lua:441 与 606 测试零改动即兼容（实测）。
- kernel/content_loader.lua —— story 子集移出后委托 story_content.load（共享 Checker 注入，
  allow_expr=false；M.STORY_COMMANDS 值升级为 {arity,check} 描述表、文案经
  M.STORY_PREDS_TEXT/M.STORY_COMMANDS_TEXT 新常量逐字节保留）；mud/config 装载与
  resolve_references 的 mud/config 引用校验留守；story jump 目标校验随子集在
  story_content.load 内完成（不再重复，避免同因双报）。M.load/M.STORY_PREDS/
  M.STORY_COMMANDS/M.CONDITION_TYPES/M.EFFECT_TYPES/M.FLOW_TYPES/M.EXHAUSTED_BEHAVIORS/
  M.COOLDOWN_BEHAVIORS 签名零变（实测 606）。

## 2. 禁改文件 diff 为空证据

本会话无 VCS，以 mtime 快照核对（`stat -c "%y %n"` 实跑）：禁改清单全部文件
（kernel/init.lua、state.lua、story_predicates.lua、time_keys.lua、clock.lua、
save_service.lua、mud_engine.lua、mud_conditions.lua、util.lua、kernel/expr/*、
kernel/multi/{capability,game,session_state,save_sections}.lua、kernel/multi/resources/*）
mtime 均 ≤ 2026-11-22 11:00:43（上一批次遗留）；本批写入时间戳恰为允许清单六个文件
（story_machine 11:40 → story_engine 11:42 → story_content 11:44 → content_loader 11:45 →
story 11:47 → run_tests 11:54）＋新增测试/.zcode 文件。禁改文件本会话零写入。

## 3. 合同偏差登记（§A 增补；均为实现期真实发现，非削弱）

1. 【适配同步点细化】机器对 ectx.runtime 的赋值同步必须覆盖【错误路径】：原
   story_engine.start 在 advance 之前就写 state.runtime（606 [预算⑰]/[预算⑱] 钉定
   story_budget_exceeded 中断后 ctx.state.runtime 非 nil——"中断不吞运行时"）。适配方
   （story_engine.lua 与 story.lua 的 machine_call）一律 pcall 包裹 → 同步 →
   error(outcome,0) 原样重抛；错误对象 {code,message} 表原值透传（无转译无包装）。
2. 【load_data 需要】合同 §4.3 "load_data 不需要"与存档形状存在真实冲突：save_data 的
   runtime 是游标形态 {segment_id,cursor,pending}（=save_service.lua:81-87 形状冻结），
   save_sections 整节替换后若不重建帧栈，恢复会话的 pending_prompt/reply 全部不可用
   （frames 为 nil）。已实现 handle.load_data 对账重建（frames_from_cursor 复用、
   executed_steps 置空→恢复重计）。save_sections 本就按"对账重建"设计 load_data
   （save_sections.lua:7-9），属合同文字与机制错位，实现取功能正确一侧。
3. 【on_log 落面】"log 文本插值后经 on_log 写节并发布"的"写节"按通用输出缓冲实现
   （session_state.append_output）：save_data 形状冻结无日志位，写私有节会造成
   save/restore 静默丢数据陷阱；通用输出缓冲本就明示"不参与存档"。事件承载
   {segment_id,text}（§9 冻结）。
4. 【legacy eval_expr 端口返回 false 而非 nil】原 story_predicates.evaluate 对
   kind~="pred" 一律 false（含 kind="expr"）；若适配器按"不支持"约定返回 nil，机器会转
   fail invalid_argument——行为漂移。返回 false 逐字复刻原语义（606 无 kind="expr"
   驱动用例，此为保证项）。
5. 【注入面扩展】story_content opts 增加 preds_text/commands_text（未知谓词/命令的
   "支持：…"清单文本）：错误文案含声明序，注册表 pairs 遍历无序无法推导，为保 606 逐字节
   文案必须显式注入。preds 值支持 {arity=N,string_args=bool} 描述表（数字形式=legacy
   parity 恒检查 args[1] 非空字符串；string_args=false 供宿主谓词携带非字符串实参）。
   commands 描述表 {arity={min,max}, check=fn|nil}（check 优先逐字节文案；仅 arity 时
   泛化计数校验）。story.def 增加未知键拒绝与桥同名覆盖拒绝（内建语义冻结，expression.lua
   工厂形状先例同径）。
6. 【聚合顺序】story jump 目标校验随子集移入 story_content.load（先于
   resolve_references 的 mud 引用校验）：混合错误场景聚合消息内的段落顺序与原实现不同
   （原：mud 引用→story jump→config 引用；现：story jump→mud 引用→config 引用）。
   单子系统错误消息逐字节不变（606 实测零改动）；评审保留意见①（"同坏"场景聚合）经
   opts.checker 注入方案彻底解决——story 错误汇入同一 Checker、同一次聚合 fail，
   非"只报 story"。
7. 【文案】机器预算参数错误消息 "engine_ctx.step_budget 必须…"→"ectx.step_budget
   必须…"（606 无钉定；grep 核实）。

## 4. 验收证据（全部本会话实跑）

- 基线：`python -I scripts/run_tests.py -q` → `TESTS-PASS 606 FAIL 0`（改造前实跑）。
- 定向调试（临时 runner 复刻 run_tests.lua 前置，不触公共入口）：
  - 适配器落盘后 story/mud/save 全消费方 17 文件 → TARGETED-PASS 113 FAIL 0；
  - content_loader 委托落盘后 legacy 全消费方 17 文件 → TARGETED-PASS 196 FAIL 0；
  - 专项 test_multi_story.lua → 29 PASS 0 FAIL（含测试自身 prompt_id 预测修正与
    ③f 限额用例的实际触发边界校准）。
- 终验收编排（终版脚本，公共入口恰一次）：
  `python -I .zcode/verify_optional_story.py` →
  `TESTS-PASS 635 FAIL 0`、`batch tests/test_multi_story.lua: 29 pass 0 fail`、
  `基线分段：39/39`、`OPTIONAL-STORY-PASS pass=635 fail=0 baseline_min=606
  baseline_segments=39/39`、exit 0。（编排期另跑过两次确认：首跑 633/27，随后仅将批内
  计数从裸子串改为精确行首匹配、并补 ③e/③f 两用例，终跑 635/29。）
- 验收脚本负路径（合成输出纯解析，8/8）：行首 [FAIL]→拒、异常缺段→拒、专项段内
  [FAIL]→拒、FAIL>0→拒、低于基线 606→拒、运行器异常退出→拒、全绿→过、
  用例名内嵌 "[FAIL]" 字样不误伤（行首判定精确）。

tests/test_multi_story.lua 29 用例分组（合同 §11 九组 + 附组）：
①a 独立性（清缓存→require→new_game/save/restore 全程 FORBIDDEN_LEGACY 十键 nil）
①b 双会话隔离（私有节/旗标/事件互不串；B 独立推进不受 A 挂起影响）
②a 执行语义（对白→choice→表达式分支→jump→完成；占位符插值；prompt_id 确定性；忙态
   start blocked；stale_prompt/invalid_choice/not_waiting result 表；段不存在 invalid_argument）
②b 旧 pred 形式 branch 行为同现状
③a allow_expr_when=false 装载 content_invalid（能力级+legacy 委托同参）；缺省开启可跑
③b 坏表达式 content_invalid 且消息含 when 路径
③c 运行期 EXPRT_VAR_UNKNOWN 原样冒泡
③d 表达式不成立走 fallback
③e 表达式短路：and 左假不评右（宿主桥零调用零异常）
③f 表达式冻结限额：超节点/超源长装载期折叠 content_invalid（story 侧不放宽不覆写）
④a 宿主基础变量（表形式）进 expr env
④b 宿主变量函数形式；when 求值不改写 flags（只读）
④c 静态守卫：三新文件 require 白名单 + 无动态执行通道
⑤a 未注入而内容使用 → content_invalid（未知谓词/未知命令/限时命令显式拒绝，不吞）
⑤b 桥注入后可用（跨会话谓词桥命中+宿主命令桥写入，调用计数恰一）
⑤c 宿主桥查询异常原样冒泡（host_query_failed 不转译）
⑤d 装桥后限时命令可用（set_time_key/has_time_key 经桥）
⑥a 推进中 save→restore：pending_prompt 一致、原 prompt_id 续推（挂起默认可入档）
⑥b 完成态/空节往返
⑥c 坏档逐条（code==save_invalid 消息含字段名）：未知段 completed/变量非 boolean/
   completed 非 true/last_story_id 未知段/runtime.segment_id 未知段/cursor 非数组/
   空数组/条目非表/index 非整数/末端越界/pending.kind 不一致/陈旧 prompt/pending 缺失/
   嵌套游标 via 越界/祖先 index 越界/父步骤非 choice/branch/未知节/节版本不符
⑦a 默认预算 100000 截断 jump 自环；中断不吞运行时
⑦b step_budget 覆写生效 + def() 期非法覆写 invalid_argument
⑦c 预算不入档：恢复后从 0 重计（同预算 2 续推三步后恰超限）
⑧ 事件：story_state_changed（set/clear/completed 各一）+ story_log 到达；无 clock_changed；
   payload 形状断言
⑨a 复用证据（静态）：story_engine 转调机器、content_loader 委托装载器（allow_expr=false）、
   story 复用机器+装载器、五端口在场
⑨b 能力形状：name/version/requires 冻结；def 期形状校验（未知键/step_budget/桥同名）
附a machine.new 五端口缺一 invalid_argument
附b 机器零事件零状态写入：log 拦截走 on_log、其余交端口、pred 分派、jump mark_completed、
   完成清栈 ectx.runtime=nil；eval_expr 返回 nil → invalid_argument
附c 机器常量/游标/prompt_id 函数面与 legacy 同源

## 5. Phase 2 登记（不在本批）

① time_keys 多游戏化：先做通用 clock/timed-keys 能力（纯 multi 实现，不 require legacy），
  再经 options.predicates/commands 桥为 story 注入 has_time_key/set_time_key（本批已留
  声明性探针与桥位，⑤d 验证桥形状）；不得为复用拖入 kernel.clock/kernel.state。
② 资源桥能力化：仿 kernel/multi/resources/expression.lua 把宿主桥升级为显式注册可选能力。
③ content_loader 其余子集（mud/config）向注入式装载收敛。
④ 可选：story_log 的持久化面（当前事件承载+输出缓冲，不入档）如需落档须修订 save_data
  形状（合同冻结项，本批不动）。
