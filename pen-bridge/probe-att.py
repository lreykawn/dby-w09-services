#!/usr/bin/env python3
"""列出 HCI 上所有 ATT 通知的 handle，用来核对 matepad-pen.py 的 --handle 是否正确。"""
import socket, struct, sys, time

BTPROTO_HCI = 1
HCI_CHANNEL_MONITOR = 2
HCI_DEV_NONE = 0xFFFF
ACL_RX = 5
L2CAP_CID_ATT = 0x0004

secs = float(sys.argv[1]) if len(sys.argv) > 1 else 20

s = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_RAW, BTPROTO_HCI)
sa = struct.pack("HHH", socket.AF_BLUETOOTH, HCI_DEV_NONE, HCI_CHANNEL_MONITOR)
s.bind(sa)
s.setblocking(False)
s.settimeout(0.2)

seen = {}
end = time.time() + secs
n = 0
while time.time() < end:
    try:
        pkt = s.recv(4096)
    except (BlockingIOError, socket.timeout):
        continue
    except OSError:
        break
    if len(pkt) < 6:
        continue
    op, _i, ln = struct.unpack_from("<HHH", pkt, 0)
    if op != ACL_RX:
        continue
    d = pkt[6:6 + ln]
    if len(d) < 5:
        continue
    _h, dl = struct.unpack_from("<HH", d, 0)
    l2 = d[4:4 + dl]
    if len(l2) < 4:
        continue
    ll, cid = struct.unpack_from("<HH", l2, 0)
    if cid != L2CAP_CID_ATT:
        continue
    pdu = l2[4:4 + ll]
    if len(pdu) < 3:
        continue
    typ = pdu[0]
    h = struct.unpack_from("<H", pdu, 1)[0]
    key = (typ, h)
    seen[key] = seen.get(key, 0) + 1
    n += 1
    if n <= 8 or typ == 0x1B:
        print(f"  ATT type=0x{typ:02x} handle=0x{h:04x} len={len(pdu)} "
              f"val={pdu[3:3+18].hex()}")

print(f"\n=== {secs:.0f}s 内共 {n} 个 ATT PDU ===")
for (typ, h), c in sorted(seen.items(), key=lambda x: -x[1]):
    print(f"  type=0x{typ:02x} handle=0x{h:04x}  x{c}")
