-- tests/fixtures/multi_battle.lua -- battle 能力 fixture（2026-11-22 生产化批降薄）。
-- 薄适配：通用能力装配已整体迁至生产入口 kernel/multi/battle.lua（合同
-- .zcode/battle-contract.md §3.4/§3.5/§3.7/§3.8 的能力层实现随之单源化）——本文件
-- 仅委托返回同一 def，不复制两套装配。行为冻结：迁移前后经本名取到的 def
-- （name="battle"/version=1/requires={}/setup）与 handle api（begin/advance/act/
-- view/settle/history_view + save_data/load_data/validate/teardown）逐语义一致；
-- tests/test_battle_integration.lua 全部既有断言不变。
-- 白名单（§2/§3.4）：本文件剥注释后恰 require kernel.multi.battle（其 require 集
-- 恰 kernel/util.lua 与 kernel/multi/*，见其文件头）；legacy 十模块隔离断言由
-- tests/test_battle_integration.lua 与 .zcode/verify_battle_public.py 承接。
-- 历史装配原文见生产入口文件头注释（迁移说明）与 BATTLE-HANDOFF.md 生产化批章节。

return require("kernel.multi.battle")
