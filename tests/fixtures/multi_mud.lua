-- tests/fixtures/multi_mud.lua -- 可选 mud 能力与三桥验收 fixture（合同
-- .zcode/optional-mud-contract.md §12）。纯数据 + 组装助手：mud 房间数组（raw 形）、
-- story 文档、资源 content 切片、按组合裁剪的 content 组装助手。本文件不 require 任何
-- kernel 模块（纯数据），不触碰 legacy RPG 模块；会话组装归 tests/test_multi_mud.lua
-- 与 tests/test_multi_mud_bridges.lua。
--
-- 词表组合矩阵（合同 §5）：
--   基座（无桥）：text/set_story_flag/clear_story_flag/journal + has/missing_story_flag，
--     cooldown 必须 0，flow 禁——ROOMS_BASE。
--   +mud_clock：time_slot 条件 / advance_time 效果 / cooldown>0——ROOMS_WITH_CLOCK。
--   +mud_story：story flow——ROOMS_WITH_FLOW。
--   +mud_resources：transact 效果——ROOMS_WITH_RES。
-- 未组合桥而引用 → 装载期 content_invalid（消息含「需组合 X 桥」），BAD_* 为逐条坏内容。

local F = {}

------------------------------------------------------------------
-- 基座房间（零受限词表；mud-only 会话可装载可运行）
------------------------------------------------------------------

-- 石厅：出口（east→vault / north→closet）+ 交互对象（文本/旗标/日志/一次性生命周期/
-- 条件门）。cooldown 全 0、无 flow、无 time_slot、无 transact。
F.room_hall = {
    id = "hall",
    name = "石厅",
    description = "一间昏暗的石厅。",
    exits = {
        { direction = "east", targetRoomId = "vault", label = "石门", aliases = { "门" } },
        { direction = "north", targetRoomId = "closet", aliases = { "洞口" } },
    },
    interactables = {
        { id = "note_board", name = "告示板", command = "read", aliases = { "board" },
          description = "一块字迹斑驳的告示板。",
          effects = { { type = "text", text = "板上写着：先扳拉杆，再开石门。" } } },
        { id = "lever", name = "拉杆", command = "pull", aliases = { "杆" },
          effects = { { type = "set_story_flag", targetId = "lever_pulled" },
                      { type = "text", text = "拉杆扳下，机关咔哒作响。" } } },
        { id = "lever_off", name = "复位杆", command = "release", aliases = { "release" },
          effects = { { type = "clear_story_flag", targetId = "lever_pulled" },
                      { type = "text", text = "拉杆复位。" } } },
        { id = "vault_door", name = "机关门", command = "open", aliases = { "机关" },
          conditions = { { type = "has_story_flag", targetId = "lever_pulled",
                           message = "拉杆尚未扳下。" } },
          effects = { { type = "text", text = "石门发出低沉的摩擦声，缓缓打开。" } } },
        { id = "seal_gate", name = "封印门", command = "unseal", aliases = { "seal" },
          conditions = { { type = "missing_story_flag", targetId = "lever_pulled" } },
          effects = { { type = "text", text = "封印完好无损。" } } },
        { id = "journal_stone", name = "刻石", command = "carve", aliases = { "stone" },
          effects = { { type = "journal", text = "在刻石上记下一笔。" } } },
        { id = "old_box", name = "旧匣", command = "open", aliases = { "box" },
          execution = { maxExecutions = 1, exhaustedMessage = "旧匣已经空了。",
                        exhaustedBehavior = "show" },
          effects = { { type = "text", text = "匣中有一枚铜钥匙。" } } },
        { id = "hidden_niche", name = "暗格", command = "probe", aliases = { "niche" },
          execution = { maxExecutions = 1, exhaustedBehavior = "hide" },
          effects = { { type = "journal", text = "摸到了一个暗格。" } } },
        { id = "broken_switch", name = "坏开关", command = "tap", aliases = { "switch" },
          execution = { maxExecutions = 1, exhaustedBehavior = "disable" },
          effects = { { type = "text", text = "开关毫无反应。" } } },
    },
}

-- 密室：回程出口 + 挂载受限词表交互对象的基座壳（clock/story/res 组合按需追加）。
F.room_vault = {
    id = "vault",
    name = "密室",
    description = "",
    exits = {
        { direction = "west", targetRoomId = "hall", aliases = {} },
    },
    interactables = {
        { id = "return_stone", name = "回廊石", command = "step", aliases = { "back" },
          effects = { { type = "text", text = "你退回石厅。" } } },
    },
}

-- 死角小间：无出口（look 显示「出口：无」）。
F.room_closet = {
    id = "closet",
    name = "壁龛",
    description = "仅容一人的壁龛。",
    exits = {},
    interactables = {},
}

F.base_rooms = { F.room_hall, F.room_vault, F.room_closet }

------------------------------------------------------------------
-- 受限词表交互对象（按组合追加进密室）
------------------------------------------------------------------

-- +mud_clock：时辰条件 / advance_time / 冷却（独立 cooldownBehavior）。
F.hour_door = {
    id = "hour_door", name = "时辰门", command = "knock", aliases = { "hour" },
    conditions = { { type = "time_slot", timeSlots = { 3, 4 } } },
    effects = { { type = "text", text = "门上时辰吻合。" } } }
F.hourglass = {
    id = "hourglass", name = "沙漏", command = "flip", aliases = { "glass" },
    effects = { { type = "advance_time", timeSlots = 2 } } }
F.dayglass = {
    id = "dayglass", name = "日晷", command = "turn", aliases = { "dial" },
    effects = { { type = "advance_time", timeSlots = 1, days = 1 } } }
F.cool_lever = {
    id = "cool_lever", name = "冷却闸", command = "cool", aliases = { "cool" },
    execution = { cooldownTimeSlots = 3, cooldownBehavior = "show",
                  cooldownMessage = "闸门还在咬合。" },
    effects = { { type = "text", text = "冷却闸缓缓开启。" } } }
F.cool_hidden = {
    id = "cool_hidden", name = "隐蔽闸", command = "cool", aliases = { "hidden_cool" },
    execution = { cooldownTimeSlots = 2, cooldownBehavior = "hide" },
    effects = { { type = "text", text = "隐蔽闸开启。" } } }

-- +mud_story：story flow（目标段见 DOC_SHRINE）。
F.shrine = {
    id = "shrine", name = "祭坛", command = "pray", aliases = { "altar" },
    flow = { type = "story", targetId = "shrine_seg" } }

-- 镜像消费门：条件读 story→mud 旗标镜像（shrine_blessed 经 story set_flag 命令步置入、
-- 镜像写入 mud 节 flags）——验证镜像单向可见性（story_resources 式桥接消费）。
F.mirror_gate = {
    id = "mirror_gate", name = "镜像门", command = "mirror", aliases = { "mirror" },
    conditions = { { type = "has_story_flag", targetId = "shrine_blessed",
                     message = "祭坛的祝福尚未降临。" } },
    effects = { { type = "text", text = "镜像门应声而开。" } } }

-- +mud_resources：transact 效果（付 2 币得 1 钥匙；其后一条纯文本——声明序语义）。
F.pay_door = {
    id = "pay_door", name = "捐纳门", command = "pay", aliases = { "pay" },
    effects = {
        { type = "transact", rule = {
            conditions = { min_balances = { coin = 2 } },
            effects = { charge = { coin = 2 }, grant_items = { key = 1 } } } },
        { type = "text", text = "铜门开启。" } } }
-- 免费领物（transact 成功路径；无前置纯效果，便于恰一次恢复断言）。
F.free_key = {
    id = "free_key", name = "钥匙匣", command = "take", aliases = { "free_key" },
    effects = { { type = "transact", rule = { effects = { grant_items = { key = 1 } } } } } }

-- 组装：往密室交互对象表尾追加。深拷贝房间壳（测试会对返回内容做就地变异——
-- 例如改出口目标/时辰表——不得污染共享定义表）。
local function deepcopy(value)
    if type(value) ~= "table" then
        return value
    end
    local out = {}
    for k, v in pairs(value) do
        out[k] = deepcopy(v)
    end
    return out
end

local function with_vault(extras)
    local hall = deepcopy(F.room_hall)
    local vault = deepcopy(F.room_vault)
    local vault_inter = {}
    for _, inter in ipairs(vault.interactables) do
        vault_inter[#vault_inter + 1] = inter
    end
    for _, extra in ipairs(extras or {}) do
        vault_inter[#vault_inter + 1] = deepcopy(extra)
    end
    vault.interactables = vault_inter
    return { hall, vault, deepcopy(F.room_closet) }
end

F.rooms_base = function() return with_vault({}) end
F.rooms_clock = function() return with_vault({ F.hour_door, F.hourglass, F.dayglass,
    F.cool_lever, F.cool_hidden }) end
F.rooms_flow = function() return with_vault({ F.shrine, F.mirror_gate }) end
F.rooms_res = function() return with_vault({ F.pay_door, F.free_key }) end
F.rooms_all = function() return with_vault({ F.hour_door, F.hourglass, F.dayglass,
    F.cool_lever, F.cool_hidden, F.shrine, F.mirror_gate, F.pay_door, F.free_key }) end

------------------------------------------------------------------
-- story 文档（multi story raw 形 {version=1, segments=[…]}）
------------------------------------------------------------------

-- 祭坛段：纯命令步（set_flag）→ 同步完成（无挂起；对白步会挂起等待回应）。
F.DOC_SHRINE = {
    version = 1,
    segments = {
        { name = "shrine_seg", steps = {
            { kind = "command", name = "set_flag", args = { "shrine_blessed" } },
        } },
    },
}

-- 挂起段（choice）：祭坛 flow 目标即本段（rooms_flow 的 shrine → shrine_seg）——
-- 测 flow 启动后 story busy 门与 res.story.prompt。
F.DOC_GATE = {
    version = 1,
    segments = {
        { name = "shrine_seg", steps = {
            { kind = "choice",
              prompt = { speaker = "石门", text = "推还是拉？" },
              options = {
                  { text = "推", steps = { { kind = "dialogue", speaker = "旁白",
                      text = "门开了。" } } },
                  { text = "拉", steps = { { kind = "dialogue", speaker = "旁白",
                      text = "门纹丝不动。" } } },
              } },
        } },
    },
}

------------------------------------------------------------------
-- content 组装助手（multi.new_game options.content 形状）
------------------------------------------------------------------

F.content = function(rooms)
    return { mud_rooms = rooms }
end

F.content_story = function(rooms, doc)
    return { mud_rooms = rooms, story_segments = doc }
end

-- 资源切片（coin/key 为宿主声明名）。
F.content_res = function(rooms, coin)
    return {
        mud_rooms = rooms,
        wallet = { currencies = { coin = coin or 0 } },
        inventory = { items = { key = { name = "铜钥匙" },
            ore = { name = "矿石" } } },
    }
end

------------------------------------------------------------------
-- 坏内容（词表使能门逐条；引用解析坏档）
------------------------------------------------------------------

-- 未组合 clock 桥引用 time_slot 条件 → 「需组合 mud_clock 桥」。
F.BAD_TIME_SLOT = function()
    local rooms = with_vault({ {
        id = "bad_hour", name = "坏时辰门", command = "knock", aliases = {},
        conditions = { { type = "time_slot", timeSlots = { 3 } } },
        effects = { { type = "text", text = "x" } } } })
    return rooms
end

-- 未组合 clock 桥引用 advance_time 效果 → 「需组合 mud_clock 桥」。
F.BAD_ADVANCE_TIME = function()
    return with_vault({ {
        id = "bad_hourglass", name = "坏沙漏", command = "flip", aliases = {},
        effects = { { type = "advance_time", timeSlots = 1 } } } })
end

-- 未组合 clock 桥 cooldown>0 → 「需组合 mud_clock 桥」。
F.BAD_COOLDOWN = function()
    return with_vault({ {
        id = "bad_cool", name = "坏冷却闸", command = "cool", aliases = {},
        execution = { cooldownTimeSlots = 1 },
        effects = { { type = "text", text = "x" } } } })
end

-- 未组合 story 桥引用 flow → 「需组合 mud_story 桥」。
F.BAD_FLOW = function()
    return with_vault({ {
        id = "bad_shrine", name = "坏祭坛", command = "pray", aliases = {},
        flow = { type = "story", targetId = "shrine_seg" } } })
end

-- 未组合 resources 桥引用 transact → 「需组合 mud_resources 桥」。
F.BAD_TRANSACT = function()
    return with_vault({ {
        id = "bad_pay", name = "坏捐纳门", command = "pay", aliases = {},
        effects = { { type = "transact", rule = { effects = { charge = { coin = 1 } } } } } } })
end

-- 全集外类型 → 既有「不支持」文案（逐字保留）。
F.BAD_UNKNOWN_EFFECT = function()
    return with_vault({ {
        id = "bad_eff", name = "坏效果", command = "zap", aliases = {},
        effects = { { type = "add_item", targetId = "某物", quantity = 1 } } } })
end
F.BAD_UNKNOWN_CONDITION = function()
    return with_vault({ {
        id = "bad_cond", name = "坏条件", command = "zap", aliases = {},
        conditions = { { type = "has_silver", amount = 10 } },
        effects = { { type = "text", text = "x" } } } })
end
F.BAD_UNKNOWN_FLOW = function()
    return with_vault({ {
        id = "bad_flow", name = "坏流", command = "zap", aliases = {},
        flow = { type = "shop", targetId = "shop_x" } } })
end

-- 引用解析：出口目标房间不存在 / flow 目标段不存在（story 桥组合时）。
F.BAD_EXIT_TARGET = function()
    local rooms = with_vault({})
    rooms[1].exits[1].targetRoomId = "no_such_room"
    return rooms
end
F.BAD_FLOW_TARGET = function()
    local rooms = with_vault({ {
        id = "orphan_shrine", name = "孤儿祭坛", command = "pray", aliases = {},
        flow = { type = "story", targetId = "no_such_seg" } } })
    return rooms
end

-- transact 效果结构坏档：缺 rule / rule.effects 非表。
F.BAD_TRANSACT_SHAPE = function()
    return with_vault({ {
        id = "bad_rule", name = "坏规则", command = "pay", aliases = {},
        effects = { { type = "transact" } } } })
end

-- 无 flow 无 effects 的交互对象（既有文案）。
F.BAD_EMPTY_INTERACTABLE = function()
    return with_vault({ {
        id = "empty_thing", name = "空对象", command = "empty", aliases = {} } })
end

return F
