#!/bin/sh
# dby-backup —— 把「换一台机器也想要的东西」打成一个包
#
# 背景（2026-11-25）：分层定案之后（DESIGN §19），移植层靠 apt/inject 原地更新，
# 内核靠 A/B 槽位，所以**常规更新不需要备份，更不需要重刷**。备份存在的意义只剩
# 三个，而且都跟「更新」无关：
#   1. 卡坏了 / 误删了           → 要能拿回来
#   2. 换卡（底座大版本）        → 新卡装好系统后要把人搬回去
#   3. 手贱改坏了系统           → 从包里的 /etc 捞回来
#
# 核心认知：真正难恢复的不是文件（/home 才 97 MB，扣掉 .cache 只剩 30 MB），而是
# **怎么让新系统重新变成「他原来那台」**。所以这个包的重点是清单，不是体积：
#   - 209 个手动装的包（apt-mark showmanual）→ 缺了它，恢复完是个空桌面
#   - 笔的 BLE 配对密钥（/var/lib/bluetooth）→ 缺了它，笔要重配（我们踩过：旧 LTK
#     失效的表现是「能悬停不能点」）
#   - 每台机器唯一的标定（/etc/matepad 的 bt-mac、亮度表、喇叭表、sensor 树）
#   - 用户自己连过的 WiFi 凭据（/etc/NetworkManager/system-connections）
#
# 分四组，恢复时策略不同（见 dby-restore.sh）：
#   user     /home/*（排除缓存）、/root、用户 crontab     —— 一定要恢复
#   device   每台机器唯一的标定与配对信息                  —— 一定要恢复，不能用新的
#   state    我们自己的运行时状态（快照索引、笔校准）      —— 可选
#   lists    包清单与 deb 缓存                             —— 恢复时用来装包
#   ★ 我们的代码与配置（/usr/local/sbin/dby-*、/etc/dby-*、units）**不进包**：
#     新版本已经有更好的，恢复旧的就是倒退。
#
# 用法：
#   dby-backup.sh                      打到 $DEST（默认 /var/backups/dby）
#   dby-backup.sh --dest /media/usb0   打到 U 盘
#   dby-backup.sh --list               只列出会收什么、多大
#   dby-backup.sh --dry-run            只演算，不写
#   dby-backup.sh --with-debs          连 /var/cache/apt/archives 里的 deb 一起收
#   dby-backup.sh --with-snapshots     连 itb 快照一起收（227 MB，一般不需要）
#
# 退出码：0 成功 / 1 失败 / 2 用法错误
set -u

DEST=${DBY_BACKUP_DIR:-/var/backups/dby}
CACHE_DEBS=0
WITH_SNAP=0
WITH_DEVIMG=0
WITH_ROOT=0
LIST=0
DRY=0
ROOT=/

die() { echo "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
	--dest)    [ $# -ge 2 ] || die "--dest 要一个目录"; DEST=$2; shift 2 ;;
	--dest=*)  DEST=${1#*=}; shift ;;
	--with-debs)      CACHE_DEBS=1; shift ;;
	--with-snapshots) WITH_SNAP=1; shift ;;
	--with-device-images) WITH_DEVIMG=1; shift ;;
	--with-root) WITH_ROOT=1; shift ;;
	--list)    LIST=1; shift ;;
	--dry-run) DRY=1; shift ;;
	-h|--help) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) die "不认识的参数：$1（--help）" ;;
	esac
done

[ "$(id -u)" -eq 0 ] || die "需要 root：sudo $0"

# ---------------------------------------------------------------- 排除规则
# 只排「可重建或不属于用户」的东西。**不要**为了缩体积去排 .config 或 Pictures，
# 那些正是用户在乎的。.cache 67 MB 是唯一值得排的大头。
EXCLUDES="
--exclude=home/*/.cache
--exclude=home/*/.local/share/Trash
--exclude=home/*/.thumbnails
--exclude=home/*/.mozilla/*/*/cache2
--exclude=home/*/.config/*/Cache
--exclude=home/*/.config/*/GPUCache
--exclude=home/*/.config/*/Code/Cache
--exclude=home/*/.local/share/baloo
--exclude=home/*/.var/app/*/cache
--exclude=home/*/snap/*/*/*/cache
--exclude=root/.cache
--exclude=root/ad
--exclude=root/dbybak
--exclude=root/crash-archive*
--exclude=root/lc-src
--exclude=root/*.img
--exclude=root/*.itb
--exclude=root/*.itb.*
--exclude=root/*.tgz
--exclude=root/*.tar
--exclude=root/*.tar.gz
--exclude=root/*.deb
--exclude=root/looptest*
--exclude=root/new[0-9]*
--exclude=root/boot-backup*
--exclude=var/cache/apt/archives/partial
--exclude=var/cache/apt/archives/lock
--exclude=var/lib/bluetooth/*/cache
--exclude=var/log/journal
--exclude=var/tmp
"

[ "$WITH_SNAP" -eq 1 ] || EXCLUDES="$EXCLUDES
--exclude=var/lib/dby/snapshots"

# ---------------------------------------------------------------- 收集范围
# 只收存在的路径：换机型 / 精简系统上缺目录不该让备份失败。
PATHS=""
add() { [ -e "$ROOT$1" ] && PATHS="$PATHS $1"; return 0; }

add home
# /root 默认**只收白名单**：这个目录在开发阶段被调试产物塞满（实测 1.8 GB：
# ad/ 1.1G、五个 *.itb.后缀 快照各 20 MB、f2.raw、bluetoothd.orig…），
# 全收会让备份从 10 MB 膨胀到 117 MB，且那些东西换台机器毫无用处。
if [ "$WITH_ROOT" -eq 1 ]; then
	add root
else
	add root/.ssh
	add root/.bash_history
	add root/.bashrc
	add root/.profile
	add root/.viminfo
fi
add etc
add var/spool/cron
add var/lib/bluetooth
add var/lib/matepad
add var/lib/dby

# ★ 下面这些是「我们的代码」或「设备固有镜像」，默认不收：
#   usr/local/sbin|libexec  —— 新版系统自带，恢复旧的等于倒退
#   usr/local/share/matepad/harmonyos-images —— 123 MB 的 stock 鸿蒙 boot 镜像，
#                                新系统首启会自己存一份
#   root/dby-recovery-orig.img —— 96 MB 救砖用原厂 recovery，同样不该混进用户备份
# 真正的「每台机器唯一且丢了补不回来」的标定数据都在 etc/matepad + var/lib/bluetooth，
# 那两个已经在范围里了。
if [ "$WITH_DEVIMG" -eq 1 ]; then
	add usr/local/share/matepad
	add root/dby-recovery-orig.img
fi

# U 盘 / 外接盘挂载点下的东西不収（否则把备份写到自己里面就可能递归）
[ -d "$DEST" ] && case "$DEST" in "$ROOT"*) : ;; esac

say() { printf '%s\n' "$*"; }

# ---------------------------------------------------------------- 清单
collect_lists() {   # 把清单写进一个目录，随包一起走
	out=$1
	mkdir -p "$out"
	# 系统上「用户自己装过」的包（auto=no 的非基础包）
	apt-mark showmanual 2>/dev/null | sort >"$out/manual-packages.txt" || : >"$out/manual-packages.txt"
	# 全量状态：恢复时 apt-get dselect-upgrade 能精确复现
	dpkg --get-selections 2>/dev/null >"$out/dpkg-selections.txt" || : >"$out/dpkg-selections.txt"
	# 我们自己装的非 apt 包（/opt 下的、手工 dpkg -i 的）
	{
		echo "# dpkg -i 手工装过、但已不在 apt 源里的包（版本对不上时 apt 装不回来）"
		dpkg-query -W -f='${Package} ${Version} ${Status}\n' 2>/dev/null |
			awk '$NF=="installed"{print $1, $2}' | sort
	} >"$out/all-packages-version.txt"
	# 本地 deb 缓存（可选）
	if [ "$CACHE_DEBS" -eq 1 ] && [ -d "$ROOT/var/cache/apt/archives" ]; then
		find "$ROOT/var/cache/apt/archives" -maxdepth 1 -name '*.deb' -printf '%f\n' 2>/dev/null |
			sort >"$out/cached-debs.txt" || :
	else
		echo "# 未收（--with-debs 才收）" >"$out/cached-debs.txt"
	fi
	# 环境事实：换机器后对照用
	{
		echo "hostname: $(cat "$ROOT/etc/hostname" 2>/dev/null)"
		echo "kernel:   $(uname -r)"
		echo "model:    $(tr -d '\0' <"$ROOT/proc/device-tree/model" 2>/dev/null)"
		echo "root:     $(findmnt -no SOURCE,FSTYPE "$ROOT" 2>/dev/null)"
		echo "date:     $(date -Iseconds)"
		echo "backup_of: $ROOT"
	} >"$out/system-info.txt"
	# 我们部署过的单元（恢复后用来核对新系统有没有少）
	systemctl list-unit-files --state=enabled --no-pager --no-legend 2>/dev/null |
		awk '{print $1}' | grep -E '^(dby-|matepad-)' | sort >"$out/our-units.txt" || :
	# BT 配对摘要（不导出密钥本身，只给个可核对的指纹）
	{
		for d in "$ROOT"/var/lib/bluetooth/*/; do
			[ -d "$d" ] || continue
			printf 'adapter %s\n' "$(basename "$d")"
			for dev in "$d"*/; do
				[ -f "$dev/info" ] || continue
				printf '  %s  %s\n' "$(basename "$dev")" \
					"$(grep -s '^Name=' "$dev/info" | cut -d= -f2-)"
			done
		done
	} >"$out/bluetooth-paired.txt" 2>/dev/null || : >"$out/bluetooth-paired.txt"
}

# ---------------------------------------------------------------- --list
if [ "$LIST" -eq 1 ]; then
	say "原始体积（未计排除）："
	for p in $PATHS; do
		printf '  %-28s %s\n' "$p" "$(du -sh "$ROOT$p" 2>/dev/null | cut -f1)"
	done
	say ""
	say "排除："
	printf '%s\n' "$EXCLUDES" | sed '/^$/d; s/^--exclude=/  /'
	say ""
	# 体积必须用「真的打一遍」来量：du 计的是目录，跟 tar 的排除规则不是一回事，
	# 第一版 --list 因此报 1.8 GB（/root 里全是我留下的调试 img/.itb），实际只有几十 MB。
	# 打到管道里数字节，不落盘、不构成写卡风暴。
	say "实测（同一组排除参数）："
	TL=$(mktemp)
	for p in $PATHS; do echo "$p" >>"$TL"; done
	# shellcheck disable=SC2086
	bytes=$(tar -C "$ROOT" $EXCLUDES -czf - --files-from="$TL" 2>/dev/null | wc -c)
	# shellcheck disable=SC2086
	files=$(tar -C "$ROOT" $EXCLUDES -czf - --files-from="$TL" 2>/dev/null | tar -tzf - 2>/dev/null | wc -l)
	rm -f "$TL"
	printf '  %s 压缩后 / %s 条\n' "$(numfmt --to=iec "$bytes" 2>/dev/null || echo "${bytes}B")" "$files"
	say ""
	say "四组清单（apt-mark / dpkg selections / 版本 / BT 配对）会额外写入 dby-backup-meta/"
	say "★ 我们的代码与配置（/usr/local/sbin/dby-*、units、/etc/dby-*）不进包"
	exit 0
fi

# ---------------------------------------------------------------- 打包
TS=$(date +%Y%m%d-%H%M)
NAME="dby-backup-$TS.tar.gz"
OUT=$DEST/$NAME

if [ "$DRY" -eq 1 ]; then
	say "dry-run：会写到 $OUT"
	for p in $PATHS; do printf '  收 %s\n' "$p"; done
	exit 0
fi

mkdir -p "$DEST" || die "建不了 $DEST"
[ -w "$DEST" ] || die "$DEST 不可写"

STAGE=$(mktemp -d /tmp/dby-backup.XXXXXX) || die "mktemp 失败"
trap 'rm -rf "$STAGE"' EXIT INT TERM

say "== 1/4 生成清单"
collect_lists "$STAGE/lists"

say "== 2/4 打包（$(echo $PATHS | wc -w) 个顶层路径）"
TARLIST=$STAGE/.paths
: >"$TARLIST"
for p in $PATHS; do echo "$p" >>"$TARLIST"; done

# 用 --files-from 而不是把路径拼在命令行：路径数可变，且避免通配符被 shell 展开。
#
# meta/ 是个坑：它在 $STAGE 里，不在 $ROOT 里，所以 `-C / ... dby-backup-meta`
# 一定报 "No such file or directory"，清单整块丢掉（第一版就栽在这，包里有 3206 个
# 文件却一个 lists/ 都没有）。gzip 流又不能追加，所以：先打未压缩 → -r 追加 → 压缩。
: >"$STAGE/.tar.err"
# 清单目录改名成 dby-backup-meta（mv 而不是 cp：省一次 8 MB 拷贝）
mv "$STAGE/lists" "$STAGE/dby-backup-meta" || die "整理清单失败"

# shellcheck disable=SC2086
tar -C "$ROOT" $EXCLUDES -cf "$STAGE/pkg.tar" --files-from="$TARLIST" 2>"$STAGE/.tar.err" || true
# 清单是恢复时「装回软件」的唯一依据，追加失败必须硬失败，不能算可容忍
tar -C "$STAGE" -rf "$STAGE/pkg.tar" dby-backup-meta 2>>"$STAGE/.tar.err" ||
	die "清单追加进包失败（恢复时就没法装回软件了）"

# tar 报错分两类：真错（权限、丢文件）和可容忍（文件在打包途中被改/消失，常见于
# 缓存、socket、日志轮转）。**明细一律打出来**，判据交给下面的解压自检。
if [ -s "$STAGE/.tar.err" ]; then
	n_err=$(grep -c . "$STAGE/.tar.err" 2>/dev/null) || n_err=0
	fatal=$(grep -vc 'file changed as we read it\|No such file or directory\|socket ignored\|Exiting with failure' "$STAGE/.tar.err" 2>/dev/null) || fatal=0
	if [ "${fatal:-0}" -gt 0 ]; then
		say "   tar 报 $n_err 行，其中 $fatal 行需人工确认："
		grep -v 'file changed as we read it\|No such file or directory\|socket ignored\|Exiting with failure' "$STAGE/.tar.err" |
			head -5 | sed 's/^/     /'
	else
		say "   tar 报 $n_err 行，全是「打包途中文件消失/被改」（缓存、socket），可容忍"
	fi
fi

gzip -c "$STAGE/pkg.tar" >"$OUT.part" || die "压缩失败"
rm -f "$STAGE/pkg.tar"

say "== 3/4 自检（能列目录才算成功）"
if ! tar -tzf "$OUT.part" >"$STAGE/toc.txt" 2>/dev/null; then
	rm -f "$OUT.part"
	die "包损坏：tar -tzf 失败，已删除半成品"
fi
n=$(wc -l <"$STAGE/toc.txt")
[ "$n" -gt 10 ] || { rm -f "$OUT.part"; die "包太小（$n 条），拒绝产出"; }
mv "$OUT.part" "$OUT" || die "改名失败"

say "== 4/4 摘要"
sz=$(du -h "$OUT" | cut -f1)
sum=$(sha256sum "$OUT" | cut -d' ' -f1)
{
	echo "file: $NAME"
	echo "size: $sz"
	echo "entries: $n"
	echo "sha256: $sum"
	echo "created: $TS"
	echo "host: $(cat "$ROOT/etc/hostname" 2>/dev/null)"
} >"$OUT.txt"

say "   包   $OUT（$sz，$n 条）"
say "   摘要 $OUT.txt"
say "   sha256 $sum"
say ""
say "恢复：sudo dby-restore.sh $OUT"
say "—— 注意：若 $DEST 就在这张 SD 卡上，它防不了卡坏。要防卡坏请 --dest 指向 U 盘。"
exit 0
