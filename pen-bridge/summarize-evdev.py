#!/usr/bin/env python3
"""统计 evdev 二进制流里每个 (type,code) 的次数与取值样例。"""
import struct, sys
from collections import defaultdict

S = struct.Struct("@llHHi")
d = open(sys.argv[1], "rb").read()
cnt = defaultdict(int)
vals = defaultdict(list)
for o in range(0, len(d) - 23, 24):
    _s, _u, t, c, v = S.unpack_from(d, o)
    cnt[(t, c)] += 1
    if len(vals[(t, c)]) < 6:
        vals[(t, c)].append(v)

name = {0: "SYN", 1: "KEY", 2: "REL", 3: "ABS"}
key = {0x140: "BTN_TOOL_PEN", 0x145: "BTN_TOOL_RUBBER", 0x14a: "BTN_TOUCH",
       0x14b: "BTN_STYLUS", 0x14c: "BTN_STYLUS2"}
absn = {0: "ABS_X", 1: "ABS_Y", 0x18: "ABS_PRESSURE", 0x30: "ABS_MT_SLOT",
        0x35: "ABS_MT_POSITION_X", 0x36: "ABS_MT_POSITION_Y",
        0x3a: "ABS_MT_PRESSURE", 0x39: "ABS_MT_TRACKING_ID"}

print(f"总字节 {len(d)}，事件 {sum(cnt.values())} 个")
for (t, c), n in sorted(cnt.items(), key=lambda x: -x[1]):
    if t == 1:
        nm = key.get(c, f"key_{c:#x}")
    elif t == 3:
        nm = absn.get(c, f"abs_{c:#x}")
    else:
        nm = name.get(t, f"type_{t}")
    v = vals[(t, c)]
    extra = f" 取值: {v}" if t in (1, 3) else ""
    print(f"  {nm:<22} x{n}{extra}")
