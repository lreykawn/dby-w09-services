#!/bin/sh
# dby-usb-rescue —— 把卡在 deferred-probe 队列里的 dwc3 拉起来，并把角色对齐
#
# 现象：冷启动时 dwc3_core_init() 返回 -EPROBE_DEFER（QMP combo PHY 那时还没
# probe 完）。这个结论是硬的：dev_err_probe() 只在 -EPROBE_DEFER 时记录
# deferred_probe_reason 而不打印错误，日志里那句
#   "deferred probe pending: dwc3: failed to initialize core"
# 就是它写进 reason 的原文。
#
# 麻烦在于进队之后**没人踢**：实测 11.8 s 入队，直到 103 s 用户插上 U 盘才有
# 外部事件把它唤醒，中间 91 秒 USB 完全不可用。
#
# 两段修复，顺序不能颠倒（2026-11-18 真机验证）：
#   1. 直接给 dwc3 写 bind —— 光重绑 typec 是叫不醒它的（实测等满 40 s 仍
#      deferred）。强制 bind 能成功，但起来后角色是 device。
#   2. 再重绑 typec —— 它会把 CC 上读到的角色重新下发，dwc3 切到 host，
#      xhci 注册，插着的盘立刻枚举。
#
# 只在真的不对时动手：dwc3 已绑定 + typec 已经是 host + xhci 已在，就完全不碰，
# 避免打断正在传的数据。
set -u

DWC3_DRV=/sys/bus/platform/drivers/dwc3
DWC3_DEV=a600000.usb
TYC_DRV=/sys/bus/platform/drivers/qcom,pmic-typec
TYC_DEV=c440000.spmi:pmic@2:typec@1500
XHCI_DRV=/sys/bus/platform/drivers/xhci-hcd
ROLE_SW=/sys/class/usb_role/a600000.usb-role-switch

log() { echo "dby-usb-rescue: $*"; }

dwc3_bound() { [ -e "$DWC3_DRV/$DWC3_DEV" ]; }
typec_bound() { [ -e "$TYC_DRV/$TYC_DEV" ]; }

# data_role 的当前值写在方括号里，例如 "[host] device"。
typec_is_host() {
	[ -r /sys/class/typec/port0/data_role ] &&
		grep -q '\[host\]' /sys/class/typec/port0/data_role 2>/dev/null
}

# 仅用于打印，别拿它做判断。
typec_role() {
	cat /sys/class/typec/port0/data_role 2>/dev/null || echo unknown
}

xhci_live() {
	ls "$XHCI_DRV" 2>/dev/null | grep -q '^xhci-hcd\..*\.auto$'
}

rebind_typec() {
	log "rebinding $TYC_DEV so the CC role gets re-issued"
	echo "$TYC_DEV" > "$TYC_DRV/unbind" 2>/dev/null || true
	sleep 1
	echo "$TYC_DEV" > "$TYC_DRV/bind" 2>/dev/null || true
	sleep 3
}

# 阶段 1+2：轮询试探 bind，最多 30 秒。
#
# 不「先死等 20 秒再动手」：dwc3 卡住是因为 PHY 没就绪，而 PHY 什么时候就绪
# 并不固定（实测 typec 要 12~26 s 才 probe 完）。每 2 秒试一次，PHY 一好就
# 立刻接上，比固定延时快得多，也不会因为等太短而白跑一趟。
#
# bind 失败时内核不会刷错误（-EPROBE_DEFER 只记 reason），日志是干净的。
i=0
bound_via=natural
while [ "$i" -lt 30 ]; do
	dwc3_bound && break
	echo "$DWC3_DEV" > "$DWC3_DRV/bind" 2>/dev/null || true
	sleep 1
	i=$((i + 1))
	bound_via=forced
done

if ! dwc3_bound; then
	log "FAILED: dwc3 still unbound after ${i}s of polling; see 'dmesg | grep -i dwc3'" >&2
	exit 1
fi

log "dwc3 bound (${bound_via}, ${i}s)"

# 绑定成功之后先别急着碰 typec：dwc3 起来后 xhci 通常 100 ms 内就注册，
# 这时候角色其实已经是对的。实测 2026-11-18 那次重启里脚本在 25.910 s 判
# 「typec=host 但 xhci 没在」→ 重绑 typec，结果把 25.985 s 刚建好的 xhci
# 在 26.06 s 拆掉、28.3 s 才重建，多断了 2.3 s 还让 U 盘重新枚举一遍。
# 给 3 秒观察窗，xhci 自己出来就当没事。
if xhci_live; then
	log "xhci already up after bind; nothing to align"
	exit 0
fi

i=0
while [ "$i" -lt 3 ]; do
	xhci_live && break
	sleep 1
	i=$((i + 1))
done

if xhci_live; then
	log "xhci came up ${i}s after bind; nothing to align"
	exit 0
fi

# 阶段 3：角色对齐。typec 认为该是 host、可 xhci 却没注册，说明 dwc3 是在
# typec 之后才绑上的，错过了那次 role 下发 —— 重绑一次 typec 补上。
#
# 这里必须先等 typec 绑上。dwc3 现在有可能很早就自然绑好（DT 里打断了
# phy 的 devlink 环之后），而 typec 要晚得多；如果这时候就判「dwc3 已绑、
# 无需处理」直接退出，等 typec 稍后 probe 完发现角色没下发，就再没人管了。
i=0
while [ "$i" -lt 20 ]; do
	typec_bound && break
	sleep 1
	i=$((i + 1))
done

if ! typec_bound; then
	log "typec driver not bound after ${i}s; nothing to align"
	exit 0
fi

if typec_is_host && ! xhci_live; then
	rebind_typec

	# 重绑 typec 只是让它重新走一遍探测；CC 上的判定已经读过了，通常不会
	# 再「下发」一次。实测重绑后角色仍可能停在 device。最后的手段是直接写
	# 角色开关 —— 实测 `echo host > .../role` 后 xhci 立刻注册。
	#
	# 只在 typec 明确报 host 时才这么干：typec 报 device 说明接的是充电器或
	# 上位机，那时 dwc3 就该是 gadget，没有 xhci 是**正确**状态，不能强推。
	if ! xhci_live; then
		log "typec still says host but xhci absent; forcing role=host"
		echo host > "$ROLE_SW/role" 2>/dev/null || true
		sleep 3
	fi

	if xhci_live; then
		log "xhci up, role aligned"
	else
		# 退出码保持 0：这只是 USB 没对齐，不该让开机多一个红字单元。
		log "WARN: typec=$(typec_role) 但 xhci 仍缺席（重绑 + 强推都试过）" >&2
	fi
else
	log "nothing to align (typec=$(typec_role))"
fi

exit 0
