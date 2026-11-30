#!/bin/bash
# pen-grab —— 笔一出现就抓住它。
#
# 背景：M-Pencil 平时深度休眠不广播，只在被唤醒后短暂广播几秒（实测 RSSI -30 时
# 也只有零星几个 ADV_IND）。bluez 在 discovery 停止后会把未配对设备从 D-Bus 删掉，
# 所以「先 scan 再 pair」这条顺序必然扑空 —— 必须保持 discovery 一直开着，
# 并在发现的第一时间 pair。
#
# 用法：pen-grab.sh [轮数]     日志 /tmp/pen-grab.log
ADDR=XX:XX:XX:XX:XX:XX
L=/tmp/pen-grab.log
SCAN=/tmp/pen-scan.out
ROUNDS=${1:-150}
: > "$L"; : > "$SCAN"
log(){ echo "[$(date +%H:%M:%S)] $*" >> "$L"; }

log "START 持续 discovery + 即时配对（$ROUNDS 轮）"
# stdbuf -oL：bluetoothctl 输出到文件默认全缓冲，不强制行缓冲就永远读不到新行
stdbuf -oL bluetoothctl --timeout $((ROUNDS * 2 + 30)) scan on >> "$SCAN" 2>&1 &
SCANPID=$!

hit=0
for i in $(seq 1 "$ROUNDS"); do
  if grep -qiE "70:61:EE|M-Pencil" "$SCAN" 2>/dev/null; then
    hit=1
    log "round=$i ★ 笔出现在广播里"
    out=$(printf 'agent NoInputNoOutput\ndefault-agent\ntrust %s\npair %s\nconnect %s\nquit\n' \
          "$ADDR" "$ADDR" "$ADDR" | timeout 45 bluetoothctl 2>&1)
    log "pair 结果: $(echo "$out" | grep -iE 'successful|failed|not available|already|Attempting|Connected' | tr '\n' '|' | cut -c1-240)"
    sleep 2
    if bluetoothctl info "$ADDR" 2>/dev/null | grep -q "Connected: yes"; then
      log "CONNECTED round=$i"
      log "hidraw: $(ls /dev/hidraw* 2>/dev/null | tr '\n' ' ')"
      for f in /sys/class/hidraw/hidraw*/device/uevent; do
        [ -e "$f" ] && log "  HID: $(grep HID_NAME "$f" 2>/dev/null)"
      done
      kill $SCANPID 2>/dev/null
      exit 0
    fi
    # 一次没成，把 scan 输出截断，等下一批广播再试
    : > "$SCAN"
  fi
  [ $((i % 20)) -eq 0 ] && log "round=$i 累计命中=$hit 仍在等"
  sleep 2
done
kill $SCANPID 2>/dev/null
log "TIMEOUT（笔始终没出现或配对失败）"
exit 1
