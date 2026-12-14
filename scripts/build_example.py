#!/usr/bin/env python
"""build_example.py -- 用官方 Bob 构建归鹤渡 Defold 示例，并可选运行自检/窗口检查/HTML5 构建。

用法：
    python -I scripts/build_example.py                # 仅构建（桌面 x86_64-win32，build/default）
    python -I scripts/build_example.py --selftest     # 构建 + headless 引擎验收走查
                                                      # （timeout 90s，日志写入 build/default/selftest-*.log，
                                                      #   以 SELFTEST-PASS n FAIL 0 汇总行为准）
    python -I scripts/build_example.py --bundle       # 构建 + 打包桌面 bundle（artifacts/guihe-win32/）
    python -I scripts/build_example.py --bundle --check-window
                                                      # 打包 + 软件渲染窗口启动检查（14s，stderr 0 error，
                                                      #   日志 artifacts/guihe-win32-software/check-window-*.log）
    python -I scripts/build_example.py --check-narrow # 390x844 窄屏窗口启动检查（模拟手机竖屏，
                                                      #   要求日志出现 "[lua_rpg] gui size 390x844"）
    python -I scripts/build_example.py --web          # 真实 HTML5/wasm-web 构建（release 变体，
                                                      #   构建目录 build/web，产物 artifacts/web/）

默认从既有 defold-prototype/scripts/downloads 引用官方产物（只读，不复制不修改）：
    Java:    defold-1.14.1-extracted/Defold/packages/jdk-*/bin/java.exe
    Bob:     bob-1.14.1/bob.jar
    Engine:  headless-1.14.1/dmengine_headless.exe
    Mesa:    ../tools/mesa-mingw-extracted-20261117/x64/{opengl32,libgallium_wgl}.dll
可用 --java/--bob/--engine 显式覆盖路径。

HTML5 说明（官方文档已核实）：目标名 wasm-web；bob.jar 内嵌 wasm 引擎，可离线 bundle；
release 变体避开 Chrome 下 debug 构建的逐调用 WebGL 校验；产物须经 HTTP 服务
（scripts/serve_web.py），file:// 打不开。
"""

import argparse
import glob
import os
import re
import shutil
import subprocess
import sys

sys.stdout.reconfigure(encoding="utf-8", errors="replace")
sys.stderr.reconfigure(encoding="utf-8", errors="replace")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
WORKSPACE = os.path.dirname(ROOT)  # D:/proj/iml

PROTO_DOWNLOADS = os.path.join(
    WORKSPACE, "defold-prototype", "scripts", "downloads")
MESA_DIR = os.path.join(
    WORKSPACE, "defold-prototype", "tools", "mesa-mingw-extracted-20261117", "x64")

SOFTWARE_DIR = os.path.join(ROOT, "artifacts", "guihe-win32-software")
WEB_DIR = os.path.join(ROOT, "artifacts", "web")

WINDOW_CHECK_SECONDS = 14
NARROW_WIDTH, NARROW_HEIGHT = 390, 844


def find_java():
    candidates = glob.glob(os.path.join(
        PROTO_DOWNLOADS, "defold-1.14.1-extracted", "Defold", "packages",
        "jdk-*", "bin", "java.exe"))
    return candidates[0] if candidates else None


def find_bob():
    path = os.path.join(PROTO_DOWNLOADS, "bob-1.14.1", "bob.jar")
    return path if os.path.isfile(path) else None


def find_headless_engine():
    path = os.path.join(PROTO_DOWNLOADS, "headless-1.14.1", "dmengine_headless.exe")
    return path if os.path.isfile(path) else None


def find_bundle_exe():
    """桌面 bundle 目录内 luarpg.exe（bundle 目录名 = game.project title）。"""
    hits = glob.glob(os.path.join(ROOT, "artifacts", "guihe-win32", "*", "luarpg.exe"))
    return hits[0] if hits else None


def run(cmd, cwd=None, env=None):
    print("+ " + " ".join(os.path.basename(c) if i == 0 else c for i, c in enumerate(cmd)))
    result = subprocess.run(cmd, cwd=cwd, env=env)
    return result.returncode


def run_bob(java, bob, extra, tasks, cwd=ROOT):
    cmd = [java, "-jar", bob, "--root", ROOT] + extra + tasks
    return run(cmd, cwd=cwd)


# ----------------------------------------------------------------
# 窗口启动检查（桌面 / 窄屏模拟）
# ----------------------------------------------------------------

def refresh_software_copy(bundle_exe):
    """把桌面 bundle 刷新进 SOFTWARE_DIR，并局部复制 mesa 两块 DLL（不改系统驱动）。"""
    if not bundle_exe or not os.path.isfile(bundle_exe):
        sys.stderr.write("缺少桌面 bundle（先运行 --bundle）。\n")
        return False
    src_dir = os.path.dirname(bundle_exe)
    os.makedirs(SOFTWARE_DIR, exist_ok=True)
    for name in os.listdir(src_dir):
        src = os.path.join(src_dir, name)
        if os.path.isfile(src):
            shutil.copy2(src, os.path.join(SOFTWARE_DIR, name))
    for dll in ("opengl32.dll", "libgallium_wgl.dll"):
        src = os.path.join(MESA_DIR, dll)
        if not os.path.isfile(src):
            sys.stderr.write("缺少 mesa DLL：%s\n" % src)
            return False
        shutil.copy2(src, os.path.join(SOFTWARE_DIR, dll))
    return True


def scan_error_lines(stderr_text):
    """从引擎 stderr 提取疑似错误行（大小写不敏感；正常启动 stderr 为空）。"""
    hits = []
    for line in stderr_text.splitlines():
        if re.search(r"error|panic|assert|traceback", line, re.I):
            hits.append(line.strip())
    return hits


def run_window_check(engine_exe, extra_args, log_prefix, expect_marker=None):
    """运行窗口引擎 N 秒后超时结束（存活到期=正常），检查 stderr 无错误。

    返回 (ok, 原因说明)。日志写入 <cwd>/<log_prefix>-stdout/stderr.log 供审查。
    """
    env = dict(os.environ)
    env["GALLIUM_DRIVER"] = "llvmpipe"
    env["LIBGL_ALWAYS_SOFTWARE"] = "true"
    cmd = [engine_exe] + extra_args
    print("+ %s（软件渲染，%ds 后超时回收）"
          % (" ".join(os.path.basename(c) for c in cmd), WINDOW_CHECK_SECONDS))
    timed_out = False
    exit_code = None
    stdout, stderr = "", ""
    try:
        proc = subprocess.run(
            cmd, cwd=SOFTWARE_DIR, env=env,
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=WINDOW_CHECK_SECONDS)
        stdout, stderr = proc.stdout, proc.stderr
        exit_code = proc.returncode
    except subprocess.TimeoutExpired as exc:
        timed_out = True
        stdout = exc.stdout or ""
        stderr = exc.stderr or ""
        if isinstance(stdout, bytes):
            stdout = stdout.decode("utf-8", errors="replace")
        if isinstance(stderr, bytes):
            stderr = stderr.decode("utf-8", errors="replace")

    reasons = []
    if not timed_out:
        reasons.append("窗口进程提前退出（exit %s），未存活到 %ds"
                       % (exit_code, WINDOW_CHECK_SECONDS))

    out_path = os.path.join(SOFTWARE_DIR, log_prefix + "-stdout.log")
    err_path = os.path.join(SOFTWARE_DIR, log_prefix + "-stderr.log")
    with open(out_path, "w", encoding="utf-8") as f:
        f.write(stdout)
    with open(err_path, "w", encoding="utf-8") as f:
        f.write(stderr)

    error_lines = scan_error_lines(stderr)
    if error_lines:
        reasons.append("stderr 出现疑似错误 %d 行" % len(error_lines))
    if not re.search(r"Initialised sound device|INFO:ENGINE", stdout):
        reasons.append("未见引擎初始化日志（可能未真正启动）")
    marker_ok = None
    if expect_marker:
        marker_ok = expect_marker in stdout
        if not marker_ok:
            reasons.append("未找到预期标记：%r" % expect_marker)

    print("窗口检查日志：%s" % out_path)
    print("             %s" % err_path)
    for line in error_lines[:10]:
        print("  " + line)
    if marker_ok is not None:
        print("尺寸标记：%s" % ("找到" if marker_ok else "未找到"))
    ok = not reasons
    print("窗口检查结论：%s%s" % ("通过" if ok else "失败",
                                  "" if ok else ("：" + "；".join(reasons))))
    return ok, reasons


def check_window(bundle_exe):
    if not refresh_software_copy(bundle_exe):
        return 2
    exe = os.path.join(SOFTWARE_DIR, "luarpg.exe")
    ok, _ = run_window_check(exe, [], "check-window")
    return 0 if ok else 1


def check_narrow(bundle_exe):
    """窄屏模拟：引擎配置覆盖 display 尺寸（若引擎不采纳，gui size 标记会失配并判失败）。"""
    if not refresh_software_copy(bundle_exe):
        return 2
    exe = os.path.join(SOFTWARE_DIR, "luarpg.exe")
    ok, _ = run_window_check(
        exe,
        ["--config=display.width=%d" % NARROW_WIDTH,
         "--config=display.height=%d" % NARROW_HEIGHT],
        "check-narrow",
        expect_marker="[lua_rpg] gui size %dx%d" % (NARROW_WIDTH, NARROW_HEIGHT))
    return 0 if ok else 1


# ----------------------------------------------------------------
# HTML5 / wasm-web 构建
# ----------------------------------------------------------------

def flatten_web_bundle():
    """bob 1.14 把 bundle 写到 <bundle-output>/<exe-name>/ 子目录；拍平到 artifacts/web 根。"""
    subdirs = [os.path.join(WEB_DIR, n) for n in os.listdir(WEB_DIR)
               if os.path.isdir(os.path.join(WEB_DIR, n))
               and os.path.isfile(os.path.join(WEB_DIR, n, "index.html"))]
    if not subdirs:
        return
    src = subdirs[0]
    for name in os.listdir(src):
        shutil.move(os.path.join(src, name), os.path.join(WEB_DIR, name))
    os.rmdir(src)


def bundle_web(java, bob):
    # release 变体：HTML5 debug 构建逐 WebGL 调用校验，Chrome 下极慢（官方手册）。
    # -o build/web：与桌面 debug 构建目录隔离（shader 按平台/变体编译）。
    # 先清空产物目录：bob 会试图删除既有 <exe-name> 子目录，残留/占用即失败。
    if os.path.isdir(WEB_DIR):
        shutil.rmtree(WEB_DIR)
    code = run_bob(java, bob,
                   ["--platform", "wasm-web", "--variant", "release", "--archive",
                    "-o", "build/web", "--bundle-output", "artifacts/web"],
                   ["resolve", "build", "bundle"])
    if code != 0:
        sys.stderr.write("Bob wasm-web 构建失败（exit %d）。\n" % code)
        return code

    flatten_web_bundle()

    required = ["index.html", "dmloader.js"]
    missing = [n for n in required
               if not os.path.isfile(os.path.join(WEB_DIR, n))]
    has_archive = bool(glob.glob(os.path.join(WEB_DIR, "archive", "*.arcd"))
                       or glob.glob(os.path.join(WEB_DIR, "*.arcd")))
    has_wasm = bool(glob.glob(os.path.join(WEB_DIR, "*.wasm")))
    if missing or not has_archive or not has_wasm:
        sys.stderr.write("HTML5 产物不完整：缺 %s；archive=%s wasm=%s\n"
                         % (missing or "无", has_archive, has_wasm))
        return 1
    print("HTML5 bundle 完成：%s" % WEB_DIR)
    for name in sorted(os.listdir(WEB_DIR)):
        path = os.path.join(WEB_DIR, name)
        if os.path.isfile(path):
            print("  %-32s %8.1f KB" % (name, os.path.getsize(path) / 1024.0))
        else:
            print("  %-32s <dir>" % name)
    print("本地服务：python -I scripts/serve_web.py（然后浏览器打开 "
          "http://127.0.0.1:8000/）")
    return 0


# ----------------------------------------------------------------
# 主流程
# ----------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--java", default=find_java(), help="java.exe 路径")
    parser.add_argument("--bob", default=find_bob(), help="bob.jar 路径")
    parser.add_argument("--engine", default=find_headless_engine(),
                        help="dmengine_headless.exe 路径")
    parser.add_argument("--selftest", action="store_true",
                        help="构建后在 headless 引擎中运行验收走查")
    parser.add_argument("--bundle", action="store_true", help="额外打包桌面 bundle")
    parser.add_argument("--web", action="store_true",
                        help="真实 HTML5/wasm-web 构建 → artifacts/web")
    parser.add_argument("--check-window", action="store_true",
                        help="桌面 bundle 软件渲染窗口启动检查（需先 --bundle）")
    parser.add_argument("--check-narrow", action="store_true",
                        help="390x844 窄屏窗口启动检查（需先 --bundle）")
    args = parser.parse_args()

    need_bob = not (args.check_window or args.check_narrow)
    if need_bob:
        missing = [name for name, value in (("java", args.java), ("bob", args.bob))
                   if not value or not os.path.exists(value)]
        if missing:
            sys.stderr.write("缺少工具链: %s\n请用 --java/--bob 指定路径。\n"
                             % ", ".join(missing))
            return 2

    if args.web:
        code = bundle_web(args.java, args.bob)
        if code != 0:
            return code
        if not (args.selftest or args.bundle):
            return 0

    if not args.web or args.bundle or args.selftest:
        # 桌面构建（--web 时同时要桌面产物才走到这里）。
        build_dir = os.path.join(ROOT, "build", "default")
        # --archive 选项生成 game.arcd/game.dmanifest：dmengine（含 headless）从
        # build/default 目录启动时依赖它。
        extra = ["--platform", "x86_64-win32", "--variant", "debug", "--archive"]
        tasks = ["resolve", "build"]
        if args.bundle:
            extra += ["--bundle-output", os.path.join(ROOT, "artifacts", "guihe-win32")]
            tasks.append("bundle")
        code = run_bob(args.java, args.bob, extra, tasks)
        if code != 0:
            sys.stderr.write("Bob 构建失败（exit %d）。\n" % code)
            return code
        print("Bob 构建完成：%s" % build_dir)

    if args.check_window:
        code = check_window(find_bundle_exe())
        if code != 0:
            return code

    if args.check_narrow:
        code = check_narrow(find_bundle_exe())
        if code != 0:
            return code

    if not args.selftest:
        return 0

    if not args.engine or not os.path.exists(args.engine):
        sys.stderr.write("缺少 headless 引擎，请用 --engine 指定 dmengine_headless.exe。\n")
        return 2

    env = dict(os.environ)
    # Defold 1.14 移除了 sys.get_config/sys.get_env，自检开关通过引擎命令行
    # 配置覆盖传入（game.project [lua_rpg] selftest 保持默认 0）。
    print("运行 headless 自检：%s --config=lua_rpg.selftest=1（timeout=90s）" % args.engine)
    timed_out = False
    code = None
    try:
        proc = subprocess.run(
            [args.engine, "--config=lua_rpg.selftest=1"],
            cwd=build_dir, env=env,
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=90)
        code = proc.returncode
        stdout, stderr = proc.stdout, proc.stderr
    except subprocess.TimeoutExpired as exc:
        timed_out = True
        stdout = exc.stdout or ""
        stderr = exc.stderr or ""
        if isinstance(stdout, bytes):
            stdout = stdout.decode("utf-8", errors="replace")
        if isinstance(stderr, bytes):
            stderr = stderr.decode("utf-8", errors="replace")

    # 日志落盘供审查（ PLAN §7.2 ）
    out_path = os.path.join(build_dir, "selftest-stdout.log")
    err_path = os.path.join(build_dir, "selftest-stderr.log")
    with open(out_path, "w", encoding="utf-8") as f:
        f.write(stdout)
    with open(err_path, "w", encoding="utf-8") as f:
        f.write(stderr)

    # 判定：退出码 0 且存在 SELFTEST-PASS n FAIL 0 汇总行；仅 exit 0 不算通过。
    # 引擎日志可能带 "DEBUG:SCRIPT:" 等组件前缀，因此不锚定行首。
    summary_ok = False
    summary_line = None
    for line in stdout.splitlines():
        m = re.search(r"SELFTEST-PASS (\d+) FAIL (\d+)\s*$", line.strip())
        if m:
            summary_line = line.strip()
            summary_ok = int(m.group(2)) == 0

    if timed_out:
        print("自检失败：引擎 90 秒内未退出（未正常 sys.exit）。")
    else:
        print("自检退出码：%d" % (code,))
    print("自检汇总：%s" % (summary_line or "未找到 SELFTEST-PASS 行"))
    for line in stdout.splitlines():
        stripped = line.strip()
        if "[FAIL]" in stripped or "自检异常" in stripped:
            print("  " + stripped)
    print("自检日志：%s" % out_path)
    print("           %s" % err_path)

    ok = (not timed_out) and code == 0 and summary_ok
    print("自检结论：%s" % ("通过" if ok else "失败"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
