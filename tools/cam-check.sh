#!/bin/sh
# 摄像头自检（在平板上以 root 跑：sudo sh cam-check.sh）
#
# 目的：把「摄像头到底卡在哪一层」一次问清楚，而不是看到没画面就笼统说
# 「摄像头不好使」。四层依次是：内核绑定 -> media 拓扑 -> sensor 上电出流
# -> 用户态取帧。任何一层断了，后面的检查都不会有输出，所以按顺序看。
set -u

say() { printf '\n== %s\n' "$1"; }

say "1. 三个驱动有没有编进内核（不是模块）"
for s in ov13b10 hi846 dw9714; do
	if grep -q " ${s}_probe$" /proc/kallsyms 2>/dev/null; then
		echo "   ok   $s 已内建"
	else
		echo "   !!   $s 不在内核里（CONFIG_VIDEO_$(echo $s | tr a-z A-Z)=y 没生效）"
	fi
done

say "2. 平台设备绑定状态（camcc -> cci -> camss 的顺序依赖）"
for name in ad00000.clock-controller ac4f000.cci ac50000.cci ac6a000.camss; do
	d=/sys/bus/platform/devices/$name
	if [ ! -d "$d" ]; then
		printf '   !!   %-26s 设备树里没有这个设备\n' "$name"
		continue
	fi
	drv=$(readlink -f "$d/driver" 2>/dev/null | sed 's|.*/||')
	if [ -n "$drv" ]; then
		printf '   ok   %-26s -> %s\n' "$name" "$drv"
	else
		printf '   !!   %-26s 未绑定\n' "$name"
	fi
done

say "3. I2C 总线上有没有 sensor（CCI 是独立控制器，不在 i2cdetect 里）"
echo "   CCI 挂载点："
ls -d /sys/bus/i2c/devices/i2c-* 2>/dev/null | while read -r d; do
	if [ -e "$d/name" ] && grep -q cci "$d/name" 2>/dev/null; then
		echo "     $(basename "$d") = $(cat "$d/name")"
	fi
done
echo "   sensor 设备："
for c in ov13b10 hi846 dw9714; do
	n=$(ls -d /sys/bus/i2c/devices/*/ 2>/dev/null | while read -r d; do
		[ "$(cat "$d/name" 2>/dev/null)" = "$c" ] && basename "$d"
	done | wc -l)
	printf '     %-10s %s 个\n' "$c" "$n"
done

say "4. media 拓扑（sensor -> csiphy -> csid -> vfe 是否连成一条）"
if command -v media-ctl >/dev/null 2>&1; then
	for m in /dev/media*; do
		[ -e "$m" ] || continue
		echo "   --- $m ---"
		media-ctl -d "$m" -p 2>/dev/null | sed -n '/entity/,$p' | head -40
	done
else
	echo "   没装 v4l-utils（apt install v4l-utils），跳过"
fi

say "5. 视频节点"
for v in /dev/video*; do
	[ -e "$v" ] || continue
	name=$(cat "/sys/class/video4linux/$(basename "$v")/name" 2>/dev/null)
	printf '   %-14s %s\n' "$v" "${name:-?}"
done

say "6. 内核日志里的相关错误"
dmesg | grep -iE "camss|csiphy|csid|cci|ov13b10|hi846|dw9714|cam_" | tail -30

say "7. 供电与时钟（上电后才会有值）"
for r in cam-vio cam-vaf cam_avdd_2p8 cam_rear_dvdd cam_front_dvdd cam_dvdd_sw; do
	base=/sys/class/regulator
	for d in $base/regulator.*; do
		[ -e "$d/name" ] || continue
		if [ "$(cat "$d/name")" = "$r" ]; then
			printf '   %-16s %s  %s\n' "$r" "$(cat "$d/state" 2>/dev/null)" \
				"$(cat "$d/microvolts" 2>/dev/null) uV"
		fi
	done
done
echo
echo "下一步：用 matepad-camera（或 libcamera-hello）取一帧；"
echo "如果 media 拓扑对但取不到帧，看第 6 节里有没有 csid 的 overflow /"
echo "「Unsupported format」——那是 lane 数或 link-frequency 对不上。"
