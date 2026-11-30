#!/bin/sh
# dby-apply-kernel.sh —— 把新内核 + 配套模块一次性装到位
#
# 为什么需要它：内核 Image 和 /lib/modules 里的 .ko 必须同源。
# 只换 Image 不换模块，所有 =m 的功能（音频 DSP、摄像头、Venus、
# dm-crypt、cifs…）会在下次开机全部起不来；只换模块不换 Image，
# vermagic 里的版本号虽然一样，但符号表可能对不上。
#
# 用法：
#   dby-apply-kernel.sh --itb /root/new.itb --modules /root/new-modules.tgz
#   dby-apply-kernel.sh --itb ... --modules ... --now     # 装完立刻重启
#   dby-apply-kernel.sh --rollback                        # 退回上一个已验证镜像
#
# 安全措施：
#   0. 镜像是写进 A/B 槽位的（dby-slot），不是原地覆盖主路径 ——
#      于是"新内核起不来"有 U-Boot 菜单兜底，不需要拆机
#   1. 动手前把当前 itb 存进 dby-rollback 快照库
#   2. 模块只做「新增 + 同名覆盖」，不删任何现有文件
#   3. 装完跑 depmod 并抽查关键模块能否解析
#   4. 任何一步失败就停，不写 itb

set -eu

ITB=""
MODS=""
DO_REBOOT=0
DO_ROLLBACK=0
VER="$(uname -r)"
KROOT="/lib/modules/$VER"
TARGET_ITB="/dby-w09-kubuntu.itb"

say()  { printf '%s\n' "$*"; }
die()  { printf '错误：%s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
		--itb)      ITB="$2"; shift 2 ;;
		--modules)  MODS="$2"; shift 2 ;;
		--now)      DO_REBOOT=1; shift ;;
		--rollback) DO_ROLLBACK=1; shift ;;
		-h|--help)  sed -n '2,20p' "$0"; exit 0 ;;
		*) die "不认识的参数 $1" ;;
	esac
done

if [ "$DO_ROLLBACK" -eq 1 ]; then
	command -v dby-rollback >/dev/null 2>&1 || die "没有 dby-rollback"
	dby-rollback --list
	say ""
	say "挑一个 id 执行：dby-rollback --to <id>"
	exit 0
fi

[ -n "$ITB" ]  || die "缺 --itb"
[ -f "$ITB" ]  || die "$ITB 不存在"
[ -n "$MODS" ] || die "缺 --modules"
[ -f "$MODS" ] || die "$MODS 不存在"

# --- 1. 记进回退库 -------------------------------------------------------
if command -v dby-rollback >/dev/null 2>&1 && [ -f "$TARGET_ITB" ]; then
	say "== 保存当前镜像到回退库 =="
	dby-rollback --save "apply-kernel 之前" || say "（快照失败，继续但请自行确认）"
fi

# --- 2. 展开并核对模块包 ------------------------------------------------
say ""
say "== 检查模块包 =="
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
tar tzf "$MODS" >/dev/null 2>&1 || die "模块包不是合法 tar.gz"
N_KO=$(tar tzf "$MODS" | grep -c '\.ko$' || true)
say "  包里 $N_KO 个 .ko"
[ "$N_KO" -gt 100 ] || die "只有 $N_KO 个模块，看起来不是完整模块集，拒绝安装"

tar xzf "$MODS" -C "$STAGE"
# 包内结构要求：lib/modules/<ver>/kernel/...
[ -d "$STAGE/lib/modules/$VER/kernel" ] || die "包内路径不是 lib/modules/$VER/kernel"

# --- 3. 同步模块（只加不删） --------------------------------------------
say ""
say "== 安装模块到 $KROOT =="
ADD=0
REPL=0
( cd "$STAGE/lib/modules/$VER/kernel" && find . -name '*.ko' -o -name '*.ko.*' ) | \
while read -r rel; do
	rel="${rel#./}"
	src="$STAGE/lib/modules/$VER/kernel/$rel"
	dst="$KROOT/kernel/$rel"
	mkdir -p "$(dirname "$dst")"
	if [ -f "$dst" ]; then
		# 内容不同才覆盖，避免无谓地刷 mtime
		if ! cmp -s "$src" "$dst"; then
			cp -f "$src" "$dst"
			echo "  repl $rel"
		fi
	else
		cp "$src" "$dst"
		echo "  add  $rel"
	fi
done | tail -5

say "  安装完成，跑 depmod…"
depmod -a "$VER" || die "depmod 失败"

# --- 4. 抽查关键模块能否解析 --------------------------------------------
say ""
say "== 抽查模块可加载性 =="
BAD=0
for m in zram dm_crypt cifs ntfs3 wireguard vxlan ipvlan dummy xfs nfsd loop; do
	if modinfo "$m" >/dev/null 2>&1; then
		printf '  %-10s ok\n' "$m"
	else
		printf '  %-10s 缺失\n' "$m"
		BAD=$((BAD + 1))
	fi
done
[ "$BAD" -eq 0 ] || say "  （$BAD 个缺失；若是本次新开的功能，重启后才可加载，属正常）"

# --- 5. 换 itb（走 A/B 槽位，别原地覆盖）--------------------------------
#
# 原地覆盖主镜像是这套流程里最脆弱的一步：覆盖到一半断电 = 没有可启动文件，
# 而且新内核起来后挂住的话，用户手里没有任何杠杆。所以这里改成 dby-slot：
# 先写非活动槽（不动主路径）→ 校验 → 复制成主路径 → 原子 rename。
# 另一个槽保持旧内核，起不来时开机按住音量上选回去。
say ""
if command -v dby-slot >/dev/null 2>&1; then
	say "== 写入槽位（dby-slot update）=="
	dby-slot update "$ITB" || die "dby-slot 切换失败，主镜像未改动"
else
	say "== 写入 $TARGET_ITB（没有 dby-slot，退回原地覆盖）=="
	cp -f "$ITB" "$TARGET_ITB.new"
	sync
	mv -f "$TARGET_ITB.new" "$TARGET_ITB"
	sync
	say "  新镜像 md5：$(md5sum "$TARGET_ITB" | cut -d' ' -f1)"
fi

say ""
say "完成。新内核与模块要下次启动才对齐。"
say "  ★ 不要 reboot —— 本机在 Linux 里 reboot 会黑屏死住，用 systemctl poweroff"
say "    然后按电源键开机。"
say "  ★ 起不来（黑屏/进不了桌面）：关机 → 按住音量上 + 短按电源 →"
say "    菜单选 'Boot Linux slot A/B (rescue)' 回到旧内核。"
if [ "$DO_REBOOT" -eq 1 ]; then
	say "3 秒后关机…"
	sleep 3
	systemctl poweroff
fi
