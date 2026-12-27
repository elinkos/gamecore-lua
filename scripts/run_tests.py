#!/usr/bin/env python
"""run_tests.py -- 在 Lua 5.1（lupa，隔离安装于 tools/lupa-lua51）中运行纯 Lua 测试套件。

用法：
    python -I scripts/run_tests.py            # 运行全部测试
    python -I scripts/run_tests.py -q         # 只显示结果汇总与失败明细

说明：
- 本脚本属于测试宿主适配层：内核（kernel/）不含 JSON 解码与 io，
  JSON 解码由 tests/lua_json.lua（宿主侧）注入，内容文件由本脚本所在进程读取。
- lupa 2.8 提供 Lua 5.1 运行时（与 Defold/LuaJIT 的 5.1 语义基线一致）。
"""

import json as _json
import os
import sys

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
if hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
LUPA_DIR = os.path.join(ROOT, "tools", "lupa-lua51")

if not os.path.isdir(LUPA_DIR):
    sys.stderr.write("缺少 lupa 安装目录：%s\n请先运行：\n"
                     "  python -I -m pip install --target %s lupa\n"
                     % (LUPA_DIR, LUPA_DIR))
    sys.exit(2)

sys.path.insert(0, LUPA_DIR)

try:
    import lupa.lua51 as lua51
except ImportError as exc:
    sys.stderr.write("导入 lupa.lua51 失败：%s\n" % exc)
    sys.exit(2)

quiet = "-q" in sys.argv[1:]

runtime = lua51.LuaRuntime(unpack_returned_tuples=True, encoding="utf-8")

_chunks = []


def _sink(text):
    _chunks.append(text)
    if not quiet:
        sys.stdout.write(text)


runtime.globals()["py_sink"] = _sink

# 把 Lua io.write 重定向到 python 侧缓冲，保证输出顺序与退出码可控。
runtime.execute("""
io.write = function(...)
    local n = select("#", ...)
    local parts = {}
    for i = 1, n do parts[i] = tostring(select(i, ...)) end
    py_sink(table.concat(parts))
    return true
end
""")

script_path = os.path.join(ROOT, "tests", "run_tests.lua").replace("\\", "/")
root_lua = _json.dumps(ROOT.replace("\\", "/"), ensure_ascii=False)
script_lua = _json.dumps(script_path, ensure_ascii=False)
runtime.execute("package.path = %s .. '/?.lua;' .. %s .. '/?/init.lua;' .. package.path"
                % (root_lua, root_lua))

ok, err = runtime.eval(
    "(function() local ok, err = pcall(function() dofile(%s) end) return ok, err end)()"
    % script_lua)

output = "".join(_chunks)

if not ok:
    # run_tests.lua 在有失败时会主动 error("tests failed")；err 即该字符串。
    summary_line = None
    lines = output.splitlines()
    for line in lines:
        if line.startswith("TESTS-PASS "):
            summary_line = line
    if quiet:
        for i, line in enumerate(lines):
            if "失败明细:" in line or "[FAIL]" in line:
                sys.stderr.write(line + "\n")
                if "失败明细:" in line:
                    for tail in lines[i + 1:]:
                        sys.stderr.write(tail + "\n")
                    break
    if summary_line:
        sys.stdout.write("\n" + summary_line + "\n")
    else:
        sys.stdout.write("\n测试运行器异常退出：%s\n" % (err,))
    sys.exit(1)

match = None
for line in output.splitlines():
    if line.startswith("TESTS-PASS "):
        match = line
if not match:
    sys.stdout.write("未找到结果汇总行，视为失败。\n")
    sys.exit(1)

sys.stdout.write("\n" + match + "\n")
sys.exit(0)
