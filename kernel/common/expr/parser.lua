-- kernel/common/expr/parser.lua -- 通用表达式解析器（expression-contract 任务 A，冻结实现）。
-- 合同：lua-rpg/.zcode/expression-contract.md（冻结）。
--   §3 词法/文法：手写词法 + 递归下降；语法集即 C# 实际全集（StoryCompiler.cs:359-369 确证
--   var/pred→call/not/and/or/==/!=/>/>=/</<=，无算术）；比较不结合；同级 and/or 左结合。
--   §4 AST 五节点冻结形状（本产出即任务 B 求值器输入，字段名不得偏离，无其它 kind）。
--   §5 接口 parse(source, options)；限制缺省 4096/64/256/1024，宿主覆写必须为正整数。
--   §7 错误模型 error({ code, message, location={source,line,col,offset} })，命名空间 EXPRT_*。
--   §8 禁用执行通道：本文件不含任何字符串编译执行入口/文件执行入口，零外部模块依赖，
--      解析一律手写（防回归守卫见 tests/test_expr_parser.lua 尾部静态用例）。
--   §9 取舍（全文见合同）：三型严格；number=double；NaN/Inf 拒；比较不结合无算术，不"顺手支持"。
-- 实现取舍（合同未明说处，冻结并登记于合同尾 §A 交接）：
--   1) pos.line/col/offset 均按 UTF-8 字节计：offset 为源串字节偏移，col 自行首起的字节列；
--      仅 "\n" 计行号（合同 §3"换行计入行号"），"\r" 只作空白。
--   2) location.source 取 options.source，缺省 "expr"（对齐 C# StoryLocation.SourceId）。
--   3) 节点 pos：literal/var/call 取起始 token，unary 取 not，binary 取运算符 token；
--      括号只分组，不产生节点、不计嵌套层。
--   4) 深度=AST 嵌套层：根 1、子层逐级 +1（任务 B 求值器须同计，§5"解析与求值同计"）；
--      节点数=创建即计、超过上限即拒（对齐 StoryCompiler.cs:134-138 的 ++count > MaxNodes）。
--   5) 报错优先序：源类型/选项形状 → 源长 → 词法 → 语法与节点数（解析构造序先到先报）→
--      嵌套深度（完整 AST 后遍历校验）。
--   6) 细则：字符串内 "\r" 同裸换行拒；未闭合字符串拒；未知 options 键忽略（向前兼容）；
--      函数名与 "(" 之间空白不影响调用文法。

local M = {}

local KEYWORDS = {
    ["true"] = true,
    ["false"] = true,
    ["and"] = true,
    ["or"] = true,
    ["not"] = true,
}

local ESCAPES = {
    ["\\"] = "\\",
    ['"'] = '"',
    ["'"] = "'",
    ["n"] = "\n",
    ["t"] = "\t",
    ["r"] = "\r",
}

local CMP_OPS = {
    ["=="] = true,
    ["!="] = true,
    [">"] = true,
    [">="] = true,
    ["<"] = true,
    ["<="] = true,
}

local DEFAULTS = {
    max_source_length = 4096,
    max_depth = 64,
    max_nodes = 256,
    max_eval_steps = 1024,
}

local function is_digit(b)
    return b ~= nil and b >= 48 and b <= 57
end

local function is_ident_start(b)
    return b ~= nil and ((b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95)
end

local function is_ident_part(b)
    return is_digit(b) or is_ident_start(b)
end

-- 词法：一次性产出 token 表（源长已限，规模有界）。失败经 fail 抛合同 §7 错误表。
local function tokenize(src, fail)
    local tokens = {}
    local n = #src
    local i = 1
    local line, col, offset = 1, 1, 0

    local function here()
        return { line = line, col = col, offset = offset }
    end

    -- 仅用于已确认无换行的区间（合法 token 单行；裸换行本身即报错点）。
    local function pos_shift(delta)
        return { line = line, col = col + delta, offset = offset + delta }
    end

    local function advance()
        local b = src:byte(i)
        if b == 10 then
            line = line + 1
            col = 1
        else
            col = col + 1
        end
        offset = offset + 1
        i = i + 1
    end

    local function advance_to(j)
        while i < j do
            advance()
        end
    end

    local function push(t)
        tokens[#tokens + 1] = t
    end

    while i <= n do
        local b = src:byte(i)
        if b == 32 or b == 9 or b == 10 or b == 13 then
            -- 空白：空格/制表/换行/回车；仅换行计行号（§3）
            advance()
        else
            local start = here()
            if b == 45 or is_digit(b) then
                -- 数字字面量 -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?（§3）
                local j = i
                if b == 45 then
                    j = j + 1
                    if not is_digit(src:byte(j)) then
                        fail("EXPRT_LEX_INVALID",
                            "词法错误：负号后应紧跟数字（'-' 属数字字面量一部分，非一元运算符，无算术）",
                            start)
                    end
                end
                if src:byte(j) == 48 then
                    j = j + 1
                    if is_digit(src:byte(j)) then
                        fail("EXPRT_LEX_INVALID", "词法错误：数字前导零非法（如 '01'）", start)
                    end
                else
                    while is_digit(src:byte(j)) do
                        j = j + 1
                    end
                end
                if src:byte(j) == 46 then
                    if not is_digit(src:byte(j + 1)) then
                        fail("EXPRT_LEX_INVALID", "词法错误：小数点后应紧跟数字（'1.' 非法）", start)
                    end
                    j = j + 1
                    while is_digit(src:byte(j)) do
                        j = j + 1
                    end
                end
                local eb = src:byte(j)
                if eb == 101 or eb == 69 then
                    j = j + 1
                    local sb = src:byte(j)
                    if sb == 43 or sb == 45 then
                        j = j + 1
                    end
                    if not is_digit(src:byte(j)) then
                        fail("EXPRT_LEX_INVALID", "词法错误：指数后应紧跟数字（'1e'、'1e+' 非法）", start)
                    end
                    while is_digit(src:byte(j)) do
                        j = j + 1
                    end
                end
                if is_ident_part(src:byte(j)) then
                    fail("EXPRT_LEX_INVALID", "词法错误：数字字面量后紧跟非法字符（如 '123abc'）", start)
                end
                local raw = src:sub(i, j - 1)
                local value = tonumber(raw)
                if value == nil or value ~= value or value == math.huge or value == -math.huge then
                    fail("EXPRT_VALUE_INVALID",
                        "数字字面量必须为有限数：'" .. raw .. "' 解析为非数或无穷（合同 §3）", start)
                end
                advance_to(j)
                push({ type = "number", value = value, pos = start })
            elseif b == 39 or b == 34 then
                -- 字符串字面量 '…' / "…"；转义仅 \\ \" \' \n \t \r；未知转义、裸换行拒（§3）
                local j = i + 1
                local parts = {}
                while true do
                    local cb = src:byte(j)
                    if cb == nil then
                        fail("EXPRT_LEX_INVALID", "词法错误：字符串未闭合（缺结束引号）", pos_shift(j - i))
                    end
                    if cb == 10 or cb == 13 then
                        fail("EXPRT_LEX_INVALID", "词法错误：字符串内出现裸换行（合同 §3）", pos_shift(j - i))
                    end
                    if cb == b then
                        j = j + 1
                        break
                    end
                    if cb == 92 then
                        local esc = src:byte(j + 1)
                        local mapped = nil
                        if esc ~= nil then
                            mapped = ESCAPES[string.char(esc)]
                        end
                        if mapped == nil then
                            local shown = ""
                            if esc ~= nil then
                                shown = string.char(esc)
                            end
                            fail("EXPRT_LEX_INVALID",
                                "词法错误：未知转义 '\\" .. shown .. "'（仅支持 \\\\ \\\" \\' \\n \\t \\r）",
                                pos_shift(j - i))
                        end
                        parts[#parts + 1] = mapped
                        j = j + 2
                    else
                        parts[#parts + 1] = string.char(cb)
                        j = j + 1
                    end
                end
                advance_to(j)
                push({ type = "string", value = table.concat(parts), pos = start })
            elseif is_ident_start(b) then
                -- 标识符 [A-Za-z_][A-Za-z0-9_]*，关键字精确匹配除外（§3）
                local j = i + 1
                while is_ident_part(src:byte(j)) do
                    j = j + 1
                end
                local name = src:sub(i, j - 1)
                advance_to(j)
                if KEYWORDS[name] then
                    push({ type = "keyword", value = name, pos = start })
                else
                    push({ type = "ident", value = name, pos = start })
                end
            else
                -- 符号集：== != >= <= > < ( ) ,（§3）
                local two = src:sub(i, i + 1)
                if two == "==" or two == "!=" or two == "<=" or two == ">=" then
                    advance_to(i + 2)
                    push({ type = "symbol", value = two, pos = start })
                elseif b == 60 or b == 62 or b == 40 or b == 41 or b == 44 then
                    -- < > ( ) ,
                    advance_to(i + 1)
                    push({ type = "symbol", value = string.char(b), pos = start })
                elseif b == 61 then
                    fail("EXPRT_LEX_INVALID", "词法错误：单独 '=' 非法，相等比较应使用 '=='", start)
                elseif b == 33 then
                    fail("EXPRT_LEX_INVALID", "词法错误：单独 '!' 非法，不等比较应使用 '!=='", start)
                elseif b == 46 then
                    fail("EXPRT_LEX_INVALID", "词法错误：非法字符 '.'（数字不可以小数点开头，'.5' 非法）", start)
                else
                    fail("EXPRT_LEX_INVALID",
                        "词法错误：非法字符 '" .. string.char(b) .. "'（字节 " .. b .. "，符号集见合同 §3）",
                        start)
                end
            end
        end
    end

    push({ type = "eof", pos = here() })
    return tokens
end

-- parse(source, options) → AST 根节点；失败 error(§7 错误表)（§5 冻结签名）。
function M.parse(source, options)
    -- ① 源与 options 形状校验（宿主注入不可信：一律先形状后语义，合同 §5/§6）
    if type(source) ~= "string" then
        error({
            code = "EXPRT_VALUE_INVALID",
            message = "表达式源必须为字符串，实际为 " .. type(source),
            location = { source = "expr", line = 1, col = 1, offset = 0 },
        })
    end
    if options ~= nil and type(options) ~= "table" then
        error({
            code = "EXPRT_VALUE_INVALID",
            message = "options 必须为 table 或 nil，实际为 " .. type(options),
            location = { source = "expr", line = 1, col = 1, offset = 0 },
        })
    end
    local opts = options or {}
    local source_id = "expr"
    if opts.source ~= nil then
        if type(opts.source) ~= "string" then
            error({
                code = "EXPRT_VALUE_INVALID",
                message = "options.source 必须为字符串或 nil，实际为 " .. type(opts.source),
                location = { source = "expr", line = 1, col = 1, offset = 0 },
            })
        end
        source_id = opts.source
    end

    local function fail(code, message, pos)
        error({
            code = code,
            message = message,
            location = { source = source_id, line = pos.line, col = pos.col, offset = pos.offset },
        })
    end

    -- 选项错误无 token 可指：位置取源起点（§7 location 形状仍完整）。
    local origin_pos = { line = 1, col = 1, offset = 0 }

    local function check_positive_int(value, default, name)
        if value == nil then
            return default
        end
        if type(value) ~= "number" or value ~= value or value == math.huge
            or math.floor(value) ~= value or value < 1 then
            fail("EXPRT_VALUE_INVALID",
                "选项 " .. name .. " 必须为正整数，实际为 " .. tostring(value), origin_pos)
        end
        return value
    end

    local max_source_length = check_positive_int(opts.max_source_length, DEFAULTS.max_source_length, "max_source_length")
    local max_depth = check_positive_int(opts.max_depth, DEFAULTS.max_depth, "max_depth")
    local max_nodes = check_positive_int(opts.max_nodes, DEFAULTS.max_nodes, "max_nodes")
    -- max_eval_steps 归求值器（任务 B）强制；此处仅校验形状（同一 options 约定，§5）。
    check_positive_int(opts.max_eval_steps, DEFAULTS.max_eval_steps, "max_eval_steps")

    -- ② 源长限制（先于词法，§5）
    if #source > max_source_length then
        fail("EXPRT_SOURCE_LENGTH",
            string.format("表达式源长度 %d 超过上限 %d（可经 options.max_source_length 调整）",
                #source, max_source_length), origin_pos)
    end

    -- ③ 词法 + 递归下降（手写；禁任何字符串编译执行通道——合同 §8）
    local tokens = tokenize(source, fail)
    local idx = 1
    local node_count = 0

    local function peek()
        return tokens[idx]
    end

    local function token_desc(t)
        if t.type == "eof" then
            return "输入结束"
        end
        return "'" .. tostring(t.value) .. "'"
    end

    local function new_node(node, pos)
        node_count = node_count + 1
        if node_count > max_nodes then
            fail("EXPRT_LIMIT_EXCEEDED",
                string.format("AST 节点数 %d 超过上限 %d（可经 options.max_nodes 调整）",
                    node_count, max_nodes), pos)
        end
        return node
    end

    local function expect_symbol(sym, what)
        local t = peek()
        if t.type == "symbol" and t.value == sym then
            idx = idx + 1
            return
        end
        fail("EXPRT_SYNTAX_INVALID", "语法错误：" .. what .. "，实际为 " .. token_desc(t), t.pos)
    end

    local parse_or, parse_and, parse_cmp, parse_unary, parse_primary

    parse_primary = function()
        local t = peek()
        if t.type == "keyword" then
            if t.value == "true" or t.value == "false" then
                idx = idx + 1
                return new_node({ kind = "literal", value = t.value == "true", pos = t.pos }, t.pos)
            end
            fail("EXPRT_SYNTAX_INVALID",
                "语法错误：预期表达式起点（true/false/数字/字符串/标识符/'('），实际为关键字 '"
                    .. t.value .. "'", t.pos)
        end
        if t.type == "number" or t.type == "string" then
            idx = idx + 1
            return new_node({ kind = "literal", value = t.value, pos = t.pos }, t.pos)
        end
        if t.type == "ident" then
            idx = idx + 1
            local nt = peek()
            if nt.type == "symbol" and nt.value == "(" then
                idx = idx + 1
                local args = {}
                local first = peek()
                if not (first.type == "symbol" and first.value == ")") then
                    args[#args + 1] = parse_or()
                    while true do
                        local sep = peek()
                        if sep.type == "symbol" and sep.value == "," then
                            idx = idx + 1
                            args[#args + 1] = parse_or()
                        else
                            break
                        end
                    end
                end
                expect_symbol(")", "谓词调用应以 ')' 结束")
                return new_node({ kind = "call", name = t.value, args = args, pos = t.pos }, t.pos)
            end
            return new_node({ kind = "var", name = t.value, pos = t.pos }, t.pos)
        end
        if t.type == "symbol" and t.value == "(" then
            idx = idx + 1
            local inner = parse_or()
            expect_symbol(")", "括号表达式应以 ')' 结束")
            return inner
        end
        if t.type == "eof" then
            fail("EXPRT_SYNTAX_INVALID",
                "语法错误：表达式意外结束，预期 true/false/数字/字符串/标识符/'('", t.pos)
        end
        fail("EXPRT_SYNTAX_INVALID",
            "语法错误：预期表达式起点（true/false/数字/字符串/标识符/'('），实际为 " .. token_desc(t), t.pos)
    end

    parse_unary = function()
        local t = peek()
        if t.type == "keyword" and t.value == "not" then
            idx = idx + 1
            local operand = parse_unary()
            return new_node({ kind = "unary", op = "not", operand = operand, pos = t.pos }, t.pos)
        end
        return parse_primary()
    end

    -- cmp_expr := unary [ cmpop unary ]：比较不结合，链式即 SYNTAX（§3 冻结）
    parse_cmp = function()
        local left = parse_unary()
        local t = peek()
        if t.type == "symbol" and CMP_OPS[t.value] then
            idx = idx + 1
            local right = parse_unary()
            local node = new_node({ kind = "binary", op = t.value, left = left, right = right, pos = t.pos }, t.pos)
            local t2 = peek()
            if t2.type == "symbol" and CMP_OPS[t2.value] then
                fail("EXPRT_SYNTAX_INVALID",
                    "语法错误：比较运算不结合（如 'a < b < c' 非法），请用括号显式分组", t2.pos)
            end
            return node
        end
        return left
    end

    parse_and = function()
        local node = parse_cmp()
        while true do
            local t = peek()
            if t.type == "keyword" and t.value == "and" then
                idx = idx + 1
                local right = parse_cmp()
                node = new_node({ kind = "binary", op = "and", left = node, right = right, pos = t.pos }, t.pos)
            else
                return node
            end
        end
    end

    parse_or = function()
        local node = parse_and()
        while true do
            local t = peek()
            if t.type == "keyword" and t.value == "or" then
                idx = idx + 1
                local right = parse_and()
                node = new_node({ kind = "binary", op = "or", left = node, right = right, pos = t.pos }, t.pos)
            else
                return node
            end
        end
    end

    local root = parse_or()

    local t = peek()
    if t.type ~= "eof" then
        fail("EXPRT_SYNTAX_INVALID",
            "语法错误：表达式已完整，其后存在多余内容 " .. token_desc(t), t.pos)
    end

    -- ④ 深度校验：AST 嵌套层遍历（根 1、子层 +1；括号不计层），超限节点 pos 为 location。
    local stack = { { node = root, depth = 1 } }
    while #stack > 0 do
        local entry = table.remove(stack)
        if entry.depth > max_depth then
            fail("EXPRT_LIMIT_EXCEEDED",
                string.format("AST 嵌套深度 %d 超过上限 %d（可经 options.max_depth 调整）",
                    entry.depth, max_depth), entry.node.pos)
        end
        local node = entry.node
        local child_depth = entry.depth + 1
        if node.kind == "unary" then
            stack[#stack + 1] = { node = node.operand, depth = child_depth }
        elseif node.kind == "binary" then
            stack[#stack + 1] = { node = node.left, depth = child_depth }
            stack[#stack + 1] = { node = node.right, depth = child_depth }
        elseif node.kind == "call" then
            for _, arg in ipairs(node.args) do
                stack[#stack + 1] = { node = arg, depth = child_depth }
            end
        end
    end

    return root
end

return M
