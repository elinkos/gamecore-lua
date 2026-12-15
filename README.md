# lua-rpg —— 引擎无关 RPG 内核（Lua）+ 归鹤渡 Defold 示例

纯 Lua（5.1 兼容子集，目标 Defold 网页/移动端）的可复用 RPG 内核；以「归鹤渡」MUD
完整切片验证。原 C#/Godot 工程（`../iml`）保留不动，本目录全部为新增。

## 快速开始

```bash
# 1) 纯 Lua 5.1 测试（138 项：原 115 + 内核扩展 23 已接入公共入口；
#    2026-11-21 本轮验收实跑全绿，lupa 隔离安装在 tools/lupa-lua51）
python -I scripts/run_tests.py

# 2) Defold 桌面构建（产物 build/default）
python -I scripts/build_example.py

# 3) 真实引擎内验收自检（headless，41 项；exit 0 且 SELFTEST-PASS 汇总行才算通过）
python -I scripts/build_example.py --selftest

# 4) 桌面 bundle（artifacts/guihe-win32/）+ 软件渲染窗口启动检查（14s，stderr 0 error）
python -I scripts/build_example.py --bundle --check-window

# 5) 窄屏启动检查（390x844 模拟手机竖屏；要求日志出现 gui size 390x844）
python -I scripts/build_example.py --check-narrow

# 6) 真实 HTML5/wasm-web 构建（release 变体 → artifacts/web/）
python -I scripts/build_example.py --web

# 7) 本地服务 HTML5 bundle（wasm MIME 正确），浏览器打开 http://127.0.0.1:8000/
python -I scripts/serve_web.py
```

工具链（只读引用，未复制未修改）：Java 25 与 bob.jar 来自
`../defold-prototype/scripts/downloads/`；HTML5 wasm 引擎由 bob.jar 内嵌
`libexec/wasm-web` 提供，离线可构建；桌面软件渲染启动时把
`../defold-prototype/tools/mesa-mingw-extracted-20261117/x64` 的
`opengl32.dll`/`libgallium_wgl.dll` 复制进 bundle 副本目录局部加载
（环境变量 `GALLIUM_DRIVER=llvmpipe`、`LIBGL_ALWAYS_SOFTWARE=true`），不改系统驱动。

## 目录

- `kernel/` —— 纯 Lua 内核：内容装载校验、逻辑时钟、MUD 引擎、剧情状态机、存档。
  **不调用任何引擎 API**；JSON 解码/日志/持久化全部由宿主注入（见 `PLAN.md §0/§2`）。
- `adapters/defold/` —— Defold 适配层（sys.load_resource / sys.save / json / log 注入）。
- `examples/guihe/` —— 归鹤渡示例：内容样例（复制自原工程，见 `content/CONTENT-SOURCES.md`）、
  字体与许可、MUD 文字客户端 `main.gui_script`（自适应布局 + 点击/触摸）、
  输入纯逻辑 `input_controller.lua`、引擎内自检 `selftest.script`。
- `tests/` —— 纯 Lua 测试套件（宿主侧含 `lua_json.lua` 解码器；内核不含 JSON 解码）。
- `scripts/` —— `run_tests.py`（python -I + lupa）、`build_example.py`
  （Bob 构建/自检/bundle/窗口检查/HTML5）、`serve_web.py`（本地 wasm 服务）。
- `PLAN.md` —— 模块 API、内容子集、存档格式、验收场景与阶段范围（先读这个）。

## 设计要点（详见 PLAN.md）

- 内核可多实例并存、彼此独立；存档只含稳定 ID 与原始字段，不序列化引擎对象/coroutine。
- 新游戏只通过内容注入：初始房间、剧情、占位符全部来自 game-config/mud-rooms/story，
  「归鹤渡」id 不存在于 `kernel/`。
- 剧情：显式 step 状态机（dialogue/choice/command/branch），稳定确定性提示 ID，
  回复校验（过期提示/非法序号拒绝）；剧情期间 MUD 命令被 `story_busy` 拒绝。
- MUD：look/go/explore/交互别名/引号分词，一次性交互（maxExecutions）与冷却、
  条件（has_story_flag/missing_story_flag/time_slot）、效果（text/advance_time/
  set_story_flag/clear_story_flag/journal）；未知命令与类型一律显式拒绝。
- GUI：输入逻辑全部在纯 Lua `input_controller.lua`（键盘 + 点击/触摸同一语义），
  `main.gui_script` 只做渲染与几何；布局按实际窗口自适应（PLAN §11.2），
  规则一律由内核裁决，UI 不写规则。

## 模块化多品类运行时架构（`kernel/multi/`，推荐新项目入口）

除面向既有 `guihe` 交互叙事项目的兼容入口 `kernel/init.lua` 外，本仓库主推全按需组合的
多品类纯 Lua 内核 **`kernel/multi/`**（兼容 Lua 5.1 / LuaJIT 2.1 / Lua 5.3 / Lua 5.4 / Lua 5.5）：

- **严格按需装配（无题材/RPG 默认绑定）**：`kernel/multi/runtime.lua` + `kernel/multi/game.lua`
  按 `game-config.json`（含 `capabilities` 表、模块内容键，以及顶层 `simulation` /
  `utilityAi` / `enableSimulation` / `enableUtilityAi` 等配置）拓扑组合能力；**未注册的
  模块不会进入运行时实例，也不会向存档 `sections` 注入任何多余字段**。
- **跨品类通用能力模块**：
  - `simulation`（`kernel/multi/simulation.lua`）：定步长仿真调度、防死亡螺旋钳制、倍速与暂停。
  - `status_effects`（`kernel/multi/status_effects.lua`）：Tag、叠层策略与属性修饰器。
  - `localization`（`kernel/multi/localization.lua`）：多语言回退链与 `{key}`/`$key$` 插值。
  - `utility_ai`（`kernel/multi/utility_ai.lua`）：纯效用评分与决策选择器。
  - `quests` / `story_quests`（`kernel/multi/quests.lua`、`kernel/multi/story_quests.lua`）：通用任务目标与奖励联动。
  - `resources` / `clock` / `map` / `world_events` / `battle` / `mud` / `story` / `map_world_events`：均通过事件总线与桥接能力解耦挂载，并支持用户自定义 capability 与两级存档迁移（`migrations.format` + `migrations.sections`）。
- **多引擎适配层与示例**：
  - 适配器：`adapters/defold/multi_adapter.lua`（及单机兼容 `adapters/defold/adapter.lua`）、
    `adapters/love2d/adapter.lua`、`adapters/godot/adapter.lua`、`adapters/headless/adapter.lua`。
  - 多品类/跨引擎示例：`examples/multi_battle/run_example.py`、`examples/multi_cross_engine/run_example.py`。
  - API 速查与跨机器 AI 同步指南：`docs/multi-genre-modules.md`、`docs/ai-sync-and-onboarding.md`。
  - 自动化测试入口：`scripts/run_tests.py`（跨 5 个 Lua 运行时验证 1,100+ 用例）。

## 验证范围（如实声明，2026-11-20 第二阶段）

已验证：

- 纯 Lua 5.1 测试 **138/138（2026-11-21 本轮验收实跑，公共入口
  `python -I scripts/run_tests.py`，TESTS-PASS 138 FAIL 0，stderr 0 行，日志落盘
  `.zcode/public-tests-integration-stdout.log`）**，12 个测试文件：第一阶段 97 项
  （语义/存档/GUI 键盘输入路径）+ 第二阶段 18 项（点击分派、选项 0 基映射、提示区
  翻页、存读档槽位、命中容差、`compute_layout` 三种尺寸钳制、行动行构建与 hide 行为，
  `tests/test_gui_tap.lua`）+ 内核扩展 23 项（test_save_validation 6 / test_mud_lifecycle 9 /
  test_story_cursor 8，本轮已接入公共入口 tests/run_tests.lua）。115/115 与统一入口
  23+82 为历史成绩。
- Defold 1.14.1 桌面（x86_64-win32）构建 + headless 引擎内自检 41/41
  （退出码 0 **且** SELFTEST-PASS 汇总行，timeout 90s，日志落盘
  `build/default/selftest-*.log`）。
- 桌面 bundle 软件渲染窗口启动 14 秒 stderr 0 error（`--check-window`，
  日志 `artifacts/guihe-win32-software/check-window-*.log`）。
- 窄屏 390×844 启动检查（`--check-narrow`）：引擎采纳 display 配置覆盖，
  日志出现 `[lua_rpg] gui size 390x844`（GUI 场景尺寸跟随实际窗口，自适应布局生效），
  stderr 0 error。
- **真实引擎 GUI 交互端到端**（`scripts/check_gui_interactive.py`，连续两轮 17/17）：
  在真实 Defold 窗口内验证点击存/读档槽位、键盘命令移动房间、启动剧情、点击提示区
  推进对白、键盘选项回应、连打回车至剧情完成（一次性交互随后灰显）、窄屏 390×844
  点击存档槽位；截图取证于 `artifacts/guihe-win32-software/gui-e2e-*.png`，
  全程 stderr 0 错误。输入为消息驱动（PrintWindow 截图 + WM_CHAR/WM_KEYDOWN/
  SetCursorPos+WM_LBUTTONDOWN），不抢前台、不影响其他应用。
- **真实** HTML5/wasm-web 构建：`--web` 由官方 bob 1.14.1 产出
  `artifacts/web/`（index.html、dmloader.js、luarpg.wasm ~2.9MB 与 pthread 变体、
  archive/ 分片）；`game.project [html5] scale_mode = Stretch`。
- `scripts/serve_web.py` 本地服务（127.0.0.1，application/wasm MIME）。

浏览器内实测（2026-11-20，ZCode 内置浏览器 Chromium WebView，viewport 1280×800，
详见 `artifacts/WEB-READY.md`）：

- **已验证**：加载/启动渲染完整（控制台 0 error）；触摸行动行移动房间；触摸喝汤
  （时辰推进 + 日志）；一次性交互耗尽灰显；触摸启动剧情、提示区点按推进对白、
  选项 [0] 点按 → hostage 分支、连续点按至「剧情完成： zyty_guihe_ask_aflu」；
  触摸存档 → IndexedDB；**页面重载后触摸读档完整恢复**（时钟/房间/耗尽状态）。
- **环境限制（如实记录）**：webview 被遮挡时 requestAnimationFrame 完全停摆
  （实测 2.5s 0 帧），引擎帧循环冻结、输入无响应——自动化测试以「输入→截图泵帧→
  释放」方式完成；真人前台操作不受影响（面板可见即正常）。窄屏 390×844 的浏览器内
  渲染因此未能截取（canvas 背衬已正确重编程为 390×802，无帧可重绘）；窄屏自适应
  本身已由桌面窗口路径验证（`--check-narrow`）。
- 键盘按键动作在该环境下未生效（keyFunc/mouseButtonFunc 回调为 null，轮询路径被
  帧停摆掩盖；触摸与文本输入通路正常）；真人前台键盘待复核。
- 证据形态（2026-11-21 如实声明）：上述浏览器结果仅以 artifacts/WEB-READY.md 汇总表
  留档，未留存原始截图与控制台输出；浏览器内 390×844 窄屏渲染与真人前台键盘两项
  待复核。

未验证 / 限制：

- 本文档反映第二阶段实现与交接完成状态（2026-11-21 同步）：上述已验证范围之外
  （含浏览器内窄屏 390×844 渲染与真人前台键盘复核）未覆盖，移动端真机不属本阶段
  范围——本阶段不构成全平台验收。
- 移动端真机（iOS/Android）打包运行未验证；窄屏验证手段为桌面窗口 390×844 模拟
  （浏览器内窄屏渲染受上述遮挡节流限制未能截取，待复核）。
- HTML5 bundle 同时包含 wasm 与 pthread 两个引擎变体（bob 1.14 默认行为，
  载入器按环境自选），产物体积约为单变体两倍；未做裁剪。
- GUI 点击命中区为行级矩形（±10px 垂直容差），非逐字符框选。
- 未实现（后续阶段）：物品/背包/货币、地图/商店/战斗 flow、完整剧情表达式求值器、
  限时剧情 key、explore 世界事件（见 PLAN §9）。
