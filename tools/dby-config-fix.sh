#!/bin/bash
# ============================================================================
# dby-config-fix.sh -- DBY-W09 (MatePad 11 / SM8250) 内核配置收敛
#
# 这个设备的内核是一个「单一 FIT 内建镜像」：没有 /lib/modules，没有模块树。
# 任何被设成 =m 的驱动都不会被 make Image 编译，也不会出现在设备上，
# 于是依赖它的 consumer 永远拿到 -EPROBE_DEFER，表现为
#   "deferred probe pending (reason unknown)"
# 历史上已经被这个坑咬过三次：TYPEC_QCOM_PMIC / RFKILL / PCI_PWRCTRL_PWRSEQ。
#
# 本脚本把「这台机器真正需要的子系统」的依赖闭包全部收敛成 =y，
# 并在 olddefconfig 之后逐项校验，任何一项没变成 y 都直接报错退出
# （因为 olddefconfig 会静默回退，不校验等于没改）。
#
# 用法：bash dby-config-fix.sh <build-dir>      # build-dir 是 O= 目录
# ============================================================================
set -euo pipefail

KBUILD=${1:?用法: $0 <build-dir>}
KSRC=$(cd "$KBUILD/.." && pwd)/linux-7.2.10
CONFIG=$KBUILD/.config

test -f "$CONFIG" || { echo "缺少 $CONFIG"; exit 1; }
SCFG=$KSRC/scripts/config
test -x "$SCFG" || { echo "缺少 $SCFG"; exit 1; }

# --- 分组说明：每一项都是「设备上确实存在、且必须开机可用」的功能 ----------
# 组 1：WiFi（QCA6390 / ath11k over PCIe0）
WIFI="CFG80211 MAC80211 ATH_COMMON ATH11K ATH11K_PCI ATH11K_DEBUG ATH11K_DEBUGFS
      MAC80211_DEBUGFS PCI_PWRCTRL_PWRSEQ MHI_BUS QRTR_MHI
      CRYPTO_MICHAEL_MIC CRYPTO_CMAC"

# 组 2：蓝牙伴生（HID 外设：键盘/鼠标/手柄/耳机）
BT="BT_HIDP UHID HID_MULTITOUCH INPUT_FF_MEMLESS SND_SOC_BT_SCO"

# 组 3：摄像头（CAMSS + CCI + 两颗 sensor + VCM）与硬件视频解码（Venus）
# 注意：CAMSS/CCI/CAM CC 只是总线与 ISP，真正出画面还必须有 sensor driver
# 内建 —— 少了 VIDEO_OV13B10 / VIDEO_HI846，CAMSS 起来了也没有可用实体，
# 表现为 /dev/video* 一堆但 media-ctl 里没有 sensor entity。
CAM="MEDIA_SUPPORT VIDEO_DEV V4L2_FWNODE VIDEOBUF2_CORE VIDEOBUF2_VMALLOC
     VIDEOBUF2_DMA_CONTIG VIDEOBUF2_DMA_SG MEDIA_CONTROLLER
     VIDEO_QCOM_CAMSS I2C_QCOM_CCI VIDEO_QCOM_VENUS V4L2_MEM2MEM_DEV
     VIDEO_OV13B10 VIDEO_HI846 VIDEO_DW9714
     UDMABUF DMABUF_HEAPS_SYSTEM DMABUF_HEAPS_CMA"

# 组 4：电源/时钟/杂项片上外设
# 注意顺序：LEDS_CLASS_FLASH / MULTICOLOR 必须排在 LEDS_QCOM_* 前面，
# 否则子项依赖三态父项，olddefconfig 会把子项压回 =m。
SOC="LEDS_CLASS_FLASH LEDS_CLASS_MULTICOLOR LEDS_QCOM_FLASH LEDS_QCOM_LPG
     RTC_DRV_PM8XXX INPUT_PM8XXX_VIBRATOR QCOM_SOCINFO QCOM_PBS
     CRYPTO_DEV_QCE CRYPTO_DEV_QCOM_RNG
     POWER_RESET_QCOM_PON NVMEM_SPMI_SDAM QCOM_SPMI_TEMP_ALARM PHY_QCOM_QUSB2
     BT_LEDS"

# 组 4b：SLPI / 传感器链路（SLPI -> /dev/fastrpc-sdsp -> hexagonrpcd -> iio）
SENSOR="QCOM_FASTRPC"

# 组 5：诊断能力 —— pstore 让上一次启动的 dmesg 活过重启，是最省时间的调试手段
DIAG="PSTORE_RAM PSTORE_CONSOLE PSTORE_PMSG PSTORE_BLK RPMSG_CHAR RPMSG_CTRL
      NVMEM_REBOOT_MODE DYNAMIC_DEBUG MAGIC_SYSRQ"

# 组 6：USB 外设支持（U 盘 / USB 网卡 / USB 声卡 / 串口）
USB="USB_STORAGE USB_ACM USB_SERIAL SND_USB_AUDIO USB_NET_CDCETHER USB_NET_RNDIS_HOST"

# 组 7：输入设备 —— 蓝牙触控笔（M-Pencil）靠 hidraw 读原始报文，
# 面板坐标与笔压合并由用户态守护进程通过 uinput 注入。
INPUTDEV="HIDRAW INPUT_UINPUT"

ALL="$WIFI $BT $CAM $SOC $SENSOR $DIAG $USB $INPUTDEV"

echo "== 收敛 $(echo $ALL | wc -w) 个配置项为 =y"
for s in $ALL; do
	"$SCFG" --file "$CONFIG" -e "$s"
done

echo "== olddefconfig（可能一次性回退，跑两次更稳）"
for i in 1 2; do
	make -C "$KSRC" O="$KBUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
	     LOCALVERSION= olddefconfig > /dev/null
done

echo "== 校验（olddefconfig 静默回退检测）"
fail=0
for s in $ALL; do
	# 用 sed 而不是 `grep ... | head`：未设置的项在 .config 里写成
	# "# CONFIG_X is not set"，grep 找不到就返回 1，本脚本开了 pipefail，
	# 于是「没设置」会被当成脚本自身失败直接退出，连报错都看不到。
	v=$(sed -n "s/^CONFIG_${s}=//p" "$CONFIG" | head -1)
	if [ "$v" != "y" ]; then
		printf '   !! %-28s -> %s\n' "$s" "${v:-未设置}"
		fail=$((fail + 1))
	fi
done

if [ "$fail" -ne 0 ]; then
	echo "== 失败：$fail 项没能变成 =y（依赖未满足，需要单独处理）"
	echo "   提示：多半是某个父项还是 =m，把父项也加进对应分组再跑一次。"
	exit 1
fi

echo "== 全部 $(echo $ALL | wc -w) 项已内建"

# ---------------------------------------------------------------------------
# 编译后校验
#
# 教训：make 在 .config 变更后会重跑 syncconfig，依赖不满足的 =y 会被静默
# 压回 =m，所以「跑完本脚本后 .config 是 y」并不等于「编出来的 Image 里有」。
# 唯一可信的判据是 vmlinux 里有没有那个驱动模块的符号。
# ---------------------------------------------------------------------------
if [ "${2:-}" = "--verify-built" ] || [ "${1:-}" = "--verify-built" ]; then
	VMLINUX=$KBUILD/vmlinux
	test -f "$VMLINUX" || { echo "缺少 $VMLINUX，先编译"; exit 1; }

	echo "== 校验 vmlinux 内的驱动符号"
	fail=0
	# 只跑一次 nm 存到临时文件再 grep。
	# 不要写成 `nm ... | grep -q`：grep -q 提前关管道会让 nm 收到 SIGPIPE，
	# 在 `set -o pipefail` 下整条管道被判失败，于是「符号明明存在却报缺失」。
	SYMS=$(mktemp)
	nm "$VMLINUX" 2>/dev/null > "$SYMS" || true
	check_sym() { # <描述> <符号正则>
		if grep -qE "$2" "$SYMS"; then
			printf '   ok   %s\n' "$1"
		else
			printf '   !!   %s\n' "$1"
			fail=$((fail + 1))
		fi
	}
	check_sym "ath11k"            'ath11k_(pci_|core_)'
	check_sym "pci-pwrctrl-pwrseq" 'pwrseq_pwrctrl'
	check_sym "cfg80211"          'cfg80211_init|cfg80211_dev_rename'
	check_sym "mac80211"          'ieee80211_alloc_hw_nm|ieee80211_register_hw'
	check_sym "pwrseq-qcom-wcn"   'pwrseq_qcom_wcn'
	check_sym "qcom-camss"        'qcom_camss|camss_probe'
	check_sym "venus"             'venus_probe|qcom_venus'
	check_sym "fastrpc"           'fastrpc_(device|rpc)_'
	check_sym "pstore-ram"        'ramoops'
	check_sym "q6v5-pas"          'qcom_q6v5_pas'
	rm -f "$SYMS"

	if [ "$fail" -ne 0 ]; then
		echo "== 失败：$fail 个驱动不在 vmlinux 里"
		exit 1
	fi
	echo "== 全部符号存在"
fi
