-- kernel/content_loader.lua -- JSON 解码后内容子集的校验与装配。
--
-- 输入：宿主已用注入的 json.decode 解码好的三份内容表（game-config / mud-rooms / story）。
-- 输出：规范化后的内容仓储（snake_case 内部结构），装配失败聚合所有错误后抛
--       { code="content_invalid", message=... }。
--
-- 子集范围见 PLAN.md §3。类型判别字段（condition/effect/step/command/flow 类型）严格校验，
-- 未知即加载失败（显式拒绝，不默默当成功）；已知对象上的其它键忽略并记 warning 列表。
-- interaction/剧情批新增（契约 interaction-story-contract.md §4）：story 步骤 kind=jump
-- （target 加载期校验非空 + 第二遍校验目标段存在）、出口 conditions 装载、
-- execution.cooldownBehavior（与 exhaustedBehavior 共用 show/hide/disable 值集）。
--
-- 本批合同 .zcode/optional-story-contract.md §4.2/§4.4：story 装载子集（Checker、
-- load_when/load_step(s)/load_story/check_jump_targets）提取至 kernel/multi/story_content.lua
-- 为唯一实现，本文件降为委托方——公共常量签名零变；story 校验错误/警告经注入的共享
-- Checker 汇入既有聚合（同一次 fail，消息格式与聚合行为不变）。allow_expr=false：
-- 旧 ["pred",…] 格式行为零变，字符串 when 沿用既有"非数组"拒绝（legacy 不启用表达式 when）。
--
-- 本批合同 .zcode/optional-mud-contract.md §4.5：mud 装载子集（parse_time_slot_list/
-- load_condition/load_effect/load_execution/load_flow/forbid_pipe/load_interactable/
-- load_mud_rooms/mud 引用解析）提取至 kernel/multi/mud_content.lua 为唯一实现，本文件
-- 降为委托方——词表传现全集、allow_cooldown=true（legacy 行为零变；transact 为 multi
-- 新词表、legacy 词表不含），mud/config 与 story 校验错误仍汇入同一共享 Checker、同一
-- 次聚合 fail。EXHAUSTED_BEHAVIORS/COOLDOWN_BEHAVIORS 单源随提取迁入 mud_content
-- （本文件委托引用，公共常量签名零变）。config 引用解析（initial/post 房间）留在本文件；
-- 装载次序调整为 config → story → mud → config 引用（mud flow 目标存在性需段映射，
-- 经 mud_content.flow_target_exists 回调读取已装载段映射；跨类别错误记录次序随之
-- 变化，聚合"共 N 处"行为不变——optional-mud-contract §A 登记）。

local util = require("kernel.util")
local clock_mod = require("kernel.clock")
local story_predicates = require("kernel.story_predicates")
local story_content = require("kernel.multi.story_content")
local mud_content = require("kernel.multi.mud_content")

local M = {}

-- 支持的子集清单（供校验与文档对齐；legacy 现全集=使能词表原样传 mud_content）
M.CONDITION_TYPES = {
    has_story_flag = true,
    missing_story_flag = true,
    time_slot = true,
}
M.EFFECT_TYPES = {
    text = true,
    advance_time = true,
    set_story_flag = true,
    clear_story_flag = true,
    journal = true,
}
M.FLOW_TYPES = { story = true }

-- 剧情谓词注册表与 kernel/story_predicates.lua 单一来源（REGISTRY 为冻结接口，
-- 契约 interaction-story-contract.md §4：has_flag / not_has_flag / has_time_key /
-- not_has_time_key，值=参数个数）。剧情侧严格旗标语义由 story_predicates 实现本表不复制。
M.STORY_PREDS = story_predicates.REGISTRY -- 名称 -> 参数个数

-- 剧情命令注册表（值=装载校验描述表，形状=story_content 注入契约 {arity, check}）：
-- check 为命令自带校验闭包（文案与规则 = 原 load_step command 分支逐字节保留）。
-- 未知命令的"支持：…"清单文本无法从注册表推导（表遍历无序），以声明序常量供 story_content。
local STORY_COMMAND_ORDER = { "set_flag", "clear_flag", "log", "set_time_key", "clear_time_key" }
M.STORY_COMMANDS_TEXT = table.concat(STORY_COMMAND_ORDER, " / ")
M.STORY_PREDS_TEXT = "has_flag / not_has_flag / has_time_key / not_has_time_key"

-- set_flag / clear_flag / log：原 :537-546 规则（1 个非空字符串，参数均须字符串）。
local function check_string_command(checker, name, args, path)
    for i, arg in ipairs(args) do
        if type(arg) ~= "string" then
            checker:error(string.format("%s.args[%d]", path, i), "参数必须是字符串。")
        end
    end
    if #args ~= 1 or type(args[1]) ~= "string" or args[1] == "" then
        checker:error(path .. ".args", string.format("命令 %s 需要且只需要 1 个非空字符串参数。", name))
    end
end

-- set_time_key：原 :512-531（2..3 参；key 非空字符串；days 必须是 JSON 整数字面量 ≥1
-- （数字串不收）；target 可选字符串允许空串；target 不做加载期存在性校验——C# 为执行期）。
local function check_set_time_key(checker, name, args, path)
    if #args < 2 or #args > 3 then
        checker:error(path .. ".args", string.format(
            "命令 set_time_key 需要 2..3 个参数（key, days[, target]），实际 %d 个。", #args))
    else
        if type(args[1]) ~= "string" or args[1] == "" then
            checker:error(path .. ".args[1]", "set_time_key 的 key 必须是非空字符串。")
        end
        if not util.is_integer(args[2]) or args[2] < 1 then
            checker:error(path .. ".args[2]",
                "set_time_key 的 days 必须是 ≥1 的整数字面量（数字串不收）。")
        end
        if #args == 3 and type(args[3]) ~= "string" then
            checker:error(path .. ".args[3]",
                "set_time_key 的 target 必须是字符串（允许空串）。")
        end
    end
end

-- clear_time_key：原 :533-536（恰 1 个非空字符串）。
local function check_clear_time_key(checker, name, args, path)
    if #args ~= 1 or type(args[1]) ~= "string" or args[1] == "" then
        checker:error(path .. ".args", "命令 clear_time_key 需要且只需要 1 个非空字符串参数。")
    end
end

M.STORY_COMMANDS = {
    set_flag = { arity = { 1, 1 }, check = check_string_command },
    clear_flag = { arity = { 1, 1 }, check = check_string_command },
    log = { arity = { 1, 1 }, check = check_string_command },
    set_time_key = { arity = { 2, 3 }, check = check_set_time_key },
    clear_time_key = { arity = { 1, 1 }, check = check_clear_time_key },
}

-- 生命周期行为合法值集：单源随提取迁入 kernel/multi/mud_content.lua
-- （optional-mud-contract.md §4.2），本文件委托引用（公共常量签名零变）。
M.EXHAUSTED_BEHAVIORS = mud_content.EXHAUSTED_BEHAVIORS
M.COOLDOWN_BEHAVIORS = M.EXHAUSTED_BEHAVIORS

------------------------------------------------------------------
-- 校验收集器：提取至 kernel/multi/story_content.lua（本文件经 story_content.Checker 复用，
-- mud/config 与 story 校验错误仍汇入同一收集器、同一次聚合 fail）
------------------------------------------------------------------

local Checker = story_content.Checker

------------------------------------------------------------------
-- game-config（content_loader.lua:390-426 verbatim，config 留守本文件）
------------------------------------------------------------------

local function load_config(checker, raw, content)
    if type(raw) ~= "table" then
        checker:error("game_config", "配置必须是对象。")
        return
    end
    local config = {
        version = checker:optional_int(raw, "version", "game_config", 1, 1),
        game_id = checker:optional_string(raw, "gameId", "game_config", "default"),
        initial_mud_room_id = checker:optional_string(raw, "initialMudRoomId", "game_config", ""),
        post_story_sandbox_mud_room_id =
            checker:optional_string(raw, "postStorySandboxMudRoomId", "game_config", ""),
        post_story_sandbox_elapsed_years =
            checker:optional_int(raw, "postStorySandboxElapsedYears", "game_config", 0, 0),
        text_placeholders = {},
    }
    local placeholders = raw.textPlaceholders
    if placeholders ~= nil then
        if type(placeholders) ~= "table" then
            checker:error("game_config.textPlaceholders", "必须是对象（占位符名→文本）。")
        else
            for k, v in pairs(placeholders) do
                if type(k) ~= "string" or k == "" or type(v) ~= "string" then
                    checker:error("game_config.textPlaceholders", "占位符键值都必须是非空字符串。")
                else
                    config.text_placeholders[k] = v
                end
            end
        end
    end
    checker:unknown_keys(raw, { version = true, gameId = true, initialMudRoomId = true,
        postStorySandboxMudRoomId = true, postStorySandboxElapsedYears = true,
        textPlaceholders = true, mainMenuMusic = true, mainMenuBackground = true,
        campaignPartyCharacterIds = true, initialPartyCharacterIds = true,
        worldviewId = true, visualThemeId = true, initialStorySegmentId = true,
        consoleEnabled = true }, "game_config")
    content.config = config
end

------------------------------------------------------------------
-- 配置引用解析（原 resolve_references 的 config 部分留守本文件——合同 §4.5；
-- mud 引用解析随子集迁 mud_content，避免同因双报）
------------------------------------------------------------------

local function resolve_config_references(checker, content)
    -- 配置中的房间引用必须存在（空串 = 未配置，允许）。
    local config = content.config
    if config then
        local initial = config.initial_mud_room_id
        if initial and initial ~= "" and not content.mud_rooms[initial] then
            checker:error("game_config.initialMudRoomId",
                string.format("初始房间「%s」不存在。", initial))
        end
        local post = config.post_story_sandbox_mud_room_id
        if post and post ~= "" and not content.mud_rooms[post] then
            checker:error("game_config.postStorySandboxMudRoomId",
                string.format("沙盒房间「%s」不存在。", post))
        end
    end
end

------------------------------------------------------------------
-- 入口
------------------------------------------------------------------

-- raw: { game_config=tbl, mud_rooms=tbl, story_segments=tbl }
function M.load(raw)
    if type(raw) ~= "table" then
        util.fail("content_invalid", "content_loader.load 需要 content 表。")
    end
    local checker = Checker.new()
    local content = { mud_rooms = {}, story_segments = {}, config = nil, warnings = {} }

    load_config(checker, raw.game_config, content)
    -- story 装载委托 story_content（单源，提取而非复制；allow_expr=false 行为零变）：
    -- 注入共享 checker，story 错误/警告汇入同一聚合；jump 目标段第二遍校验随子集在
    -- story_content.load 内完成（本文件不再重复，避免同因双报）。先于 mud 装载——
    -- mud flow 目标存在性需段映射（mud_content.flow_target_exists 回调读取）。
    local story_result = story_content.load(raw.story_segments, {
        preds = M.STORY_PREDS,
        preds_text = M.STORY_PREDS_TEXT,
        commands = M.STORY_COMMANDS,
        commands_text = M.STORY_COMMANDS_TEXT,
        allow_expr = false,
        checker = checker,
    })
    content.story_segments = story_result.story_segments
    -- mud 装载委托 mud_content（单源；词表=现全集、allow_cooldown=true——legacy 行为
    -- 零变；transact 为 multi 新词表，legacy 词表不含；注入共享 checker，mud 错误/警告
    -- 汇入同一聚合；时辰解析数据面经 kernel.clock 冻结常量注入）。
    local mud_result = mud_content.load(raw.mud_rooms, {
        checker = checker,
        conditions = M.CONDITION_TYPES,
        effects = M.EFFECT_TYPES,
        flows = M.FLOW_TYPES,
        allow_cooldown = true,
        clock = {
            slots_per_day = clock_mod.TIME_SLOTS_PER_DAY,
            slot_names = clock_mod.SLOT_NAMES,
            slot_index = clock_mod.SLOT_INDEX,
        },
        flow_target_exists = function(target)
            return content.story_segments[target] ~= nil
        end,
    })
    content.mud_rooms = mud_result.mud_rooms
    resolve_config_references(checker, content)

    if #checker.errors > 0 then
        util.fail("content_invalid",
            "内容校验失败，共 " .. #checker.errors .. " 处：\n  - " ..
            table.concat(checker.errors, "\n  - "))
    end

    content.warnings = checker.warnings
    return content
end

return M
