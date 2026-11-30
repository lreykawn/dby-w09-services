#!/bin/sh
# MatePad 11 摄像头的开机修正（两颗 sensor 都管）。
#
# 做两件事：
#
# 1. 后置 OV13B10 的 vertical flip。这块板子上后置 sensor 是倒着贴的。
#    为什么不改驱动改这里：sensor 自己有位（0x3821 的 bit4|bit5），驱动也实现了
#    s_ctrl，但 ov13b10 的 s_ctrl 只在内核里 pm_runtime 已经 in_use 时才写寄存器
#    —— 开流前设的值先记在 ctrl handler 里，等 __v4l2_ctrl_handler_setup() 在
#    start_streaming 时统一重放。所以开机设一次，之后每次开流都会自动带上。
#    （注意：libcamera 自己在 configure 时会重设 flip，所以走 libcamera 的应用
#     还得在 QTransform 里翻一次，见 matepad-camera 的 flip_v。）
#
# 2. 两颗 sensor 的数字增益归 1x。
#    驱动的 OV13B10_DGTL_GAIN_DEFAULT 是 2560（2.5x），那是给 Intel 笔记本的
#    IPU 方案留的，那边的 IPA 会自己管数字增益。我们这套 libcamera simple
#    pipeline 从不碰 V4L2_CID_DIGITAL_GAIN，于是这 2.5x 一直挂着 ——
#    纯放大噪声，实测让等亮度下的噪声多出 60%。
#    libcamera configure 不会重置这个 ctrl（实测），所以开机设一次就够。
#
# 设备节点编号会随 probe 顺序变，按 sysfs 里的名字找，不写死。
set -eu

find_dev() {
	for d in /sys/class/video4linux/v4l-subdev*; do
		[ -e "$d/name" ] || continue
		[ "$(cat "$d/name")" = "$1" ] || continue
		echo "/dev/$(basename "$d")"
		return 0
	done
	return 1
}

wait_dev() {
	i=0
	while [ $i -lt 60 ]; do
		dev=$(find_dev "$1" 2>/dev/null || true)
		[ -n "$dev" ] && { echo "$dev"; return 0; }
		i=$((i + 1))
		sleep 1
	done
	return 1
}

# 取某个 ctrl 的最小值（数字增益归 1x 就是归到 min）。
ctrl_min() {
	v4l2-ctl -d "$1" -l 2>/dev/null \
		| sed -n "s/.*$2 .*min=\([0-9]*\).*/\1/p" \
		| head -1
}

# CAMSS / cci 是异步 probe 的，开机时 sensor 可能还没绑上，等一会儿。
rear=$(wait_dev "ov13b10 20-0036" || true)
front=$(wait_dev "hi846 22-0021" || true)

if [ -z "$rear" ] && [ -z "$front" ]; then
	echo "等了 60 秒一颗 sensor 都没等到（摄像头驱动没起来？）" >&2
	exit 1
fi

if [ -n "$rear" ]; then
	echo "后置 sensor: $rear"
	v4l2-ctl -d "$rear" -c vertical_flip=1
	m=$(ctrl_min "$rear" digital_gain)
	if [ -n "$m" ]; then
		v4l2-ctl -d "$rear" -c digital_gain="$m"
		echo "  vertical_flip=$(v4l2-ctl -d "$rear" -C vertical_flip | sed 's/.*: //') digital_gain=$m"
	fi
fi

if [ -n "$front" ]; then
	echo "前置 sensor: $front"
	m=$(ctrl_min "$front" digital_gain)
	if [ -n "$m" ]; then
		v4l2-ctl -d "$front" -c digital_gain="$m"
		echo "  digital_gain=$m"
	fi
fi
