# Lua 跨品类通用核心模块与引擎适配器速查（`kernel/multi/`）

适用版本：Lua 5.1 / LuaJIT 2.1 / Lua 5.3 / Lua 5.4 / Lua 5.5。  
所有模块仅依赖 `kernel.util` 与 `kernel.multi.session_state`（及 `quests` / `story_quests` 按需引用的 `kernel.multi.resources.txn_gate`），零 `kernel/init.lua` 依赖，零引擎全局变量假设。

---

## 1. 通用核心能力一览

| 模块名（Capability ID） | 对应文件 | 核心常用方法 |
| :--- | :--- | :--- |
| `simulation` | `kernel/multi/simulation.lua` | `schedule_after(id, delay_ticks, prio)`、`schedule_every(id, delay_ticks, interval_ticks, prio)`、`cancel(id)`、`step(dt)` → `{ executed_ticks, tick, clamped, fired_tasks }`、`set_time_scale(scale)`、`set_paused(bool)`、`snapshot()` |
| `status_effects` | `kernel/multi/status_effects.lua` | `apply(effect_id, duration_ticks)`、`remove(effect_id)`、`clear_tag(tag)`、`tick(delta_ticks)`（支持周期 DoT/HoT 触发）、`has(effect_id)`、`has_tag(tag)`（O(1) 层级父子 Tag）、`stacks(effect_id)`、`evaluate_stat(base_value, stat_id)`、`active_view()` |
| `localization` | `kernel/multi/localization.lua` | `set_locale(locale)`、`locale()`、`t(key, args)`（支持回退链与 `{key}`/`$key$` 插值） |
| `utility_ai` | `kernel/multi/utility_ai.lua` | `decide(candidates, context)`、`evaluate(candidates, context)`（确定性乘积打分，同分按 `id` 字典序破平） |
| `quests` | `kernel/multi/quests.lua` | `accept(quest_id)`、`advance(quest_id, objective_id, delta)`、`complete(quest_id)`、`is_completed(quest_id)` |
| `story_quests` | `kernel/multi/story_quests.lua` | 在剧情命令层联动 `quests`（`quest_accept` / `quest_advance` / `quest_complete`）与条件分支 `quest_ready("...")` |
| `map_world_events` | `kernel/multi/map_world_events.lua` | 将地图移动等事件自动桥接至 `world_events` 并支持经 `world_events_resources` 发放奖励 |
| `net_sync` | `kernel/multi/net_sync.lua` | 可选联网同步模块：`bind_transport` / `connect` / `disconnect` / `send_reliable` / `send_unreliable` / `push_local_input`（O(1) 环形缓冲）/ `acknowledge_inputs` / `last_acked_seq` / `reconcile_position` / `ingest_snapshot` / `sample_entity` / `remove_entity` / `prune_entities` / `clear` / `register_channel_handler` / `pump(dt)` + 内置测试回环桩 `new_loopback_pair` |
| `abilities` | `kernel/multi/abilities.lua` | 通用类 UE GAS 能力系统（默认瞬发，可配分段、充能池、O(1) 层级 Tag 与周期 DoT/HoT 联动）：`get_attr_base` / `set_attr_base` / `modify_attr_base` / `get_attr_current` / `add_tag` / `remove_tag` / `has_tag` / `cooldown` / `charges` / `restore_charges` / `is_active` / `active_phase` / `can_activate` / `activate` / `tick` / `cancel` / `cancel_by_tag` / `confirm_execution` |

---

## 2. 四大引擎适配器与跨品类配置透传

所有 4 个适配器统一经 `adapters/shared.lua` 的 `forward_runtime_options` 向 `kernel/multi/runtime.lua` 透传配置（消除字段漂移）；`game.project` 已声明 `[library] include_dirs = kernel,adapters` 供 Defold 直接作为依赖库挂载：

- **Defold（推荐多品类入口）**：`adapters/defold/multi_adapter.lua`（同目录下保留旧版单机适配文件 `adapters/defold/adapter.lua` 供兼容）
  - 桥接 `sys.load_resource`、`sys.get_save_file`、`sys.save` / `sys.load`（支持 `save_format = "table"` 或 `"json"`）与原生 `json`。
- **LÖVE2D（LuaJIT）**：`adapters/love2d/adapter.lua`
  - 桥接 `love.filesystem`、`love.math.random` 与内嵌 `kernel/multi/json.lua`。
- **Godot 4+（Lua GDExtension / 桥接）**：`adapters/godot/adapter.lua`
  - 通过注入 `GodotBridge`（`read_text`、`write_text`、`file_exists`、`delete_file`）隔离 `res://` 与 `user://`。
- **无引擎纯 Lua / 服务端 / CI**：`adapters/headless/adapter.lua`
  - 提供零 I/O 内存存储（`memory_content_source`、`memory_persistence`）及可选标准文件存储（`fs_content_source`、`fs_persistence`）。

示例启动：
- `python -I examples/multi_battle/run_example.py`
- `python -I examples/multi_cross_engine/run_example.py`

## 新增模块与彻底去耦合更新（2027-01）

- **`kernel/common/calendar.lua` 与 `kernel/common/expr/`**：纯工具已从顶层旧 `kernel/` 迁移至 `kernel/common/`，`kernel/multi/*` 对顶层旧 `kernel/` 零引用。
- **`kernel/multi/runtime.lua` 按需懒加载**：顶部改为 `CAP_LOADERS` 懒加载表（保留字面 `require` 供 Defold 打包器与静态守卫识别），运行期仅加载实际启用的模块。
- **`kernel/multi/cards.lua`**：跨品类确定性牌堆/手牌/弃牌/消耗管理（支持外部 `random.next_int` 端口或内置确定性 LCG、手牌上限、自动重洗与完整存读往返）。
- **`kernel/multi/turn_queue.lua`**：跨品类回合队列、先攻排序（`initiative` 降序 + `id` 字典序）、阶段与行动点（AP）控制器（完整存读往返）。
