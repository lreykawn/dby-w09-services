#!/usr/bin/env python3
"""分析 pen-rawcap.py 抓下来的原始报文。

关注三件事：
  1. 0x57 / 0x58 什么时候出现 —— 它们从未在书写中抓到过，若是按键/倾斜
     的按需上报，侧键动作期间就该冒出来。
  2. 0x55 尾部 6 字节（偏移 11..16）随侧键/倾斜怎么变。描述符里这段是
     Usage(3)，厂商自定义，没有语义名。
  3. 0x55 的 4 个 i16（偏移 3..10）是不是真的都是压力。若某一路在倾斜时
     单调变化而压力不变，那它就是倾斜而不是压力。
"""
import collections
import sys

PATH = sys.argv[1] if len(sys.argv) > 1 else "/tmp/pen-raw.log"

rows = []
for ln in open(PATH, errors="ignore"):
    p = ln.split()
    if len(p) != 2:
        continue
    try:
        rows.append((float(p[0]), bytes.fromhex(p[1])))
    except ValueError:
        continue

if not rows:
    print("没有数据。笔静止时不发报文，抓包期间必须动笔。")
    sys.exit(1)

print("共 %d 包，跨度 %.2f s\n" % (len(rows), rows[-1][0] - rows[0][0]))

byid = collections.defaultdict(list)
for t, d in rows:
    byid[d[0]].append((t, d))

print("=== 按 report ID ===")
for rid in sorted(byid):
    lst = byid[rid]
    lens = collections.Counter(len(d) for _, d in lst)
    print("  0x%02x  %5d 包  长度 %s  t=%.2f..%.2f" % (
        rid, len(lst), dict(lens), lst[0][0], lst[-1][0]))

def field_profile(name, lst, lo, hi):
    """逐字节看值域与变化，定位哪几位承载信息。"""
    print("\n--- %s 偏移 %d..%d ---" % (name, lo, hi - 1))
    n = len(lst)
    for off in range(lo, hi):
        vals = [d[off] for _, d in lst if len(d) > off]
        if not vals:
            continue
        u = sorted(set(vals))
        flag = ""
        if len(u) == 1:
            flag = "  常量 0x%02x" % u[0]
        elif len(u) <= 6:
            flag = "  取值 %s" % ",".join("0x%02x" % v for v in u[:6])
        else:
            flag = "  min=%d max=%d 不同值=%d" % (min(u), max(u), len(u))
        print("    +%-2d %s" % (off, flag))

for rid in sorted(byid):
    lst = byid[rid]
    if rid == 0x55:
        # 状态字节 / 4 个 i16 / 尾部 6 字节 分开看
        print("\n=== 0x55 四个 i16（压力？倾斜？） ===")
        for k in range(4):
            off = 3 + 2 * k
            vals = [int.from_bytes(d[off:off + 2], "little", signed=True)
                    for _, d in lst if len(d) > off + 1]
            if not vals:
                continue
            s = sorted(vals)
            print("  i16[%d] 偏移%-3d min=%-6d p50=%-6d max=%-6d 不同值=%d" % (
                k, off, s[0], s[len(s) // 2], s[-1], len(set(s))))
        field_profile("0x55 状态字节", lst, 1, 3)
        field_profile("0x55 尾部", lst, 11, min(17, min(len(d) for _, d in lst)))
    elif rid in (0x57, 0x58):
        print("\n=== 0x%02x 全部样本（最多 20 条）===" % rid)
        for t, d in lst[:20]:
            print("  t=%.3f  %s" % (t, d.hex(" ")))
        field_profile("0x%02x" % rid, lst, 1, len(lst[0][1]))
    else:
        print("\n=== 0x%02x 其他报文（最多 10 条）===" % rid)
        for t, d in lst[:10]:
            print("  t=%.3f  %s" % (t, d.hex(" ")))

# 找相邻 0x55 报文中，尾部 6 字节发生跳变的时刻 —— 侧键按下/抬起应在此
print("\n=== 0x55 尾部 6 字节的跳变时刻 ===")
p55 = [(t, d) for t, d in rows if d[0] == 0x55 and len(d) >= 17]
prev = None
hits = 0
for t, d in p55:
    tail = d[11:17]
    if prev is not None and tail != prev[1]:
        changed = [i for i in range(6) if tail[i] != prev[1][i]]
        print("  t=%.3f  %s -> %s  变化字节 %s" % (
            t, prev[1].hex(" "), tail.hex(" "), changed))
        hits += 1
        if hits >= 25:
            print("  …（更多略）")
            break
    prev = (t, tail)
if hits == 0:
    print("  尾部 6 字节全程不变 —— 按键/倾斜不在这一段")
