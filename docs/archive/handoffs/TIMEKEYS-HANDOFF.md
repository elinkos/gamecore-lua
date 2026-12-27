-- TIMEKEYS-HANDOFF.md -- 限时剧情 time_keys 集成批交接（2026-11-21，集成者）

## 结论

scope 已批准、A/B/C 实现无真实阻塞 → 本批**已集成**。合同：`.zcode/timekeys-contract.md`。
A/B/C 六个交付文件（kernel/time_keys.lua、kernel/save_service.lua、kernel/state.lua、
kernel/story_engine.lua、kernel/content_loader.lua、tests/test_time_keys{,_save,_story}.lua）
**零改动**：签名与语义逐一对照合同 §2/§3 核实一致，跨模块接线全部落在
kernel/init.lua 与 tests/run_tests.lua，无需最小修改，理由见下。

## 已实现（代码已落地）

1. **kernel/init.lua（接线，唯一改动的既有内核文件）**
   - 顶部 `require("kernel.time_keys")`（init.lua:24）。
   - `collect_expired`：调 time_keys.check_expired（无目标键就地删除、cleared 恰一次），
     有目标条目按（deadline 总时辰数→key 字节序）并入引擎待处理队列 `_pending_timed`，
     同 key 去重（对齐 TimedStoryCoordinator.cs:66-81 的 `_pendingStorySet`）。
   - `attach_timed_story_driver`：订阅 `"clock_changed"`（发源点 mud_engine.lua:438，
     未改 mud_engine）+ 在 new_session 与 M.restore 完成时初始清扫一次
     （对齐 C# 订阅 ClockChangedEvent/SaveLoadedEvent + Bind 初始清扫）。
   - 宿主 API 四个（Engine 方法）：
     - `check_expired_story_keys()` — 清扫+入队，返回本次过期报告（不启动故事）；
     - `drain_expired_story_keys()` — 按序排空：同步完成→acknowledge（成功才确认）；
       挂起在提示→保留键交宿主回应（不自动抢答）；执行失败→记录错误、键保留；
       忙→立即停止不抢当前剧情（对齐 WaitForExternalStoryAsync）；
     - `acknowledge_story_key(expired)` — 三元组校验确认；
     - `get_time_keys()` — 合同 §1.2 视图（key 字节序）。
   - **与 C# 的唯一职责差异（记录理由）**：C# 协调器 CallDeferred 自动排空启动故事；
     本仓按本批集成约束「不强行自动抢剧情」，事件内只做清扫+入队通知，
     排空改由宿主显式调用 `drain_expired_story_keys`（test_time_keys_story.lua 与
     集成用例均按宿主角色模拟调用）。其余职责（唯一调用方、成功才确认、失败保留、
     忙不抢）与 TimedStoryCoordinator.cs 一致。
2. **tests/run_tests.lua**：files 表追加 4 文件，顺序按合同 §5：
   test_time_keys → test_time_keys_save → test_time_keys_story → test_time_keys_integration。
3. **tests/test_time_keys_integration.lua（新，12 用例）**：验收清单 ↔ 用例：
   设置/清除/覆盖+命令谓词加载运行=用例1；期限相等不触发/超过触发/带目标幂等=用例2；
   带目标排序+排空确认=用例3；无目标删除/cleared 恰一次=用例4；排空挂起不抢答+
   手动确认=用例5；忙时不抢剧情=用例6；三元组失败保留重试=用例7；排空失败保留重试=用例8；
   存读往返=用例9；读档通知（恢复清扫+入队）=用例10；坏档/版本策略=用例11；加载校验=用例12。
   故障/边界均为真实断言（code、消息含字段名、事件计数、键保留/删除、排序逐位）。
4. **.zcode/verify_timekeys_parity.py（新）**：`python -I` + 现有 tools/lupa-lua51，
   运行公共入口 tests/run_tests.lua **一次**，解析真实输出检查：运行器正常结束、
   FAIL==0、PASS≥138、本批 4 个专项文件确有执行（各有 `-- tests/...` 标记且 ≥1 个
   [PASS]）、无 [FAIL] 行。全过 → 尾行 `TIMEKEYS-PARITY-PASS pass=<p> fail=<f>
   baseline_min=138 batch_files=4`，退出码 0；任一失败 → `TIMEKEYS-PARITY-FAILED`
   + 逐条原因，退出码非 0（环境问题为 2）。结论全部来自解析，无硬编码成功。

## 本轮已运行（定向验证，非全量套件）

驱动器为仓库外临时脚本（TEMP/tkcheck/run_one.py，独立 LuaRuntime，lupa.lua51 同官方宿主）：

- 4 个新测试文件：`python -I run_one.py tests/test_time_keys.lua tests/test_time_keys_save.lua
  tests/test_time_keys_story.lua tests/test_time_keys_integration.lua`
  → 15/13/12/12 全过，FAIL 0（初版 2 处断言字段笔误已修正：Engine:story_reply 报
  `outcome="story_completed"` 而非 status）。
- 6 个受本批改动影响的既有文件（定向回归）：test_content_loader 20、test_save 17、
  test_save_validation 6、test_story 10、test_mud 14、test_integration 4 —— 全过 FAIL 0。
- 编译级检查：8 个相关 .lua 经 lupa `loadfile` 全 OK；`python -I -m py_compile
  .zcode/verify_timekeys_parity.py` OK。
- parity 脚本解析逻辑用合成输出单测（不跑套件）：汇总行解析、段落切分、
  专项缺失/零通过检查、失败原因输出均按预期。
- **版本相关旧断言：无需更新**（grep 实证 test_save/test_save_validation 仅字段级断言、
  无 record.story 整体形状断言、12 个既有测试文件无 time_keys 引用；原 138 项基数不变，
  新增 52 项 → 预期全量 190）。

## 待运行（脚本职责，本轮按约束未跑全量）

- `python -I .zcode/verify_timekeys_parity.py`
- 预期：`TIMEKEYS-PARITY-PASS pass=190 fail=0 baseline_min=138 batch_files=4`，
  退出码 0（190 = 138 原基线 + 52 新增；并发新增只会更大）。
- 若非 0 退出：按输出的失败原因与 [FAIL] 明细处理，不要把失败解读为脚本缺陷——
  脚本所有判定均来自对 run_tests.lua 实际输出的解析。
- 未验证项如实声明：全量套件、test_clock/test_mud_lifecycle/test_acceptance_semantics/
  test_story_cursor/test_gui_input/test_gui_tap 五文件本轮未单独跑，由上述脚本统一覆盖。

## 遗留（范围外，未做）

- 地图条件 has_time_key/not_has_time_key（C# MapConditionInvocationParser.cs:45-46，
  需改 mud_engine.lua/CONDITION_TYPES——实际白名单在 kernel/content_loader.lua:16-20）：
  合同 §6 明确范围外，未顺手实现。
- scope 批注三条的处置：①limit_days≤0 加载期 content_invalid vs C# 执行期异常的不对称
  ——按合同 §3.2 现状保留未改；②entries_to_record(nil) ——save_service.lua:52 已以
  `or {}` 防御、time_keys.lua:219-221 对非表抛 invalid_argument，无需再改；③§6 措辞
  小误（CONDITION_TYPES 归属）仅为文档问题。
