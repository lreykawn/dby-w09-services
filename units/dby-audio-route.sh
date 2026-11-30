#!/bin/sh
# dby-audio-route —— 把 DBY-W09 的 ALSA 路由设成可用状态。
#
# 为什么必须显式设置：这块板是 DPCM（q6asm 前端 + q6afe/q6routing 后端）结构，
# 前端到后端之间没有任何 DAPM 直连，需要用户态打开 mixer 开关建立路径。
# 没有这一步，ALSA 会报：
#
#   MultiMedia1: ASoC: no backend DAIs enabled for MultiMedia1,
#                possibly missing ALSA mixer-based routing or UCM profile
#
# 表现是 snd_pcm_open() 直接返回 -EINVAL —— 播放和采集一起失效，
# 很容易被误判成驱动坏了。
#
# 另一个独立的坑：TX DEC0 MUX 默认是 MSM_DMIC，但这块板没有板载 DMIC，
# 四颗模拟麦克风全接在 WCD938x 上走 SoundWire。DEC0 指着不存在的 DMIC 时，
# SWR_ADC -> DEC0 这段 DAPM 永远不上电，active_decimator 停在 -1，
# tx_macro 会打印 "dec not set"，PGA 保持静音。此时 DSP 收到的是空流，
# 会在几毫秒内把缓冲区全部"读完"，而应用侧因为 hw_ptr 不动最终拿到 EIO。
# 所以 DEC0 MUX 必须显式切到 SWR_MIC。
#
# 幂等：重复执行无副作用。
set -u

CARD=${1:-0}
deadline=$(( $(date +%s) + 30 ))

# 等声卡注册（late-bringup 里 adsp 刚起来时可能还没有 card）
while [ "$(date +%s)" -lt "$deadline" ]; do
	[ -r "/proc/asound/card$CARD/id" ] && break
	sleep 1
done

if [ ! -r "/proc/asound/card$CARD/id" ]; then
	echo "sound card $CARD not present" >&2
	exit 1
fi

set_ctl() {
	# <控件名> <值>；控件不存在不算错误（不同内核/编解码组合略有差异）
	if amixer -c "$CARD" sset "$1" "$2" >/dev/null 2>&1; then
		echo "  ok   $1 = $2"
	else
		echo "  skip $1 (not present or value rejected)"
	fi
}

echo "dby-audio-route: card $CARD ($(cat "/proc/asound/card$CARD/id"))"

# ---- 采集：MultiMedia1 -> TX_CODEC_DMA_TX_3 -> TX macro DEC0 -> WCD938x AMIC ----
# 1) 前端到后端
set_ctl "MultiMedia1 Mixer TX_CODEC_DMA_TX_3" on
# 2) 把 DEC0 的输入从 MSM_DMIC 切到 SoundWire 麦克风（关键）
set_ctl "TX DEC0 MUX" SWR_MIC
# 3) 打开两路模拟麦克风的 ADC
set_ctl "ADC1" on
set_ctl "ADC2" on
# 4) DEC0 接到采集 AIF，SoundWire 才会下发 channel map
set_ctl "TX_AIF1_CAP Mixer DEC0" on

# ---- 播放：MultiMedia2 -> PRIMARY_TDM_RX_0 -> 四颗 TFA9874 ----
set_ctl "PRIMARY_TDM_RX_0 Audio Mixer MultiMedia2" on

# 采集增益：默认 0dB 时深夜环境噪声只有个位数。12/60% 是实测可用值。
set_ctl "ADC1 Volume" 12
set_ctl "ADC2 Volume" 12

echo "dby-audio-route: done"
exit 0
