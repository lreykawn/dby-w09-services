#!/usr/bin/python3
"""pen-hpp: 按 CoWave-Fall 的 HwBluetoothPencilManager 流程给 M-Pencil 发 HPP 命令。

笔连上后不会自己上报压力，必须依次收到：
  * 2d 06 01 01 01  —— 「本机支持多屏/面板匹配协议」(MbbHelper.sendSupportFeature)
  * 2d 01 01 01 <c> —— 面板匹配码 (MbbHelper.sendMultiScreenEvent)，c ∈ {0,2,3}
  * 0x53 ...        —— 面板参数 (HppHelper.setTpParam)，没有它笔只做悬停

本脚本依次试匹配码，并在每步后观察 fe42 是否有报文。
"""
import sys
import time

import dbus
import dbus.mainloop.glib
from gi.repository import GLib

PREFIX = "/org/bluez/hci0/dev_70_61_EE_57_10_4D"
MBB = 0x2D
WINDOW = int(sys.argv[1]) if len(sys.argv) > 1 else 12

dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
bus = dbus.SystemBus()
om = dbus.Interface(bus.get_object("org.bluez", "/"),
                    "org.freedesktop.DBus.ObjectManager")
loop = GLib.MainLoop()

got = {}
send_path = None
recv_path = None


def log(m):
    print(f"[{time.strftime('%H:%M:%S')}] {m}", flush=True)


def on_value(iface, changed, inval, path=None):
    v = changed.get("Value")
    if v is None:
        return
    d = bytes(v)
    got["n"] = got.get("n", 0) + 1
    if got["n"] <= 40:
        print(f"    pen -> {d.hex()}", flush=True)


def write(pkt):
    try:
        obj = dbus.Interface(bus.get_object("org.bluez", send_path),
                             "org.bluez.GattCharacteristic1")
        obj.WriteValue(dbus.Array(pkt, signature="y"), {"type": "command"})
        log(f"pen <- {bytes(pkt).hex()}")
        return True
    except dbus.DBusException as e:
        log(f"写入失败 {bytes(pkt).hex()}: {e.get_dbus_name()}")
        return False


def main():
    global send_path, recv_path
    objs = om.GetManagedObjects()
    for path, ifaces in objs.items():
        sp = str(path)
        if not sp.startswith(PREFIX + "/"):
            continue
        c = ifaces.get("org.bluez.GattCharacteristic1")
        if not c:
            continue
        u = str(c.get("UUID", "")).lower()
        if u.startswith("0000fe41"):
            send_path = sp
        elif u.startswith("0000fe42"):
            recv_path = sp
    if not send_path:
        log("没有 fe41，笔可能没连上")
        return 1
    log(f"send={send_path} recv={recv_path}")
    if recv_path:
        bus.add_signal_receiver(on_value,
                                dbus_interface="org.freedesktop.DBus.Properties",
                                signal_name="PropertiesChanged", path=recv_path)
        try:
            dbus.Interface(bus.get_object("org.bluez", recv_path),
                           "org.bluez.GattCharacteristic1").StartNotify()
            log("fe42 已订阅")
        except dbus.DBusException as e:
            log(f"fe42 订阅失败 {e.get_dbus_name()}")

    # 1. 支持多屏
    write([MBB, 6, 1, 1, 1])
    time.sleep(1)
    before = got.get("n", 0)
    # 2. 依次试面板匹配码
    for code in (0, 2, 3):
        write([MBB, 1, 1, 1, code])
        log(f"匹配码 {code} 已发，观察 {WINDOW}s（请用笔书写）")
        end = time.time() + WINDOW
        while time.time() < end:
            GLib.MainContext.default().iteration(False)
            time.sleep(0.02)
        log(f"这段收到 {got.get('n', 0) - before} 个报文")
        if got.get("n", 0) - before > 5:
            log(f"*** 匹配码 {code} 有效 ***")
            break
        before = got.get("n", 0)
    log(f"总计 {got.get('n', 0)} 个报文")
    return 0


if __name__ == "__main__":
    sys.exit(main())
