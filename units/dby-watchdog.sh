#!/bin/sh
# dby-watchdog —— 周期性复查，只在「出现新的失败项」时吭声。
#
# 为什么需要它：dby-selfcheck.timer 只在开机 60 s 跑一次。功能是在之后
# 才掉的（2026-11-25：笔的 BLE 链路 03:07 还连着，03:35 起每 5 秒
# 加密超时重连，笔桥上一条报文都收不到，而自检早就跑完了 —— 全绿，
# 没人知道）。把「一次性体检」变成「持续监护」，但不制造噪音：
# 同样的失败只报一次，恢复后再坏会重新报。
set -u
OUT=/run/dby-selfcheck.txt
STATE=/run/dby-watchdog.state
TMP=/tmp/.dby-watchdog.$$

/usr/local/sbin/dby-selfcheck > "$OUT" 2>&1

grep '\[FAIL\]' "$OUT" 2>/dev/null | sed 's/^[[:space:]]*//' | sort > "$TMP.cur"
grep -v '^$' "$STATE" 2>/dev/null | sort > "$TMP.prev" || : > "$TMP.prev"
touch "$TMP.prev"

new=$(comm -13 "$TMP.prev" "$TMP.cur" 2>/dev/null)
if [ -n "$new" ]; then
	logger -t dby-watchdog -p user.warning "出现新的失败项："
	printf '%s\n' "$new" | while IFS= read -r line; do
		[ -n "$line" ] && logger -t dby-watchdog "  $line"
	done
fi

cp "$TMP.cur" "$STATE" 2>/dev/null
rm -f "$TMP.cur" "$TMP.prev"
exit 0
