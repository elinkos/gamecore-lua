#!/usr/bin/env python
"""run_example.py -- examples/multi_battle 无 GUI 最小示例启动器（lupa Lua 5.1 宿主）。

用法（CWD 任意）：
    python -I examples/multi_battle/run_example.py

说明：
- 本脚本属于示例宿主适配层：示例 Lua（battle_example.lua）只 require kernel/*，
  零 tests.* 依赖；io.write 经 py_sink 重定向以收集输出并判定成功标记。
- 退出码：0 = 输出含 EXAMPLE-MULTI-BATTLE-PASS（示例自检全过）；
  1 = 示例断言失败/异常；2 = 环境问题（缺 lupa）。
"""

import os
import sys

sys.stdout.reconfigure(encoding="utf-8", errors="replace")
sys.stderr.reconfigure(encoding="utf-8", errors="replace")

HERE = os.path.dirname(os.path.abspath(__file__))          # examples/multi_battle
ROOT = os.path.dirname(os.path.dirname(HERE))              # lua-rpg/
LUPA_DIR = os.path.join(ROOT, "tools", "lupa-lua51")
EXAMPLE_LUA = os.path.join(HERE, "battle_example.lua").replace("\\", "/")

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

chunks = []


def _sink(text):
    chunks.append(text)
    sys.stdout.write(text)


runtime = lua51.LuaRuntime(unpack_returned_tuples=True, encoding="utf-8")
runtime.globals()["py_sink"] = _sink

# 把 Lua io.write 重定向到 python 侧（输出顺序与退出码可控；示例只经 io.write 输出）。
runtime.execute("""
io.write = function(...)
    local n = select("#", ...)
    local parts = {}
    for i = 1, n do parts[i] = tostring(select(i, ...)) end
    py_sink(table.concat(parts))
    return true
end
""")

lua_root = ROOT.replace("\\", "/")
runtime.execute("package.path = %r .. '/?.lua;' .. %r .. '/?/init.lua;' .. package.path"
                % (lua_root, lua_root))

print("== examples/multi_battle 无 GUI 最小示例（battle 生产入口）==")
print("项目根: %s" % ROOT)

ok, err = runtime.eval(
    "(function() local ok2, err2 = pcall(function() dofile(%r) end) return ok2, err2 end)()"
    % EXAMPLE_LUA)

output = "".join(chunks)
if ok and "EXAMPLE-MULTI-BATTLE-PASS" in output:
    print("EXAMPLE-PASS")
    sys.exit(0)
print("EXAMPLE-FAILED: %s" % (err if not ok else "未捕获成功标记 EXAMPLE-MULTI-BATTLE-PASS"))
sys.exit(1)
