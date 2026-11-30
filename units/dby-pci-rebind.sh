#!/bin/sh
# dby-pci-rebind <driver-name> [bdf]
#
# 把该驱动管辖的所有 PCI 设备重新 unbind/bind 一次。
#
# 为什么需要：ath11k_pci 在 ~1.3 s 就 probe，那时 SD 卡上的根文件系统还
# 没挂载（Kubuntu 的 initramfs 才刚 switch_root），request_firmware 拿到
# -2，ath11k 打一行 "failed with error -2" 就永久放弃，之后不会再重试。
# 根文件系统就绪后重绑一次，固件即可正常加载。
#
# 幂等：如果驱动已经完全绑定（存在 netdev / ieee80211 phy），直接退出。
# 顺序敏感：QCA6390 是 WiFi+BT combo，必须先让 ath11k 完成，再初始化蓝牙。
set -u

drv=${1:?用法: dby-pci-rebind <driver-name> [bdf]}
want_bdf=${2:-}
base=/sys/bus/pci/drivers/$drv

if [ ! -d "$base" ]; then
	echo "no such pci driver: $drv" >&2
	exit 1
fi

# 已经在工作就不要再动它 —— rebind 会短暂打断链路。
case "$drv" in
ath11k_pci)
	if [ -d /sys/class/ieee80211 ] && [ -n "$(ls -A /sys/class/ieee80211 2>/dev/null)" ]; then
		echo "ath11k already live ($(ls /sys/class/ieee80211))"
		exit 0
	fi
	;;
esac

found=0
for link in "$base"/*; do
	[ -L "$link" ] || continue
	dev=$(basename "$link")
	# 这里必须做 BDF 形状校验。drivers/<drv>/ 目录里除了设备链接之外还有
	# 一个 `module` 链接指向 ../../module/<drv>，早期版本只判了 [ -L ]，
	# 于是把 module 当成设备去写 unbind、再把 found 置 1，真正的设备
	# 从此再也没被处理过 —— 症状是"脚本 exit 0，dmesg 里一条 rebind
	# 记录都没有"，极易误判成固件问题。
	case "$dev" in
	[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:*) ;;
	*) continue ;;
	esac
	[ -e "$link/vendor" ] || continue
	echo "$dev" > "$base/unbind" 2>/dev/null || true
	# 不能只等 1 秒：unbind 之后内核要重新分配 BAR，PCIe 链路也要重新
	# 训练。等太短会看到 mhi power up 超时（-110），而不是固件缺失的 -2。
	# 两者故障码不同、修法完全不同，别搞混。
	sleep 5
	echo "$dev" > "$base/bind" 2>/dev/null || true
	echo "rebound $dev -> $drv"
	found=1
done

if [ "$found" -eq 0 ]; then
	# 驱动遇到过 probe 失败后会把设备彻底解绑，此时上面的循环什么也看不到。
	# 从 devices 目录反查候选，只碰"当前没有驱动"的设备，别去抢别人的。
	echo "no device currently bound to $drv, scanning for candidates"
	for d in /sys/bus/pci/devices/*; do
		[ -e "$d" ] || continue
		bdf=$(basename "$d")
		[ -n "$want_bdf" ] && [ "$bdf" != "$want_bdf" ] && continue
		[ -e "$d/driver" ] && continue
		[ -e "$d/vendor" ] || continue
		# 别去硬绑别人的设备：ath11k_pci 只可能接管高通（0x17cb）网卡，
		# 其余未绑定设备（保留的 GPU、调试口等）写 bind 只会得到 -ENODEV，
		# 但在某些平台上会让设备短暂进入 D3 状态，没必要冒这个险。
		if [ "$drv" = "ath11k_pci" ]; then
			[ "$(cat "$d/vendor" 2>/dev/null)" = "0x17cb" ] || continue
		fi
		if echo "$bdf" > "$base/bind" 2>/dev/null; then
			echo "bound $bdf -> $drv"
			found=1
		fi
	done
fi

if [ "$found" -eq 0 ]; then
	echo "no candidate device could be bound to $drv" >&2
	exit 1
fi

# 给固件加载 + 链路训练留点时间
sleep 4
exit 0
