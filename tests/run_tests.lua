-- tests/run_tests.lua -- 纯 Lua 测试运行器入口。
-- 由 scripts/run_tests.py 在 Lua 5.1（lupa）中执行；也可用任意 Lua 5.1 解释器直接 dofile。
-- 测试宿主可以用 io（宿主适配层），kernel/ 内的代码不允许。

local H = require("tests.helpers")

-- 从本文件位置推导项目根（不依赖 CWD）：tests/run_tests.lua 的上一级是 lua-rpg/。
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = source:match("^(.*)[/\\][^/\\]+$") or "."
ROOT = tests_dir:match("^(.*)[/\\][^/\\]+$") or ".."

package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local json = require("tests.lua_json")

-- 供各测试文件读取真实内容 JSON 的工具。
READER = {}

function READER.read(path)
    local abs = ROOT .. "/" .. path
    local file = io.open(abs, "r")
    if not file then
        error("测试读取内容失败：找不到 " .. abs)
    end
    local text = file:read("*a")
    file:close()
    return text
end

function READER.decode(path)
    return json.decode(READER.read(path))
end

io.write("== lua-rpg 纯 Lua 测试（宿主: " .. _VERSION .. "）==\n")
io.write("项目根: " .. ROOT .. "\n")

local files = {
    "tests/test_clock.lua",
    "tests/test_content_loader.lua",
    "tests/test_mud.lua",
    "tests/test_mud_lifecycle.lua",
    "tests/test_story.lua",
    "tests/test_story_cursor.lua",
    "tests/test_save.lua",
    "tests/test_save_validation.lua",
    "tests/test_integration.lua",
    "tests/test_acceptance_semantics.lua",
    "tests/test_gui_input.lua",
    "tests/test_gui_tap.lua",
    -- interaction/剧情批（契约 interaction-story-contract.md §5 顺序：A → B → C，集成端到端最后）
    "tests/test_story_flags_jump.lua",
    "tests/test_mud_exit_cooldown.lua",
    "tests/test_story_mud_batch.lua",
    -- 集成批端到端验收（经 kernel.init 公共 API；.zcode/verify_interaction_story.py 专项）
    "tests/test_interaction_story_integration.lua",
    -- time_keys 集成批次（合同 §5 顺序：A → B → C，集成端到端最后）
    "tests/test_time_keys.lua",
    "tests/test_time_keys_save.lua",
    "tests/test_time_keys_story.lua",
    "tests/test_time_keys_integration.lua",
    -- multi_game 通用底座批次（合同 multi-game-contract.md §5，集成端到端最后；只追加不删旧条目）
    "tests/test_multi_game_integration.lua",
    -- multi_game 加固批回归（三项缺陷复现证明与守卫；只追加不删旧条目）
    "tests/test_multi_game_hardening.lua",
    -- resources 通用资源批（合同 resources-contract.md §4：R1/R2/R3 独占单测 + 集成端到端
    -- 最后；集成者只增接线，不删旧条目。文件名按合同 §5.8 追加四条）
    "tests/test_resources_wallet.lua",
    "tests/test_resources_inventory.lua",
    "tests/test_resources_transact.lua",
    "tests/test_resources_integration.lua",
    -- resources 原子提交专项（合同 resources-contract.md R3 修订 2026-11-22 §5.9：
    -- 首/中途监听器抛错全提交、首通知完整态、提交错误无半态、通知重入、跨会话隔离、
    -- 门闩复位、数值上限；只追加不删旧条目）
    "tests/test_resources_atomic.lua",
    -- 资源规则集成批（合同 .zcode/resource-rules-contract.md 2026-11-22；RESOURCE-RULES-HANDOFF.md）：
    -- 前两批独占专项 tests/test_inventory_bounds.lua（RESOURCES-HANDOFF.md §5 边界补齐批，
    -- 当时按 ask 不改公共入口、独立定向运行）与 tests/test_resource_rules.lua（合同 §4
    -- "不接入 run_tests.lua，接线归集成者"），本批作为集成接线批统一追加（只追加不删旧条目）；
    -- 随后为本批新增集成端到端（无RPG宿主条件→交易→存读→继续规则闭环、失败无副作用、
    -- 通知异常完整提交、规则/数量/未知定义/缺依赖、库存安全上限、坏档拒绝；验收编排
    -- .zcode/verify_resource_rules.py，集成端到端最后）
    "tests/test_inventory_bounds.lua",
    "tests/test_resource_rules.lua",
    "tests/test_resource_rules_integration.lua",
    -- 资源消耗批（合同 .zcode/resources-contract.md remove_items 扩展批修订 2026-11-22、
    -- .zcode/resource-rules-contract.md 负向条件批扩展 2026-11-22；RESOURCE-CONSUMPTION-HANDOFF.md）：
    -- 前两批独占专项 tests/test_resource_consumption.lua（transact remove_items 扩展，
    -- 当时按 ask 不改公共入口、独立定向运行）与 tests/test_resource_negative_conditions.lua
    -- （rules not_have_items 扩展，同上不接线），本批作为集成接线批统一追加（只追加不删
    -- 旧条目）；随后为本批新增集成端到端（无RPG宿主消耗原料→产物+货币→存读继续、
    -- 库存不足/未知/容量/溢出全计划失败零态零事件、同物品扣加顺序、内部异常回滚、
    -- 通知异常首回调见全态、重入与会话隔离、负向条件四象限；验收编排
    -- .zcode/verify_resource_consumption.py，集成端到端最后）
    "tests/test_resource_consumption.lua",
    "tests/test_resource_negative_conditions.lua",
    "tests/test_resource_consumption_integration.lua",
    -- 表达式库批（合同 .zcode/expression-contract.md 2026-11-22；EXPRESSION-HANDOFF.md）：
    -- 任务 A/B 独占专项 tests/test_expr_parser.lua（28 用例）/ tests/test_expr_evaluator.lua
    -- （22 用例，合同 §2 "接线归集成者"）+ 集成端到端 tests/test_expr_integration.lua
    -- （48 用例：facade 三签名/求值语义/§8 三文件静态守卫/限制触发/NaN-Inf 拒绝），
    -- 本批作为最终集成接线批统一追加（只追加不删旧条目）；随后为本批新增端到端
    -- tests/test_expression_integration.lua（RPG解谜/经营余额两个纯注入上下文、
    -- 会话上下文隔离、AST 重复求值无污染、恶意 AST 防御、回调副作用无回滚边界、
    -- require 白名单自扫；验收编排 .zcode/verify_expression.py，端到端最后）
    "tests/test_expr_parser.lua",
    "tests/test_expr_evaluator.lua",
    "tests/test_expr_integration.lua",
    "tests/test_expression_integration.lua",
    -- 表达式预扫预算批（合同 .zcode/expression-contract.md §C 修订 2026-11-22；
    -- EXPRESSION-HANDOFF.md §8）：kernel/common/expr/evaluator.lua scan_ast DAG 安全重写
    -- （唯一节点记忆化 + 路径环检测 + 精确最大路径深度 + 独立预扫预算
    -- max_scan_steps，缺省 4096/随 max_nodes 放大），本文件为该轮独占专项：
    -- 深共享 DAG 快速有界 / 环 / 重复节点不同深度 / 死分支非法字面量 /
    -- 低扫描预算·恰预算·求值预算 / 宿主回调计数不缓存 / 正常 parse 树兼容 /
    -- 巨大数组与畸形 args / max_nodes 缺省放大 / AST 无污染；验收编排
    -- .zcode/verify_expr_scan_budget.py（只追加不删旧条目）
    "tests/test_expr_scan_budget.lua",
    -- 可选资源表达式桥接批（2026-11-22；RESOURCE-EXPRESSION-HANDOFF.md）：独占新文件
    -- kernel/multi/resources/expression.lua（显式注册 + 依赖注入 wallet/inventory 的只读
    -- 表达式桥：变量=数量/余额 number、谓词=严格 boolean、声明性探针拒未知 id、预算透传、
    -- 效果委托 rules/transact）+ 专项 tests/test_resource_expression.lua（19 用例：工厂与
    -- 依赖配置/类型通道/未知变量谓词与写 API 不可达/未知 id 负向不静默/坏表达式/预算与
    -- source/短路零多余调用/会话隔离/条件门先于效果/经营·解谜端到端 save/restore/通知
    -- 异常完整提交/查询失败零改动/存档节最小化坏节拒绝/静态守卫 require 白名单；
    -- 验收编排 .zcode/verify_resource_expression.py。只追加不删旧条目）
    "tests/test_resource_expression.lua",
    -- 可选 story 能力批（合同 .zcode/optional-story-contract.md 2026-11-22；
    -- OPTIONAL-STORY-HANDOFF.md）：剧情执行内核自 kernel/story_engine.lua verbatim 提取至
    -- kernel/multi/story_machine.lua（5 注入端口、机器零事件零 RPG 依赖），story 装载子集
    -- 自 kernel/content_loader.lua 提取至 kernel/multi/story_content.lua（注入式注册表 +
    -- allow_expr 双格式 when），kernel/multi/story.lua 组装可选能力（name="story"、
    -- requires={}，独立无 mud/clock/time_keys/resources 会话，挂起存读往返）；legacy 两侧
    -- 降为端口适配器/装载委托（公共面冻结，606 零改动）。专项 tests/test_multi_story.lua
    -- （29 用例：独立性/双会话隔离/执行语义/expr when 双格式与短路与冻结限额/只读注入/
    -- 桥与限时命令显式拒绝/挂起存读往返+坏档逐条+未知节节版本/预算/事件/
    -- 复用证据静态扫描/机器端口契约单元；验收编排 .zcode/verify_optional_story.py。
    -- 只追加不删旧条目）
    "tests/test_multi_story.lua",
    -- 可选剧情资源组合桥批（合同 .zcode/story-resources-contract.md 2026-11-22；
    -- STORY-RESOURCES-HANDOFF.md）：独占新文件 kernel/multi/story_resources.lua（显式
    -- 注册 + 经 kit 三件套接入 story 宿主扩展端口 predicates/commands/variables 的组合桥：
    -- 查询谓词 has/not_have/can_spend 严格 boolean、变量 count_/balance_ 严格 number、
    -- 声明性探针拒未知 id/币、效果命令 transact 全权委托 rules/transact 原子三段、
    -- story 能力与资源族源文件零改动零 require）+ 专项 tests/test_story_resources.lua
    -- （用例：静态守卫与加载隔离/纯 story 隔离/工厂与注册依赖面/查询严格性与未知定义
    -- 显式拒绝/when 只读零写 API/效果命令事件序/复合条件门/未知面/资源不足 blocked 游标
    -- 停留+挂起存档不变量留证/通知异常完整提交与不重放/提交失败回滚/组合 E2E 存档各节
    -- 恢复续玩/双会话隔离与 kit 耗材守卫/短路/预算/存档回调与未绑定面；验收编排
    -- .zcode/verify_story_resources.py。只追加不删旧条目）
    "tests/test_story_resources.lua",
    -- 剧情命令提交握手与恢复批（合同 .zcode/story-resources-contract.md §A 修订
    -- 2026-11-22；STORY-RESOURCES-HANDOFF.md §3 修订）：明确提交回执接线
    -- （txn_gate 按会话记录 committed/notified、transact:run 按段写入）+ story 适配层
    -- 恢复标记 runtime.applied_command（已提交未通知完成→可持久化恢复点，机器消费
    -- 跳过重执行恰一次）+ story:resume 恢复入口 + start/reply/resume 推进重入门闩
    -- （story_reentry，跨会话互不误拦、只读允许）+ 危险栈内 save 明确拒绝
    -- （save_in_transaction）+ 挂起存档不变量修订（pending=nil 恢复态按 applied_command
    -- 严格校验可入档）。专项 tests/test_story_command_recovery.lua（11 用例：正常提交
    -- 回执生命周期/blocked 恢复与明确取消/内部错误回滚重执行/首·中通知抛错原值恒等
    -- 传播/save→restore→继续恰一次/通知·命令栈内重入拒绝/跨会话不误拦/门闩异常复位/
    -- 原 prompt·游标坏档保留+恢复标记坏档逐条/危险栈 save 拒绝/机器标记消费单元
    -- legacy 形状不受影响；验收编排 .zcode/verify_story_command_recovery.py。
    -- 只追加不删旧条目）
    "tests/test_story_command_recovery.lua",
    -- 可选 clock/time_keys 能力与限时剧情组合桥批（合同 .zcode/optional-time-contract.md
    -- 2026-11-22；OPTIONAL-TIME-HANDOFF.md）：任务 A kernel/common/calendar.lua 纯日历算术单源
    -- 提取（零依赖纯库，kernel.common.expr 先例）+ kernel/clock.lua 委托化（公共函数集/错误码/
    -- 消息逐字保留，legacy 消费方零改动）+ kernel/multi/clock.lua 可选 clock 能力
    -- （requires={}，clock-only 会话可独立运行；def 拒一切 options），任务 B
    -- kernel/multi/time_keys.lua 可选限时能力（requires={"clock"} 显式依赖；运行态/清扫/
    -- 确认/存档转换逐条对齐 kernel/time_keys.lua），两任务期独立定向运行、接线归集成者；
    -- 集成者串行补 kernel/multi/story_time_keys.lua 组合桥（story.def 词表注入
    -- has_time_key/not_has_time_key/set_time_key/clear_time_key + clock_changed 只清扫
    -- 不排空 + 宿主显式 drain：真实完成才确认/挂起保留/失败保留/忙不抢/同 key 去重）。
    -- 专项 tests/test_multi_clock.lua（10 用例）/ tests/test_multi_time_keys.lua（22 用例）
    -- + 组合端到端 tests/test_story_time_keys.lua（30 用例：静态守卫与加载隔离/三种会话/
    -- 注入可选未装显式拒绝/谓词与命令 E2E/清扫不排空/严格>与稳定排序/无目标删+有目标
    -- 保留+恰一次 cleared/busy 不抢/失败保留/挂起确认与三元组重设失效/通知异常不误删/
    -- 防重入/重复排队去重/存读往返恢复零事件先全节恢复再派发/坏档版本逐条/加载回调失败
    -- 整体弃置/时钟溢出/双会话隔离与 kit 耗材；验收编排 .zcode/verify_optional_time.py。
    -- 只追加不删旧条目）
    "tests/test_multi_clock.lua",
    "tests/test_multi_time_keys.lua",
    "tests/test_story_time_keys.lua",
    -- 可选 mud 能力与三桥批（合同 .zcode/optional-mud-contract.md 2026-11-22；
    -- OPTIONAL-MUD-HANDOFF.md）：房间/出口/交互引擎体自 kernel/mud_engine.lua verbatim
    -- 提取至 kernel/multi/mud_machine.lua（7 端口注入、机器零 RPG 依赖），mud 装载子集
    -- 自 kernel/content_loader.lua 提取至 kernel/multi/mud_content.lua（使能词表注入 +
    -- Checker 复用），kernel/multi/mud.lua 组装可选能力（name="mud"、requires={}，
    -- 房间-only 独立会话），三桥 mud_story/mud_clock/mud_resources（kit 范式=
    -- story_resources，requires 显式，flow 启动+组合旗标一致性（§4.4 v2 修订，原单向
    -- 镜像升级为共享根双向一致）/时辰冷却 advance/transact 全权委托 rules:apply +
    -- 回执恰一次恢复）；legacy 三委托降级（公共面冻结，728 零改动）。专项
    -- tests/test_multi_mud.lua（23 用例）+ 组合端到端 tests/test_multi_mud_bridges.lua
    -- （19 用例）；验收编排 .zcode/verify_optional_mud.py。只追加不删旧条目）
    "tests/test_multi_mud.lua",
    "tests/test_multi_mud_bridges.lua",
    -- mud_story 组合旗标一致性契约 v2 批（合同 .zcode/optional-mud-contract.md §4.4 v2
    -- 修订 2026-11-22；OPTIONAL-MUD-HANDOFF.md 修订节）：v1 story→mud 单向事件镜像
    -- 升级为组合会话旗标共享根链接（story 节 variables 为语义所有者根，mud 节 flags
    -- 重指向同表——mud 置清→story 谓词/表达式/分支可见，story 置清→mud 条件/视图/执行
    -- 可见；事件面零参与=零递归零重复，监听器异常/重入不半同步——写先于发布+同表
    -- 结构共享；恢复并集对账矛盾档不丢状态+重建链接）。kernel/multi/mud_story.lua
    -- 独占改造（require 白名单不变），mud/story 纯模块零改动零互相 require；专项
    -- tests/test_mud_story_consistency.lua（14 用例：静态守卫/跨入口双向置清/语义区分
    -- 保持/恢复一致与矛盾档/异常重入重复双会话纯模块韧性）；验收编排
    -- .zcode/verify_mud_story_consistency.py。只追加不删旧条目）
    "tests/test_mud_story_consistency.lua",
    -- 世界交易批（三合同 world-events/world-map/shop-chest-contract.md 2026-11-22；
    -- WORLD-TRADE-HANDOFF.md）：最终集成者一次合并追加 7 行（事件 3 + 地图 2 + 商铺 2，
    -- parallel-core-batches.md §最终集成者；只追加不删旧条目）。
    -- 世界事件（world-events-contract.md §5.1 接线顺序 A→B→C，集成端到端最后）：
    -- 任务 A 确定性随机源纯库专项 tests/test_world_random.lua（8 用例）+ 任务 B 事件
    -- 引擎专项 tests/test_multi_world_events.lua（22 用例：坏例全矩阵/资格四闸/权重
    -- 确定性序列/分支链/存读往返/坏档逐条）+ 任务 C 集成 tests/
    -- test_world_events_integration.lua（11 用例：真实 A+B 实体、同 seed 存读后序列
    -- 逐值重现=重放确定性门、权重掷点互证、clock 零耦合对照、坏包矩阵、双会话隔离、
    -- seed=0 档兜底）。
    "tests/test_world_random.lua",
    "tests/test_multi_world_events.lua",
    "tests/test_world_events_integration.lua",
    -- 世界地图（world-map-contract.md §9 接线两行，任务 C 集成者职责；桥 kit 范式=
    -- mud_clock）：map 能力专项 tests/test_multi_map.lua（7 用例：独立性/装载与使能门/
    -- travel 全支/enter_map·move 全支/查询深拷只读/存读往返坏档逐条/map_reentry 门闩）
    -- + 两桥组合 tests/test_multi_map_bridges.lua（5 用例：map_clock 耗时推进恰一次/
    -- map_mud 委托与 mud_blocked 透传 map 层已提交/kit 耗材守卫/组合端到端存读往返/
    -- 静态守卫）。
    "tests/test_multi_map.lua",
    "tests/test_multi_map_bridges.lua",
    -- 商铺箱柜（shop-chest-contract.md §7 接线两行；§9 验收用例面）：S3 专项
    -- tests/test_shop_chest.lua（5 用例组：静态守卫/content 负例/quote·buy·sell 全链
    -- 与通知异常完整提交/chest 六步原子与双向重入/存档回环坏档）+ 集成端到端
    -- tests/test_shop_chest_integration.lua（5 用例组：共存互不干扰/五能力全存档
    -- 回环/注册序兜底/回执生命周期与无重放/story+resources+chest 组合回归；
    -- 验收编排 .zcode/verify_shop_chest.py 与 .zcode/verify_world_trade.py）。
    "tests/test_shop_chest.lua",
    "tests/test_shop_chest_integration.lua",
    -- shop-commit 批（SHOP-COMMIT-HANDOFF.md 2026-11-22；本批为集成接线，只追加不删
    -- 旧条目）：缺陷=旧 buy 在 transact:run（含通知段）返回后才递增 purchases，通知段
    -- 首回调抛错时资源已提交而计数未记（重买绕过限购）；修复=计数先于 run 递增 +
    -- txn_gate.active 窗口守卫（重入不递增不清外层回执）+ run 抛错只读
    -- txn_gate.receipt 明确提交回执判定保持/还原（不凭异常类型猜测；transact.lua/
    -- txn_gate.lua 基础文件零改动，只读复用 active/receipt 公开查询）。专项
    -- tests/test_shop_commit.lua（9 用例组：静态守卫恰三模块/旧正常行为保持/首通知见
    -- 新次数/首·中通知异常完整保留/存读继续限购不可绕过/提交段桩注入内部失败次数
    -- 资源都不变/重入/跨会话/价格数量上限兜底）；同批集成更新旧专项
    -- test_shop_chest.lua（① 白名单恰三模块 + ⑥ 通知时新次数契约增强）与合同
    -- .zcode/shop-chest-contract.md §1/§4 修订。验收编排
    -- .zcode/verify_trade_event_bounds.py（与 world-events 有界批共用，见下）。
    "tests/test_shop_commit.lua",
    -- world-events 有界性补齐批（WORLD-EVENTS-BOUNDS-HANDOFF.md 2026-11-22；只追加
    -- 不删旧条目）：分支链工作预算 MAX_CHAIN_EVENTS=64（互环/自环/深分支第 65 帧入口
    -- invalid_argument 携带链路径、已应用前缀不回滚、预算按次复位）+ 条件装配期深度
    -- MAX_EXPR_DEPTH=64 + 数值精确域 ±(2^53-1) 与 NaN/±Inf 显式拒绝（装配期/运行期/
    -- 调用面/存档面闸口；total/action_seq/counts 纯计数器有意不设上限）+ 监听器错误
    -- 原样冒泡不吞不转译。kernel/multi/world_events.lua 独占改造；world_random.lua 零
    -- 改动、既有固定向量与 once 环 total=2 基线零变化（确定性保持）。专项
    -- tests/test_world_events_bounds.lua（16 用例组：互环/自环预算与状态可见/once 环
    -- 基线与预算复位/64·65 边界/监听器错误冒泡/条件深度 63·65 节点/装配期数值域矩阵/
    -- 域内边界放行/属性累计闸/Σweight 闸/set_now·age·validate·load 兜底/良性重入
    -- 一致性/多级重入/重入预算独立/双会话隔离/固定种子独立重推互证）。两批验收编排
    -- .zcode/verify_trade_event_bounds.py（TRADE-EVENT-BOUNDS-PASS，FAIL0 才通过）。
    "tests/test_world_events_bounds.lua",
    -- world-events 监听器重入预算批（WORLD-EVENTS-REENTRY-HANDOFF.md 2026-11-22；
    -- 本行为集成接线，只追加不删旧条目）：world_events.lua 会话级重入守卫双闸——
    -- 深度预算 MAX_REENTRY_DEPTH=8（第 9 层顶层调用入口精确 fail）+ 最外层调用共享
    -- 总预算 MAX_CALL_EVENTS=512（第 513 帧入口 fail，封死链预算逐层重置绕过），
    -- try_trigger/trigger_required 共用 run_top_level 互调同账、异常全出口复位
    -- （引擎全库唯一 pcall 仅为计数复位，error(err,0) 原样重抛）+ set_attributes
    -- 多键两遍式（先全量预检后统一写入，单事件内全或无）。专项
    -- tests/test_world_events_reentry.lua（11 用例组：深度 8/9 精确计数、总预算两轮
    -- 恰 512/第 513 帧拒（两入口各证）、最坏 8 链×64 帧全嵌套树 512 帧成功、复位
    -- 无粘滞、跨会话隔离、监听器抛错冒泡、两遍式、存档 8 键冻结、固定种子独立重推
    -- 互证、once 环 total=2 基线；预算以精确调用次数证明、不依赖栈溢出）。
    "tests/test_world_events_reentry.lua",
    -- trade-load-guard 批 + reentry-load-guard 集成扩展（TRADE-LOAD-GUARD-HANDOFF.md
    -- 2026-11-22 / REENTRY-LOAD-GUARD-HANDOFF.md §3；本行为集成接线，只追加不删旧
    -- 条目）：危险直写私节写入口事务窗口守卫族——shop:load_data、chest:set_capacity、
    -- chest:load_data（trade-load-guard 批）+ wallet:load_data（balances 逐键上限
    -- 镜像 validate）、inventory:load_data（已知定义 stack_limit 交叉核验镜像
    -- validate）（集成扩展，处方=TRADE-LOAD-GUARD-HANDOFF.md §3）：目标会话窗口
    -- 在途（txn_gate.active，提交段+通知段）一律 fail("transact_reentry")、守卫先于
    -- 形状校验；恢复期/无窗口单独调用/跨会话合法面不变；通知段危险写不再能清限购
    -- 计数/清箱/改容量/改余额/整箱注入。专项 tests/test_trade_load_guard.lua
    -- （11 用例组：①静态守卫 ②shop 通知段拒绝+限购不可绕过 ③chest 外层窗口拒绝
    -- +回执保持 ④deposit 自身窗口 ⑤恢复期无窗口正常 load ⑥跨会话 ⑦异常门闩复位
    -- ⑧提交段拒绝（桩注入）⑨wallet 通知段守卫+上限镜像 ⑩inventory 通知段守卫
    -- +stack_limit 交叉核验 ⑪wallet/inventory 跨会话+提交段拒绝+复位）。
    "tests/test_trade_load_guard.lua",
    -- map move 跨能力一致性批（MAP-CONSISTENCY-HANDOFF.md 2026-11-22；本行为集成
    -- 接线，只追加不删旧条目）：world-map 合同 §4.3/§A 修订——map.move 改三段式
    -- （预检段/提交段/通知段，范式=resources/txn_gate R3）+ 明确提交回执
    -- map:move_receipt()（committed/notified，txn_gate 同径）+ 两桥端口增补
    -- snapshot/restore 节快照回滚面（mud/clock 源文件零改动）。契约：业务拒绝
    -- （mud blocked）三能力零改动零耗时零 visited（旧「map 层已提交不回滚」diverge
    -- 反转）；提交段内部错误按提交前快照回滚无跨能力半态；通知异常原值冒泡不伪报
    -- 业务失败、已提交状态保持、重试同地点经已提交记忆位重算 cost=0 不重复耗时。
    -- 专项 tests/test_map_consistency.lua（10 用例组：map-only/两桥/三能力组合/
    -- 真实 story_busy 业务拒绝/缺陷注入回滚/首中通知异常三变体/重试零耗时/回调重入/
    -- 跨会话/存读继续/静态守卫）；既有 test_multi_map_bridges.lua ② 按新契约反转
    -- 旧部分提交断言（业务拒绝 map 层零改动）。验收编排 .zcode/verify_map_consistency.py
    -- （成功 MAP-CONSISTENCY-PASS，FAIL0 才通过）。
    "tests/test_map_consistency.lua",
    -- 可选战斗批（合同 .zcode/battle-contract.md 2026-11-22；本批为集成者最终串行接线，
    -- 只追加不删旧条目）：任务 A 纯规则状态机 kernel/multi/battle_machine.lua（时间轴
    -- gauge/行动校验/终局恰一次/重放）专项 tests/test_battle_machine.lua + 任务 B 缺省
    -- 确定性随机源 kernel/multi/battle_random.lua（xorshift32 自实现显式递推、纯表状态
    -- {seed,seq} 可存恢复）专项 tests/test_battle_random.lua + 任务 C 胜负奖励恰一次
    -- 账本 kernel/multi/battle_settlement.lua（阶段序 finalized→applied→history_recorded
    -- →completed、run_id 幂等、rewards 通用映射、缺省显式零奖励）专项
    -- tests/test_battle_settlement.lua（A/B/C 互不 require，仅共享合同 §3 冻结形状）；
    -- 随后为集成端到端 tests/test_battle_integration.lua（fixture
    -- tests/fixtures/multi_battle.lua 可选能力 name="battle" requires={}、通知恰一次、
    -- 资源桥可选经 transact+txn_gate 真实提交回执三态、分节存档往返与坏档、恢复续玩；
    -- 合同 §5 八项验收编排 .zcode/verify_battle.py，集成端到端最后）
    "tests/test_battle_machine.lua",
    "tests/test_battle_random.lua",
    "tests/test_battle_settlement.lua",
    "tests/test_battle_integration.lua",
    -- battle 生产化批（BATTLE-HANDOFF.md 2026-11-22 生产入口章节；只追加不删旧条目）：
    -- 通用能力装配自 tests/fixtures/multi_battle.lua 迁至生产入口 kernel/multi/battle.lua
    -- （fixture 降薄为单行委托适配，装配单源=生产入口，不复制两套装配）。本文件为生产
    -- 入口公共面专项：生产入口 def 形状/require 白名单/零 tests.* 字面（静态）、fixture
    -- 薄化保真、禁用 tests.* require 命名空间后经生产入口完成 创建/运行/存读/结算 闭环
    -- （零强制 MUD/story/clock/resources、缺省显式零奖励、真实源 run_id 重放一致）、
    -- 资源奖励桥显式注入回执恰一次/重试不重发/未提交可重调、恢复恰一次（applied 中间态
    -- 续结算零重发）；验收编排 .zcode/verify_battle_public.py（BATTLE-PUBLIC-PASS）。
    "tests/test_battle_public.lua",
    -- event/time 两桥集成接线批（EVENT-TIME-BRIDGES-HANDOFF.md 2026-11-24；本批为集成
    -- 接线，只追加不删旧条目）：补接前两批按 ask 未改公共入口、明确「接线归集成者」的
    -- 两份独占专项——world_events↔story 事件剧情联动桥（通知只入队/显式 drain/真实完成
    -- 才确认/同 event_id 多实例不吞/挂起与确认账本持久化/派发预算；合同
    -- .zcode/world-events-story-contract.md）与 mud↔time_keys 限时条件桥（has_time_key/
    -- not_has_time_key 经通用扩展端口三入口同径、按键存在性只读零事件、无隐式清扫；
    -- 合同 .zcode/mud-time-conditions-contract.md）。本批新增端到端
    -- tests/test_event_time_integration.lua 由验收编排独立运行（不占 files 清单，保持
    -- 本批「只追加两专项」）；验收编排 .zcode/verify_event_time_bridges.py
    -- （EVENT-TIME-BRIDGES-PASS）。
    "tests/test_world_events_story.lua",
    "tests/test_mud_time_conditions.lua",
    -- 事件桥实例归属修复批（2026-11-25，只追加不删旧条目）：新增 world_events↔story
    -- 实例归属专项（下一行），以“段体执行计数”断言单实例在重试/挂起恢复/存读/重入下恰执行
    -- 一次、同 event_id 两次真实发生恰执行两次、段级 is_segment_completed 不再做归属判据
    -- （运行身份 dispatch_run + 本次运行完成证据 run_completed），并含运行时改载的负控；
    -- 由验收编排 .zcode/verify_event_time_bridges.py 专项检查（三专项）。
    "tests/test_world_events_story_edges.lua",
    -- 世界事件效果桥批（2026-11-30，只追加不删旧条目）：资源效果桥（world_event_triggered
    -- → rules:apply 三段恰一回执，blocked 响亮；合同 .zcode/world-events-effects-contract.md
    -- §3.1）与 mud explore 触发源桥（成功 explore 恰发 mud_explored → try_trigger("explore")，
    -- 同合同 §3.2）。验收编排 .zcode/verify_world_events_effects.py
    -- （WORLD-EVENTS-EFFECTS-PASS）。
    "tests/test_world_events_resources.lua",
    "tests/test_mud_world_events.lua",
    -- 跨引擎宿主门面 / RFC 8259 JSON / RPG 剧情命令 / 多引擎适配器套件：
    "tests/test_cross_engine_runtime.lua",
    -- 跨品类通用模块（定步长仿真/Tag-Buff状态效果/本地化/效用AI/任务系统/地图事件桥/存档迁移）：
    "tests/test_generic_modules.lua",
    -- 可选实时联网同步模块（传输端口抽象/预测回执/远端快照插值/回环模拟）：
    "tests/test_net_sync.lua",
    -- 类 UE GAS 跨品类技能、属性集与 Tag 裁决能力：
    "tests/test_abilities.lua",
    -- 跨品类通用牌堆/回合队列模块及 runtime 懒加载验收：
    "tests/test_cards_turn_queue.lua",
}

local load_failures = 0
for _, file in ipairs(files) do
    H.current_file = file
    io.write("-- " .. file .. "\n")
    local ok, err = pcall(dofile, ROOT .. "/" .. file)
    if not ok then
        load_failures = load_failures + 1
        H.results.failed = H.results.failed + 1
        H.results.failures[#H.results.failures + 1] = file .. " 加载失败: " .. tostring(err)
        io.write("  [FAIL] 测试文件加载失败: " .. tostring(err) .. "\n")
    end
end

io.write("\n== 结果 ==\n")
io.write(string.format("通过: %d  失败: %d\n", H.results.passed, H.results.failed))
if #H.results.failures > 0 then
    io.write("失败明细:\n")
    for _, failure in ipairs(H.results.failures) do
        io.write("  - " .. failure .. "\n")
    end
end

-- 供 python 启动器读取的机器可读汇总。
io.write("TESTS-PASS " .. H.results.passed .. " FAIL " .. H.results.failed .. "\n")
if H.results.failed > 0 or load_failures > 0 then
    error("tests failed")
end
