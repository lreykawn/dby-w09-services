#!/bin/sh
# pen-diag: 等笔真的碰到屏幕，再抓 30 秒 BLE + 面板证据。
# 判据用驱动参数 pen_amp0（静息噪声 ~67，接触 >1000），不需要用户报告时间点。
LOG=/tmp/pen-diag.log
WATCH=/tmp/pen-watch.log
: > "$LOG"; : > "$WATCH"
echo "start $(date +%H:%M:%S) waiting for pen_amp0>300" >> "$LOG"

i=0
while [ "$i" -lt 1800 ]; do
	a=$(cat /sys/module/novatek_n9z/parameters/pen_amp0 2>/dev/null || echo 0)
	[ "$a" -gt 300 ] && break
	i=$((i + 1))
	sleep 0.4
done
echo "pen detected amp0=$a at $(date +%H:%M:%S)" >> "$LOG"

btmon -w /tmp/pen.snoop >/dev/null 2>&1 &
BT=$!
n=0
while [ "$n" -lt 60 ]; do
	printf '%s amp0=%s status=%s trace_lines=%s\n' \
		"$(date +%H:%M:%S)" \
		"$(cat /sys/module/novatek_n9z/parameters/pen_amp0 2>/dev/null)" \
		"$(cat /sys/module/novatek_n9z/parameters/pen_status 2>/dev/null)" \
		"$(wc -l < /dev/shm/pen-trace 2>/dev/null)" >> "$WATCH"
	n=$((n + 1))
	sleep 0.5
done
kill "$BT" 2>/dev/null
echo "snoop $(stat -c %s /tmp/pen.snoop 2>/dev/null) bytes" >> "$LOG"
echo "done $(date +%H:%M:%S) trace_lines=$(wc -l < /dev/shm/pen-trace)" >> "$LOG"
