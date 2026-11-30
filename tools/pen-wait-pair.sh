#!/bin/bash
# 等 M-Pencil 广播并自动配对（NoInputNoOutput agent，免交互）
ADDR=XX:XX:XX:XX:XX:XX
L=/tmp/pen-pair.log
: > "$L"
log(){ echo "[$(date +%H:%M:%S)] $*" >> "$L"; }

log "START 等待笔广播"
for i in $(seq 1 24); do
  seen=$(timeout 11 bluetoothctl --timeout 9 scan on 2>&1 | grep -icE "pencil|70:61:EE" || true)
  log "round=$i 扫描命中=$seen"
  known=0
  bluetoothctl info "$ADDR" 2>/dev/null | grep -q "Address:" && known=1
  if [ "$seen" -gt 0 ] || [ "$known" = 1 ]; then
    out=$(echo -e "agent NoInputNoOutput\ndefault-agent\npair $ADDR\ntrust $ADDR\nconnect $ADDR\nquit" | timeout 30 bluetoothctl 2>&1)
    log "配对输出: $(echo "$out" | grep -iE 'successful|failed|not available' | tr '\n' '|' | cut -c1-260)"
    if bluetoothctl info "$ADDR" 2>/dev/null | grep -q "Connected: yes"; then
      log "PAIRED_OK round=$i"
      log "hidraw: $(ls /dev/hidraw* 2>/dev/null | tr '\n' ' ')"
      for f in /sys/class/hidraw/hidraw*/device/uevent; do
        [ -e "$f" ] && log "  $(grep HID_NAME "$f" 2>/dev/null)"
      done
      exit 0
    fi
  fi
  sleep 2
done
log "TIMEOUT"
