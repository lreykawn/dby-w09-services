#!/usr/bin/python3
"""matepad-pen-pair: keep the M-Pencil connected to BlueZ.

The pen does not connect on its own. On HarmonyOS the stack keeps every
bonded HID device on a controller whitelist and dials it the moment it shows
up; BlueZ only reconnects A2DP/HFP style profiles (plugins/policy.c, gated on
ReconnectUUIDs), so for a HID pen nobody opens the link. It also advertises
without the LE discoverable flag, so Plasma's "Add Device" never lists it --
which is why this is address/name driven instead of user driven.

Two states, both driven from this one daemon:

  * already bonded (the normal case once the bond is in the BlueZ store):
    scan, and the moment the pen advertises, connect. The bond means the
    link is encrypted with the stored LTK, so there is no pairing dance --
    which is what kept failing before (BlueZ kicked off SMP only to be told
    "unknown key" by a pen that is already bonded to this very controller,
    since the adapter address is shared with HarmonyOS).
  * not bonded: pair (Just Works), trust, connect, and let BlueZ write the
    bond for next time. Load the bond from HarmonyOS instead when you can:
    matepad-bt-import / tools/pen-bond.py.

"Advertising right now" is judged by an RSSI update, not by the device
object existing: the object for a bonded device is created when the adapter
powers on, long before the pen is anywhere near.

Finding the pen: /etc/matepad/pen-mac (written by the installer) is the
address we expect, but it is not the only way in -- a rename, a re-pair or
another pen would leave it stale, and the pen's own name is more reliable
than any single address. Anything calling itself "M-Pencil" is adopted.

It never exits: a drop (pen back on its magnet, or a suspend) puts it back
into scanning so the next wake reconnects on its own. That is why the unit
restarts it on failure only -- a clean exit means somebody stopped it.

The pairing path needs a pause after the scan: right after a scan the
controller answered "busy" to the encryption start and BlueZ cancelled it.
"""
import os
import sys
import time

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

MAC_FILE = "/etc/matepad/pen-mac"
AGENT = "/org/matepad/penpair"
DEV_IFACE = "org.bluez.Device1"
OM_IFACE = "org.freedesktop.DBus.ObjectManager"
PEN_NAME = "m-pencil"

RESCAN_AFTER_FAIL = 5      # seconds before going back to scanning
SCAN_SETTLE = 1500         # ms between "seen" and "connect"


def log(msg):
    print(f"matepad-pen-pair: {msg}", flush=True)


class Agent(dbus.service.Object):
    """Accepts the Just Works confirmation; the pen has no input or output."""

    @dbus.service.method("org.bluez.Agent1", in_signature="", out_signature="")
    def Release(self):
        pass

    @dbus.service.method("org.bluez.Agent1", in_signature="ou", out_signature="")
    def RequestConfirmation(self, device, passkey):
        pass

    @dbus.service.method("org.bluez.Agent1", in_signature="o", out_signature="")
    def RequestAuthorization(self, device):
        pass

    @dbus.service.method("org.bluez.Agent1", in_signature="os", out_signature="")
    def AuthorizeService(self, device, uuid):
        pass

    @dbus.service.method("org.bluez.Agent1", in_signature="", out_signature="")
    def Cancel(self):
        pass


def read_mac():
    try:
        with open(MAC_FILE) as fh:
            mac = fh.read().strip().upper()
        if len(mac) == 17:
            return mac
    except OSError:
        pass
    log(f"no usable {MAC_FILE}; going by the device name only")
    return None


class Pairer:
    def __init__(self, bus, mac):
        self.bus = bus
        self.mac = mac
        self.path = "/org/bluez/hci0/dev_" + mac.replace(":", "_") if mac else None
        self.adapter = dbus.Interface(
            bus.get_object("org.bluez", "/org/bluez/hci0"), "org.bluez.Adapter1")
        self.adapter_addr = None
        self.loop = GLib.MainLoop()
        self.state = "idle"          # idle | scanning | connecting | connected
        self.tries = 0
        self.scanning = False
        self._pen_cache = {}         # path -> bool, so RSSI storms stay cheap
        # 连上却在服务发现之前就掉 = 加密没过。笔的 LTK 被别的系统（鸿蒙）
        # 换过之后，这边还拿旧 key 去发 LL_ENC_REQ，华为固件不回报文、
        # 直接静默丢弃，于是 420 ms 链路超时断开，1 秒一轮死循环。
        self.conn_at = 0.0
        self.resolved = False
        self.bad_streak = 0
        self.heal_at = 0.0

        bus.add_signal_receiver(self.on_added, dbus_interface=OM_IFACE,
                                signal_name="InterfacesAdded")
        bus.add_signal_receiver(self.on_props,
                                dbus_interface="org.freedesktop.DBus.Properties",
                                signal_name="PropertiesChanged",
                                path_keyword="path")

    # ---- device helpers -------------------------------------------------
    def obj(self, path=None):
        return self.bus.get_object("org.bluez", path or self.path)

    def props(self, path=None):
        return dbus.Interface(self.obj(path), "org.freedesktop.DBus.Properties")

    def get(self, name, default=None, path=None):
        if not (path or self.path):
            return default
        try:
            return self.props(path).Get(DEV_IFACE, name)
        except dbus.DBusException:
            return default

    def bonded(self):
        if self.get("Paired", False) or self.get("Bonded", False):
            return True
        # A device object created by discovery gets its properties filled in
        # asynchronously, so "Paired" can still be missing for a moment on a
        # pen whose bond is on disk. Reading the store directly is cheap and
        # keeps us from ever calling Pair() on a bonded pen -- pairing again
        # would re-key it and leave HarmonyOS holding a dead LTK.
        return os.path.exists(self.info_path())

    def info_path(self):
        if not (self.adapter_addr and self.mac):
            return "/nonexistent"
        return f"/var/lib/bluetooth/{self.adapter_addr}/{self.mac}/info"

    def is_pen(self, path, props=None):
        """Our address, or anything wearing the pen's name. Cached: every
        advertisement triggers an RSSI change, and a D-Bus round trip per
        beacon would be silly."""
        if self.path and path == self.path:
            return True
        if path in self._pen_cache:
            return self._pen_cache[path]
        if props is None:
            props = {"Name": self.get("Name", "", path)}
        hit = PEN_NAME in str(props.get("Name", "")).lower()
        self._pen_cache[path] = hit
        return hit

    # ---- scanning -------------------------------------------------------
    def start_scan(self):
        if self.state in ("connecting", "connected"):
            return False
        self.state = "scanning"
        self.tries = 0
        try:
            # RSSI 门槛不是省电用的：没有它，bluez 会把周围每台 BLE 设备都建成
            # Device1 对象（实测 47 条 PropertiesChanged/s、每秒 1 个对象增删），
            # GNOME 的蓝牙 pill 跟着 Connected/设备列表抖，看起来就是图标在闪。
            # -85 只砍远处的（实测分布 -93 / -101），1 米内的笔典型 -55~-70，余量够。
            self.adapter.SetDiscoveryFilter({"Transport": "le",
                                             "RSSI": dbus.Int16(-85),
                                             "Discoverable": dbus.Boolean(False),
                                             "DuplicateData": dbus.Boolean(True)})
            self.adapter.StartDiscovery()
            self.scanning = True
        except dbus.DBusException as e:
            log(f"cannot scan ({e.get_dbus_name()}); again in 30 s")
            self.scanning = False
            GLib.timeout_add_seconds(30, self.start_scan)
            return False
        log("scanning for the pen")
        return False

    def stop_scan(self):
        if not self.scanning:
            return
        try:
            self.adapter.StopDiscovery()
        except dbus.DBusException:
            pass
        self.scanning = False

    def on_added(self, path, ifaces):
        props = ifaces.get(DEV_IFACE)
        if props is not None and self.is_pen(path, props) and "RSSI" in props:
            self.seen(path)

    def on_props(self, iface, changed, invalid, path=None):
        if iface != DEV_IFACE or path is None:
            return
        if "Connected" in changed:
            if changed["Connected"]:
                if self.state != "connected":
                    self.state = "connected"
                    self.path = path
                    self.conn_at = time.monotonic()
                    self.resolved = False
                    self.stop_scan()
                    log(f"pen connected ({path.rsplit('/', 1)[-1][4:].replace('_', ':')})")
            elif self.state == "connected":
                life = time.monotonic() - self.conn_at
                self.state = "idle"
                if not self.resolved and life < 3.0:
                    self.bad_streak += 1
                    log(f"pen dropped after {life:.1f}s with no GATT "
                        f"({self.bad_streak}/3)")
                    if self.bad_streak >= 3:
                        self.heal_stale_bond()
                        return
                else:
                    self.bad_streak = 0
                    log("pen dropped; back to scanning")
                GLib.timeout_add_seconds(2, self.start_scan)
        elif "ServicesResolved" in changed:
            # 服务枚举成功 == 链路加密成功，这才是「真的连上了」。
            if changed["ServicesResolved"] and path == self.path:
                self.resolved = True
                self.bad_streak = 0
                log("笔的服务已枚举（链路加密正常）")
        elif "RSSI" in changed and self.is_pen(path):
            self.seen(path)

    # ---- stale-bond self-heal -------------------------------------------
    def heal_stale_bond(self):
        """笔被别的系统重配过 → 我们的 LTK 作废 → 只能丢掉旧 bond 重配。

        华为这支笔对验算不通过的 LL_ENC_REQ 不做任何回应（不回
        LL_REJECT_IND），表现就是 420 ms supervision timeout，而不是
        「PIN or Key Missing」。所以判据只能是「连上了但服务发现永远没成」。
        """
        now = time.monotonic()
        self.bad_streak = 0
        if now - self.heal_at < 300:
            log("又是连上即掉，但 5 分钟内刚自愈过，退避 60 s 再试")
            GLib.timeout_add_seconds(60, self.start_scan)
            return False
        self.heal_at = now
        log("连续 3 次连上但 GATT 枚举失败 → 判定配对密钥失效（多半被鸿蒙换过），"
            "清除旧 bond 后重新配对")
        try:
            self.adapter.RemoveDevice(self.path)
        except dbus.DBusException as e:
            log(f"清除旧 bond 失败：{e.get_dbus_name()}")
        self.state = "idle"
        GLib.timeout_add_seconds(5, self.start_scan)
        return False

    # ---- startup --------------------------------------------------------
    def check_current(self):
        """守护重启时笔往往已经连着（服务重启不影响已建立的链路）。"""
        if self.path and self.get("Connected", False):
            self.state = "connected"
            self.resolved = bool(self.get("ServicesResolved", False))
            log("启动时笔已连接" + ("（服务已枚举）" if self.resolved else ""))
            return False
        self.start_scan()
        return False

    # ---- connect --------------------------------------------------------
    def seen(self, path=None):
        if self.state in ("connecting", "connected"):
            return False
        if path:
            if not self.path or path != self.path:
                log(f"adopting {path.rsplit('/', 1)[-1][4:].replace('_', ':')}")
            self.path = path
            self.mac = path.rsplit("/", 1)[-1][4:].replace("_", ":").upper()
        if self.get("Connected", False):
            self.state = "connected"
            log("pen already connected")
            return False
        self.state = "connecting"
        log("pen in the air; connecting")
        self.stop_scan()
        GLib.timeout_add(SCAN_SETTLE, self.connect)
        return False

    def connect(self):
        if not self.bonded():
            return self.pair()
        self.tries += 1
        dbus.Interface(self.obj(), DEV_IFACE).Connect(
            reply_handler=self.connected, error_handler=self.connect_failed,
            timeout=45)
        return False

    def connect_failed(self, e):
        if self.get("Connected", False):
            return self.connected()
        if self.tries < 4:
            log(f"connect try {self.tries}: {e.get_dbus_name()}; again")
            GLib.timeout_add_seconds(2, self.connect)
        else:
            log(f"connect failed ({e.get_dbus_name()}); rescanning")
            self.state = "idle"
            GLib.timeout_add_seconds(RESCAN_AFTER_FAIL, self.start_scan)
        return False

    def connected(self, *_):
        self.state = "connected"
        try:
            self.props().Set(DEV_IFACE, "Trusted", dbus.Boolean(True))
        except dbus.DBusException:
            pass
        log("pen connected and trusted")
        return False

    # ---- pair (only when there is no bond yet) --------------------------
    def pair(self):
        log("not bonded yet; pairing")
        dbus.Interface(self.obj(), DEV_IFACE).Pair(
            reply_handler=self.connected, error_handler=self.pair_failed,
            timeout=60)
        return False

    def pair_failed(self, e):
        if self.bonded() or self.get("Connected", False):
            return self.connected()
        if self.tries < 4:
            self.tries += 1
            log(f"pair try {self.tries}: {e.get_dbus_name()}; again")
            GLib.timeout_add_seconds(2, self.connect)
        else:
            log(f"pairing failed ({e.get_dbus_name()}); rescanning")
            self.state = "idle"
            GLib.timeout_add_seconds(RESCAN_AFTER_FAIL, self.start_scan)
        return False

    # ---- mainloop -------------------------------------------------------
    def health(self):
        """Keep the scan alive: suspend and adapters like to drop it."""
        if self.state == "idle" or (self.state == "scanning" and not self.scanning):
            self.start_scan()
        return True

    def run(self):
        try:
            self.adapter_addr = str(dbus.Interface(
                self.bus.get_object("org.bluez", "/org/bluez/hci0"),
                "org.freedesktop.DBus.Properties").Get(
                    "org.bluez.Adapter1", "Address")).upper()
        except dbus.DBusException:
            pass
        dbus.Interface(self.bus.get_object("org.bluez", "/org/bluez"),
                       "org.bluez.AgentManager1").RegisterAgent(
                           AGENT, "NoInputNoOutput")
        self.check_current()
        GLib.timeout_add_seconds(10, self.health)
        self.loop.run()


def main():
    if not os.path.exists(MAC_FILE):
        log(f"no {MAC_FILE}: matching on the name instead")
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SystemBus()
    Agent(bus, AGENT)
    Pairer(bus, read_mac()).run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
