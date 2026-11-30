#!/bin/sh
# dby-rollback —— 启动镜像的快照与回退
#
# 背景：这台机器改内核的方式是「编 Image → 打 FIT → 覆盖 /dby-w09-kubuntu.itb」。
# U-Boot 只认那一个路径（/boot/extlinux/extlinux.conf 里的 KERNEL 行），
# 所以覆盖成功与否，只有下次重启才知道。改坏了就起不来，而且内核 panic 后
# 会按 panic=10 反复重启，人只能拔卡插电脑。
#
# 现状（2026-11-18 之前）是手工 `cp x.itb x.itb.prev13`：命名随意、没有校验、
# 没有记录哪个能启动、也不知道一共有几个，时间一长就分不清。
#
# 这个工具把它变成有元数据的快照：
#   /var/lib/dby/snapshots/<id>.itb    实际镜像（20 MB 一个）
#   /var/lib/dby/snapshots/index.tsv   一张表：id / 时间 / 内核版本 / md5 / 状态
#
# 状态的含义：
#   testing  刚部署，还没确认能启动
#   good     至少成功启动过一次（由 dby-boot-marker 在开机 60 s 后写入）
#   bad      人工标记为坏（--mark-bad）
#   unknown  从旧的手工备份导入，没有证据
#
# 用法：
#   dby-rollback                    列出快照（当前那个前面有 *）
#   dby-rollback --save [备注]       把当前 /dby-w09-kubuntu.itb 存成快照
#   dby-rollback --import <文件>     把历史手工备份纳管（用文件 mtime 当时间）
#   dby-rollback --to <id|序号>      回退到指定快照
#   dby-rollback --auto              回退到最近一个 good
#   dby-rollback --mark-bad [id]     标记为坏（默认当前）
#   dby-rollback --verify            逐个校验 md5
#   dby-rollback --prune <N>         只保留最近 N 个（good 永不删，除非 --force）
#
# 注意：回退需要重启才生效。工具会写清楚这一点，不会自动重启。
set -u

CUR=/dby-w09-kubuntu.itb
DIR=${DBY_SNAPSHOT_DIR:-/var/lib/dby/snapshots}
IDX=$DIR/index.tsv
LOCK=$DIR/.lock

KEEP_DEFAULT=6

die() { echo "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "需要 root：sudo $0"

# ------ 元数据读写 ------
# TSV 列：id  created  kernel  md5  size  state  note  boots
# 用 TSV 而不是 JSON：不需要 python/jq，busybox 也能处理，人眼也看得懂。
init_store() {
	mkdir -p "$DIR" || die "建不了 $DIR"
	[ -f "$IDX" ] || printf '#id\tcreated\tkernel\tmd5\tsize\tstate\tnote\tboots\n' >"$IDX"
}

kernel_of() { # fit -> 内核版本
	# FIT 里的 kernel 是 gzip 压缩的 Image，strings 搜 "Linux version" 是空的；
	# 搜「看起来像版本号的短串」只会撞到压缩数据里的噪声——第一次实现就这样
	# 把 7.2.10 认成了 7.0.3z，快照名字跟着全是错的。
	#
	# 唯一可靠的来源是 uname，而它只对「正在运行的那个」成立。所以：
	#   正在运行的镜像 → uname -r
	#   其它快照     → 调用方用 DBY_KERNEL 指定，否则 unknown
	if [ -n "${DBY_KERNEL:-}" ]; then printf '%s' "$DBY_KERNEL"; return; fi
	if [ -f "$CUR" ] && [ -n "$1" ] &&
	   [ "$(md5sum "$1" 2>/dev/null | awk '{print $1}')" = "$(md5sum "$CUR" 2>/dev/null | awk '{print $1}')" ]; then
		uname -r
		return
	fi
	printf 'unknown'
}

cur_md5() { md5sum "$CUR" 2>/dev/null | awk '{print $1}'; }

find_row_by_md5() { awk -F'\t' -v m="$1" '$4 == m {print $1; exit}' "$IDX" 2>/dev/null; }

row_field() { # id field-index
	awk -F'\t' -v i="$1" -v f="$2" '$1 == i {print $f; exit}' "$IDX" 2>/dev/null
}

set_row_field() { # id field-index value
	awk -F'\t' -v i="$1" -v f="$2" -v v="$3" -v OFS='\t' '
		$1 == i { $f = v } { print }' "$IDX" >"$IDX.tmp" &&
		mv -f "$IDX.tmp" "$IDX"
}

# ------ --save ------
do_save() {
	note=${1:-}
	[ -f "$CUR" ] || die "没有 $CUR，无从备份"
	init_store
	md5=$(cur_md5)
	[ -n "$md5" ] || die "算不出 $CUR 的 md5"

	old=$(find_row_by_md5 "$md5")
	if [ -n "$old" ]; then
		# 同一个镜像已经存过了，只更新时间戳，不重复占 20 MB。
		set_row_field "$old" 2 "$(date '+%F %T')"
		printf '已存在同内容快照：%s（刷新了时间，未重复存储）\n' "$old"
		return 0
	fi

	k=$(kernel_of "$CUR")
	id=$(date '+%Y%m%d-%H%M%S')-$(printf '%s' "$k" | tr -c '0-9A-Za-z.\n' '_')-$(printf '%s' "$md5" | cut -c1-8)
	size=$(stat -c %s "$CUR" 2>/dev/null || echo 0)

	cp -f "$CUR" "$DIR/$id.itb" || die "复制失败"
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$id" "$(date '+%F %T')" "$k" "$md5" "$size" testing "${note:--}" 0 >>"$IDX"
	printf '已保存快照 %s（内核 %s，%s 字节）\n' "$id" "$k" "$size"
}

# ------ --import ------
# 把历史遗留的手工备份（dby-w09-kubuntu.itb.prev13 这种）纳管。
# 用源文件的 mtime 当创建时间，这样列表排序反映的是真实的部署先后，
# 而不是「我什么时候想起来导入的」。
do_import() {
	src=${1:-}
	[ -n "$src" ] || die '需要指定文件：--import /path/to/x.itb'
	[ -f "$src" ] || die "找不到 $src"
	init_store
	md5=$(md5sum "$src" | awk '{print $1}')
	[ -n "$md5" ] || die "算不出 $src 的 md5"

	old=$(find_row_by_md5 "$md5")
	if [ -n "$old" ]; then
		printf '内容相同的快照已存在：%s（未重复导入）\n' "$old"
		return 0
	fi

	k=$(kernel_of "$src")
	stamp=$(date -r "$src" '+%Y%m%d-%H%M%S' 2>/dev/null || date '+%Y%m%d-%H%M%S')
	created=$(date -r "$src" '+%F %T' 2>/dev/null || date '+%F %T')
	id=$stamp-$(printf '%s' "$k" | tr -c '0-9A-Za-z.\n' '_')-$(printf '%s' "$md5" | cut -c1-8)

	# 重名说明同一秒导入了两个不同内容——加后缀避免互相覆盖。
	n=1
	while [ -e "$DIR/$id.itb" ]; do id=${id%-*}-$(printf '%s' "$md5" | cut -c1-8)-$n; n=$((n+1)); done

	cp -f "$src" "$DIR/$id.itb" || die "复制失败"
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$id" "$created" "$k" "$md5" "$(stat -c %s "$src")" unknown \
		"导入自 $(basename "$src")" 0 >>"$IDX"
	printf '已导入 %s → %s（%s）\n' "$(basename "$src")" "$id" "$created"
}

# ------ --list ------
do_list() {
	init_store
	md5=$(cur_md5)
	printf '当前镜像：%s（%s）\n' "$CUR" "${md5:-不存在}"
	echo
	# 表头用英文：printf 按字符数补宽，中文按字节算会让每个列头往后偏，
	# 之前用「时间/内核/状态」时整张表都是错位的。
	printf '%s %-3s %-39s %-19s %-10s %-8s %s\n' '' '#' ID CREATED KERNEL STATE NOTE
	sorted_rows |
	while IFS='	' read -r id created k m size state note boots; do
		[ -n "$id" ] || continue
		mark=' '
		[ "$m" = "$md5" ] && mark='*'
		n=$((n + 1))
		printf '%s %-3s %-39s %-19s %-10s %-8s %s\n' "$mark" "$n" "$id" "$created" "$k" "$state" "$note"
	done
	echo
	printf '共 %d 个快照，占用 %s\n' \
		"$(( $(grep -c . "$IDX" 2>/dev/null || echo 1) - 1 ))" \
		"$(du -sh "$DIR" 2>/dev/null | awk '{print $1}')"
}

# 列表和「按序号选」必须用同一个排序，否则表里第 3 行和 --to 3 指的不是同一个东西。
sorted_rows() { tail -n +2 "$IDX" 2>/dev/null | sort -t'	' -k2,2r; }

resolve_id() { # 支持序号（按列表顺序，从 1 开始）或完整 id
	want=$1
	[ -f "$DIR/$want.itb" ] && { printf '%s' "$want"; return 0; }
	sorted_rows | awk -F'\t' -v n="$want" '{ c++; if (c == n) { print $1; exit } }'
}

do_rollback() {
	target=$1
	init_store
	[ -n "$target" ] || die '需要指定快照：--to <id|序号> 或 --auto'

	if [ "$target" = 'auto' ]; then
		# 只认 good，且必须是能读出来的文件。
		target=$(awk -F'\t' '$6 == "good" {print $1}' "$IDX" | tail -1)
		[ -n "$target" ] || die '没有任何标记为 good 的快照。先成功启动一次，或用 --to 指定'
	fi

	id=$(resolve_id "$target")
	[ -n "$id" ] || die "找不到快照：$target（不带参数运行可以看列表）"
	src=$DIR/$id.itb
	[ -f "$src" ] || die "快照文件丢了：$src"

	want_md5=$(row_field "$id" 4)
	got_md5=$(md5sum "$src" | awk '{print $1}')
	[ "$want_md5" = "$got_md5" ] || die "快照 $id 的 md5 不符（期望 $want_md5，实际 $got_md5）—— 文件已损坏，拒绝回退"

	# 回退前先把「现在这个」存下来，否则回退本身就无法撤销。
	if [ -f "$CUR" ]; then
		cm=$(cur_md5)
		if [ -z "$(find_row_by_md5 "$cm")" ]; then
			cp -f "$CUR" "$DIR/rollback-backup-$(date +%s).itb"
			printf '回退前的当前镜像已另存为 rollback-backup-*.itb\n'
		fi
	fi

	cp -f "$src" "$CUR.new" || die '写入失败'
	sync
	# 用 mv 换文件，避免 U-Boot 正好读到半个文件
	mv -f "$CUR.new" "$CUR" || die '替换失败'
	sync

	printf '已回退到 %s（%s，内核 %s）\n' "$id" "$(row_field "$id" 2)" "$(row_field "$id" 3)"
	printf '** 需要重启才生效：systemctl reboot **\n'
}

do_mark_bad() {
	init_store
	id=${1:-$(find_row_by_md5 "$(cur_md5)")}
	[ -n "$id" ] || die '当前镜像没有对应快照，先 --save'
	set_row_field "$id" 6 bad
	printf '已标记 %s 为 bad\n' "$id"
}

do_verify() {
	init_store
	bad=0
	total=0
	awk -F'\t' 'NR > 1 {print $1 "\t" $4}' "$IDX" | while IFS='	' read -r id m; do
		[ -n "$id" ] || continue
		total=$((total + 1))
		f=$DIR/$id.itb
		if [ ! -f "$f" ]; then
			printf '[缺失] %s\n' "$id"
			continue
		fi
		g=$(md5sum "$f" | awk '{print $1}')
		if [ "$g" = "$m" ]; then printf '[ OK ] %s\n' "$id"
		else printf '[损坏] %s（期望 %s，实际 %s）\n' "$id" "$m" "$g"; fi
	done
}

do_prune() {
	n=${1:-$KEEP_DEFAULT}
	init_store
	case "$n" in ''|*[!0-9]*) die '--prune 需要一个数字' ;; esac
	cur=$(cur_md5)
	# 按时间从新到旧编号，保留前 n 个；good 与当前正在用的永不删。
	tmp=$IDX.prune
	head -1 "$IDX" >"$tmp"
	tail -n +2 "$IDX" | sort -t'	' -k2,2r |
		awk -F'\t' -v n="$n" -v cur="$cur" '
			{ c++; if (c <= n || $4 == cur || $6 == "good") print }
		' | sort -t'	' -k2,2 >>"$tmp"
	mv -f "$tmp" "$IDX"

	# 删掉不在表里的文件
	for f in "$DIR"/*.itb; do
		[ -f "$f" ] || continue
		base=$(basename "$f" .itb)
		grep -q "^$base	" "$IDX" || { rm -f "$f"; printf '删除 %s\n' "$base"; }
	done
	printf '已整理，保留最近 %s 个（good 与当前使用的除外）\n' "$n"
}

# ------ main ------
init_store
case "${1:---list}" in
--list|-l) do_list ;;
--save|-s) shift; do_save "${1:-}" ;;
--import) shift; do_import "${1:-}" ;;
--to) shift; do_rollback "${1:-}" ;;
--auto) do_rollback auto ;;
--mark-bad) shift; do_mark_bad "${1:-}" ;;
--verify) do_verify ;;
--prune) shift; do_prune "${1:-}" ;;
-h|--help)
	sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'
	;;
*)
	echo "未知参数：$1（--help 看用法）" >&2
	exit 2
	;;
esac
