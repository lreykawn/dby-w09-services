#!/usr/bin/env python3
"""只读监听 M-Pencil 的 HID Mouse 接口，记录按键事件。

背景（2026-11-23）：
笔的 HID 描述符里有三个 Report：
  0x01  Generic Desktop / Mouse    3 个 Button + 相对 X/Y + Wheel
  0x02  Generic Desktop / Keyboard 修饰键 + 6 键
  0x55  Vendor 0xFF00              2B + 4×i16（压力采样）+ 6B
  0x57 / 0x58 Vendor 0xFF00        4B / 8B

Report 0x01 会让 hid-generic 建出 "M-Pencil Mouse"，但笔在屏上移动时
相对 X/Y 会和 matepad-pen.py 合成的 tablet 抢数据（指针乱跳），
所以我们用 79-matepad-pen-hog.rules 把它 LIBINPUT_IGNORE 掉了。
副作用是 **侧键一起被屏蔽**。

本脚本不注入任何事件、不 EVIOCGRAB 独占，只旁路读 EV_KEY，
把 BTN_LEFT/RIGHT/MIDDLE 的按下/松开写进日志。用途是确认
「哪个 Button 是侧键、哪个是笔尖接触」——只有确认后才能安全地
映射成 BTN_STYLUS / BTN_STYLUS2。

零风险：即使脚本挂了，笔的书写/压感也不受影响（走 hidraw + 面板帧）。
"""

import glob
import os
import select
import struct
import sys
import time

EVENT = struct.Struct("llHHi")  # struct input_event on 64-bit
EV_KEY = 0x01
TARGET_NAME = "M-Pencil Mouse"
LOG = "/var/log/pen-buttons.log"
BTN = {0x110: "BTN_LEFT", 0x111: "BTN_RIGHT", 0x112: "BTN_MIDDLE"}


def log(msg):
    line = "%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg)
    try:
        with open(LOG, "a") as f:
            f.write(line)
    except OSError:
        pass
    sys.stdout.write(line)
    sys.stdout.flush()


def name_of(node):
    base = os.path.basename(node)
    try:
        with open("/sys/class/input/%s/device/name" % base) as f:
            return f.read().strip()
    except OSError:
        return ""


def find_device():
    for node in sorted(glob.glob("/dev/input/event*")):
        if name_of(node) == TARGET_NAME:
            return node
    return None


def main():
    log("probe start, looking for %r" % TARGET_NAME)
    while True:
        node = find_device()
        if not node:
            time.sleep(2)
            continue
        try:
            fd = os.open(node, os.O_RDONLY | os.O_NONBLOCK)
        except OSError as e:
            log("open %s failed: %s" % (node, e))
            time.sleep(2)
            continue
        log("attached %s" % node)
        held = {}
        try:
            while True:
                r, _, _ = select.select([fd], [], [], 5.0)
                if not r:
                    # 设备可能没了（笔断开），回外层重新找
                    if not os.path.exists(node):
                        break
                    continue
                try:
                    buf = os.read(fd, EVENT.size * 64)
                except BlockingIOError:
                    continue
                except OSError:
                    break
                for off in range(0, len(buf) - EVENT.size + 1, EVENT.size):
                    _s, _us, typ, code, val = EVENT.unpack_from(buf, off)
                    if typ != EV_KEY:
                        continue
                    name = BTN.get(code, "KEY_0x%x" % code)
                    if name.startswith("KEY_"):
                        continue  # 只关心鼠标三键，其它不记
                    held[code] = val
                    log("%s %s (held: %s)" % (
                        name, "down" if val else "up",
                        ",".join(sorted(BTN.get(c, hex(c))
                                        for c, v in held.items() if v)) or "-"))
        finally:
            os.close(fd)
            log("detached %s" % node)
        time.sleep(1)


if __name__ == "__main__":
    main()
