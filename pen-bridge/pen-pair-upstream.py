#!/usr/bin/python3
"""pen-pair-upstream: 按上游（CoWave-Fall / loa）的方法配一次 M-Pencil。

三件事是上游踩出来的、我们之前全没做对的：

1. 笔是 BlueZ 的 **temporary device**。扫描期间对象在，
   StopDiscovery 时 adapter.c:remove_temporary_devices() 直接清掉。
   所以「先 scan off 再 pair」必然 Device not available。
   必须在同一个会话里：InterfacesAdded 抓到它 → 停扫 → 等 1.5s → Pair。

2. 停扫后要等一会儿再 Pair。紧接扫描时控制器对 LE Start Encryption
   回 busy，BlueZ 会把配对取消掉（上游 matepad-pen-pair.py 注释原文）。

3. 连上后 8 秒内必须在 fe42 上 StartNotify，否则笔以 reason 0x13
   主动断开（loa 的 pen-link-keepalive.py 注释原文）。

用法: pen-pair-upstream.py [MAC] [超时秒]
"""
import os
import sys
import time

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

# No default: a MAC address identifies one person's pen. Pass it as argv[1],
# set PEN_MAC, or read it off your own tablet (HarmonyOS Settings › About
# tablet › Status shows the Bluetooth address while the pen is paired there).
DEFAULT_MAC = os.environ.get("PEN_MAC", "")
AGENT = "/org/matepad/penpair"


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


class Agent(dbus.service.Object):
    @dbus.service.method("org.bluez.Agent1", in_signature="", out_signature="")
    def Release(self):
        pass

    @dbus.service.method("org.bluez.Agent1", in_signature="ou", out_signature="")
    def RequestConfirmation(self, device, passkey):
        log(f"agent: confirm {device} {passkey}")

    @dbus.service.method("org.bluez.Agent1", in_signature="o", out_signature="")
    def RequestAuthorization(self, device):
        log(f"agent: authorize {device}")

    @dbus.service.method("org.bluez.Agent1", in_signature="os", out_signature="")
    def AuthorizeService(self, device, uuid):
        log(f"agent: service {device} {uuid}")

    @dbus.service.method("org.bluez.Agent1", in_signature="", out_signature="")
    def Cancel(self):
        log("agent: cancel")


class Pairer:
    def __init__(self, bus, mac, deadline):
        self.bus = bus
        self.mac = mac.upper()
        self.path = "/org/bluez/hci0/dev_" + self.mac.replace(":", "_")
        self.adapter = dbus.Interface(bus.get_object("org.bluez", "/org/bluez/hci0"),
                                      "org.bluez.Adapter1")
        self.om = dbus.Interface(bus.get_object("org.bluez", "/"),
                                 "org.freedesktop.DBus.ObjectManager")
        self.loop = GLib.MainLoop()
        self.deadline = deadline
        self.busy = False
        self.seen = 0
        self.tries = 0
        self.notified = False
        self.connected_once = False
        # 默认不订阅 fe42：实测一订阅，笔就切到华为私有协议、不再暴露 HID 服务，
        # HOG 建不出 hidraw，压力报文无处可来。要试上游那套再显式 --fe42。
        self.want_fe42 = "--fe42" in sys.argv
        bus.add_signal_receiver(self.added, dbus_interface="org.freedesktop.DBus.ObjectManager",
                                signal_name="InterfacesAdded")

    def dev(self):
        return dbus.Interface(self.bus.get_object("org.bluez", self.path),
                              "org.bluez.Device1")

    def props(self):
        try:
            p = dbus.Interface(self.bus.get_object("org.bluez", self.path),
                               "org.freedesktop.DBus.Properties")
            return p.GetAll("org.bluez.Device1")
        except dbus.DBusException:
            return {}

    def bonded(self):
        return bool(self.props().get("Bonded", False))

    # --- scan -----------------------------------------------------------
    def scan(self):
        self.busy = False
        try:
            self.adapter.SetDiscoveryFilter({
                "Transport": "le",
                "Discoverable": dbus.Boolean(False),
                "DuplicateData": dbus.Boolean(True),
            })
            self.adapter.StartDiscovery()
            log("扫描中……")
        except dbus.DBusException as e:
            log(f"扫描失败 {e.get_dbus_name()}，3 秒后重试")
            GLib.timeout_add_seconds(3, self.scan)
            return False
        # 可能已经在对象表里（上一次的临时对象还没被清理）
        if self.path in self.om.GetManagedObjects():
            GLib.idle_add(self.found)
        return False

    def stop_scan(self):
        try:
            self.adapter.StopDiscovery()
        except dbus.DBusException:
            pass

    def added(self, path, ifaces):
        name = str(ifaces.get("org.bluez.Device1", {}).get("Name", ""))
        if "Device1" in ifaces:
            self.seen += 1
            if self.seen % 20 == 0:
                log(f"已发现 {self.seen} 个设备，找 {self.mac}")
        if path == self.path or "Pencil" in name:
            log(f"命中！{path} name={name!r}")
            if path == self.path:
                self.found()

    def found(self):
        if self.busy:
            return False
        self.busy = True
        log("笔出现，停扫并等 1.5s（避开控制器的 encryption busy）")
        self.stop_scan()
        self.tries = 0
        GLib.timeout_add(1500, self.pair)
        return False

    # --- pair -----------------------------------------------------------
    def pair(self):
        if time.time() > self.deadline:
            log("超时，退出")
            self.loop.quit()
            return False
        self.tries += 1
        log(f"Pair 第 {self.tries} 次")
        try:
            self.dev().Pair(reply_handler=self.paired,
                            error_handler=self.pair_failed, timeout=60)
        except dbus.DBusException as e:
            self.pair_failed(e)
        return False

    def pair_failed(self, e):
        if self.bonded():
            log("其实已经 bond 上了")
            self.paired()
            return
        log(f"Pair 失败: {getattr(e, 'get_dbus_name', lambda: '?' )()}")
        if self.tries < 3:
            GLib.timeout_add(2000, self.pair)
        else:
            log("三次失败，重新开始扫描（笔可能只在磁吸唤醒那一下广播）")
            GLib.timeout_add_seconds(2, self.scan)

    def paired(self, *_):
        log("配对成功，设 Trusted 并连接")
        try:
            dbus.Interface(self.bus.get_object("org.bluez", self.path),
                           "org.freedesktop.DBus.Properties").Set(
                               "org.bluez.Device1", "Trusted", dbus.Boolean(True))
        except dbus.DBusException as e:
            log(f"Trusted 设置失败: {e.get_dbus_name()}")
        try:
            self.dev().Connect(reply_handler=self.connected,
                               error_handler=lambda e: (log("连接失败"),
                                                        GLib.timeout_add(500, self.after_connect)),
                               timeout=40)
        except dbus.DBusException:
            self.after_connect()
        GLib.timeout_add(3000, self.after_connect)

    def connected(self, *_):
        log("连接成功")
        self.connected_once = True
        GLib.timeout_add_seconds(4, self.report)
        if self.want_fe42:
            GLib.timeout_add(200, self.after_connect)

    def after_connect(self):
        """8 秒窗口：在 fe42 上订阅厂商通知（仅 --fe42 时）。"""
        if self.notified or not self.want_fe42:
            return False
        try:
            objs = self.om.GetManagedObjects()
        except dbus.DBusException as e:
            log(f"对象表读取失败 {e.get_dbus_name()}")
            return False
        for path, ifaces in objs.items():
            c = ifaces.get("org.bluez.GattCharacteristic1")
            if not c:
                continue
            if not str(c.get("UUID", "")).lower().startswith("0000fe42"):
                continue
            if not str(path).startswith(self.path + "/"):
                continue
            try:
                dbus.Interface(self.bus.get_object("org.bluez", path),
                               "org.bluez.GattCharacteristic1").StartNotify()
                log(f"fe42 已订阅: {path}")
                self.notified = True
                GLib.timeout_add_seconds(5, self.report)
                return False
            except dbus.DBusException as e:
                log(f"fe42 订阅失败: {e.get_dbus_name()} {e}")
        # 服务还没解析完就每秒重试，别错过 8 秒窗口
        if self.connected_once and time.time() < self.deadline:
            GLib.timeout_add_seconds(1, self.after_connect)
        return False

    def report(self):
        """每 5 秒报一次连接状态，直到窗口结束。"""
        if time.time() > self.deadline:
            return False
        c = self.props()
        log("链路: Connected=%s Paired=%s Bonded=%s" % (
            c.get("Connected"), c.get("Paired"), c.get("Bonded")))
        GLib.timeout_add_seconds(5, self.report)
        return False

    def run(self):
        p = self.props()
        if p.get("Bonded"):
            log("笔已经配对过了，直接连")
            self.paired()
        GLib.idle_add(self.scan)
        GLib.timeout_add_seconds(int(max(1, self.deadline - time.time())), self.timeout)
        self.loop.run()

    def timeout(self):
        log(f"窗口结束，共发现 {self.seen} 个设备")
        self.stop_scan()
        self.loop.quit()
        return False


def main():
    mac = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_MAC
    window = int(sys.argv[2]) if len(sys.argv) > 2 else 180
    if not mac:
        log("no MAC given: pass it as argv[1] or set PEN_MAC; will use whatever appears")
    if not os.path.exists("/var/run/dbus/system_bus_socket"):
        log("no system bus")
        return 1
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SystemBus()
    Agent(bus, AGENT)
    try:
        dbus.Interface(bus.get_object("org.bluez", "/org/bluez"),
                       "org.bluez.AgentManager1").RegisterAgent(AGENT, "NoInputNoOutput")
        log("agent 注册成功（NoInputNoOutput / Just Works）")
    except dbus.DBusException as e:
        log(f"agent 注册失败: {e.get_dbus_name()}")
    log(f"目标 {mac}，窗口 {window}s")
    Pairer(bus, mac, time.time() + window).run()
    # 收尾报告
    try:
        p = Pairer(bus, mac, 0).props()
        log("最终状态: Paired=%s Bonded=%s Connected=%s" % (
            p.get("Paired"), p.get("Bonded"), p.get("Connected")))
    except Exception:  # noqa: BLE001
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
