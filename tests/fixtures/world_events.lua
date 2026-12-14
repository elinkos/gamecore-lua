-- tests/fixtures/world_events.lua -- 世界事件端到端夹具（合同 .zcode/world-events-contract.md
-- §4.3 任务 C：合法包 + 坏包矩阵 + 三事件权重场景）。纯数据 + 组装助手：本文件不
-- require 任何 kernel 模块（纯数据），不触碰 legacy 模块；会话组装归
-- tests/test_world_events_integration.lua（真实 A+B 实体 world_random/world_events）。
--
-- 内容包形状（kernel/multi/world_events.lua 头注；§1.10/§2.2/§2.3）：包级
-- {format="world_events.v1", version=1, events={…}}；事件字段 id/name/description/
-- trigger 必填非空白、weight 缺省 100、once/cooldown/max_occurrences 缺省
-- false/0/0、condition={required_flag/min_age/max_age}、include/exclude 复合条件、
-- branches={{when,target_event_id}}、effects={set_attributes={键=非零整数delta}}。
-- 表达式 type 归一名：always/never/all/any/not/attribute/event_seen_any。

local F = {}

------------------------------------------------------------------
-- 三事件权重场景（同 trigger "explore"，weight 30/20/10；供确定性序列与权重选区）
------------------------------------------------------------------

F.EVENT_HINT = {
    id = "explore_hint", name = "路边提示", description = "路旁立着一块风化的木牌。",
    trigger = "explore", weight = 30,
    effects = { set_attributes = { charm = 1 } },
}
F.EVENT_MERCHANT = {
    id = "explore_merchant", name = "游商", description = "一位游商向你招手。",
    trigger = "explore", weight = 20,
    effects = { set_attributes = { charm = 2, coin = 5 } },
}
F.EVENT_AMBUSH = {
    id = "explore_ambush", name = "伏击", description = "草丛里窜出伏兵！",
    trigger = "explore", weight = 10, max_occurrences = 2,
    effects = { set_attributes = { hp = -3 } },
}

-- 合法包：三事件权重场景 + 资格/分支/条件/效果矩阵（各 trigger 独立，便于定向触发）。
F.EVENT_CEREMONY_ROOT = {
    id = "ceremony_root", name = "授勋礼", description = "仪式开始了。",
    trigger = "ceremony", weight = 50,
    branches = { { when = { type = "always" }, target_event_id = "ceremony_child" } },
    effects = { set_attributes = { blessing = 1 } },
}
F.EVENT_CEREMONY_CHILD = {
    id = "ceremony_child", name = "受勋", description = "勋章挂上胸前。",
    trigger = "ceremony", weight = 50, once = true,
    effects = { set_attributes = { blessing = 2 } },
}
F.EVENT_SECRET = {
    id = "discover_secret", name = "密闻", description = "你听说了仪式背后的密闻。",
    trigger = "discover", weight = 5,
    condition = { required_flag = "initiated" },
    include = { type = "event_seen_any", event_ids = { "ceremony_root" } },
}
F.EVENT_FESTIVAL = {
    id = "festival_aged", name = "年祭", description = "年祭只在中段岁月开放。",
    trigger = "festival", weight = 10,
    condition = { min_age = 3, max_age = 9 },
}
F.EVENT_GUARDED = {
    id = "explore_guarded", name = "禁地", description = "伤重者无法踏入禁地。",
    trigger = "explore", weight = 10,
    exclude = { type = "attribute", attribute_id = "hp", op = "lte", value = 0 },
}
F.EVENT_NEVER = {
    id = "sealed_never", name = "封印之事", description = "封印内的事件永不出现。",
    trigger = "explore", weight = 999,
    include = { type = "never" },
}

-- 三事件权重场景独立包（weight 30/20/10，Σ=60；供确定性序列/权重选区专项）。
function F.package_weights()
    return {
        format = "world_events.v1", version = 1,
        events = { F.EVENT_HINT, F.EVENT_MERCHANT, F.EVENT_AMBUSH },
    }
end

-- 完整合法包（权重三事件 + 分支链 + 条件/资格矩阵）。
function F.package_legal()
    return {
        format = "world_events.v1", version = 1,
        events = {
            F.EVENT_HINT, F.EVENT_MERCHANT, F.EVENT_AMBUSH,
            F.EVENT_CEREMONY_ROOT, F.EVENT_CEREMONY_CHILD,
            F.EVENT_SECRET, F.EVENT_FESTIVAL, F.EVENT_GUARDED, F.EVENT_NEVER,
        },
    }
end

function F.content(package)
    return { world_events = package }
end

------------------------------------------------------------------
-- 坏包矩阵（§1.10 全矩阵；每项 {name=用例名, package=坏包, expect=消息必含子串}）
------------------------------------------------------------------

local function pkg(events)
    return { format = "world_events.v1", version = 1, events = events }
end

local function ev(fields)
    local base = {
        id = "bad_event", name = "坏例事件", description = "用于坏包矩阵。",
        trigger = "explore", weight = 1,
    }
    for k, v in pairs(fields) do
        base[k] = v
    end
    return base
end

F.BAD_PACKAGES = {
    { name = "包级 format 错", package = { format = "world_events.v2", version = 1,
        events = { ev({}) } }, expect = "format" },
    { name = "包级 version 错", package = { format = "world_events.v1", version = 2,
        events = { ev({}) } }, expect = "version" },
    { name = "包级未知键", package = { format = "world_events.v1", version = 1,
        extra = true, events = { ev({}) } }, expect = "未知键" },
    { name = "events 非数组", package = { format = "world_events.v1", version = 1,
        events = { x = 1 } }, expect = "events" },
    { name = "events 空数组", package = { format = "world_events.v1", version = 1,
        events = {} }, expect = "events" },
    { name = "事件 id 重复", package = pkg({ ev({}), ev({}) }), expect = "重复" },
    { name = "事件 id 空白", package = pkg({ ev({ id = "  " }) }), expect = "id" },
    { name = "事件 name 缺失", package = pkg({ { id = "bad_event",
        description = "缺 name 的坏例。", trigger = "explore", weight = 1 } }),
        expect = "name" },
    { name = "事件 trigger 空白", package = pkg({ ev({ trigger = "  \t " }) }),
        expect = "trigger" },
    { name = "weight 负数", package = pkg({ ev({ weight = -1 }) }), expect = "weight" },
    { name = "weight 非整数", package = pkg({ ev({ weight = 1.5 }) }), expect = "weight" },
    { name = "cooldown 负数", package = pkg({ ev({ cooldown = -3 }) }),
        expect = "cooldown" },
    { name = "max_occurrences 负数", package = pkg({ ev({ max_occurrences = -1 }) }),
        expect = "max_occurrences" },
    { name = "once 非布尔", package = pkg({ ev({ once = "yes" }) }), expect = "once" },
    { name = "事件级未知键", package = pkg({ ev({ unknown_field = 1 }) }),
        expect = "未知键" },
    { name = "condition 未知键", package = pkg({ ev({ condition = { wrong = 1 } }) }),
        expect = "未知键" },
    { name = "condition.required_flag 空串",
        package = pkg({ ev({ condition = { required_flag = "" } }) }),
        expect = "required_flag" },
    { name = "condition.min_age 负数",
        package = pkg({ ev({ condition = { min_age = -2 } }) }), expect = "min_age" },
    { name = "condition.max_age 非整数",
        package = pkg({ ev({ condition = { max_age = 2.5 } }) }), expect = "max_age" },
    { name = "include 非表", package = pkg({ ev({ include = "always" }) }),
        expect = "条件" },
    { name = "include type 未知（traitany 不迁移）",
        package = pkg({ ev({ include = { type = "traitany" } }) }),
        expect = "type" },
    { name = "include attribute op 非法",
        package = pkg({ ev({ include = { type = "attribute", attribute_id = "hp",
            op = "~=", value = 1 } }) }), expect = "op" },
    { name = "include attribute value 非整数",
        package = pkg({ ev({ include = { type = "attribute", attribute_id = "hp",
            op = "lt", value = "5" } }) }), expect = "value" },
    { name = "all 空 conditions", package = pkg({ ev({ include = { type = "all",
        conditions = {} } }) }), expect = "conditions" },
    { name = "any conditions 非数组", package = pkg({ ev({ include = { type = "any",
        conditions = 3 } }) }), expect = "conditions" },
    { name = "not 缺 condition", package = pkg({ ev({ include = { type = "not" } }) }),
        expect = "condition" },
    { name = "event_seen_any 空列表", package = pkg({ ev({ include = { type =
        "event_seen_any", event_ids = {} } }) }), expect = "event_ids" },
    { name = "event_seen_any 列表重复", package = pkg({ ev({ include = { type =
        "event_seen_any", event_ids = { "a", "a" } } }) }), expect = "重复" },
    { name = "branches 非数组", package = pkg({ ev({ branches = { when = 1 } }) }),
        expect = "branches" },
    { name = "分支缺 when", package = pkg({ ev({ branches = {
        { target_event_id = "x" } } }) }), expect = "when" },
    { name = "分支 target_event_id 空白", package = pkg({ ev({ branches = {
        { when = { type = "always" }, target_event_id = " " } } }) }),
        expect = "target_event_id" },
    { name = "分支目标未定义", package = pkg({ ev({ branches = {
        { when = { type = "always" }, target_event_id = "ghost_event" } } }) }),
        expect = "未定义" },
    { name = "效果零 delta", package = pkg({ ev({
        effects = { set_attributes = { charm = 0 } } }) }), expect = "delta" },
    { name = "效果 delta 非整数", package = pkg({ ev({
        effects = { set_attributes = { charm = 1.5 } } }) }), expect = "delta" },
    { name = "效果未知键", package = pkg({ ev({
        effects = { add_items = { sword = 1 } } }) }), expect = "未知键" },
}

return F
