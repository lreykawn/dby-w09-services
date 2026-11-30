#!/bin/sh
# mk-bundle.sh —— 把 units/ 与已有 bundle/ 打成单文件自解压 dby-setup.run
#
# 用法：
#   ./mk-bundle.sh                 用现有 bundle/ 打包
#   ./mk-bundle.sh --refresh       先从设备重新抓一遍 bundle/ 再打包
#   ./mk-bundle.sh --host root@IP  指定设备（默认 192.168.1.X）
#
# 产物：dist/dby-setup.run（可直接 scp 到平板执行）
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
HOST=${DBY_HOST:-root@192.168.1.X}
REFRESH=0

while [ $# -gt 0 ]; do
	case "$1" in
	--refresh) REFRESH=1; shift ;;
	--host) HOST=$2; shift 2 ;;
	-h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "未知参数：$1" >&2; exit 2 ;;
	esac
done

BUNDLE=$HERE/bundle
OUT=$HERE/dby-setup.run
MARK=__DBY_PAYLOAD_BELOW__

if [ "$REFRESH" -eq 1 ]; then
	echo "从 $HOST 重新抓取定制层"
	rm -rf "$BUNDLE"; mkdir -p "$BUNDLE/etc/systemd/system"

	# 系统配置与工具（在远端打包，本地解包）
	# 必须一次 tar 打完：两段 gzip 串在一条管道里，tar 读到第一个归档结束标记
	# 就停了，第二段会被静默丢弃。
	ssh -o BatchMode=yes -o StrictHostKeyChecking=no "$HOST" '
		cd / && tar czf - \
		usr/local/bin usr/local/sbin usr/local/libexec \
		usr/local/lib/matepad usr/local/lib/matepad-pen usr/local/lib/linux70-touch \
		usr/local/share/matepad-sound usr/local/share/matepad/boot-linux.sh \
		etc/udev/rules.d/60-matepad-ddc.rules etc/udev/rules.d/61-matepad-flashlight.rules \
		etc/udev/rules.d/61-matepad-pen-hidraw.rules etc/udev/rules.d/70-matepad-camera.rules \
		etc/udev/rules.d/79-matepad-pen-hog.rules \
		etc/udev/rules.d/70-mt5727-bt-link.rules \
		etc/udev/rules.d/90-dby-hide-internal-ufs.rules \
		usr/share/alsa/ucm2/conf.d/sm8250 \
		var/lib/alsa/asound.state \
		etc/modprobe.d/novatek-n9z.conf etc/modprobe.d/nt36523-thp.conf \
		etc/modules-load.d/dby-modules.conf etc/modules-load.d/nt36523-thp.conf \
		etc/sysctl.d/99-docker.conf etc/sysctl.d/10-map-count.conf \
		etc/security/limits.d/26-matepad-realtime.conf \
		etc/docker/daemon.json etc/polkit-1/rules.d/50-matepad-sleep.rules \
		etc/NetworkManager/conf.d/default-wifi-powersave-on.conf \
		etc/systemd/system/dby-adsp.service etc/systemd/system/dby-boot-marker.service \
		etc/systemd/system/dby-late-bringup.service etc/systemd/system/hexagonrpcd-sdsp.service \
		etc/systemd/system/linux70-diag.service etc/systemd/system/linux70-touch.service \
		etc/systemd/system/matepad-autobright.service etc/systemd/system/matepad-cam-rebind.service \
		etc/systemd/system/matepad-cam-setup.service etc/systemd/system/matepad-cctd.service \
		etc/systemd/system/matepad-charge-limit.service etc/systemd/system/matepad-charged.service \
		etc/systemd/system/matepad-chargeled-linux70.service etc/systemd/system/matepad-device-setup.service \
		etc/systemd/system/matepad-dp-recover.service etc/systemd/system/matepad-hwclock.service \
		etc/systemd/system/matepad-pen.service etc/systemd/system/matepad-sensord.service \
		etc/systemd/system/matepad-tfa9874.service etc/systemd/system/matepad-tray-relayout.service \
		etc/systemd/system/matepad-typing-watch.service etc/systemd/system/matepad-volkeys.service \
		etc/systemd/system/mt5727-bt-link.service etc/systemd/system/nt36523-bind.service \
		etc/systemd/system/bluetooth.service.d etc/systemd/system/matepad-volkeys.service.d \
		etc/systemd/system/oem-config.service.d etc/systemd/system/power-profiles-daemon.service.d \
		etc/systemd/system/serial-getty@ttyGS0.service.d etc/systemd/system/systemd-suspend.service.d \
		etc/systemd/system/user@.service.d \
		2>/dev/null' | tar xzf - -C "$BUNDLE" ||
		{ echo "抓取失败：先确认能 ssh $HOST" >&2; exit 1; }

	# 抓回来的是**已渲染**的单元（User=reykawn、uid=1000 之类写死的值）。
	# 模板必须以 units/ 下带占位符的那份为准，否则这个包拿到别的机器上装，
	# 会把本机的用户名硬编码进去，服务照样起不来。
	for t in matepad-cctd.service; do
		if [ -f "$HERE/units/$t" ] && grep -q '@DESKTOP_USER@' "$HERE/units/$t"; then
			cp "$HERE/units/$t" "$BUNDLE/etc/systemd/system/$t"
			echo "  已把 $t 还原成占位符模板"
		fi
	done
fi

if [ ! -d "$BUNDLE" ] || [ -z "$(ls -A "$BUNDLE" 2>/dev/null)" ]; then
	echo "bundle/ 为空。用 --refresh 从设备抓取，或手动准备。" >&2
	exit 1
fi

# 剔除编辑器/备份残留：它们会被当成"要安装的文件"污染目标机。
find "$BUNDLE" \( -name '*.bak*' -o -name '*.orig' -o -name '__pycache__' -o -name '*.pyc' \) \
	-exec rm -rf {} + 2>/dev/null || true

# 仓库里的 units/ 是"我们这层"的权威来源，必须覆盖快照。
# 否则新写的单元（如 dby-repair.timer）永远进不了包——快照来自设备，
# 而设备上还没有它，形成鸡生蛋。
for f in "$HERE"/units/*.service "$HERE"/units/*.timer "$HERE"/units/*.mount; do
	[ -f "$f" ] || continue
	mkdir -p "$BUNDLE/etc/systemd/system"
	install -m 644 "$f" "$BUNDLE/etc/systemd/system/$(basename "$f")"
done
# dby-data 没有扩展名，不会被下面 *.sh 的 glob 命中，单独处理。
if [ -f "$HERE/units/dby-data" ]; then
	mkdir -p "$BUNDLE/usr/local/sbin"
	install -m 755 "$HERE/units/dby-data" "$BUNDLE/usr/local/sbin/dby-data"
fi
for f in "$HERE"/units/*.sh; do
	[ -f "$f" ] || continue
	n=$(basename "$f" .sh)
	case "$n" in
	# dby-setup 是入口本身，靠 .run 自解压分发；装成裸脚本会找不到载荷。
	dby-setup) continue ;;
	# 探针按约定装在 libexec，被 systemd-suspend 的 ExecStartPre 调用。
	dby-suspend-probe)
		mkdir -p "$BUNDLE/usr/local/libexec"
		install -m 755 "$f" "$BUNDLE/usr/local/libexec/dby-suspend-probe"
		continue
		;;
	esac
	mkdir -p "$BUNDLE/usr/local/sbin"
	install -m 755 "$f" "$BUNDLE/usr/local/sbin/$n"
done

echo "打包 $BUNDLE（$(find "$BUNDLE" -type f | wc -l) 个文件，$(du -sh "$BUNDLE" | awk '{print $1}')）"
{
	cat "$HERE/units/dby-setup.sh"
	printf '\n%s\n' "$MARK"
	tar czf - -C "$BUNDLE" .
} >"$OUT"

chmod 755 "$OUT"
echo "生成 $OUT（$(du -h "$OUT" | awk '{print $1}')）"
echo "部署：scp $OUT $HOST:/root/ && ssh $HOST 'sh /root/dby-setup.run'"
