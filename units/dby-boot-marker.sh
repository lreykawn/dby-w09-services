#!/bin/sh
# dby-boot-marker —— 开机成功后，把当前启动镜像标成 good
#
# 这是回退机制的另一半。dby-rollback 负责「存快照、切回去」，但快照里哪个
# 真能启动，只有启动过才知道。刚部署的镜像被标成 testing，这个服务在系统
# 稳定后把它改成 good，`dby-rollback --auto` 才有可信的目标。
#
# 为什么等 90 秒而不是立刻标：
#   内核能起来不等于系统可用。SD 卡慢、桌面会话起不来、ath11k 竞态失败，
#   这些都要几十秒才暴露。90 秒是「multi-user 到了、会话也起来了」的经验值，
#   同时也是 dby-late-bringup / cam-rebind / 音频路由都跑完之后。
#
# 为什么只标 good 不改别的：
#   一个镜像被标 good 之后又崩了，是「回退后又坏」的场景，不该自动改回 bad——
#   那会让 --auto 没有目标可用。要标记坏必须人来决定（--mark-bad）。
set -u

CUR=/dby-w09-kubuntu.itb
DIR=${DBY_SNAPSHOT_DIR:-/var/lib/dby/snapshots}
IDX=$DIR/index.tsv
DELAY=${DBY_BOOT_MARK_DELAY:-90}

[ "$(id -u)" -eq 0 ] || exit 0
[ -f "$CUR" ] || exit 0

# oneshot 服务在开机早期跑，此时 /var 可能还没挂（本机 / 就是 ext4 根，
# 一般已经在；但保留这个检查，换文件系统布局时不会静默失效）。
[ -d "$DIR" ] || mkdir -p "$DIR" 2>/dev/null || exit 0
[ -f "$IDX" ] || printf '#id\tcreated\tkernel\tmd5\tsize\tstate\tnote\tboots\n' >"$IDX"

sleep "$DELAY"

# 这段等待里系统可能又睡了，标记就没意义了——醒来再说。
[ "$(cat /sys/power/state 2>/dev/null)" ] || exit 0

md5=$(md5sum "$CUR" 2>/dev/null | awk '{print $1}')
[ -n "$md5" ] || exit 0

id=$(awk -F'\t' -v m="$md5" '$4 == m {print $1; exit}' "$IDX" 2>/dev/null)

if [ -z "$id" ]; then
	# 镜像是在快照机制之外放进去的（比如手工 cp、或者从旧镜像恢复），
	# 先补一条记录再标 good，否则回退列表里会缺这一项。
	# 这个镜像就是当前正在跑的，uname -r 是最准的版本来源。
	# （FIT 里的 Image 是压缩的，strings 只能撞到噪声，别再用它猜。）
	k=$(uname -r)
	id=$(date '+%Y%m%d-%H%M%S')-$(printf '%s' "${k:-unknown}" | tr -c '0-9A-Za-z.\n' '_')-$(printf '%s' "$md5" | cut -c1-8)
	size=$(stat -c %s "$CUR" 2>/dev/null || echo 0)
	cp -f "$CUR" "$DIR/$id.itb" 2>/dev/null || exit 0
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$id" "$(date '+%F %T')" "${k:-unknown}" "$md5" "$size" good '自动登记（镜像在快照之外）' 1 >>"$IDX"
	logger -t dby-boot-marker "登记并标记 good: $id"
	exit 0
fi

state=$(awk -F'\t' -v i="$id" '$1 == i {print $6; exit}' "$IDX")
boots=$(awk -F'\t' -v i="$id" '$1 == i {print $8; exit}' "$IDX")
case "$boots" in ''|*[!0-9]*) boots=0 ;; esac
boots=$((boots + 1))

# 已经是 good 的只累加启动次数，不重复写状态（减少 SD 卡写入）。
awk -F'\t' -v i="$id" -v b="$boots" -v st="$state" -v OFS='\t' '
	$1 == i {
		$8 = b
		if (st != "good" && st != "bad") $6 = "good"
	}
	{ print }' "$IDX" >"$IDX.tmp" && mv -f "$IDX.tmp" "$IDX"

logger -t dby-boot-marker "启动成功: $id（累计 $boots 次，状态 ${state} → good）"

# 槽位标记：dby-slot 的 slots.tsv 里，刚切过去的槽是 testing，
# 只有真启动成功才变 good —— 这是"回滚到一个已知能启动的槽"的唯一依据。
# 失败不影响主流程（工具可能还没装，或者 U-Boot 侧还没刷槽位方案）。
if [ -x /usr/local/sbin/dby-slot ]; then
	/usr/local/sbin/dby-slot mark-good >/dev/null 2>&1 || true
fi
