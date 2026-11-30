#!/bin/sh
# dby-slot —— A/B 启动槽位：更新内核/移植层时永远留一条能回去的路
#
# 为什么需要它（跟 dby-rollback 的分工）：
#   dby-rollback 管的是「一堆历史快照」（/var/lib/dby/snapshots，20 MB 一个），
#   用来考古和精细回退；但它的回退动作要在**能启动的系统里**执行 ——
#   新内核挂住时你根本进不来，快照再多也拿不到。
#   真正能救命的是 U-Boot 侧的选择权，所以必须有固定的两个槽：
#
#     /dby-w09-kubuntu.itb     当前槽（U-Boot 的 boot_linux 读这个）
#     /dby-w09-kubuntu-a.itb   槽 A
#     /dby-w09-kubuntu-b.itb   槽 B
#     /var/lib/dby/slots.tsv   记录：哪个槽、什么内核版本、md5、状态
#
#   U-Boot 菜单（开机按住音量上/电源）里有 "Boot Linux slot A/B (rescue)" 两项，
#   直接按路径启动，不经过 slots.tsv，也不依赖任何用户态文件 —— 所以哪怕文件系统
#   被我们改坏了，这两个入口照样能用。
#
# 为什么切换用「复制 + rename」而不是直接覆盖：
#   rename(2) 在同一个 ext4 目录里是原子的。写 .new 的过程哪怕断电，目标文件也
#   还是旧的、还能启动；覆盖写则有一个「写了一半」的窗口，那个窗口里机器是砖。
#   代价是每次切换多写 33 MB（约 1–3 秒），换来「任何时刻 /dby-w09-kubuntu.itb
#   都是一个完整镜像」这条不变式。
#
# 用法：
#   dby-slot                      看当前状态（等同 status）
#   dby-slot status
#   dby-slot update <file.itb>    更新：写非活动槽 → 校验 → 切过去 → 标 testing
#   dby-slot stage <file.itb>     只写非活动槽，不切换（先备好，下次手动 activate）
#   dby-slot activate a|b|other   切到指定槽（复制 + 原子 rename）
#   dby-slot rollback             切回另一个槽（回滚）
#   dby-slot mark-good            把当前槽标成 good（dby-boot-marker 调它）
#   dby-slot verify               校验三个文件的完整性（magic / 总长 / md5）
#
# 全程不重启。切完要重启才生效：systemctl poweroff（本机 reboot 会黑屏死住），
# 再按电源键开机。起不来时：关机 → 按住音量上 + 短按电源 → 菜单选另一个槽。
set -u

CUR=/dby-w09-kubuntu.itb
SLOT_A=/dby-w09-kubuntu-a.itb
SLOT_B=/dby-w09-kubuntu-b.itb
STATE_DIR=${DBY_STATE_DIR:-/var/lib/dby}
TSV=$STATE_DIR/slots.tsv
KEEP_BACKUP=${DBY_SLOT_BACKUP:-/var/lib/dby/prev-itb}

say() { printf '%s\n' "$*"; }
die() { printf 'dby-slot: %s\n' "$*" >&2; exit 1; }
warn() { printf 'dby-slot: %s\n' "$*" >&2; }

[ "$(id -u)" -eq 0 ] || die "需要 root：sudo $0"

# ------ 基础工具 ------
file_md5() { md5sum "$1" 2>/dev/null | awk '{print $1}'; }
file_size() { stat -c %s "$1" 2>/dev/null || echo 0; }

# FIT 是展平的 DTB：头 4 字节 d00dfeed，紧接着 4 字节大端 total_size。
# 两个都对上才算「这是个能 bootm 的镜像」。只查大小或只查 magic 都不够：
# 截断的 FIT 头部仍然合法，bootm 会在解压时才炸，那时已经在重启循环里了。
fit_check() {
	_fc_f=$1
	_off=$(od -An -tx1 -N4 "$_fc_f" 2>/dev/null | tr -d ' \n')
	if [ "$_off" != "d00dfeed" ]; then
		printf '%s\n' "不是 FIT（magic=$_off，期望 d00dfeed）"
		return 1
	fi
	_tot=$(od -An -tu4 --endian=big -j4 -N4 "$_fc_f" 2>/dev/null | tr -d ' \n')
	_sz=$(file_size "$_fc_f")
	if [ -n "$_tot" ] && [ "$_tot" != "$_sz" ]; then
		printf '%s\n' "总长字段(${_tot}) 与文件大小(${_sz}) 不符 —— 文件被截断或拼错了"
		return 1
	fi
	return 0
}

# 内核版本只能"猜"或者"继承"：
#   FIT 里的 kernel 是 gzip 压缩的 Image，strings 搜不到版本串（见 dby-rollback 的教训）。
#   所以顺序是：调用方指定 > 与当前运行的镜像同 md5（那就是 uname -r）> 快照索引里同 md5 > unknown。
kernel_of() {
	_ko_f=$1
	[ -n "${FORCE_KERNEL:-}" ] && { printf '%s' "$FORCE_KERNEL"; return; }
	_ko_m=$(file_md5 "$_ko_f")
	if [ -f "$CUR" ] && [ "$_ko_m" = "$(file_md5 "$CUR")" ]; then uname -r; return; fi
	_idx=$STATE_DIR/snapshots/index.tsv
	if [ -f "$_idx" ]; then
		_k=$(awk -F'\t' -v m="$_ko_m" '$4 == m {print $3; exit}' "$_idx" 2>/dev/null)
		[ -n "$_k" ] && { printf '%s' "$_k"; return; }
	fi
	printf 'unknown'
}

init_tsv() {
	mkdir -p "$STATE_DIR" || die "建不了 $STATE_DIR"
	[ -f "$TSV" ] || printf '#slot\tmd5\tkernel\tstate\tcreated\tnote\n' >"$TSV"
}

# slots.tsv 行操作：tsv_set <slot> <md5> <kernel> <state> <note>
tsv_set() {
	init_tsv
	# ★ 变量名必须带函数前缀。POSIX sh 没有 local，之前用 _t 当临时文件，
	#   把 do_stage 的「槽名」_t 覆盖成了 /tmp/tmp.XXXX，于是提示语打出
	#   "完成：槽 /tmp/tmp.iIZW9TJAGW = ..."，人照着敲必然失败。
	_tsvtmp=$(mktemp)
	awk -F'\t' -v OFS='\t' -v s="$1" '$1 != s' "$TSV" >"$_tsvtmp" 2>/dev/null
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$(date -Iseconds)" "$5" >>"$_tsvtmp"
	mv -f "$_tsvtmp" "$TSV"
}

tsv_get() { awk -F'\t' -v s="$1" -v f="$2" '$1 == s {print $f; exit}' "$TSV" 2>/dev/null; }

# 当前槽：先看 md5 与哪个槽文件相同（这是事实），再看记录（这是历史）。
active_slot() {
	_a=""; _b=""
	[ -f "$CUR" ] || { printf 'none'; return; }
	_cm=$(file_md5 "$CUR")
	[ -f "$SLOT_A" ] && [ "$(file_md5 "$SLOT_A")" = "$_cm" ] && _a=1
	[ -f "$SLOT_B" ] && [ "$(file_md5 "$SLOT_B")" = "$_cm" ] && _b=1
	if [ -n "$_a" ] && [ -n "$_b" ]; then printf 'a+b'; return; fi   # 两个槽同内容（刚装完）
	if [ -n "$_a" ]; then printf 'a'; return; fi
	if [ -n "$_b" ]; then printf 'b'; return; fi
	printf 'none'
}

slot_path() {
	case "$1" in
	a) printf '%s' "$SLOT_A" ;;
	b) printf '%s' "$SLOT_B" ;;
	*) return 1 ;;
	esac
}

# 原子落地：先写/复制到同目录的 .new，校验，再 rename 覆盖目标。
# 任何一步失败都保留目标原文件（那是唯一能启动的东西）。
atomic_put() {  # atomic_put <源文件> <目标文件>
	_ap_src=$1; _ap_dst=$2
	_ap_tmp=$(dirname "$_ap_dst")/.$(basename "$_ap_dst").new
	rm -f "$_ap_tmp"
	cp -f "$_ap_src" "$_ap_tmp" || { rm -f "$_ap_tmp"; return 1; }
	sync
	if [ "$(file_size "$_ap_tmp")" != "$(file_size "$_ap_src")" ] ||
	   [ "$(file_md5 "$_ap_tmp")" != "$(file_md5 "$_ap_src")" ]; then
		rm -f "$_ap_tmp"; return 1
	fi
	mv -f "$_ap_tmp" "$_ap_dst" || { rm -f "$_ap_tmp"; return 1; }
	sync
	return 0
}

# ------ status ------
do_status() {
	as=$(active_slot)
	say "槽位（当前：$as）"
	printf '  %-30s %-10s %s\n' "文件" "大小" "md5"
	for f in "$CUR:current" "$SLOT_A:A" "$SLOT_B:B"; do
		p=${f%:*}; n=${f#*:}
		if [ -f "$p" ]; then
			printf '  %-30s %-10s %s\n' "$(basename "$p") [$n]" "$(file_size "$p")" "$(file_md5 "$p")"
		else
			printf '  %-30s %-10s %s\n' "$(basename "$p") [$n]" "-" "缺失"
		fi
	done
	if [ -f "$TSV" ]; then
		say ""
		say "记录（$TSV）："
		sed 's/^/  /' "$TSV"
	fi
	say ""
	say "切换后要重启才生效：systemctl poweroff，再按电源键开机"
	say "起不来：关机 → 按住音量上 + 短按电源 → 菜单选 'Boot Linux slot A/B (rescue)'"
}

# ------ stage：写非活动槽 ------
do_stage() {  # do_stage <file> [slot]
	_f=$1; _want=${2:-}
	[ -f "$_f" ] || die "没有这个文件：$_f"
	_sz=$(file_size "$_f")
	[ "$_sz" -gt 1048576 ] || die "文件只有 ${_sz} B，不可能是内核 FIT"
	_err=$(fit_check "$_f") || die "$_f 不是可启动的 FIT：$_err"

	as=$(active_slot)
	if [ -n "$_want" ]; then
		_t=$_want
	else
		# 不变量：另一个槽永远留着"上一版"。所以写到**非活动**槽。
		# a+b（刚装完，两槽同内容）时两个选择等价：统一写 b、激活 b，
		# 让 A 成为锚点 —— 也让 run boot_main || run boot_a 的兜底方向有意义。
		case "$as" in
		a) _t=b ;;
		b) _t=a ;;
		none|a+b) _t=b ;;
		esac
	fi
	_dst=$(slot_path "$_t") || die "槽名只能是 a 或 b：$_t"
	[ "$as" = "$_t" ] && warn "注意：要写的槽 $_t 当前就是活动槽（另一槽内容有问题？）"

	_m=$(file_md5 "$_f")
	if [ -f "$_dst" ] && [ "$(file_md5 "$_dst")" = "$_m" ]; then
		say "槽 $_t 已经是这个镜像（md5 $_m），跳过写入"
	else
		say "写槽 $_t：$(basename "$_f") → $_dst（$(numfmt --to=iec "$_sz" 2>/dev/null || echo "$_sz B")）"
		atomic_put "$_f" "$_dst" || die "写槽 $_t 失败（原文件未动）"
	fi
	_k=$(kernel_of "$_f")
	tsv_set "$_t" "$_m" "$_k" testing "staged from $(basename "$_f")"
	say "完成：槽 $_t = $_m（内核 $_k，state=testing）"
	say "下一步：dby-slot activate $_t"
}

# ------ activate：切到某槽 ------
do_activate() {  # do_activate a|b|other
	_w=$1
	if [ "$_w" = "other" ]; then
		case "$(active_slot)" in
		a) _w=b ;;
		b) _w=a ;;
		*) die "当前没有明确的活动槽（$(active_slot)），用 activate a|b 指定" ;;
		esac
		say "另一个槽 = $_w"
	fi
	_src=$(slot_path "$_w") || die "槽名只能是 a/b/other：$_w"
	[ -f "$_src" ] || die "槽 $_w 是空的（$ _src），先 dby-slot stage"
	fit_check "$_src" >/dev/null || die "槽 $_w 的镜像已损坏，拒绝切过去"

	_m=$(file_md5 "$_src")
	_k=$(kernel_of "$_src")     # ★ 必须在切换之前算，见下
	if [ -f "$CUR" ] && [ "$(file_md5 "$CUR")" = "$_m" ]; then
		say "当前已经是槽 $_w 的内容（md5 $_m），无需切换"
	else
		# 切换前把现在的 /dby-w09-kubuntu.itb 留一份 —— 不是给 U-Boot 用，
		# 是给「切过去发现不行、但还能启动回来」时 dby-rollback --to 用。
		if [ -f "$CUR" ]; then
			mkdir -p "$(dirname "$KEEP_BACKUP")"
			cp -f "$CUR" "$KEEP_BACKUP" 2>/dev/null || warn "备份当前镜像失败（继续）"
		fi
		say "切换：槽 $_w → $CUR（复制 + 原子 rename）"
		atomic_put "$_src" "$CUR" || die "切换失败，$CUR 未改动"
	fi
	tsv_set "$_w" "$_m" "$_k" testing "activated $(date -Iseconds)"
	say "完成：活动槽 = $_w（内核 $_k）"
	say "重启生效：systemctl poweroff，再按电源键开机"
	say "起不来：关机 → 按住音量上 + 短按电源 → 选另一槽"
}

# ------ verify ------
do_verify() {
	_bad=0
	for p in "$CUR" "$SLOT_A" "$SLOT_B"; do
		if [ ! -f "$p" ]; then
			say "$(basename "$p"): 缺失"
			[ "$p" = "$CUR" ] && _bad=1
			continue
		fi
		if _e=$(fit_check "$p"); then
			say "$(basename "$p"): OK  $(file_size "$p") B  $(file_md5 "$p")"
		else
			say "$(basename "$p"): 坏 —— $_e"
			_bad=1
		fi
	done
	# A 槽必须存在：U-Boot 的 boot_linux 兜底和菜单都指向它
	[ -f "$SLOT_A" ] || { say ""; say "警告：槽 A 缺失 —— U-Boot 的兜底路径会落空"; _bad=1; }
	return $_bad
}

# ------ mark-good ------
do_mark_good() {
	as=$(active_slot)
	case "$as" in
	a|b)
		_m=$(file_md5 "$(slot_path "$as")")
		_k=$(kernel_of "$(slot_path "$as")")
		tsv_set "$as" "$_m" "$_k" good "booted OK $(date -Iseconds)"
		say "槽 $as 标记为 good"
		;;
	*) say "当前没有明确的活动槽（$as），跳过标记" ;;
	esac
}

# ------ 参数 ------
CMD=${1:-status}
shift 2>/dev/null || true

case "$CMD" in
status)    do_status ;;
stage)     [ $# -ge 1 ] || die "用法：dby-slot stage <file.itb> [a|b]"; do_stage "$1" "${2:-}" ;;
update)
	[ $# -ge 1 ] || die "用法：dby-slot update <file.itb>"
	do_stage "$1" ""
	as=$(active_slot)
	case "$as" in
	a) do_activate b ;;
	b) do_activate a ;;
	*) do_activate b ;;   # none/a+b：同上，落到 b
	esac
	;;
activate)  [ $# -ge 1 ] || die "用法：dby-slot activate a|b|other"; do_activate "$1" ;;
rollback)  do_activate other ;;
mark-good) do_mark_good ;;
verify)    do_verify ;;
*) die "未知命令 $CMD（status|stage|update|activate|rollback|mark-good|verify）" ;;
esac
