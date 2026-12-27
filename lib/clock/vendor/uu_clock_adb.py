#!/usr/bin/env python3
"""One-shot manual UUTalk clock-in/out on a USB-connected Android phone via adb.

usage: uu_clock_adb.py [--dry-run]
  Taps the clock button whenever one is available — including rest days, to leave an
  overtime record. Shift is read from the button text (上班打卡/下班打卡) or else from
  whichever column is still 未打卡. Skipped only if the button is 更新打卡 (that shift is
  already punched and tapping would overwrite the record).
  --dry-run navigate to the clock page and print the state, never tap the punch button

Every run appends to uu_clock_logs/uu_clock.log and saves a final screenshot there
(ok / skip / dryrun / fail).

── vendored into dog ──────────────────────────────────────────────────────
这是从用户调试好的 ~/Downloads/uu_clock_adb.py 复制进来的快照，由 dog clock 调用。
相对原件只有一处改动：LOG_DIR 改成优先读环境变量 UU_CLOCK_LOG_DIR。原因——brew
装的 dog 在 /opt/homebrew/Cellar/<版本>/… 下，__file__ 所在目录每次 dog upgrade
都会被覆盖/删除，且可能只读，日志写在那里会丢或失败。dog clock 用这个环境变量把
日志指到 ~/.config/dog/clock/ 下。未设环境变量时行为与原件完全一致。
"""
import os
import re
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

# 优先用环境变量指定日志目录（dog clock 会指到 ~/.config/dog/clock/uu_logs）；
# 未设时退回原行为：脚本同目录下的 uu_clock_logs/。
LOG_DIR = Path(os.environ.get("UU_CLOCK_LOG_DIR")
               or (Path(__file__).resolve().parent / "uu_clock_logs"))
PKG = "com.uutalk.im"


def log(msg):
    line = f"{datetime.now():%Y-%m-%d %H:%M:%S} {msg}"
    print(line, flush=True)
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    with open(LOG_DIR / "uu_clock.log", "a", encoding="utf-8") as f:
        f.write(line + "\n")


def screenshot(result):
    # must never raise: it also runs while reporting a failure
    try:
        png = subprocess.run(["adb", "exec-out", "screencap", "-p"], capture_output=True, timeout=15).stdout
        start = png.find(b"\x89PNG")  # multi-display phones print a warning before the image
        if start < 0:
            log("截图失败：没有拿到手机画面")
            return
        LOG_DIR.mkdir(parents=True, exist_ok=True)
        path = LOG_DIR / f"{datetime.now():%Y%m%d-%H%M%S}-{result}.png"
        path.write_bytes(png[start:])
        log(f"截图：{path}")
    except Exception as e:
        log(f"截图失败：{e}")


def adb(*args):
    r = subprocess.run(["adb", "shell", *args], capture_output=True, text=True, timeout=30)
    if "no devices" in r.stderr or "device offline" in r.stderr or "not found" in r.stderr:
        sys.exit("手机未通过 adb 连接，请检查 USB 线和 USB 调试")
    if "more than one device" in r.stderr:
        sys.exit("连接了多台设备，请只保留要打卡的那台")
    if "INJECT_EVENTS" in r.stdout + r.stderr:
        sys.exit("手机禁止 adb 模拟点击。小米手机请在开发者选项里打开「USB 调试（安全设置）」后再运行")
    return r.stdout


def wake():
    for _ in range(10):
        if "mWakefulness=Awake" in adb("dumpsys", "power"):
            break
        adb("input", "keyevent", "KEYCODE_WAKEUP")
        time.sleep(1)
    else:
        sys.exit("无法点亮屏幕")
    if "isKeyguardShowing=true" in adb("dumpsys", "window"):
        adb("wm", "dismiss-keyguard")
        adb("input", "swipe", "540", "1900", "540", "600", "300")
        time.sleep(1.5)
    if "isKeyguardShowing=true" in adb("dumpsys", "window"):
        sys.exit("手机锁屏需要密码，请先在手机上解锁再运行")


def ensure_uu_front():
    wake()
    top = re.search(r"topResumedActivity=\S+ \S+ (\S+)/", adb("dumpsys", "activity", "activities"))
    if not top or top.group(1) != PKG:
        sys.exit(f"前台不是 UU（当前：{top.group(1) if top else '未知'}），为避免误点已停止")


def tap_xy(x, y):
    ensure_uu_front()
    adb("input", "tap", str(int(x)), str(int(y)))


def dump():
    # uiautomator now and then returns nothing while the app is still settling
    for _ in range(4):
        nodes = dump_once()
        if any(n["text"] or n["desc"] for n in nodes):
            return nodes
        time.sleep(1)
    return []


def dump_once():
    adb("rm", "-f", "/sdcard/ui.xml")
    adb("uiautomator", "dump", "/sdcard/ui.xml")
    nodes = []
    for n in re.findall(r"<node [^>]*>", adb("cat", "/sdcard/ui.xml")):
        get = lambda k: (re.search(k + r'="([^"]*)"', n) or [None, ""])[1]
        b = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", get("bounds"))
        if not b:
            continue
        x1, y1, x2, y2 = map(int, b.groups())
        nodes.append({"text": get("text").strip(), "desc": get("content-desc"), "box": (x1, y1, x2, y2)})
    return nodes


def find(nodes, pred):
    return next((n for n in nodes if pred(n)), None)


# The OA web page sometimes reports all bounds as [0,0][0,0]; fall back to its fixed layout (1080x2340).
FALLBACK = {"oa_clock_entry": (214, 1588), "punch": (541, 1213), "refresh": (541, 1830), "cancel": (541, 2080)}


def tap(node, fallback=None):
    x1, y1, x2, y2 = node["box"]
    size = adb("wm", "size")
    m = re.search(r"(\d+)x(\d+)", size)
    sw = int(m.group(1)) if m else 0
    # The OA web view reports text bounds as stale in two shapes: zero-size, or a thin
    # sliver pinned to the right screen edge (e.g. [1025,y][1080,y2] on a 1080-wide
    # screen). A sliver passes a naive size check, but its center sits at the far right,
    # so tapping it lands on the right-hand grid column (加班) instead of the left one
    # (考勤打卡). Treat both shapes as stale and fall back to the fixed layout coordinate.
    sliver_right = sw and x2 >= sw - 2 and (x2 - x1) < 80
    if x2 - x1 >= 40 and y2 - y1 >= 20 and not sliver_right:
        tap_xy((x1 + x2) / 2, (y1 + y2) / 2)
    elif fallback and "1080x2340" in size:
        tap_xy(*fallback)
    else:
        sys.exit(f"「{node['text'] or node['desc']}」没有坐标，无法点击")


def wait_for(pred, timeout=20, step=1.5):
    end = time.time() + timeout
    while time.time() < end:
        nodes = dump()
        if find(nodes, pred):
            return nodes
        if find(nodes, lambda n: n["text"] == "请先登录"):
            sys.exit("企业OA 显示「请先登录」，请在手机上点「重新登录」后再运行")
        time.sleep(step)
    return None


def on_clock_page(n):
    return n["text"] == "补卡"


def on_oa_home(n):
    return n["text"] == "线上审批,高效透明"


def is_punch_button(n):
    # 真正可点的打卡按钮：含「上班打卡/下班打卡/更新打卡」，或就是「打卡」。
    # 必须排除同样含「打卡」二字的状态标签：无需打卡、今日休息无需打卡、考勤打卡、补卡、未打卡、已打卡。
    t = n["text"]
    return t == "打卡" or any(k in t for k in ("上班打卡", "下班打卡", "更新打卡"))


def open_clock_page():
    log("点亮屏幕")
    wake()
    adb("input", "keyevent", "0")  # no-op key: fails early if input injection is blocked
    log("打开 UU")
    adb("monkey", "-p", PKG, "-c", "android.intent.category.LAUNCHER", "1")
    time.sleep(2)
    for _ in range(6):
        ensure_uu_front()
        nodes = dump()
        if not nodes:
            continue
        # a clock page left open may still show a previous day's state: go back and re-enter to reload it
        if find(nodes, on_clock_page):
            log("已停在考勤页，返回重进以刷新状态")
            adb("input", "keyevent", "KEYCODE_BACK")
            time.sleep(2)
            continue
        if find(nodes, on_oa_home):
            return enter_clock_page(nodes)
        if find(nodes, lambda n: n["desc"] == "工作台" and n["box"][1] > 1800):
            break
        log("当前页面没有底部标签，按返回")
        adb("input", "keyevent", "KEYCODE_BACK")
        time.sleep(1.5)
    else:
        sys.exit("找不到 UU 底部「工作台」标签")

    log("进入工作台")
    tap(find(nodes, lambda n: n["desc"] == "工作台" and n["box"][1] > 1800))
    nodes = wait_for(lambda n: "企业OA" in n["desc"].split("&#10;"))
    if not nodes:
        sys.exit("工作台里找不到「企业OA」")
    grid = find(nodes, lambda n: "企业OA" in n["desc"].split("&#10;"))
    names = grid["desc"].split("&#10;")
    idx, cols = names.index("企业OA"), 4
    rows = (len(names) + cols - 1) // cols
    x1, y1, x2, y2 = grid["box"]
    w, h = (x2 - x1) / cols, (y2 - y1) / rows
    log("打开企业OA")
    # tap the icon (upper part of the cell); the gap between icon and label is not clickable
    tap_xy(x1 + w * (idx % cols + 0.5), y1 + h * (idx // cols + 0.3))

    nodes = wait_for(on_oa_home, timeout=60)
    if not nodes:
        sys.exit("企业OA 首页没加载出「考勤打卡」（可能卡在「正在登录」）")
    return enter_clock_page(nodes)


def enter_clock_page(nodes):
    # the page may still be sliding in when first detected; let it settle and retry the tap
    for i in range(3):
        log(f"进入考勤打卡（第 {i + 1} 次）")
        time.sleep(2)
        entry = find(dump(), lambda n: n["text"] == "考勤打卡")
        if entry:
            tap(entry, FALLBACK["oa_clock_entry"])
        nodes = wait_for(on_clock_page, timeout=10)
        if nodes:
            return nodes
    sys.exit("没进入考勤打卡页")


def column_state(nodes, shift):
    # read in document order: 上班 label, its state texts, 下班 label, its state texts, punch button
    texts = [n["text"] for n in nodes if n["text"]]
    start = next((i for i, t in enumerate(texts) if t.startswith(shift + " ")), None)
    if start is None:
        return None
    out = []
    for t in texts[start + 1:]:
        if t.startswith("下班 ") or ("打卡" in t and t not in ("未打卡", "已打卡")):
            break
        out.append(t)
    return " ".join(out)


def wait_button():
    log("等待定位和打卡按钮")
    end = time.time() + 60
    last_refresh = 0
    while time.time() < end:
        nodes = dump()
        btn = find(nodes, is_punch_button)
        ok = find(nodes, lambda n: "已进入考勤范围" in n["text"])
        if btn and ok:
            return nodes, btn
        if find(nodes, lambda n: "定位失败" in n["text"]) and time.time() - last_refresh > 10:
            r = find(nodes, lambda n: n["text"] == "刷新")
            if r:
                log("定位失败，点刷新")
                tap(r, FALLBACK["refresh"])
                last_refresh = time.time()
        time.sleep(2)
    sys.exit("60 秒内没有进入考勤范围或打卡按钮不可用")


def main():
    if sys.argv[1:] not in ([], ["--dry-run"]):
        sys.exit(__doc__)
    dry = "--dry-run" in sys.argv
    log(f"==== 开始打卡{'（dry-run）' if dry else ''}")
    try:
        result = run(dry)
    except KeyboardInterrupt:
        log("被手动中断")
        sys.exit(130)
    except (SystemExit, Exception) as e:
        log(f"失败：{e.code if isinstance(e, SystemExit) else repr(e)}")
        screenshot("fail")
        sys.exit(1)
    screenshot(result)


def stop_on_early_leave(nodes):
    # never confirm an early leave on the user's behalf
    if not find(nodes, lambda n: "早退打卡" in n["text"]):
        return
    log("弹出「早退打卡」确认框，点取消")
    cancel = find(nodes, lambda n: n["text"] == "取消")
    if cancel:
        tap(cancel, FALLBACK["cancel"])
    time.sleep(1.5)
    if find(dump(), lambda n: "早退打卡" in n["text"]):
        sys.exit("还没到下班时间，未打卡；早退确认框没关掉，请在手机上点「取消」")
    sys.exit("还没到下班时间，已取消早退打卡，未打卡")


def close_success_dialog(nodes, shift):
    # the success dialog hides the page behind it, so 已打卡 cannot be read until it is closed
    texts = [n["text"] for n in nodes]
    title = f"{shift}打卡成功"
    if title not in texts:
        return False
    at = next((t for t in texts if re.fullmatch(r"\d{1,2}:\d{2}(:\d{2})?", t)), "")
    log(f"打卡成功：{shift} {at}")
    screenshot("success-dialog")
    # 关闭成功弹窗只是收尾——打卡在弹窗出现时就已记录。「确定」常是 web 弹窗的残缺坐标
    # （零尺寸/贴右边缘），点不到也绝不能把已成功的打卡当成失败：有真坐标就点，否则用返回键
    # 关弹窗（关不掉也无妨，下次进入会清理）。
    closed = False
    ok = find(nodes, lambda n: n["text"] == "确定")
    if ok:
        try:
            tap(ok)
            closed = True
        except SystemExit:
            closed = False
    if not closed:
        log("成功弹窗「确定」无可用坐标，改用返回键关闭（打卡已成功，不影响）")
        adb("input", "keyevent", "KEYCODE_BACK")
    time.sleep(2)
    return True


def run(dry):
    open_clock_page()
    nodes, btn = wait_button()
    up, down = column_state(nodes, "上班"), column_state(nodes, "下班")
    log(f"上班：{up}；下班：{down}")
    log(f"按钮：{btn['text']}")
    # 决定点不点：只要有「上班打卡/下班打卡/打卡」按钮就点——休息日加班也要打卡留痕作加班
    # 证明（那天两列虽是「无需打卡」，但按钮可点）。唯一跳过的是「更新打卡」：那班已经打过，
    # 再点会覆盖已有记录。
    if "更新" in btn["text"]:
        log("按钮是「更新打卡」，该打的已打过，跳过")
        return "skip"
    # 班次：优先看按钮文字（如「上班打卡」），其次看哪一列还「未打卡」。休息日加班时两列是
    # 「无需打卡」，就靠按钮文字判定。仅用于日志和打卡后核对。
    shift = next((x for x in ("上班", "下班") if x in btn["text"]), None) \
        or next((s for s, st in (("上班", up), ("下班", down)) if "未打卡" in (st or "")), None)
    if not shift:
        sys.exit("按钮和两列都看不出要打哪一班，已停止")
    if dry:
        log(f"dry-run：会点打卡（预计 {shift}，按钮「{btn['text']}」），不点")
        return "dryrun"

    log(f"点击打卡（预计 {shift}）")
    tap(btn, FALLBACK["punch"])
    time.sleep(3)
    for _ in range(5):
        nodes = dump()
        stop_on_early_leave(nodes)
        if close_success_dialog(nodes, shift):
            log(f"页面状态：{shift} {column_state(dump(), shift)}")
            return "ok"
        state = column_state(nodes, shift)
        if state and "已打卡" in state:
            log(f"打卡成功：{shift} {state}")
            return "ok"
        time.sleep(2)
    sys.exit(f"点了打卡但没确认到已打卡，当前：{state}")


if __name__ == "__main__":
    main()
