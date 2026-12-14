# examples/multi_cross_engine -- 跨引擎、跨品类通用核心演示

展示如何直接使用新版 `kernel/multi/runtime.lua` + `adapters/headless/adapter.lua`（同构于 `adapters/defold/multi_adapter.lua`、`adapters/love2d/adapter.lua` 与 `adapters/godot/adapter.lua`）运行一个**非纯传统 RPG** 的混合示例：
- 定步长仿真调度（`simulation`）
- 通用 Tag / Buff 修饰器容器（`status_effects`）
- 多语言本地化表与语种切换（`localization`）
- 确定性效用 AI 选择器（`utility_ai`）
- 通用任务与奖励（`quests` + `story_quests`）
- 地图移动 ↔ 世界事件 ↔ 经济事务联动（`map_world_events` + `world_events_resources`）
- 版本化存档迁移（`migrations`）

## 运行

```bash
python -I scripts/run_tests.py -q
```
或直接用任意 Lua 5.1 / LuaJIT / Lua 5.4 运行 `examples/multi_cross_engine/cross_engine_example.lua`。
