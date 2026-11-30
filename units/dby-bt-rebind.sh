#!/bin/sh
# dby-bt-rebind [--force]
#
# 重新绑定 QCA6390 蓝牙的 UART 通道，让固件从 /lib/firmware 正常加载。
#
# 两个独立的失败点，都很隐蔽：
#
# 1) 时序：hci_qca 在 ~1.1 s probe，SD 卡根文件系统还没挂载，
#    qca/htbtfw20.tlv 与 qca/htnv20.bin 都拿 -2，初始化直接放弃。
#    重绑 serial0-0 即可从已挂载的 /lib/firmware 重新加载。
#
# 2) 地址：QCA6391 的 BD_ADDR 未固化，控制器返回全零。内核会把它标成
#    HCI_QUIRK_INVALID_BDADDR 并从 mgmt 索引列表里过滤掉 —— 表现为
#    sysfs 里 hci0 明明存在，但 btmgmt 显示 "Index list with 0 items"、
#    bluetoothctl list 空白。这一项由 DTS 的 local-bd-address 解决，
#    不在本脚本职责内（本脚本只负责报告它是否生效）。
#
# 判据全部走 sysfs，不用 btmgmt：
#   btmgmt 在没有 TTY 的环境里既不输出也不退出，套 timeout 也杀不住
#   （实测 rc=124 且输出文件为空），放在服务脚本里等于永远假失败。
set -u

port=serial0-0
drv=/sys/bus/serial/drivers/hci_uart_qca
hci=/sys/class/bluetooth/hci0
force=0
[ "${1:-}" = "--force" ] && force=1

# 控制器是否真的初始化完成了。
#
# 判据优先级：
#   1) 内核日志里的 "QCA setup on UART is completed" —— 固件下载完成的唯一
#      明确证据。
#   2) 兜底看 hciconfig：UP RUNNING 且地址 OUI 不是全零。
#
# 为什么不能用「地址非全零」单独判断：QCA6391 在固件没下来时会报一个
# 00:00:00:00:xx:xx 形式的 ROM 默认地址（OUI 段全零），
# 看着像有效地址，实际 OUI 是保留的 00:00:00，控制器根本没初始化。
# 用它做判据会误判"已就绪"从而跳过 rebind，蓝牙就永远停在坏状态。
# 也不能用 btmgmt：无 TTY 时既不输出也不退出，套 timeout 也杀不住。
ctrl_ready() {
	if dmesg 2>/dev/null | grep -q 'QCA setup on UART is completed'; then
		return 0
	fi
	[ -e /sys/class/bluetooth/hci0 ] || return 1
	info=$(hciconfig hci0 2>/dev/null) || return 1
	printf '%s' "$info" | grep -q 'UP RUNNING' || return 1
	addr=$(printf '%s\n' "$info" | sed -n 's/.*BD Address: \([0-9A-Fa-f:]*\).*/\1/p' | head -1)
	[ -n "$addr" ] || return 1
	case "$addr" in
	00:00:00:00:00:00|00:00:00:*) return 1 ;;
	esac
	return 0
}

# 等 hci_uart_qca 把串口挂上（local-fs 刚起来时可能还没 probe）
i=0
while [ $i -lt 20 ]; do
	[ -e "$drv/$port" ] && break
	i=$((i + 1))
	sleep 1
done

if [ ! -e "$drv/$port" ]; then
	echo "$port not bound to hci_uart_qca, nothing to do" >&2
	exit 0
fi

if [ "$force" -eq 0 ] && ctrl_ready; then
	echo "bluetooth controller already ready ($(cat "$hci/address"))"
	exit 0
fi

# 注意：不要在这里 stop bluetooth.service。
# 本单元声明了 Before=bluetooth.target，而 bluetooth.service 就属于该 target，
# 服务内部再去等它停止会形成循环等待，systemd 直接死锁（实测整机 hang，
# 串口无响应，只能长按电源键）。实测 unbind/bind 在 bluetoothd 运行期间
# 同样是秒回的，所以停它没有必要。
echo "$port" > "$drv/unbind" 2>/dev/null || true
# hci_unregister_dev 是异步的，留够时间让旧 hdev 彻底消失，
# 否则新设备会撞上残留的 hciN 名字。
sleep 3
echo "$port" > "$drv/bind" 2>/dev/null || true

# 固件分两段（htbtfw20.tlv + htnv20.bin），总共约 1.5 s
sleep 6

if ctrl_ready; then
	echo "bluetooth controller up: $(hciconfig hci0 2>/dev/null | sed -n 's/.*BD Address: \([0-9A-Fa-f:]*\).*/\1/p' | head -1)"
	exit 0
fi

echo "bluetooth controller not ready after rebind" >&2
if [ -e /sys/class/bluetooth/hci0 ]; then
	echo "  hci0 存在但地址无效：$(hciconfig hci0 2>&1 | tr '\n' ' ')" >&2
	echo "  地址全零 -> 查 DTS 的 local-bd-address" >&2
	echo "  无地址   -> 固件没加载，查 /lib/firmware/qca/htbtfw20.tlv 与 htnv20.bin" >&2
else
	echo "  hci0 不存在：hci_uart_qca 没绑上 $port" >&2
fi
exit 1
