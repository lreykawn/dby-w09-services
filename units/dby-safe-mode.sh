#!/bin/sh
# dby-safe-mode —— 救援模式：下次启动不进图形界面
#
# ★ 2026-11-25 重写，原因是一个被抓到的假象：
#   这个脚本原来靠「往 /boot/extlinux/extlinux.conf 的 APPEND 行里加
#   systemd.unit=multi-user.target」来实现持久化。但我们的 U-Boot 根本**不读**
#   extlinux.conf —— board/dby-w09.env 里 boot_linux 是
#       ext4load mmc 0:1 ${fit_addr} /dby-w09-kubuntu.itb && bootm ${fit_addr}
#   路径写死，命令行走 env 的 bootargs。证据：/proc/cmdline 与 env 的 bootargs
#   逐字一致（有 rdinit=/init、fbcon=…），而 extlinux 的 APPEND 里根本没有这两个。
#   ⇒ 写 extlinux 是纯写了个寂寞，真正让安全模式生效的只有同一段代码里那句
#     `systemctl set-default multi-user.target`（它一直在起作用，掩盖了这个 bug）。
#   现在只保留后一条，并把 extlinux / 种子文件那些死代码删掉。
#
# 为什么不用内核命令行：我们的 cmdline 唯一来源是 U-Boot env（编译进 recovery 的
# U-Boot 二进制里，CONFIG_ENV_IS_NOWHERE 表示改不了、存不住）。要从用户态改启动
# 行为，只有 extlinux 那种"能被读到"的文件才行 —— 而 U-Boot 现在不读它。
# 要恢复这个能力，得让 boot_linux 改走 sysboot（CONFIG_CMD_SYSBOOT 目前没开）。
#
# 所以安全模式的语义就是：默认 target 变成 multi-user，下次开机停在文本控制台，
# SSH/网络/dby-* 救援工具全都在，不启动 SDDM/Plasma/合成器。
# 这也顺带避开了"半坏的 DTB 上反复 modeset"这类雪崩。
#
# 用法：
#   dby-safe-mode on      下次起进文本控制台（持久）
#   dby-safe-mode off     恢复正常图形启动
#   dby-safe-mode once    立刻切过去，不改持久配置
#   dby-safe-mode status  看当前状态
#
# 注意：本机 `reboot` 会黑屏死住，改完要 `systemctl poweroff` 再按电源键。
# 如果连系统都进不去（新内核挂住），安全模式帮不上忙 —— 那是 A/B 槽位的事：
# 关机 → 按住音量上 + 短按电源 → 菜单选另一个槽。

set -eu

MARK=/run/dby-safe-mode
TEXT=multi-user.target
GRAPH=graphical.target

say() { printf '%s\n' "$*"; }
die() { printf 'dby-safe-mode: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "需要 root"

cur_default() { systemctl get-default 2>/dev/null || echo unknown; }

case "${1:-status}" in
on)
	if [ "$(cur_default)" = "$TEXT" ]; then
		say "已经是安全模式（默认 target = $TEXT）"
	else
		systemctl set-default "$TEXT" >/dev/null || die "set-default 失败"
		say "默认 target：$GRAPH → $TEXT"
	fi
	touch "$MARK"
	say ""
	say "下次开机进文本控制台：SSH、Wi-Fi、dby-repair / dby-selfcheck 都在，"
	say "不会起 SDDM / Plasma / 合成器。"
	say "恢复：dby-safe-mode off"
	say "生效方式：systemctl poweroff，再按电源键开机（不要 reboot）"
	;;
off)
	if [ "$(cur_default)" = "$GRAPH" ]; then
		say "已经是正常模式（默认 target = $GRAPH）"
	else
		systemctl set-default "$GRAPH" >/dev/null || die "set-default 失败"
		say "默认 target：$(cur_default) → $GRAPH"
	fi
	rm -f "$MARK"
	;;
once)
	say "立即切到 $TEXT（不改持久配置）"
	exec systemctl isolate "$TEXT"
	;;
status)
	say "默认 target : $(cur_default)"
	say "图形 target : $(systemctl is-active "$GRAPH" 2>/dev/null || true)"
	say "文本 target : $(systemctl is-active "$TEXT" 2>/dev/null || true)"
	say "标记文件    : $([ -f "$MARK" ] && echo "$MARK 存在" || echo 无)"
	if [ "$(cur_default)" = "$TEXT" ]; then
		say "状态        : 安全模式（下次起文本控制台）"
	else
		say "状态        : 正常（下次起图形界面）"
	fi
	;;
*)
	die "用法：dby-safe-mode {on|off|once|status}"
	;;
esac
