#!/bin/sh
# dby-repair —— 把这块平板上「已知会失效」的东西收敛回可用状态。
#
# 和 dby-selfcheck 的关系：
#   selfcheck 只回答「现在好不好」，只读；
#   repair 负责「不好的怎么弄好」，会改系统。
#
# 设计原则：
#   1. **收敛式**，不是「哪条报错修哪条」。每个阶段都问「目标状态达到了吗」，
#      达到了就跳过，没达到就执行一个已知能把状态推回去的动作。
#      所以它天然幂等——在一台全好的机器上跑，应该全是 SKIP。
#   2. **按依赖顺序**。ADSP 不起就没有声卡，声卡不出来路由也无处可设；
#      ath11k 完成之前碰蓝牙会把 combo 芯片搞乱。阶段顺序是写死的。
#   3. **每步复验**。动作返回 0 不等于修好了（dby-rproc-start 在固件缺失时
#      也会「成功」返回），所以每个动作后面都跟一次独立判据。
#   4. **失败不停机**。某一步修不了就记下来继续往下走，最后汇总。
#
# 用法：
#   dby-repair                 修全部阶段
#   dby-repair --dry-run       只报告会做什么
#   dby-repair --list          列出阶段
#   dby-repair --only audio    只修某个阶段（可逗号分隔）
#   dby-repair --full          修完自动跑一次 dby-selfcheck --full
#
# 退出码：0 = 没有残留失败；1 = 有修不好且需要人介入的项。
set -u

DRY=0
ONLY=''
RUN_FULL=0
VERBOSE=0

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

for a in "$@"; do
	case "$a" in
	--dry-run) DRY=1 ;;
	--list) printf '%s\n' 'proc pci bt audio cam pen sensor perf ui time misc linux'; exit 0 ;;
	--only) shift; ONLY=${1:-} ;;
	--only=*) ONLY=${a#--only=} ;;
	--full) RUN_FULL=1 ;;
	-v|--verbose) VERBOSE=1 ;;
	-h|--help) usage ;;
	*) echo "未知参数：$a（--help 看用法）" >&2; exit 2 ;;
	esac
done

# 阶段顺序即依赖顺序，不要随手调整：
#   proc   remoteproc（ADSP/SLPI/CDSP）—— 声卡和传感器都建在它上面
#   pci    ath11k —— QCA6390 的 WiFi 侧，必须先于蓝牙
#   bt     hci_uart_qca —— combo 芯片的蓝牙侧
#   audio  声卡 + DPCM 路由 —— 依赖 proc
#   cam    两路 sensor —— 走 CCI，彼此独立但共用 csid
#   pen    手写笔合成 + 掌拒
#   sensor sensord / iio-sensor-proxy 抢占
#   perf   cpufreq / ppd
#   ui     会话层（plasmashell 加固、OSD 静音、用户级后端）
#   time   RTC / hwclock
#   misc   震动、遗留单元
#   linux  容器、swap、TRIM、时间同步这些通用能力
STAGES='proc pci bt audio cam pen sensor perf ui time misc linux'

LOG=${DBY_REPAIR_LOG:-/var/log/dby-repair.log}
: >"$LOG" 2>/dev/null || LOG=/tmp/dby-repair.log
: >"$LOG" 2>/dev/null || true

N_OK=0
N_FIX=0
N_FAIL=0
N_SKIP=0
FAILED_LIST=''

ok()   { N_OK=$((N_OK+1));   printf '  [ OK  ] %s\n' "$1"; }
fixd() { N_FIX=$((N_FIX+1)); printf '  [ FIX ] %s\n' "$1"; }
bad()  { N_FAIL=$((N_FAIL+1)); printf '  [FAIL ] %s\n' "$1"; FAILED_LIST="$FAILED_LIST
  - $1"; }
skip() { N_SKIP=$((N_SKIP+1)); [ "$VERBOSE" -eq 1 ] && printf '  [skip ] %s\n' "$1"; return 0; }
head_() { printf '\n== %s ==\n' "$1"; }

# 执行一个修复动作。输出进日志，失败时把最后一行带给用户。
# 注意：不能用 `cmd && ok || bad`（cmd 返回非 0 时 ok 会误触发），一律 if。
do_() {
	if [ "$DRY" -eq 1 ]; then
		printf '        [dry] %s\n' "$*"
		return 0
	fi
	if "$@" >>"$LOG" 2>&1; then
		return 0
	fi
	[ "$VERBOSE" -eq 1 ] && printf '        ! %s 失败：%s\n' "$1" "$(tail -1 "$LOG" 2>/dev/null)"
	return 1
}

have() { command -v "$1" >/dev/null 2>&1; }

svc_active() { systemctl is-active --quiet "$1" 2>/dev/null; }
svc_enabled() { systemctl is-enabled --quiet "$1" 2>/dev/null; }

# 确保服务处于「已启用且正在跑」。已经好的不动它，避免无谓重启——
# matepad-volkeys 重启会丢 EVIOCGRAB，笔会短暂失联。
svc_up() { # unit [描述]
	_u=$1
	_d=${2:-$_u}
	if svc_active "$_u"; then
		svc_enabled "$_u" || do_ systemctl enable "$_u" >/dev/null 2>&1
		ok "$_d 运行中"
		return 0
	fi
	# oneshot 执行完就变成 inactive，这是正常终态，不是「没起来」。
	# 判据是「启动过（有 ActiveEnterTimestamp）且没失败」；少了这一条，
	# 每跑一次 repair 都会把这些单元重新 start 一遍，全部谎报成 FIX，
	# 幂等性就只是看起来成立（2026-11-18 实测踩到：tray-relayout 每次都被「修」）。
	if [ "$(systemctl show -p Type --value "$_u" 2>/dev/null)" = oneshot ]; then
		_ts=$(systemctl show -p ActiveEnterTimestamp --value "$_u" 2>/dev/null)
		if [ -n "$_ts" ] && [ "$_ts" != 'n/a' ] &&
		   ! systemctl is-failed --quiet "$_u" 2>/dev/null; then
			svc_enabled "$_u" || do_ systemctl enable "$_u" >/dev/null 2>&1
			ok "$_d 已执行（oneshot）"
			return 0
		fi
	fi
	if [ "$DRY" -eq 1 ]; then
		printf '        [dry] systemctl enable --now %s\n' "$_u"
		fixd "$_d 未运行（会启用并启动）"
		return 0
	fi
	do_ systemctl enable "$_u" && do_ systemctl start "$_u"
	if svc_active "$_u"; then
		fixd "$_d 已启动"
	else
		bad "$_d 起不来 —— systemctl status $_u"
	fi
}

need_mod() { # module
	modprobe "$1" 2>/dev/null && return 0
	return 1
}

# ---------------------------------------------------------------- proc
# remoteproc 的编号是 probe 顺序分配的，绝不能写死 remoteprocN。
rproc_state() {
	for d in /sys/class/remoteproc/remoteproc*; do
		[ -e "$d/name" ] || continue
		if [ "$(cat "$d/name" 2>/dev/null)" = "$1" ]; then
			cat "$d/state" 2>/dev/null
			return 0
		fi
	done
	printf 'missing\n'
}

stage_proc() {
	head_ '协处理器'
	# adsp 是声卡和 fastrpc 的前提，slpi 承载传感器与指南针。
	for n in adsp slpi cdsp; do
		st=$(rproc_state "$n")
		case "$st" in
		running)
			ok "$n: running" ;;
		missing)
			# 设备树里没有这一路就是没有，不是故障。
			if [ "$n" = 'cdsp' ]; then skip "$n: 设备树无此节点"
			else bad "$n: 设备树里找不到（内核/DTB 不匹配）"; fi ;;
		*)
			if have dby-rproc-start; then
				do_ dby-rproc-start "$n"
				st2=$(rproc_state "$n")
				if [ "$st2" = 'running' ]; then
					fixd "$n: $st → running"
				else
					bad "$n 起不来（$st2）—— 固件缺失？ls /lib/firmware/qcom/sm8250/$n*"
				fi
			else
				bad "$n: $st，且没有 dby-rproc-start（先跑 dby-setup）"
			fi ;;
		esac
	done

	if [ -e /dev/fastrpc-sdsp ]; then
		ok '/dev/fastrpc-sdsp 存在'
	elif [ "$(rproc_state slpi)" = 'running' ]; then
		# SLPI 起来了但 fastrpc 通道还没建，通常等一秒就有。
		sleep 2
		if [ -e /dev/fastrpc-sdsp ]; then fixd 'fastrpc 通道已就绪'
		else bad 'SLPI 在跑但没有 /dev/fastrpc-sdsp —— hexagonrpcd 没起？'; fi
	else
		skip '/dev/fastrpc-sdsp 检查（SLPI 未运行，已在上面报过）'
	fi
}

# ---------------------------------------------------------------- pci
stage_pci() {
	head_ 'WiFi 链路'
	phy=$(ls /sys/class/ieee80211 2>/dev/null | head -1)
	netdev=$(ls /sys/class/net 2>/dev/null | grep -E '^wlp|^wlan' | head -1)
	if [ -n "$phy" ] && [ -n "$netdev" ]; then
		ok "ath11k 已就绪（$phy / $netdev）"
		# 有 netdev 但没关联，是配置问题不是驱动问题，这里不管。
		return 0
	fi

	if ! have dby-pci-rebind; then
		bad 'ath11k 未就绪，且没有 dby-pci-rebind（先跑 dby-setup）'
		return 0
	fi
	# 竞态根因：ath11k 在根文件系统挂载前 probe，固件 -2 后永不重试。
	# 重绑一次就能从已挂载的 /lib/firmware 重新加载。
	do_ dby-pci-rebind ath11k_pci
	i=0
	while [ "$i" -lt 20 ]; do
		phy=$(ls /sys/class/ieee80211 2>/dev/null | head -1)
		netdev=$(ls /sys/class/net 2>/dev/null | grep -E '^wlp|^wlan' | head -1)
		[ -n "$phy" ] && break
		sleep 1
		i=$((i+1))
	done
	if [ -n "$phy" ]; then
		fixd "ath11k 已重绑（$phy${netdev:+ / $netdev}）"
	else
		bad 'ath11k 重绑后仍无 phy —— 检查 /lib/firmware/ath11k/QCA6390/hw2.0/'
	fi
}

# ---------------------------------------------------------------- bt
# 判据用地址 OUI，不用 dmesg：环形缓冲区会把 "QCA setup on UART is completed"
# 滚掉，拿它当必要条件会在系统跑久了之后假失败。
bt_addr() {
	hciconfig hci0 2>/dev/null | sed -n 's/.*BD Address: \([0-9A-Fa-f:]*\).*/\1/p' | head -1
}

stage_bt() {
	head_ '蓝牙'
	if [ ! -e /sys/class/bluetooth/hci0 ]; then
		if have dby-bt-rebind; then
			do_ dby-bt-rebind
			sleep 1
		fi
	fi
	if [ ! -e /sys/class/bluetooth/hci0 ]; then
		bad '没有 hci0 —— hci_uart_qca 没绑到串口（dby-bt-rebind 无效则查 serial0-0）'
		return 0
	fi

	addr=$(bt_addr)
	case "$addr" in
	'')
		bad 'hci0 没有地址 —— 控制器没完成初始化' ;;
	00:00:00:*)
		# 固件没下载时芯片报 ROM 默认地址，这种控制器会被 mgmt 过滤掉，
		# 表现为 bluetoothctl list 空白。
		if have dby-bt-rebind; then
			do_ dby-bt-rebind --force
			sleep 2
			addr=$(bt_addr)
		fi
		case "$addr" in
		00:00:00:*|'') bad "蓝牙固件仍未加载（$addr）—— 检查 /lib/firmware/qca/htbtfw20.tlv" ;;
		*) fixd "蓝牙固件已加载，地址 $addr" ;;
		esac ;;
	*)
		ok "蓝牙控制器 $addr" ;;
	esac

	# rfkill 是被忽略最多的一项：软阻断时 hci0 在、地址也对，就是收不到包。
	if have rfkill && rfkill list bluetooth 2>/dev/null | grep -q 'Soft blocked: yes'; then
		if do_ rfkill unblock bluetooth; then fixd '蓝牙软阻断已解除'
		else bad '蓝牙被 rfkill 软阻断且解不开'; fi
	fi
	if svc_active bluetooth; then
		ok 'bluetoothd 运行中'
	else
		svc_up bluetooth 'bluetoothd'
	fi
	# 控制器可能被显式 power off 过（bluetoothctl 的持久状态在 /var/lib/bluetooth）。
	if hciconfig hci0 2>/dev/null | grep -q 'DOWN'; then
		if do_ hciconfig hci0 up; then fixd 'hci0 已 UP'
		else bad 'hci0 起不来'; fi
	fi
}

# ---------------------------------------------------------------- audio
amx_on() { amixer -c 0 sget "$1" 2>/dev/null | grep -q '\[on\]'; }

stage_audio() {
	head_ '音频'
	if [ ! -r /proc/asound/card0/id ]; then
		# 声卡是 ADSP 起了之后由 q6afe 注册的，先确认上游。
		if [ "$(rproc_state adsp)" != 'running' ]; then
			bad '没有声卡，且 ADSP 没在跑 —— 先修协处理器阶段'
			return 0
		fi
		# 有些情况下 ADSP 起来了但 card 还没注册完。
		sleep 1
	fi
	if [ ! -r /proc/asound/card0/id ]; then
		if svc_active dby-late-bringup; then
			do_ systemctl restart dby-late-bringup
			sleep 2
		fi
	fi
	if [ ! -r /proc/asound/card0/id ]; then
		bad '声卡没注册 —— dby late-bringup 也没救回来，查 dmesg 里 snd_sm8250'
		return 0
	fi
	ok "声卡 card0 = $(cat /proc/asound/card0/id)"

	# 三项路由缺一不可：播放后端、采集后端、DEC0 的输入源。
	# 缺 DEC0 时最容易误判——RTA 全通、PGA 也开，但 DSP 拿到的是空流。
	need_route=0
	amx_on 'PRIMARY_TDM_RX_0 Audio Mixer MultiMedia2' || need_route=1
	amx_on 'MultiMedia1 Mixer TX_CODEC_DMA_TX_3' || need_route=1
	dec=$(amixer -c 0 sget 'TX DEC0 MUX' 2>/dev/null | awk -F"'" '/Item0/{print $2}')
	[ "$dec" = 'SWR_MIC' ] || need_route=1

	if [ "$need_route" -eq 0 ]; then
		ok 'DPCM 路由完整（播放 / 采集 / DEC0=SWR_MIC）'
		return 0
	fi

	if have dby-audio-route; then
		do_ dby-audio-route
	else
		# 没有辅助脚本时用存档状态兜底。
		[ -f /var/lib/alsa/asound.state ] && do_ alsactl -f /var/lib/alsa/asound.state restore
	fi

	okall=1
	amx_on 'PRIMARY_TDM_RX_0 Audio Mixer MultiMedia2' || okall=0
	amx_on 'MultiMedia1 Mixer TX_CODEC_DMA_TX_3' || okall=0
	dec=$(amixer -c 0 sget 'TX DEC0 MUX' 2>/dev/null | awk -F"'" '/Item0/{print $2}')
	[ "$dec" = 'SWR_MIC' ] || okall=0
	if [ "$okall" -eq 1 ]; then
		fixd 'DPCM 路由已恢复'
	else
		bad "DPCM 路由仍不完整（DEC0=${dec:-?}）—— 查 alsa 存档或 UCM 是否被覆盖"
	fi
}

# ---------------------------------------------------------------- cam
stage_cam() {
	head_ '摄像头'
	missing=''
	for entry in 20-0036:ov13b10 22-0021:hi846 20-000c:dw9714; do
		addr=${entry%%:*}
		[ -L "/sys/bus/i2c/devices/$addr/driver" ] || missing="$missing $entry"
	done
	if [ -z "$missing" ]; then
		ok '三颗器件已绑定（ov13b10 / hi846 / dw9714）'
	else
		printf '        未绑定：%s\n' "$missing"
		if have matepad-cam-rebind; then
			do_ matepad-cam-rebind
			sleep 2
			missing=''
			for entry in 20-0036:ov13b10 22-0021:hi846 20-000c:dw9714; do
				addr=${entry%%:*}
				[ -L "/sys/bus/i2c/devices/$addr/driver" ] || missing="$missing $entry"
			done
			if [ -z "$missing" ]; then fixd 'sensor 补绑成功'
			else bad "仍有 sensor 未绑定：$missing（供电没就绪时属于硬件时序，重启再试）"; fi
		else
			bad "sensor 未绑定，且没有 matepad-cam-rebind（先跑 dby-setup）"
		fi
	fi

	# 开机自动补绑这件事本身要装好，否则每次开机都得手工救。
	svc_up matepad-cam-rebind '开机摄像头补绑'
	svc_up matepad-cam-setup '摄像头链路配置'
}

# ---------------------------------------------------------------- pen
stage_pen() {
	head_ '手写笔'
	svc_up matepad-pen '笔坐标合成服务'
	# uinput 设备由 matepad-pen 创建，服务刚起来时要给它一点时间。
	i=0
	while [ "$i" -lt 6 ]; do
		grep -qF 'Name="DBY-W09 M-Pencil"' /proc/bus/input/devices 2>/dev/null && break
		sleep 1
		i=$((i+1))
	done
	if grep -qF 'Name="DBY-W09 M-Pencil"' /proc/bus/input/devices 2>/dev/null; then
		ok 'uinput 笔设备已注册'
	else
		bad '没有 DBY-W09 M-Pencil 输入设备 —— 查 journalctl -u matepad-pen'
	fi
	if need_mod uinput; then ok 'uinput 内核模块已加载'
	else bad 'uinput 模块加载失败 —— 笔无法工作'; fi
}

# ---------------------------------------------------------------- sensor
stage_sensor() {
	head_ '传感器'
	# 这两个抢同一个 D-Bus 名（net.hadess.SensorProxy）。我们的 sensord 更全
	# （磁力计、色温），所以必须让发行版那个让路。
	if systemctl is-enabled --quiet iio-sensor-proxy 2>/dev/null; then
		if do_ systemctl mask --now iio-sensor-proxy; then
			fixd 'iio-sensor-proxy 已屏蔽（避免和 matepad-sensord 抢总线名）'
		else
			bad 'iio-sensor-proxy 屏蔽失败'
		fi
	else
		ok 'iio-sensor-proxy 已屏蔽'
	fi
	svc_up matepad-sensord '传感器守护'
	# 自动亮度自 2026-11-29 起交给 gsd-power：GNOME 设置 ▸ 电源 ▸ 自动屏幕亮度
	# （`org.gnome.settings-daemon.plugins.power ambient-enabled`）。自研的
	# matepad-autobright 与 gsd 抢同一个背光节点，实测两边互相覆盖、亮度来回跳，
	# 所以这里主动把它关掉 —— 老镜像里是 enabled 的，光改打包脚本救不回来。
	if systemctl is-enabled --quiet matepad-autobright.service 2>/dev/null; then
		systemctl disable --now matepad-autobright >/dev/null 2>&1
		fixd '已停用自研自动亮度（改由 GNOME 电源面板控制）'
	fi

	if have busctl && busctl --system status net.hadess.SensorProxy >/dev/null 2>&1; then
		ok 'SensorProxy 在线'
	else
		# 刚重启 sensord 时总线名注册需要一点时间。
		sleep 2
		if have busctl && busctl --system status net.hadess.SensorProxy >/dev/null 2>&1; then
			fixd 'SensorProxy 已上线'
		else
			bad 'SensorProxy 不在总线上 —— 自动旋转/亮度都用不了'
		fi
	fi
}

# ---------------------------------------------------------------- perf
stage_perf() {
	head_ '性能与电源模式'
	if [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]; then
		ok "cpufreq 在线（governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)）"
	else
		# qcom-cpufreq-hw 依赖 OSM L3 互连提供者，缺了会永久延迟探测。
		if need_mod icc_osm_l3 2>/dev/null || need_mod icc-osm-l3 2>/dev/null; then
			sleep 1
		fi
		if [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]; then
			fixd 'cpufreq 已出现'
		else
			bad '没有 cpufreq —— 需要内核带 icc-osm-l3，脚本层面修不了'
		fi
	fi

	svc_up power-profiles-daemon '电源模式服务'
	if have powerprofilesctl; then
		drv=$(powerprofilesctl 2>/dev/null | sed -n 's/.*CpuDriver:[[:space:]]*//p' | sort -u | tr -d ' \n')
		case "$drv" in
		*placeholder*)
			# 有 matepad-ppd-qcom 就装上，没有就只能报告。
			if have matepad-ppd-qcom; then
				if do_ matepad-ppd-qcom; then fixd 'ppd 已切到 qcom 驱动'
				else bad 'ppd 驱动替换失败'; fi
			else
				bad 'ppd 只有 placeholder（切档不改硬件）—— 需要 matepad-ppd-qcom'
			fi ;;
		qcom) ok 'ppd 使用 qcom 驱动' ;;
		'') bad 'powerprofilesctl 没有输出' ;;
		*) ok "ppd CpuDriver: $drv" ;;
		esac
	fi
}

# ---------------------------------------------------------------- ui
# 会话层的东西都需要切到会话用户：root 用 EXTERNAL 认证会被用户总线拒掉。
sess_user() { stat -c %U /run/user/1000 2>/dev/null; }

stage_ui() {
	head_ '桌面会话'
	ps_conf=/etc/systemd/user/plasma-plasmashell.service.d/10-matepad-session.conf
	if [ -f "$ps_conf" ]; then
		ok 'plasmashell 启动加固已安装'
	else
		if [ "$DRY" -eq 1 ]; then
			printf '        [dry] 写入 %s\n' "$ps_conf"
			fixd 'plasmashell 启动加固（会写入 drop-in）'
		else
			do_ install -d /etc/systemd/user/plasma-plasmashell.service.d
			if cat >"$ps_conf" <<'EOF'
# 由 dby-repair 写入：plasmashell 在 kactivitymanagerd 就绪前启动会
# "Aborting shell load" 直接退出，桌面只剩壁纸。
[Service]
ExecStartPre=/usr/local/libexec/matepad-wait-activity-manager
EOF
			then fixd 'plasmashell 启动加固已写入'
			else bad "写不进 $ps_conf"; fi
		fi
	fi
	if [ -x /usr/local/libexec/matepad-wait-activity-manager ]; then
		ok '等待脚本存在'
	else
		bad '缺 /usr/local/libexec/matepad-wait-activity-manager —— 加固会失败'
	fi

	# 色温 OSD 静音补丁会被 dpkg 升级覆盖回去，每次都要确认。
	if [ -x /usr/local/libexec/matepad-osd-mute ]; then
		osd=/usr/share/plasma/look-and-feel/org.kde.breeze.desktop/contents/osd
		hits=0
		for f in "$osd/OsdItem.qml" "$osd/Osd.qml"; do
			[ -f "$f" ] && grep -q 'LOA-MUTE-BEGIN' "$f" && hits=$((hits+1))
		done
		if [ "$hits" -eq 2 ]; then
			ok '色温预览 OSD 已静音'
		else
			if do_ /usr/local/libexec/matepad-osd-mute; then
				fixd 'OSD 静音补丁已重新打上（需要重启 plasmashell 才生效）'
				u=$(sess_user)
				[ -n "$u" ] && do_ runuser -u "$u" -- env XDG_RUNTIME_DIR=/run/user/1000 \
					systemctl --user restart plasma-plasmashell
			else
				bad 'OSD 静音补丁打不上'
			fi
		fi
	fi

	svc_up matepad-cctd '环境色温服务'

	# 平板设置后端是用户级单元，系统级 systemctl 看不到它。
	if [ -S /run/user/1000/bus ]; then
		u=$(sess_user)
		if [ -n "$u" ]; then
			if runuser -u "$u" -- env XDG_RUNTIME_DIR=/run/user/1000 \
				systemctl --user is-active --quiet loa-tabletd 2>/dev/null; then
				ok '平板设置后端（loa-tabletd）运行中'
			else
				do_ runuser -u "$u" -- env XDG_RUNTIME_DIR=/run/user/1000 \
					systemctl --user enable --now loa-tabletd
				if runuser -u "$u" -- env XDG_RUNTIME_DIR=/run/user/1000 \
					systemctl --user is-active --quiet loa-tabletd 2>/dev/null; then
					fixd '平板设置后端已启动'
				else
					bad 'loa-tabletd 起不来 —— systemctl --user status loa-tabletd'
				fi
			fi
		fi
	else
		skip '平板设置后端（当前没有图形会话）'
	fi

	svc_up matepad-volkeys '按键转发'
	svc_up matepad-typing-watch '磁吸键盘守护'
	# 这个是 suspend.target 的钩子（唤醒后重排托盘），不是开机服务。
	# 用 svc_up 去 start 它，等于在开机时白重排一次面板；而且它是 oneshot，
	# 执行完就是 inactive，还会被误判成「起不来」。只确认它挂在休眠流程上。
	if systemctl is-enabled --quiet matepad-tray-relayout.service 2>/dev/null; then
		ok '唤醒后托盘重排已挂到 suspend 流程'
	else
		warn 'matepad-tray-relayout 未启用 —— 唤醒后系统托盘可能错位'
	fi
	svc_up matepad-dp-recover '外接屏恢复'
}

# ---------------------------------------------------------------- time
stage_time() {
	head_ '时钟'
	svc_up matepad-hwclock '关机时间记录'
	# RTC 被 PMIC 的 SDAM 存着，设备树缺 nvmem-cells 时内核会拒绝写入。
	epoch=$(cat /sys/class/rtc/rtc0/since_epoch 2>/dev/null)
	if [ -n "${epoch:-}" ] && [ "$epoch" -gt 1577836800 ] 2>/dev/null; then
		ok "RTC 正常（$(date -d "@$epoch" '+%F %H:%M' 2>/dev/null) UTC）"
	else
		bad 'RTC 停在 1970 —— 设备树 rtc@6000 缺 nvmem-cells，脚本修不了'
	fi
	if have timedatectl; then
		if timedatectl show -p NTP --value 2>/dev/null | grep -q yes; then
			ok 'NTP 同步已开'
		else
			if do_ timedatectl set-ntp true; then fixd 'NTP 同步已打开'
			else bad '打不开 NTP 同步'; fi
		fi
	fi
}

# ---------------------------------------------------------------- misc
stage_misc() {
	head_ '其它'
	# 震动马达没有模块就没有，有模块就加载——设备树里节点本来就在。
	if grep -q 'gpio-vibrator' /proc/bus/input/devices 2>/dev/null; then
		ok '震动马达已注册'
	elif need_mod gpio_vibra || need_mod gpio-vibrator; then
		sleep 1
		if grep -q 'gpio-vibrator' /proc/bus/input/devices 2>/dev/null; then
			fixd '震动马达已加载'
		else
			bad 'gpio_vibra 加载了但设备没注册'
		fi
	else
		bad '没有震动马达驱动'
	fi

	# SD 卡不支持 SMART，smartd 每次开机都会 failed，纯噪音。
	if [ -f /etc/systemd/system/smartd.service ] || [ -f /lib/systemd/system/smartd.service ]; then
		if systemctl is-enabled --quiet smartd 2>/dev/null; then
			if do_ systemctl mask smartd; then fixd 'smartd 已屏蔽（SD 卡不支持 SMART）'
			else bad 'smartd 屏蔽失败'; fi
		else
			ok 'smartd 已屏蔽'
		fi
	fi

	# 早期方案留下的 powerkeyd 会和 matepad-volkeys 抢输入设备。
	if [ -x /usr/local/sbin/dby-powerkeyd ]; then
		if do_ systemctl disable --now dby-powerkeyd 2>/dev/null; then
			fixd 'dby-powerkeyd 已停用（避免抢 EVIOCGRAB）'
		else
			bad 'dby-powerkeyd 还在，会抢输入设备'
		fi
	fi
}

# ---------------------------------------------------------------- linux
# 这一节跟平板硬件无关，是「Linux 作为通用电脑要能用」的部分。
# 用户点名的 docker 就在这里。
stage_linux() {
	head_ '通用能力'

	# --- 容器 ---
	if have docker; then
		svc_up docker 'docker 守护'
		if svc_active docker; then
			if timeout 20 docker info >/dev/null 2>&1; then
				ok 'docker 守护可用（docker info 成功）'
				# 真跑一个容器才说明 cgroup/overlay/网络三层都通。
				# 用 --network none 避免依赖外部网络。
				img=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null |
					grep -v '<none>' | head -1)
				if [ -n "$img" ]; then
					if timeout 40 docker run --rm --network none "$img" true >/dev/null 2>&1 ||
					   timeout 40 docker run --rm --network none "$img" /bin/true >/dev/null 2>&1; then
						ok "容器可运行（$img）"
					else
						bad "容器启动失败（$img）—— 查 docker info 的 Storage/Cgroup 段"
					fi
				else
					skip '容器运行测试（本地没有镜像，无法离线验证）'
				fi
			else
				# 常见根因：存储驱动不支持 overlay2、iptables 后端缺失、cgroup 只挂了一半。
				if ! grep -q '^overlay$' /proc/filesystems 2>/dev/null &&
				   ! grep -qw overlay /proc/filesystems 2>/dev/null; then
					bad 'docker 起不来：内核没有 overlay 文件系统'
				elif [ ! -d /run/docker ] && ! svc_active docker; then
					bad 'docker 守护没起来'
				else
					bad "docker info 失败：$(timeout 20 docker info 2>&1 | grep -iE 'error|cannot|failed' | head -1)"
				fi
			fi
		else
			bad 'docker 没在运行'
		fi
	else
		skip 'docker（未安装）'
	fi

	# --- swap ---
	if [ -n "$(swapon --show 2>/dev/null)" ]; then
		ok "swap 已启用（$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | head -1 | tr -s ' ')）"
	elif [ -f /swapfile ]; then
		if do_ swapon /swapfile; then fixd 'swapfile 已启用'
		else bad '/swapfile 存在但 swapon 失败'; fi
	else
		# 8 GB 内存 + 桌面 + 浏览器，没有 swap 会在内存压力下直接 OOM 杀进程。
		skip 'swap（无 swapfile；需要时 dby-repair --with-swap 建一个）'
	fi

	# --- TRIM ---
	# SD 卡/UFS 都需要定期 discard，否则写入放大明显。
	if [ -f /lib/systemd/system/fstrim.timer ] || [ -f /usr/lib/systemd/system/fstrim.timer ]; then
		if systemctl is-enabled --quiet fstrim.timer 2>/dev/null; then
			ok 'fstrim.timer 已启用'
		else
			if do_ systemctl enable --now fstrim.timer; then fixd 'fstrim.timer 已启用'
			else bad 'fstrim.timer 启用失败'; fi
		fi
	fi

	# --- 内核参数 ---
	# vm.max_map_count 太小会让 Chromium 系浏览器和部分容器直接崩。
	mmc=$(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)
	if [ "${mmc:-0}" -lt 262144 ]; then
		if do_ sysctl -w vm.max_map_count=262144; then
			fixd "vm.max_map_count $mmc → 262144"
			if [ "$DRY" -eq 0 ] && ! grep -qs 'vm.max_map_count' /etc/sysctl.d/99-dby.conf; then
				echo 'vm.max_map_count = 262144' >>/etc/sysctl.d/99-dby.conf
			fi
		else
			bad 'vm.max_map_count 调不上去'
		fi
	else
		ok "vm.max_map_count = $mmc"
	fi

	# 内核对 zram 的支持决定能不能在低内存时顶住。
	if have zramctl && [ -e /dev/zram0 ] || modprobe zram 2>/dev/null; then
		skip 'zram（可选项，未配置）'
	fi

	# --- DNS ---
	if [ -s /etc/resolv.conf ] && ! grep -qE '^nameserver [0-9]' /etc/resolv.conf; then
		if do_ systemctl enable --now systemd-resolved && do_ ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf; then
			fixd '/etc/resolv.conf 没有任何 nameserver，已接到 resolved'
		else
			bad '/etc/resolv.conf 无 nameserver'
		fi
	else
		skip 'DNS 配置'
	fi
}

# ---------------------------------------------------------------- 主流程
if [ "$DRY" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
	echo "需要 root：sudo $0" >&2
	exit 1
fi

printf 'dby-repair —— %s\n' "$(date '+%F %T')"
printf 'kernel %s' "$(uname -r)"
[ "$DRY" -eq 1 ] && printf '  ** DRY RUN，不会改动任何东西 **'
printf '\n'

wanted=" $STAGES "
[ -n "$ONLY" ] && wanted=" $(printf '%s' "$ONLY" | tr ',' ' ') "

for s in $STAGES; do
	case "$wanted" in
	*" $s "*) "stage_$s" ;;
	esac
done

echo
printf '结果：%d 项本来就正常，%d 项已修复，%d 项跳过，%d 项失败\n' \
	"$N_OK" "$N_FIX" "$N_SKIP" "$N_FAIL"
if [ -n "$FAILED_LIST" ]; then
	printf '\n需要人工处理的：%s\n' "$FAILED_LIST"
	printf '\n完整日志：%s\n' "$LOG"
fi

# 记一笔「这台机器已经收敛过」。selfcheck 靠这个文件判断首次修复有没有跑，
# 而不是看 timer 是否启用——定时器是可选的开机自愈，不是装机的必要动作。
if [ "$N_FAIL" -eq 0 ] && [ "$DRY" -eq 0 ]; then
	mkdir -p /var/lib/dby 2>/dev/null
	printf '%s  kernel=%s  %d ok / %d fixed / %d skipped\n' \
		"$(date '+%F %T')" "$(uname -r)" "$N_OK" "$N_FIX" "$N_SKIP" \
		>/var/lib/dby/repaired-once 2>/dev/null
fi

if [ "$RUN_FULL" -eq 1 ] && have dby-selfcheck; then
	echo
	echo '=== 复验：dby-selfcheck --full ==='
	dby-selfcheck --full
	exit $?
fi

[ "$N_FAIL" -eq 0 ] || exit 1
exit 0
