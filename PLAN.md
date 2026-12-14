# lua-rpg —— 引擎无关 RPG 内核（第一阶段计划 + 第二阶段计划）

状态：第一阶段已交付（97 纯 Lua 测试 + 41 引擎自检全绿，2026-11-20 复跑确认）；
第二阶段实现与阶段交接完成（HTML5/wasm 构建 + GUI 点击/触摸交互，见 §11）。
验收边界如实声明（2026-11-21 同步）：HTML5 浏览器实测结果仅以 artifacts/WEB-READY.md
汇总表留档，未留存原始截图/控制台输出；浏览器内 390×844 窄屏渲染与真人前台键盘
待复核；移动端真机不属本阶段范围——本阶段不构成全平台验收。
另：新增 23 项内核扩展测试已接入公共入口 tests/run_tests.lua（12 个测试文件），
本轮验收（2026-11-21）实跑 138 项全绿：TESTS-PASS 138 FAIL 0、stderr 0 行，日志
`.zcode/public-tests-integration-stdout.log`；115 与 23+82 均为历史成绩（见 §11.4）。

## 0. 目标与边界

- 目标：以**纯 Lua（Lua 5.1 兼容子集，Defold/LuaJIT 可直接 require）**实现可复用于其他游戏的 RPG 内核；首个完整切片以「归鹤渡」MUD 内容验证。
- 宿主目标：Defold（网页 + 移动端优先级最高，桌面用于开发验证）。
- 原 C#/Godot 工程（`D:/proj/iml/iml`）与既有 `defold-prototype` **保留不动**；本目录所有文件均为新增。
- 原工程 C# 作为**行为参照**（`MudCommandService.cs`、`StoryService.cs`、`NewGameStateFactory.cs`、`SaveGameService.cs`、`Game.Core/Story`），不做逐行翻译；语义对齐处单独在本文标注。

### 内核硬性约束（不满足即视为缺陷）

1. `kernel/` 不得 require/调用任何引擎 API：`go`、`gui`、`msg`、`sys`、`http`、`vmath`、`render`、`resource`、`ffi`、原生扩展、OS 文件/网络 API。
2. 一切副作用通过**注入**：JSON 解码、日志、随机数（预留）、文本插值占位符、初始参数。内核不读时钟/文件/环境变量。
3. 存档只含**稳定 ID + 原始类型字段**；不序列化引擎对象、函数、coroutine、内容结构本体（剧情恢复用 segment id + 游标重建）。
4. 新游戏接入只通过**内容注入**；初始房间、剧情、占位符全部来自宿主传入的 game-config / mud-rooms / story 内容，「归鹤渡」相关 id 不出现在 `kernel/` 任何文件中。
5. 不支持的命令/类型**显式失败**（返回拒绝结果或加载期校验错误），绝不默默当成功。

## 1. 目录结构

```
lua-rpg/
├── PLAN.md                  本文件
├── README.md                快速上手 + 运行命令
├── kernel/                  纯 Lua 内核（唯一被两个宿主复用的代码）
│   ├── init.lua             对外入口 new_session / restore
│   ├── util.lua             校验与错误工具（fail(msg, code)）
│   ├── clock.lua            逻辑时钟（12 时辰/日，30 日/月，12 月/年）
│   ├── content_loader.lua   JSON 解码后内容子集的校验与装配
│   ├── story_engine.lua     剧情 step 状态机（pending prompt/reply）
│   ├── mud_engine.lua       房间/移动/行动/条件/效果/一次性生命周期
│   ├── state.lua            会话状态（clock/story flags/mud/journal/output）
│   └── save_service.lua     存档导出与恢复校验
├── adapters/defold/
│   ├── adapter.lua          Defold 宿主注入（json/sys.load_resource/sys.save/log）
│   └── README.md            Defold 接入手册
├── examples/guihe/          归鹤渡 Defold 示例（详见 §7）
│   ├── content/             内容样例（复制自原工程，附来源说明）
│   ├── assets/fonts/        需要的字体 + 许可（复制自原工程）
│   ├── input/  main/        输入绑定、主集合、GUI 脚本、自检脚本
│   └── CONTENT-SOURCES.md   内容/字体来源与许可
├── tests/                   纯 Lua 测试（无 Defold 依赖）
│   ├── run_tests.lua        测试运行器
│   ├── lua_json.lua         仅测试宿主用的 JSON 解码器（内核不含 JSON 解码）
│   ├── helpers.lua
│   └── test_*.lua
├── scripts/
│   ├── run_tests.py         python -I 启动 lupa 的 Lua 5.1 跑测试
│   └── build_example.py     Bob 构建 + headless 引擎自检（Java/Bob 路径作参数）
├── tools/                   本项目本地工具（lupa 隔离安装等）
└── tools-downloads/         下载原始文件隔离区（记录来源）
```

**Defold 工程根 = `lua-rpg/`**（`game.project` 放在这里）。原因：Defold 的 `require` 只能看到工程根内的模块；把 `game.project` 放在 `lua-rpg/` 根，`kernel/`、`adapters/defold/` 即为原生 Defold 模块路径，无需把内核拷贝进 example 造成源码分叉。`examples/guihe/` 只放示例专属资源（main/content/input/fonts）。这是「架构歧义用合理默认 + 文档化」的决定。

## 2. 模块 API（kernel/init.lua）

### 2.1 创建会话

```lua
local rpg = require("kernel.init")
local engine = rpg.new_session{
  content = {                 -- 已由宿主 JSON 解码的原始表（见 §3）
    game_config   = cfg_tbl,  -- game-config.json 解码结果
    mud_rooms     = tbl,      -- mud-rooms.json 解码结果（数组）
    story_segments= tbl,      -- *.story.json 解码结果（{version, segments}）
  },
  json = { decode = fn, encode = fn },   -- 可选；encode 仅供调试
  log  = { info = fn, warn = fn, error = fn },  -- 可选，缺省 no-op
  placeholders = { MALE = "主角", ... },  -- 可选，覆盖 config.textPlaceholders
  elapsed_years = 30,                     -- 可选，开局年份偏移（对应 postStorySandboxElapsedYears）
}
```

- `new_session` 内部先 `content_loader.load(...)` 校验并装配内容仓储；任何非法内容立即抛 Lua error
  `{ code="content_invalid", message="<路径>: <原因>" }`（聚合所有错误后抛出）。
- 会话是**普通对象**，可同时创建多个实例，彼此完全独立（对应 C# `GameSession` 非单例约定）。

### 2.2 engine 方法

| 方法 | 返回 | 说明 |
|---|---|---|
| `engine:ensure_initial_room()` | result | 幂等初始化：已有当前房间时无输出；未初始化时进入 `config.initial_mud_room_id`；未配置则 blocked（对应 C# `EnsureInitialRoom`） |
| `engine:enter_room(room_id)` | result | 直接进入房间 |
| `engine:get_room_view(room_id?)` | view | 缺省取当前房间；行动视图含可用性与拦截原因（对应 C# `BuildRoomView`） |
| `engine:execute(command_line)` | result | 文本命令：look / go / explore / clear / 单词出口别名 / `<command> <target>` 交互 |
| `engine:execute_action(action_id)` | result | 按 `get_room_view` 的 action id 执行（如 `interact:drink:drink_soup`） |
| `engine:story_reply(prompt_id, choice_index)` | result | 回应当前剧情提示；choice_index 仅 choice 需要 |
| `engine:is_busy()` | bool | 剧情进行中（有待回应提示或剧情未结束） |
| `engine:get_clock()` | clock 视图 | `{year,month,day,time_slot,time_slot_name,total_days}` |
| `engine:get_journal()` | entries | 日志条目（含发生时辰快照） |
| `engine:get_flags()` | map | 剧情标记快照 |
| `engine:is_segment_completed(id)` / `engine:get_last_story_id()` | | 剧情完成状态 |
| `engine:get_output()` / 清空 | lines | 会话输出缓冲（不参与存档；`clear` 命令清空） |
| `engine:save(options?)` | record | 纯数据存档记录（见 §6）。**剧情进行中（busy）默认拒绝**：抛 `{code="story_busy"}`；确需挂起恢复的宿主显式 `save{allow_busy=true}` |

静态：`rpg.restore(record, {content=..., json=..., log=..., placeholders=...})` → engine。
恢复失败抛 `{ code="save_invalid", ... }`。

### 2.3 result / view 结构

```lua
-- 命令结果（对齐 C# MudCommandResult）
result = {
  success  = bool,
  outcome  = "displayed"|"room_changed"|"action_dispatched"|"blocked"|"failed",
  message  = string,
  lines    = {string,...},        -- 供 UI 显示的输出行
  room_id  = string|nil,          -- 命令后的当前房间
  flow     = nil|{type="story", target_id=string},
  story    = nil|{segment_id, status="prompt"|"completed", prompt=prompt|nil},
  code     = string|nil,          -- 机器可读失败码（story_busy / no_exit / exhausted / ...）
}

-- 剧情提示（稳定提示 ID，见 §4）
prompt = {
  prompt_id = "segment#路径",     -- 确定性 ID：跨存档/恢复一致
  kind      = "dialogue"|"choice",
  speaker   = string|nil,
  text      = string,             -- 已做 $MALE$ 占位符插值
  options   = {string,...},       -- 仅 choice
}
```

### 2.4 错误模型（对齐 C#：契约违规抛异常，游戏内拒绝返回结果）

- **抛 Lua error（table，含 code/message）**：内容非法（`content_invalid`）、存档损坏（`save_invalid`）、
  API 参数错误（`invalid_argument`）。
- **返回 result{success=false, code=...}**：命令不存在、路线不通、条件不满足、行动耗尽、
  剧情忙、提示 ID 过期、选项序号非法等游戏内拒绝。

## 3. 内容子集（第一阶段，加载期严格校验）

JSON **解码由宿主注入**（Defold 用原生 `json.decode`；纯 Lua 测试宿主用 `tests/lua_json.lua`）。内核只消费解码后的表。内容格式沿用原工程 camelCase 字段名（`System.Text.Json` 直反序列化风格）。

### 3.1 game-config 子集

```
version(number, ≥1)、gameId(string, 可选)、initialMudRoomId(string, 可为空串)、
postStorySandboxMudRoomId(string, 可选)、postStorySandboxElapsedYears(number, 可选)、
textPlaceholders(object: 占位符名→替换文本, 可选)
```
- 未列入的键忽略并记 warning（与 C# `JsonContentLoader` 对配置的宽容一致）；
  但 mud-rooms / story 的**类型判别字段**（type/kind/command name/flow type/execution behavior）严格校验。
- `initialMudRoomId` 为空 ⇒ 未配置初始地点（对应原工程 `""`）。

### 3.2 mud-rooms 子集

```
[ { id*, name*, description, exits[], interactables[] } ]
exit: { direction*, targetRoomId*, label, aliases[] }
interactable: { id*, name*, command(默认"interact"), description, aliases[],
                conditions[], effects[], flow, execution }
condition.type ∈ has_story_flag | missing_story_flag | time_slot
    （has_item / has_silver / has_gold 属后续切片，加载期拒绝）
effect.type ∈ text | advance_time | set_story_flag | clear_story_flag | journal
    （add/remove item、silver/gold 属后续切片，加载期拒绝）
flow.type ∈ story（target 必须存在于剧情段）；map/shop/battle/chest 后续切片，加载期拒绝
execution: { maxExecutions(int≥0, 0=不限), exhaustedMessage, exhaustedBehavior("show"|"hide"),
             cooldownTimeSlots(int≥0), cooldownDays(int≥0), cooldownMessage }
time_slot 值：字符串 "zi|chou|yin|mao|chen|si|wu|wei|shen|you|xu|hai" 或 0..11 整数
```
- 退出目标房间不存在 ⇒ 加载错误（两遍装配，先索引后解析，对应 C# BuildRepository 的引用解析）。
- `advance_time` 要求 `timeSlots>0 或 days>0`（对齐 C# EvaluateEffectCost）。
- 纯 effects 行动至少要有一个效果或有 flow（对齐 C#「no flow or effects」拦截）。

### 3.3 story 子集

```
{ version=1, segments: [ { name*(即 segment id), steps*[非空] } ] }
step.kind ∈
  dialogue: { speaker*, text* }
  choice:   { prompt{speaker*, text*}, options*[非空]: { text*, steps*[] } }
  command:  { name* ∈ set_flag | clear_flag | log, args*(字符串数组) }
            （C# 内建 30+ 命令，本切片仅这 3 个，其余加载期拒绝）
  branch:   { cases*[]: { when*: ["pred", predName, ...args], steps*[] }, fallback[] }
            predName ∈ has_flag(1 个字符串参数)；未知 pred 加载期拒绝
```
- segment name 重复 ⇒ 加载错误。
- `when` 不是 `["pred", ...]` 形式 ⇒ 加载错误（不假装支持任意表达式；C# 的完整表达式求值器
  `Game.Core/Story/Expressions.cs` 属后续切片）。

## 4. 剧情运行时（step 状态机）

对齐 C# `StoryService/StoryRunner` 的行为语义，但用**显式状态机**替代 async/await 宿主等待：

- 帧栈模型：frame = {steps 数组, index(1-based)}。根 frame = segment.steps。
  - `dialogue` → 产出 prompt(kind=dialogue, prompt_id) 并挂起。
  - `choice` → 产出 prompt(kind=choice) 挂起；回复合法选项 k 后压入子 frame（option.steps）。
  - `branch` → 求值 cases[].when（has_flag），首个真值压入对应 case.steps；全假压入 fallback；
    两者皆空则跳过（不压栈）。
  - `command` → 同步执行（set_flag/clear_flag/log）。
  - frame 耗尽 → 弹栈；栈空 ⇒ segment 完成：写入 `story.completed`、`story.last_story_id`
    （对应 C# SegmentExitedEvent → MarkCompleted + SetLastStory）。
- **稳定提示 ID**：`prompt_id = segment_id .. "#" .. 路径`，路径由（步索引.递归选择.步索引）构成，
  例：`zyty_guihe_ask_aflu#2`、`zyty_guihe_ask_aflu#2.1.3`。确定性 ⇒ 存档前后一致。
- **回复校验**：`story_reply(prompt_id, k)`：
  - 无待回应提示 ⇒ blocked `not_waiting`；
  - prompt_id 不匹配当前 pending ⇒ blocked `stale_prompt`（过期提示拒绝）；
  - choice_index 非法（非 number / <1 / >#options）⇒ blocked `invalid_choice`。
- **忙状态**：`is_busy()` 为真期间，一切 MUD 命令 blocked `story_busy`（UI 层应先回应提示）。
- 剧情运行时参与存档：`segment_id + cursor + pending`，恢复时按内容重建帧栈并校验每层索引。

## 5. MUD 语义（对齐 MudCommandService / MudActionRuleService / InteractionLifecycleService）

- 命令解析：空白分词 + 单/双引号（反斜杠转义），别名归一 l→look、move/walk/travel→go、
  search→explore（对齐 C# MudCommandParser）。
- `look` / `look <target>` / `go <方向|label|别名|targetRoomId>`（大小写不敏感）/ `explore` /
  `clear` / 单词即出口别名直接移动 / 其余 `<command> <target>` 走交互；
  未知命令 ⇒ failed（明确拒绝，不默认成功）。
- 交互流程：命令匹配（`interact` 通配或 interactable.command 相等）→ 目标匹配（id/name/alias）→
  生命周期（maxExecutions 耗尽 / cooldown 未到 ⇒ blocked；exhaustedBehavior="hide" 时不可见）→
  规则（conditions 全过 + effects 代价可付）→ 应用 effects（text/advance_time/set_story_flag/
  clear_story_flag/journal）→ 记录执行（次数 + 冷却截止绝对时辰）→ flow=story 则启动剧情。
- 一次性交互键：`mud:<room>|<interactable>`（对齐 InteractionLifecycleService.BuildMudActionKey）。
- 时钟：12 时辰/日（zi..hai，起始于 chen）、30 日/月、12 月/年；`advance_time` 消耗
  `timeSlots + days*12` 个时辰并跨日/月/年进位（对齐 ClockState.AdvanceTimeSlots）。
- 房间视图：look 行动 + explore 行动 + 出口行动（`go:<direction>`）+ 交互行动
  （`interact:<command>:<id>`），全部带 is_available/blocked_reason/preview_lines。

## 6. 存档（稳定 ID，对齐 SaveGameService / StoryState / ClockState.Restore 语义）

```lua
record = {
  version = 1,
  game_id = "guihe",                     -- 命名空间校验（对应 C# GameId）
  clock  = { year, month, day, time_slot },   -- 恢复时逐字段范围校验
  mud    = { current_room_id, interactions = { ["mud:room|id"] = count } },
  story  = { variables = {name=true|number|string}, completed = {id=true},
             last_story_id },
  journal = { {year,month,day,time_slot,text}, ... },
  story_runtime = nil | { segment_id, cursor = {{index,via}...},
                          pending = nil|{prompt_id, kind} },
}
```

- 恢复校验：version、game_id 与内容匹配、clock 字段范围（year≥1、1≤month≤12、1≤day≤30、
  0≤time_slot≤11）、房间/剧情段引用存在、interactions 为非负整数、cursor 每层结构合法
  （choice/branch 的 via 越界 ⇒ save_invalid）、pending.kind 与当前步 kind 一致。
- **必填状态字段缺失即 save_invalid**（2026-11-19 审查修复）：`mud.interactions`、
  `mud.cooldowns`、`story.variables`、`story.completed`、`journal` 缺失一律拒绝，
  不得 `or {}` 静默重置——防止删字段绕过一次性交互/丢旗标/丢日志。
- **交互键内容引用完整性**（同日修复）：`mud:<room>|<interactable>` 键必须能解析出
  当前内容中存在的房间与该房间下的交互对象，未知键拒绝；这只做引用完整性而非反作弊，
  合法已执行键（含无 execution 策略的交互对象）一律放行。配套：房间/交互对象 id
  加载期禁止包含「|」。
- **config 房间引用加载期校验**（同日修复）：`initialMudRoomId` /
  `postStorySandboxMudRoomId` 引用不存在的房间 ⇒ new_session 即抛 content_invalid
  （空串 = 未配置，允许）。
- 恢复后行为连续性：一次性交互计数、冷却、剧情标记、段完成状态、日志全部保持；
  挂起中的剧情提示可用原 prompt_id 直接回应。
- **busy 存档默认禁止**（2026-11-19 验收补充）：普通 `save()` 在剧情进行中抛 `story_busy`；
  仅显式 `save{allow_busy=true}` 才会产生含 `story_runtime` 的存档。恢复端对
  `story_runtime` 做逐层游标校验与 prompt_id 重算比对，损坏即拒绝。
- **交互次数独立于旗标**：`interactions` 计数与剧情标记互不影响——清旗标不清次数；
  读档后一次性交互不可重放（次数已随存档恢复）。
- 内核**不落盘**：宿主对 record 做 JSON 编码并自行持久化（Defold 适配层用 sys.save/sys.load）。

## 7. Defold 示例（examples/guihe）

- `game.project`（工程根在 lua-rpg/）：`[project] custom_resources = examples/guihe/content`，
  bootstrap 指向 `/examples/guihe/main/main.collectionc`。
- `main.gui_script`：直调内核（无 HTTP/无 .NET）；文字 MUD 客户端，布局按 §7.1 预算；
  剧情提示用序号+回车回应（choice）/回车继续（dialogue）；空格翻页；
  宿主命令 `save <槽>` / `load <槽>` 演示持久化。**网页/移动端未验证**，措辞不得声称已适配。
- `selftest.script`：`--config=lua_rpg.selftest=1`（或 game.project `[lua_rpg] selftest = 1`）
  时启动即跑验收场景（§8 的完整走查），逐条打印 PASS/FAIL 并 `sys.exit`；用于 headless 引擎验证。
- 字体：`assets/fonts/HarmonyOS_SansSC_Regular.ttf` + `HarmonyOS-Sans-LICENSE.txt`
  （复制自原工程 `iml/assets/font/`，保留许可与来源，见 examples/guihe/CONTENT-SOURCES.md）。
- 内容：`content/mud-rooms.json`、`content/story/zyty-guihe.story.json` 复制自原工程
  `iml/data/`；`content/game-config.json` 为本示例的精简正式内容（initialMudRoomId=
  zyty_guihe_entrance、textPlaceholders、postStorySandboxElapsedYears=30）。

### 7.1 GUI 布局预算与分页（2026-11-19 审查修复，1280x800；第二阶段升级见 §11.2）

> 第二阶段起布局由 `compute_layout(width, height)` 按实际窗口自适应（行动区、
> 存读档槽位、窄屏字号/列数/分页预算），本节保留作为桌面基准设计记录。

问题：旧 render 的剧情提示区从 y620 起无上限向下堆叠（speaker+折行正文+选项+提示），
与固定状态行 y708、输入行 y748 重叠；长文本无分页。

修复后为四区明确预算（y 为自顶部向下距离）：

```
头部区     标题 y16、时钟 y52                    0..80
输出区     y88 起，12 行×27，尾随视图            88..~412
           （截断时首行显示「已省略较早 N 行」）
剧情提示区 标签 y424；内容行 y452 起，每页 ≤8 行内容
           + 恒在页尾的提示行（26px/行）          424..≤690
状态行     y708（固定，始终可见）
输入行     y748（固定，始终可见）
```

- 提示行集 = speaker + 折行正文 + 选项行 + 提示行；内容行 >8 时自动分页（每页 8 行内容 +
  提示行）。choice 的 speaker+短文+3 选项 ≈ 5 行 ⇒ 单页完整可见，含提示行共 6 行 ≤ 9 行预算。
- 空格（continue 绑定）翻页：仅当提示区多页且未到末页时翻页；dialogue 单页时等价回车继续；
  choice 单页/末页时空格不提交，只允许回车回应。
- `prompt_id` 变化自动回第 1 页；`prompt_total_pages` 供翻页与渲染共用同一计算。
- 缩放：字号 20–26px@1280x800、gui `ADJUST_REFERENCE_PARENT`、折行 56 字符预算；
  该布局仅按桌面 1280x800 设计与验证。

### 7.1.1 输入语义（2026-11-19 二次审查修复）

- **剧情提示优先于空行检查**：`submit` 必须先判断 pending prompt——
  dialogue 下空行/任意内容都继续（回车承诺兑现）；choice 下空行/非数字仅提示序号，不提交。
  非剧情状态下空行才被忽略（不调用引擎）。
- **输入逻辑独立成纯 Lua 模块**：`examples/guihe/main/input_controller.lua`（不引用任何
  Defold API；adapter 以 ops 参数注入：save_slot_path/write_save/read_save/restore）；
  `main.gui_script` 只做 hash→动作名映射、节点渲染与 Defold 生命周期，逻辑全部委托。
  `tests/test_gui_input.lua` 用真实内核引擎 + mock adapter ops 验证输入路径（含分页、
  存读档、busy 拒绝）。
- **sys.save 返回值必须检查**：`write_save` 返回布尔，false/nil 时状态行必须显示
  「存档失败」，不得显示「已存档」；busy 期 `engine:save()` 抛 story_busy 也要捕获为失败状态。

### 7.3 输入路径测试要求

- GUI 输入逻辑必须有**纯 Lua 可执行测试**（`tests/test_gui_input.lua`）：mock adapter ops
  （write_save/read_save/restore/save_slot_path），引擎用真实内核实例；覆盖：
  对白空行/非空行继续、choice 空行与非数字拦截、序号 0 基→1 基映射、越界序号拒绝、
  非剧情空行忽略（spy 引擎证明未调用 execute）、文本输入/退格（UTF-8 安全）、
  空格翻页（多页前进、末页 dialogue 提交 / choice 不提交）、宿主 save 成功与
  sys.save 返回 false 失败、busy 存档拒绝、load 有效/无效记录。

### 7.2 自检运行要求（scripts/build_example.py --selftest）

- `subprocess.run(..., timeout=90)`：超时即判失败并终止（引擎若未按预期 sys.exit 不会悬挂流程）。
- 捕获 stdout/stderr 写入 `build/default/selftest-stdout.log`、`selftest-stderr.log` 供审查。
- 判定条件：退出码 0 **且** stdout 中存在 `SELFTEST-PASS <n> FAIL 0` 汇总行；仅 exit 0 不算通过。

## 8. 验收场景（tests/test_integration.lua 与 Defold selftest 共用同一走查）

1. `ensure_initial_room` 进入归鹤渡入口（来自 config，不写死内核）。
2. `look` 输出含出口与交互对象。
3. go east（及别名「汤摊」）到汤摊；`drink` 喝汤：文本 + 时辰 +1 + 日志；
   再次 `drink` ⇒ exhausted 拒绝（一次性）。
4. `ask drink_soup`?（汤摊 `ask` 交互）启动剧情 `zyty_guihe_ask_aflu`；dialogue 提示 →
   choice 提示 → 回复选项 0 ⇒ 置标记 `zyty_guihe_answer_hostage`，剧情完成。
   期间 MUD 命令被 story_busy 拒绝；错误 prompt_id 被 stale_prompt 拒绝；非法选项序号被拒绝。
5. go north 到告示牌，`read` 悬赏 ⇒ 置 `zyty_guihe_bounty_seen`（含时辰消耗）。
6. go west → 栈桥，`inspect` 阵眼：先决条件（has_story_flag bounty_seen）此前为 blocked；
   满足后启动 `zyty_guihe_inspect_array`，branch 命中 answer_hostage 分支 ⇒
   燕孤鸿台词含「先撤渡民」，置 `zyty_guihe_yan_support`，段完成。
7. `save()` → `rpg.restore()` → 验证：房间、时钟、标记、一次性耗尽、日志、完成段全部保持；
   再存档与原存档等价。
8. 反例：非法行动（不存在命令/目标）、过期提示回复、忙状态、双会话隔离、存档字段逐项损坏
   （version/game_id/clock/房间引用/interactions 类型/cursor 越界）全部被显式拒绝。

## 9. 第一阶段明确不实现（后续切片）

- 物品/背包/货币（含对应 condition/effect）、地图/商店/战斗/储物箱 flow。
- C# 完整剧情表达式求值器（$VAR$ 变量、算术/比较表达式、非 pred 形式 when）。
- set_time_key/clear_time_key 限时剧情、explore 世界事件引擎、剧情命令其余 30+ 内建。
- 随机数注入点（预留 seam，本切片无消费者）。
- 网页/移动端实际打包验证（本阶段只做桌面构建 + headless 运行，并如实报告验证范围）。

## 10. 测试与构建命令

```
# 纯 Lua 5.1 测试（lupa 隔离安装于 tools/lupa-lua51，已装）
python -I scripts/run_tests.py

# Defold 桌面构建（--archive 产出 game.arcd/dmanifest，Java/Bob 只读引用官方产物）
python -I scripts/build_example.py

# headless 引擎自检（构建后在真实引擎内跑 §8 验收走查，--config=lua_rpg.selftest=1 触发）
python -I scripts/build_example.py --selftest

# 桌面 bundle（artifacts/guihe-win32/）+ 软件渲染窗口启动检查（14s，stderr 0 error）
python -I scripts/build_example.py --bundle --check-window

# 窄屏启动检查（390x844 模拟手机竖屏；要求日志出现 gui size 390x844）
python -I scripts/build_example.py --check-narrow

# 真实 HTML5/wasm-web 构建（release 变体，构建目录 build/web，产物 artifacts/web/）
python -I scripts/build_example.py --web

# 本地服务 HTML5 bundle（wasm MIME；浏览器打开 http://127.0.0.1:8000/）
python -I scripts/serve_web.py

# GUI 客户端软件渲染：check-window/check-narrow 已自动复制 mesa DLL 到
#   artifacts/guihe-win32-software 并以 GALLIUM_DRIVER=llvmpipe LIBGL_ALWAYS_SOFTWARE=true
#   局部加载（不改系统驱动）；日志 check-window-*.log / check-narrow-*.log
```

工具链来源：Lua 5.1 运行时 = PyPI `lupa` 2.8（隔离安装，未改系统）；Java 25 与 bob.jar =
`defold-prototype/scripts/downloads/`（官方 Defold 1.14.1 产物，只读引用，不改其文件）；
软件渲染 = `defold-prototype/tools/mesa-mingw-extracted-20261117/x64`（仅复制到本项目
构建产物目录局部加载，不改系统驱动）。HTML5 wasm 引擎由 bob.jar 内嵌
`libexec/wasm-web` 提供，无需额外下载。

Defold 1.14 API 变化注意：`sys.get_config` / `sys.get_env` 已移除，适配层与自检一律使用
`sys.get_config_string(key, default)`；自检触发用 dmengine 命令行
`--config=lua_rpg.selftest=1`（见 selftest.script 头注）。

## 11. 第二阶段计划（2026-11-20）：HTML5/wasm 构建 + GUI 点击/触摸交互

范围：四项——①复跑桌面自检与窗口启动检查；②build_example.py 支持**真实** Defold
HTML5（wasm-web）目标；③Defold 示例补点击/触摸交互（房间行动、对白继续、选项、
存读档）并适配窄屏；④对应纯 Lua 输入测试 + 文档验证范围更新。
**不扩战斗/物品等新内核能力**（§9 不变）。

### 11.1 HTML5/wasm 构建（任务 2）

- 官方目标名（已核实 Bob 手册与 bob.jar 1.14.1）：`wasm-web`（常规非线程 wasm 引擎）；
  `wasm_pthread-web` 需要跨源隔离环境，本阶段不用。bob.jar 内嵌
  `libexec/wasm-web/dmengine{,_release}.{js,wasm}` 与 HTML5Bundler，**离线可 bundle**，
  无需下载任何新文件。
- 命令：`java -jar bob.jar --root <root> --platform wasm-web --variant release --archive
  -o build/web bundle --bundle-output artifacts/web`。
  `-o/--output` 指定构建目录（默认 build/default），web 用独立 `build/web`，避免与桌面
  debug 产物（shader 按平台编译）互相污染；bundle 产物写入独立的 `artifacts/web`。
  release 变体：HTML5 调试构建会逐 WebGL 调用校验、Chrome 下极慢（官方手册），故 web 用
  release；桌面继续 debug。
- game.project 增加 `[html5] scale_mode = Stretch`（官方 4 值：Downscale Fit / Fit /
  Stretch / No Scale）：canvas 填满页面，引擎视口 = 实际页面尺寸，GUI 自适应布局
  （§11.3）按实际宽高计算。验收时核对产物 index.html 的 stretch 分支生效。
- HTML5 存档：`sys.save/sys.load` 在 HTML5 经 IndexedDB 虚拟文件系统（官方手册），
  adapter 不需要平台分支；首次写盘到 IndexedDB 有延迟属已知平台差异。
- 运行约束（官方手册）：HTML5 bundle **必须经 HTTP 服务**（file:// 打不开），`.wasm`
  需 `application/wasm` MIME（否则流式编译失败回退）。新增
  `scripts/serve_web.py`：`python -I scripts/serve_web.py [--dir artifacts/web]
  [--port 8000]`，注册 wasm MIME，仅本地（127.0.0.1）。浏览器实测由主会话执行。
- **构建真实性判据**：产物由 bob 生成——`artifacts/web/` 含 index.html、dmloader.js、
  `dmengine.js/wasm`（或 split archive 目录）与 `game.arcd`；仅写示例 html 不算完成。

### 11.2 点击/触摸输入架构（任务 3）

- 绑定：已有 `mouse_trigger MOUSE_BUTTON_1 → "click"`；官方手册确认单指触摸在存在
  MOUSE_BUTTON_1 绑定时自动作为鼠标左键事件送达（HTML5/移动端成立），无需额外 touch
  trigger。坐标用 `action.screen_x/screen_y`。
- 分层不变：**全部判定逻辑在纯 Lua `input_controller.lua`**，`main.gui_script` 只做
  hash→动作映射、几何（rect 构建/坐标换算）与渲染：
  - `M.compute_layout(width, height)`（纯函数）：按实际宽高产出列数、字号、各区
    行数/边界与分页行数。列数 = clamp((width-2*margin)/字宽, 8, 56)；各区行数按剩余
    高度计算并有下界钳制；宽 <720 时缩小标题字号、缩短默认状态提示文案。
  - `M.build_room_action_rows(view)`（纯函数）：把内核 `get_room_view` 的
    actions（look/explore/`go:<dir>`/`interact:<cmd>:<id>`）转为可渲染行；`is_available`
    为 false 的行动灰显并显示 `blocked_reason`（文案来自内核，UI 不写规则）。
  - `M.handle_click(c, screen_x, screen_y)`：先经注入的 `ops.screen_to_local`
    （gui_script 用 `gui.screen_to_local` 于持久参考节点实现）换算到场景坐标，再对
    渲染期登记的 `c.tap_rects`（行矩形，±10px 垂直容差、取最近行）命中分派：
    - `room_action` → `engine:execute_action(action_id)`（不可用行动同样调用，由内核
      返回 blocked，UI 只显示结果）；
    - `prompt_option`（choice 第 k 行）→ `submit(c, tostring(k))` 复用既有 0 基映射；
    - `prompt_area` → 语义等同空格键：多页未到末页先翻页，末页 dialogue 继续、
      choice 不提交（复用 handle_action "continue" 路径）；
    - `save_slot` / `load_slot` → `submit(c, "save N" / "load N")` 复用既有宿主命令路径
      （含 sys.save=false 失败与 busy 拒绝语义）；
    - 无命中 → 返回 false（不消费，桌面输入不受影响）。
  - 桌面键盘输入（text/backspace/enter/continue）全部保留。
- 布局与重叠规避：prompt 激活（busy）时**行动区整体隐藏**（busy 期一切 MUD 命令本就
  被 `story_busy` 拒绝），提示区改为占据行动区空间；状态行/输入行恒在底部；提示区
  行数预算 = 行动区剩余高度，超出继续分页——长对白/选择不会与状态/输入行重叠。
  存读档为头部第三行的一组小按钮（存:[1][2][3] 读:[1][2][3]），窄屏单行可容纳。
- 窄屏自适应验收基准：1280×800（桌面）与 390×844（手机竖屏 HTML5）布局均有界、
  无重叠、行动可点。窄屏验证手段：桌面窗口以
  `--config=display.width=390 --config=display.height=844` 启动模拟（窗口实测等于
  配置尺寸时成立；若引擎不采纳该覆盖则改用 HTML5 页面尺寸核验，如实记录）；
  init 打印一次 `[lua_rpg] gui size WxH` 供启动检查断言。

### 11.3 测试（任务 4）

- `tests/test_gui_tap.lua`（新增，纯 Lua，真实内核 + mock ops/rect）：
  1. 点击房间行动行 → spy 记录 execute_action 参数与结果；
  2. 点击出口行动 → 房间变化；点击不可用行动 → 显示内核 blocked 原因、不抛错；
  3. 点击选项行 → 0 基→1 基映射生效（与键盘路径一致）；
  4. 点击提示区：多页先翻页不推进剧情；末页 dialogue 继续、choice 不提交；
  5. 点击存/读档槽 → 复用宿主命令路径（write_save 被调、sys.save=false 显示失败、
     无效记录拒绝恢复）；
  6. 点击空白处 → 返回 false、引擎零调用；
  7. `compute_layout`：390×844 / 1280×800 / 200×400（极小屏下界钳制）列数与行数
     有界、提示区底界不超过状态行。
  8. `build_room_action_rows`：含 look/explore/出口/交互；exhaustedBehavior=hide 的
     交互不可见；blocked 行动带内核原因文本。
- 原有 test_gui_input.lua 全部保持通过（键盘语义不变）。

### 11.4 第二阶段验收清单

- [x] `python -I scripts/run_tests.py` 全绿：**138/138（2026-11-21 本轮验收实跑，
  TESTS-PASS 138 FAIL 0，stderr 0 行，日志 `.zcode/public-tests-integration-stdout.log`，
  公共入口 12 个测试文件）**。构成：原 97 + 新增点击/布局 18（`tests/test_gui_tap.lua`）
  + 内核扩展 23（test_save_validation 6 / test_mud_lifecycle 9 / test_story_cursor 8，
  本轮已接入公共入口）；115/115 与统一入口 23+82（KERNEL-EXT-NEW/REG）亦为历史记录。
- [x] `python -I scripts/build_example.py --selftest` 仍 PASS 41 FAIL 0（timeout+日志
  落盘+汇总行判定，§7.2 不变；2026-11-20 复跑）。
- [x] `python -I scripts/build_example.py --bundle --check-window`：桌面 bundle 复制
  mesa DLL 后窗口运行 14s，stderr 0 行（无 error/panic）；脚本化（超时+日志落盘
  `check-window-*.log`）。
- [x] `python -I scripts/build_example.py --check-narrow`：以
  `--config=display.width=390 --config=display.height=844` 启动（引擎采纳该覆盖，
  窗口实测 390×844），stderr 0 行，且日志出现
  `DEBUG:SCRIPT: [lua_rpg] gui size 390x844`——gui 场景尺寸跟随实际窗口，
  自适应布局拿到真实窄屏尺寸（`check-narrow-*.log`）。
- [x] `python -I scripts/build_example.py --web`：`artifacts/web/` 为真实 bob
  wasm-web bundle（index.html、dmloader.js、luarpg.wasm ~2.9MB + luarpg_pthread.wasm
  双变体、archive/ 分片 game0..6.arcd）。
- [x] `python -I scripts/serve_web.py` 可服务产物（wasm MIME 正确）；浏览器实测由
  主会话执行，结果如实记录于 README「验证范围」。
- [x] **真实引擎 GUI 交互端到端**：`python -I scripts/check_gui_interactive.py` 连续两轮
  17/17——在真实 Defold 窗口内消息驱动（PrintWindow 截图 + WM_CHAR/WM_KEYDOWN/
  SetCursorPos+WM_LBUTTONDOWN 投递，不抢前台、零桌面干扰）验证：点击存/读档槽位、
  键盘命令移动房间、启动剧情、点击提示区推进对白、键盘选项回应、连打回车至剧情完成
  （提示标签消失正向判定 + 一次性交互灰显）、窄屏 390×844 点击存档。全程 stderr 0 错误。
- [x] **HTML5 浏览器实测**（2026-11-20，ZCode 内置浏览器 Chromium WebView，viewport
  1280×800，泵帧驱动）：加载/渲染 0 error；触摸移动房间、喝汤（时辰推进）、一次性
  交互灰显、剧情启动→提示区点按推进→选项 [0] 点按→剧情完成；触摸存档 → IndexedDB；
  页面重载后触摸读档完整恢复（时钟/房间/耗尽状态）。窄屏 390×844 浏览器内渲染受
  webview 遮挡节流限制未截取（canvas 背衬已正确重编程为 390×802；窄屏自适应由桌面
  路径验证）；键盘按键动作在该环境未生效（keyFunc/mouseButtonFunc=null，触摸与文本
  通路正常）。详见 artifacts/WEB-READY.md。
  证据与复核边界（2026-11-21 如实声明）：结果仅以 WEB-READY.md 汇总表留档，
  未留存原始截图与控制台输出；浏览器内 390×844 窄屏渲染与真人前台键盘两项
  待复核，复核前不称全平台验收（移动端真机不属本阶段范围）。
- [x] README / PLAN 验证范围如实更新（网页已在浏览器实测的项才可写「已验证」）。

### 11.5 第二阶段明确不实现

- `wasm_pthread-web`、外部发布/CDN、移动端真机（iOS/Android）打包运行。
- 战斗/物品/货币/商店 flow 与内核新能力（§9 全部保持）。
- GUI 图形化按钮节点（box+icon）；本阶段仍用文字行 + 命中区（文字 MUD 形态）。
