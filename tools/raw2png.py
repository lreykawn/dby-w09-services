#!/usr/bin/env python3
"""RAW10 (MIPI packed) -> PNG，带一套最小但够用的软 ISP。

为什么需要这个（2026-11-16）：
  CAMSS 在这台机器上只给了 VFE 的 RDI 直通通道 —— 也就是 sensor 吐什么
  Bayer 数据，我们就拿到什么，中间没有 ISP 做黑电平/白平衡/色彩矩阵/gamma。
  直接线性映射成 RGB 会得到一张「偏绿、发灰、发闷」的图，这不是驱动坏了，
  是 RAW 本来的样子。所以这里把手机 ISP 里最关键的几步补上：

    解包 RAW10 -> 减黑电平 -> 双线性去马赛克 -> 灰世界白平衡
    -> 色彩矩阵(可选) -> gamma -> 反锐化掩模

用法:
  raw2png.py <in.raw> <out.png> --w 4160 --h 2340 --pattern GRBG [--frames 2]
             [--flip-v] [--flip-h] [--no-awb] [--ccm r,g,b...] [--scale 0.4]

pattern 是 sensor 实际输出的 Bayer 排列（看 mbus code）：
  SGRBG10 -> GRBG      SGBRG10 -> GBRG
  SRGGB10 -> RGGB      SBGGR10 -> BGGR
"""
import argparse
import sys

import numpy as np
from PIL import Image, ImageFilter


def unpack_raw10(buf: bytes, w: int, h: int) -> np.ndarray:
    """MIPI RAW10 packed：每 5 字节 = 4 个像素，第 5 字节塞 4 个低 2 位。

    字节序(P0 在最低位，这是 MIPI CSI-2 的规范顺序)：
      b4[1:0]=P0[1:0]  b4[3:2]=P1[1:0]  b4[5:4]=P2[1:0]  b4[7:6]=P3[1:0]
    """
    a = np.frombuffer(buf, dtype=np.uint8)
    groups = (w * h) // 4
    need = groups * 5
    if a.size < need:
        raise SystemExit(f"数据不足：需要 {need} 字节，只有 {a.size}")
    a = a[:need].reshape(groups, 5).astype(np.uint16)

    out = np.empty((groups, 4), dtype=np.uint16)
    out[:, 0] = (a[:, 0] << 2) | (a[:, 4] & 0x3)
    out[:, 1] = (a[:, 1] << 2) | ((a[:, 4] >> 2) & 0x3)
    out[:, 2] = (a[:, 2] << 2) | ((a[:, 4] >> 4) & 0x3)
    out[:, 3] = (a[:, 3] << 2) | ((a[:, 4] >> 6) & 0x3)
    return out.reshape(h, w).astype(np.float32)


def up2(plane: np.ndarray) -> np.ndarray:
    """把 (h/2,w/2) 的片子双线性放大到 (h,w)。用 PIL 的 F 模式，float 不丢精度。"""
    h, w = plane.shape
    im = Image.fromarray(plane.astype(np.float32), mode="F")
    return np.asarray(im.resize((w * 2, h * 2), Image.BILINEAR), dtype=np.float32)


def debayer(raw: np.ndarray, pattern: str) -> np.ndarray:
    """按 4 个相位拆片再各自插值，等价于双线性去马赛克但向量化得很干净。

    位置编号：00=(0,0) 01=(0,1) 10=(1,0) 11=(1,1)
    """
    p = pattern.upper()
    quads = {
        "00": raw[0::2, 0::2],
        "01": raw[0::2, 1::2],
        "10": raw[1::2, 0::2],
        "11": raw[1::2, 1::2],
    }
    table = {
        "GRBG": {"R": "01", "B": "10", "G": ("00", "11")},
        "GBRG": {"R": "10", "B": "01", "G": ("00", "11")},
        "RGGB": {"R": "00", "B": "11", "G": ("01", "10")},
        "BGGR": {"R": "11", "B": "00", "G": ("01", "10")},
    }
    if p not in table:
        raise SystemExit(f"不认识的 Bayer 排列 {pattern}，只支持 {list(table)}")
    m = table[p]
    out = np.empty(raw.shape + (3,), dtype=np.float32)
    out[..., 0] = up2(quads[m["R"]])
    out[..., 2] = up2(quads[m["B"]])
    g = m["G"]
    out[..., 1] = (up2(quads[g[0]]) + up2(quads[g[1]])) * 0.5
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("--w", type=int, required=True)
    ap.add_argument("--h", type=int, required=True)
    ap.add_argument("--pattern", default="GRBG")
    ap.add_argument("--frames", type=int, default=1, help="只取第几帧（从 1 数）")
    ap.add_argument("--flip-v", action="store_true")
    ap.add_argument("--flip-h", action="store_true")
    ap.add_argument("--no-awb", action="store_true")
    ap.add_argument("--scale", type=float, default=0.0, help="输出缩放，0=不缩")
    ap.add_argument("--black", type=int, default=-1, help="黑电平，-1=自动估计")
    args = ap.parse_args()

    per = args.w * args.h * 5 // 4
    with open(args.src, "rb") as f:
        if args.frames > 1:
            f.seek(per * (args.frames - 1))
        buf = f.read(per)
    raw = unpack_raw10(buf, args.w, args.h)

    # 1) 黑电平：10 bit 域。OV/Hi 系列 OB 一般在 64 上下，但跟模拟增益有关，
    #    所以默认拿 1% 分位数当黑电平（纯黑区域），增益越高这个值越准。
    #    flip 之后再扣更保险 —— 翻转不改变直流分量，其实无所谓。
    black = args.black if args.black >= 0 else float(np.percentile(raw, 1.0))
    raw = np.clip(raw - black, 0, 1023)

    # 2) 去马赛克
    rgb = debayer(raw, args.pattern)

    # 3) 白平衡：灰世界假设。RAW 直出偏绿的根因是 G 通道响应本来就比 R/B 高
    #    （每 2x2 有两个 G 采样点，且硅对绿光量子效率最高），不做 AWB 必然是绿的。
    if not args.no_awb:
        means = np.array([rgb[..., c].mean() for c in range(3)], dtype=np.float32)
        means[means < 1e-3] = 1e-3
        gains = means[1] / means           # 以 G 为基准
        # 限幅，避免大面积单色场景把画面拉飞
        gains = np.clip(gains, 0.4, 4.0)
        rgb *= gains
        print(f"   AWB 增益 R={gains[0]:.2f} G={gains[1]:.2f} B={gains[2]:.2f}")

    # 4) 归一化到 [0,1]：用 99.5% 分位当白点，避免个别过曝点把整体压暗
    white = np.percentile(rgb, 99.5)
    if white < 1.0:
        white = rgb.max() or 1.0
    rgb = np.clip(rgb / white, 0.0, 1.0)

    # 5) gamma 2.2
    rgb = np.power(rgb, 1.0 / 2.2)

    img = (np.clip(rgb, 0, 1) * 255.0 + 0.5).astype(np.uint8)
    im = Image.fromarray(img, "RGB")

    # 6) 反锐化掩模。RAW 双线性去马赛克本身会把高频抹掉，加一点就把
    #    「糊」观感拉回来 —— 前置 2 MP 的 hi846 尤其明显。
    im = im.filter(ImageFilter.UnsharpMask(radius=2, percent=90, threshold=2))

    if args.flip_v:
        im = im.transpose(Image.FLIP_TOP_BOTTOM)
    if args.flip_h:
        im = im.transpose(Image.FLIP_LEFT_RIGHT)

    if args.scale > 0:
        im = im.resize((int(im.width * args.scale), int(im.height * args.scale)),
                       Image.LANCZOS)

    im.save(args.dst)
    a = np.asarray(im, dtype=np.float32)
    print(f"   {args.dst}  {im.width}x{im.height}  "
          f"R/G/B 均值 {a[...,0].mean():.1f}/{a[...,1].mean():.1f}/{a[...,2].mean():.1f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
