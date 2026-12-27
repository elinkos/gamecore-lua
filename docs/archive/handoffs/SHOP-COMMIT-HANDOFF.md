# SHOP-COMMIT-HANDOFF.md — shop 购买次数与资源一起完整提交批（2026-11-22）

## 0. 批次与动机

- 缺陷（修复前）：`kernel/multi/resources/shop.lua` 的 `handle.buy` 在 `transact:run`
  **含通知段返回后**才递增 `purchases[purchase_key]`（旧 shop.lua:537-543）。transact:run
  三段冻结为「预检段 → 提交段 → 通知段」（transact.lua:446-470）：通知段首回调抛错时
  **资源（扣款/入包）已完整提交且不回滚**（txn_gate.lua:9-12），而异常跳过递增——
  资源已扣但次数未记，重买即绕过 purchase_limit。
- 修复合同（本批 ask）：①购买次数与资源一起完整提交后才通知；②内部失败次数/资源都
  不变；③通知异常全部提交保留且可存读继续；④不凭异常类型猜已提交；⑤复用现有明确
  回执或最小内部机制；⑥不修改 resources 基础/txn_gate 或其他并行任务文件。
- 本批改动文件（恰三件）：`kernel/multi/resources/shop.lua`、新增
  `tests/test_shop_commit.lua`、本 `SHOP-COMMIT-HANDOFF.md`。其余文件（含
  transact.lua/txn_gate.lua/旧测试/合同/run_tests.lua）零改动。

## 1. 修复机制（shop.lua）

计数先于 `transact:run` 递增（首通知回调即见新次数），run 未提交则按**明确提交回执**
还原；提交与否只看回执/返回值，不看异常类型。异常值恒等原样冒泡（`error(res,0)` 不改形）。

`shop.lua:541-588 handle.buy` 四分支（判定次序冻结不变，形状→未知→量词先行）：

| run 结局 | 判定依据 | 计数 | 资源 | 语义 |
| --- | --- | --- | --- | --- |
| 商店侧 blocked（purchase_limit/currency_not_offered/price_overflow） | 返回值（未触 transact） | 未递增 | 零改动 | shop.lua:546-548 |
| run 返回 blocked（transact 预检失败，零改动零事件） | 返回值 `success~=true` | 还原 saved 原值 | 零改动 | shop.lua:584-587 |
| run 抛错 + 回执 `committed=true, notified=false` | `txn_gate.receipt` 只读 | **保持递增** | 已提交保持 | 通知段异常：计数与资源一起完整已提交、可存读继续（shop.lua:568-578） |
| run 抛错 + 回执 `committed=false` 或无回执 | `txn_gate.receipt` 只读 | 还原 saved 原值 | 已按快照回滚（transact.lua:449-456）或未起跑 | 提交段内部错误/业务失败：次数与资源同步零改动 |
| run 正常返回 success | 返回值 | 保持递增 | 已提交 | 旧正常行为逐字节不变（shop.lua:580-583） |

配套点：

- **窗口在途守卫**（shop.lua:555-560）：`txn_gate.active(session)` 为真（外层事务通知
  段栈内调用，唯一可达态）→ 不递增、不清外层回执，原样 `transact_handle:run(plan)`
  ——begin 重入检查先于清回执（txn_gate.lua:114-126），错误与旧行为逐字节一致
  （transact_reentry 冒泡、外层回执保持 committed=true/notified=false）。
- **还原=递增前原值回写**（saved 原值，nil 回写=删键=未购原状）：本节只此一键，
  原值回写即完全还原，镜像 txn_gate.restore 清-重填口径；纯整数写，不可失败。
- **回执读取只读**：shop 只调用 `txn_gate.active`/`txn_gate.receipt`（txn_gate.lua:64-66/
  100-104 公开查询）；写入面（begin/mark_*/cancel/notify）仍专属 transact:run 与 chest
  转移（shop-chest-contract.md §5 回执边界同款），shop 零触碰。
- 回执语义依据：txn_gate.lua:18-24「明确提交回执」——`committed=true` 仅在提交段全部
  成功后写入（transact.lua:466，先于通知段），通知异常路径窗口已清而回执保留
  （txn_gate.lua:100-104）——正是本读取时刻。回执为 nil ⟺ run 未起跑（active 守卫已
  排除 begin 重入失败路径）⟹ 未提交 ⟹ 还原（防御分支，实际不可达）。
- **可观测原子性论证**：计数与资源不同步的瞬态只存在于 run 调用栈内——提交段无宿主
  代码在栈（事件全缓冲，txn_gate.lua:30-31），通知段回调可见的已是「计数+资源」一致
  新态；blocked/回滚路径在控制权返回宿主前已还原计数。故任何宿主可观测时刻（通知
  回调、blocked 返回、异常冒泡、存档导出）计数与资源恒一致。
- sell 不涉计数，零改动；quote/offers/save_data/validate/load_data 零改动；
  `M.def().requires` 仍为 `{inventory,wallet,transact}`（txn_gate 为模块级共件读取面，
  非能力依赖，chest.lua:70-73/story_resources.lua:60 先例）。

## 2. 集成者待办（阻塞面如实披露，无伪称原子）

1. **旧静态守卫断言精确更新（唯一既有测试失败点）**：`tests/test_shop_chest.lua:147-148`
   ① 组 scan 冻结 shop require 白名单恰 `{kernel.util, kernel.multi.session_state}`，
   现失败：`shop.lua：require 越界 kernel.multi.resources.txn_gate`（本批 ask 明确授权
   「复用现有明确回执」的必然结果——回执读取面在 txn_gate，同族先例 chest.lua:70-73 /
   story_resources.lua:50-60 / mud_resources.lua:34-40）。更新=在该白名单数组加入
   `"kernel.multi.resources.txn_gate"`（镜像同文件 :149-151 chest 行）；新白名单已由
   新专项 tests/test_shop_commit.lua ① 冻结守卫。**除此之外 ②-⑤ 行为断言全部原样
   通过**（旧"反映落后计数"断言经逐条核查不存在——成功/失败路径计数断言与旧时序
   兼容，见 §4 验证记录）。
2. **合同文本更新**（本批无权改合同文件）：`.zcode/shop-chest-contract.md` §1
   :29-31「require 白名单恰 {kernel.util, kernel.multi.session_state}；…shop 不需要
   txn_gate」自本批起失效，应改为「shop 另加 kernel.multi.resources.txn_gate（资源族
   模块级共件，只读 active/receipt——buy 异常路径按明确提交回执判定提交与否）」；
   §4 buy「run 成功后递增 purchases」段同步改为本批 §1 机制表述。
3. **run_tests.lua 接线**：本批按 ask 不改公共入口；`tests/test_shop_commit.lua` 支持
   单文件定向运行（文件尾输出 `TESTS-SHOP-COMMIT PASS n FAIL n`，收尾协议同
   test_shop_chest.lua），由集成者追加进 run_tests.lua 文件清单。
4. 无其他待办：本批未引入对 transact/txn_gate/底座四文件的接口变更需求——
  `txn_gate.active/receipt` 均为已存在公开查询（txn_gate.lua:64-66/100-104），无基础
  接口阻塞。

## 3. 新专项覆盖（tests/test_shop_commit.lua，9 组全过）

① shop require 白名单恰三模块（新不变量）+ legacy 十键 nil；② 旧正常行为（成功
applied/事件序=提交序；余额不足 blocked result 零改动；商店侧三类 blocked 计数零改动）；
③ **首通知见新次数**（首个通知回调内 offers 读得递增 purchased 与完整新态——缺陷回归
核心断言）；④ 首/中通知异常全部提交保留（表哨兵/字符串两类异常值判定一致：原值恒等、
资源已提交、计数保留、receipt committed=true/notified=false、窗口复位）；⑤ 限购不可绕
过+存读继续（通知异常后 save 含计数 → restore → remaining=0 → 再买 purchase_limit →
无限购品续买正常）；⑥ 内部失败次数/资源都不变（提交段桩注入 spend→blocked / add→抛错
——计数还原、资源还原、receipt committed=false、缓冲事件零送达、解除缺陷后可续购）；
⑦ 重入（外层通知回调内同会话再 buy → transact_reentry、内层不递增、外层计数保留、
外层回执未被清除）；⑧ 跨会话（A 通知回调内买 B 独立窗口成功；B 通知异常只保留 B
计数，A 计数/回执/资源分毫不动）；⑨ 价格数量上限（price_overflow 计数零改动；无声明
限购计数兜底：buy 至 MAX_SAFE 成功后再买 1 → purchase_limit、计数保持）。

提交段缺陷注入法镜像 tests/test_resources_atomic.lua:140-260 桩先例（桩 wallet/inventory
def，仅测试文件内构造，不触碰基础源文件）。

## 4. 验证记录（本 ask 实跑；全套未跑，按 ask 不跑）

宿主：`python -I` + lupa Lua 5.1（tools/lupa-lua51），单文件定向运行器
（tests 外临时脚本 /tmp/shopcommit/run_one.py，镜像 scripts/run_tests.py 装配）。

| 命令（均 `python -I /tmp/shopcommit/run_one.py <file>`） | 结果 |
| --- | --- |
| tests/test_shop_chest.lua（改前基线） | PASS 5 FAIL 0 |
| tests/test_shop_chest_integration.lua（改前基线） | PASS 5 FAIL 0 |
| tests/test_shop_commit.lua（改后新专项） | **PASS 9 FAIL 0** |
| tests/test_shop_chest.lua（改后） | PASS 4 FAIL 1（仅 ① require scan，见 §2.1） |
| tests/test_shop_chest_integration.lua（改后） | PASS 5 FAIL 0 |
| tests/test_resources_atomic.lua（改后） | PASS 13 FAIL 0 |
| tests/test_resources_transact.lua（改后） | PASS 13 FAIL 0（R3-STANDALONE） |
| tests/test_story_resources.lua（改后） | PASS 20 FAIL 0 |

**回归有效性验证**（防"测试永不失败"）：临时把 shop.lua buy 还原为旧"run 返回后递增"
时序 → test_shop_commit.lua 变为 PASS 4 FAIL 5，失败恰为缺陷症状（③ 首通知见 0；
④/⑤/⑦/⑧ 计数丢失→绕限购），⑥（内部失败）与 ②⑨（新旧同值路径）仍过——证明各断言
真实钉住本批语义。随后从字节级备份恢复修复版（diff 全等复核），复跑 9/9。临时还原
未留任何残迹（TEMP-REVERT 计数=0）。

846 全套基线未复跑（ask 明示不跑全套）；对全套的唯一预期影响=§2.1 一处旧 scan 断言。

## 5. 语义边界（如实声明）

- 计数递增不在 transact 提交段栈内字面执行（txn_gate.snapshot 仅快照 wallet/inventory
  两节，txn_gate.lua:51；扩其实现即改基础，本批不做）——原子性由「先递增 + 回执判定
  还原」配对达成，且瞬态不可观测（§1 论证）。这不是伪称：回执是 transact:run 的明确
  提交边界（提交/通知段界线 transact.lua:466），判定不依赖异常类型。
- 通知异常后「已送达通知引发的宿主外部副作用不承诺回滚」（resources-contract §6）——
  本批不改此边界，仅保证 shop 节计数与资源一致。
- shop 仍零自身事件、零 plan 新键、零手工扣款/入包；buy/sell/quote/offers 签名与
  成功/blocked 返回形状逐字节不变。
