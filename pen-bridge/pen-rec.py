#!/usr/bin/env python3
"""录合成笔设备的原始事件，量化笔的定位抖动与点击是否落地。

用法: pen-rec.py /dev/input/event6 25  -> 把 x/y/p/按键按时间打印
"""
import struct
import sys
import time

FMT = "llHHi"
SZ = struct.calcsize(FMT)
EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
NAMES = {
    0x00: "ABS_X", 0x01: "ABS_Y", 0x18: "PRESS",
    0x320: "BTN_TOOL_PEN", 0x330: "BTN_TOUCH", 0x321: "BTN_TOOL_RUBBER",
    0x14a: "BTN_STYLUS", 0x14b: "BTN_STYLUS2",
}


def main():
    path = sys.argv[1]
    dur = float(sys.argv[2]) if len(sys.argv) > 2 else 25.0
    fd = open(path, "rb", buffering=0)
    t0 = time.monotonic()
    x = y = p = 0
    touch = 0
    down_t = None
    frames = 0
    while time.monotonic() - t0 < dur:
        buf = fd.read(SZ * 64)
        if not buf:
            continue
        for off in range(0, len(buf) - SZ + 1, SZ):
            _, _, typ, code, val = struct.unpack_from(FMT, buf, off)
            if typ == EV_ABS:
                if code == 0:
                    x = val
                elif code == 1:
                    y = val
                elif code == 0x18:
                    p = val
            elif typ == EV_KEY:
                if code == 0x330:
                    if val and not touch:
                        down_t = time.monotonic()
                        print(f"DOWN  t={time.monotonic()-t0:7.3f} "
                              f"x={x} y={y} p={p}")
                    elif not val and touch:
                        d = (time.monotonic() - down_t) * 1000 if down_t else 0
                        print(f"UP    t={time.monotonic()-t0:7.3f} "
                              f"x={x} y={y} p={p}  按住 {d:.0f} ms")
                    touch = val
                elif code in (0x320, 0x321, 0x14a, 0x14b):
                    print(f"KEY   t={time.monotonic()-t0:7.3f} "
                          f"{NAMES.get(code, hex(code))}={val}")
            elif typ == EV_SYN and code == 0:
                frames += 1
                print(f"SYN   t={time.monotonic()-t0:7.3f} x={x} y={y} "
                      f"p={p} touch={touch}")
    print(f"# 共 {frames} 帧合成上报")


if __name__ == "__main__":
    main()
