#!/usr/bin/env python3
"""同时采样驱动的笔幅度与合成笔设备的 BTN_TOUCH，用来定 pen_amp_min。

输出两行一组：AMP <uptime> <amp0> <amp1> <pen_status>
            TOUCH <uptime> <0|1>   （来自 event6，真实接触接地）
"""
import os
import select
import struct
import sys
import time

PAR = "/sys/module/novatek_n9z/parameters/"
EV = sys.argv[1] if len(sys.argv) > 1 else "/dev/input/event6"
DUR = float(sys.argv[2]) if len(sys.argv) > 2 else 20.0

fd = os.open(EV, os.O_RDONLY | os.O_NONBLOCK)
SZ = struct.calcsize("llHHi")


def rd(name):
    try:
        with open(PAR + name) as f:
            return f.read().strip()
    except OSError:
        return "?"


t0 = time.monotonic()
next_poll = 0.0
carry = b""
while True:
    now = time.monotonic()
    if now - t0 >= DUR:
        break
    if now >= next_poll:
        sys.stdout.write(f"AMP {now:.4f} {rd('pen_amp0')} "
                         f"{rd('pen_amp1')} {rd('pen_status')}\n")
        sys.stdout.flush()
        next_poll = now + 0.02
    r, _, _ = select.select([fd], [], [], 0.02)
    if not r:
        continue
    try:
        buf = os.read(fd, SZ * 64)
    except BlockingIOError:
        continue
    buf = carry + buf
    n = len(buf) - len(buf) % SZ
    carry = buf[n:]
    for off in range(0, n, SZ):
        _, _, typ, code, val = struct.unpack_from("llHHi", buf, off)
        if typ == 1 and code == 0x14a:
            sys.stdout.write(f"TOUCH {time.monotonic():.4f} {val}\n")
            sys.stdout.flush()
os.close(fd)
