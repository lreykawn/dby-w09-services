#!/bin/bash
# 清配对 + 真扫描 + 自动配对。修掉了 scan on 立即退出（需 bluetoothctl --timeout）。
# 用法：pair-pen2.sh [扫描秒数] [--no-remove]
MAC=XX:XX:XX:XX:XX:XX
ADAPTER=XX:XX:XX:XX:XX:XX
WAIT=${1:-150}
DO_REMOVE=1
[ "$2" = "--no-remove" ] && DO_REMOVE=0

if [ "$DO_REMOVE" = 1 ]; then
    echo "=== 1) 移除旧配对（备份保留）==="
    BK=/root/pen-pairing-backup-$(date +%Y%m%d-%H%M%S)
    [ -d "/var/lib/bluetooth/$ADAPTER/$MAC" ] && cp -a "/var/lib/bluetooth/$ADAPTER/$MAC" "$BK" && echo "  备份 $BK"
    timeout 15 bluetoothctl remove "$MAC" >/dev/null 2>&1
    sleep 1
fi

echo "=== 2) 扫描 ${WAIT}s（笔必须处于可发现状态）==="
: > /tmp/pen-scan2.log
( bluetoothctl --timeout $((WAIT + 5)) scan on > /tmp/pen-scan2.log 2>&1 ) &
SCANPID=$!
found=0
for i in $(seq 1 "$WAIT"); do
    if grep -qi "$MAC" /tmp/pen-scan2.log 2>/dev/null; then
        echo "  第 ${i}s 扫到笔"
        found=1
        break
    fi
    sleep 1
done

if [ "$found" = 0 ]; then
    echo "  !! ${WAIT}s 内没有笔的广播"
    echo "  扫描期间共见到 $(grep -c '\[NEW\] Device' /tmp/pen-scan2.log 2>/dev/null) 个新设备"
    grep '\[NEW\] Device' /tmp/pen-scan2.log 2>/dev/null | grep -iE 'pen|pencil|huawei|0x03c7' | head -5
    kill $SCANPID 2>/dev/null
    timeout 8 bluetoothctl scan off >/dev/null 2>&1
    exit 2
fi

echo "=== 3) 配对 ==="
timeout 40 bluetoothctl pair "$MAC" 2>&1 | sed 's/^/    /'
sleep 2
echo "=== 4) 信任 ==="
timeout 15 bluetoothctl trust "$MAC" 2>&1 | sed 's/^/    /'
echo "=== 5) 连接 ==="
timeout 30 bluetoothctl connect "$MAC" 2>&1 | sed 's/^/    /'
sleep 4
kill $SCANPID 2>/dev/null
timeout 8 bluetoothctl scan off >/dev/null 2>&1

echo "=== 6) 结果 ==="
timeout 15 bluetoothctl info "$MAC" 2>/dev/null | grep -E "Name|Paired|Trusted|Connected|ServicesResolved"
echo "=== 7) LTK ==="
grep -A1 "SlaveLongTermKey" "/var/lib/bluetooth/$ADAPTER/$MAC/info" 2>/dev/null | grep Key
