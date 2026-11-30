#!/bin/sh
# MatePad 11：把开机 probe 失败的摄像头 sensor 重新绑一次。
#
# 现象：开机后 /dev/v4l-subdev* 一个都不剩，matepad-cam-setup 等 60 秒后退出 1，
# dmesg 里只有
#     hi846 22-0021: i2c read error: -6
#     hi846 22-0021: probe with driver hi846 failed with error -5
# （-6 = ENXIO，从设备不应答；-5 = EIO）
#
# 原因不是硬件坏了，是**时序**：CAMSS / CCI / camera regulator 都是异步 probe，
# hi846 会抢在供电或 CCI 时钟就绪之前去读 chip id，读不到就退出，而驱动的 probe
# **不会自己重试**。系统起来之后手动 bind 一次立刻就好：
#
#     echo 22-0021 > /sys/bus/i2c/drivers/hi846/bind
#     → hi846 22-0021: chip id 08 46 using 2 mipi lanes
#
# 而且 sensor 一绑上，media device 才会把 26 个 subdev 节点一次性放出来
# （绑之前连 /dev/v4l-subdev0 都没有）。
#
# 所以这里做最小干预：每秒检查一次，把还没绑上的 sensor 逐个 bind，
# 全部绑上就立即退出；到超时还没绑上也照样退出 0，让 cam-setup 自己报错，
# 避免开机出现红色 failed 单元。
set -u

# 地址:驱动名，与设备树里的 i2c 从设备地址一致
SENSORS="22-0021:hi846 20-0036:ov13b10 20-000c:dw9714"

# 开机时 regulator/CCI 完全就绪可能要十几秒，窗口给宽一点；绑上就立刻退出，
# 所以正常情况下这个超时不会真的被等满。
TIMEOUT=${CAM_REBIND_TIMEOUT:-30}

is_bound() {
	[ -L "/sys/bus/i2c/devices/$1/driver" ]
}

elapsed=0
while :; do
	pending=0

	for entry in $SENSORS; do
		addr=${entry%%:*}
		drv=${entry##*:}

		# i2c 设备或驱动本身不存在就跳过（比如换了硬件、驱动没编进去）
		[ -e "/sys/bus/i2c/devices/$addr" ] || continue
		[ -e "/sys/bus/i2c/drivers/$drv" ] || continue
		is_bound "$addr" && continue

		pending=$((pending + 1))
		if echo "$addr" > "/sys/bus/i2c/drivers/$drv/bind" 2>/dev/null; then
			echo "重新绑定 $addr → $drv"
		fi
	done

	[ "$pending" -eq 0 ] && exit 0

	if [ "$elapsed" -ge "$TIMEOUT" ]; then
		echo "还有 $pending 个 sensor 没绑上（等了 ${elapsed}s）" >&2
		exit 1
	fi

	sleep 1
	elapsed=$((elapsed + 1))
done
