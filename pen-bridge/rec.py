#!/usr/bin/env python3
"""双路 evdev 录制：触摸(event5) + 笔(event6)，用于验证 novatek-n9z 改动。
用法: rec.py <秒数> <输出文件>
输出每行: t偏移ms 设备 名称 值
"""
import sys, time, struct, select

DUR = float(sys.argv[1]) if len(sys.argv) > 1 else 90
OUT = sys.argv[2] if len(sys.argv) > 2 else "/tmp/rec.log"

DEVS = [("/dev/input/event5", "TOUCH"), ("/dev/input/event6", "PEN")]

NAMES = {
    (1, 330): "BTN_TOUCH",
    (1, 320): "BTN_TOOL_PEN",
    (1, 321): "BTN_TOOL_RUBBER",
    (1, 325): "BTN_STYLUS",
    (3, 0): "ABS_X",
    (3, 1): "ABS_Y",
    (3, 24): "PRESSURE",
    (3, 25): "DIST",
    (3, 26): "TILT_X",
    (3, 27): "TILT_Y",
    (3, 47): "MT_SLOT",
    (3, 57): "MT_TRACK_ID",
    (3, 53): "MT_X",
    (3, 54): "MT_Y",
    (3, 58): "MT_PRESSURE",
    (3, 48): "MT_WIDTH",
}

fds = {}
for path, tag in DEVS:
    try:
        fds[open(path, "rb", 0)] = tag
    except Exception as e:
        print("ERR open %s: %s" % (path, e), file=sys.stderr)

out = open(OUT, "w", 1)
t0 = time.time()
out.write("# t_ms dev name value\n")
n = 0
while time.time() - t0 < DUR:
    try:
        r, _, _ = select.select(list(fds), [], [], 0.5)
    except InterruptedError:
        continue
    for f in r:
        buf = f.read(24 * 128)
        for i in range(0, len(buf) - 23, 24):
            sec, usec, typ, code, val = struct.unpack_from("llHHi", buf, i)
            if typ in (0, 4):
                continue
            nm = NAMES.get((typ, code)) or ("T%d_C%d" % (typ, code))
            t = (sec * 1000.0 + usec / 1000.0) - t0 * 1000.0
            out.write("%.1f %s %s %d\n" % (t, fds[f], nm, val))
            n += 1
out.close()
print("done, %d events -> %s" % (n, OUT))
