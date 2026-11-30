#!/bin/sh
# dby-suspend-probe pre|post —— 给休眠装一双眼睛
#
# 这块板休眠失败时的表现非常糟：屏幕黑、USB gadget 掉了、WiFi 也没回来，
# 三条观察通道一起断，人只能长按电源键。醒过来之后日志里也往往什么都查不到，
# 因为 journald 在冻结前没来得及落盘。
#
# 所以每次休眠前后各拍一张快照：
#   pre   写到 /run（tmpfs，休眠期间不会被回收，重启才丢）
#   post  和 pre 对比，落到 /var/log/dby-suspend/（SD 卡，重启后还在），
#         并且**就地自愈**：WiFi 没回来就重绑，声卡没回来就重跑路由。
#
# 关键设计：post 必须自己修，不能只报告。休眠后没人能远程操作，
# 等用户连上来时，通道已经断了。
set -u

PHASE=${1:-pre}
DIR=/run/dby-suspend
LOG=/var/log/dby-suspend
STAMP=$(date '+%Y%m%d-%H%M%S')

# 一条通道一行，方便前后对比
snapshot() {
	printf 'time=%s\n' "$(date '+%F %T')"
	printf 'epoch=%s\n' "$(date +%s)"
	printf 'uptime=%s\n' "$(awk '{print int($1)}' /proc/uptime 2>/dev/null)"

	# 面板：connector 的 dpms 在 atomic msm 上恒为 On，得看 CRTC 是否 active
	on=unknown
	for s in /sys/kernel/debug/dri/*/state; do
		[ -r "$s" ] || continue
		on=$(awk '/^crtc\[[0-9]+\]: / { crtc = $2 }
			  /^\tactive=/ { split($1, a, "="); active[crtc] = a[2] }
			  /^connector\[[0-9]+\]: / { dsi = ($2 == "DSI-1"); next }
			  dsi && /^\tcrtc=/ { split($1, c, "="); use = c[2]; dsi = 0 }
			  END { print (use != "" && use != "(null)" && active[use] == 1) ? "on" : "off" }' "$s" 2>/dev/null)
		[ -n "$on" ] && break
	done
	printf 'panel=%s\n' "${on:-unknown}"
	printf 'backlight=%s\n' "$(cat /sys/class/backlight/*/brightness 2>/dev/null | head -1)"

	printf 'wifi_phy=%s\n' "$(ls /sys/class/ieee80211 2>/dev/null | head -1)"
	printf 'wifi_net=%s\n' "$(ls /sys/class/net 2>/dev/null | grep -E '^wlp|^wlan' | head -1)"
	printf 'wifi_ip=%s\n' "$(ip -4 -br a show 2>/dev/null | awk '/wlp|wlan/ {print $3}' | head -1)"

	printf 'bt_hci=%s\n' "$([ -e /sys/class/bluetooth/hci0 ] && echo yes || echo no)"
	printf 'bt_addr=%s\n' "$(hciconfig hci0 2>/dev/null | sed -n 's/.*BD Address: \([0-9A-Fa-f:]*\).*/\1/p' | head -1)"

	printf 'snd_card=%s\n' "$(cat /proc/asound/card0/id 2>/dev/null)"
	printf 'adsp=%s\n' "$(for d in /sys/class/remoteproc/remoteproc*; do
		[ -e "$d/name" ] || continue
		[ "$(cat "$d/name")" = adsp ] && cat "$d/state"
	done 2>/dev/null)"

	printf 'usb_gadget=%s\n' "$(ls /sys/class/udc 2>/dev/null | head -1)"
	printf 'usb_auth=%s\n' "$(cat /sys/bus/usb/devices/usb1/authorized 2>/dev/null)"

	printf 'rtc_epoch=%s\n' "$(cat /sys/class/rtc/rtc0/since_epoch 2>/dev/null)"
	printf 'rtc_alarm=%s\n' "$(cat /sys/class/rtc/rtc0/wakealarm 2>/dev/null)"
	printf 'mem_free_mb=%s\n' "$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)"
}

snap_get() { sed -n "s/^$1=//p" "$2" 2>/dev/null | head -1; }

case "$PHASE" in
pre)
	mkdir -p "$DIR" 2>/dev/null || exit 0
	snapshot >"$DIR/pre" 2>/dev/null
	# 睡前把「这次是谁发起的」也记下来，事后能区分系统挂起和用户按睡眠。
	printf 'trigger=%s\n' "${DBY_SUSPEND_TRIGGER:-logind}" >>"$DIR/pre"
	exit 0
	;;

post)
	mkdir -p "$LOG" 2>/dev/null
	out="$LOG/$STAMP.log"
	{
		echo "=== suspend cycle $STAMP ==="
		echo "--- before ---"
		cat "$DIR/pre" 2>/dev/null || echo '(no pre snapshot)'
		echo "--- after ---"
		snapshot
		# 唤醒原因：这是判断「谁把它叫醒的」唯一可靠来源
		echo "--- wake reason ---"
		head -c 400 /sys/kernel/wakeup_reasons/last_resume_reason 2>/dev/null
		echo
		# 内核这次 suspend/resume 的耗时与结果
		echo "--- kernel PM ---"
		journalctl -k -b -n 400 --no-pager 2>/dev/null |
			grep -iE 'PM: suspend|PM: resume|Restarting tasks|Freezing|suspend entry|suspend exit|abort' |
			tail -12
	} >"$out" 2>&1

	d_pre=$(snap_get epoch "$DIR/pre")
	d_now=$(date +%s)
	if [ -n "$d_pre" ] && [ "$d_now" -ge "$d_pre" ] 2>/dev/null; then
		printf 'slept=%ss\n' "$((d_now - d_pre))" >>"$out"
	fi

	# ---- 就地自愈 ----
	# 这一段是重点：resume 之后人还连不上，必须自己把通道恢复。
	heal=''
	net=$(ls /sys/class/net 2>/dev/null | grep -E '^wlp|^wlan' | head -1)
	if [ -z "$net" ]; then
		if command -v dby-pci-rebind >/dev/null 2>&1; then
			dby-pci-rebind ath11k_pci >>"$out" 2>&1
			i=0
			while [ $i -lt 15 ]; do
				[ -n "$(ls /sys/class/net 2>/dev/null | grep -E '^wlp|^wlan')" ] && break
				sleep 1; i=$((i+1))
			done
			[ -n "$(ls /sys/class/net 2>/dev/null | grep -E '^wlp|^wlan')" ] &&
				heal="$heal wifi-rebound"
		fi
	fi

	# NetworkManager 可能因为 resume 事件没收到而把连接留在了 down
	if [ -n "$net" ] && ! ip -4 br a show "$net" 2>/dev/null | grep -q 'inet '; then
		nmcli device connect "$net" >>"$out" 2>&1 ||
			ifdown "$net" >>"$out" 2>&1; ifup "$net" >>"$out" 2>&1
		sleep 2
		ip -4 br a show "$net" 2>/dev/null | grep -q 'inet ' && heal="$heal wifi-reconnected"
	fi

	# 声卡：resume 后 ADSP 有时会掉，路由也跟着没了
	if [ ! -r /proc/asound/card0/id ]; then
		command -v dby-rproc-start >/dev/null 2>&1 && dby-rproc-start adsp >>"$out" 2>&1
		sleep 1
		[ -r /proc/asound/card0/id ] && heal="$heal adsp-restarted"
	fi
	if [ -r /proc/asound/card0/id ] && command -v dby-audio-route >/dev/null 2>&1; then
		if ! amixer -c 0 sget 'TX DEC0 MUX' 2>/dev/null | grep -q "SWR_MIC"; then
			dby-audio-route >>"$out" 2>&1 && heal="$heal audio-route"
		fi
	fi

	# 触摸：KMS shim 会跟着 DPMS 一起 suspend，唤醒后要确认 input 还在
	grep -qi 'nt36523\|novatek' /proc/bus/input/devices 2>/dev/null ||
		heal="$heal touch-missing"

	printf 'healed=%s\n' "${heal:- none}" >>"$out"
	exit 0
	;;
esac

echo "用法: $0 pre|post" >&2
exit 2
