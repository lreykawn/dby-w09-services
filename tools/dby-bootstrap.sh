#!/bin/sh
# dby-bootstrap.sh —— 把本机 OEM 固件提取到 /lib/firmware
#
# 这些固件（adsp/slpi/venus/a650_zap）是随设备个体走的厂商二进制，不能随
# 镜像分发。所以新机器不是"装一个包"，而是从它自己的 modem 分区里读出来。
#
# 用法：
#   ./dby-bootstrap.sh list                     打印清单
#   ./dby-bootstrap.sh check [目录]             只校验，不动文件
#   ./dby-bootstrap.sh install                  自动挂 modem 分区提取
#   ./dby-bootstrap.sh install --from DIR       从已解开的固件目录提取
#   ./dby-bootstrap.sh install --dry-run        只报告会做什么
#
# 目标目录默认 /lib/firmware/qcom/sm8250/huawei/dby-w09，
# 可用 DBY_FW_DEST 覆盖。
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
MANIFEST=${DBY_FW_MANIFEST:-$HERE/firmware-manifest.tsv}
DEST_FW=${DBY_FW_DEST:-/lib/firmware/qcom/sm8250/huawei/dby-w09}
MODEM_PART=${DBY_MODEM_PART:-/dev/disk/by-partlabel/modem}

TAB=$(printf '\t')
MNT=

cleanup() {
	if [ -n "$MNT" ]; then
		umount "$MNT" 2>/dev/null || true
		rmdir "$MNT" 2>/dev/null || true
	fi
}
trap cleanup EXIT HUP INT TERM

die() {
	printf '%s\n' "$*" >&2
	exit 1
}

md5of() {
	md5sum "$1" 2>/dev/null | cut -d' ' -f1
}

need_manifest() {
	[ -r "$MANIFEST" ] || die "找不到固件清单：$MANIFEST（应与本脚本同目录）"
}

# 只读挂载 modem 分区，成功则把挂载点写入 $MNT
mount_modem() {
	[ -e "$MODEM_PART" ] || return 1
	MNT=$(mktemp -d 2>/dev/null) || return 1
	if ! mount -t vfat -o ro "$MODEM_PART" "$MNT" 2>/dev/null; then
		rmdir "$MNT" 2>/dev/null || true
		MNT=
		return 1
	fi
	[ -d "$MNT/image" ] || return 1
	return 0
}

cmd_list() {
	need_manifest
	printf '%-16s %10s  %-8s %s\n' 文件 字节 来源 说明
	while IFS=$TAB read -r name size md5 src note; do
		case "$name" in ''|\#*) continue ;; esac
		printf '%-16s %10s  %-8s %s\n' "$name" "$size" "$src" "$note"
	done < "$MANIFEST"
}

# 统计 DEST 里的现状，$1 为可选目录
scan_state() {
	dir=${1:-$DEST_FW}
	have=0
	miss=0
	bad=0
	misslist=
	badlist=
	while IFS=$TAB read -r name size md5 src note; do
		case "$name" in ''|\#*) continue ;; esac
		target=$dir/$name
		if [ ! -f "$target" ]; then
			miss=$((miss + 1))
			misslist="$misslist $name"
		elif [ "$(md5of "$target")" = "$md5" ]; then
			have=$((have + 1))
		else
			bad=$((bad + 1))
			badlist="$badlist $name"
		fi
	done < "$MANIFEST"
}

cmd_check() {
	need_manifest
	scan_state "${1:-$DEST_FW}"
	echo "目标目录：${1:-$DEST_FW}"
	echo "  校验通过 $have"
	[ "$bad" -eq 0 ] || echo "  校验不符 $bad:$badlist"
	[ "$miss" -eq 0 ] || echo "  缺失     $miss:$misslist"
	[ "$bad" -eq 0 ] && [ "$miss" -eq 0 ]
}

cmd_install() {
	need_manifest
	src=
	dry=0

	while [ $# -gt 0 ]; do
		case "$1" in
		--from) [ $# -ge 2 ] || die "--from 需要一个目录"; src=$2; shift 2 ;;
		--from=*) src=${1#--from=}; shift ;;
		--dry-run) dry=1; shift ;;
		--dest) [ $# -ge 2 ] || die "--dest 需要一个目录"; DEST_FW=$2; shift 2 ;;
		*) die "未知参数：$1" ;;
		esac
	done

	# 没给目录就自己从 modem 分区挂出来
	if [ -z "$src" ]; then
		echo "未指定 --from，尝试挂载 $MODEM_PART"
		if [ "$(id -u)" -ne 0 ]; then
			die "挂载分区需要 root，请用 sudo 运行，或先手工解出固件再用 --from"
		fi
		mount_modem || die "无法只读挂载 $MODEM_PART（vfat）。请确认分区存在，或用 --from 指定已解开的目录"
		src=$MNT/image
		echo "已挂载：$MNT/image"
	fi

	# 允许直接指向 image/ 的上级目录
	if [ ! -f "$src/adsp.mdt" ] && [ -f "$src/image/adsp.mdt" ]; then
		src=$src/image
	fi
	[ -d "$src" ] || die "源目录不存在：$src"

	if [ "$dry" -eq 0 ]; then
		mkdir -p "$DEST_FW"
		[ -w "$DEST_FW" ] || die "没有写权限：$DEST_FW"
	fi

	installed=0
	skipped=0
	absent=0
	junk=0
	absentlist=
	junklist=

	while IFS=$TAB read -r name size md5 src_kind note; do
		case "$name" in ''|\#*) continue ;; esac
		target=$DEST_FW/$name
		source=$src/$name

		if [ -f "$target" ] && [ "$(md5of "$target")" = "$md5" ]; then
			skipped=$((skipped + 1))
			continue
		fi

		if [ ! -f "$source" ]; then
			absent=$((absent + 1))
			absentlist="$absentlist $name($src_kind)"
			continue
		fi

		if [ "$dry" -eq 0 ]; then
			cp -f "$source" "$target.tmp"
			mv -f "$target.tmp" "$target"
		fi

		# 从 vfat 读出来的文件要按十进制校验；md5 一致才算成功
		if [ "$dry" -eq 0 ] && [ "$(md5of "$target")" != "$md5" ]; then
			junk=$((junk + 1))
			junklist="$junklist $name"
			rm -f "$target"
			continue
		fi
		installed=$((installed + 1))
		printf '  装入 %s\n' "$name"
	done < "$MANIFEST"

	printf '\n新装入 %s，已存在 %s，源中缺少 %s，校验不符 %s\n' \
		"$installed" "$skipped" "$absent" "$junk"

	[ "$junk" -eq 0 ] || {
		printf '校验不符（已删除）：%s\n' "$junklist" >&2
		printf '同一个 modem 分区的文件 md5 不符，说明读到了损坏的数据，重挂一次再试。\n' >&2
		return 1
	}

	[ "$absent" -eq 0 ] && return 0

	printf '\n这些文件在来源里没有：%s\n' "$absentlist" >&2
	printf '其中标 unknown 的（a650_zap 一族）不在 modem 分区里，需要从原厂固件包取得：\n' >&2
	printf '  目标目录：%s\n' "$DEST_FW" >&2
	printf '  取得后重跑：%s check\n' "$0" >&2
	printf '\n注：上游 linux-firmware 也带一个 a650_zap.mbn，但与本机 OEM 版 md5 不同\n' >&2
	printf '    （上游 22d41ed3…，本机 69727537…）。先用 OEM 版；缺它 GPU 可能起不来。\n' >&2
	return 1
}

main() {
	cmd=${1:-check}
	[ $# -gt 0 ] && shift
	case "$cmd" in
	list) cmd_list ;;
	check) cmd_check "$@" ;;
	install) cmd_install "$@" ;;
	-h|--help|help)
		sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
		;;
	*) die "未知子命令：$cmd（可用 list / check / install）" ;;
	esac
}

main "$@"
