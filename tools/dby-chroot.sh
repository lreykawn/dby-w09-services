#!/system/bin/sh
# =============================================================================
# dby-chroot.sh — 在 DBY-W09（AOSP 底子的 Android / 已 root）上跑 chroot Linux
#
# 思路（已放弃「自研内核解 ICE」那条死路）：
#   /data 的 FBE 解密是 Android 内核自己完成的事（厂商 TZ + ICE 密钥都在内核里）。
#   所以只要进程走的是 Android 内核的 VFS，读到的就是明文。
#   chroot 不换内核，因此把 Android 的 / bind 到 chroot 里的 /android，
#   就等价于「在 Linux 里能读 /data」——这正是最初要的结果。
#
#   反过来说：**不要在 chroot 里 mount /dev/block/sda40**。
#   裸挂载会走「没有 policy 的解密路径」，拿到的还是密文，纯属自找麻烦。
#
#   ⚠ 本机实测的两个硬坑（别照网上脚本抄）：
#   1) 华为的 / 是 erofs 只读镜像，而 `mount --bind /` **不带子挂载**，
#      所以 /android/data 是个空目录 —— 必须再单独 `mount --bind /data`。
#      本机 toybox 也不支持 `--rbind`（传了当没传，rc 照样 0）。
#   2) /data 是 nosuid,nodev 挂的，chroot 里 setuid 全废，需要 remount（本机大概率被拦，不影响读）。
#
# 用法：
#   dby-chroot.sh                       进交互 shell
#   dby-chroot.sh -c "md5sum /android/data/media/0/Documents/xxx.docx"
#   dby-chroot.sh --check               跑判据（docx 明文头 + md5）
#   dby-chroot.sh --setup               只准备根文件系统（解包 tarball）
#   dby-chroot.sh --umount              清掉所有 bind mount
#
# 环境变量：
#   CHROOT_ROOT     默认 /data/local/dbyroot
#   CHROOT_TARBALL  默认 /data/local/dbyroot.tar.gz
#   CHROOT_NO_ANDROID=1  不 bind Android 根（那就只是个普通 chroot）
# =============================================================================
set -u

ROOT="${CHROOT_ROOT:-/data/local/dbyroot}"
TARBALL="${CHROOT_TARBALL:-/data/local/dbyroot.tar.gz}"
DOCX="/android/data/media/0/Documents/妇产科学知识点.docx"
DOCX_MD5="8678de815bda360bd8cca36eff4574a9"

MODE="shell"
CMD=""
while [ $# -gt 0 ]; do
	case "$1" in
		-r|--root)    ROOT="$2"; shift 2 ;;
		-t|--tarball) TARBALL="$2"; shift 2 ;;
		-c)           MODE="cmd"; CMD="$2"; shift 2 ;;
		--check)      MODE="check"; shift ;;
		--setup)      MODE="setup"; shift ;;
		--umount)     MODE="umount"; shift ;;
		-h|--help)    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*)            break ;;
	esac
done

say() { echo "[dby-chroot] $*"; }
die() { echo "[dby-chroot][FATAL] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 0. 必须 root：没 root 就自己 su 一次
# ---------------------------------------------------------------------------
if [ "$(id -u)" != "0" ]; then
	SU="$(command -v su)"
	[ -n "$SU" ] || die "找不到 su，设备没 root 就别玩 chroot"
	exec "$SU" -c "$0 $*"
fi

# ---------------------------------------------------------------------------
# 挂载点清单（卸载用，顺序敏感：深的先卸）
# ---------------------------------------------------------------------------
MNTS="/android/data /android /sdcard /storage/emulated/0 /proc /sys /dev/pts /dev"

do_umount() {
	for m in $MNTS; do
		p="$ROOT$m"
		if grep -qw "$p" /proc/mounts 2>/dev/null; then
			umount -l "$p" 2>/dev/null || umount "$p" 2>/dev/null || true
		fi
	done
}

if [ "$MODE" = "umount" ]; then
	do_umount
	say "bind mount 已清空"
	exit 0
fi

# ---------------------------------------------------------------------------
# 1. 首次解包 rootfs
# ---------------------------------------------------------------------------
prepare_rootfs() {
	[ -x "$ROOT/bin/sh" ] && { say "rootfs 已存在：$ROOT"; return 0; }
	[ -f "$TARBALL" ] || die "缺少 rootfs tarball：$TARBALL（先 adb push 上来）"
	say "解包 $(basename "$TARBALL") → $ROOT （保持权限/属主，别用 -xvzf 玩花活）"
	mkdir -p "$ROOT" || die "建目录失败"
	# -p 保权限、-f 跟符号链接本体、-x 解压；Android 的 tar 是 toybox/bsdtar 都能吃
	tar xpf "$TARBALL" -C "$ROOT" || die "解包失败"
	[ -x "$ROOT/bin/sh" ] || die "解包后 $ROOT/bin/sh 不存在，tarball 是不是选错架构了"
	say "rootfs 就绪"
}

prepare_rootfs
[ "$MODE" = "setup" ] && exit 0

# ---------------------------------------------------------------------------
# 2. 一次性修补：DNS / Android gid / pam
# ---------------------------------------------------------------------------
fix_rootfs() {
	# 网络：/data 上没 DNS 配置，chroot 里 resolv.conf 是空的照样 apt 失败
	if [ ! -s "$ROOT/etc/resolv.conf" ]; then
		{
			echo "nameserver 8.8.8.8"
			echo "nameserver 223.5.5.5"
		} > "$ROOT/etc/resolv.conf"
	fi

	# Android 的网络访问靠 gid 3003(aid_inet)，root 必须在那个组里
	if [ -f "$ROOT/etc/group" ] && ! grep -q '^aid_inet:' "$ROOT/etc/group"; then
		{
			echo "aid_bt:x:3001:"
			echo "aid_bt_net:x:3002:"
			echo "aid_inet:x:3003:root"
			echo "aid_net_raw:x:3004:"
			echo "aid_admin:x:3005:"
		} >> "$ROOT/etc/group"
	fi

	# 老 rootfs 上 su - 会报 "Could not open session"，就是这行干的
	PAMSU="$ROOT/etc/pam.d/su-l"
	if [ -f "$PAMSU" ] && grep -q '^session.*pam_keyinit' "$PAMSU"; then
		sed -i 's/^\(session.*pam_keyinit.*\)$/#\1/' "$PAMSU"
	fi
}

fix_rootfs

# ---------------------------------------------------------------------------
# 3. /data 要 dev,suid —— Android 默认 nosuid,nodev，chroot 里的 setuid / /dev 全废
#    注意：只影响 chroot 内的 su/passwd，读文件完全不需要它
# ---------------------------------------------------------------------------
DATAOPTS=$(awk '$2=="/data"{print $4}' /proc/mounts 2>/dev/null)
case "$DATAOPTS" in
	*nosuid*)
		mount -o remount,dev,suid /data 2>/dev/null \
			|| mount -o remount,rw,dev,suid /data 2>/dev/null \
			|| say "提示：/data remount 被拦（华为常见），读文件不受影响，chroot 里 setuid 不可用"
		;;
	*)  say "/data 已是 suid，跳过 remount" ;;
esac

# ---------------------------------------------------------------------------
# 4. bind mount
# ---------------------------------------------------------------------------
do_umount          # 清掉上一次的残留
trap 'do_umount' EXIT INT TERM

mnt_bind() {
	src="$1"; dst="$2"
	[ -e "$src" ] || return 0
	mkdir -p "$dst" 2>/dev/null
	mount --bind "$src" "$dst" 2>/dev/null || say "跳过 bind $src → $dst"
}

mnt_bind /dev                    "$ROOT/dev"
mount -t devpts devpts "$ROOT/dev/pts" 2>/dev/null || true
mount -t proc   proc   "$ROOT/proc"     2>/dev/null || true
mount -t sysfs  sysfs  "$ROOT/sys"      2>/dev/null || true
mnt_bind /sdcard                 "$ROOT/sdcard"
mnt_bind /storage/emulated/0     "$ROOT/storage/emulated/0"

# 关键两步：先 bind 只读的 erofs 根（拿到 /system、/vendor…），
# 再单独 bind /data —— bind 不递归子挂载，少了第二步 /android/data 就是空的。
if [ "${CHROOT_NO_ANDROID:-0}" != "1" ]; then
	mnt_bind /     "$ROOT/android"
	mnt_bind /data "$ROOT/android/data"
fi

# 顺手把常用路径做成软链，chroot 里好敲
[ -d "$ROOT/android/data" ] && ln -sfn /android/data "$ROOT/data" 2>/dev/null

# ---------------------------------------------------------------------------
# 5. 进 chroot
# ---------------------------------------------------------------------------
enter() {
	chroot "$ROOT" /usr/bin/env -i \
		HOME=/root \
		TERM="${TERM:-xterm-256color}" \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		LANG=C.UTF-8 \
		"$@"
}

case "$MODE" in
	cmd)
		enter /bin/sh -c "$CMD"
		;;
	check)
		say "判据：$DOCX"
		enter /bin/sh -c "
			echo '--- 头 16 字节（应为 50 4b 03 04 即 PK..）---'
			od -An -tx1 -N16 '$DOCX'
			echo '--- md5（应为 $DOCX_MD5）---'
			md5sum '$DOCX'
			echo '--- 同目录清单 ---'
			ls /android/data/media/0/Documents/ | head -20
		"
		;;
	*)
		enter /bin/bash --login 2>/dev/null || enter /bin/sh -l
		;;
esac
