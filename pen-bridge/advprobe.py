#!/usr/bin/env python3
"""解析 HCI monitor 的 LE 广告报告（含被内核丢弃的定向广播）。

关键判据不再是「笔的 MAC」——笔可能用 RPA 广播，MAC 匹配会永远落空。
改成三条：
  A. 任何 directed adv，打印其目标地址；目标 == 本机 BD_ADDR 时标 ★TO-US
  B. adv payload 里出现 Huawei 厂商 UUID (fe40 / fef5) 或字面 Pencil
  C. 全量计数，便于确认笔到底有没有在物理层发过包

opcode: 3 = HCI_EV_PKT。控制器用扩展报告 (subevent 0x0D)，也兼容老的 0x02。
用法: advprobe.py [秒数]
"""
import ctypes
import os
import socket
import struct
import sys
import time

BTPROTO_HCI = 1
HCI_CHANNEL_MONITOR = 2
HCI_DEV_NONE = 0xFFFF
# Fill these in from your own tablet; they are left blank on purpose.
# PEN: the M-Pencil's address (HarmonyOS: Settings › About tablet › Status)
# US:  this tablet's Bluetooth controller address
PEN = os.environ.get("PEN_MAC", "")
US = os.environ.get("BT_MAC", "")

secs = float(sys.argv[1]) if len(sys.argv) > 1 else 60

s = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_RAW, BTPROTO_HCI)
libc = ctypes.CDLL(None, use_errno=True)
sa = struct.pack("HHH", socket.AF_BLUETOOTH, HCI_DEV_NONE, HCI_CHANNEL_MONITOR)
if libc.bind(s.fileno(), sa, len(sa)) != 0:
    raise SystemExit("bind 失败 errno=%d" % ctypes.get_errno())
s.setblocking(False)
s.settimeout(0.2)


def mac(b):
    return ":".join("%02X" % x for x in reversed(b))


def looks_like_pen(adv):
    low = adv.lower()
    if b"pencil" in low:
        return "PENCIL-STR"
    if b"\x40\xfe" in adv or b"\xf5\xfe" in adv:
        return "HUAWEI-UUID"
    return ""


def describe(etype):
    base = "LEGACY" if etype & 0x10 else "EXT"
    conn = "CONN" if etype & 0x01 else "noconn"
    scan = "scan" if etype & 0x02 else ""
    dire = "DIRECTED" if etype & 0x04 else ""
    return "/".join(x for x in (base, conn, scan, dire) if x)


ADV_LEGACY = {0x00: "ADV_IND", 0x01: "ADV_DIRECT_IND", 0x02: "ADV_SCAN_IND",
              0x03: "ADV_NONCONN_IND", 0x04: "SCAN_RSP"}

seen = {}
hits = 0
directed = 0
end = time.time() + secs

while time.time() < end:
    try:
        pkt = s.recv(8192)
    except (BlockingIOError, socket.timeout):
        continue
    except OSError:
        break
    if len(pkt) < 6:
        continue
    op, _idx, ln = struct.unpack_from("<HHH", pkt, 0)
    if op != 3:
        continue
    d = pkt[6:6 + ln]
    if len(d) < 4 or d[0] != 0x3E:
        continue
    sub = d[2]

    if sub == 0x02:                      # LE Advertising Report (legacy)
        n = d[3]
        off = 4
        for _ in range(n):
            if off + 9 > len(d):
                break
            etype = d[off]
            addr = mac(d[off + 2:off + 8])
            dlen = d[off + 8]
            adv = d[off + 9:off + 9 + dlen]
            tag = ADV_LEGACY.get(etype, f"0x{etype:02x}")
            seen[(tag, addr)] = seen.get((tag, addr), 0) + 1
            if etype == 0x01:            # ADV_DIRECT_IND: 目标地址在 payload 前 6 字节
                directed += 1
                tgt = mac(adv[0:6]) if len(adv) >= 6 else "?"
                mark = " ★TO-US" if tgt == US else ""
                print(f"  [DIR] {addr} -> {tgt}{mark}")
            hit = looks_like_pen(adv) or (addr == PEN)
            if hit:
                hits += 1
                print(f"  ★ {tag} {addr} [{hit}] {adv.hex()}")
            off += 9 + dlen + 1

    elif sub == 0x0D:                    # LE Extended Advertising Report
        n = d[3] if len(d) > 3 else 0
        off = 4
        for _ in range(n):
            if off + 24 > len(d):
                break
            etype = struct.unpack_from("<H", d, off)[0]
            addr = mac(d[off + 3:off + 9])
            daddr = mac(d[off + 17:off + 23])
            dlen = d[off + 23]
            adv = d[off + 24:off + 24 + dlen]
            tag = describe(etype)
            seen[(tag, addr)] = seen.get((tag, addr), 0) + 1
            if etype & 0x04:
                directed += 1
                mark = " ★TO-US" if daddr == US else ""
                print(f"  [DIR] {addr} -> {daddr}{mark}")
            hit = looks_like_pen(adv) or (addr == PEN)
            if hit:
                hits += 1
                print(f"  ★ {tag} {addr} [{hit}] {adv.hex()}")
            off += 24 + dlen

print(f"\n=== {secs:.0f}s: {sum(seen.values())} 个报告 / {len(seen)} 个地址 / "
      f"directed {directed} 条，笔命中 {hits} ===")
for (t, a), c in sorted(seen.items(), key=lambda x: -x[1])[:100]:
    print(f"  {t:<28} {a} x{c}")
