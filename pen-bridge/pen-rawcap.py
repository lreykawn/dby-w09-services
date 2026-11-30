#!/usr/bin/env python3
"""抓 M-Pencil 的 hidraw 原始报文，保留 report 边界。

为什么不用 dd：hidraw 的 read() 每次返回一个完整 report，而 dd 按固定 bs
读会把相邻 report 粘在一起，report ID 就错位了。这里用 os.read 原样记录。

用途：
  - 找出 0x57（4 字节）/ 0x58（8 字节）报文什么时候出现。这两个 ID 从未
    在正常书写中被抓到过，推测是按键/倾斜/电量一类的按需上报。
  - 看 0x55 尾部 6 字节（偏移 11..16）随按键/倾斜怎么变。描述符里这段是
    Usage(3)，厂商自定义，没有语义名，只能靠实测。

抓包期间 matepad-pen 必须停下（hidraw 是独占的），脚本用 finally 保证恢复，
即使 Ctrl-C 也会把服务拉回来。
"""
import collections
import os
import subprocess
import sys
import time

DEV = "/dev/hidraw0"
OUT = sys.argv[2] if len(sys.argv) > 2 else "/tmp/pen-raw.log"
DUR = float(sys.argv[1]) if len(sys.argv) > 1 else 15.0
SVC = "matepad-pen"

def svc(action):
    subprocess.run(["systemctl", action, SVC],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def main():
    print("停止 %s（hidraw 独占）…" % SVC)
    svc("stop")
    time.sleep(0.4)

    counts = collections.Counter()
    lines = []
    t0 = time.time()
    fd = None
    try:
        fd = os.open(DEV, os.O_RDONLY | os.O_NONBLOCK)
        print("开始抓包 %.0f 秒 → %s" % (DUR, OUT))
        print("请依次做：① 笔悬空按一下侧键  ② 笔压在屏上按侧键  ③ 倾斜笔写字")
        while time.time() - t0 < DUR:
            try:
                d = os.read(fd, 256)
            except BlockingIOError:
                time.sleep(0.0005)
                continue
            except OSError:
                break
            if not d:
                continue
            lines.append("%.4f %s" % (time.time() - t0, d.hex()))
            counts[d[0]] += 1
            left = DUR - (time.time() - t0)
            if int(left) != int(left + 0.001) and int(left) % 3 == 0:
                print("  剩 %d 秒，已收 %d 包" % (int(left), len(lines)))
    except KeyboardInterrupt:
        print("中断")
    finally:
        if fd is not None:
            os.close(fd)
        with open(OUT, "w") as f:
            f.write("\n".join(lines) + "\n")
        svc("start")
        time.sleep(0.5)
        print("已恢复 %s（%s）" % (SVC, subprocess.run(
            ["systemctl", "is-active", SVC], capture_output=True,
            text=True).stdout.strip()))

    print("\n共 %d 包，写入 %s" % (len(lines), OUT))
    print("按 report ID 统计：")
    for rid, n in sorted(counts.items()):
        print("  0x%02x  %6d 包  len=%d" % (
            rid, n, len(bytes.fromhex(lines[0].split()[1])) if lines else 0))
    return 0

if __name__ == "__main__":
    sys.exit(main())
