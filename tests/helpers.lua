-- tests/helpers.lua -- 测试断言与运行辅助。
-- 断言失败抛 Lua error（带 test_fail 标记），由 run_tests.lua 捕获并计入结果。

local H = {}

H.results = { passed = 0, failed = 0, failures = {} }
H.current_file = "?"

function H.report(name, err)
    H.results.failed = H.results.failed + 1
    H.results.failures[#H.results.failures + 1] =
        string.format("%s :: %s\n    %s", H.current_file, name, tostring(err):gsub("\n", "\n    "))
end

function H.test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        H.results.passed = H.results.passed + 1
        io.write("  [PASS] " .. name .. "\n")
    else
        H.report(name, err)
        io.write("  [FAIL] " .. name .. "\n    " .. tostring(err) .. "\n")
    end
end

function H.fail(msg)
    error("assert failed: " .. tostring(msg), 2)
end

function H.truthy(cond, msg)
    if not cond then
        H.fail(msg or "条件为假")
    end
end

function H.falsy(cond, msg)
    if cond then
        H.fail(msg or "条件为真")
    end
end

function H.eq(expected, actual, msg)
    if expected ~= actual then
        H.fail(string.format("%s\n    期望: %s\n    实际: %s",
            msg or "值不相等", tostring(expected), tostring(actual)))
    end
end

function H.neq(a, b, msg)
    if a == b then
        H.fail(string.format("%s\n    两者相同: %s", msg or "值应不同", tostring(a)))
    end
end

-- 判断 lines（字符串数组）中是否存在包含 substr 的行。
function H.contains(lines, substr, msg)
    for _, line in ipairs(lines or {}) do
        if type(line) == "string" and string.find(line, substr, 1, true) then
            return
        end
    end
    H.fail(string.format("%s\n    输出中未找到子串: %s\n    输出: %s",
        msg or "未包含", substr, table.concat(lines or {}, " | ")))
end

function H.not_contains(lines, substr, msg)
    for _, line in ipairs(lines or {}) do
        if type(line) == "string" and string.find(line, substr, 1, true) then
            H.fail(string.format("%s\n    输出中不应出现: %s\n    输出: %s",
                msg or "不应包含", substr, table.concat(lines or {}, " | ")))
        end
    end
end

-- 预期 fn(...) 抛出 {code=expected_code, ...} 的结构化错误。
function H.expect_error_code(expected_code, fn, ...)
    local ok, err = pcall(fn, ...)
    if ok then
        H.fail("预期抛出 code=" .. expected_code .. " 的错误，但调用成功了。")
    end
    if type(err) ~= "table" or err.code ~= expected_code then
        H.fail(string.format("预期错误 code=%s，实际: %s", expected_code, tostring(err)))
    end
    return err
end

-- 返回 value 中所有键（调试用）。
function H.keys(value)
    local out = {}
    for k, _ in pairs(value or {}) do
        out[#out + 1] = tostring(k)
    end
    table.sort(out)
    return table.concat(out, ",")
end

return H
