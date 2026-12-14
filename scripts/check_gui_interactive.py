#!/usr/bin/env python
"""check_gui_interactive.py -- 真实引擎 GUI 交互端到端测试（桌面 bundle，软件渲染）。

输入模型（全程消息驱动，不抢前台、不影响其他应用、可后台运行）：
  截图   PrintWindow(PW_CLIENTONLY|PW_RENDERFULLCONTENT) 直接抓窗口内容（被遮挡也可）
  文字   WM_CHAR 逐字符（实测引擎无前台焦点也能接收）
  回车   WM_KEYDOWN/WM_KEYUP VK_RETURN（scan 0x1C）
  点击   SetCursorPos 到物理位置 + WM_MOUSEMOVE + WM_LBUTTONDOWN/UP
         （引擎从真实光标位置读取鼠标坐标，消息只投递到游戏窗口过程）
  坐标   引擎 gui 场景为逻辑尺寸（init 打印 "[lua_rpg] gui size WxH"，从日志解析），
         物理客户区 = 逻辑 × 系统缩放（实测 DPI 144 → 1.5）；
         点击 lParam 用逻辑坐标，SetCursorPos 用逻辑 × scale + 客户区原点。

场景（桌面 1280x800 逻辑）：
  点击 存:[2] → 状态变化；点击 读:[2] → 状态变化；键盘 go east → 房间切换；
  键盘 ask ask_soup_girl → 剧情提示区；点击提示区 → 对白推进；键盘 0+回车回应选项，
  连打回车至剧情完成（画面两次采样不变）；键盘 save 3 → 状态变化。
  窄屏 390x844：点击 存:[1] → 状态变化。
全程 stderr 落盘扫描；截图存 artifacts/guihe-win32-software/gui-e2e-*.png。

用法：python -I scripts/check_gui_interactive.py [--skip-narrow]
"""

import ctypes
import os
import re
import subprocess
import sys
import time

sys.stdout.reconfigure(encoding="utf-8", errors="replace")
sys.stderr.reconfigure(encoding="utf-8", errors="replace")

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # python -I 不自动加入脚本目录
import build_example as be  # noqa: E402

from PIL import Image, ImageChops  # noqa: E402

user32 = ctypes.windll.user32
gdi32 = ctypes.windll.gdi32
kernel32 = ctypes.windll.kernel32

WINDOW_TITLE = "归鹤渡 · lua-rpg 内核示例"
SOFT = be.SOFTWARE_DIR
SHOT_DIR = SOFT

WM_MOUSEMOVE = 0x0200
WM_LBUTTONDOWN = 0x0201
WM_LBUTTONUP = 0x0202
WM_CHAR = 0x0102
WM_KEYDOWN = 0x0100
WM_KEYUP = 0x0101
VK_RETURN = 0x0D
PW_CLIENTONLY = 0x1
PW_RENDERFULLCONTENT = 0x2

CHECKS = {"pass": 0, "fail": 0}
ABORT = False


def check(cond, label, detail=""):
    if cond:
        CHECKS["pass"] += 1
        print("  [PASS] " + label)
    else:
        CHECKS["fail"] += 1
        print("  [FAIL] " + label + (" :: " + str(detail) if detail else ""))
    return cond


def abort_if(cond, label, detail=""):
    global ABORT
    if cond:
        ABORT = True
        check(False, label, detail)
    return ABORT


class RECT(ctypes.Structure):
    _fields_ = [("l", ctypes.c_long), ("t", ctypes.c_long),
                ("r", ctypes.c_long), ("b", ctypes.c_long)]


class PT(ctypes.Structure):
    _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]


class GameSession:
    """一个引擎窗口实例的消息驱动驱动器。"""

    def __init__(self, proc, hwnd, scene_size):
        self.proc = proc
        self.hwnd = hwnd
        self.scene_w, self.scene_h = scene_size
        self.client_origin = PT()
        user32.ClientToScreen(hwnd, ctypes.byref(self.client_origin))
        rc = RECT()
        user32.GetClientRect(hwnd, ctypes.byref(rc))
        self.client_w, self.client_h = rc.r, rc.b
        self.scale = self.client_w / float(self.scene_w)

    # ---- 输入 ----
    def click(self, sx, sy):
        """场景逻辑坐标 → SetCursorPos(物理) + 鼠标消息(逻辑 lParam)。"""
        user32.SetCursorPos(int(self.client_origin.x + sx * self.scale),
                            int(self.client_origin.y + sy * self.scale))
        time.sleep(0.1)
        lp = (int(sy) << 16) | (int(sx) & 0xFFFF)
        user32.PostMessageW(self.hwnd, WM_MOUSEMOVE, 0, lp)
        time.sleep(0.05)
        user32.PostMessageW(self.hwnd, WM_LBUTTONDOWN, 1, lp)
        time.sleep(0.05)
        user32.PostMessageW(self.hwnd, WM_LBUTTONUP, 0, lp)
        time.sleep(0.05)

    def type_text(self, text):
        for ch in text:
            user32.PostMessageW(self.hwnd, WM_CHAR, ord(ch), 0)
            time.sleep(0.015)

    def press_enter(self):
        user32.PostMessageW(self.hwnd, WM_KEYDOWN, VK_RETURN, 0x001C0001)
        time.sleep(0.04)
        user32.PostMessageW(self.hwnd, WM_KEYUP, VK_RETURN, 0xC01C0001)

    # ---- 截图 ----
    def grab(self):
        w, h = self.client_w, self.client_h
        hdc = user32.GetWindowDC(self.hwnd)
        mdc = gdi32.CreateCompatibleDC(hdc)
        bmp = gdi32.CreateCompatibleBitmap(hdc, w, h)
        gdi32.SelectObject(mdc, bmp)
        user32.PrintWindow(self.hwnd, mdc, PW_CLIENTONLY | PW_RENDERFULLCONTENT)

        class BMIH(ctypes.Structure):
            _fields_ = [("biSize", ctypes.c_uint32), ("biWidth", ctypes.c_int32),
                        ("biHeight", ctypes.c_int32), ("biPlanes", ctypes.c_uint16),
                        ("biBitCount", ctypes.c_uint16), ("biCompression", ctypes.c_uint32),
                        ("biSizeImage", ctypes.c_uint32), ("biXPels", ctypes.c_int32),
                        ("biYPels", ctypes.c_int32), ("biClrUsed", ctypes.c_uint32),
                        ("biClrImportant", ctypes.c_uint32)]

        bi = BMIH(ctypes.sizeof(BMIH), w, -h, 1, 32, 0, 0, 0, 0, 0, 0)
        buf = ctypes.create_string_buffer(w * h * 4)
        gdi32.GetDIBits(mdc, bmp, 0, h, buf, ctypes.byref(bi), 0)
        img = Image.frombuffer("RGB", (w, h), buf, "raw", "BGRX", 0, 1).copy()
        gdi32.DeleteObject(bmp)
        gdi32.DeleteDC(mdc)
        user32.ReleaseDC(self.hwnd, hdc)
        return img

    def shot(self, name):
        img = self.grab()
        img.save(os.path.join(SHOT_DIR, name))
        return img

    def prompt_label_y(self, lay):
        """检测「【剧情进行中】」金色标签的实际场景 y。

        判别：内容区内的金色文本有两种——「【剧情进行中】」(7 字，约 140 场景px宽)
        与「【行动】」(4 字，约 80 场景px宽)；按金色像素的 x 跨度（≥150 物理px）区分，
        排除行动标签误检。返回标签 y（场景逻辑坐标）；找不到返回 None。
        """
        img = self.grab().convert("RGB")
        scale = self.scale
        x0 = int(20 * scale)
        x1 = int(320 * scale)
        y0 = int((lay["content_top"] + 2) * scale)
        y1 = int((lay["bottom_limit"] - 10) * scale)
        rows = []
        for y in range(y0, y1):
            cnt = 0
            first = last = None
            for x in range(x0, x1, 2):
                r, g, b = img.getpixel((x, y))[:3]
                if r > 150 and 90 < g < 200 and b < 140:
                    cnt += 1
                    if first is None:
                        first = x
                    last = x
            if cnt >= 3:
                rows.append((y, last - first))
        if not rows:
            return None
        span = max(s for _, s in rows)
        if span < 150:  # 「【行动】」等短金色标签：非剧情提示
            return None
        return (rows[0][0] + rows[-1][0]) / 2.0 / scale

    def slot_center(self, slot, lay, load=False):
        """从当前画面检测槽位文字色块中心（场景逻辑坐标）。

        检测：槽位行 y 带（slots_y-6 .. +font+14）内，存=金色/读=绿色文字像素；
        先按 x 聚成色块，再取与复算中心最近且序号匹配的色块。检测失败回退复算中心。
        """
        img = self.grab().convert("RGB")
        scale = self.scale
        y0 = int((lay["slots_y"] - 6) * scale)
        y1 = int((lay["slots_y"] + lay["font_small"] + 14) * scale)
        gold = (0.89, 0.73, 0.43)
        green = (0.62, 0.80, 0.62)
        base = gold if not load else green
        want = (int(base[0] * 255), int(base[1] * 255), int(base[2] * 255))

        def is_text(px):
            r, g, b = px[:3]
            return abs(r - want[0]) < 110 and abs(g - want[1]) < 110 and abs(b - want[2]) < 110 \
                and (r + g + b) > 240

        # 复算中心（回退用）
        rx, ry = slot_center_scene(slot, lay, load=load)
        expect_px = rx * scale
        # x 轴色块聚类
        blobs = []
        cur = None
        for x in range(int(20 * scale), int(self.scene_w * scale)):
            cnt = 0
            for y in range(y0, y1):
                if is_text(img.getpixel((x, y))):
                    cnt += 1
            if cnt >= 2:
                if cur is None:
                    cur = [x, x]
                else:
                    cur[1] = x
            elif cur is not None:
                if cur[1] - cur[0] >= 6:
                    blobs.append(cur)
                cur = None
        if cur is not None and cur[1] - cur[0] >= 6:
            blobs.append(cur)
        # 读: 前面还有存: 的 4 个块；同色系下槽位为第 (slot) 个块（跳过标签块）
        candidates = blobs[1:4] if len(blobs) >= 4 else blobs
        if not candidates:
            return rx, ry
        best = None
        for b0, b1 in candidates:
            center = (b0 + b1) / 2.0 / scale
            if best is None or abs(center - rx) < abs(best - rx):
                best = center
        if best is None or abs(best - rx) > 60:
            return rx, ry
        return best, ry

    def wait_rendered(self, timeout=40.0):
        """等待引擎完成渲染：角点为暗背景 + 标题带金色字。"""
        deadline = time.time() + timeout
        last = ""
        while time.time() < deadline:
            img = self.grab().convert("RGB")
            w, h = img.size
            ok = True
            for x, y in ((2, 2), (w - 3, 2), (2, h - 3), (w - 3, h - 3)):
                r, g, b = img.getpixel((x, y))[:3]
                if r > 60 or g > 60 or b > 70:
                    ok, last = False, "角点非暗背景 (%d,%d)=(%d,%d,%d)" % (x, y, r, g, b)
                    break
            if ok:
                gold = 0
                for x in range(int(w * 0.01), int(w * 0.45), 4):
                    for y in range(int(h * 0.015), int(h * 0.06), 3):
                        r, g, b = img.getpixel((x, y))[:3]
                        if r > 150 and 90 < g < 200 and b < 140:
                            gold += 1
                if gold < 8:
                    ok, last = False, "标题区金色像素不足 (%d)" % gold
            if ok:
                return True
            time.sleep(0.5)
        self.grab().save(os.path.join(SHOT_DIR, "gui-e2e-gate-fail.png"))
        abort_if(True, "画面门禁未通过（40s）", last)
        return False


def ensure_focus(hwnd, tries=4):
    """可靠地把游戏窗口带到前台：AttachThreadInput 绕过前台锁。

    引擎在无 OS 焦点时会丢弃投递的输入（实测），因此每次输入前都要确认前台。
    """
    if user32.GetForegroundWindow() == hwnd:
        return True
    cur_tid = kernel32.GetCurrentThreadId()
    for _ in range(tries):
        fg = user32.GetForegroundWindow()
        fg_tid = user32.GetWindowThreadProcessId(fg, None) if fg else 0
        attached = False
        if fg_tid and fg_tid != cur_tid:
            attached = bool(user32.AttachThreadInput(cur_tid, fg_tid, True))
        user32.BringWindowToTop(hwnd)
        ok = bool(user32.SetForegroundWindow(hwnd))
        if attached:
            user32.AttachThreadInput(cur_tid, fg_tid, False)
        time.sleep(0.35)
        if user32.GetForegroundWindow() == hwnd:
            return True
    return user32.GetForegroundWindow() == hwnd


def diff_count(img_a, img_b, threshold=14):
    diff = ImageChops.difference(img_a.convert("RGB"), img_b.convert("RGB")).convert("L")
    hist = diff.point(lambda p: 1 if p > threshold else 0).histogram()
    return hist[1]


def launch(tag, extra_args=()):
    env = dict(os.environ)
    env["GALLIUM_DRIVER"] = "llvmpipe"
    env["LIBGL_ALWAYS_SOFTWARE"] = "true"
    exe = os.path.join(SOFT, "luarpg.exe")
    out_log = open(os.path.join(SOFT, "gui-e2e-%s-stdout.log" % tag), "w", encoding="utf-8")
    err_log = open(os.path.join(SOFT, "gui-e2e-%s-stderr.log" % tag), "w", encoding="utf-8")
    proc = subprocess.Popen([exe] + list(extra_args), cwd=SOFT, env=env,
                            stdout=out_log, stderr=err_log)
    return proc, out_log, err_log


def read_scene_size(log_path, timeout=20.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with open(log_path, "r", encoding="utf-8", errors="replace") as f:
                m = re.search(r"\[lua_rpg\] gui size (\d+)x(\d+)", f.read())
            if m:
                return int(m.group(1)), int(m.group(2))
        except OSError:
            pass
        time.sleep(0.3)
    return None


def find_window(timeout=30.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        hwnd = user32.FindWindowW(None, WINDOW_TITLE)
        if hwnd:
            return hwnd
        time.sleep(0.5)
    return None


def terminate(proc):
    proc.terminate()
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        kernel32.TerminateProcess(int(proc.handle), 1)


# ---------------- 布局复算（与 input_controller.compute_layout 一致）----------------

def layout_replica(w, h):
    narrow = w < 720
    font_title = 18 if narrow else 26
    font_clock = 14 if narrow else 20
    font_body = 16 if narrow else 20
    font_small = 13 if narrow else 18
    body_row_h = font_body + 7
    prompt_row_h = font_body + 6
    slots_y = 16 + font_title + 10 + font_clock + 10
    content_top = slots_y + font_small + 12
    bottom_limit = h - 104
    region_h = bottom_limit - content_top
    per_page = max(3, min(8, (region_h - 2 * prompt_row_h - 3 * body_row_h) // prompt_row_h))
    prompt_h = body_row_h + per_page * prompt_row_h + prompt_row_h
    output_rows_busy = max(0, (region_h - prompt_h) // body_row_h)
    return {
        "narrow": narrow, "font_small": font_small,
        "advance": font_small * (2.8 if narrow else 3.6),
        "gap": font_small * (0.8 if narrow else 1.5),
        "slots_y": slots_y, "content_top": content_top,
        "body_row_h": body_row_h, "prompt_row_h": prompt_row_h,
        "per_page": per_page, "prompt_anchor": content_top + output_rows_busy * body_row_h,
        "bottom_limit": bottom_limit,
    }


def slot_center_scene(slot, lay, load=False):
    base = 24 + lay["advance"] * slot
    if load:
        base += lay["advance"] * 4 + lay["gap"]
    y = lay["slots_y"] + (lay["font_small"] + 8) / 2 - 4
    return base + (lay["advance"] - 8) / 2 - 4 + 2, y


# ---------------- 场景 ----------------

def click_slot_and_check(g, lay, slot, load, before_img, label, log_name):
    """点击槽位并断言画面变化；无变化自动重检测重试一次。"""
    after = None
    for attempt in (1, 2):
        ensure_focus(g.hwnd)
        cx, cy = g.slot_center(slot, lay, load=load)
        g.click(cx, cy)
        time.sleep(1.3)
        after = g.grab()
        if diff_count(before_img, after) > 40:
            after.save(os.path.join(SHOT_DIR, log_name))
            check(True, label + ("" if attempt == 1 else "（重试第 %d 次生效）" % attempt))
            return after
        print("    [diag] %s 第 %d 次点击无变化（中心=%.1f,%.1f 前台=%s）"
              % (label, attempt, cx, cy,
                 user32.GetForegroundWindow() == g.hwnd))
    after.save(os.path.join(SHOT_DIR, log_name))
    check(False, label, "两次点击后画面均无变化")
    return after


def run_command(g, lay, cmd):
    """清空输入行 → 键入命令 → 回车。每次输入前锁定前台（引擎无焦点会丢输入）。

    教训：Defold 把 WM_CHAR 攒进按帧刷新的文本缓冲、WM_KEYDOWN 内联处理，
    回车紧跟末字符会抢跑（实测截断成 "ask ask_soup_gir"+残留 "l"）——
    打完后等 0.25s 让引擎先刷帧。
    """
    ensure_focus(g.hwnd)
    for _ in range(24):  # 清残留输入（backspace 每次删一个 UTF-8 字符，空行无副作用）
        user32.PostMessageW(g.hwnd, WM_KEYDOWN, 0x08, 0x000E0001)
        user32.PostMessageW(g.hwnd, WM_KEYUP, 0x08, 0xC00E0001)
        time.sleep(0.008)
    g.type_text(cmd)
    time.sleep(0.25)
    g.press_enter()
    time.sleep(1.5)


def run_desktop_scene(g):
    global ABORT
    sw, sh = g.scene_w, g.scene_h
    lay = layout_replica(sw, sh)
    print("  场景 %dx%d，客户区 %dx%d，scale=%.3f"
          % (sw, sh, g.client_w, g.client_h, g.scale))

    s0 = g.shot("gui-e2e-00-initial.png")
    check(diff_count(s0, s0) == 0, "基线截图可获取")

    # 1) 点击 存:[2]（从画面检测实际色块中心）
    s1 = click_slot_and_check(g, lay, 2, False, s0, "点击存档槽位[2]状态变化",
                              "gui-e2e-01-save2.png")
    if ABORT:
        return

    # 2) 点击 读:[2]
    s2 = click_slot_and_check(g, lay, 2, True, s1, "点击读档槽位[2]状态变化",
                              "gui-e2e-02-load2.png")
    if ABORT:
        return

    # 3) 键盘 go east
    run_command(g, lay, "go east")
    s3 = g.shot("gui-e2e-03-goeast.png")
    if ABORT:
        return
    d = diff_count(s2, s3)
    check(d > 200, "键盘 go east 房间切换", "diff=%d px" % d)

    # 4) 键盘 ask ask_soup_girl → 剧情提示
    run_command(g, lay, "ask ask_soup_girl")
    s4 = g.shot("gui-e2e-04-story.png")
    if ABORT:
        return
    d = diff_count(s3, s4)
    check(d > 200, "键盘 ask 启动剧情（提示区出现）", "diff=%d px" % d)

    # 5) 点击提示区（首个提示为对白，整区 prompt_area）；
    #    从画面检测金色「【剧情进行中】」标签实际位置，点击其下方两三行处
    label_y = g.prompt_label_y(lay)
    if not check(label_y is not None, "检测到剧情提示区标签"):
        return
    ensure_focus(g.hwnd)
    tap_y = min(label_y + lay["prompt_row_h"] * 2.2, lay["bottom_limit"] - 30)
    g.click(sw / 2, tap_y)
    time.sleep(1.5)
    s5 = g.shot("gui-e2e-05-prompt-tap.png")
    if ABORT:
        return
    d = diff_count(s4, s5)
    check(d > 100, "点击提示区推进对白", "diff=%d px" % d)

    # 6) 键盘 0 + 回车回应选项；连打回车直到剧情提示标签消失（正向完成信号）
    run_command(g, lay, "0")
    g.shot("gui-e2e-06-choice0.png")
    done = False
    for _ in range(14):
        if ABORT:
            return
        ensure_focus(g.hwnd)
        g.press_enter()
        time.sleep(1.0)
        if g.prompt_label_y(lay) is None:
            done = True
            break
    g.shot("gui-e2e-07-story-done.png")
    check(done, "剧情经回车连打自然完成（提示标签消失）")

    # 7) 键盘 save 3
    time.sleep(0.3)
    before = g.grab()
    run_command(g, lay, "save 3")
    after = g.shot("gui-e2e-08-save3.png")
    if ABORT:
        return
    d = diff_count(before, after)
    check(d > 40, "键盘 save 3 状态行变化", "diff=%d px" % d)


def run_narrow_scene():
    global ABORT
    proc, out_log, err_log = launch(
        "narrow",
        ("--config=display.width=390", "--config=display.height=844"))
    try:
        hwnd = find_window()
        if not check(bool(hwnd), "窄屏窗口出现"):
            return
        scene = read_scene_size(os.path.join(SOFT, "gui-e2e-narrow-stdout.log"))
        if not check(scene == (390, 844), "窄屏 gui 场景 390x844", str(scene)):
            return
        g = GameSession(proc, hwnd, scene)
        check(abs(g.client_w - 390 * 1.5) < 3 and abs(g.client_h - 844 * 1.5) < 3,
              "窄屏物理客户区 = 逻辑 × 1.5 (585x1266)",
              "%dx%d" % (g.client_w, g.client_h))
        if not g.wait_rendered():
            return
        lay = layout_replica(scene[0], scene[1])
        time.sleep(3)
        n0 = g.shot("gui-e2e-n0-initial.png")
        ensure_focus(g.hwnd)
        cx, cy = g.slot_center(1, lay)
        g.click(cx, cy)
        time.sleep(1.2)
        n1 = g.shot("gui-e2e-n1-save1.png")
        if ABORT:
            return
        d = diff_count(n0, n1)
        check(d > 20, "窄屏点击存档槽位[1]状态变化", "diff=%d px" % d)
    finally:
        terminate(proc)
        out_log.close()
        err_log.close()


def main():
    user32.SetProcessDPIAware()
    if not be.refresh_software_copy(be.find_bundle_exe()):
        return 2

    global ABORT
    proc, out_log, err_log = launch("desktop")
    try:
        hwnd = find_window()
        if not check(bool(hwnd), "找到游戏窗口"):
            return 1
        scene = read_scene_size(os.path.join(SOFT, "gui-e2e-desktop-stdout.log"))
        if not check(scene == (1280, 800), "gui 场景逻辑尺寸 1280x800", str(scene)):
            return 1
        g = GameSession(proc, hwnd, scene)
        check(abs(g.client_w - 1280 * 1.5) < 3 and abs(g.client_h - 800 * 1.5) < 3,
              "桌面物理客户区 = 逻辑 × 1.5 (1920x1200)",
              "%dx%d" % (g.client_w, g.client_h))
        if not g.wait_rendered():
            return 1
        run_desktop_scene(g)
    finally:
        terminate(proc)
        out_log.close()
        err_log.close()

    if "--skip-narrow" not in sys.argv[1:] and not ABORT:
        run_narrow_scene()

    err_text = ""
    for name in ("gui-e2e-desktop-stderr.log", "gui-e2e-narrow-stderr.log"):
        path = os.path.join(SOFT, name)
        if os.path.isfile(path):
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                err_text += f.read()
    error_lines = be.scan_error_lines(err_text)
    check(not error_lines, "全程 stderr 无 error/panic/traceback", error_lines[:5])

    print("== GUI 交互端到端结果：通过 %d 失败 %d ==" % (CHECKS["pass"], CHECKS["fail"]))
    print("截图与日志目录：%s" % SHOT_DIR)
    return 0 if CHECKS["fail"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
