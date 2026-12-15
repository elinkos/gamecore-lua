#!/usr/bin/env python
"""run_example.py -- examples/multi_cross_engine 跨引擎通用核心最小运行器（lupa Lua 5.1 宿主）。

用法（CWD 任意）：
    python -I examples/multi_cross_engine/run_example.py
"""

import os
import sys

sys.stdout.reconfigure(encoding="utf-8", errors="replace")
sys.stderr.reconfigure(encoding="utf-8", errors="replace")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
LUPA_DIR = os.path.join(ROOT, "tools", "lupa-lua51")
EXAMPLE_LUA = os.path.join(HERE, "cross_engine_example.lua").replace("\\", "/")

if not os.path.isdir(LUPA_DIR):
    sys.stderr.write("缺少 lupa 安装目录：%s\n" % LUPA_DIR)
    sys.exit(2)

sys.path.insert(0, LUPA_DIR)

try:
    import lupa.lua51 as lua51
except ImportError as exc:
    sys.stderr.write("导入 lupa.lua51 失败：%s\n" % exc)
    sys.exit(2)

chunks = []


def _sink(text):
    chunks.append(text)
    sys.stdout.write(text)


runtime = lua51.LuaRuntime(unpack_returned_tuples=True, encoding="utf-8")
runtime.globals()["py_sink"] = _sink

runtime.execute(r"""
io.write = function(...)
    local n = select("#", ...)
    local parts = {}
    for i = 1, n do parts[i] = tostring(select(i, ...)) end
    py_sink(table.concat(parts))
    return true
end
print = function(...)
    local n = select("#", ...)
    local parts = {}
    for i = 1, n do parts[i] = tostring(select(i, ...)) end
    py_sink(table.concat(parts, "\t") .. "\n")
end
""")

lua_root = ROOT.replace("\\", "/")
runtime.execute("package.path = %r .. '/?.lua;' .. %r .. '/?/init.lua;' .. package.path" % (lua_root, lua_root))

ok, err = runtime.eval("(function() local ok2, err2 = pcall(function() dofile(%r) end) return ok2, err2 end)()" % EXAMPLE_LUA)
output = "".join(chunks)
if ok and "EXAMPLE-MULTI-CROSS-ENGINE-PASS" in output:
    print("EXAMPLE-PASS")
    sys.exit(0)
sys.stderr.write("EXAMPLE-FAILED: %s\n" % (err if not ok else "未捕获成功标记 EXAMPLE-MULTI-CROSS-ENGINE-PASS"))
sys.exit(1)
