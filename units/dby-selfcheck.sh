#!/bin/sh
# dby-selfcheck —— 一条命令看这块板现在哪些功能是好的。
#
# 用法：
#   dby-selfcheck           只检查状态，不打开麦克风/摄像头/扬声器
#   dby-selfcheck --full    额外跑「功能回环」：真录 1 秒、真抓一帧、
#                           真写一次闪光灯寄存器
#   dby-selfcheck --full --sound
#                           再额外打开播放流（写的是全零静音，功放仍会通电）。
#                           深夜、会议、图书馆里不要加这个开关。
#
# 设计原则：
#   1. 每一项都给出「怎么算好」的判定，而不是把 sysfs 原样吐出来；
#   2. 默认路径只读，不改任何状态，可以在任何时候跑；
#   3. 会占用设备的验证一律放进 --full —— 因为「节点在」不等于「功能好」：
#      声卡注册着也可能一开流就 -EINVAL，subdev 全绑定也可能一帧都抓不到；
#   4. 唯一会让外界听见声音（通电功放）的检查必须显式授权，默认不跑。
set -u
FULL=0
SOUND=0
for a in "$@"; do
	case "$a" in
	--full) FULL=1 ;;
	--sound) SOUND=1 ;;
	esac
done
# --sound 单独给没意义，隐含 --full。
[ "$SOUND" -eq 1 ] && FULL=1

PASS=0
FAIL=0
WARN=0
TRIPLET=${DBY_TRIPLET:-aarch64-linux-gnu}

ok()   { PASS=$((PASS+1)); printf '  [ OK ] %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$1"; }
warn() { WARN=$((WARN+1)); printf '  [WARN] %s\n' "$1"; }

# 以「桌面用户」的身份跑一条命令（会话总线 / PipeWire / KWin 都在那个身份下）。
# 两种跑法都要能用：
#   · root：直接连 unix:path=/run/user/1000/bus 会被用户总线的 EXTERNAL 认证
#     拒掉（root 不是会话用户），看起来就是「服务不在线」→ 必须 runuser 切过去。
#   · 桌面用户：runuser 需要 root，一跑就失败，于是同一条判据变成假 WARN
#     （2026-11-26 实测：以 w09 跑，平板设置后端与 KWin 两项全假红，而两者都好好活着）。
# 所以按「当前 uid 是不是桌面用户」选路径，不要假定自己是 root。
sess_as() {
	_su=$(stat -c %U /run/user/1000 2>/dev/null)
	[ -n "$_su" ] || return 1
	if [ "$(id -un 2>/dev/null)" = "$_su" ]; then
		XDG_RUNTIME_DIR=/run/user/1000 \
			DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "$@"
	else
		runuser -u "$_su" -- env XDG_RUNTIME_DIR=/run/user/1000 \
			DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "$@"
	fi
}
sess_busctl() { sess_as busctl --user "$@"; }

echo "DBY-W09 self-check —— $(date '+%F %T')"
echo "kernel $(uname -r)"
echo

# ---------- 触摸 ----------
printf '%s\n' "== 触摸 =="
if grep -qi 'nt36523\|novatek' /proc/bus/input/devices 2>/dev/null; then
	ok "触屏驱动已绑定 ($(grep -i -A2 'nt36523\|novatek' /proc/bus/input/devices | grep -m1 '^N:' | sed 's/.*Name=//'))"
else
	bad "找不到触摸 input 设备 —— 检查 /lib/modules/$(uname -r)/extra 下的 .ko 是否与当前内核匹配"
fi

# 笔桥的 uinput 触摸屏有没有真的被合成器接上。
# 这一条单独立出来，是因为它坏起来的症状极具误导性：面板在扫、驱动在出帧、
# 桥在发事件、libinput 也收得到 —— 逐层查全部正常，只有界面零反应，很容易
# 一路怀疑到驱动和 GTK 上去（2026-11-30 就这么白查了两小时）。
# 判据只有一个：gnome-shell 打开的那个 eventN 的 fd，其 inode 必须等于该节点
# 当前的 inode。对不上（或压根没打开）= 合成器还握着已被销毁的旧设备。
_penevent=$(for _d in /sys/class/input/event*/device/name; do
	[ "$(cat "$_d" 2>/dev/null)" = "DBY-W09 Touchscreen" ] &&
		basename "$(dirname "$(dirname "$_d")")"
done | head -1)
if [ -z "$_penevent" ]; then
	warn "笔桥的 uinput 触摸屏（DBY-W09 Touchscreen）不存在 —— matepad-pen 没起来？
	  手触走真实面板不受影响，但笔的坐标换算与压力桥没了"
elif ! systemctl is-active --quiet matepad-pen 2>/dev/null; then
	bad "matepad-pen 没在跑，它的 uinput 触摸屏却还在 —— 状态不一致，重启该服务"
else
	_gs=$(pgrep -x gnome-shell 2>/dev/null | head -1)
	if [ -z "$_gs" ]; then
		ok "笔桥触摸屏 $_penevent 存在（当前没有图形会话，无需接管）"
	else
		_cur=$(stat -c %i "/dev/input/$_penevent" 2>/dev/null)
		_held=""
		for _f in /proc/"$_gs"/fd/*; do
			case "$(readlink "$_f" 2>/dev/null)" in
			*"/dev/input/$_penevent"*)
				_held=$(stat -L -c %i "$_f" 2>/dev/null)
				break
				;;
			esac
		done
		if [ -z "$_held" ]; then
			bad "合成器根本没打开笔桥的触摸屏（$_penevent，inode $_cur）—— 手触会完全没反应
	  修：/usr/local/sbin/matepad-pen-rescan  （或 systemctl restart matepad-pen）"
		elif [ "$_held" != "$_cur" ]; then
			bad "合成器握着已销毁的旧触摸屏（fd inode $_held ≠ 当前 $_cur）—— 手触会完全没反应
	  修：/usr/local/sbin/matepad-pen-rescan  （或 systemctl restart matepad-pen）"
		else
			ok "合成器已接管笔桥触摸屏（$_penevent，inode $_cur）"
		fi
	fi
fi

# 模块参数是否真的落实。
# 判据不是「sysfs 里是不是这几个数」——那样改一次参数就得改一次自检。
# 判据是「modprobe.d 里写的每一项在 sysfs 上都对得上」：改配置不用动脚本，
# 而配置没生效（模块从别的路径加载、拼写错、模块被内建）会立刻暴露。
# 这里最容易出的事是 novatek_n9z 成为内建：那 /etc/modprobe.d 彻底失效，
# 参数永远回驱动默认值，而 lsmod 里看不到它 —— 只有这一项能查出来。
NVCONF=/etc/modprobe.d/novatek-n9z.conf
if [ -r "$NVCONF" ]; then
	nv_line=$(grep -E '^[[:space:]]*options[[:space:]]+novatek_n9z([[:space:]]|$)' "$NVCONF" | head -1)
	if [ -z "$nv_line" ]; then
		warn "novatek-n9z.conf 没有 options 行 —— 触摸参数全靠驱动默认值"
	elif [ ! -d /sys/module/novatek_n9z ]; then
		bad "novatek_n9z 未作为模块加载 —— modprobe.d 里的参数全部丢失"
	else
		nv_bad=0; nv_n=0; nv_msg=""
		for kv in ${nv_line#*novatek_n9z}; do
			case "$kv" in *=*) ;; *) continue ;; esac
			k=${kv%%=*}; v=${kv#*=}
			f=/sys/module/novatek_n9z/parameters/$k
			if [ ! -e "$f" ]; then
				nv_msg="$nv_msg
	  · $k 在驱动里不存在（拼写错？）"
				nv_bad=$((nv_bad+1)); continue
			fi
			nv_n=$((nv_n+1))
			got=$(cat "$f" 2>/dev/null)
			[ "$got" = "$v" ] || {
				nv_msg="$nv_msg
	  · $k=$got，配置要求 $v"
				nv_bad=$((nv_bad+1))
			}
		done
		if [ "$nv_bad" -eq 0 ]; then
			ok "触摸/笔参数已落实（$nv_n 项与 modprobe.d 一致）"
		else
			bad "模块参数没生效，重启后仍会用错的档位：$nv_msg"
		fi
	fi
else
	warn "缺 /etc/modprobe.d/novatek-n9z.conf —— 重启后 threshold/palm_area 回默认值"
fi

# ---------- 电源 ----------
printf '\n%s\n' "== 电源 =="
for n in dby-fg dby-chg; do
	if [ -d "/sys/class/power_supply/$n" ]; then
		ok "$n 在线"
	else
		bad "$n 缺失 —— 充电驱动没起来，PMIC 看门狗约 128 秒后会断电"
	fi
done
if [ -r /sys/class/power_supply/dby-fg/capacity ]; then
	printf '         电量 %s%%  电压 %s uV\n' \
		"$(cat /sys/class/power_supply/dby-fg/capacity)" \
		"$(cat /sys/class/power_supply/dby-fg/voltage_now 2>/dev/null || echo '?')"
fi
# 充电上限：内核有 limit_pct 参数才算这个内核支持；再看用户设的值。
cl=""
for p in /sys/module/dby_chg/parameters/limit_pct \
         /sys/module/dby-chg/parameters/limit_pct; do
	[ -r "$p" ] && cl=$p && break
done
if [ -n "$cl" ]; then
	lpv=$(cat "$cl" 2>/dev/null)
	if [ "$lpv" = "100" ]; then
		ok "充电上限：不限制（充满为止）"
	else
		ok "充电上限：${lpv}%（掉到 $((lpv - 3))% 再补）"
	fi
else
	warn "内核没有 charge limit_pct 参数 —— 仍是旧内核，充电上限用不了"
fi
# 设置页要改上限得走系统总线；守护进程没起来时界面会把整组灰掉，
# 所以这里单独报一条，别让人对着一片灰色猜原因。
if [ -n "$cl" ]; then
	if systemctl is-active --quiet matepad-charged.service 2>/dev/null; then
		ok "matepad-charged 运行中（平板设置里可改充电上限）"
	else
		warn "matepad-charged 没在跑 —— 平板设置里的充电上限会显示不可用"
	fi
fi

# ---------- 音频 ----------
printf '\n%s\n' "== 音频 =="
if [ -r /proc/asound/card0/id ]; then
	ok "声卡 card0 = $(cat /proc/asound/card0/id)"
	# DPCM 后端路由：**不能**再判 mixer switch 是否常开。
	# 2026-11-26 新镜像走 PipeWire + UCM，DAPM 在开流时按需把 switch 打开、
	# 空闲时关掉（实测空闲 `Mono: Playback [off]` 是完全正常的）。老判据在这里
	# 会稳定报两条假 FAIL —— 而用户看到的「没声音」另有原因（见 preflight
	# audio.pcmpath / audio.ch2），被假 FAIL 引开只会白跑一趟。
	# 真空闲态能看的东西：UCM 有没有 profile、PipeWire 那头有没有 sink/source。
	_uprof=""
	if [ -n "$(ls /usr/share/alsa/ucm2/conf.d/*/"$(cat /proc/asound/card0/id 2>/dev/null)".conf 2>/dev/null)" ] \
	   || [ -n "$(ls /usr/share/alsa/ucm2/conf.d/*/DBY-W09.conf 2>/dev/null)" ]; then
		_uprof=1
	fi
	if [ -n "$_uprof" ]; then
		ok "声卡有 UCM profile（路由由 UCM 在开流时按需建立）"
	else
		bad "声卡没有匹配的 UCM profile —— 只剩 Dummy Output，任何播放都是静音"
	fi
	# UCM 里最要命的一处是 PCM 号：本内核**回放 = PCM 1、采集 = PCM 0**。
	# 写反了的表现是「声卡正常、开流成功、就是没声音/没麦克」，全程零报错
	# ——2026-11-27 定案前踩过一次，只查 profile 在不在会完全漏掉。
	_hifi=$(ls /usr/share/alsa/ucm2/conf.d/*/DBY-W09-HiFi.conf 2>/dev/null | head -1)
	if [ -n "$_hifi" ]; then
		_pb=$(sed -n 's/.*PlaybackPCM *"hw:[^,]*,\([0-9][0-9]*\)".*/\1/p' "$_hifi" | head -1)
		_cp=$(sed -n 's/.*CapturePCM *"hw:[^,]*,\([0-9][0-9]*\)".*/\1/p' "$_hifi" | head -1)
		if [ "$_pb" = "1" ] && [ "$_cp" = "0" ]; then
			ok "UCM 的 PCM 方向正确（回放 hw:0,1 / 采集 hw:0,0）"
		else
			bad "UCM 的 PCM 号不对（回放=${_pb:-?} 采集=${_cp:-?}，本内核应为 1/0）
	 写反时开流不报错，只是没声音或没麦克"
		fi
	else
		warn "找不到 DBY-W09-HiFi.conf —— 声音只能落在 Dummy 上"
	fi
	_sink=""; _src=""
	if command -v wpctl >/dev/null 2>&1; then
		# root 下 wpctl 连不到用户的 PipeWire（没有 XDG_RUNTIME_DIR），必须切身份，
		# 否则「没有 sink」这条会稳定误报。
		_ws=$(sess_as wpctl status 2>/dev/null)
		printf '%s' "$_ws" | sed -n '/Sinks:/,/Sources:/p' | grep -q '\*' && _sink=1
		printf '%s' "$_ws" | sed -n '/Sources:/,/Streams:/p' | grep -q '\*' && _src=1
	fi
	if [ -n "$_sink" ]; then
		ok "PipeWire 有输出 sink（外放/耳机可选）"
	else
		warn "PipeWire 没有可用 sink —— 没有登录会话时正常；会话里也没有就是没声音"
	fi
	if [ -n "$_src" ]; then
		ok "PipeWire 有输入 source（麦克风可用）"
	else
		warn "PipeWire 没有可用 source"
	fi
	# mixer switch 的真实值只作展示：它在空闲时关着不代表坏。
	_sw=$(amixer -c 0 sget "PRIMARY_TDM_RX_0 Audio Mixer MultiMedia2" 2>/dev/null |
		grep -o '\[o[nf]*\]' | head -1)
	printf '         播放后端 mixer 当前 %s（空闲关、开流自动开，属正常）\n' "${_sw:-?}"
	# 最容易漏的一项：DEC0 指向 MSM_DMIC 时链路静默失效
	dec=$(amixer -c 0 sget "TX DEC0 MUX" 2>/dev/null | awk -F"'" '/Item0/{print $2}')
	if [ "$dec" = "SWR_MIC" ]; then
		ok "TX DEC0 MUX = SWR_MIC"
	else
		bad "TX DEC0 MUX = ${dec:-?}（应为 SWR_MIC，否则麦克风录到空流）"
	fi
else
	bad "没有声卡 —— ADSP 没起来？检查 dby-rproc-start adsp"
fi
# `default` 是 ALSA 的别名，靠 libasound2-plugins 里的 pulse 插件解析。
# 没装这个包时 PipeWire 客户端照旧出声，但任何直接走 ALSA 的程序
# （老播放器、wine、部分游戏、arecord 示例）都会 open error，而且报的
# 是 "Invalid argument"，看着像硬件坏了。2026-11-25 实测本机就没装。
if ! dpkg-query -W -f='${Status}' libasound2-plugins 2>/dev/null | grep -q 'install ok installed'; then
	warn "没装 libasound2-plugins —— ALSA 的 \`default\` 设备打不开（PipeWire 客户端不受影响）"
fi

# ---------- 无线 ----------
printf '\n%s\n' "== 无线 =="
if [ -d /sys/class/ieee80211 ] && [ -n "$(ls -A /sys/class/ieee80211 2>/dev/null)" ]; then
	phy=$(ls /sys/class/ieee80211 | head -1)
	ok "WiFi $phy 已注册"
	if [ -n "$(ls /sys/class/net | grep -E '^wlp|^wlan' 2>/dev/null)" ]; then
		ok "无线接口 $(ls /sys/class/net | grep -E '^wlp|^wlan' | head -1) 存在"
	else
		warn "有 phy 但没有 netdev"
	fi
else
	bad "WiFi 无 phy —— 检查 ath11k 固件与 dby-pci-rebind"
fi

# 判据只看 hciconfig，不依赖 dmesg：
#   btmgmt 在无 TTY 环境下既不输出也不退出，套 timeout 也杀不住（rc=124、
#   输出文件为空），会让自检永远假失败；
#   /sys/class/bluetooth/hci0/ 在本内核里是空目录，没有 address/features；
#   dmesg 里的 'QCA setup on UART is completed' 是最硬的证据，但环形缓冲区
#   会把它滚掉 —— 系统跑上几十分钟后这条日志就没了，拿它当必要条件会让
#   一个完全正常的控制器被判失败（实测踩过）。
#   真正稳定的判据是地址的 OUI：固件没下载时芯片报 00:00:00:00:xx:xx
#   （OUI 00:00:00 是保留段），而 DTS 里 local-bd-address 设的 02:00:00
#   属于本地管理地址段，一眼能分开。
if [ -e /sys/class/bluetooth/hci0 ]; then
	btinfo=$(hciconfig hci0 2>/dev/null)
	btaddr=$(printf '%s\n' "$btinfo" | sed -n 's/.*BD Address: \([0-9A-Fa-f:]*\).*/\1/p' | head -1)
	case "$btaddr" in
	'')
		bad "蓝牙 hci0 无地址 —— hci_uart_qca 没绑上或固件缺失"
		;;
	00:00:00:*)
		bad "蓝牙固件未加载（${btaddr} 是芯片 ROM 默认地址）—— 跑 dby-bt-rebind --force"
		;;
	*)
		if printf '%s' "$btinfo" | grep -q 'UP RUNNING'; then
			ok "蓝牙控制器 $btaddr (UP RUNNING)"
		else
			ok "蓝牙控制器 $btaddr"
			warn "hci0 未 UP —— bluetoothd 还没 power on，或 rfkill 关了"
		fi
		;;
	esac
else
	bad "没有 hci0 —— hci_uart_qca 没绑到串口"
fi

# ---------- 协处理器 ----------
printf '\n%s\n' "== 协处理器 =="
for d in /sys/class/remoteproc/remoteproc*; do
	[ -e "$d/name" ] || continue
	n=$(cat "$d/name")
	s=$(cat "$d/state" 2>/dev/null)
	if [ "$s" = "running" ]; then
		ok "$n: running"
	else
		case "$n" in
		adsp|slpi) bad "$n: $s" ;;
		*) warn "$n: $s" ;;
		esac
	fi
done

if [ -e /dev/fastrpc-sdsp ]; then
	ok "/dev/fastrpc-sdsp 存在（传感器通道可用）"
else
	warn "/dev/fastrpc-sdsp 不存在 —— SLPI 没起或 fastrpc 未就绪"
fi

# ---------- 手写笔 ----------
printf '\n%s\n' "== 手写笔 =="
if systemctl is-active --quiet matepad-pen.service 2>/dev/null; then
	ok "matepad-pen.service 运行中（坐标 + 压力合成 + 掌拒）"
else
	warn "matepad-pen.service 未运行 —— 笔只能悬停，压不下去"
fi
for n in "DBY-W09 M-Pencil" "DBY-W09 Touchscreen"; do
	if grep -qF "Name=\"$n\"" /proc/bus/input/devices 2>/dev/null; then
		ok "uinput 设备存在：$n"
	else
		warn "缺少 uinput 设备：$n"
	fi
done
# libinput 对 tablet 强制要求 X/Y 的物理分辨率，缺了会整块丢弃设备
if command -v libinput >/dev/null 2>&1; then
	if libinput list-devices 2>/dev/null | grep -A6 'DBY-W09 M-Pencil' |
		grep -q 'Capabilities:.*tablet'; then
		ok "libinput 识别为 tablet（合成器才会收事件）"
	else
		bad "libinput 没把 DBY-W09 M-Pencil 当 tablet —— 检查 ABS_X/Y 的 resolution"
	fi
fi
# 笔这条链路有三段，任何一段断了「点击」都静默失效，但前三项全绿：
#   ① BLE 链路（ACL 连上）
#   ② GATT 加密 + StartNotify（HOG 挂上，笔才肯发 0x55 压力报文）
#   ③ 笔桥从 HCI monitor 里解出压力 → BTN_TOUCH
# 只查 ① 会漏掉 ② —— 2026-11-25 实测：bluetoothctl 报 Connected=yes，
# 但链路每次在 Exchange MTU 之后发起 LE Start Encryption 就
# "Encryption Change: Connection Timeout"，5.2 s 一轮无限重连；
# 面板照样能看见笔尖（无源感应），笔桥 trace 却一行都没有 —— 于是
# 「能悬停、点不动」而自检全绿。判据改成「在场 × 连通 × 真有报文」。
PEN_PRESENT=""
penamp=$(cat /sys/module/novatek_n9z/parameters/pen_amp0 2>/dev/null || echo 0)
case "$penamp" in '' | *[!0-9]*) penamp=0 ;; esac
[ "$penamp" -gt 300 ] && PEN_PRESENT="屏幕上方（amp0=$penamp）"
if grep -q 'hall_pen: 1' /sys/bus/i2c/devices/3-002b/tx_status 2>/dev/null; then
	PEN_PRESENT="${PEN_PRESENT:-磁吸充电位}"
fi
# 笔的地址来源有两处：装机时记下的 /etc/matepad/pen-mac（老机制），以及
# bluetoothd 自己保存的配对表（新机制 —— BLE 笔就是普通 HOG 设备，配对信息
# 在 /var/lib/bluetooth 里，不需要我们另存一份）。只认前者会在新镜像上稳定
# 报「没有 pen-mac」的假 WARN，而实际上笔早就配好了。
PEN_MAC=""
if [ -r /etc/matepad/pen-mac ]; then
	PEN_MAC=$(tr -d '[:space:]' < /etc/matepad/pen-mac 2>/dev/null)
	# 这个文件是装机时写下的地址，换过笔、或这支笔重新配过对之后它就是旧的。
	# 拿着旧地址去 bluetoothctl info 永远查不到，自检就会报「笔在场但蓝牙没
	# 连上」——而笔其实连着、写字也正常（2026-11-30 实测：文件里是
	# XX:XX:XX:XX:XX:XX，配对表里是 XX:XX:XX:XX:XX:XX）。所以只认配对表里
	# 还在的那个地址，对不上就当作没记过，往下走配对表扫描。
	if [ -n "$PEN_MAC" ] &&
	   ! timeout 5 bluetoothctl devices 2>/dev/null | grep -qi "$PEN_MAC"; then
		PEN_MAC=""
	fi
fi
if [ -z "$PEN_MAC" ] && command -v bluetoothctl >/dev/null 2>&1; then
	# 笔在配对表里叫什么，各家固件不一样：M-Pencil / Stylus / HUAWEI ...
	PEN_MAC=$(timeout 8 bluetoothctl devices 2>/dev/null |
		grep -iE 'pencil|stylus' | head -1 | awk '{print $2}')
fi
if [ -n "$PEN_MAC" ] && timeout 5 bluetoothctl info "$PEN_MAC" 2>/dev/null | grep -q 'Connected: yes'; then
	PEN_LINK=1
else
	PEN_LINK=0
fi
# trace 只在收到 BLE 压力报文时写一行，所以它的 mtime 就是「链路真的在送数据」
PEN_DATA=0
if [ -r /dev/shm/pen-trace ]; then
	_mt=$(stat -c %Y /dev/shm/pen-trace 2>/dev/null || echo 0)
	[ $(($(date +%s) - _mt)) -lt 300 ] && PEN_DATA=1
fi
if [ "$PEN_LINK" -eq 1 ] && [ "$PEN_DATA" -eq 1 ]; then
	ok "蓝牙笔链路通（已连接，近 5 分钟内有压力报文）"
elif [ "$PEN_LINK" -eq 1 ]; then
	# trace 只在 BLE 报文到达时写一行：刚开机、笔一直磁吸没拿起来，就是「没记录」，
	# 不是「链路坏」。书写压力走触摸屏 ABS_PRESSURE（见本段末条），BLE 只补按键/电量，
	# 所以这里最多算「暂时无法验证」，不能判故障（2026-11-30 改，原来会误报）。
	ok "蓝牙笔已连接；开机后还没有笔报文（写两笔再看，书写压力走触摸屏不受影响）"
elif [ -n "$PEN_PRESENT" ]; then
	bad "笔在${PEN_PRESENT}，但蓝牙没连上 —— 现在点击屏幕不会有任何反应
	 查 \`btmon -w /tmp/x.snoop\` 看是否 Encryption Change 报 Connection Timeout（key 失效，需重配）"
elif [ -n "$PEN_MAC" ]; then
	ok "蓝牙笔未连接（笔不在场，属正常）"
else
	warn "配对表里找不到笔（也没有 /etc/matepad/pen-mac）—— 笔还没配过对，蓝牙侧不会有压力"
fi
if [ -r /dev/shm/pen-trace ]; then
	_mt=$(stat -c %Y /dev/shm/pen-trace 2>/dev/null || echo 0)
	_age=$(($(date +%s) - _mt))
	if [ "$_age" -gt 3600 ]; then
		# 笔闲置（磁吸在边框上）时本来就不发报文，光看时长判不出链路坏没坏。
		warn "笔桥已经 $((_age / 60)) 分钟没收到笔报文 —— 若这段时间一直在用笔，才是链路断了；闲置则正常"
	fi
fi
# 笔桥门限：判据是「读到的值和实现自洽」，不是「必须等于某个历史常数」。
# 2026-11-26 换到新笔桥后，tip 的量纲变了（旧 250/120 → 现 25，抬笔靠超时
# 而不是独立门限），继续硬编码老数字只会永久报一条 WARN，把真问题淹掉。
# 现在展示默认值 + 服务实际覆盖，只在明显不可能（<=0 或 >=满量程）时才报警。
PENPY=/usr/local/lib/matepad/matepad-pen.py
if [ -r "$PENPY" ]; then
	ptip=$(sed -n 's/.*"--tip", *type *= *int, *default *= *\([0-9]\+\).*/\1/p' "$PENPY" | head -1)
	pamp=$(sed -n 's/.*"--pen-amp", *type *= *int, *default *= *\([0-9]\+\).*/\1/p' "$PENPY" | head -1)
	# 服务如果显式传了参数，生效值以那边为准（systemctl show 比读文件准）
	pover=$(systemctl show matepad-pen -p ExecStart 2>/dev/null |
		sed -n 's/.*--tip[= ]\([0-9]\+\).*/\1/p')
	peff=${pover:-$ptip}
	case "${peff:-}" in
	'' | *[!0-9]*)
		warn "笔桥门限读不出来（默认=${ptip:-?} 覆盖=${pover:-无}）—— 笔可能点不动"
		;;
	*)
		if [ "$peff" -le 0 ] || [ "$peff" -ge 4000 ]; then
			warn "笔桥门限 tip=$peff 不合理（应远小于满量程 4095）—— 轻点会漏或一直判接触"
		else
			ok "笔桥门限 tip=$peff（默认 ${ptip:-?}${pover:+，服务覆盖}）amp=${pamp:-?}"
		fi
		;;
	esac
	# 句柄是第二个「点不动」根因：BLE 报文的句柄由内核动态分配
	# （实测见过 2/5/6/7/8/11/16/3840，不是固定 0x19）。旧实现拿 --handle 默认值
	# 做比较、不等就 continue，于是句柄一换就整包丢弃 —— 面板照样给坐标，
	# 表现就是「能移动、点不动」，而上面所有项全绿。
	if grep -q 'self\.handle *= *h[[:space:]]*$' "$PENPY" 2>/dev/null; then
		ok "笔桥句柄自适应（认报文不认句柄）"
	elif grep -q '!= *self\.handle' "$PENPY" 2>/dev/null; then
		bad "笔桥写死了报文句柄（--handle 默认 0x19）—— 内核分配的句柄不是 0x19 时整包丢弃
	 症状：笔能移动、点不动；换带句柄自适应的 matepad-pen.py"
	else
		warn "看不出笔桥怎么认句柄 —— 上手点一下确认"
	fi
else
	warn "找不到 $PENPY —— 笔桥脚本不在，笔只能用不了压力"
fi
# 「点不动」最隐蔽的那个根因不在笔、也不在驱动，而在 bluetoothd 的启动参数：
# 带 -P input 等于排除 input 插件 ⇒ BlueZ 不会暴露 HID 服务 0x1812 ⇒ 笔只推坐标
# 不推压力，日志里只有一行 `Excluding (cli) input`。
# 2026-11-27 实测：这个 override 是整盘重刷才炸的 —— 旧机的配对缓存里存着含
# 1812 的 GATT 表，清空 /var/lib/bluetooth 之后才暴露出来。
if systemctl show bluetooth.service -p ExecStart 2>/dev/null | grep -q -- '-P input'; then
	bad "bluetoothd 带了 -P input —— 不会暴露 HID 服务 0x1812，笔只送坐标、点不动
	 删掉 /etc/systemd/system/bluetooth.service.d/override.conf，再 systemctl restart bluetooth"
else
	ok "bluetoothd 未排除 input 插件（BLE 笔的 HID 报文能进来）"
fi
# HOG 到底挂没挂上，唯一的硬证据是 hidraw：bluetoothctl 的 `Connected: yes`
# 只说明 ACL 连着（2026-11-25/27 两次在这里误判过）。
_hp=""
for _h in /sys/class/hidraw/hidraw*; do
	[ -r "$_h/device/uevent" ] || continue
	grep -q 'HID_NAME=M-Pencil' "$_h/device/uevent" 2>/dev/null && _hp=$(basename "$_h")
done
if [ -n "$_hp" ]; then
	ok "hidraw 里有笔（$_hp = M-Pencil，HOG 已挂上）"
else
	# 压力**不一定**走蓝牙。2026-11-28 实测：input11「DBY-W09 M-Pencil」
	# 的 abs 位图是 0x1000003（X/Y/ABS_PRESSURE 都在），它是 Novatek 触摸屏
	# 的 stylus 通道；蓝牙 HOG 只负责按键和电量。所以「没有 hidraw」不等于
	# 「压力永远是 0」—— 判据要按真实数据通路来，不能按老假设。
	_press=0
	for _i in /sys/class/input/input*; do
		[ -r "$_i/name" ] || continue
		case "$(cat "$_i/name" 2>/dev/null)" in
		*M-Pencil*) ;;
		*) continue ;;
		esac
		_a=$(head -1 "$_i/capabilities/abs" 2>/dev/null | tr -d ' ')
		[ -n "$_a" ] || continue
		case "$_a" in *[!0-9a-fA-F]*) continue ;; esac
		# bit24 = ABS_PRESSURE
		if [ $(( (0x$_a >> 24) & 1 )) -eq 1 ]; then
			_press=1
			break
		fi
	done
	if [ "${PEN_LINK:-0}" -eq 1 ] && [ "$_press" -eq 1 ]; then
		ok "笔压力由触摸屏上报（ABS_PRESSURE 在位），蓝牙只走按键/电量；没有 hidraw 不影响书写"
	elif [ "${PEN_LINK:-0}" -eq 1 ]; then
		warn "蓝牙说笔连着，但既没有 hidraw 也没有触摸屏 ABS_PRESSURE —— 按键和压力都收不到"
	else
		ok "笔没连，没有 M-Pencil 节点（正常）"
	fi
fi

# 「手触整块点不动、而驱动/报文/合成器看着都正常」有一个专属于重启的根因：
# 笔桥每次启动都新建 uinput 触摸屏（新 eventN → 新 inode），mutter 不会自己
# 跟过去，仍旧握着已销毁的旧设备。修法不在驱动里，而是服务自己的
# ExecStartPost 调 matepad-pen-rescan 重放一次 udev add。
# 钩子掉了**不报错**，只在「重启过笔桥」之后表现成整屏没反应 —— 静态查一遍。
_prescan=/usr/local/sbin/matepad-pen-rescan
_pexec=$(systemctl show matepad-pen -p ExecStartPost --value 2>/dev/null)
if printf '%s' "$_pexec" | grep -q 'matepad-pen-rescan'; then
	if [ -x "$_prescan" ]; then
		ok "笔桥重启后会重放 udev add（合成器跟丢触摸屏时能自愈）"
	else
		warn "$_prescan 不在或不可执行 —— 重启笔桥后手触可能整块失效"
	fi
else
	warn "matepad-pen.service 没有 ExecStartPost=matepad-pen-rescan
	 症状：重启笔桥 / 调参之后手触完全没反应，而驱动与 trace 都正常
	 修：换成本仓库的 matepad-pen.service（e2e3b4d8 之后），
	     systemctl daemon-reload && systemctl restart matepad-pen"
fi

# ---------- CPU 调频 ----------
printf '\n%s\n' "== CPU 调频 =="
if [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]; then
	gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)
	mhz=$(( $(cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq) / 1000 ))
	ok "cpufreq 在线，governor=$gov，cpu0 最高 ${mhz} MHz"
	for c in 4 7; do
		[ -r "/sys/devices/system/cpu/cpu$c/cpufreq/cpuinfo_max_freq" ] || continue
		printf '         cpu%s 最高 %s MHz\n' "$c" \
			$(( $(cat "/sys/devices/system/cpu/cpu$c/cpufreq/cpuinfo_max_freq") / 1000 ))
	done
else
	bad "没有 cpufreq —— 先看 icc-osm-l3 是否加载：
	 lsmod | grep osm ；再 grep cpufreq /sys/kernel/debug/devices_deferred
	 qcom-cpufreq-hw 需要 OSM L3 互连提供者，缺了会一直延迟探测"
fi

# ---------- 电源模式 ----------
# 只看 ppd 报的 CpuDriver：placeholder 说明切档只改了字符串，没有任何硬件动作。
printf '\n%s\n' "== 电源模式 =="
if command -v powerprofilesctl >/dev/null 2>&1; then
	drv=$(powerprofilesctl 2>/dev/null | sed -n 's/.*CpuDriver:[[:space:]]*//p' | sort -u | tr '\n' ' ')
	case " $drv " in
	*" qcom "*)
		ok "ppd 用 qcom 驱动（CpuDriver: qcom，切档会改 governor 与 GPU devfreq）" ;;
	*" placeholder "*|" ")
		warn "ppd 只有 placeholder —— 切电源模式不产生硬件动作（跑 install.sh 的 3j 或 \
matepad-ppd-qcom）" ;;
	*)
		ok "ppd CpuDriver: $drv" ;;
	esac
else
	warn "没有 powerprofilesctl —— 装 power-profiles-daemon"
fi

# ---------- 延迟探测 / 未绑定驱动 ----------
# 这是发现「看着有驱动其实没起来」最有效的一处：cpufreq 当初就是靠它定位的。
printf '\n%s\n' "== 驱动绑定 =="
# 固件不齐是最阴的一类缺口：ath11k 缺了没 WiFi，qca 缺了蓝牙一掉电就再也
# 起不来（2026-11-27 实测：/lib/firmware/qca 整个目录不在 rootfs 里，开机那
# 一次靠 initramfs 里的副本成功，之后 hci0 一旦 DOWN 就报
# org.bluez.Error.Failed，而 hciconfig 只说 DOWN，看着像硬件问题）。
# dby-firmware.sh verify 是权威判据，这里直接调它，不另写一份清单。
if [ -x /usr/local/sbin/dby-firmware.sh ]; then
	if _fo=$(/usr/local/sbin/dby-firmware.sh verify 2>&1); then
		ok "厂商固件齐全（$(printf '%s\n' "$_fo" | tail -1)）"
	else
		bad "厂商固件有缺 —— 网卡/蓝牙/DSP 会在某个时刻静默失效：
$(printf '%s\n' "$_fo" | grep '缺' | head -6 | sed 's/^/         /')
	 装机时从目标机抽一次：dby-firmware.sh extract --dest /lib/firmware --linuxfw"
	fi
else
	warn "没有 dby-firmware.sh —— 无法校验厂商固件"
fi
if [ ! -r /sys/kernel/debug/devices_deferred ] && [ "$(id -u)" -eq 0 ] &&
	mountpoint -q /sys/kernel/debug 2>/dev/null; then
	:
elif [ ! -r /sys/kernel/debug/devices_deferred ] && [ "$(id -u)" -eq 0 ]; then
	# debugfs 默认可以不挂。这条本身不是故障，挂上再判就完了 —— 报 WARN 只会
	# 让人以为板子有问题（2026-11-26 实测就是这么被误导读了一轮）。
	mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
fi
if [ -r /sys/kernel/debug/devices_deferred ]; then
	def=$(cat /sys/kernel/debug/devices_deferred 2>/dev/null)
	if [ -z "$def" ]; then
		ok "没有延迟探测的设备"
	else
		warn "有设备卡在延迟探测（缺依赖）："
		printf '%s\n' "$def" | sed 's/^/         /'
	fi
else
	printf '         未挂 debugfs，跳过延迟探测检查（root 下会自动挂）\n'
fi
# 设备树里有节点但没驱动绑定的（排除容器节点）
if [ -d /sys/bus/platform/devices ]; then
	n=0
	for d in /sys/bus/platform/devices/*/; do
		[ -e "$d/of_node" ] || continue
		[ -e "$d/driver" ] && continue
		case "$(tr -d '\0' < "$d/of_node/compatible" 2>/dev/null)" in
		simple-bus*|simple-mfd*|syscon*|"") continue ;;
		esac
		n=$((n + 1))
	done
	[ "$n" -eq 0 ] && ok "平台设备全部已绑定驱动" ||
		printf '         未绑定 %d 个（GMU/timer 属正常，video-codec 属已知未解）\n' "$n"
fi
# 硬解要认准 venus 的**解码节点**，不能随便拿一个 /dev/videoN 交差。
# 这里原来写的是 `[ -e /dev/video0 ]`，而本机 video0 是 msm_vfe0_video0
# （摄像头取流节点）——摄像头好、venus 挂了，它照样判「硬解可用」，纯假阳性。
decnode=''; encnode=''
for v in /sys/class/video4linux/video*; do
	[ -r "$v/name" ] || continue
	case "$(cat "$v/name" 2>/dev/null)" in
	*venus*decoder*) decnode=/dev/$(basename "$v") ;;
	*venus*encoder*) encnode=/dev/$(basename "$v") ;;
	esac
done
if [ -n "$decnode" ]; then
	# 节点存在 ≠ 能开。venus 的固件没加载时 open() 直接 -ENODEV，
	# 而 sysfs 里的 video4linux 条目还在，光看名字会判成可用。
	if command -v v4l2-ctl >/dev/null 2>&1; then
		if timeout 8 v4l2-ctl -d "$decnode" --info >/dev/null 2>&1; then
			ok "视频硬解可用（$decnode = qcom-venus-decoder${encnode:+，$encnode 编码}）"
		else
			bad "$decnode 存在但打不开 —— venus 固件/时钟没起来（解码器实际不可用）"
		fi
	else
		ok "视频硬解可用（$decnode = qcom-venus-decoder${encnode:+，$encnode 编码}）"
	fi
else
	printf '        视频硬解不可用（没有 venus 解码节点，详见 PARITY.md）\n'
fi

# GPU 要两份固件，缺任何一份都不报错、只是静默退成 llvmpipe（软件渲染，
# 桌面拖窗口一卡一卡）。2026-11-27 之前只查了内核模块，没查这两份。
_gfw=""
for f in a650_sqe.fw a650_gmu.bin; do
	if [ ! -e "/lib/firmware/qcom/$f" ] && [ ! -e "/lib/firmware/qcom/$f.zst" ]; then
		_gfw="$_gfw $f"
	fi
done
if [ -z "$_gfw" ]; then
	ok "GPU 固件齐全（a650_sqe.fw + a650_gmu.bin）"
else
	bad "缺 GPU 固件：$_gfw —— 不报错，只是退成软件渲染"
fi
# 渲染器比固件更接近真相：固件在、固件没被加载时照样是 llvmpipe。
_rend=$(journalctl -b --no-pager 2>/dev/null | sed -n 's/.*OpenGL renderer string: *//p' |
	tail -1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
case "$_rend" in
'') printf '         没抓到 OpenGL renderer（本次开机的 journal 已滚，或还没起过图形会话）\n' ;;
*llvmpipe*|*softpipe*|*swrast*)
	bad "OpenGL 渲染器是 $_rend —— GPU 没接管，桌面全靠 CPU 画" ;;
*) ok "OpenGL 渲染器：$_rend（硬件渲染）" ;;
esac

# ---------- 震动 ----------
printf '\n%s\n' "== 震动 =="
if grep -q 'gpio-vibrator' /proc/bus/input/devices 2>/dev/null; then
	ok "gpio-vibrator 已注册（FF_RUMBLE）"
else
	warn "没有 gpio-vibrator —— 检查 gpio-vibra 模块；设备树里本来就有节点"
fi

# ---------- 传感器 ----------
# 注意：本机的传感器不走 IIO。加速度来自 matepad-sensord 直接读 SLPI，
# 环境光来自同一个 SEE 会话里的 vendor sensor "ambient_light"（SLA1073SC）。
# /sys/bus/iio 里只有 PMIC 的 ADC，别拿 IIO 设备数量判断传感器好坏。
printf '\n%s\n' "== 传感器 =="
if command -v busctl >/dev/null 2>&1 &&
	busctl --system status net.hadess.SensorProxy >/dev/null 2>&1; then
	pid=$(busctl --system status net.hadess.SensorProxy 2>/dev/null | sed -n 's/^PID=//p')
	ok "SensorProxy 在线（pid ${pid:-?}）"
	als=$(busctl --system get-property net.hadess.SensorProxy \
		/net/hadess/SensorProxy net.hadess.SensorProxy HasAmbientLight 2>/dev/null |
		awk '{print $2}')
	if [ "$als" = "false" ]; then
		warn "环境光不可用 —— 自动亮度不会工作"
	else
		lux=$(busctl --system get-property net.hadess.SensorProxy \
			/net/hadess/SensorProxy net.hadess.SensorProxy AmbientLightLevel 2>/dev/null |
			awk '{print $2}')
		cct=$(busctl --system get-property net.hadess.SensorProxy \
			/net/hadess/SensorProxy net.hadess.SensorProxy AmbientLightColorTemperature 2>/dev/null |
			awk '{print $2}')
		ok "环境光 ${lux:-?} lux / ${cct:-?} K（SLA1073SC）"
		if [ "${cct:-0}" = "0" ]; then
			warn "色温读数为 0（暗光下传感器无效）—— 屏幕保持上一次的白点"
		fi
	fi
	# 指南针：SLPI 里的 vendor sensor "mag"，由 matepad-sensord 折成
	# CompassHeading（iio-sensor-proxy 的约定，0=北、顺时针）。
	if busctl --system get-property net.hadess.SensorProxy /net/hadess/SensorProxy \
		net.hadess.SensorProxy HasCompass >/dev/null 2>&1; then
		comp=$(busctl --system get-property net.hadess.SensorProxy \
			/net/hadess/SensorProxy net.hadess.SensorProxy HasCompass 2>/dev/null |
			awk '{print $2}')
		if [ "$comp" = "true" ]; then
			# 磁力计只在有人 claim 时采样，这里直接跑一遍角度数学的自检。
			if matepad-sensord -t >/dev/null 2>&1; then
				ok "指南针可用（磁力计 + 姿态补偿，角度自检 32 个姿态全过）"
			else
				warn "指南针角度自检失败 —— matepad-sensord -t 有姿态算错"
			fi
		else
			warn "SLPI 没有磁力计 —— 指南针不可用"
		fi
	else
		warn "SensorProxy 缺 HasCompass —— 指南针不可用（sensord 太旧）"
	fi
	# 自动亮度已交还 GNOME（F405 作废，2026-11-29）：gsd-power 自己读 SensorProxy
	# 调背光，开关是「设置 ▸ 电源 ▸ 自动屏幕亮度」（ambient-enabled）。自研的
	# matepad-autobright 已删，这里再查它就是对着不存在的服务报警；而且旧代码里
	# `$en` 只在「autobright 在跑」那个分支里赋值，`set -u` 会把整个自检打断
	# （实测 exit 2、后半段全不跑）。
	if [ -f /etc/dconf/db/local.d/locks/00-matepad-ambient ]; then
		warn "dconf 还锁着 ambient-enabled / idle-dim —— 系统设置里那个自动亮度开关点不动"
	fi
	if pgrep -x gsd-power >/dev/null 2>&1; then
		ok "gsd-power 在跑（背光跟随环境光由它负责）"
	else
		warn "gsd-power 没在跑 —— 设置里的自动亮度不会生效"
	fi
else
	warn "SensorProxy 无提供者 —— 自动旋转/自动亮度都用不了"
fi
if systemctl list-unit-files 2>/dev/null | grep -q '^matepad-sensord\.service' &&
	systemctl is-enabled --quiet iio-sensor-proxy.service 2>/dev/null; then
	warn "matepad-sensord 与 iio-sensor-proxy 同时启用，会抢同一个 D-Bus 名；
	 sudo ./install.sh 会屏蔽后者"
fi

# ---------- 平板设置 ----------
# 旋转 / 自动亮度 / 亮度 / 电量 / 笔的状态与电量**全部走 GNOME 原生**
# （快速设置的旋转锁、设置▸电源、设置▸蓝牙）。我们自己只剩一样东西：
# 给 gnome-control-center 打的「充电上限」补丁（F721）。所以这里唯一要查的
# 是那个二进制还是不是补丁版 —— 原来的 matepad-settings 已于 2026-11-29 删除。
printf '\n%s\n' "== 平板设置 =="
printf "         旋转 / 亮度 / 电量 / 笔状态均为 GNOME 原生；自研只剩电源面板的充电上限\n"
if grep -aq "电池保养" /usr/bin/gnome-control-center 2>/dev/null; then
	ok "GNOME 电源面板带「电池保养 ▸ 充电上限」（补丁二进制）"
else
	warn "gnome-control-center 是原版 —— 设置里没有「充电上限」（重装补丁二进制）"
fi
if apt-mark showhold 2>/dev/null | grep -qx gnome-control-center; then
	ok "gnome-control-center 已 hold（不会被 apt 升级冲掉）"
else
	warn "gnome-control-center 没 hold —— 一次 apt 升级就把补丁冲掉，充电上限消失"
fi
if [ -f /var/lib/loa/powerkey.conf ]; then
	ok "组合键配置存在（属主 $(stat -c %U /var/lib/loa/powerkey.conf)）"
else
	warn "缺少 /var/lib/loa/powerkey.conf —— 平板设置页读不到键位"
fi
# 音量/电源键由 matepad-volkeys 独占（它还负责合盖熄屏、唤醒抑制、给功放
# 写 /run/matepad-orientation）。上游的 dby-powerkeyd 会和它抢设备，已不再安装。
if systemctl is-active --quiet matepad-volkeys.service 2>/dev/null; then
	ok "matepad-volkeys 运行中（音量键转发 / 合盖熄屏 / 功放方向）"
	# 电源键手势是 2026-11 才并进来的，启动横幅只会打在新二进制里。
	# 但 journal 会被 --vacuum 清、也可能这台机还没按过一次键，横幅不存在
	# 不等于旧版 —— 所以先看横幅，再看二进制里有没有实现，两者都没有就只写
	# 一行说明，不打 WARN（2026-11-26 之前这里每台新机都稳定报一条假警告）。
	_vbin=$(command -v matepad-volkeys 2>/dev/null || echo /usr/local/sbin/matepad-volkeys)
	if journalctl -u matepad-volkeys -b --no-pager 2>/dev/null |
	   grep -q 'power key: tap forwards'; then
		ok "电源键：短按转发 / 2.5 s 离开界面 / 7 s 强制重启 / 组合键已启用"
	elif [ -r "$_vbin" ] && strings "$_vbin" 2>/dev/null | grep -q 'tap forwards'; then
		ok "电源键手势已编入 $_vbin（本次开机还没打过启动横幅）"
	else
		printf '         电源键手势版本未能确认（无启动横幅）—— 长按 2.5 s 实测一次即可\n'
	fi
else
	warn "matepad-volkeys 没在跑 —— 音量键、合盖熄屏都会失效"
fi
if [ -x /usr/local/sbin/dby-powerkeyd ]; then
	warn "dby-powerkeyd 又出现了 —— 它会和 matepad-volkeys 抢输入设备，
	 导致 EVIOCGRAB 失败。除非已改造成不 grab，否则应卸载"
fi
# 电源+音量减截图：真正干活的是 dby-screenshot（走 xdg-desktop-portal，
# GNOME 46 不再允许普通进程直连 Shell.Screenshot）。它只依赖 python3-gi，
# 缺了不会报错 —— 按组合键毫无反应，所以静态查一遍「工具在 × gi 能导入」。
if [ -x /usr/local/bin/dby-screenshot ]; then
	if python3 -c 'import gi' 2>/dev/null; then
		ok "截屏工具在位（电源+音量减 → 桌面门户存到 ~/Pictures）"
	else
		warn "dby-screenshot 在，但 python3 -c 'import gi' 失败 —— 截屏组合键会静默无效"
	fi
	_vb=$(command -v matepad-volkeys 2>/dev/null || echo /usr/local/sbin/matepad-volkeys)
	if [ -r "$_vb" ] && strings "$_vb" 2>/dev/null | grep -q 'dby-screenshot'; then
		ok "matepad-volkeys 已把组合键接到 dby-screenshot"
	else
		warn "matepad-volkeys 里找不到 dby-screenshot —— 组合键可能没接上（旧二进制？）"
	fi
else
	warn "缺 /usr/local/bin/dby-screenshot —— 电源+音量减截图按了没反应"
fi

# ---------- USB 文件传输（MTP） ----------
# gadget 由 initramfs 建、只带 acm 串口；dby-mtp 往上面加 ffs.mtp 并跑 umtprd，
# 电脑上才会出现便携设备。这里只查「链路搭起来了没」，不碰真实传输。
if [ -d /sys/kernel/config/usb_gadget/dby ]; then
	if systemctl is-active --quiet dby-mtp.service 2>/dev/null; then
		if [ -d /sys/kernel/config/usb_gadget/dby/functions/ffs.mtp ]; then
			ok "MTP 就绪（ffs.mtp 已挂进 gadget，电脑可读写 /home/$(id -un 1000 2>/dev/null || echo user)）"
		else
			warn "dby-mtp 在跑但 gadget 里没有 ffs.mtp —— 电脑上只会看到串口"
		fi
	else
		warn "dby-mtp 没在跑 —— 插电脑只能看到串口，不能传文件"
	fi
fi

# ---------- 摄像头 ----------
# 两颗 sensor 走 CAMSS/CCI 异步 probe，开机时 hi846 常常抢在供电就绪前读
# chip id 而 -ENXIO 退出，且驱动不重试 —— matepad-cam-rebind 负责补绑。
# 绑上之后 media device 才会放出 /dev/v4l-subdev* 节点。
printf '\n%s\n' "== 摄像头 =="
cam_bound=0
for entry in 20-0036:ov13b10 22-0021:hi846 20-000c:dw9714; do
	addr=${entry%%:*}
	drv=${entry##*:}
	if [ -L "/sys/bus/i2c/devices/$addr/driver" ]; then
		cam_bound=$((cam_bound + 1))
	else
		warn "sensor $addr 没绑上驱动 $drv
	 跑 /usr/local/sbin/matepad-cam-rebind 补绑，或在下次开机会自动重试"
	fi
done
if [ "$cam_bound" -eq 3 ]; then
	ok "camera 器件全部绑定（后摄 ov13b10 / 前摄 hi846 / 对焦 dw9714）"
fi

cam_subdevs=$(ls /dev/v4l-subdev* 2>/dev/null | wc -l)
if [ "$cam_subdevs" -gt 0 ]; then
	ok "V4L2 subdev 节点 $cam_subdevs 个"
else
	warn "一个 /dev/v4l-subdev 都没有 —— 摄像头起不来（sensor 未绑定）"
fi

# subdev 全绑定也可能一帧都拿不到：sensor 绑上但链路/供电没配好时，
# libcamera 枚举阶段就会把 camera 丢掉。枚举不打开流、不点灯，代价 1~2 s。
if command -v cam >/dev/null 2>&1; then
	cam_n=$(timeout 12 cam -l 2>/dev/null | grep -c '^[0-9]\+:')
	if [ "$cam_n" -ge 2 ]; then
		ok "libcamera 枚举出 $cam_n 个 camera（前摄 + 后摄）"
	elif [ "$cam_n" -eq 1 ]; then
		warn "libcamera 只枚举出 1 个 camera —— 另一颗 sensor 的链路没建起来"
	else
		bad "libcamera 一个 camera 都没枚举出来 —— subdev 绑着但整条链路不通"
	fi
fi

for u in matepad-cam-rebind matepad-cam-setup; do
	if systemctl is-enabled "$u.service" >/dev/null 2>&1; then
		ok "$u.service 已启用"
	else
		warn "$u.service 没启用，开机不会自动修相机"
	fi
done

# ---------- 环境色温 ----------
# 走 KWin 自带的 Night Color：白点写进 CRTC 的 GAMMA_LUT（硬件查表），
# 与合成器完全解耦。别再往 KWin effect 里塞整屏乘法（见 dist/kwin/ambientcolor/DEPRECATED.md）。
printf '\n%s\n' "== 环境色温 =="
if [ -x /usr/local/libexec/matepad-cctd ]; then
	ok "matepad-cctd 已安装"
else
	warn "缺少 /usr/local/libexec/matepad-cctd —— 屏幕不会跟随环境光色温"
fi
# 系统级服务（开机即就位），不再是用户级。
if [ -f /etc/systemd/system/matepad-cctd.service ]; then
	ok "环境色温服务单元已安装（系统级）"
else
	warn "缺少 /etc/systemd/system/matepad-cctd.service"
fi
if [ -f /etc/systemd/user/matepad-cctd.service ]; then
	warn "还残留旧的用户级 unit —— 会和系统级同时跑，删掉它"
fi
if pgrep -f '/usr/local/libexec/matepad-cctd' >/dev/null 2>&1; then
	ok "环境色温服务在跑"
else
	warn "matepad-cctd 没在跑 —— 查 systemctl status matepad-cctd"
fi

# 偏好文件是唯一真相：用户关掉了就一直关着，这里把记的东西显示出来。
cct_conf=/var/lib/matepad/cct.conf
if [ -f "$cct_conf" ]; then
	pref_enabled=$(sed -n 's/^enabled *= *//p' "$cct_conf" | head -1)
	pref_strength=$(sed -n 's/^strength *= *//p' "$cct_conf" | head -1)
	pref_last=$(sed -n 's/^last_cct *= *//p' "$cct_conf" | head -1)
	case "$pref_enabled" in
	true) ok "用户选择：跟随环境光（强度 ${pref_strength:-100}%，记住的白点 ${pref_last:-?} K）" ;;
	false) ok "用户选择：不跟随环境光（开关关闭，重启后保持关闭）" ;;
	*) warn "$cct_conf 里的 enabled 值看不懂：$pref_enabled" ;;
	esac
else
	warn "缺少 $cct_conf —— 服务首次启动会自动建立并跟随环境光"
fi

if [ -S /run/user/1000/bus ]; then
	if sess_busctl status org.kde.KWin >/dev/null 2>&1; then
		nc_enabled=$(sess_busctl get-property org.kde.KWin /ColorCorrect \
			org.kde.kwin.ColorCorrect enabled 2>/dev/null | awk '{print $2}')
		nc_run=$(sess_busctl get-property org.kde.KWin /ColorCorrect \
			org.kde.kwin.ColorCorrect running 2>/dev/null | awk '{print $2}')
		nc_cct=$(sess_busctl get-property org.kde.KWin /ColorCorrect \
			org.kde.kwin.ColorCorrect currentTemperature 2>/dev/null | awk '{print $2}')
		if [ "$nc_enabled" = "true" ]; then
			ok "KWin Night Color 已启用（running=$nc_run），当前屏幕白点 ${nc_cct:-?} K"
		elif [ "$pref_enabled" = "false" ]; then
			ok "KWin Night Color 关闭中 —— 与用户选择一致"
		else
			warn "KWin Night Color 未启用（enabled=false）
	 kwinrc 已由 matepad-cctd 写好 [NightColor] Active=true，
	 需要整机重启才生效（KWin 只在启动时读一次；sddm restart 不会重建 KWin 进程）"
		fi
	else
		# 没有 KWin 有三种情况：
		#   1) 这台机此刻没有 Wayland 会话（ssh 进来看，正常）；
		#   2) 有会话但合成器挂了（真故障）；
		#   3) 跑的是 GNOME —— GNOME 根本没有 KWin，夜灯由
		#      org.gnome.SettingsDaemon.Color 负责（往 mutter 的
		#      GAMMA_LUT 写，机制和 KWin NightColor 同源）。这不是故障。
		if pgrep -u "$(id -u "${DESK_USER:-alice}" 2>/dev/null || echo 1000)" -x gnome-shell >/dev/null 2>&1; then
			ok "GNOME 会话（gnome-shell 在跑）—— 夜灯走 SettingsDaemon.Color，不是 KWin NightColor"
		elif loginctl list-sessions --no-legend 2>/dev/null |
		   awk '{print $1}' | while read -r _s; do
			loginctl show-session "$_s" -p Type --value 2>/dev/null
		   done | grep -q wayland; then
			warn "有 Wayland 会话但总线上没有 org.kde.KWin —— 合成器没起来或崩了（屏幕可能停在黑屏）"
		else
			printf '         当前没有 Wayland 会话，跳过 KWin 色温检查\n'
		fi
	fi
fi

# preview 每调一次，KWin 都会向 plasmashell 的 osdService 推一条「色温预览」，
# 屏幕上就弹一次 OSD。ColorCorrect 接口没有别的写入口，只能在 OSD 渲染层按文本
# 静音（patch-osd-mute.py）。这里检查补丁是否还在——dpkg 升级会把 QML 覆盖回去。
osd_qml=/usr/share/plasma/look-and-feel/org.kde.breeze.desktop/contents/osd
mute_hits=0
for f in "$osd_qml/OsdItem.qml" "$osd_qml/Osd.qml"; do
	if [ -f "$f" ] && grep -q "LOA-MUTE-BEGIN" "$f"; then
		mute_hits=$((mute_hits + 1))
	fi
done
# GNOME 下夜灯走 gsd-color，没有 Plasma 的 QML 和「色温预览」弹窗 ——
# 这一整段是 KDE 时代的东西。以前不分环境地查，每台 GNOME 机器稳定报一条
# 假警告（提示去重启 plasma-plasmashell，而那个服务根本不存在）。
if [ ! -x /usr/bin/plasmashell ]; then
	printf '         OSD 静音：GNOME 下没有 Plasma 的「色温预览」弹窗，不适用\n'
elif [ "$mute_hits" -eq 2 ]; then
	ok "「色温预览」OSD 已静音"
elif [ "$mute_hits" -eq 0 ]; then
	warn "OSD 静音补丁没打上 —— 屏幕上会反复弹出「色温预览」
	 运行 /usr/local/libexec/matepad-osd-mute
	 再 systemctl --user restart plasma-plasmashell"
else
	warn "OSD 静音补丁只打了一半（$mute_hits/2 个文件）—— 重跑 matepad-osd-mute"
fi

printf '\n%s\n' "== 桌面启动与时钟 =="
# 2026-11-17 那次「桌面崩了」其实是 plasmashell 在 kactivitymanagerd 就绪前
# 就 Aborting shell load 退出。加固靠一个 drop-in，dpkg 升级或手工清理都可能
# 把它丢掉，所以每次自检都确认一遍。
ps_conf=/etc/systemd/user/plasma-plasmashell.service.d/10-matepad-session.conf
wait_bin=/usr/local/libexec/matepad-wait-activity-manager
if [ -f "$ps_conf" ]; then
	ok "plasmashell 启动加固已安装（会在等活动管理器就绪后再起步）"
	if [ -x "$wait_bin" ]; then
		ok "等待脚本存在且可执行"
	else
		warn "缺少可执行的 $wait_bin —— drop-in 的 ExecStartPre 会失败"
	fi
else
	warn "缺少 $ps_conf —— 冷启动时 plasmashell 可能因活动管理器慢而未加载
	 重跑 dist/install.sh 的第 3h2 段即可恢复"
fi

if systemctl is-enabled matepad-hwclock.service >/dev/null 2>&1; then
	ok "时钟恢复服务已启用（RTC 掉电时用上次关机时间兜底）"
else
	warn "matepad-hwclock 未启用 —— RTC 掉电时开机头几十秒系统时间会停在 1970"
fi
if [ -s /var/lib/matepad/hwclock.state ]; then
	ok "已记录关机时间：$(date -d "@$(cat /var/lib/matepad/hwclock.state)" '+%Y-%m-%d %H:%M' 2>/dev/null)"
else
	warn "没有记录过关机时间，下次开机无法恢复（systemctl start matepad-hwclock 会补）"
fi

# RTC 靠 PMIC 的 SDAM 存偏移，设备树缺 nvmem-cells 时内核会拒绝 RTC_SET_TIME
# （ENODEV），表现就是每次开机时间从 1970 起、journal 时间互相重叠。
rtc_epoch=$(cat /sys/class/rtc/rtc0/since_epoch 2>/dev/null)
now_epoch=$(date +%s)
if [ -n "$rtc_epoch" ] && [ "$rtc_epoch" -gt 1577836800 ] 2>/dev/null; then
	drift=$((now_epoch - rtc_epoch))
	[ "$drift" -lt 0 ] && drift=$((-drift))
	if [ "$drift" -lt 300 ]; then
		ok "RTC 可用：$(date -d "@$rtc_epoch" '+%Y-%m-%d %H:%M:%S') UTC，与系统时间差 ${drift}s"
	else
		warn "RTC 与系统时间相差 ${drift}s —— 检查设备树 rtc@6000 的 nvmem-cells 是否还在"
	fi
else
	warn "RTC 停在 1970（since_epoch=${rtc_epoch:-读不到}）
	 设备树 /soc@0/spmi@c440000/pmic@0/rtc@6000 很可能丢了 nvmem-cells = <&rtc_offset>，
	 没有它 rtc-pm8xxx 会拒绝写时间。开机时间只能靠 NTP 事后纠正"
fi

# 显示三档：上游 status.md 明确 30/60/120 Hz 可用，本机由面板驱动暴露三个 mode。
dsi_modes=/sys/class/drm/card1-DSI-1/modes
if [ -r "$dsi_modes" ]; then
	mode_count=$(grep -c . "$dsi_modes" 2>/dev/null)
	if [ "${mode_count:-0}" -ge 3 ]; then
		ok "显示暴露 $mode_count 档模式（120/60/30 Hz，可用 kscreen-doctor 运行时切换）"
	else
		warn "显示只有 ${mode_count:-0} 档模式 —— 面板驱动应暴露 30/60/120 三档"
	fi
fi

# ---------- 远程访问与首次启动 ----------
printf '\n%s\n' "== 远程访问与首次启动 =="
# 装完机第一件事就是用 ssh 进去，所以这条比任何「服务已启用」都要紧：
# 2026-11-27 实测 ssh.socket 的 Before=sockets.target ssh.service 与 sockets.target
# 成环，systemd 于是把它的启动任务删掉 —— 22 无人监听，而 `systemctl is-enabled
# ssh.socket` 仍回 enabled，自检照旧全绿。判据只能看端口。
if ss -lnt 2>/dev/null | grep -q ':22 '; then
	ok "SSH 在监听 22 端口（可以远程登录）"
else
	bad "22 端口无人监听 —— 装完机没法远程进去（is-enabled=enabled 不算数）
	 查 systemctl status ssh.socket；用 /etc/systemd/system/ssh.socket.d/ 里的
	 Before=ssh.service 覆盖掉那个环，再 systemctl restart ssh.socket"
fi
if ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
	ok "SSH 主机密钥已生成（首启的 hostkeys 步骤跑过了）"
else
	bad "没有 SSH 主机密钥 —— 首启的 hostkeys 步骤没跑，sshd 起不来"
fi
_swp=$(swapon --show=NAME --noheadings 2>/dev/null | tr -d ' ')
if [ -n "$_swp" ]; then
	ok "swap 在线：$_swp（$(free -h 2>/dev/null | awk '/^Swap:/{print $2}')）"
else
	warn "没有 swap —— 内存吃紧时整个桌面会卡住"
fi
# 首启要做的是「把文件系统扩满卡」。只查服务状态没用（它建好就跑完消失了），
# 判据只能是文件系统大小 vs 分区大小；差得多就是没扩，卡容量白扔。
_root=$(findmnt -no SOURCE / 2>/dev/null)
if [ -n "$_root" ]; then
	_fssz=$(df -B1 --output=size / 2>/dev/null | tail -1 | tr -d ' ')
	_secs=$(cat "/sys/class/block/${_root#/dev/}/size" 2>/dev/null)
	case "${_fssz:-}:${_secs:-}" in
	:|*:|*:)
		printf '         读不到根分区几何，跳过扩容检查\n' ;;
	*)
		_partsz=$((_secs * 512))
		if [ "$_fssz" -ge $((_partsz - _partsz / 50)) ]; then
			ok "根文件系统已扩满分区（$((_fssz / 1073741824))G / 分区 $((_partsz / 1073741824))G）"
		else
			bad "根文件系统只有 $((_fssz / 1073741824))G，分区有 $((_partsz / 1073741824))G —— 首启没扩容，剩余空间用不上
	 手动跑一次 dby-growroot，或 resize2fs $_root"
		fi
		;;
	esac
	if systemctl is-failed --quiet dby-growroot.service 2>/dev/null; then
		warn "dby-growroot.service 是 failed（根分区已扩好的话无害；若上面那条没过就是它没干活）
	 已知原因：脚本要 touch /etc/dby 下的标记，而 /etc/dby 目录不存在"
	fi
else
	warn "找不到根文件系统来源，跳过扩容检查"
fi

# ---------- 引导 ----------
printf '\n%s\n' "== 引导 =="
# 开机进哪个系统由 misc 分区头 32 字节（BCB）决定：空 = 鸿蒙；
# boot-recovery = 进 recovery 分区里的 U-Boot，再由它从卡上起 Linux。
_bcb=$(dd if=/dev/disk/by-partlabel/misc bs=32 count=1 2>/dev/null | tr -d '\000' | head -c 32)
case "$_bcb" in
*boot-recovery*) ok "BCB = boot-recovery —— 下次开机进 U-Boot，再从卡上起 Linux" ;;
'') ok "BCB 为空 —— 下次开机进鸿蒙（想回 Linux 就用 App 再写一次标志）" ;;
*) warn "BCB 内容不认识（$_bcb）—— 开机行为不可预期" ;;
esac
# 左侧栏那句「下次开机 XXX」就是这个值，两边必须一致，否则用户会照着错的那句操作。
if [ -r /usr/local/sbin/matepad-boot-harmonyos ]; then
	if grep -q 'clear_bcb' /usr/local/sbin/matepad-boot-harmonyos 2>/dev/null; then
		ok "「回到鸿蒙」会先清 BCB（重启后真的回鸿蒙）"
	else
		bad "「回到鸿蒙」不清 BCB —— 重启又被 U-Boot 拉回 Linux，人被困在 Linux 里出不来
	 桌面那个图标点一次就能复现；换成带 clear_bcb 的版本"
	fi
fi
_lbl=$(blkid -s LABEL -o value "$_root" 2>/dev/null)
if [ "$_lbl" = "LINUX70ROOT" ]; then
	ok "根分区卷标 LINUX70ROOT（装机 App 认这个契约）"
else
	warn "根分区卷标是「${_lbl:-空}」，契约定的是 LINUX70ROOT —— 装机 App 会认不出来"
fi

# ---------- 启动安全网 ----------
# 换内核的方式是覆盖 /dby-w09-kubuntu.itb，而 U-Boot 的 extlinux.conf 只认
# 那一个路径；覆盖坏了就起不来，panic=10 会让它一直重启。所以「有没有能退
# 回去的快照」「现在这个有没有被标记为成功」是两条独立的生命线，必须分开看。
printf '\n%s\n' "== 启动安全网 =="
# 两件「部署本身是否完整」的事，比任何功能检查都靠前 —— 它们坏了之后，
# 下面所有项都会以各种奇怪的方式失败，却指不到真正的原因。
#
# 1) release 名必须固定。名字一变 /lib/modules/<release> 就变，脚本里写死的
#    路径全失效，只能整套重铺 1471 个 .ko。历史上踩过「只补了几个模块 ⇒
#    触控驱动不加载 ⇒ 整块屏幕连手指都没反应」。带 '+' 是 HEAD 不在注释 tag
#    上的产物，带 -dirty 是编译时源码树没提交，带 -g<hash> 是 LOCALVERSION
#    被写死成 hash —— 三种都算失败。
rel=$(uname -r)
case "$rel" in
*-dirty) bad "内核 release 名带 -dirty：$rel —— 编译时源码树有未提交改动" ;;
*+)      bad "内核 release 名带 '+'：$rel —— HEAD 不在注释 tag 上（git tag -f -a v7.2.10）" ;;
*-dby-w09) ok "内核 release 名固定：$rel" ;;
*-g[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*)
         bad "内核 release 名带 git hash：$rel —— LOCALVERSION 被写死，模块目录会漂移" ;;
*)       warn "内核 release 名不是预期的 7.2.10-dby-w09：$rel" ;;
esac
# 2) 模块目录要齐。不查具体某几个（那会随配置变），查总量够不够：
#    少了几十个说明 modules_install 没跑完或铺错版本。
modir=/lib/modules/$rel
if [ -d "$modir" ]; then
	nko=$(find "$modir" -name '*.ko*' 2>/dev/null | wc -l)
	if [ "$nko" -ge 1400 ]; then
		ok "模块目录完整：$nko 个 .ko"
	elif [ "$nko" -ge 1000 ]; then
		warn "模块只有 $nko 个（预期 1400+）—— 可能有模块缺失"
	else
		bad "模块只有 $nko 个 —— 这个目录基本是空的，换内核后没铺模块"
	fi
else
	bad "缺 $modir —— 当前内核没有任何模块，触控/调频/笔全部不会工作"
fi

if [ -x /usr/local/sbin/dby-rollback ]; then
	ok "dby-rollback 已安装"
	si=/var/lib/dby/snapshots/index.tsv
	if [ -r "$si" ]; then
		ntotal=$(( $(grep -c . "$si" 2>/dev/null || echo 1) - 1 ))
		ngood=$(awk -F'\t' '$6 == "good"' "$si" 2>/dev/null | wc -l)
		curmd5=$(md5sum /dby-w09-kubuntu.itb 2>/dev/null | awk '{print $1}')
		inlib=$(awk -F'\t' -v m="$curmd5" '$4 == m' "$si" 2>/dev/null | wc -l)
		if [ "$ngood" -ge 1 ]; then
			ok "有 $ngood 个已验证能启动的快照（共 $ntotal 个）"
		else
			warn "没有任何 good 快照 —— dby-rollback --auto 没有目标可用
	 开机 90 秒后 dby-boot-marker 会自动标记；先确认它启用了"
		fi
		if [ "$inlib" -ge 1 ]; then
			ok "当前镜像在快照库里有记录"
		else
			warn "当前镜像不在快照库里 —— 回退到别的版本之前它就先丢了
	 跑 dby-rollback --save 补一条"
		fi
	else
		warn "没有快照库 —— 改坏内核只能拔卡插电脑"
	fi
	if systemctl is-enabled --quiet dby-boot-marker.service 2>/dev/null; then
		ok "开机标记服务已启用（启动 90 s 后把当前镜像标 good）"
	else
		warn "dby-boot-marker 未启用 —— 新部署的镜像会一直停在 testing"
	fi
	# 首次收敛：装完手动跑一次 dby-repair，把已知会失效的项拉回可用。
	# **不是开机自愈** —— timer 默认关着。每次开机都去"修"会和 ADSP/PCIe
	# 的正常异步 probe 抢设备，而且绝大多数启动本来就没问题，白等 20 秒。
	# 判据看「有没有真跑过」（dby-repair 全部成功才写这个文件），不看 timer。
	if [ -r /var/lib/dby/repaired-once ]; then
		ok "首次收敛已跑过：$(head -1 /var/lib/dby/repaired-once)"
	elif systemctl is-enabled --quiet dby-repair.timer 2>/dev/null; then
		ok "首次收敛未留档，但开机自愈定时器已启用（下次开机会补一遍）"
	else
		warn "还没跑过首次收敛 —— 执行一次 sudo dby-repair
	 修完会留档，之后不需要每次开机都跑"
	fi
else
	warn "缺 dby-rollback —— 换内核出问题只能拔卡"
fi

# ---------- 移植层完整性 ----------
# 卡上跑的是 2026-11-24 的整盘归档，之后每一个修复都是靠 dby-w09-extra 增量装
# 上去的。所以「包在不在、包里文件有没有被旧包盖回去、清单对不对得上」比任何
# 单项功能都靠前 —— 这三条一坏，下面所有项会以各种奇怪的方式失败。
printf '\n%s\n' "== 移植层完整性 =="
if dpkg-query -W -f='${Status}' dby-w09-extra 2>/dev/null | grep -q 'install ok installed'; then
	_ev=$(dpkg-query -W -f='${Version}' dby-w09-extra 2>/dev/null)
	ok "dby-w09-extra 已安装（$_ev）"
	_vout=""
	while IFS= read -r _l; do
		[ -n "${_l:-}" ] || continue
		_vp=$(printf '%s\n' "$_l" | awk '{print $NF}')
		# dby-depersonalize 会按设计把带 User= 的 unit 改写成 ExecStart=dby-asuser，
		# 这些文件的 md5 装完就对不上 —— 那是机制在工作，不是被旧包盖了。
		[ -f "$_vp" ] && grep -q 'dby-asuser' "$_vp" 2>/dev/null && continue
		_vout="$_vout
$_l"
	done <<EOF
$(dpkg -V dby-w09-extra 2>/dev/null)
EOF
	if [ -z "$_vout" ]; then
		ok "包内文件未被改动（dpkg -V 干净，depersonalize 改写的不算）"
	else
		warn "包内文件与 deb 里记录的 md5 不一致（dpkg -V 有输出）—— 两种可能：打包之后又修过（正常，
	 重打 deb 就一致），或者被旧包 / inject 盖回旧版（故障）。下一条按 mtime 判方向：
$(printf '%s\n' "$_vout" | head -5 | sed 's/^/         /')"
	fi
else
	bad "dby-w09-extra 没装 —— 卡上还是 11-24 的原始状态，11-24 之后的所有修复都不在
	 注意别再装旧版：-34 会把笔桥换回 --amp-fallback 的开发层，笔尖手感完全不同"
fi
_man=/usr/share/dby-w09-extra/layer.md5
if [ -r "$_man" ]; then
	# 清单是打 deb 时从暂存根生成的，它只代表「最后一次打包」的那一刻。
	# 设备上文件比清单新 = 之后的修复还没打包（正常，但要让用户知道），
	# 比清单旧 = 真被旧包/inject 盖回去了（故障）。用 mtime 区分，别看反。
	_man_t=$(stat -c %Y "$_man" 2>/dev/null || echo 0)
	_ln=0; _lmiss=0; _lold=0; _lnew=0; _llist=""; _nlist=""
	while read -r _lh _lp; do
		[ -n "${_lp:-}" ] || continue
		_lf=${_lp#./}
		_ln=$((_ln + 1))
		if [ ! -e "/$_lf" ]; then
			_lmiss=$((_lmiss + 1)); _llist="$_llist
	  · 缺 $_lf"
		elif [ "$(md5sum "/$_lf" 2>/dev/null | cut -d' ' -f1)" != "$_lh" ]; then
			_ft=$(stat -c %Y "/$_lf" 2>/dev/null || echo 0)
			if [ "$_ft" -gt "$_man_t" ]; then
				_lnew=$((_lnew + 1)); _nlist="$_nlist
	  · 新 $_lf"
			else
				_lold=$((_lold + 1)); _llist="$_llist
	  · 旧 $_lf"
			fi
		fi
	done < "$_man"
	if [ $((_lmiss + _lold)) -gt 0 ]; then
		bad "移植层 $((_lmiss + _lold))/$_ln 个文件不对（缺失或被盖回旧版）—— 装过旧包或 inject 回灌：$_llist"
		if [ "$_lnew" -gt 0 ]; then
			warn "另有 $_lnew 个文件比清单新（打包后的修复，属正常）：$_nlist"
		fi
	elif [ "$_lnew" -gt 0 ]; then
		warn "移植层 $_lnew/$_ln 个文件比清单新 —— 是打 deb 之后做的修复，设备是对的、包还是旧的那份
	 重打 dby-w09-extra 装一次，清单就跟上了：$_nlist"
	else
		ok "移植层 $_ln 个文件与清单逐一相符"
	fi
else
	warn "没有 $_man 清单 —— 无法逐条核对移植层（打包含清单后自动生效）"
fi

# ---------- 输入法与虚拟键盘 ----------
printf '\n%s\n' "== 输入法与虚拟键盘 =="
# /etc/environment 里一旦写 QT_IM_MODULE=fcitx，Qt 客户端就不再声明 wayland
# text-input，KWin 判定 willShowOnActive=false ⇒ 键盘永远不弹（2026-11-27 定位）。
# 只看真正的赋值行：/etc/environment 里有一大段注释在解释「不要设这个变量」，
# 旧写法 grep 变量名连注释一起命中，等于自己把自己判成故障（2026-11-30 修）。
if grep -qE '^[[:space:]]*(export[[:space:]]+)?QT_IM_MODULE[[:space:]]*=' /etc/environment 2>/dev/null; then
	bad "/etc/environment 里有 QT_IM_MODULE —— Qt 客户端不再声明 text-input，虚拟键盘永不弹出
	 删掉那一行；中文输入走 maliit 的 zh-hans，不需要这个变量"
else
	ok "/etc/environment 没有真的设输入法变量（注释里的提及不算）"
fi
# 虚拟键盘只留 KWin 原生那一份。历史上有过守护进程 + 桌面图标两层，
# 用户手动收起的键盘会被它们顶回来 —— 只有残留才算故障。
_vres=""
for f in /usr/local/bin/dby-vkbd-autoshow /usr/local/sbin/dby-vkbd-autoshow \
         /usr/local/bin/dby-keyboard /usr/local/sbin/dby-keyboard; do
	[ -e "$f" ] && _vres="$_vres $f"
done
for d in /home/*/Desktop; do
	[ -d "$d" ] || continue
	for f in "$d"/*keyboard* "$d"/*[Kk]eyboard* "$d"/*键盘*; do
		[ -e "$f" ] && _vres="$_vres $f"
	done
done
if [ -n "$_vres" ]; then
	bad "虚拟键盘残留（会和 KWin 那份打架、把收起的键盘顶回来）：$_vres"
else
	ok "没有额外的虚拟键盘守护或图标（只走 KWin 原生）"
fi
# loa-tabletd 装进 /etc/systemd/user 就够。铺 graphical-session.target.wants
# 会变成「必须在设置面板里勾选一次才激活」。
_lk=""
for f in /etc/systemd/user/graphical-session.target.wants/*loa* \
         /etc/systemd/user/graphical-session.target.wants/*tablet*; do
	[ -e "$f" ] && _lk="$_lk $f"
done
if [ -n "$_lk" ]; then
	warn "loa-tabletd 铺了 wants 链接（$_lk）—— 会变成要手动勾选才启动"
else
	ok "loa-tabletd 没有错误的 wants 链接"
fi

# ---------- 休眠 ----------
# 这块板睡着时 WiFi 和 USB 都会断，远程看不见任何东西，只能靠探针留下的
# 记录说话。判据是「有没有真睡够」而不是「有没有报错」：睡 0.5 秒就回来
# 说明根本没进 S2RAM，日志一样是干净的。
printf '\n%s\n' "== 休眠 =="
ms=$(cat /sys/power/mem_sleep 2>/dev/null)
case "$ms" in
*'[deep]'*) ok "休眠策略 deep（S2RAM，断电保持内存）" ;;
*'[s2idle]'*) warn "休眠策略 s2idle —— 不省电，睡眠时 SoC 仍在运行" ;;
'') warn "读不到 /sys/power/mem_sleep —— 内核可能没配 CONFIG_SUSPEND" ;;
*) ok "休眠策略：$ms" ;;
esac
if [ -x /usr/local/libexec/dby-suspend-probe ]; then
	ok "休眠探针已安装（每次睡眠前后各拍一张快照）"
	last=$(ls -t /var/log/dby-suspend/*.log 2>/dev/null | head -1)
	if [ -n "$last" ]; then
		slept=$(sed -n 's/^slept=\([0-9][0-9]*\)s/\1/p' "$last" 2>/dev/null | tail -1)
		healed=$(sed -n 's/^healed=//p' "$last" 2>/dev/null | tail -1)
		when=$(basename "$last" .log)
		if [ "${slept:-0}" -ge 5 ] 2>/dev/null; then
			ok "上次睡眠 $when：睡了 ${slept}s 后唤醒"
		else
			warn "上次睡眠 $when 只持续 ${slept:-?}s —— 没真正进入 S2RAM
	 真睡一次（合盖或 Plasma 的睡眠），再看这条"
		fi
		case "$healed" in
		''|' none') ok "唤醒后无需自愈（WiFi/声卡/路由都自己回来了）" ;;
		*) warn "唤醒后触发了自愈：$healed —— 说明有一条通道没自己恢复" ;;
		esac
		# 唤醒后有没有留下错误，比任何状态位都直接
		if grep -qiE 'failed|error|timeout' "$last" 2>/dev/null; then
			printf '         记录里有报错，详见 %s\n' "$last"
		fi
	else
		warn "还没有休眠记录 —— 装好探针后合盖一次就会生成"
	fi
else
	warn "缺 dby-suspend-probe —— 睡眠出问题查不到任何线索"
fi

# ---------- 功能回环（--full） ----------
# 上面每一节回答的都是「驱动在不在、节点在不在」。这一节真的开流、取数据，
# 因为「在」和「好」是两件事，而用户报故障时往往是后者。
if [ "$FULL" -eq 1 ]; then
printf '\n%s\n' "== 功能回环（实开流） =="
T=$(mktemp -d /tmp/dbycheck.XXXXXX 2>/dev/null) || T=''
if [ -z "$T" ]; then
	warn "建不了临时目录，跳过功能回环"
else

	# --- 四路麦：录 1 秒 4 声道，逐通道看峰值 ---
	# 判据不是「文件生成了」而是「每一路都有电平」。链路通但某一路没接麦时，
	# 该通道恒为 0，而 wav 仍然是 384044 字节 —— 只查文件就会一直以为
	# 四个麦都在（2026-11-17 之前就是这么误判的）。
	if timeout 10 arecord -D hw:0,0 -f S16_LE -r 48000 -c 4 -d 1 "$T/rec.wav" >"$T/rec.err" 2>&1; then
		lv=$(python3 - "$T/rec.wav" <<'PY' 2>/dev/null
import sys, wave, struct
try:
    w = wave.open(sys.argv[1])
    ch, n = w.getnchannels(), w.getnframes()
    s = struct.unpack("<%dh" % (n * ch), w.readframes(n))
    print(ch, " ".join(str(max(abs(x) for x in s[c::ch])) for c in range(ch)))
except Exception:
    print("ERR")
PY
)
		case "$lv" in
		ERR|'')
			warn "录音 wav 读不出来 —— arecord 退出 0 但文件不可解析"
			;;
		*)
			set -- $lv
			nch=$1; shift
			silent=''
			for p in "$@"; do
				case "$p" in ''|*[!0-9]*) p=0 ;; esac
				[ "$p" -le 8 ] && silent="$silent $p"
			done
			if [ -n "$silent" ]; then
				bad "录音有通道是数字静音（${nch} 声道，峰值$silent ≤ 8）—— 该路麦的 BIAS/INP 路由断了"
			else
				ok "四路麦都有电平（${nch} 声道，峰值 $*）"
			fi
			;;
		esac
	else
		bad "arecord 打不开 hw:0,0 —— $(tail -1 "$T/rec.err" 2>/dev/null)"
	fi

	# --- 播放：往真实 PCM 写 0.5 秒静音 ---
	# 写的是全零数据，理论上不发声，但仍然要把功放通电、把 AFE 拉起来，
	# 所以归到「会让外界感知到」的一类：只有显式 --sound 才做。
	# 静音不吵人，但 open/setup/hw_params 全程都走一遍；路由没建立时这里
	# 直接 -EINVAL（这正是 2026-11-16 那次「声卡在但放不出声」的故障点）。
	# 出现 underrun 则说明 AFE 供数跟不上，听感会卡顿。
	if [ "$SOUND" -eq 0 ]; then
		printf '        播放未测（默认不碰功放；需要时加 --sound）\n'
	else
	python3 - "$T/sil.wav" <<'PY' 2>/dev/null
import sys, wave, struct
w = wave.open(sys.argv[1], "wb")
w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000)
w.writeframes(struct.pack("<48000h", *([0] * 48000)))
w.close()
PY
	if timeout 10 aplay -q -D hw:0,1 "$T/sil.wav" >/dev/null 2>"$T/play.err"; then
		if grep -qi 'underrun' "$T/play.err" 2>/dev/null; then
			warn "播放出现 underrun —— 能开流但供数断续"
		else
			ok "播放通路可用（hw:0,1 开流 0.5 s，无 underrun）"
		fi
	else
		bad "aplay 打不开 hw:0,1 —— $(tail -1 "$T/play.err" 2>/dev/null)"
	fi
	fi

	# --- 后摄：配好链路后真抓一帧 ---
	# 判据是「字节数 = bytesperline × height」且数据非空。只查 subdev 绑定
	# 会漏掉「实体都绑上了、管线没连、一开流就 EPIPE」——第一次实测就踩到了。
	if command -v media-ctl >/dev/null 2>&1 && [ -e /dev/media0 ] && [ -e /dev/video0 ]; then
		F='SGRBG10_1X10/4160x2340'
		media-ctl -d /dev/media0 -l '"msm_csiphy2":1->"msm_csid0":0[0]' >/dev/null 2>&1
		media-ctl -d /dev/media0 -l '"msm_csid0":1->"msm_vfe0_rdi0":0[0]' >/dev/null 2>&1
		media-ctl -d /dev/media0 -l '"msm_csiphy0":1->"msm_csid0":0[1]' >/dev/null 2>&1
		media-ctl -d /dev/media0 -l '"msm_csid0":1->"msm_vfe0_rdi0":0[1]' >/dev/null 2>&1
		for e in '"ov13b10 20-0036":0' '"msm_csiphy0":0' '"msm_csiphy0":1' '"msm_csid0":0' '"msm_csid0":1'; do
			media-ctl -d /dev/media0 --set-v4l2 "$e[fmt:$F]" >/dev/null 2>&1
		done
		v4l2-ctl -d /dev/video0 --set-fmt-video=width=4160,height=2340,pixelformat=pgAA >/dev/null 2>&1
		fmtinfo=$(v4l2-ctl -d /dev/video0 --get-fmt-video 2>/dev/null)
		bpl=$(printf '%s\n' "$fmtinfo" | sed -n 's/.*Bytes per Line *: *\([0-9][0-9]*\).*/\1/p' | head -1)
		hgt=$(printf '%s\n' "$fmtinfo" | sed -n 's|.*Width/Height *: *[0-9][0-9]*/\([0-9][0-9]*\).*|\1|p' | head -1)
		rm -f "$T/f.raw"
		if timeout 20 v4l2-ctl -d /dev/video0 --stream-mmap --stream-count=1 \
			--stream-to="$T/f.raw" >"$T/cam.log" 2>&1; then
			sz=$(stat -c %s "$T/f.raw" 2>/dev/null || echo 0)
			exp=$(( ${bpl:-0} * ${hgt:-0} ))
			nz=$(head -c 1048576 "$T/f.raw" 2>/dev/null | tr -d '\0' | wc -c)
			if [ "$sz" -gt 0 ] && [ "$sz" -eq "$exp" ]; then
				if [ "$nz" -gt 0 ]; then
					ok "后摄出帧正常（$sz 字节 = ${bpl}×${hgt}，数据非空）"
				else
					bad "后摄抓到 $sz 字节但前 1 MB 全 0 —— 出流了却没有真实像素"
				fi
			else
				bad "后摄帧大小 $sz ≠ 期望 $exp（bytesperline×height）—— 丢包或 stride 不对"
			fi
		else
			bad "后摄开流失败 —— $(tail -1 "$T/cam.log" 2>/dev/null)"
		fi
	fi

	# --- 闪光灯：只写寄存器，不亮灯 ---
	# 亮度写 8/255 肉眼几乎看不见，但完整走一遍 LED class → PM8150L flash
	# 驱动的写路径；写完立刻归零，不会留在开灯状态。
	if [ -w /sys/class/leds/white:flash/brightness ]; then
		if { echo 8 > /sys/class/leds/white:flash/brightness &&
		     echo 0 > /sys/class/leds/white:flash/brightness; } 2>/dev/null; then
			ok "闪光灯写路径可用（white:flash 亮度可写并归零）"
		else
			bad "white:flash 亮度写不进去 —— 检查 pm8150l-flash 是否 probe"
		fi
	fi

	rm -rf "$T"
fi
fi

echo
printf '结果：%d 项通过，%d 项失败，%d 项警告\n' "$PASS" "$FAIL" "$WARN"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
