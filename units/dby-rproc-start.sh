#!/bin/sh
# dby-rproc-start <name>
#
# 按名字启动一个 Qualcomm remoteproc（adsp / slpi / cdsp / mpss）。
#
# 为什么不能硬编码 remoteprocN：编号是内核按 probe 顺序分配的，启用 SLPI
# 之后 0 号就变成了 slpi，写死 remoteproc0 的 adsp 服务会去启动 SLPI，
# 表现为「SLPI 起来了、声音没了」，非常难查。
#
# 幂等：已经在 running 就什么都不做。固件在 SD 卡根文件系统上，所以必须在
# local-fs.target 之后调用，否则 request_firmware 拿到 -2，remoteproc 会
# 永久放弃。
set -u

want=${1:?用法: dby-rproc-start <adsp|slpi|cdsp|mpss>}
deadline=$(( $(date +%s) + 20 ))

while [ "$(date +%s)" -lt "$deadline" ]; do
	for d in /sys/class/remoteproc/remoteproc*; do
		[ -e "$d/name" ] || continue
		[ "$(cat "$d/name" 2>/dev/null)" = "$want" ] || continue

		state=$(cat "$d/state" 2>/dev/null)
		case "$state" in
		running)
			echo "$want already running ($d)"
			exit 0
			;;
		offline)
			echo start > "$d/state" || true
			# 重新读一次，确认真的起来了
			sleep 1
			if [ "$(cat "$d/state" 2>/dev/null)" = "running" ]; then
				echo "$want started ($d)"
				exit 0
			fi
			echo "$want start failed, state=$(cat "$d/state" 2>/dev/null)" >&2
			;;
		*)
			echo "$want is '$state', waiting" >&2
			;;
		esac
	done
	sleep 1
done

echo "$want did not come up within timeout" >&2
exit 1
