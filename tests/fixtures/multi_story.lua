-- tests/fixtures/multi_story.lua -- 可选 story 能力验收 fixture（合同
-- .zcode/optional-story-contract.md §3 任务 C / §11）。
-- 纯数据 + 桥工厂：story 文档（raw 形 {version=1, segments=[…]}）、宿主谓词/命令桥
-- 工厂（带调用计数）、content 组装助手。本文件不 require 任何 kernel 模块（纯数据），
-- 不触碰 legacy RPG 模块；会话组装归 tests/test_multi_story.lua。
--
-- 文档清单：
--   DOC_MAIN        主流程：对白(占位符) → choice(旗标) → 表达式分支(节内 flag 经
--                   has_flag 谓词) → jump → 完成（§11.2 执行语义 + §11.3 expr when 主路径）
--   DOC_PRED_FORM   旧 pred 形式 ["pred",…] branch（旧格式不迁移不重写，行为同现状）
--   DOC_EXPR_HOST   表达式 when 读宿主基础变量（options.variables）
--   DOC_BRIDGE      宿主桥谓词/命令（has_token/set_score），注入后装载与求值可用
--   DOC_TIMEKEY     set_time_key/has_time_key（未装桥 → 装载 content_invalid 显式拒绝；
--                   装桥 → 可用）
--   DOC_LOOP        A→B→A jump 自环（预算截断）
--   DOC_LONG        多步+嵌套 choice（挂起存读往返）
--   DOC_BAD_*       坏内容：未知谓词/未知命令/坏表达式/未知 jump 目标/版本非 1
--
-- 桥工厂（§6 资源条件桥模式：闭包另一会话的查询句柄，零资源族 require）：
--   make_foreign_predicates(flags_provider, counter) -> 谓词桥（fn(args)->boolean）
--   make_foreign_commands(store, counter)            -> 命令桥（fn(args)）
--   make_failing_predicates()                        -> 异常注入谓词桥（原样冒泡验证）

local F = {}

------------------------------------------------------------------
-- 文档
------------------------------------------------------------------

F.DOC_MAIN = {
    version = 1,
    segments = {
        {
            name = "intro",
            steps = {
                { kind = "dialogue", speaker = "引路者", text = "你好，$player$。" },
                {
                    kind = "choice",
                    prompt = { speaker = "引路者", text = "往左还是往右？" },
                    options = {
                        { text = "走左路", steps = {
                            { kind = "command", name = "set_flag", args = { "went_left" } } } },
                        { text = "走右路", steps = {
                            { kind = "command", name = "set_flag", args = { "went_right" } } } },
                    },
                },
                {
                    kind = "branch",
                    cases = {
                        { when = 'has_flag("went_left") and not has_flag("went_right")',
                          steps = { { kind = "jump", target = "left_end" } } },
                    },
                    fallback = { { kind = "dialogue", speaker = "旁白", text = "右路寂静。" } },
                },
            },
        },
        {
            name = "left_end",
            steps = {
                { kind = "dialogue", speaker = "旁白", text = "左路尽头有一扇门。" },
            },
        },
    },
}

F.DOC_PRED_FORM = {
    version = 1,
    segments = {
        {
            name = "pred_seg",
            steps = {
                { kind = "command", name = "set_flag", args = { "pf" } },
                {
                    kind = "branch",
                    cases = {
                        { when = { "pred", "has_flag", "pf" },
                          steps = { { kind = "dialogue", speaker = "旁白", text = "PRED_HIT" } } },
                        { when = { "pred", "not_has_flag", "pf" },
                          steps = { { kind = "dialogue", speaker = "旁白", text = "PRED_MISS" } } },
                    },
                    fallback = { { kind = "dialogue", speaker = "旁白", text = "FALLBACK" } },
                },
            },
        },
    },
}

F.DOC_EXPR_HOST = {
    version = 1,
    segments = {
        {
            name = "host_seg",
            steps = {
                {
                    kind = "branch",
                    cases = {
                        { when = 'level >= 3 and welcome == "yes"',
                          steps = { { kind = "dialogue", speaker = "旁白", text = "HOST_VARS_HIT" } } },
                    },
                    fallback = { { kind = "dialogue", speaker = "旁白", text = "HOST_VARS_MISS" } },
                },
            },
        },
    },
}

F.DOC_BRIDGE = {
    version = 1,
    segments = {
        {
            name = "bridge_seg",
            steps = {
                {
                    kind = "branch",
                    cases = {
                        { when = { "pred", "has_token", "gold" },
                          steps = { { kind = "dialogue", speaker = "旁白", text = "TOKEN_HIT" } } },
                    },
                    fallback = { { kind = "dialogue", speaker = "旁白", text = "TOKEN_MISS" } },
                },
                { kind = "command", name = "set_score", args = { 7 } },
                { kind = "dialogue", speaker = "旁白", text = "BRIDGE_DONE" },
            },
        },
    },
}

F.DOC_TIMEKEY = {
    version = 1,
    segments = {
        {
            name = "tk_seg",
            steps = {
                { kind = "command", name = "set_time_key", args = { "tk_x", 2, "tk_later" } },
                { kind = "dialogue", speaker = "旁白", text = "KEY_SET" },
                { kind = "jump", target = "tk_later" },
            },
        },
        {
            name = "tk_later",
            steps = {
                {
                    kind = "branch",
                    cases = {
                        { when = { "pred", "has_time_key", "tk_x" },
                          steps = { { kind = "dialogue", speaker = "旁白", text = "KEY_HIT" } } },
                    },
                    fallback = { { kind = "dialogue", speaker = "旁白", text = "KEY_MISS" } },
                },
            },
        },
    },
}

F.DOC_LOOP = {
    version = 1,
    segments = {
        { name = "loop_a", steps = { { kind = "jump", target = "loop_b" } } },
        { name = "loop_b", steps = { { kind = "jump", target = "loop_a" } } },
    },
}

F.DOC_LONG = {
    version = 1,
    segments = {
        {
            name = "long_a",
            steps = {
                { kind = "dialogue", speaker = "旁白", text = "L1" },
                { kind = "dialogue", speaker = "旁白", text = "L2" },
                {
                    kind = "choice",
                    prompt = { speaker = "旁白", text = "分岔" },
                    options = {
                        { text = "甲", steps = {
                            { kind = "dialogue", speaker = "旁白", text = "L3A" } } },
                        { text = "乙", steps = {
                            { kind = "dialogue", speaker = "旁白", text = "L3B" } } },
                    },
                },
                { kind = "dialogue", speaker = "旁白", text = "L4" },
            },
        },
    },
}

------------------------------------------------------------------
-- 坏内容
------------------------------------------------------------------

-- 未知谓词（未装桥而内容使用 → 装载 content_invalid，声明性探针）。
F.DOC_BAD_UNKNOWN_PRED = {
    version = 1,
    segments = {
        {
            name = "bad_pred",
            steps = {
                {
                    kind = "branch",
                    cases = {
                        { when = { "pred", "has_money", "x" },
                          steps = { { kind = "dialogue", speaker = "旁白", text = "X" } } },
                    },
                    fallback = {},
                },
            },
        },
    },
}

-- 未知命令（不能悄悄吞未知剧情命令）。
F.DOC_BAD_UNKNOWN_COMMAND = {
    version = 1,
    segments = {
        {
            name = "bad_cmd",
            steps = {
                { kind = "command", name = "teleport", args = { "somewhere" } },
            },
        },
    },
}

-- 坏表达式（解析失败 → content_invalid 且消息含 when 路径）。
F.DOC_BAD_EXPR = {
    version = 1,
    segments = {
        {
            name = "bad_expr",
            steps = {
                {
                    kind = "branch",
                    cases = {
                        { when = "went_left and", steps = {} },
                    },
                    fallback = {},
                },
            },
        },
    },
}

-- 未知 jump 目标（第二遍引用校验）。
F.DOC_BAD_JUMP = {
    version = 1,
    segments = {
        {
            name = "bad_jump",
            steps = { { kind = "jump", target = "no_such_seg" } },
        },
    },
}

-- 版本非 1。
F.DOC_BAD_VERSION = {
    version = 2,
    segments = {
        { name = "v2_seg", steps = { { kind = "dialogue", speaker = "旁白", text = "X" } } },
    },
}

------------------------------------------------------------------
-- 助手
------------------------------------------------------------------

-- multi.new_game 的 content 形状：{ story_segments = 文档 }。
function F.content(doc)
    return { story_segments = doc }
end

-- 宿主谓词桥工厂（§6 资源条件桥模式）：闭包另一会话的只读查询句柄（flags_provider() ->
-- flags 表），带调用计数。跨会话桥不 require 资源族。
function F.make_foreign_predicates(flags_provider, counter)
    counter = counter or {}
    return {
        has_token = {
            arity = 1,
            fn = function(args)
                counter.has_token = (counter.has_token or 0) + 1
                local flags = flags_provider()
                return flags ~= nil and flags[args[1]] == true or false
            end,
        },
    }
end

-- 宿主命令桥工厂：set_score（数量写入宿主计数器；演示"写通道只在宿主桥，不在表达式面"）。
function F.make_foreign_commands(store, counter)
    counter = counter or {}
    return {
        set_score = {
            arity = { 1, 1 },
            fn = function(args)
                counter.set_score = (counter.set_score or 0) + 1
                store.score = args[1]
            end,
        },
    }
end

-- 宿主谓词桥工厂（异常注入）：fn 抛结构化错误，验证宿主查询异常原样冒泡（§10）。
function F.make_failing_predicates()
    return {
        explode = {
            arity = 1,
            fn = function()
                error({ code = "host_query_failed", message = "宿主查询失败（注入异常）。" })
            end,
        },
    }
end

return F
