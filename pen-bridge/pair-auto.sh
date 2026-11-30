#!/bin/bash
# 笔自动配对器：长窗口扫描 + 反复重试 pair，笔一露头就抓。
# 笔侧绑定未知且旧 LTK 已证实无效，必须走完整配对协商出新 key。
PEN=XX:XX:XX:XX:XX:XX
LOG=/tmp/pairap.log
: > "$LOG"

echo "=== $(date) start ===" >> "$LOG"

{
  echo "agent NoInputNoOutput"
  sleep 1
  echo "default-agent"
  sleep 1
  echo "power on"
  sleep 1
  echo "scan on"
  sleep 2
  for i in $(seq 1 110); do
    echo "pair $PEN"
    sleep 2
    if bluetoothctl info "$PEN" 2>/dev/null | grep -q "Paired: yes"; then
      echo "=== PAIRED-OK at attempt $i ===" >> "$LOG"
      echo "trust $PEN"
      sleep 1
      echo "info $PEN"
      sleep 2
      echo "quit"
      exit 0
    fi
  done
  echo "=== TIMEOUT no pair ===" >> "$LOG"
  echo "quit"
} | timeout 260 bluetoothctl >> "$LOG" 2>&1

echo "=== $(date) end ===" >> "$LOG"
