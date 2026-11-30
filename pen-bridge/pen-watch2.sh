#!/bin/sh
# pen-watch2: 每 5 秒记一次「笔在不在 / 有没有在充电 / 蓝牙连没连 / 笔桥收到报文没有」
# 用来区分两种失效：笔没电（吸上去就在充电）vs 蓝牙链路故障（充着电也连不上）。
LOG=/tmp/pen-watch2.log
: > "$LOG"
i=0
while [ "$i" -lt 180 ]; do
	st=$(awk -F': ' '/hall_pen|rx_present|tx_on|iin_ma/{printf "%s=%s ", $1, $2}' \
		/sys/bus/i2c/devices/3-002b/tx_status 2>/dev/null)
	tl=$(wc -l < /dev/shm/pen-trace 2>/dev/null)
	cn=$(timeout 3 bluetoothctl info XX:XX:XX:XX:XX:XX 2>/dev/null | awk '/Connected:/{print $2}')
	echo "$(date +%H:%M:%S) $st trace=$tl conn=${cn:-?}" >> "$LOG"
	i=$((i + 1))
	sleep 5
done
echo "done" >> "$LOG"
