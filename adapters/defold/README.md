# adapters/defold —— Defold 宿主适配层

`adapter.lua` 是把纯 Lua 内核接入 Defold 的唯一粘合层。内核（`kernel/`）不调用任何
Defold API；以下能力都在适配层注入：

| 能力 | 内核侧 | 本适配层实现 |
|---|---|---|
| JSON 解码 | `options.json.decode` | 原生 `json.decode` |
| 内容加载 | 宿主传入解码后的表 | `sys.load_resource` 读打包内自定义资源 |
| 日志 | `options.log` | `print` 前缀包装 |
| 持久化 | 内核只导出/恢复纯数据 record | `sys.save` / `sys.load`（`sys.get_save_file` 槽位路径） |
| 时间/随机 | 预留 seam（本阶段无消费者） | 后续接入 |

## 接入新游戏（替换归鹤渡内容）

1. 把你的 `mud-rooms.json` / `*.story.json` / `game-config.json` 放入工程某目录，
   并在 `game.project` 的 `[project] custom_resources` 中加入该目录。
2. 修改 `adapter.lua` 的 `CONTENT_ROOT` 与 `load_content()` 中的文件清单。
3. 内核不写死任何地点/剧情 id：初始房间由 game-config 的 `initialMudRoomId` 决定，
   文本占位符（`$MALE$` 等）由 `textPlaceholders` 或 `new_session{ placeholders = ... }` 决定。

## 关于 game.project 位置

本仓库的 Defold 工程根是 `lua-rpg/`（`game.project` 在仓库根），使 `require("kernel.*")`
和 `require("adapters.defold.adapter")` 成为原生 Defold 模块路径，避免把内核源码拷贝进
example 造成分叉。示例专属资源都在 `examples/guihe/` 下（bootstrap、内容、字体、输入绑定）。

## 自检

`examples/guihe/main/selftest.script` 在环境变量 `LUA_RPG_SELFTEST=1`（或
game.project `[lua_rpg] selftest = 1`）时，于真实引擎内运行验收走查并
`sys.exit(0/1)`。`python -I scripts/build_example.py --selftest` 一键构建 + 运行。

## 移动端 / 网页注意

- 本阶段只验证了桌面构建 + headless 运行；网页（wasm）与移动端打包尚需按 Defold
  平台矩阵逐一验证，内核本身不使用任何平台相关 API，理论上无需改动。
- 存档在 Defold 中落在 `sys.get_save_file` 的平台用户目录；网页平台的持久化由
  Defold 引擎自行处理（IDBFS），内核不感知。
