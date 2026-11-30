#!/bin/bash
# 清掉笔的旧配对，重新扫描 + 配对 + 连接。
# 用法：pair-pen.sh [扫描秒数]
MAC=XX:XX:XX:XX:XX:XX
ADAPTER=XX:XX:XX:XX:XX:XX
WAIT=${1:-90}

echo "=== 1) 备份旧配对并移除 ==="
BK=/root/pen-pairing-backup-$(date +%Y%m%d-%H%M%S)
if [ -d "/var/lib/bluetooth/$ADAPTER/$MAC" ]; then
    cp -a "/var/lib/bluetooth/$ADAPTER/$MAC" "$BK" && echo "  备份到 $BK"
fi
echo "  移除前状态："
bluetoothctl info "$MAC" 2>/dev/null | grep -E "Name|Paired|Connected" | sed 's/^/    /'
timeout 15 bluetoothctl remove "$MAC" 2>&1 | sed 's/^/    /'
sleep 2

echo "=== 2) 扫描 ${WAIT}s（笔需在广播）==="
( timeout $((WAIT + 5)) bluetoothctl scan on > /tmp/pen-scan.log 2>&1 ) &
SCANPID=$!
found=0
for i in $(seq 1 "$WAIT"); do
    if timeout 5 bluetoothctl devices 2>/dev/null | grep -qi "$MAC"; then
        echo "  第 ${i}s 发现笔"
        found=1
        break
    fi
    sleep 1
done
if [ "$found" = 0 ]; then
    echo "  !! ${WAIT}s 内没扫到笔 —— 它可能贴在磁吸上休眠"
    kill $SCANPID 2>/dev/null
    exit 2
fi
sleep 2

echo "=== 3) 配对 ==="
timeout 40 bluetoothctl pair "$MAC" 2>&1 | sed 's/^/    /'
sleep 2
echo "=== 4) 信任 ==="
timeout 15 bluetoothctl trust "$MAC" 2>&1 | sed 's/^/    /'
sleep 1
echo "=== 5) 连接 ==="
timeout 30 bluetoothctl connect "$MAC" 2>&1 | sed 's/^/    /'
sleep 4
kill $SCANPID 2>/dev/null
timeout 10 bluetoothctl scan off >/dev/null 2>&1

echo "=== 6) 结果 ==="
timeout 15 bluetoothctl info "$MAC" 2>/dev/null | grep -E "Name|Alias|Paired|Trusted|Connected|ServicesResolved|UUID: Generic Access"
echo "=== 7) 新 LTK ==="
grep -A1 "SlaveLongTermKey\|PeripheralLongTermKey" "/var/lib/bluetooth/$ADAPTER/$MAC/info" 2>/dev/null | grep Key
