#!/bin/sh
# dby-setup —— 把这块板子缺的东西一次装齐，然后自检。
#
# 用法：
#   sudo dby-setup                 全自动：装文件 → 启用服务 → 收敛修复 → 自检
#   sudo dby-setup --dry-run       只报告会改什么
#   sudo dby-setup --no-repair     只装文件，不跑收敛修复
#   sudo dby-setup --no-sound      自检不打开功放（深夜/会议默认就用这个）
#   sudo dby-setup --restore-only  只用包里的存档覆盖 ALSA/UCM，不动其它
#
# 设计原则：
#   1. 幂等：内容相同的文件不重写，已启用的服务不重启。
#      反复跑第二次必须输出「0 项改动」，否则就是有 bug。
#   2. 可退：任何被覆盖的文件先存到 /var/lib/dby/backup/<时间戳>/，
#      路径结构原样保留，`dby-setup --undo <时间戳>` 能整体退回。
#   3. 不猜：装完不自己宣布"完美"，最后一步一定跑 dby-selfcheck 拿实据。
#
# 自解压：本文件末尾可以带一段 tar.gz 载荷。检测到自己是 .run 形态
# （尾部有 __DBY_PAYLOAD_BELOW__ 标记）时，先解到临时目录再以 --bundle 递归。
set -u

PAYLOAD_MARK=__DBY_PAYLOAD_BELOW__
SELF=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")
BUNDLE=''
DRY=0
REPAIR=1
SOUND=0
RESTORE_ONLY=0
FORCE=0
UNDO=''

BKROOT=/var/lib/dby/backup
STAMP=$(date '+%Y%m%d-%H%M%S')

while [ $# -gt 0 ]; do
	case "$1" in
	--bundle) BUNDLE=$2; shift 2 ;;
	--dry-run) DRY=1; shift ;;
	--no-repair) REPAIR=0; shift ;;
	--no-sound) SOUND=0; shift ;;
	--sound) SOUND=1; shift ;;
	--restore-only) RESTORE_ONLY=1; shift ;;
	--force-model) FORCE=1; shift ;;
	--undo) UNDO=$2; shift 2 ;;
	-h|--help) awk 'NR>1 && /^set -u$/{exit} NR>1' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "未知参数：$1" >&2; exit 2 ;;
	esac
done

say() { printf '%s\n' "$*"; }
hdr() { printf '\n== %s ==\n' "$*"; }
sub() { printf '  %s\n' "$*"; }

# ---- 自解压 -------------------------------------------------------------
# 尾部标记存在就把载荷解出来。
# 用 grep -abo 取标记的字节偏移，再用 tail -c 切；不要用行号 + tail -n：
# 后面的 tar.gz 是二进制，grep 会把整文件当 binary，行号不可靠，
# 而且 `grep -q` 在二进制文件上会往 stderr 吐 "binary file matches"。
if [ -z "$BUNDLE" ]; then
	off=$(grep -abo "^$PAYLOAD_MARK\$" "$SELF" 2>/dev/null | head -1 | cut -d: -f1)
	if [ -n "$off" ]; then
		start=$((off + ${#PAYLOAD_MARK} + 2))	# 跳过标记本身和它后面的换行
		TMP=$(mktemp -d /tmp/dby-setup.XXXXXX) || exit 1
		trap 'rm -rf "$TMP"' EXIT INT TERM
		tail -c +"$start" "$SELF" | tar xzf - -C "$TMP" ||
			{ echo "载荷解包失败（偏移 $start）" >&2; exit 1; }
		BUNDLE=$TMP
	fi
fi

if [ -z "$BUNDLE" ]; then
	# 目录形态：脚本放在 dist/units/ 下时，包在 dist/bundle/
	for c in "$(dirname "$SELF")/../bundle" "$(dirname "$SELF")/bundle"; do
		[ -d "$c" ] && BUNDLE=$(CDPATH= cd -- "$c" && pwd) && break
	done
fi

# ---- 桌面用户 -----------------------------------------------------------
# bundle 里的单元模板带 @DESKTOP_USER@ / @DESKTOP_UID@ 占位符，必须在安装
# 时替换。以前这里是 `install -m 644` 直拷，占位符原样落盘，matepad-cctd
# 一启动就 217/USER（Failed to determine user credentials），**每台机器上
# 那个单元都是坏的**（2026-11-18 实测本机 User=@DESKTOP_USER@ 一直没替换）。
# 和 dist/install.sh 用同一套探测逻辑，保持两边行为一致。
DESKTOP_USER=${DBY_DESKTOP_USER:-${SUDO_USER:-}}
if [ -z "$DESKTOP_USER" ] || [ "$DESKTOP_USER" = root ]; then
	DESKTOP_USER=$(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}')
fi
DESKTOP_UID=$(id -u "$DESKTOP_USER" 2>/dev/null || true)

# ---- undo ---------------------------------------------------------------
if [ -n "$UNDO" ]; then
	d=$BKROOT/$UNDO
	[ -d "$d" ] || { echo "没有这个备份：$d" >&2; exit 1; }
	say "从 $d 退回"
	(cd "$d" && find . -type f -o -type l) | while read -r f; do
		t=${f#.}
		case "$t" in
		*.dby-new) rm -f "/${t%.dby-new}"; continue ;;
		esac
		mkdir -p "$(dirname "/$t")"
		cp -a "$d/$f" "/$t"
	done
	systemctl daemon-reload 2>/dev/null
	say "已退回。若涉及内核/驱动，需重启生效。"
	exit 0
fi

[ -d "$BUNDLE" ] || { echo "找不到包目录（用 --bundle 指定）" >&2; exit 1; }
BUNDLE=$(CDPATH= cd -- "$BUNDLE" && pwd)

if [ "$DRY" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
	echo "需要 root：sudo $0" >&2
	exit 1
fi

# ---- 前置检查 -----------------------------------------------------------
hdr "前置检查"

model=''
for f in /proc/device-tree/model /proc/device-tree/compatible; do
	[ -r "$f" ] || continue
	v=$(tr -d '\000' <"$f")
	case "$v" in
	*dby-w09*|*DBY-W09*) model=$v; break ;;
	esac
	[ -z "$model" ] && model=$v
done
case "$model" in
*[Dd][Bb][Yy]-[Ww]09*) sub "机型：$model" ;;
'') sub "读不到设备树 model —— 可能不在设备上运行" ;;
*) sub "机型：$model"
	if [ "$FORCE" -eq 0 ]; then
		say "  这不像 DBY-W09。继续会在错误的硬件上装 DPCM 路由和面板参数。"
		say "  确认硬件就是它、只是 model 字符串没对上，加 --force-model 再跑。"
		exit 1
	fi
	say "  已加 --force-model，继续。" ;;
esac

krel=$(uname -r)
sub "内核：$krel"
case "$krel" in
7.*) : ;;
*) sub "注意：这套东西是为 7.x 内核的 DTB/驱动配的，其它版本可能不适用" ;;
esac

# 关键节点：没有它们说明根本还是鸿蒙或其它系统
missing=''
for p in /proc/device-tree /sys/class/drm /sys/bus/platform/drivers; do
	[ -e "$p" ] || missing="$missing $p"
done
[ -n "$missing" ] && { echo "缺少系统节点：$missing" >&2; exit 1; }

# 内核侧的东西本包不带（那是 FIT/DTB，只能刷机），但必须一眼看出缺什么，
# 否则用户会以为"脚本跑完了就是好了"，然后在没有 WiFi 的系统上找不出原因。
hdr "内核与固件"
KPROB=0
chk() { # 判定文案 说明
	if [ "$1" -eq 1 ]; then
		sub "$2"
	else
		sub "缺：$2"
		KPROB=$((KPROB + 1))
	fi
}

n=0
for f in /lib/firmware/qcom/sm8250/adsp.mbn /lib/firmware/qcom/sm8250/adsp.mbn.zst; do
	[ -f "$f" ] && n=1
done
chk "$n" "ADSP 固件（/lib/firmware/qcom/sm8250/adsp.mbn）"

n=0
for f in /lib/firmware/qcom/sm8250/cdsp.mbn /lib/firmware/qcom/sm8250/cdsp.mbn.zst; do
	[ -f "$f" ] && n=1
done
chk "$n" "CDSP 固件（摄像头/传感器走它）"

n=0
for f in /lib/firmware/ath11k/QCA6390/hw2.0/amss.bin /lib/firmware/ath11k/QCA6390/hw2.0/amss.bin.zst; do
	[ -f "$f" ] && n=1
done
chk "$n" "WiFi 固件（ath11k QCA6390 amss.bin）"

# 面板三档：DTB 里有 3 个 mode 才算 0014 生效
modes=$(cat /sys/class/drm/card*-DSI-1/modes 2>/dev/null | grep -c . || echo 0)
[ "$modes" -ge 3 ] && chk 1 "面板暴露 $modes 档刷新率" || chk 0 "面板只有 $modes 档（需要含 0014 的 DTB）"

# ESD 两路检测脚：驱动 probe 时会打印 monitoring N gpios。
# 不能用 dmesg —— 环形缓冲在开机几分钟后就把这行滚掉了，会误报"未挂起"。
# journalctl -k -b 0 在同一次启动内是全量的。
esdlog=$(journalctl -k -b 0 --no-pager 2>/dev/null | grep -o 'esd: monitoring [0-9]* gpios' | tail -1)
[ -z "$esdlog" ] && esdlog=$(dmesg 2>/dev/null | grep -o 'esd: monitoring [0-9]* gpios' | tail -1)
if [ -n "$esdlog" ]; then
	chk 1 "面板 ESD 监视已挂起（$esdlog）"
else
	chk 0 "面板 ESD 未挂起（需要含 0013 的内核 + dts 里的 esd-gpios，重启后确认）"
fi

if [ "$KPROB" -gt 0 ]; then
	say "  上面 $KPROB 项属于内核/设备树/固件，本包改不了。"
	say "  需要用配套的 FIT（dby-w09-kubuntu.itb）启动；换内核见 dby-rollback。"
fi

# ---- 文件安装 -----------------------------------------------------------
hdr "文件安装"

CHANGED=0
SAME=0
BK=$BKROOT/$STAMP

inst_one() { # src(相对) -> 目标绝对路径同名
	rel=$1
	src=$BUNDLE/$rel
	dst=/$rel
	[ -f "$src" ] || return 0
	if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
		SAME=$((SAME + 1))
		return 0
	fi
	CHANGED=$((CHANGED + 1))
	if [ "$DRY" -eq 1 ]; then
		printf '  [dry] %s\n' "$dst"
		return 0
	fi
	if [ -e "$dst" ]; then
		mkdir -p "$BK/$(dirname "$rel")"
		cp -a "$dst" "$BK/$rel"
	fi
	mkdir -p "$(dirname "$dst")"
	install -m 755 "$src" "$dst" 2>/dev/null || install -m 644 "$src" "$dst"
}

# 目录里所有普通文件；systemd 单元要保持 644，脚本保持 755。
# 一律用 find 遍历包目录，不能靠 shell 通配符——那按 cwd 展开，和包在哪无关。
for rel in $(cd "$BUNDLE" && find usr/local/bin usr/local/sbin usr/local/libexec \
	usr/local/lib/matepad usr/local/lib/matepad-pen usr/local/lib/linux70-touch \
	usr/local/share/matepad-sound usr/local/share/matepad -type f 2>/dev/null)
do
	case "$rel" in */__pycache__/*|*/*.pyc) continue ;; esac
	inst_one "$rel"
done

for rel in $(cd "$BUNDLE" && find etc usr/share/alsa var/lib/alsa -type f 2>/dev/null); do
	case "$rel" in
	etc/systemd/system/*)
		# 单元文件用 644，drop-in 目录里的也用 644
		src=$BUNDLE/$rel
		dst=/$rel
		# 占位符先渲染再比较/安装，否则 cmp 永远对不上、装进去的也是坏的。
		if grep -q '@DESKTOP_USER@\|@DESKTOP_UID@' "$src" 2>/dev/null; then
			if [ -z "$DESKTOP_UID" ]; then
				sub "跳过 $dst：确定不了桌面用户（可用 DBY_DESKTOP_USER=xxx 指定）"
				continue
			fi
			sed -e "s/@DESKTOP_USER@/$DESKTOP_USER/g" \
				-e "s/@DESKTOP_UID@/$DESKTOP_UID/g" "$src" > /tmp/.dby-setup-unit
			src=/tmp/.dby-setup-unit
		fi
		if [ -f "$dst" ] && cmp -s "$src" "$dst"; then SAME=$((SAME + 1)); continue; fi
		CHANGED=$((CHANGED + 1))
		[ "$DRY" -eq 1 ] && { printf '  [dry] %s\n' "$dst"; continue; }
		if [ -e "$dst" ]; then mkdir -p "$BK/$(dirname "$rel")"; cp -a "$dst" "$BK/$rel"; fi
		mkdir -p "$(dirname "$dst")"
		install -m 644 "$src" "$dst"
		;;
	*)
		inst_one "$rel"
		;;
	esac
done

if [ "$CHANGED" -eq 0 ]; then
	sub "全部 $SAME 个文件已是最新，无需写入"
else
	sub "更新 $CHANGED 个文件，$SAME 个已最新"
	[ "$DRY" -eq 0 ] && sub "旧文件备份在 $BK"
fi

[ "$RESTORE_ONLY" -eq 1 ] && { hdr "只恢复 ALSA/UCM"; }

# ---- 生效 ---------------------------------------------------------------
if [ "$DRY" -eq 0 ]; then
	hdr "让改动生效"

	if [ "$CHANGED" -gt 0 ]; then
		systemctl daemon-reload
		sub "systemd 已重新加载"
		udevadm control --reload-rules 2>/dev/null && udevadm trigger 2>/dev/null
		sub "udev 规则已重新加载"
	fi

	# ALSA 存档：只在没有记录、或存档明显不对（不是 4 声道采集）时才覆盖，
	# 免得把用户自己调过的音量盖掉。
	if [ -f "$BUNDLE/var/lib/alsa/asound.state" ]; then
		need=0
		[ -f /var/lib/alsa/asound.state ] || need=1
		if [ "$need" -eq 0 ]; then
			grep -q 'TX DEC0 MUX' /var/lib/alsa/asound.state 2>/dev/null || need=1
		fi
		if [ "$need" -eq 1 ]; then
			[ -f /var/lib/alsa/asound.state ] && {
				mkdir -p "$BK/var/lib/alsa"
				cp -a /var/lib/alsa/asound.state "$BK/var/lib/alsa/" 2>/dev/null
			}
			install -m 644 "$BUNDLE/var/lib/alsa/asound.state" /var/lib/alsa/asound.state
			alsactl restore 2>/dev/null
			sub "ALSA 路由存档已恢复（4 声道采集）"
		else
			sub "ALSA 存档已有 4 声道路由，保持不动"
		fi
	fi

	# 服务启用顺序：先底层，再上层，最后界面。只 enable 不 restart，
	# 已经 active 的绝不重启——matepad-volkeys 重启会丢 EVIOCGRAB，笔会短暂失联。
	hdr "启用服务"
	for u in \
		dby-adsp dby-usb-rescue matepad-sensord matepad-tfa9874 matepad-chargeled-linux70 \
		dby-late-bringup matepad-cam-rebind matepad-cam-setup matepad-pen \
		matepad-cctd matepad-charge-limit matepad-charged matepad-hwclock \
		matepad-typing-watch matepad-volkeys matepad-dp-recover \
		dby-boot-marker
	do
		[ -f "/etc/systemd/system/$u.service" ] || continue
		en=$(systemctl is-enabled "$u" 2>/dev/null)
		ac=$(systemctl is-active "$u" 2>/dev/null)
		if [ "$en" = enabled ] && { [ "$ac" = active ] || [ "$ac" = activating ]; }; then
			continue
		fi
		systemctl enable "$u" >/dev/null 2>&1
		case "$ac" in
		active|activating) sub "$u 已启用（运行中，不重启）" ;;
		*)
			systemctl start "$u" >/dev/null 2>&1
			sub "$u 已启用"
			;;
		esac
	done
	# /mnt/harmony 的自动挂载用 dby-harmony-mount.service（不是 .mount 单元）：
	# .mount 的 What= 是 by-uuid 路径时 systemd 会给设备单元加隐式 Requires，
	# 开机那一刻内部 UFS 还没枚举完，必然 dependency failed。
	if [ -f /etc/systemd/system/dby-harmony-mount.service ]; then
		[ "$(systemctl is-enabled dby-harmony-mount.service 2>/dev/null)" = enabled ] ||
			systemctl enable dby-harmony-mount.service >/dev/null 2>&1
		sub "dby-harmony-mount 已启用（只读挂 /mnt/harmony）"
	fi
	# 收敛不挂开机自启。装完这一遍（下面的「收敛修复」）就是唯一一次自动修复，
	# 之后再开机不会重复跑——每次开机去"修"只会和正常的异步 probe 抢设备。
	if [ -f /etc/systemd/system/dby-repair.timer ] &&
	   [ "$(systemctl is-enabled dby-repair.timer 2>/dev/null)" = enabled ]; then
		systemctl disable dby-repair.timer >/dev/null 2>&1
		sub "dby-repair.timer 已关掉（不再每次开机自动收敛）"
	fi
	systemctl daemon-reload
fi

# ---- 收敛 ---------------------------------------------------------------
if [ "$REPAIR" -eq 1 ] && [ "$DRY" -eq 0 ] && [ "$RESTORE_ONLY" -eq 0 ] && [ -x /usr/local/sbin/dby-repair ]; then
	hdr "收敛修复"
	/usr/local/sbin/dby-repair 2>&1 | tail -3
fi

# ---- 自检 ---------------------------------------------------------------
if [ "$RESTORE_ONLY" -eq 0 ] && [ "$DRY" -eq 0 ] && [ -x /usr/local/sbin/dby-selfcheck ]; then
	hdr "自检"
	if [ "$SOUND" -eq 1 ]; then
		/usr/local/sbin/dby-selfcheck --full --sound
	else
		# 默认不打开功放：深夜跑一次脚本不该把全家吵醒。
		/usr/local/sbin/dby-selfcheck --full
	fi
fi

hdr "完成"
if [ "$DRY" -eq 1 ]; then
	say "空跑结束，没有写入任何文件，也没有开流自检。"
	say "去掉 --dry-run 才会真正执行。"
	exit 0
fi
if [ "$CHANGED" -eq 0 ]; then
	say "本机已经是最新状态，没有写入任何文件。"
else
	say "改动了 $CHANGED 个文件。要整体退回：dby-setup --undo $STAMP"
fi
say "涉及内核/DTB/固件的改动需要重启才生效。"
exit 0
