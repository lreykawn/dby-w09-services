#!/usr/bin/python3
"""pen-listen: 订阅 M-Pencil 全部可通知特征，打印原始报文。

用途：确认压力到底走哪条 GATT 特征、什么格式。笔的 HID 服务(0x1812)
有时不暴露，那时 hidraw 不存在，只能从厂商特征里找。
"""
import sys
import time

import dbus
import dbus.mainloop.glib
from gi.repository import GLib

PREFIX = "/org/bluez/hci0/dev_70_61_EE_57_10_4D/"
WINDOW = int(sys.argv[1]) if len(sys.argv) > 1 else 40

dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
bus = dbus.SystemBus()
om = dbus.Interface(bus.get_object("org.bluez", "/"),
                    "org.freedesktop.DBus.ObjectManager")

count = {}
loop = GLib.MainLoop()


def on_value(path, iface, changed, invalidated, label=None):
    v = changed.get("Value")
    if v is None:
        return
    d = bytes(v)
    count[label] = count.get(label, 0) + 1
    n = count[label]
    if n <= 8 or n % 50 == 0:
        print(f"{label:<26} {d.hex()}", flush=True)


def make_handler(label):
    def handler(iface, changed, invalidated, path=None):
        on_value(path, iface, changed, invalidated, label)
    return handler


def main():
    objs = om.GetManagedObjects()
    subs = 0
    for path, ifaces in objs.items():
        if not str(path).startswith(PREFIX):
            continue
        c = ifaces.get("org.bluez.GattCharacteristic1")
        if not c:
            continue
        flags = [str(x) for x in c.get("Flags", [])]
        if "notify" not in flags:
            continue
        label = str(c.get("UUID", ""))[:8] + "@" + str(path).split("/")[-1]
        bus.add_signal_receiver(
            make_handler(label),
            dbus_interface="org.freedesktop.DBus.Properties",
            signal_name="PropertiesChanged", path=str(path))
        count.setdefault(label, 0)
        try:
            dbus.Interface(bus.get_object("org.bluez", str(path)),
                           "org.bluez.GattCharacteristic1").StartNotify()
            print(f"subscribed {label} flags={','.join(flags)}", flush=True)
            subs += 1
        except dbus.DBusException as e:
            print(f"failed {label}: {e.get_dbus_name()}", flush=True)
    print(f"total {subs} 个特征，窗口 {WINDOW}s，请开始书写", flush=True)
    GLib.timeout_add_seconds(WINDOW, lambda: (loop.quit(), False)[1])
    loop.run()
    print("=== 统计 ===", flush=True)
    for k, v in sorted(count.items(), key=lambda x: -x[1]):
        print(f"{k:<26} {v}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
