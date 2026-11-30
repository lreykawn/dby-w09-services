#!/bin/sh
# dby-restore —— 把 dby-backup 的包搬回一台机器
#
# 用在两个场景，策略完全不同：
#   A. 换卡（底座大版本升级）：新卡写好新系统 → 首启建账号 → 跑这个恢复
#   B. 手贱改坏了：从包里捞回 /etc 或某个文件
#
# 为什么不能「整个包往根上解」：包里混了三种东西，恢复语义互斥。
#
#   路径                    默认行为        理由
#   home/*、root            覆盖            用户自己的东西，以备份为准；目标独有的新文件保留
#   etc/matepad             覆盖            每台机器唯一的标定（bt-mac/亮度表/喇叭表），不能换成别的机器的
#   var/lib/bluetooth       覆盖            笔的 BLE 配对密钥，不恢复就得重配对（旧 LTK 失效 =「能悬停不能点」）
#   var/lib/matepad         覆盖            设备状态（充电阈值等）
#   var/spool/cron          覆盖            用户定时任务
#   etc/其他                不覆盖          **新版系统的 /etc 更适配**，只列差异；--etc 才覆盖
#   var/lib/dby             不覆盖          快照索引会跟目标对不上；--state 才做，且不含 snapshots
#   usr/local/*             从不恢复        我们的代码/新版已经在位，恢复旧的等于倒退
#
# 用法：
#   dby-restore.sh <包>             只演算：这个包会动哪些文件、跟目标差什么
#   dby-restore.sh <包> --apply     真的恢复（会先自动 dby-backup 一份当前状态）
#   dby-restore.sh <包> --etc       连 /etc 的普通配置也覆盖（默认只覆盖 etc/matepad）
#   dby-restore.sh <包> --state     连 /var/lib/dby 的状态也恢复
#   dby-restore.sh <包> --list      只列包内容，不解压到目标
#   dby-restore.sh <包> --only PATH 只恢复某个前缀（可多次），用于捞单个文件
#   dby-restore.sh <包> --root DIR  恢复到别处（演练 / 测试用，默认 /）
#
# 退出码：0 成功 / 1 失败 / 2 用法错误
set -u

PKG=""
ROOT=/
APPLY=0
OVR_ETC=0
ST=0
LISTONLY=0
ONLY=""

die() { echo "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

[ $# -ge 1 ] || die "用法：dby-restore.sh <包> [--apply] [--etc] [--state] [--list] [--only PATH]"

while [ $# -gt 0 ]; do
	case "$1" in
	--apply) APPLY=1; shift ;;
	--etc)   OVR_ETC=1; shift ;;
	--state) ST=1; shift ;;
	--list)  LISTONLY=1; shift ;;
	--only)  [ $# -ge 2 ] || die "--only 要一个路径"; ONLY="$ONLY $2"; shift 2 ;;
	--root)  [ $# -ge 2 ] || die "--root 要一个目录"; ROOT=${2%/}; [ -n "$ROOT" ] || ROOT=/; shift 2 ;;
	-h|--help) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	-*) die "不认识的参数：$1" ;;
	*)  [ -z "$PKG" ] || die "只接受一个包"; PKG=$1; shift ;;
	esac
done

[ -n "$PKG" ] || die "缺包路径"
[ -f "$PKG" ] || die "包不存在：$PKG"
[ "$(id -u)" -eq 0 ] || die "需要 root：sudo $0"

if [ "$LISTONLY" -eq 1 ]; then
	tar -tzf "$PKG" | head -200
	say "..."
	say "共 $(tar -tzf "$PKG" | wc -l) 条"
	exit 0
fi

# ---------------------------------------------------------------- 校验
say "== 1/6 校验包"
if [ -f "$PKG.txt" ]; then
	want=$(awk -F': ' '/^sha256:/{print $2}' "$PKG.txt")
	if [ -n "$want" ]; then
		got=$(sha256sum "$PKG" | cut -d' ' -f1)
		[ "$want" = "$got" ] || die "sha256 不符：期待 $want 实得 $got"
		say "   sha256 一致（${got%??????????????????????????????????????????????????}…）"
	fi
fi

STAGE=$(mktemp -d /var/tmp/dby-restore.XXXXXX) || die "mktemp 失败"
trap 'rm -rf "$STAGE"' EXIT INT TERM

say "== 2/6 解到暂存（不动目标）"
tar -xzf "$PKG" -C "$STAGE" 2>"$STAGE/.err" || {
	# 缓存类文件打包途中消失会让退出码非零；用条目数兜底
	n=$(find "$STAGE" -mindepth 1 -not -name '.err' | wc -l)
	[ "$n" -gt 10 ] || { cat "$STAGE/.err" >&2; die "解压失败"; }
}
say "   $(find "$STAGE" -type f -not -name '.err' | wc -l) 个文件，$(du -sh "$STAGE" | cut -f1)"

# ---------------------------------------------------------------- 环境对比
say "== 3/6 环境对比"
META=$STAGE/dby-backup-meta
if [ -f "$META/system-info.txt" ]; then
	b_host=$(awk -F': *' '/^hostname:/{print $2}' "$META/system-info.txt")
	b_model=$(awk -F': *' '/^model:/{print $2}' "$META/system-info.txt")
	b_kern=$(awk -F': *' '/^kernel:/{print $2}' "$META/system-info.txt")
	c_host=$(cat "$ROOT/etc/hostname" 2>/dev/null)
	c_model=$(tr -d '\0' <"$ROOT/proc/device-tree/model" 2>/dev/null)
	say "   备份时： $b_host / $b_kern / $b_model"
	say "   当前：   $c_host / $(uname -r) / $c_model"
	case "$c_model" in
	*DBY-W09*) : ;;
	*) say "   ⚠ 当前机型不是 DBY-W09 —— 设备标定（etc/matepad、蓝牙密钥）可能不适用" ;;
	esac
else
	say "   （包里没有 system-info.txt，跳过对比）"
fi

# ---------------------------------------------------------------- 分派
# 每组：暂存内前缀 → 目标前缀 → 是否默认恢复
# 用「恢复动作」函数逐条执行，dry-run 与 --apply 走同一条路径，避免两边判据分叉。
ACTIONS=""
add_action() { # name src_rel dst_rel default_on
	ACTIONS="$ACTIONS$1|$2|$3|$4
"
}

add_action "用户目录"       home               home               always
add_action "root 家目录"    root               root               always
add_action "设备标定"       etc/matepad        etc/matepad        always
add_action "蓝牙配对密钥"   var/lib/bluetooth  var/lib/bluetooth  always
add_action "设备状态"       var/lib/matepad    var/lib/matepad    always
add_action "用户定时任务"   var/spool/cron     var/spool/cron     always
add_action "系统配置 /etc"  etc                etc                opt:etc
add_action "运行时状态"     var/lib/dby        var/lib/dby        opt:state

say "== 4/6 逐组核对"

TOTAL_NEW=0
TOTAL_OVR=0
PLAN=$STAGE/.plan
: >"$PLAN"

while IFS='|' read -r name src dst mode; do
	[ -n "${name:-}" ] || continue
	[ -d "$STAGE/$src" ] || continue

	# 该组是否启用
	on=0
	case "$mode" in
	always) on=1 ;;
	opt:etc)   on=$OVR_ETC ;;
	opt:state) on=$ST ;;
	esac

	# /etc 组要排除已单独处理的 matepad（否则会重复）
	if [ "$src" = "etc" ]; then
		files=$(cd "$STAGE/etc" && find . -type f -not -path './matepad/*' 2>/dev/null)
	else
		files=$(cd "$STAGE/$src" && find . -type f 2>/dev/null)
	fi

	# 必须按行读：`for f in $files` 会在空白处分词，而 /home 里真的有带空格的
	# 文件名（实测有 "at previous logout_..." 这种），一拆就变成 3 个不存在的路径，
	# 干跑显示「新增 417」——全是假象。
	n_new=0; n_ovr=0; n_intact=0
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		rel=${f#./}
		# logical 是「相对根」的路径，用来跟 --only 比；tgt 是真实落盘路径（带 --root 前缀）。
		# 两个混用会让 --root 演练时 --only 永远打不中（实测两次都是「恢复 0 个」）。
		logical=/$dst/$rel
		if [ "$ROOT" = "/" ]; then tgt=$logical; else tgt=$ROOT$logical; fi

		if [ -n "$ONLY" ]; then
			hit=0
			for o in $ONLY; do
				case "$logical" in "$o"|"$o"/*) hit=1 ;; esac
			done
			[ "$hit" -eq 1 ] || continue
		fi
		if [ ! -e "$tgt" ]; then
			n_new=$((n_new+1))
			printf 'new|%s|%s|%s\n' "$STAGE/$src/$rel" "$tgt" "$on" >>"$PLAN"
		elif cmp -s "$STAGE/$src/$rel" "$tgt" 2>/dev/null; then
			n_intact=$((n_intact+1))
		else
			n_ovr=$((n_ovr+1))
			printf 'ovr|%s|%s|%s\n' "$STAGE/$src/$rel" "$tgt" "$on" >>"$PLAN"
		fi
	done <<EOF
$files
EOF

	if [ "$on" -eq 1 ]; then mark="恢复"; else mark="跳过"; fi
	printf '   %-14s %-5s 新增 %-5s 覆盖 %-5s 相同 %-5s\n' "$name" "$mark" "$n_new" "$n_ovr" "$n_intact"

	if [ "$on" -eq 1 ]; then
		TOTAL_NEW=$((TOTAL_NEW+n_new))
		TOTAL_OVR=$((TOTAL_OVR+n_ovr))
	fi
done <<EOF
$ACTIONS
EOF

say ""
say "   合计：新增 $TOTAL_NEW，覆盖 $TOTAL_OVR"
[ "$OVR_ETC" -eq 0 ] && say "   /etc 的普通配置默认不动（新版系统的更适配）；要一起恢复加 --etc"
[ "$ST" -eq 0 ] && say "   /var/lib/dby 的旧状态默认不恢复（快照索引跟目标对不上）"

# ---------------------------------------------------------------- 执行
if [ "$APPLY" -eq 0 ]; then
	if [ "$TOTAL_NEW" -gt 0 ]; then
		say ""
		say "   新增样本（前 5 条，确认目标上真的没有它们）："
		grep '^new|' "$PLAN" | head -5 | cut -d'|' -f3 | sed 's/^/     /'
	fi
	say ""
	say "== 5/6 演算模式，什么都没动"
	say "   确认无误后加 --apply 真正恢复"
	say "== 6/6 恢复后需要装的包"
	if [ -f "$META/manual-packages.txt" ]; then
		say "   备份里有 $(wc -l <"$META/manual-packages.txt") 个手动装的包，命令："
		say "     xargs -a <(tar -xzOf '$PKG' dby-backup-meta/manual-packages.txt) apt install -y"
	fi
	exit 0
fi

# 恢复前先给当前状态留一份：万一恢复本身搞坏了，还有退路
say "== 5/6 先备份当前状态（失败不阻塞，但会告警）"
if [ "$ROOT" != "/" ]; then
	say "   （--root 演练模式：不动真实系统，跳过自动备份）"
elif [ -x /usr/local/sbin/dby-backup ]; then
	/usr/local/sbin/dby-backup --dest /var/backups/dby || say "   ⚠ 当前状态备份失败，继续恢复"
else
	say "   （dby-backup 未安装，跳过）"
fi

say "== 6/6 恢复"
done_new=0; done_ovr=0; failed=0
while IFS='|' read -r kind src tgt flag; do
	[ -n "${kind:-}" ] || continue
	# flag=0 是标着「跳过」的组（/etc 默认、/var/lib/dby 默认）：一条都不能动
	[ "${flag:-1}" = "1" ] || continue
	mkdir -p "$(dirname "$tgt")" || { failed=$((failed+1)); continue; }
	# 目标是目录时 cp -a 会把文件塞进去（变成 tgt/basename），语义就错了
	if [ -d "$tgt" ]; then
		say "   ✗ 目标是目录，跳过：$tgt"
		failed=$((failed+1)); continue
	fi
	if cp -a "$src" "$tgt"; then
		case "$kind" in
		new) done_new=$((done_new+1)) ;;
		ovr) done_ovr=$((done_ovr+1)) ;;
		esac
	else
		failed=$((failed+1))
		say "   ✗ $tgt"
	fi
done <"$PLAN"

say ""
say "   恢复完成：新增 $done_new，覆盖 $done_ovr，失败 $failed"

# ---------------------------------------------------------------- 收尾
say ""
say "== 后续（必须手工确认，不能自动做）"
say "1. 装回包清单："
say "     xargs -a <(tar -xzOf '$PKG' dby-backup-meta/manual-packages.txt) apt install -y"
say "   若源里已无对应版本，回退全量状态："
say "     tar -xzOf '$PKG' dby-backup-meta/dpkg-selections.txt | dpkg --set-selections"
say "     apt-get dselect-upgrade"
say "2. 用户 uid 可能不同：备份里的属主已按 cp -a 保留，若目标用户名不同请核对"
say "     ls -ln $ROOT/home"
say "3. 笔：蓝牙密钥已恢复，但仍建议确认一次"
say "     bluetoothctl devices | grep -i pen"
say "   若「能悬停不能点」= 旧 LTK 失配，需要重配对（见 matepad-pen-pair.py）"
say "4. WiFi：凭据在 /etc/NetworkManager/system-connections（--etc 才恢复），否则重连一次"
say ""
say "★ 我们的代码/配置不在这个包里：新版系统自带。若发现 dby-* 命令缺失，"
say "  说明新系统还没装移植层，先跑 dby-inject.sh 或 apt install dby-w09-extra"
[ "$failed" -eq 0 ] || exit 1
exit 0
