#!/usr/bin/env python3
"""对比各组 RAW 的通道噪声（σ）与信噪比。

噪声估计：对同一 Bayer 通道沿 x 方向做二阶差分 d2，白噪声下 Var(d2)=6σ²，
用 MAD 代替 std 以免被真实边缘拉偏：σ = 1.4826*MAD(d2)/sqrt(6)。
"""
import numpy as np
import os

W, H = 4160, 2340
FRAME = W * H * 10 // 8


def unpack_raw10(buf):
    a = np.frombuffer(buf, dtype=np.uint8)
    groups = (W * H) // 4
    a = a[: groups * 5].reshape(groups, 5).astype(np.uint16)
    out = np.empty((groups, 4), dtype=np.uint16)
    out[:, 0] = (a[:, 0] << 2) | (a[:, 4] & 0x3)
    out[:, 1] = (a[:, 1] << 2) | ((a[:, 4] >> 2) & 0x3)
    out[:, 2] = (a[:, 2] << 2) | ((a[:, 4] >> 4) & 0x3)
    out[:, 3] = (a[:, 3] << 2) | ((a[:, 4] >> 6) & 0x3)
    return out.reshape(H, W).astype(np.float32)


def analyse(path):
    buf = open(path, "rb").read()
    n = len(buf) // FRAME
    if n == 0:
        return None
    # 取最后一帧（控制量需要一两帧才生效）
    buf = buf[(n - 1) * FRAME:]
    raw = unpack_raw10(buf)
    sub = raw[H // 4: 3 * H // 4, W // 4: 3 * W // 4]
    quad = {}
    for dy, dx in ((0, 0), (0, 1), (1, 0), (1, 1)):
        c = sub[dy::2, dx::2]
        d2 = c[:, 2:] - 2 * c[:, 1:-1] + c[:, :-2]
        mad = np.median(np.abs(d2 - np.median(d2)))
        sig = 1.4826 * mad / np.sqrt(6)
        quad[(dy, dx)] = (sig, c.mean())
    return quad


labels = {"A": "现状 dgain 2.5x", "B": "dgain 1x + 曝光x2.5",
          "C": "曝光拉满 ag/2", "D": "曝光拉满 ag/4", "E": "曝光拉满 ag最小"}
print(f"{'组':<3}{'说明':<22}{'G1均值':>8}{'G1噪声':>8}{'G1信噪':>7}{'R均值':>8}{'R噪声':>8}"
      f"{'G2均值':>8}{'G2噪声':>8}{'B均值':>8}{'B噪声':>8}{'均值信噪':>9}")
for k in "ABCDE":
    p = f"/tmp/n-{k}.raw"
    if not os.path.exists(p):
        continue
    q = analyse(p)
    if q is None:
        print(k, "无数据")
        continue
    g1, r, b, g2 = q[(0, 0)], q[(0, 1)], q[(1, 0)], q[(1, 1)]
    snr_all = [g1[1] / g1[0], r[1] / r[0], b[1] / b[0], g2[1] / g2[0]]
    print(f"{k:<3}{labels[k]:<22}{g1[1]:>8.1f}{g1[0]:>8.2f}{g1[1]/g1[0]:>7.1f}"
          f"{r[1]:>8.1f}{r[0]:>8.2f}{g2[1]:>8.1f}{g2[0]:>8.2f}{b[1]:>8.1f}{b[0]:>8.2f}"
          f"{np.mean(snr_all):>9.1f}")
