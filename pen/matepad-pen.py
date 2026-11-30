#!/usr/bin/env python3
"""matepad-pen —— 把面板笔坐标与蓝牙笔压力合成一个平板设备，并做掌拒。

背景：DBY-W09 的笔有两条独立链路
  * 面板扫描（novatek-n9z）→ "Novatek N9Z Stylus"，只给悬浮坐标和 BTN_TOOL_PEN
  * 笔的 BLE HID 报文 → report 0x55（17 字节），偏移 3/5/7/9 是四路 16 位压力

BlueZ 5.72 的 HOG 在读笔的 CCC 描述符时失败（Read Not Permitted），
建不出 hidraw，但笔本身一直在主动推 0x55 通知（不需要 CCC 订阅），
所以这里直接从 HCI 监听通道剥出 ATT 通知，省掉补丁 BlueZ 这一步。

掌拒：接管 "Novatek N9Z Touchscreen"，笔尖接触期间（+ 抬笔 holdoff）
丢弃手指事件，并把这个期间已经在按的接触标记为 blocked，
直到它自己抬起才放行——避免笔一离开手掌就变成一次点击。

用法:
    matepad-pen [-v] [--tip 25] [--holdoff 150] [--no-touch] [--palm-major 0]
"""
import argparse
import ctypes
import fcntl
import glob
import math
import os
import pwd
import re
import select
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

# ---- 常量 ----------------------------------------------------------------
EV_SYN, EV_KEY, EV_ABS = 0x00, 0x01, 0x03
SYN_REPORT = 0
ABS_X, ABS_Y, ABS_PRESSURE = 0x00, 0x01, 0x18
ABS_MT_SLOT, ABS_MT_TOUCH_MAJOR = 0x2F, 0x30
ABS_MT_POSITION_X, ABS_MT_POSITION_Y = 0x35, 0x36
ABS_MT_TRACKING_ID, ABS_MT_PRESSURE = 0x39, 0x3A
BTN_TOOL_PEN, BTN_TOUCH = 0x140, 0x14A
BTN_STYLUS, BTN_STYLUS2 = 0x14B, 0x14C
BTN_TOOL_RUBBER = 0x145
KEY_F20 = 0xBC
INPUT_PROP_DIRECT = 0x01

BTPROTO_HCI = 1
HCI_CHANNEL_MONITOR = 2
HCI_DEV_NONE = 0xFFFF
ACL_RX_PKT = 5
ATT_HANDLE_VALUE_NTF = 0x1B
L2CAP_CID_ATT = 0x0004
PEN_REPORT_ID = 0x55
PEN_REPORT_LEN = 17

# 华为 HPP 的接收特征（笔 → 主机，0x55 压力通知就在它上面）。
# 只有它的 CCC 被写成 0x0001 之后，笔才开始推报文。
HPP_RECV_UUID = "0000fe42-cc7a-482a-984a-7f2ed5b3e512"

UI_DEV_SETUP = 0x405C5503      # _IOW('U', 3, struct uinput_setup)      92 字节
UI_ABS_SETUP = 0x401C5504      # _IOW('U', 4, struct uinput_abs_setup)  28 字节
UI_DEV_CREATE = 0x5501
UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_SET_ABSBIT = 0x40045567
UI_SET_PROPBIT = 0x4004556E
EVIOCGRAB = 0x40044590

# 原始 tracking id 流水（每行一个 id 分配/释放）。只在 /dev/shm 里，重启丢。
MTLOG_PATH = "/dev/shm/mt-raw"
INPUT_EVENT = struct.Struct("@llHHi")   # 64 位平台 24 字节

# EVIOCG* 都是 _IOC(_IOC_READ, 'E', nr, len)
def _ev_ioc(nr, size):
    return 0x80000000 | (size << 16) | (0x45 << 8) | nr


EVIOCGNAME256 = _ev_ioc(0x06, 256)
EVIOCGBIT = lambda ev, n: _ev_ioc(0x20 + ev, n)
EVIOCGABS = lambda code: _ev_ioc(0x40 + code, 24)


def ioctl_buf(fd, req, size):
    buf = ctypes.create_string_buffer(size)
    fcntl.ioctl(fd, req, buf)
    return buf.raw


def device_name(fd):
    return ioctl_buf(fd, EVIOCGNAME256, 256).split(b"\0")[0].decode("utf-8", "replace")


def absinfo(fd, code):
    return struct.unpack("6i", ioctl_buf(fd, EVIOCGABS(code), 24))


def bits(fd, ev, nbytes):
    raw = ioctl_buf(fd, EVIOCGBIT(ev, nbytes), nbytes)
    return [i * 8 + j for i, b in enumerate(raw) for j in range(8) if b >> j & 1]


def find_device(name):
    """按名字找 event 节点，返回 (path, fd)。

    **先读 sysfs 的名字，再 open 命中的那一个。** 原来是对每个节点
    open + EVIOCGNAME 试探：本机 13 个 event 节点实测 236~293 ms
    （open 某些设备会等 probe），而读 /sys/class/input/*/device/name
    只要 0.3 ms，快 500 倍。

    这不是微优化：open_shortcuts() 在找不到笔的键盘节点时每 3 s 重试
    一次，240 ms 的阻塞让面板 130 Hz 的坐标帧在主循环里积压，然后一次
    性吐出——用户感觉是「笔迹每隔 3 秒停一下再跳过去」。2026-11-24
    用 /dev/shm/pen-trace 抓到断包全部落在 X.94X 秒、间隔严格 3.00 s、
    长度 173~335 ms，与 find_device 的耗时完全同量级。
    """
    for entry in sorted(os.listdir("/sys/class/input")):
        if not entry.startswith("event"):
            continue
        try:
            with open("/sys/class/input/%s/device/name" % entry) as f:
                if f.read().strip() != name:
                    continue
        except OSError:
            continue
        path = os.path.join("/dev/input", entry)
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        except OSError:
            continue
        return path, fd
    return None, None


def probe_caps(fd):
    """读设备的 ev/key/abs 能力，用来把 uinput 设备做成一样的。"""
    evs = [e for e in bits(fd, 0x00, 8) if e in (EV_KEY, EV_ABS)]
    keys = bits(fd, EV_KEY, 0x30) if EV_KEY in evs else []
    abss = {}
    if EV_ABS in evs:
        for code in bits(fd, EV_ABS, 0x50):
            _v, mn, mx, fz, fl, rs = absinfo(fd, code)
            abss[code] = (mn, mx, fz, fl, rs)
    return {"ev": evs, "key": keys, "abs": abss,
            "prop": [INPUT_PROP_DIRECT] if INPUT_PROP_DIRECT in _props(fd) else []}


def _props(fd):
    # EVIOCGPROP = _IOC(_IOC_READ, 'E', 0x09, len)
    try:
        raw = ioctl_buf(fd, _ev_ioc(0x09, 8), 8)
        return [i * 8 + j for i, b in enumerate(raw) for j in range(8) if b >> j & 1]
    except OSError:
        return []


# ---- 显示变换（笔坐标补偿）------------------------------------------------
# 合成器对数位板（tablet）只把量程拉伸到整个 stage，**不应用显示旋转**；
# 手指走的触摸屏路径会旋转。2026-11-28 实测（transform=270、stage 2560x1600）：
#   注入设备坐标 (400,640) → 指针 (640,400)，即 x'=1.6·x、y'=0.625·y —— 没转。
#   同一时刻注入触摸 (400,640) → 指针 (640,1200)，即 lx=py、ly=x_max−px —— 转了。
# 所以笔必须在进 uinput 之前自己转一次，再按 stage 尺寸缩回量程，
# 抵消合成器那次拉伸。rot=0（竖屏）时这一步是恒等，不影响原有行为。
MON_ROT = 0                 # 显示变换 0/1/2/3（镜像位不算）
MON_W, MON_H = 1600, 2560   # stage 物理像素（mode 尺寸，rot 为 1/3 时交换）
MON_USER = MON_BUS = None


def _session_bus():
    """找图形会话那个用户的总线（服务以 root 跑，得借他的身份去问）。"""
    global MON_USER, MON_BUS
    for p in sorted(glob.glob("/run/user/*/bus")):
        try:
            uid = os.stat(p).st_uid
            uname = pwd.getpwuid(uid).pw_name
        except (OSError, KeyError):
            continue
        if uid >= 1000:
            MON_USER, MON_BUS = uname, p
            return


def _probe_monitor():
    """从 mutter 读当前显示变换与当前 mode 尺寸。失败就保持上次的值。

    走 setpriv 而不是 runuser：后者每调一次就往 journal 里写两条
    pam_unix 会话记录（3 s 一次的轮询 = 每分 40 行垃圾日志）。
    setpriv 只改 euid/egid，不碰 PAM，目标用户和 XDG_RUNTIME_DIR
    都显式给出，效果一样。
    """
    global MON_ROT, MON_W, MON_H
    if not MON_BUS:
        _session_bus()
        if not MON_BUS:
            return
    try:
        pw = pwd.getpwnam(MON_USER)
    except KeyError:
        return
    cmd = ["setpriv", "--reuid=%d" % pw.pw_uid, "--regid=%d" % pw.pw_gid,
           "--init-groups", "env",
           "XDG_RUNTIME_DIR=" + os.path.dirname(MON_BUS),
           "DBUS_SESSION_BUS_ADDRESS=unix:path=" + MON_BUS,
           "gdbus", "call", "--session",
           "--dest", "org.gnome.Mutter.DisplayConfig",
           "--object-path", "/org/gnome/Mutter/DisplayConfig",
           "--method", "org.gnome.Mutter.DisplayConfig.GetCurrentState"]
    try:
        out = subprocess.run(cmd, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=5).stdout
    except Exception:
        return
    txt = out.decode("utf-8", "replace")
    m = re.search(r"uint32\s+(\d+),\s+(?:true|false)", txt)
    n = re.search(r"'(\d+)x(\d+)@", txt)
    if not m or not n:
        return
    rot = int(m.group(1)) & 3
    w, h = int(n.group(1)), int(n.group(2))
    if rot in (1, 3):
        w, h = h, w
    MON_ROT, MON_W, MON_H = rot, w, h


class UInput:
    """新版 uinput 接口（UI_DEV_SETUP / UI_ABS_SETUP）。

    注意：UI_SET_EVBIT / UI_SET_KEYBIT 这类虽然声明成 _IOW(int)，
    内核其实是把 ioctl 参数当**值**用，必须直接传整数而不是指针。
    """

    def __init__(self, name, caps):
        self.fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
        self._libc = ctypes.CDLL(None, use_errno=True)
        setup = struct.pack("<4H80sI", 0x001C, 0x0603, 0x9A0A, 0,
                            name.encode()[:79], 0)
        self._buf_call(UI_DEV_SETUP, setup, "UI_DEV_SETUP")
        for ev in caps["ev"]:
            self._val_call(UI_SET_EVBIT, ev, "set evbit %d" % ev)
        for key in caps["key"]:
            self._val_call(UI_SET_KEYBIT, key, "set keybit 0x%x" % key)
        for code, (mn, mx, fz, fl, rs) in caps["abs"].items():
            # struct uinput_abs_setup { u16 code; u16 pad; struct input_absinfo ai; }
            absinfo_ = struct.pack("<H2x6i", code, 0, mn, mx, fz, fl, rs)
            self._buf_call(UI_ABS_SETUP, absinfo_, "abs setup %d" % code)
        for prop in caps["prop"]:
            self._val_call(UI_SET_PROPBIT, prop, "set propbit %d" % prop)
        self._val_call(UI_DEV_CREATE, 0, "dev create")
        self.name = name

    def _val_call(self, req, val, what):
        r = self._libc.ioctl(self.fd, ctypes.c_ulong(req), ctypes.c_int(val))
        if r != 0:
            raise OSError(ctypes.get_errno(), "uinput %s 失败" % what)

    def _buf_call(self, req, buf, what):
        b = ctypes.create_string_buffer(buf, len(buf))
        r = self._libc.ioctl(self.fd, ctypes.c_ulong(req), b)
        if r != 0:
            raise OSError(ctypes.get_errno(), "uinput %s 失败" % what)

    def emit(self, events):
        if not events:
            return
        buf = b"".join(INPUT_EVENT.pack(0, 0, t, c, v) for t, c, v in events)
        try:
            os.write(self.fd, buf)
        except OSError:
            pass

    def close(self):
        try:
            os.close(self.fd)
        except OSError:
            pass


class AmpProbe:
    """读 novatek_n9z 的 pen_amp0/pen_amp1 判「笔尖是否接触屏幕」。

    这是整套方案里唯一不依赖蓝牙的地方。EMR 笔尖压上玻璃会明显改变
    谐振幅度，驱动把最近一帧的振幅暴露成模块参数，于是用户态可以在
    136 Hz 的面板节拍上判接触——比 BLE 压力报文早约 100 ms。

    实测（2026-11-23，30 s 采样 3465 点）：
        悬停 1 cm / 抬笔    amp0 106~199   amp1 128~199
        书写                amp0 1618~2759 amp1 468~975
    两者之间完全没有样本，所以门限取 800 非常安全。

    注意 amp 与压力值**不相关**（r=0.097）——它只知道「碰没碰到」，
    不知道「按多重」。力度仍然只能问 BLE。
    """

    def __init__(self, path="/sys/module/novatek_n9z/parameters/", thresh=800):
        self.thresh = thresh
        self.fds = []
        for name in ("pen_amp0", "pen_amp1"):
            try:
                self.fds.append(os.open(path + name, os.O_RDONLY))
            except OSError:
                self.fds = []
                break
        # 笔帧计数器。这两个幅度是**驱动在笔帧里**写的（nvt_process_pen_frame
        # 的 WRITE_ONCE），没有新笔帧就没有新值，读到的永远是最后一帧的残值。
        # 「写完字直接抬手、面板随即切回手指扫描」时，最后一帧 amp0 还在 1500+
        # 就冻住了，于是任何「amp >= 800 即接触」的判断都会恒真。用这个计数器
        # 判幅度到底新不新鲜，见 Pen.run() 里的 amp_fresh。
        self.seq_fd = None
        try:
            self.seq_fd = os.open(path + "pen_sync_count", os.O_RDONLY)
        except OSError:
            pass

    @property
    def ok(self):
        return len(self.fds) == 2

    def frames(self):
        """驱动已经处理过的笔帧总数；读不到返回 None。"""
        if self.seq_fd is None:
            return None
        try:
            return int(os.pread(self.seq_fd, 32, 0).strip() or 0)
        except (OSError, ValueError):
            return None

    def amps(self):
        """返回 (amp0, amp1)；读不到时返回 None。"""
        if not self.fds:
            return None
        vals = []
        for fd in self.fds:
            try:
                vals.append(int(os.pread(fd, 32, 0).strip() or 0))
            except (OSError, ValueError):
                return None
        return vals[0], vals[1]

    def contact(self):
        a = self.amps()
        if a is None:
            return False
        return a[0] >= self.thresh


class Monitor:
    """HCI 监听通道，只取笔的 0x55 报文里的压力。"""

    def __init__(self, handle):
        self.handle = handle
        self.sock = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_RAW, BTPROTO_HCI)
        libc = ctypes.CDLL(None, use_errno=True)
        sa = struct.pack("HHH", socket.AF_BLUETOOTH, HCI_DEV_NONE, HCI_CHANNEL_MONITOR)
        if libc.bind(self.sock.fileno(), sa, len(sa)) != 0:
            raise OSError(ctypes.get_errno(), "绑定 HCI 监听通道失败（需要 root）")
        self.sock.setblocking(False)

    def read_pressure(self):
        """返回本次读到的最后一个压力值，没有笔报文则返回 None。"""
        out = None
        for _ in range(16):
            try:
                pkt = self.sock.recv(4096)
            except BlockingIOError:
                return out
            except OSError:
                return out
            if len(pkt) < 6:
                continue
            op, _idx, ln = struct.unpack_from("<HHH", pkt, 0)
            if op != ACL_RX_PKT:
                continue
            data = pkt[6:6 + ln]
            if len(data) < 5:
                continue
            _h, dlen = struct.unpack_from("<HH", data, 0)
            l2 = data[4:4 + dlen]
            if len(l2) < 4:
                continue
            ll, cid = struct.unpack_from("<HH", l2, 0)
            if cid != L2CAP_CID_ATT:
                continue
            pdu = l2[4:4 + ll]
            if len(pdu) < 3 or pdu[0] != ATT_HANDLE_VALUE_NTF:
                continue
            val = pdu[3:]
            if len(val) < PEN_REPORT_LEN or val[0] != PEN_REPORT_ID:
                continue
            h = struct.unpack_from("<H", pdu, 1)[0]
            if h != self.handle:
                # 连接句柄由内核动态分配：同一台机器上实测出现过
                # 2 / 6 / 8 / 11 / 25（=0x19）几个值，每次重连都变。
                # 原实现写死 --handle 0x19 并在比较不等时 continue，
                # 于是只要句柄不是 25，笔的每条 0x55 都被丢掉 ——
                # 表现就是「笔能移动但点不动」。改为认报文不认句柄：
                # 只有这支笔会发 17 字节的 report 0x55。
                self.handle = h
            out = struct.unpack_from("<H", val, 9)[0]
        return out


class BleNotify:
    """让笔把 0x55 压力报文推上来：BlueZ GATT StartNotify（特征 fe42）。

    笔只在 HPP 接收特征的 CCC 被写成 0x0001 之后才发通知。这件事过去
    是 matepad-pen-bluez（Linux 7.0 那套 stylus3 方案）顺手做的；那套
    服务在移植到 7.2 后停用，订阅随之消失，于是：
      * 面板链路照旧给坐标 → 指针能动、位置也对；
      * 但接触判定（tip_down → BTN_TOUCH）完全依赖 BLE 压力报文，
        报文一条都不来 → **能移动、点不动**（2026-11-28 实机症状）。
    HEAD 驱动的笔设备只上报 ABS_X/ABS_Y/BTN_TOOL_PEN，没有 BTN_TOUCH，
    所以这条订阅不是可选优化，是点击的必要条件。

    订阅必须常驻：D-Bus 客户端一断，BlueZ 就把 CCC 复位、笔立刻停推。
    因此在本进程里开一个 GLib 主循环，4 s 巡一次；笔重连（对象路径变
    或 Connected 掉过）就重订。
    """

    def __init__(self, note):
        self.note = note
        self.bus = None
        self.pinned = None      # 已订阅的 (特征路径, 设备是否连着)

    def start(self):
        threading.Thread(target=self._run, name="ble-notify", daemon=True).start()

    def _run(self):
        try:
            import dbus
            from dbus.mainloop.glib import DBusGMainLoop
            from gi.repository import GLib
        except Exception as e:                    # 底座缺包时不该拖垮笔桥
            self.note("BLE 订阅不可用（缺 python3-dbus / python3-gi）：%s" % e)
            return
        DBusGMainLoop(set_as_default=True)
        try:
            self.bus = dbus.SystemBus()
        except Exception as e:
            self.note("系统总线连不上，笔不会有压力：%s" % e)
            return

        def ensure():
            try:
                om = dbus.Interface(self.bus.get_object("org.bluez", "/"),
                                    "org.freedesktop.DBus.ObjectManager")
                objs = om.GetManagedObjects()
                for p, ifaces in objs.items():
                    c = ifaces.get("org.bluez.GattCharacteristic1")
                    if not c or str(c.get("UUID", "")).lower() != HPP_RECV_UUID:
                        continue
                    p = str(p)
                    dev = p.split("/service")[0]
                    d = objs.get(dbus.ObjectPath(dev))
                    if not d or not d.get("org.bluez.Device1", {}).get("Connected", False):
                        self.pinned = None
                        return True
                    if self.pinned == p:
                        return True
                    dbus.Interface(
                        self.bus.get_object("org.bluez", p),
                        "org.bluez.GattCharacteristic1").StartNotify()
                    self.pinned = p
                    self.note("笔压力通知已订阅（%s）" % p.rsplit("/", 1)[-1])
                    return True
                self.pinned = None
            except Exception as e:
                self.pinned = None
                self.note("笔压力订阅失败：%s" % e)
            return True

        ensure()
        GLib.timeout_add_seconds(4, ensure)
        try:
            GLib.MainLoop().run()
        except Exception as e:            # 循环挂了就说明订阅断了，得留痕
            self.note("BLE 订阅主循环退出：%s" % e)


class Hidraw:
    """从笔的 hidraw 读 0x55 压力报文。

    HOG 正常工作时（笔暴露 HID 服务 0x1812），BlueZ 会建出
    /dev/hidrawN，笔把 17 字节的 0x55 报文直接推到这里。
    这才是压力的正路；HCI 监听只是 HOG 建不出设备时的退路。

    实测报文：55 c2 8b | p0 p0 p1 p1 p2 p2 p3 p3 | xx yy cc cc
    压力在偏移 3/5/7/9，小端 16 位，悬停恒 0，书写 500~1700。

    一包里有 4 个采样，**必须取最后一个**（偏移 9）。鸿蒙的
    TSA_SetASABluetoothPressure(p0,p1,p2,p3) 把四个值依次存进
    u16[4]，后面判笔尖按下的辅助函数只读 [3]（见 libtsa
    0x74b84 / 0x62b64）。原来这里取偏移 3（最旧的那个），等于
    永远比鸿蒙晚 3 个采样，落笔天然慢一拍。
    """

    def __init__(self):
        self.fd = None
        self.sock = None
        self.path = self.find()
        if self.path:
            self.fd = os.open(self.path, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
            self.sock = self.fd

    @staticmethod
    def find():
        for d in glob.glob("/sys/class/hidraw/hidraw*"):
            try:
                ue = open(d + "/device/uevent").read()
            except OSError:
                continue
            u = ue.upper()
            if "12D1:10A5" in u or "M-PENCIL" in u:
                return "/dev/" + os.path.basename(d)
        return None

    def read_pressure(self):
        out = None
        # 最多一轮读 16 包就返回。笔连接不稳时内核会一次性堆很多报文，
        # 无上限地读到 BlockingIOError 会把主循环按在这里几十毫秒——
        # 那段时间坐标不更新，写起来就是一次可见的卡顿。
        for _ in range(16):
            try:
                d = os.read(self.fd, 64)
            except BlockingIOError:
                return out
            except OSError:
                self.close()
                return out
            if len(d) >= PEN_REPORT_LEN and d[0] == PEN_REPORT_ID:
                out = struct.unpack_from("<H", d, 9)[0]
        return out

    def close(self):
        if self.fd is not None:
            try:
                os.close(self.fd)
            except OSError:
                pass
        self.fd = None
        self.sock = None


class TouchSlot:
    __slots__ = ("active", "x", "y", "major", "press", "kid", "host",
                 "blocked", "ghost_since", "born", "strong_run")

    def __init__(self):
        self.active = False
        self.x = 0
        self.y = 0
        self.major = 0
        self.press = 0
        self.kid = -1      # 内核给的 tracking id
        self.host = None   # 我们发给应用端的 tracking id；None = 应用看不见
        self.blocked = False
        self.ghost_since = 0.0   # 首个「疑似幽灵」帧的时间
        self.born = 0      # 这个 tracking id 首次出现的帧号（见 new_touch_gate）
        # 「连续像手指」的帧数。不能用 born：幽灵常常先以极小面积出现、
        # 被第一道门按面积挡了几帧，面积长到 24 才越过门 —— 那时 born
        # 早已是好几帧前，帧数检查直接放行（2026-11-30 实测正是如此）。
        self.strong_run = 0


class TouchFilter:
    """接管触摸设备，笔接触期间把手指事件压掉。"""

    def __init__(self, pen, args):
        self.pen = pen
        self.args = args
        self.fd = None
        self.ui = None
        self.slots = [TouchSlot() for _ in range(64)]
        self.cur = 0
        self.btn = 0
        self.next_id = 1
        self.suppressed = False
        self.sig = None
        self.ax = self.ay = 0
        self.dropped = 0
        # 帧号与「这一轮触摸里是否已经放行过手指」，给 new_touch_gate 用：
        # 一次点击的第一根手指立刻上报（键盘、按钮都要跟手），之后才出现的
        # 触点先观察几帧 —— 见 end_frame 里的说明。
        self.frame_no = 0
        self.session_hosted = False
        # 手指侧独立 trace（见 _trace()）。笔的 trace 只在 BLE 压力包到达
        # 时写，笔没连时一个字都不留 —— 而用户抱怨「手触不好」恰恰多在
        # 这种时候，所以要另开一路。
        self.ttrace = None
        self.ttrace_last = 0.0
        self.ttrace_sig = None
        # 原始 tracking id 流水：in=驱动报进来的，out=桥往 uinput 发的。
        # 帧级 trace 看不出「同一帧里先 up 再 down」，而幽灵按键的成因恰恰
        # 可能是一次物理按压被拆成两个 tracking id —— 只有这一路能定论。
        self.mtlog = None
        # 最近抬起过的触点坐标 [(帧号, x, y)]：幽灵常常在真手指抬起后 1~3 帧
        # 才落到它旁边，那一帧 hosted_xy 和 just_released 都已经空了，只留住
        # 同帧的坐标查不出来。留一小段（约 100 ms）够覆盖整个抬手过程。
        self.recent_released = []
        self.stat_t = 0.0
        self.stat_prev = {}

    # -- 抬起回声判定 ----------------------------------------------------
    def _near_release(self, s, px):
        """这个新触点是否贴着「刚抬起」的位置。给第四道门用。"""
        d2 = px * px
        return any((s.x - x) ** 2 + (s.y - y) ** 2 < d2
                   for _, x, y in self.recent_released)

    # -- 打开 ------------------------------------------------------------
    def open(self):
        path, fd = find_device(self.args.touch)
        if not fd:
            return False
        caps = probe_caps(fd)
        fcntl.ioctl(fd, EVIOCGRAB, struct.pack("i", 1))
        self.fd = fd
        self.path = path
        self.caps = caps
        # uinput 设备等有接触时再建也行，但建早了 libinput 才知道它存在
        self.ui = UInput(self.args.touch_uinput, caps)
        if self.args.touch_trace and self.ttrace is None:
            try:
                self.ttrace = open(self.args.touch_trace, "w")
                self.ttrace.write(
                    "# t n max_axis max_press x y sup pen touch hover_sup"
                    "  | d_penframes d_area d_edge d_shape d_multi d_lock\n")
                self.ttrace.flush()
            except OSError:
                self.ttrace = None
        if self.mtlog is None:
            try:
                self.mtlog = open(MTLOG_PATH, "w")
                self.mtlog.write("# t in|out slot kid x y maj prs\n")
                self.mtlog.flush()
            except OSError:
                self.mtlog = None
        self.pen.log("touch %s 已接管（%d 槽，%d 轴），uinput=%s"
                     % (path, caps["abs"].get(ABS_MT_SLOT, (0, -1))[1] + 1,
                        len(caps["abs"]), self.args.touch_uinput))
        return True

    def close(self):
        if self.ui:
            self.ui.close()
            self.ui = None
        if self.fd is not None:
            try:
                os.close(self.fd)
            except OSError:
                pass
            self.fd = None

    def alive(self):
        """设备节点还在不在。

        驱动重载、输入设备重扫描、EVIOCGRAB 被别的东西抢走，这几种情况下
        select 不会报错也不会就绪，fd 就这样静静地挂着，触摸从此没有事件——
        和「手触死掉」的表现完全一样。stat 一次节点只要几微秒，每轮做一次
        比事后猜便宜得多。
        """
        if self.fd is None:
            return False
        try:
            os.stat(self.path)
        except OSError:
            self.close()
            return False
        return True

    # -- 事件解析 --------------------------------------------------------
    def _mtlog(self, kind, slot, kid, s=None):
        if self.mtlog is None:
            return
        try:
            if s is None:
                self.mtlog.write("%.6f %s slot=%d kid=%d\n"
                                 % (time.monotonic(), kind, slot, kid))
            else:
                self.mtlog.write("%.6f %s slot=%d kid=%d x=%d y=%d"
                                 " maj=%d prs=%d\n"
                                 % (time.monotonic(), kind, slot, kid,
                                    s.x, s.y, s.major, s.press))
            self.mtlog.flush()
        except OSError:
            self.mtlog = None

    def read(self):
        try:
            raw = os.read(self.fd, 24 * 1024)
        except BlockingIOError:
            return
        except OSError:
            self.close()
            return
        for off in range(0, len(raw) - 23, 24):
            _s, _u, typ, code, value = INPUT_EVENT.unpack_from(raw, off)
            if typ == EV_SYN:
                if code == SYN_REPORT:
                    self.end_frame()
            elif typ == EV_ABS:
                s = self.slots[self.cur]
                if code == ABS_MT_SLOT:
                    self.cur = value if 0 <= value < len(self.slots) else self.cur
                elif code == ABS_MT_TRACKING_ID:
                    # 位置事件一般排在本事件之后，此刻 s.x/s.y 还是上一帧的，
                    # 所以 down 只记 id 和时间，坐标交给帧级 trace 去对。
                    self._mtlog("in", self.cur, value)
                    if value < 0:
                        s.active = False
                        s.kid = -1
                        s.blocked = False
                        s.born = 0
                        s.strong_run = 0
                    else:
                        if s.kid != value:
                            s.blocked = False   # 新接触，重新放行
                            s.ghost_since = 0.0
                            s.born = self.frame_no
                            s.strong_run = 0
                        s.kid = value
                        s.active = True
                elif code == ABS_MT_POSITION_X:
                    s.x = value
                elif code == ABS_MT_POSITION_Y:
                    s.y = value
                elif code == ABS_MT_TOUCH_MAJOR:
                    s.major = value
                elif code == ABS_MT_PRESSURE:
                    s.press = value
                elif code == ABS_X:
                    self.ax = value
                elif code == ABS_Y:
                    self.ay = value
            elif typ == EV_KEY and code == BTN_TOUCH:
                self.btn = value

    # -- 每帧处理 --------------------------------------------------------
    def _any_host(self):
        return any(s.host is not None for s in self.slots)

    def _release_all(self):
        ev = []
        for i, s in enumerate(self.slots):
            if s.host is not None:
                ev += [(EV_ABS, ABS_MT_SLOT, i),
                       (EV_ABS, ABS_MT_TRACKING_ID, -1)]
                self._mtlog("out", i, -1, s)
                s.host = None
                s.blocked = s.active      # 还按着的，抬起前不再放行
        if self.btn:
            ev.append((EV_KEY, BTN_TOUCH, 0))
            self.btn = 0
        if ev:
            ev.append((EV_SYN, SYN_REPORT, 0))
            # ui 可能为 None：节点消失后 alive() 会 close()，而重建
            # （open()）要等 1 s 的节流窗口；这中间如果来了个残留帧，
            # emit 就会 AttributeError 把整个服务打死 —— 那正是「手触
            # 全死」的另一种形态，不值得为一行日志去赌。
            if self.ui is not None:
                self.ui.emit(ev)
        self.sig = None

    # 驱动判掌计数器（novatek-n9z）。按秒取增量写进 trace 的 # 行：
    # 手指「点了没反应」到底是被驱动的哪条判据吃掉的，一眼能分。
    STAT_PARAMS = ("pen_sync_count", "drop_palm_area", "drop_palm_edge",
                   "drop_palm_shape", "drop_multi", "lock_frames")

    def _read_stats(self):
        out = []
        for name in self.STAT_PARAMS:
            try:
                with open("/sys/module/novatek_n9z/parameters/" + name) as f:
                    out.append(int(f.read().strip() or 0))
            except (OSError, ValueError):
                out.append(-1)
        return out

    def _trace(self):
        """手指侧现场记录：状态变化即写，其余 10 Hz 采样。"""
        if self.ttrace is None:
            return
        now = time.monotonic()
        sig = (self.pen.touch_n, self.pen.touch_max, self.pen.touch_press,
               self.pen.touch_x, self.pen.touch_y,
               self.pen.hand_sup, self.pen.pen, self.pen.touch)
        if sig != self.ttrace_sig or now - self.ttrace_last >= 0.1:
            self.ttrace_sig = sig
            self.ttrace_last = now
            try:
                self.ttrace.write("%.6f %d %d %d %d %d %d %d %d %d\n" % (
                    now, self.pen.touch_n, self.pen.touch_max,
                    self.pen.touch_press, self.pen.touch_x, self.pen.touch_y,
                    int(self.pen.hand_sup), int(self.pen.pen),
                    int(self.pen.touch),
                    int(self.pen.pen and not self.args.no_hover_suppress)))
                # 多点现场：n>=2 时把每个 active 槽的坐标/面积/压力/是否放行
                # 单写一行（i:x:y:major:press:hosted）。主行只印第一个触点，
                # 「第二根手指在哪」当场看不见，幽灵按键就没法定性。
                if self.pen.touch_n >= 2:
                    self.ttrace.write("# multi %.6f %s\n" % (now, " ".join(
                        "%d:%d:%d:%d:%d:%d"
                        % (i, s.x, s.y, s.major, s.press,
                           1 if s.host is not None else 0)
                        for i, s in enumerate(self.slots) if s.active)))
                self.ttrace.flush()
            except OSError:
                self.ttrace = None
                return
        if now - self.stat_t >= 1.0:
            self.stat_t = now
            cur = self._read_stats()
            delta = [c - self.stat_prev.get(n, c)
                     for n, c in zip(self.STAT_PARAMS, cur)]
            self.stat_prev.update(zip(self.STAT_PARAMS, cur))
            try:
                self.ttrace.write("# %.6f %s\n"
                                  % (now, " ".join(str(v) for v in delta)))
                self.ttrace.flush()
            except OSError:
                self.ttrace = None

    def end_frame(self):
        self.frame_no += 1
        # 笔「在范围内」就压制触摸屏，而不是等它真压下去。
        #
        # 原因：笔尖落到玻璃上时，面板的电容接触（触摸屏那条链路）比
        # 蓝牙压力包先到 —— 压力包成簇到达，簇间隔 25~30 ms，触摸屏是
        # 8 ms 一帧。于是「按下」这一步先由触摸屏完成，点击就用了触摸屏
        # 的坐标；而笔尖在电容阵列上是很窄的一个斑块，阈值切边后只剩
        # 1~3 个节点，质心量化粒度 50 px，还随落点变化。这就是「笔点
        # 下去位置发漂」的主因：同一个笔尖，两个链路给出两个坐标，谁先
        # 到就用谁。
        #
        # 鸿蒙的 StylusAFT 一族在笔进入范围时就接管整块面板，不给触摸
        # 链路发言机会。这里照做：panel 报 BTN_TOOL_PEN=1（增益过门限
        # 且连续 3 帧）即接管。
        # 悬停压制加时间上限（2026-11-29）：`pen` 只要为 True 就压制整块
        # 触摸屏，代价是「笔搁在屏上/屏边不动」时手指被永久压死，摸起来
        # 就是「手触死了、只剩笔能用」。而笔静止不动本身不产生任何点击，
        # 那时压制毫无收益。所以：笔在 `--hover-suppress-ms`(3000) 之内
        # 动过才压制，超时就不再拦手指；笔一有位移立刻恢复压制。
        # 这里不动 pen 状态、不动坐标，只改「拦不拦手指」。
        hs = self.args.hover_suppress_ms
        pen_still = 0.0
        if self.pen.last_move_t:
            pen_still = (time.monotonic() - self.pen.last_move_t) * 1000.0
        hover_ok = hs <= 0 or pen_still < hs
        # 笔尖接触也要有静止上限（2026-11-30，用户报「笔触压制手触，完全
        # 点不了」）。`--no-hover-suppress` 只关掉了「笔在范围内就压制」，
        # 而 self.pen.touch（笔尖压在玻璃上）是**无条件**压制的：笔搁在屏
        # 上、磁吸贴着屏边、或者笔尖悬得很近被判成接触，touch 就恒 True，
        # 手指被永久压死。笔静止时本身不产生任何点击，压制毫无收益 ——
        # 与 hover 那条完全同一个道理，这里当初漏了。
        # 用同一把尺（--hover-suppress-ms，默认 3000）：真写字时笔尖一直在
        # 动、last_move_t 每帧更新，压制照旧；搁着不动就放行手指。
        tip_ok = hs <= 0 or pen_still < hs
        sup = (self.pen.pen and not self.args.no_hover_suppress
               and hover_ok) or \
            (self.pen.touch and tip_ok) or \
            (time.monotonic() - self.pen.last_touch_end) * 1000.0 < self.args.holdoff
        # 给 trace 留现场：哪一帧手指被拦、为什么拦。
        self.pen.hand_sup = sup
        # 触摸链路的原始体检：驱动这一帧放进来几个干净触点、最大面积多大。
        self.pen.touch_n = sum(1 for s in self.slots if s.active)
        self.pen.touch_max = max([s.major for s in self.slots if s.active],
                                 default=0)
        self.pen.touch_press = max([s.press for s in self.slots if s.active],
                                   default=0)
        first = next((s for s in self.slots if s.active), None)
        self.pen.touch_x = first.x if first else 0
        self.pen.touch_y = first.y if first else 0
        self._trace()

        if sup:
            if not self.suppressed:
                self.suppressed = True
                self.dropped += 1
                # 抑制是隐蔽干扰源：它会释放全部触点并把本轮状态清零，而
                # 触发原因（笔尖/悬停/holdoff）从帧级 trace 里看不出来。
                if self.mtlog is not None:
                    try:
                        self.mtlog.write(
                            "%.6f sup reason=%s touch=%d pen=%d\n"
                            % (time.monotonic(),
                               "tip" if self.pen.touch else
                               ("hover" if self.pen.pen else "holdoff"),
                               self.pen.touch_n, int(bool(self.pen.pen))))
                        self.mtlog.flush()
                    except OSError:
                        self.mtlog = None
            if self._any_host():
                self._release_all()
            # 抑制常常只持续一两帧（笔静默时把手指振幅误判成笔尖接触，
            # 见 PenWatcher.run 里 amp_rescue 那段）。手指其实还按在屏上时
            # 不能把「本轮已放行过」清掉 —— 否则抑制一解除，紧跟着从旁边
            # 冒出来的幽灵就成了「第一根」，三道门全部绕过。2026-11-30
            # 实测：j 重复一次，mt-raw 里 down 之后紧跟一行 out kid=-1
            # 正是 _release_all 发的。
            if not any(s.active for s in self.slots):
                self.session_hosted = False
            return

        if self.suppressed:
            self.suppressed = False

        # 幽灵触点：驱动偶尔把一个 tracking id 永久留在按下态，坐标一动不动，
        # 面积在 0/8 之间抖、压力 ~37。它一直挂在 host 上，mutter 看到的就是
        # 「屏幕上永远有一根手指」；此时再点第二下会变成双指手势，Ubuntu dock
        # 图标的 click action 直接失效（2026-11-29 复现：单独点能开「Ubuntu
        # 桌面指南」，同时按住幽灵点同一位置就毫无反应）。
        # 真手指的峰值面积 16~48，连续 400 ms 都 <=12 且压力低的一律当幽灵
        # 丢掉；tracking id 一换就重新放行，所以正常轻触不会受影响。
        now_mono = time.monotonic()
        for s in self.slots:
            if not s.active or s.blocked:
                s.ghost_since = 0.0
                continue
            if s.major <= 12 and s.press <= 80:
                if not s.ghost_since:
                    s.ghost_since = now_mono
                elif now_mono - s.ghost_since >= 0.4:
                    s.blocked = True
            else:
                s.ghost_since = 0.0

        # 大面积的当掌垫丢掉（可选，默认关）
        if self.args.palm_major:
            for s in self.slots:
                if s.active and s.major >= self.args.palm_major:
                    s.blocked = True

        ev = []
        cur_sig = []
        gate = self.args.new_touch_gate
        # 本帧已放行给合成器的触点坐标。新触点若几乎贴着它们，就是同一根手
        # 指被拆到了另一个槽（面板 AFE 常这么干，差 3~12 px），不是第二根。
        hosted_xy = []
        # 「刚抬起」的坐标只留 12 帧（≈100 ms）。幽灵常在真手指抬起后
        # 1~3 帧才落到它旁边，那一帧 hosted_xy 已空，只留同帧的查不出来。
        if self.recent_released:
            self.recent_released = [r for r in self.recent_released
                                    if self.frame_no - r[0] < 12]
        for i, s in enumerate(self.slots):
            if not s.active or s.blocked:
                if s.host is not None:
                    ev += [(EV_ABS, ABS_MT_SLOT, i),
                           (EV_ABS, ABS_MT_TRACKING_ID, -1)]
                    self._mtlog("out", i, -1, s)
                    self.recent_released.append((self.frame_no, s.x, s.y))
                    s.host = None
                continue
            if s.host is None:
                # 次级触点有三条门，缺一不放行。
                #
                # 现场（2026-11-30 实测，mt-raw）：真手指落下后 25 ms，另一个
                # 槽凭空多出一根，坐标只差 3 px，面积 24、压力 124，活 4 帧
                # 就散 —— 合成器当成第二根手指，键盘上就是「点一个键出两个
                # 字符」，文本区还会被当成双击、弹出选择菜单。
                #
                # ① 得像根手指（maj>12 或 prs>80）。
                # ② 连续满足 ① 已满 --new-touch-gate 帧。数「连续强帧」而不
                #    是「出生到现在几帧」—— 幽灵常常先以 maj=0 露头，被 ①
                #    挡几帧后面积才长大，用出生时间算会直接放行。
                # ③ 与已放行触点的距离 < 24 px 一律丢：两根手指不可能挨这么
                #    近，而「贴着真手指」正是幽灵最稳的特征。
                #
                # 这三条只对第二根及以后生效，第一根永不过滤，单击再轻也照
                # 样当帧上报，不会回到「轻轻点没反应」。
                strong = s.major > 12 or s.press > 80
                s.strong_run = s.strong_run + 1 if strong else 0
                # ④ 抬起回声（连「第一根」也挡）。
                #
                # 幽灵不止在手指按着的时候冒头。真手指抬起后，那个槽会在
                # 10~40 ms 内换一个新 tracking id 在原处旁边几像素重生；这一
                # 刻手已经全抬起，session_hosted=False，前三道门整段跳过 ——
                # 于是它被当成「新一次点击的第一根」原样放行。虚拟键盘上就是
                # 抬手瞬间多点了一个键。
                #
                # 2026-11-30 复现（mt-raw）：
                #   34.1335 真手指抬起 kid=9  x=257 y=868 maj=32 prs=98
                #   34.1416 幽灵按下     kid=11 x=256 y=883 maj=0  prs=34
                # 相隔 8 ms、17 px、面积 0。人不可能抬起后 8 ms 又按下去。
                #
                # 只挡「自身很弱」的：真轻点即使头一帧面积是 0，下一帧长起
                # 来就不再弱，照样放行（代价最多 1~2 帧延迟），所以不会回到
                # 「轻轻点没反应」。
                if (not strong and not self.session_hosted
                        and self.args.echo_gate > 0
                        and self._near_release(s, self.args.echo_gate)):
                    continue
                if self.session_hosted:
                    if not strong:
                        continue
                    if gate > 0 and s.strong_run < gate:
                        continue
                    if any((s.x - px) ** 2 + (s.y - py) ** 2 < 24 * 24
                           for px, py in hosted_xy
                           + [(x, y) for _, x, y in self.recent_released]):
                        continue
                s.host = self.next_id
                self.session_hosted = True
                self.next_id = 1 if self.next_id >= 0x7FFF else self.next_id + 1
                self._mtlog("out", i, s.host, s)
                ev += [(EV_ABS, ABS_MT_SLOT, i),
                       (EV_ABS, ABS_MT_TRACKING_ID, s.host)]
            ev += [(EV_ABS, ABS_MT_SLOT, i),
                   (EV_ABS, ABS_MT_POSITION_X, s.x),
                   (EV_ABS, ABS_MT_POSITION_Y, s.y),
                   (EV_ABS, ABS_MT_TOUCH_MAJOR, s.major),
                   (EV_ABS, ABS_MT_PRESSURE, s.press)]
            hosted_xy.append((s.x, s.y))
            cur_sig.append((i, s.host, s.x, s.y, s.major, s.press))

        any_active = self._any_host()
        self.session_hosted = any_active    # 手全抬起：下一轮重新当「第一根」
        if any_active != bool(self.btn):
            ev.append((EV_KEY, BTN_TOUCH, 1 if any_active else 0))
            self.btn = 1 if any_active else 0

        cur_sig = tuple(cur_sig)
        if not ev or cur_sig == self.sig:
            return
        ev.append((EV_SYN, SYN_REPORT, 0))
        if self.ui is not None:      # 同上：重建窗口里 ui 可能是 None
            self.ui.emit(ev)
        self.sig = cur_sig
        self.pen.log("touch %d contacts%s" % (len(cur_sig), ""))


class Pen:
    def __init__(self, args):
        self.args = args
        self.x = 0
        self.y = 0
        self.pen = False
        self.touch = False
        self.pressure = 0
        self.last_hid = None
        self.amp = AmpProbe(thresh=args.contact_amp)
        self.amp_contact = False
        self.amp_lost = 0
        self.tip_down = False    # 笔尖按下状态（鸿蒙压力的迟滞判定）
        self.p_dirty = False
        self.p_out = 0          # 真正写进 uinput 的压力（平滑后的值）
        self.p_emit = 0.0
        self.p_emit_t = 0.0
        self.trace = None
        self.t_start = time.monotonic()
        self._amp_rescue = False   # BLE 彻底静默时临时改用面板振幅
        self._amp_note_t = 0.0
        self.touch_start = 0.0     # 本次按下的起点（最短保持用）
        # 笔最后一次「坐标真的变了」的时刻。TouchFilter 的悬停压制拿它判
        # 「笔还在动」还是「笔只是搁在那儿」，见 end_frame()。
        self.last_move_t = 0.0
        # 当前这一帧手指有没有被压制（由 TouchFilter 每帧回写，只用于
        # trace —— 上次回退把可观测性一起丢了，才拿一份 15:58 的旧快照
        # 当现场证据）。
        self.hand_sup = False
        # 触摸链路现状（TouchFilter 每帧回写，只用于 trace）：活动的干净
        # 触点数和最大面积。驱动的 area 门限 palm_area=24 已经在丢整掌，
        # 这两个数能看出「驱动漏没漏」。
        self.touch_n = 0
        self.touch_max = 0
        self.touch_press = 0      # 驱动这一帧给的最大压力（=峰值/16）
        self.touch_x = 0          # 第一个活动触点的面板坐标（看落点对不对）
        self.touch_y = 0
        # 面板坐标去抖：fx/fy 是写进 uinput 的那一份，rx/ry 是面板原样报的。
        # 悬停时面板信号弱（amp0 300~600），驱动逐帧取 argmax 会跳到隔壁
        # 电极，单帧位移实测能到 290 px（见 2026-11-28 的 6814 帧实录）。
        self.rx = 0
        self.ry = 0
        self.fx = None
        self.fy = None
        self.amp_now = -1
        self.amp_now1 = -1
        self.amp_prev = -1
        # 幅度新鲜度（见 AmpProbe.frames / run() 里的 amp_fresh）
        self._amp_frames = None
        self._amp_fresh_t = 0.0
        self.amp_fresh = False
        # 最近一次收到面板 SYN 的时刻。悬停时驱动是 130 Hz 连续出帧，静默
        # 就是「笔不在面板上」—— 这是 BTN_TOOL_PEN 的唯一可靠超时依据。
        self.last_panel = 0.0
        # 按下瞬间开始的「贴边不许往回收」窗口（见 _denoise 的 edge_ok）
        self.edge_hold_until = 0.0
        # 上一次 _denoise 看到的原始坐标，用来判断「驱动这一帧到底发没发坐标」
        self.last_rx = None
        self.last_ry = None
        # 悬停离群帧的待确认位置 (rx, ry, 首次出现时刻)，见 _denoise
        self.jump_pending = None
        if args.trace:
            try:
                self.trace = open(args.trace, "w")
            except OSError as e:
                self.log("trace 打开失败：%s" % e)
        self.last_touch_end = 0.0
        self.dirty = False
        self.emitted = None
        self.stylus_fd = None
        self.shortcuts_fd = None
        self.eraser = False
        self.f20_last = 0.0
        self.extra = {}
        self.last_extra = {}

    def log(self, *a):
        if self.args.verbose:
            print(*a, file=sys.stderr, flush=True)

    def note(self, *a):
        """不管 -v 都写 journal 的少数几条状态变更（订阅/旋转）。"""
        print("matepad-pen:", *a, file=sys.stderr, flush=True)

    def open_stylus(self):
        path, fd = find_device(self.args.stylus)
        if not fd:
            return False
        fcntl.ioctl(fd, EVIOCGRAB, struct.pack("i", 1))
        self.stylus_fd = fd
        self.stylus_path = path
        self.x_max = absinfo(fd, ABS_X)[2]
        self.y_max = absinfo(fd, ABS_Y)[2]
        self.log("stylus %s x=0..%d y=0..%d" % (path, self.x_max, self.y_max))
        return True

    def _ensure_pen_ui(self, a):
        """笔的 uinput 设备：没有就建，已有就复用。

        以前这段是「打开 stylus 之后顺手重建」，和主循环里的 continue 绑在
        一起；现在它单独成一个方法，笔节点重连时调用一次即可，不至于因为
        一段设备初始化把触摸转发也带下水。
        """
        if getattr(self, "ui", None) is not None:
            return
        self.emitted = None
        self.ui = UInput(a.uinput_name, {
            "ev": [EV_KEY, EV_ABS],
            "key": [BTN_TOOL_PEN, BTN_TOUCH, BTN_STYLUS, BTN_STYLUS2,
                    BTN_TOOL_RUBBER],
            # libinput 对 tablet 强制要求 X/Y 的物理分辨率（units/mm），
            # 缺了会 "missing tablet capabilities: resolution. Ignoring this device"
            # 面板是 160x256mm，x_max/y_max 就是 10 units/mm
            "abs": {ABS_X: (0, self.x_max, 0, 0, 10),
                    ABS_Y: (0, self.y_max, 0, 0, 10),
                    ABS_PRESSURE: (0, a.max_pressure, 0, 0, 0)},
            "prop": [INPUT_PROP_DIRECT],
        })
        self.log("uinput %s 已创建" % a.uinput_name)

    def _ble_fresh(self, ms):
        """蓝牙压力报文是不是还在流（最近一包距今 < ms 毫秒）。

        self.pressure 本身没有时间维度——断连后它就是「最后一包的值」，
        永远不归零。任何拿它当「笔还按着」证据的地方，都必须先问一句这里。
        """
        return bool(self.last_hid) and \
            (time.monotonic() - self.last_hid) * 1000.0 < ms

    def _drop_touch(self):
        if self.touch:
            self.touch = False
            self.pressure = 0
            self.p_out = 0
            self.p_emit = 0.0
            self.touch_start = 0.0   # 别让最短保持在面板断笔后又把按下抬回来
            self.last_touch_end = time.monotonic()

    # -- 橡皮：笔身轻点由笔固件识别，从笔的键盘节点上报 KEY_F20 --------------
    def open_shortcuts(self):
        """被动监听笔的键盘节点（不 grab），用于识别橡皮切换手势。"""
        if not self.args.eraser:
            return False
        path, fd = find_device(self.args.shortcuts)
        if not fd:
            return False
        self.shortcuts_fd = fd
        self.log("shortcuts %s（橡皮手势已启用）" % path)
        return True

    def read_shortcuts(self):
        try:
            raw = os.read(self.shortcuts_fd, 24 * 64)
        except BlockingIOError:
            return
        except OSError:
            self.shortcuts_fd = None
            return
        for off in range(0, len(raw) - 23, 24):
            _s, _u, typ, code, value = INPUT_EVENT.unpack_from(raw, off)
            if typ != EV_KEY or code != KEY_F20 or not value:
                continue
            # 一次笔身轻点会连发两组 F20（间隔 2..15ms）：
            # 第一组记时间，100ms 内的第二组算同一次手势 → 切换橡皮
            now = time.monotonic()
            if self.f20_last and (now - self.f20_last) * 1000 < 100:
                self.f20_last = 0.0
                self.eraser = not self.eraser
                self.log("eraser=%d" % self.eraser)
                self.flush()
            else:
                self.f20_last = now

    def handle_panel(self):
        try:
            raw = os.read(self.stylus_fd, 24 * 64)
        except BlockingIOError:
            return
        except OSError:
            self.stylus_fd = None
            return
        for off in range(0, len(raw) - 23, 24):
            _s, _u, typ, code, value = INPUT_EVENT.unpack_from(raw, off)
            if typ == EV_ABS:
                if code == ABS_X:
                    self.rx = value
                elif code == ABS_Y:
                    self.ry = value
            elif typ == EV_KEY:
                if code == BTN_TOOL_PEN:
                    if value:
                        self.pen = True
                        # 笔重新出现时不要拿上一轮的位置做限速的起点
                        self.fx = None
                        self.jump_pending = None
                        # 刚现身就当作「在动」，先压制住，避免落笔第一下
                        # 走触摸链路的粗坐标。
                        self.last_move_t = time.monotonic()
                    elif self.pressure > self.args.tip_release and \
                            self._ble_fresh(self.args.timeout):
                        # 面板说笔走了，但蓝牙压力还在——这是边缘/角落的
                        # 典型情况：那里参与解算的电极只有中央的三分之一，
                        # 幅度掉到门限以下，驱动就 release 了。
                        #
                        # 鸿蒙在 libtsa 里对这件事有专门的判断，日志字符串
                        # 写得很直白：" EDGE SIGNAL TOO LOW, BL PRESS NOT
                        # ZERO!!!" —— 边缘信号太低、蓝牙压力非零时，它相信
                        # 压力，不用面板信号断笔。这里照做：压力仍在就保持
                        # 工具和触摸，只保留最后的坐标，不做切入/切出。
                        #
                        # **但压力必须是新鲜的**（2026-11-28）。self.pressure
                        # 是「最后一个报文里的值」，笔一断连它就永远冻在那儿：
                        # 实测抬笔后冻在 72 / 148 / 636 都有。拿一个可能是
                        # 几分钟前的数字当「笔还按着」的证据，结果就是这个
                        # elif 把 release 吞了、pen 永远 True、手触永久死掉。
                        # 报文 400 ms 不来（--timeout，与 tip_down 同一把尺），
                        # 就当没有这份证据。
                        pass
                    else:
                        self.pen = False
                        self._drop_touch()
                        self.last_hid = None
                        self.amp_contact = False
                        self.amp_lost = 0
                elif code in (BTN_STYLUS, BTN_STYLUS2):
                    self.extra[code] = value
            elif typ == EV_SYN and code == SYN_REPORT:
                self.last_panel = time.monotonic()
                self.x, self.y = self._denoise(self.rx, self.ry)
                self.flush()

    def _monitor_watch(self):
        """每 3 s 对一次显示状态；旋转/换 mode 时重新补偿。"""
        last = MON_ROT
        while True:
            time.sleep(3.0)
            _probe_monitor()
            if MON_ROT != last:
                last = MON_ROT
                self.note("显示变换变为 %d（stage %dx%d），笔坐标已重新补偿"
                          % (MON_ROT, MON_W, MON_H))

    def _denoise(self, rx, ry):
        """悬停时的面板坐标去抖。返回真正送进 uinput 的面板坐标。

        为什么需要：驱动对笔是「逐帧 argmax + 邻域质心」，没有时间维度的
        约束。笔悬在玻璃上方时信噪比低，argmax 会跳去隔壁电极，而驱动自己
        的 pen_amp_min=260 又意味着「振幅不够就干脆不发坐标」——于是悬停时
        面板给出的是一串**分段常量**：同一个值冻住上百帧，然后一步跳 50
        （一个电极节距）到 500 px，再冻住。

        ── 2026-11-28 第二轮实录（13582 帧 / 346 s，9 列 trace）修正了两处认知，
        但**没有**改默认行为（α=0.25 那版用户实际用了 8 分钟、含 1268 帧书写，
        之后没有再反馈抖动变差；没验证过的方案不覆盖它）：

        1. 悬停平台 amp0 ≈ 196，书写 1618~2759，250~900 才是坐标真正在跳的
           过渡带。上一版把 denoise_min 定在 150，落在悬停平台的噪声带里；
           而驱动 pen_amp_min=260 之下根本不发坐标，所以 150 这个阈值会让
           同一段悬停时而丢帧时而不丢。现值 250，与驱动的 260 对齐。
        2. 悬停时面板给的是一串**分段常量**：同一个值冻住上百帧，然后一步跳
           47 px（X 电极节距 1600/32）到几百 px，再冻住。这种大步跳变是
           「粘住」的（>40 px 的跳变只有 2% 在 3 帧内回弹），中值/回弹滤波
           对它无效。
        3. 用「raw 静止时输出还在动」量化低通的代价：α=0.25 在 8097 个悬停帧
           里有 714 帧在自行爬行、累计 15430 px——这是 EMA 的固有代价（把一步
           跳变成几帧滑动）。要做到「大步一步到位」可以加 `--denoise-snap 100`，
           同一批数据上爬行降到 272 帧 / 1570 px，但代价是大步变回瞬时闪跳，
           而「大幅度抖动」正是用户最初的抱怨之一，所以**默认关闭**。

        ── 2026-11-28 第三轮（用户反馈「点击准确度远不如鸿蒙、抖动时大时
        正常」）从 6400 帧实录里抓到两个真 bug，判定链按下面重写：

        1. **amp0 必须和坐标同帧**。原来幅度在循环末尾才读，`_denoise()`
           看到的是上一轮的值。t=194.468 实测：amp 已掉到 210（无笔噪声区），
           去抖拿到的还是 280，于是把跳了 1105 px 的垃圾坐标按 α=0.25 吸收成
           949——光标落在离真实位置 1225 有 276 px 的地方。这就是「点击不准」。
        2. **不能用 amp_contact 当直通理由**。它是八帧迟滞的标志，抬笔后还要
           维持 ~64 ms。t=196.538 实测：amp 从 2753 掉到 386，amp_contact 仍是
           True，垃圾坐标 1222 被原样写出去。现在只认「当前 amp 够强」或
           「压力确认接触」。

        判定链（自上而下，先命中先返回）：

            amp < 0                → 没有依据，照旧透传
            贴边例外 edge_ok       → 直通（角落只有这一帧可用，见下）
            amp < denoise_min 250  → 驱动没发坐标 / 噪声尾巴，保持不动
            坐标和上一帧一样       → 面板这一帧没给新点，保持不动
            amp 骤降到上帧 60% 以下 → 抬笔衰减尾巴，保持不动
            amp >= 900 或 压力接触  → 直通（书写零延迟）
            其它                   → α=0.25 一阶低通

        **贴边例外是 2026-11-28 加的第二个版本**。第一版只改了 denoise_min
        那一支、只用来看「笔压在最后一条电极上」的情形；拿 23689 帧真实
        trace 回放才发现角落的问题不在那一支：笔悬停到面板 (1575,2483) 时
        amp0 是 143~236（先被 denoise_min 挡），接着一帧就掉进「幅度骤降
        60%」那一支（再被挡），两次都挡在离角落 60~78 px 的地方。现在
        把两处合成一个 edge_ok 判据，放在链首。

        「驱动发没发坐标」用**原始坐标是否变化**判断，而不是看 amp：amp 是
        另一条 sysfs 通道，和坐标帧不保证同步，靠它判必然错帧。
        """
        amp = self.amp_now
        prev_amp = self.amp_prev
        self.amp_prev = amp
        # 驱动这一帧到底有没有发坐标：只有真收到 ABS_X/ABS_Y 才会变。
        # 这比看 amp 可靠——amp 是另一条 sysfs 通道，读的帧和坐标帧不一定同一帧。
        moved = (rx != self.last_rx) or (ry != self.last_ry)
        self.last_rx, self.last_ry = rx, ry

        if self.fx is None:
            self.fx, self.fy = float(rx), float(ry)
            return rx, ry
        if amp < 0:
            # 拿不到幅度，没有判断依据，保持原来的透传
            self.fx, self.fy = float(rx), float(ry)
            return rx, ry
        # 「贴边例外」的公共判据。两处用到（弱信号放行、幅度骤降不冻结），
        # 提在这里写一遍，免得两处各写一份、日后改一处忘另一处。
        #
        #   ① 面板这一帧确实给了新坐标（moved）；
        #   ② 幅度高于噪声上限（实测 57~139，取 edge_min 140）；
        #   ③ 落点在最外一条电极带里（edge_band 60）。这一条不能省：悬停在
        #      1.5 cm 时面板中部的 amp 也会掉到 140~250，把那些帧也放行等于
        #      把「悬停抖动」原样还回去 —— 用户对抖动的抱怨比对边缘更早、
        #      更强烈。贴边例外只解决边缘，不碰中部；
        #   ④ 与当前滤波位置连续（edge_jump 200），挡住掌/袖口扫过边缘。
        near_edge = (rx <= self.args.edge_band
                     or rx >= self.x_max - self.args.edge_band
                     or ry <= self.args.edge_band
                     or ry >= self.y_max - self.args.edge_band)
        edge_ok = (moved and near_edge and amp >= self.args.edge_min
                   and max(abs(rx - self.fx), abs(ry - self.fy))
                   <= self.args.edge_jump)
        if edge_ok:
            # **往外走一步到位，往回收要挡**（2026-11-28）。
            #
            # 为什么要 α=1：驱动只在坐标变化时才 input_sync()，贴边这段往往
            # 只来**一帧**新坐标，后面几百毫秒都是同一个值在重复（没有新 SYN）。
            # α=0.5 的话第一帧只走到一半就再也没机会 —— 实测 t=76.469 悬停
            # 在 (1575,2483)，输出停在 (1536,2497)，映射屏幕 y=101 px，任务栏
            # （0~32 px）够不着。
            #
            # 为什么往回收要挡：边缘的峰只有一半电极参与，argmax 会在最后
            # 两条线之间来回跳，原始坐标一步 50 px 上下翻。全 α=1 地跟，同一段
            # 悬停的总位移会涨 26%（45752 → 57750 px，实测）；而「往外」这个
            # 方向只会被低估、不会被高估（截断峰的重心必然往内偏），所以取到
            # 的最外位置就是对真实落点的最好估计，往回收的那些帧才是噪声。
            #
            # **按下后的 edge_hold_ms 内干脆不许往回收**：同一个位置，悬停报
            # (1575,2483)、笔尖一压下去报 (1517,2487)，差 58 px —— 那 131 px
            # 的屏幕位移正好把点击从顶栏（0~32 px）推到 y=131 的窗口里。接触
            # 时峰更窄，被阵列边缘截断得更狠，所以「接触坐标更准」这条不成立；
            # 用户瞄准的是**悬停**时看到的那个点。实测边缘带内的接触段 82% 位
            # 移 <=60 px（就是点击），最长一段只有 0.26 s，所以按住这 150 ms
            # 不会拖累真正的拖拽。
            cx, cy = self.x_max * 0.5, self.y_max * 0.5
            hold = self.tip_down and time.monotonic() < self.edge_hold_until
            if abs(rx - cx) >= abs(self.fx - cx):
                self.fx = float(rx)
            elif not hold:
                self.fx += (rx - self.fx) * 0.25
            if abs(ry - cy) >= abs(self.fy - cy):
                self.fy = float(ry)
            elif not hold:
                self.fy += (ry - self.fy) * 0.25
            return int(round(self.fx)), int(round(self.fy))
        if amp < self.args.denoise_min:
            # 驱动 pen_amp_min=260 之下不报坐标；此时 rx/ry 要么是上一轮的
            # 残留，要么是刚从强信号掉下来那一帧的噪声尾巴。两种都不能用。
            #
            # **贴边是例外**（2026-11-28）：笔压到阵列最外一条电极上时只有
            # 一半耦合，幅度必然掉到 140~250。实测 23689 帧里，笔悬停在面板
            # (1575, 2483)（x、y 都是最后一条线的中心）时 amp0 只有 143~236，
            # 而这一帧的坐标恰恰是能点到屏幕最上/最右那几个像素的唯一来源。
            # 那条例外在函数上半部分（edge_ok）已经返回了，走到这里就是真
            # 的没有可用坐标。
            return int(round(self.fx)), int(round(self.fy))
        if not moved:
            # 面板这一帧没给新坐标（笔静止，或被驱动判弱帧跳过）
            return int(round(self.fx)), int(round(self.fy))
        if (prev_amp > 0 and amp < prev_amp * 0.6
                and amp < self.args.denoise_strong):
            # 幅度正在骤降：抬笔/笔离开的那几帧，驱动还在报坐标，但那是
            # 谐振衰减尾巴上的噪声（实测 amp 619→449→342→262 时 X 从
            # 979 跳到 1232→720→441）。跟着它 EMA 就是让光标自己滑走。
            #
            # 角落上幅度一定掉（只有一半电极耦合），这条判据本来会把整个
            # 角落判成「抬笔尾巴」：实测 t=76.440 amp 1092→578、原始
            # (1260,2503)，被冻在 (1497,2511)；t=76.979 amp 662→394、原始
            # (1575,2480)，又冻一次 —— 光标因此永远差最后 60 px 到不了角落。
            # 现在 edge_ok 在前面就放行了，这里不再需要额外条件。
            return int(round(self.fx)), int(round(self.fy))
        if (amp < self.args.denoise_strong and self.args.lift_freeze_ms > 0
                and self.last_touch_end
                and (time.monotonic() - self.last_touch_end) * 1000.0
                < self.args.lift_freeze_ms):
            # 刚抬笔：衰减尾巴可能掉不到 60%（实测 2753→1845→1474→1040→
            # 778→532→386，一帧一个台阶），上面那条抓不住。抬笔后的一小段
            # 时间窗口内干脆不跟随弱信号——用户这时候是在挪笔，不是在定位。
            return int(round(self.fx)), int(round(self.fy))
        if amp >= self.args.denoise_strong or self.tip_down:
            self.fx, self.fy = float(rx), float(ry)
            self.jump_pending = None
            return rx, ry

        # ── 悬停离群帧确认（2026-11-28 第十一轮） ────────────────────
        # 实测 trace-2236 t=1.890：amp0=570 时原始坐标从 (90,68) **一帧**
        # 跳到 (1241,64)，下一帧又回到 (75,68) —— 驱动逐帧 argmax 跑到了
        # 屏幕另一头。EMA 把这 2 帧当成真实移动，输出从 70 滑到 366、580
        # 再滑回来，人眼看到的就是「大范围漂移抖动」。
        #
        # 判据：与当前输出差超过 hover_jump 时先**不跟**，等下一帧：
        #   · 下一帧落在这个新位置附近（<= jump_ok）→ 笔真的过去了，
        #     一步到位（不拖尾、不滑行）；
        #   · 下一帧回到原处 → 整段丢弃，输出一动不动；
        #   · 一直往外走（离首次离群超过 jump_ms）→ 认定真实移动，采纳。
        # 真实移动每帧只走 8~20 px，远小于 jump_ok，所以最多延迟一帧。
        dx = rx - self.fx
        dy = ry - self.fy
        if (self.args.hover_jump > 0
                and max(abs(dx), abs(dy)) > self.args.hover_jump):
            now = time.monotonic()
            pend = self.jump_pending
            # 待确认状态最多只活 300 ms：中间那些被「amp < denoise_min」挡掉的
            # 帧不会清它，不设过期的话，几百毫秒后偶发的一帧大跳会拿一个
            # 早已作废的 pend 比对，凑巧落在 jump_ok 里就立刻采纳 —— 越等越容易误判。
            if (pend is not None and (now - pend[2]) <= 0.3
                    and max(abs(rx - pend[0]),
                            abs(ry - pend[1])) <= self.args.hover_jump_ok):
                n, since = pend[3] + 1, pend[2]
            else:
                n, since = 1, now
            # 连续 confirm 帧都在新位置 → 笔真的过去了。取 3 而不是 2：
            # t=1.890 那串垃圾正好是**两帧**（1241 → 1222 → 回到 75），
            # 两帧确认会把它当真；三帧就不会。
            # 另一个出口是「在远处待了 200 ms」——笔慢慢移过去时靠这条兜底，
            # 免得因为中途每帧只走十几像素、一直攒不满而卡住不动。
            if n >= self.args.hover_jump_confirm or \
                    (now - since) * 1000.0 > 200:
                self.fx, self.fy = float(rx), float(ry)
                self.jump_pending = None
                return rx, ry
            self.jump_pending = (rx, ry, since, n)
            return int(round(self.fx)), int(round(self.fy))
        self.jump_pending = None

        snap = self.args.denoise_snap
        if snap > 0 and max(abs(dx), abs(dy)) > snap:
            # 大步一步到位：只在显式打开 --denoise-snap 时走这条路
            self.fx, self.fy = float(rx), float(ry)
            return rx, ry
        al = self.args.denoise_alpha
        slop = self.args.denoise_slop
        if abs(dx) > slop:
            self.fx += dx * al
        if abs(dy) > slop:
            self.fy += dy * al
        return int(round(self.fx)), int(round(self.fy))

    @staticmethod
    def _edge_lift(v, maxv, dead, frac):
        """阵列两端「够不着」的补偿。

        面板解算是加权质心：笔压在阵列最外侧那条电极上时只有半个高斯被
        采到，质心必然向里偏，读数停住不动。实测饱和点（2026-11-28，
        191 s 真实操作）：

            X 方向最大读数 1575 / 满量程 1599  → 死区 24 px
            Y 方向最大读数 2518 / 满量程 2559  → 死区 41 px

        Y 的死区比「半个节距」（2559/100=25.6）大得多，因为笔尖的高斯半径
        比一个节距宽。后果很具体：横屏下 stage_x = 面板 Y，Y 差 41 px 就是
        屏幕右边缘 41 px 永远到不了——正好盖住 GNOME 顶栏右端的系统菜单，
        于是「右上角、右下角点不动，左上、左下正常」。

        补偿：从离边 2×dead 处开始按 2 倍斜率外推，v = maxv−dead（也就是
        读数上限）时正好推到 maxv，边界补满；离边 2×dead 以内之外完全恒等
        （X 只在最后 48 px、Y 只在最后 82 px 生效，屏中央零影响）。
        frac=0 关闭。
        """
        if frac <= 0 or maxv <= 0 or dead <= 0:
            return v
        edge = 2.0 * dead
        if v < edge:
            return max(0, min(maxv, int(round(v - (edge - v) * frac))))
        if v > maxv - edge:
            return max(0, min(maxv, int(round(v + (v - (maxv - edge)) * frac))))
        return v

    def _map_xy(self, px, py):
        """面板坐标 → 写进 uinput 的坐标。

        合成器把 tablet 的量程直接铺满整个 stage 且不旋转，所以：
          ① 先按显示旋转换到逻辑坐标（与触摸屏路径结果一致）
          ② 再按 stage 尺寸缩回设备量程，抵消合成器那次拉伸
        rot=0 时两步都是恒等，等于原来的直接透传。

        轴向电极数是驱动定死的（novatek-n9z-afe.c 462 行：ABS_X = 短边
        32 电极 / 1600 px，ABS_Y = 长边 50 电极 / 2560 px），边缘抬高
        必须按面板坐标算，所以放在旋转之前。dead 用实测饱和点，不是
        理论半节距——实测 Y 差 41 px 而不是 25.6。
        """
        xm, ym = self.x_max, self.y_max
        f = self.args.edge_assist
        px = self._edge_lift(px, xm, self.args.edge_dead_x, f)
        py = self._edge_lift(py, ym, self.args.edge_dead_y, f)
        if MON_ROT == 1:
            lx, ly = ym - py, px
        elif MON_ROT == 3:
            lx, ly = py, xm - px
        elif MON_ROT == 2:
            lx, ly = xm - px, ym - py
        else:
            lx, ly = px, py
        sw, sh = MON_W - 1, MON_H - 1
        ex = int(round(lx * xm / sw)) if sw > 0 else lx
        ey = int(round(ly * ym / sh)) if sh > 0 else ly
        return max(0, min(ex, xm)), max(0, min(ey, ym))

    def flush(self):
        if getattr(self, "ui", None) is None:
            # 笔节点消失时 uinput 可能还没建出来（或刚被关掉）。
            # 这里静默跳过，状态位留着，等设备回来再一次性对齐，
            # 绝不能让一次 emit 把整个桥打挂 —— 桥挂了手触就全死了。
            return
        state = (self.x, self.y, self.pen, self.touch, self.p_out, self.eraser)
        if state == self.emitted:
            return
        prev = self.emitted or (None, None, False, False, 0, False)
        if self.pen and (self.x, self.y) != (prev[0], prev[1]):
            self.last_move_t = time.monotonic()
        ev = []
        if self.pen and not prev[2]:
            ev.append((EV_KEY, BTN_TOOL_PEN, 1))
        if self.eraser != prev[5]:
            ev.append((EV_KEY, BTN_TOOL_RUBBER, 1 if self.eraser else 0))
        ox, oy = self._map_xy(self.x, self.y)
        ev.append((EV_ABS, ABS_X, ox))
        ev.append((EV_ABS, ABS_Y, oy))
        ev.append((EV_ABS, ABS_PRESSURE, self.p_out))
        if self.touch != prev[3]:
            ev.append((EV_KEY, BTN_TOUCH, 1 if self.touch else 0))
        for code, val in self.extra.items():
            if val != self.last_extra.get(code):
                ev.append((EV_KEY, code, val))
        if not self.pen and prev[2]:
            ev.append((EV_KEY, BTN_TOOL_PEN, 0))
        ev.append((EV_SYN, SYN_REPORT, 0))
        self.ui.emit(ev)
        self.emitted = state
        self.last_extra = dict(self.extra)
        if self.args.verbose:
            self.log("frame x=%d y=%d pen=%d touch=%d p=%d" %
                     (self.x, self.y, self.pen, self.touch, self.pressure))

    def pressure_source(self):
        """优先用 hidraw（HOG 建出设备时），否则退回 HCI 监听。"""
        h = Hidraw()
        if h.fd is not None:
            if not isinstance(self.mon, Hidraw) or self.mon.path != h.path:
                self.log("压力源：hidraw %s" % h.path)
            return h
        if isinstance(self.mon, Monitor) and self.mon.sock is not None:
            return self.mon
        self.log("笔没有 hidraw，改用 HCI 监听")
        try:
            return Monitor(self.args.handle)
        except OSError as e:
            self.log("HCI 监听失败：%s" % e)
            return None

    def _track_tip(self):
        """压力 → 笔尖接触（两段迟滞），并在按下那一瞬开一个贴边窗口。

        结构照抄鸿蒙 libtsa 的两段式迟滞，但门限不能照抄 —— 见 run() 里
        那一段注释（500/299 是按华为那支笔标定的，本机非零压力 p25≈497）。

        按下沿顺便记下 `edge_hold_until`：贴边时面板在接触瞬间会把峰往内拉
        （实测同一个位置悬停报 1575、按下去报 1517，差 58 px → 屏幕 131 px），
        而用户瞄准的是悬停时看到的那个点。`_denoise()` 在这个窗口内不许往回收。
        """
        a = self.args
        was = self.tip_down
        if self.pressure >= a.tip:
            self.tip_down = True
        elif self.pressure <= a.tip_release:
            self.tip_down = False
        if self.tip_down and not was:
            self.edge_hold_until = (time.monotonic()
                                    + a.edge_hold_ms / 1000.0)

    def _watch_pen(self, a):
        """BTN_TOOL_PEN 看门狗：笔真的不在了就把工具抬起来，救回手触。

        为什么需要这一条：`TouchFilter.end_frame()` 的压制条件是
        `sup = pen.pen or pen.touch or <holdoff>`，压制期间每帧
        `_release_all()`，宿主看到的就是手指全部抬起。而 `pen.pen` 只在
        「面板发 `BTN_TOOL_PEN=0` 且压力 <= tip_release」时才清 —— 这里有三处
        会让它永远清白不了：

        1. 驱动的 release 只有一个来源：`amp0 < pen_amp_min(260)` 连续 3 帧。
           笔压在阵列最外一条电极上时只有一半耦合，实测 amp0 就是 188~236，
           所以「边缘按下 → 抬起」这一串动作，驱动发的就是 `BTN_TOOL_PEN=0`
           （不是「笔离开面板」）。
        2. 桥为了照抄鸿蒙的 `EDGE SIGNAL TOO LOW, BL PRESS NOT ZERO!!!`，
           `handle_panel()` 里「压力仍 > tip_release 就不收笔」，而
           `self.pressure` 是**最后一个报文里的值**，断连后永远冻在那儿
           （实测冻在 72 / 148 / 636 都有）。
        3. 触摸节点本身也可能失效（驱动重载 / EVIOCGRAB 被抢），见
           `TouchFilter.alive()`。

        叠加结果就是 `pen` 恒 True、触摸屏被永久压制，用户看到「手触偶发全死、
        只剩笔能用」，只有重启服务才活。它是「偶发」的，因为从正常位置
        （amp 够高）抬笔时 release 会被正常处理。

        判据三项缺一不可：

        - **静默**：面板 > `pen_idle_ms`(400) 没有 SYN。它只是必要条件 ——
          驱动只在坐标**变化**时才 `input_sync()`，笔压住不动根本没有 SYN，
          单看静默会把「按住不动」误判成「笔走了」。
        - **手里没有按压证据**：BLE 报文新鲜且压力 > `tip_release`。
          实测「压力>120 但 amp0<140」的片段最长只有 105 ms（BLE 比面板
          先到），400 ms 静默期里还一直按着，就不可能是笔走了。
        - **面板或蓝牙确认笔不在**：① amp0 掉进噪声区（实测 57~139，取
          `pen_gone_amp` 140）。压力=0 的 22170 帧里有 14376 帧 amp0>=140
          （那是悬停近场），所以静止悬停不会被误伤 —— 而悬停压制正是笔点击
          不落到触摸链路粗坐标上的前提。② 或者蓝牙彻底静默（笔休眠/断连/
          离手），此时 amp0 可能是几百 ms 前的残值，不能当证据。
        """
        if not self.pen or not self.last_panel:
            return False
        quiet_ms = (time.monotonic() - self.last_panel) * 1000.0
        ble_alive = self._ble_fresh(800)
        ble_press = (self._ble_fresh(a.timeout)
                     and self.pressure > a.tip_release)
        amp_gone = 0 <= self.amp_now < a.pen_gone_amp
        if (quiet_ms > a.pen_idle_ms and not ble_press
                and (amp_gone or not ble_alive)):
            self.pen = False
            self._drop_touch()
            self.last_hid = None
            self.amp_contact = False
            self.amp_lost = 0
            self.note("面板静默 %.0f ms、amp0=%d、BLE%s，"
                      "笔工具抬起（手触恢复）"
                      % (quiet_ms, self.amp_now,
                         "在" if ble_alive else "静默"))
            return True
        return False

    def run(self):
        a = self.args
        self.mon = None
        tf = TouchFilter(self, a)
        _probe_monitor()
        self.note("显示变换=%d stage=%dx%d（笔坐标按此补偿）"
                  % (MON_ROT, MON_W, MON_H))
        threading.Thread(target=self._monitor_watch, daemon=True).start()
        BleNotify(self.note).start()
        while True:
            # 压力源断了**绝对不能** continue：触摸设备是本进程 EVIOCGRAB 独占
            # 转发的，跳过一轮主循环就等于手触死一轮 —— 而且笔不回来就一直死。
            # 笔休眠/断连时 hidraw 会消失、HCI 兜底也可能一时建不出来，正是
            # 这种 `continue` 让「手触全死、动一下笔才活」看起来像玄学。
            # 这里只跳过笔相关处理，触摸照常转发。
            if self.mon is None or self.mon.sock is None:
                if time.monotonic() - getattr(self, "_mon_try_t", 0.0) > 1.0:
                    self._mon_try_t = time.monotonic()
                    self.mon = self.pressure_source()
                if self.mon is not None and self.mon.sock is None:
                    self.mon = None
            mon = self.mon
            # 分段耗时统计：默认只在 -v 下每 500 轮报一次，用来盯主循环有没有
            # 被某个调用拖慢（曾被 open_shortcuts 拖到 6 Hz）。
            self._loopn = getattr(self, "_loopn", 0) + 1
            if a.verbose and self._loopn % 500 == 0:
                now = time.monotonic()
                prev = getattr(self, "_loopt", None)
                acc = getattr(self, "_acc", {})
                if prev:
                    n = 500
                    print("[loop] %.1f Hz  sel=%.2fms handle=%.2fms hid=%.2fms "
                          "amp=%.2fms flush=%.2fms" % (
                              500.0 / (now - prev),
                              acc.get("sel", 0) / n * 1000,
                              acc.get("handle", 0) / n * 1000,
                              acc.get("hid", 0) / n * 1000,
                              acc.get("amp", 0) / n * 1000,
                              acc.get("flush", 0) / n * 1000),
                          file=sys.stderr, flush=True)
                self._loopt = now
                self._acc = {}
            _acc = getattr(self, "_acc", None)
            if _acc is None:
                _acc = self._acc = {}

            def _tick(k, t0):
                if a.verbose:
                    _acc[k] = _acc.get(k, 0.0) + (time.monotonic() - t0)

            if self.stylus_fd is None:
                # 同上：笔的输入节点不在时**不能**跳过主循环。触摸屏是这里独占
                # 转发的，跳过就等于手触全死，而且非得等笔回来才恢复。
                # 只在 0.5 s 节流窗口里重试一次，其余照常往下走。
                if time.monotonic() - getattr(self, "_sty_try_t", 0.0) > 0.5:
                    self._sty_try_t = time.monotonic()
                    self.open_stylus()
                if self.stylus_fd is None:
                    # 没有笔节点 = 笔此刻根本画不了，把手触的闸门彻底放开。
                    # 这几个状态全都来自笔，留着只会继续压触摸屏。
                    if self.pen or self.touch or self.pressure:
                        self.pen = False
                        self._drop_touch()
                        self.pressure = 0
                        self.p_dirty = True
                    if time.monotonic() - getattr(self, "_sty_note_t", 0.0) > 30.0:
                        self._sty_note_t = time.monotonic()
                        self.note("笔输入节点不在，手触继续转发（等笔唤醒/重连）")
                    self._pen_gone = True
                else:
                    self._ensure_pen_ui(a)
                    self._pen_gone = False

            # 笔节点、压力源都可能缺席（笔休眠/断连），fds 里不能出现 None，
            # 否则 select 直接 TypeError 把服务打挂；触摸那一项必须始终在。
            fds = [fd for fd in (self.stylus_fd,
                                 getattr(mon, "sock", None)) if fd is not None]
            if not a.no_touch:
                # 节点存活检查（2026-11-28）。驱动重载、输入设备重扫描、
                # EVIOCGRAB 被别人抢走，这三种情况 fd 不会报错也不会就绪，
                # select 每晚都超时、触摸却一条事件都没有 —— 症状和
                # 「手触全死」一模一样。stat 一次约 2 µs，125 Hz 下等于零成本。
                if tf.fd is not None and not tf.alive():
                    if time.monotonic() - getattr(self, "_tf_note_t", 0.0) > 5.0:
                        self._tf_note_t = time.monotonic()
                        self.note("触摸节点 %s 已失效，重建接管" % tf.path)
                if tf.fd is None and \
                        time.monotonic() - getattr(self, "_tf_try", 0.0) > 1.0:
                    # 1 s 才试一次：find_device 要扫 sysfs（0.3 ms），
                    # 节点真的不在了还按 125 Hz 去扫就是白烧 4% CPU。
                    self._tf_try = time.monotonic()
                    tf.open()
                if tf.fd is not None:
                    fds.append(tf.fd)
            if a.eraser and self.shortcuts_fd is None:
                # 节点出现是低频事件，3 s 重试一次足够。find_device() 现在
                # 走 sysfs 匹配（0.3 ms），但名字写错时会一直失败——默认的
                # "M-Pencil shortcuts" 与实际设备名 "M-Pencil Keyboard" 就
                # 不符，于是这个分支从来没成功过。连续失败 20 次后把间隔
                # 拉到 60 s，免得为一件永远不会成的事一直轮询。
                _now_sc = time.monotonic()
                _tries = getattr(self, "_sc_tries", 0)
                if _now_sc - getattr(self, "_sc_try", 0.0) > (3.0 if _tries < 20 else 60.0):
                    self._sc_try = _now_sc
                    self._sc_tries = _tries + 1
                    self.open_shortcuts()
            if self.shortcuts_fd is not None:
                fds.append(self.shortcuts_fd)

            # 笔在场时用 20 ms 轮询：面板静止压着时不会发坐标事件，
            # 只有靠这个节拍去读幅度，才能在抬笔瞬间立刻收笔。
            # 固定 8 ms 节拍（≈125 Hz），**不能**按 self.pen 分档。
            # 原来 `0.02 if self.pen else 0.2`：笔若不先悬停、直接从高处落下，
            # self.pen 仍是 False，select 走 0.2 s 超时，于是要等下一个 BLE
            # 压力包（中位间隔 184 ms）主循环才转一圈，落笔→BTN_TOUCH 实测
            # 就是 157~184 ms。面板 130 Hz 的幅度信息全被这条超时白等掉了。
            # 每轮只 pread 两个 sysfs 小文件（~10 µs），125 Hz 完全不痛。
            _ts = time.monotonic()
            r, _, _ = select.select(fds, [], [], 0.008)
            _tick("sel", _ts)
            _ts = time.monotonic()
            # 幅度必须在 handle_panel() 之前读：_denoise() 要用**同一帧**的
            # 幅度判断信号强弱。原来放在循环末尾，等于让去抖读上一轮的
            # amp0 —— 实测 t=194.468 那一帧 amp 已掉到 210（无笔噪声区），
            # 去抖拿到的还是上一轮的 280，于是把跳了 1105 px 的垃圾坐标按
            # α=0.25 吸收成 949，光标落在离真实位置（1225）276 px 处。
            _am = self.amp.amps() if self.amp.ok else None
            self.amp_now = _am[0] if _am else -1
            self.amp_now1 = _am[1] if _am else -1
            # 幅度新鲜度：pen_amp0/1 只在笔帧里被驱动写入，没有新笔帧就一直
            # 是最后一帧的残值。300 ms 内见过新笔帧才算「新鲜」，否则任何
            # 「amp >= 800 判接触」都会被抬笔残值骗成恒真（见下方 amp 状态机）。
            _fr = self.amp.frames()
            if _fr is not None and _fr != self._amp_frames:
                self._amp_frames = _fr
                self._amp_fresh_t = time.monotonic()
            self.amp_fresh = (self._amp_fresh_t > 0.0 and
                              time.monotonic() - self._amp_fresh_t < 0.3)
            if self.shortcuts_fd is not None and self.shortcuts_fd in r:
                self.read_shortcuts()
            if self.stylus_fd in r:
                self.handle_panel()
            _tick("handle", _ts)
            _ts = time.monotonic()
            if getattr(mon, "sock", None) is not None and mon.sock in r:
                p = mon.read_pressure()
                if p is not None:
                    self.last_hid = time.monotonic()
                    if self.trace is not None:
                        # 诊断：t 压力 amp0 amp1 面板原始x 原始y 去抖后x 去抖后y
                        #       映射x 映射y。抖没抖住、限步有没有拖尾、边上
                        # 还差多少，全能从用户正常使用留下的这个文件里读。
                        # amp1 是 Y 窗口峰值：边缘处 amp0 会掉到噪声区，
                        # 但 amp1 往往还有值——记下来才能分清「笔真的离开」
                        # 和「边缘耦合差」。
                        try:
                            ox, oy = self._map_xy(self.x, self.y)
                            self.trace.write(
                                "%.6f %d %d %d %d %d %d %d %d %d %d %d %d %d\n" % (
                                    time.monotonic(), p,
                                    self.amp_now, self.amp_now1,
                                    self.rx, self.ry, self.x, self.y, ox, oy,
                                    int(self.pen), int(self.hand_sup),
                                    self.touch_n, self.touch_max))
                            self.trace.flush()
                        except OSError:
                            self.trace = None
                    p = max(0, min(p, a.max_pressure))
                    if p != self.pressure:
                        self.pressure = p
                        self.p_dirty = True
            _tick("hid", _ts)

            # 面板幅度判接触：每轮都读，**不能**加 `and self.pen`。
            # 那个条件要求笔先进入悬浮（pen=True）才肯读幅度，于是「笔从
            # 高处直接落下、不先悬停」这一最常见动作永远读不到幅度，只能
            # 干等 BLE 压力包（184 ms）。抬笔同理，要靠它收尾。
            # 抬笔要连续 contact_hold 帧都低于门限才算，避免振幅抖动切断笔迹。
            _ts = time.monotonic()
            if self.amp.ok:
                # 幅度已经在 handle_panel() 之前读过一次（_denoise 要用同一帧），
                # 这里只更新接触状态机，不再重复 pread。
                #
                # `amp_fresh` 这个前提不能少（2026-11-29，「手触会死、动一下笔
                # 就活」的真因）：pen_amp0/1 由驱动在**笔帧**里写，抬笔后没有
                # 笔帧就永远停住。写完字直接抬手、面板随即切回手指扫描时，最后
                # 一帧 amp0 还有 1500+ 就被冻住了。而 BLE 一静默（笔休眠 > 5 s）
                # 就会走 `touch = self.amp_contact` 这条兜底 —— 拿的就是这个残值，
                # amp_contact 恒真 → touch 恒真 → 整块触摸屏被无限期压制。
                # 笔一动、报文恢复，兜底退出，touch 回到压力判定，手触就「活过来」。
                # 所以只有确实有新笔帧时，幅度才算接触证据。
                if self.amp_fresh and self.amp_now >= self.amp.thresh:
                    self.amp_contact = True
                    self.amp_lost = 0
                elif self.amp_contact:
                    self.amp_lost += 1
                    if self.amp_lost >= a.contact_hold:
                        self.amp_contact = False
            _tick("amp", _ts)
            _ts = time.monotonic()

            # 笔尖接触判定：结构照抄鸿蒙 libtsa 的两段式迟滞，但门限
            # 不能照抄。
            #
            # 鸿蒙从蓝牙报文拿到 4 个压力采样后调
            # TSA_SetASABluetoothPressure(p0..p3)，紧接着的辅助函数
            # （libtsa 0x62b64）维护一个二态机：
            #     状态 0：pressure[3] > 0x1f4 (500) → 状态 1
            #     状态 1：pressure[3] <= 0x12b (299) → 状态 0
            #
            # 500/299 是按华为那支笔的力度标定的。本机 5328 个实测报文
            # 里，非零压力的分位是 p5=333 / p25=497 / p50=664，用 500
            # 当门限会让 25.3% 的真实接触帧被判成未接触——这正是
            # 「轻点丢、点击不灵」的直接来源。改用 250/120，仍在迟滞
            # 结构内，只是把两个门限平移到位。
            #
            # 压力只有 0 与非 0 两种情况分得干净：amp0 < 600 的 1720 个
            # 样本里压力非零率为 0%，所以低门限不会引入幽灵接触。
            self._track_tip()

            # 笔离开/断连后没有报文，压力会停在最后的值上。用现有
            # 的 timeout 兜底：超过 timeout 没收到任何笔报文就抬起。
            if self.tip_down and self.last_hid and \
                    (time.monotonic() - self.last_hid) * 1000 > a.timeout:
                self.tip_down = False

            # ── BTN_TOOL_PEN 看门狗（2026-11-28，「偶发手触全死」的真因）
            #
            # 驱动的 release 只有一个来源：amp0 < pen_amp_min(260) 连续 3 帧。
            # 而笔压在阵列边缘时 amp0 实测只有 188~236（边缘只有一半电极
            # 参与耦合），所以**边缘按下再抬起**这一串动作，驱动发的是
            # 「BTN_TOOL_PEN=0」而不是「笔离开面板」。
            #
            # 桥这边为了照抄鸿蒙的 "EDGE SIGNAL TOO LOW, BL PRESS NOT ZERO"，
            # 收到 release 时若压力仍 > tip_release 就不收笔（handle_panel 里
            # 那个 pass 分支）。两者叠加的结果是：边缘抬笔后 pressure 冻在
            # 最后一包（实测 72 / 148 / 636 都有），pen 永远是 True，触摸屏
            # 被永久压制 —— 用户看到的就是「手触偶发全死、只剩笔能用」，
            # 只有 systemctl restart matepad-pen 才恢复。它是「偶发」的，因为
            # 从正常位置（amp 够高）抬笔时 release 会被正常处理。
            #
            # 判据：静默超过 pen_idle_ms(400) **且**手里没有「笔正按着」的证据，
            # **且**面板或蓝牙至少有一边确认笔不在了。三项缺一不可：
            #
            #   静默  : 驱动只在坐标**变化**时才 input_sync()，笔压住不动根本
            #           没有 SYN —— 单看静默会把「按住不动」误判成「笔走了」，
            #           所以静默只是必要条件。
            #   无按压: BLE 报文仍新鲜、且压力 > tip_release。实测「压力>120 但
            #           amp0<140」的片段最长只有 105 ms（BLE 比面板先到），
            #           400 ms 静默期里还一直按着，就不可能是笔走了。
            #   笔不在: ① amp0 掉进噪声区（实测 57~139，取 140）。实测压力=0 的
            #           22170 帧里有 14376 帧 amp0>=140（那是悬停近场），所以
            #           静止悬停不会被误伤——而悬停压制正是笔点击不落到触摸
            #           链路粗坐标上的前提。② 或者蓝牙彻底静默（笔休眠/断连/
            #           离手），此时 amp0 可能是几百 ms 前的残值，不能当证据。
            self._watch_pen(a)

            # 2026-11-27：这里原来是「只要开了 --amp-fallback 就无条件用振幅」，
            # 结果蓝牙明明连着、压力报文 68 Hz 在流，笔尖接触却交给面板振幅判 ——
            # 振幅随悬停高度和面板噪声漂，实测比真实压力差得多（用户原话
            # 「看面部振幅根本不准不精确」）。改成：BLE 报文新鲜就用真实压力，
            # 只有断链（>800 ms 没有报文）才退回振幅。
            # 最后一道保险（2026-11-28）：笔的 CCC 订阅一旦失效，压力报文
            # 会一条都不来——面板照旧给坐标，于是症状是「能移动、点不动」，
            # 而且没有任何报错（HEAD 驱动的笔设备根本不发 BTN_TOUCH，接触
            # 完全靠压力）。这里在彻底静默（>5 s 无报文）时退回面板振幅判
            # 接触：精度不如压力，但至少还能点；报文一恢复立刻交还。
            quiet = time.monotonic() - (self.last_hid or self.t_start)
            rescue = (not a.amp_fallback) and self.amp.ok and quiet > 5.0
            if rescue != self._amp_rescue:
                self._amp_rescue = rescue
                # 限流：笔每停 5 s 就切一次会刷屏，一分钟最多留一条
                if time.monotonic() - self._amp_note_t > 60.0:
                    self._amp_note_t = time.monotonic()
                    self.note("BLE 压力%s，接触判定改用面板振幅兜底"
                              % ("静默超过 5 s" if rescue else "恢复"))
            ble_live = bool(self.last_hid) and \
                (time.monotonic() - self.last_hid) * 1000 < 800
            if (a.amp_fallback or self._amp_rescue) and self.amp.ok and not ble_live:
                touch = self.amp_contact
                # 手指正按在屏上时，面板振幅是被手指拉起来的，不能当笔尖
                # 证据。2026-11-30 实测：笔静默 >5 s 后一次普通按键被振幅
                # 兜底判成笔尖接触 → 抑制一帧 → 释放全部触点 + 本轮状态
                # 归零 → 紧跟的幽灵变成「第一根」，三道门全绕过。
                if touch and self.touch_n > 0:
                    touch = False
            else:
                touch = self.tip_down
            # 最后一道闸（2026-11-29）：蓝牙没有报文、面板也没有新笔帧 ——
            # 两个物理证据同时断了，笔一定不在面板上。此时任何残留状态
            # （冻结的 amp、冻在最后一包的压力、迟滞里的 tip_down）都不许
            # 继续压手指，否则就是「手触全死、动一下笔才活」。
            # 反过来说，只要还有一边活着就不会走到这里：真按着写的时候
            # BLE 报文一直在流，断链时面板笔帧一直在涨。
            if touch and not ble_live and not self.amp_fresh:
                touch = False

            # 最短保持 40 ms（2026-11-28）：BLE 压力 14 ms 一包，实录最短
            # 的点按只有 28 ms（≈2 包）——按下和抬起可能落在同一帧的两侧，
            # 合成器或应用忙一点就把这次点击吞了，体感是「点了没反应、要
            # 再点一次」。这里只把已判定的「按下」多维持一两帧，不会新增
            # 任何点击，也不影响拖动（拖着的时候 touch 一直是 True）。
            if touch:
                if not self.touch_start:
                    self.touch_start = time.monotonic()
            elif self.touch_start:
                if (time.monotonic() - self.touch_start) * 1000.0 < a.min_press_ms:
                    touch = True
                else:
                    self.touch_start = 0.0
            if touch and not self.pen:
                # 面板还没报悬浮时先立起工具，避免 BTN_TOUCH 无工具
                self.pen = True

            # 压力平滑：报文间隔实测中位 14.8 ms（约 68 Hz），但成簇
            # 到达——同一簇内 <5 ms，簇间 25~30 ms。直接写原始值会让
            # 笔迹粗细跟着簇节拍一跳一跳，所以按 60 ms 时间常数向目标
            # 值指数逼近。落笔瞬间不平滑（直接从 floor 起步），否则每
            # 一笔的起笔都从 0 慢慢爬上来，看着像没墨。
            now = time.monotonic()
            if not touch:
                target = 0.0
            elif self.pressure >= a.tip:
                target = float(self.pressure)
            else:
                target = float(a.pressure_floor)
            if a.smooth > 0 and self.touch and touch:
                dt = (now - self.p_emit_t) if self.p_emit_t else 0.02
                dt = min(max(dt, 0.0), 0.2)
                self.p_emit += (target - self.p_emit) * (1.0 - math.exp(-dt / a.smooth))
            else:
                self.p_emit = target
            self.p_emit_t = now

            shown = int(round(self.p_emit))
            if touch != self.touch or abs(shown - self.p_out) >= 2:
                if not touch and self.touch:
                    self.last_touch_end = now
                self.touch = touch
                self.p_out = shown
                self.flush()
                self.p_dirty = False
            elif self.p_dirty:
                self.flush()
                self.p_dirty = False
            _tick("flush", _ts)
            if tf.fd is not None and tf.fd in r:
                tf.read()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--stylus", default="Novatek N9Z Stylus")
    ap.add_argument("--touch", default="Novatek N9Z Touchscreen")
    ap.add_argument("--uinput-name", default="DBY-W09 M-Pencil")
    ap.add_argument("--touch-uinput", default="DBY-W09 Touchscreen")
    ap.add_argument("--handle", type=lambda s: int(s, 0), default=0x19)
    ap.add_argument("--tip", type=int, default=70,
                    help="笔尖按下压力门限。鸿蒙 libtsa 0x62b64 用 >500，那是"
                         "按它自己笔的力度标定的；本机 2026-11-28 实录 15 次"
                         "点击，**首包压力只有 54~266**，峰值 253~1226。取 250 "
                         "会让轻点要等 1~3 包（14~45 ms）才判下来，28 ms 的"
                         "点按干脆丢掉——这就是「点不灵、落笔迟钝」。"
                         "非接触时压力恒为 0（1720 样本零例外），所以门限"
                         "可以压到 70，不会引入幽灵接触。")
    ap.add_argument("--tip-release", type=int, default=40,
                    help="笔尖抬起压力门限（与 --tip 之间是迟滞带）。实录里"
                         "抬笔那几包直接回 0，取 40 足够；取大只会让短点按"
                         "被迟滞吃掉。")
    ap.add_argument("--min-press-ms", type=int, default=40,
                    help="一次点击最少压住多久。BLE 压力 14 ms 一包，实录最短"
                         "的点按只有 28 ms（≈2 包），合成器或应用那一帧忙就"
                         "会把这次按下吞掉。40 ms 只多压一两帧，不会造出"
                         "第二次点击。0 关闭。")
    ap.add_argument("--edge-assist", type=float, default=1.0,
                    help="阵列两端坐标抬高系数（1.0 = 补满实测死区；0 = 关）。"
                         "笔压在边界电极上时质心被截断，读数停住不动：X 最大 "
                         "1575/1599、Y 最大 2518/2559。横屏下 stage_x = 面板 Y，"
                         "Y 差 41 px 就是屏幕右边缘 41 px 永远到不了，正好盖住 "
                         "GNOME 顶栏右端——「右上/右下点不动、左上左下正常」。")
    ap.add_argument("--edge-dead-x", type=int, default=24,
                    help="X 方向实测死区（px）：满量程 1599 − 实测最大读数 1575")
    ap.add_argument("--edge-dead-y", type=int, default=41,
                    help="Y 方向实测死区（px）：满量程 2559 − 实测最大读数 2518")
    ap.add_argument("--denoise-strong", type=int, default=900,
                    help="amp0 高于此值视为书写信号，坐标完全直通（不加延迟）。"
                         "13582 帧实录：悬停平台 amp0 ≈ 196、书写 1618~2759，"
                         "900~1618 之间没有样本。")
    ap.add_argument("--denoise-alpha", type=float, default=0.25,
                    help="悬停时每帧向目标靠拢的比例（一阶低通）。实测 α=0.25 "
                         "把二阶差分 p90 从 108 px 压到 16 px，代价是 raw 静止时"
                         "输出还会爬 2~3 帧（8097 个悬停帧里 714 帧、共 15430 px）。"
                         "1.0 = 关闭。")
    ap.add_argument("--hover-jump", type=int, default=200,
                    help="悬停时单帧位移超过此值就先进「待确认」：不跟、等下一帧。"
                         "实测 trace 里 570 幅度下有 2 帧从 (90,68) 跳到 (1241,64) "
                         "再跳回，EMA 会把它变成一次可见的大范围漂移。0 = 关闭")
    ap.add_argument("--hover-jump-ok", type=int, default=120,
                    help="待确认帧的下一帧落在新位置这个半径内 → 认定笔真的过去了，"
                         "一步到位。真实移动每帧只有 8~20 px，不会误判")
    ap.add_argument("--hover-jump-confirm", type=int, default=6,
                    help="要连续这么多帧都落在新位置附近才认。同一份 297 s 实录"
                         "回放（悬停帧 11051）：3 帧时仍残留 32 次「跳了又回」，"
                         "6 帧降到 14 次，>50 px 的悬停位移从 335 帧降到 31 帧；"
                         "代价是瞬移式移动（>200 px/帧）晚 24 ms 到位，"
                         "而小幅移动走 EMA 不受影响")
    ap.add_argument("--denoise-slop", type=int, default=4,
                    help="小于此位移直接钉住（各轴独立），消掉静止悬停的来回抖")
    ap.add_argument("--denoise-snap", type=int, default=0,
                    help="单帧位移超过此值就一步到位、不做低通。默认 0（关）："
                         "同一批数据上 100 能把爬行帧从 714/15430 px 降到 272/1570 px，"
                         "但大步会变回瞬时闪跳——「大幅度抖动」正是最初的抱怨，"
                         "所以不默认开。觉得光标老是自己漂再打开试。")
    ap.add_argument("--denoise-min", type=int, default=250,
                    help="amp0 低于此值时驱动（pen_amp_min=260）这一帧没发坐标，"
                         "读到的是残留，保持上一位置不动。原来写 150，落在悬停"
                         "平台（≈196）的噪声带里，会同一段悬停时而丢帧时而不丢")
    ap.add_argument("--edge-min", type=int, default=140,
                    help="贴边放行的振幅下限（amp0）。笔压在阵列最外一条电极上"
                         "只有一半耦合，实测 188~236；纯悬停噪声上限实测 72~127，"
                         "所以 140 能把两者分开。低于 denoise_min 但高于本值时，"
                         "只要坐标连续就照收——那是能点到屏幕最上/最右几个像素的"
                         "唯一来源")
    ap.add_argument("--edge-hold-ms", type=int, default=150,
                    help="按下后在贴边带内「不许往回收」的时长（毫秒）。"
                         "实测同一个位置：悬停报 (1575,2483)、按下去报 "
                         "(1517,2487)，差 58 px —— 映射到屏幕是 131 px，正好把"
                         "点击从顶栏（0~32 px）推到下面的窗口里。接触时峰更窄、"
                         "被边缘截断得更狠，所以不能信接触坐标。0 = 关闭")
    ap.add_argument("--edge-jump", type=int, default=200,
                    help="贴边放行时允许的单帧位移上限（面板坐标，32×50 格）。"
                         "实测贴边帧位移不超过 120，取 200 留余量；超了说明那是"
                         "别的物体（掌/袖口）扫过边缘，不是笔")
    ap.add_argument("--edge-band", type=int, default=120,
                    help="贴边例外的判定带（面板坐标，宽 1600 高 2560）。"
                         "120 约等于 2.4 个电极节距：悬停报 1575、按下去报 1517，"
                         "两者都落在 1599-120 以内才能用「按下时别往回收」把点击"
                         "钉在用户看到的那个点上（60 的时候接触坐标掉在带外，"
                         "窗口形同虚设）。调大 = 更多中部帧也走贴边规则；"
                         "调小 = 边缘只剩最外一两列")
    ap.add_argument("--lift-freeze-ms", type=int, default=300,
                    help="抬笔后这段时间内不跟随弱信号坐标（毫秒）。实测抬笔"
                         "后的衰减尾巴 amp 2753→1845→1474→1040→778→532→386，"
                         "每一帧都还在报坐标，跟着走就是「点完光标自己跳走」。"
                         "0 = 关闭")
    ap.add_argument("--amp-fallback", action="store_true",
                    help="用面板振幅替代压力判接触（旧行为，轻点会丢，默认关）")
    ap.add_argument("--contact-amp", type=int, default=800,
                    help="--amp-fallback 时的振幅门限（悬停 ~340，书写 >1500）")
    ap.add_argument("--contact-hold", type=int, default=8,
                    help="连续多少帧振幅偏低才判抬笔（8 帧 ≈ 64 ms @125 Hz；"
                         "原来 3 帧是按 50 Hz 节拍定的，主循环提速后要等比放大，"
                         "否则抬笔抖动会把笔迹切断）")
    ap.add_argument("--pressure-floor", type=int, default=250,
                    help="幅度先判到接触、BLE 压力未到时给的初值")
    ap.add_argument("--smooth", type=float, default=0.06,
                    help="压力平滑时间常数（秒），0=不平滑")
    ap.add_argument("--trace", default=None,
                    help="把每包压力与单调时钟写到该文件，用于量延迟")
    ap.add_argument("--touch-trace", default=None,
                    help="手指侧 trace：每帧触点数量/面积/压制状态 + 每秒"
                         "驱动的判掌计数器增量。笔的 trace 只在 BLE 压力包"
                         "到达时写，笔没连时「手触不好」一条记录都不留，"
                         "所以必须另开这一路")
    ap.add_argument("--timeout", type=int, default=400,
                    help="多久没收到笔报文就判抬笔（毫秒）。实测报文间隔"
                         "中位 14.8 ms、约 68 Hz，但偶发 200~270 ms 的空档"
                         "（10 次/78 秒），所以留 400 ms 余量")
    ap.add_argument("--pen-idle-ms", type=int, default=400,
                    help="面板多久没有 SYN 就认定笔已离开、强制抬起 BTN_TOOL_PEN"
                         "（毫秒）。悬停时驱动 130 Hz 连续出帧，静默 400 ms 已经"
                         "是 52 帧的真空档，只可能是笔走了。这是「手触偶发全死」"
                         "的兜底：驱动的 release 只看 amp0<pen_amp_min 连续 3 帧，"
                         "边缘抬笔时 amp0 本来就在 188~236，于是 release 变成"
                         "「笔工具抬起」而不是「笔离开」，加上桥侧吞掉 release，"
                         "pen 永远为 True → 触摸屏被永久压制")
    ap.add_argument("--pen-gone-amp", type=int, default=140,
                    help="amp0 低于此值就认为「面板上根本没有笔」（噪声区实测 "
                         "72~127）。配合 --pen-idle-ms 判定笔工具该抬起了。"
                         "注意真实接触是 1513~2886、边缘按下 188~236、静止悬停"
                         "约 196，都在 140 以上，所以笔画进行中不会误触发")
    ap.add_argument("--max-pressure", type=int, default=4095)
    ap.add_argument("--holdoff", type=int, default=150, help="抬笔后继续压制的毫秒数")
    ap.add_argument("--no-hover-suppress", action="store_true",
                    help="笔只在压着时压制触摸屏（默认连悬浮也压制，"
                    "与鸿蒙 StylusAFT 一致，避免点击落到触摸链路的粗坐标上）")
    ap.add_argument("--hover-suppress-ms", type=int, default=3000,
                    help="悬浮压制的最长静置时间（毫秒）。笔在这段时间内动过"
                    "就继续压制；超过就放行手指 —— 笔搁在屏上不动时若还压制，"
                    "手触会被永久压死。0 = 不限时（旧行为）")
    ap.add_argument("--palm-major", type=int, default=0,
                    help="MT_TOUCH_MAJOR 超过此值当掌垫丢掉，0=关")
    ap.add_argument("--new-touch-gate", type=int, default=3,
                    help="一轮触摸里，第一根手指之后出现的触点要活过这么多帧"
                    "才放行（默认 3 ≈ 24 ms）。挡的是 AFE 凭空多出来的 1~5 帧"
                    "假触点 —— 它们面积压力都像真手指，被当成第二根注入后，"
                    "键盘上就是「点一个键出两个字符」。0 = 关（旧行为）")
    ap.add_argument("--echo-gate", type=int, default=24,
                    help="「抬起回声」判据的距离（面板像素）。真手指抬起后 12 帧"
                    "（≈100 ms）内，若在同一位置这么多像素以内冒出一个自身很弱"
                    "（maj<=12 且 prs<=80）的新触点，判为幽灵直接丢 —— 这条连"
                    "「第一根」也挡，因为人不可能抬手指后 8 ms 又按下去。"
                    "真实轻点下一帧面积就长起来，不受影响。0 = 关")
    ap.add_argument("--no-touch", action="store_true", help="不接管触摸（只做笔）")
    ap.add_argument("--eraser", action="store_true",
                    help="笔身轻点切换橡皮（监听笔的键盘节点上的 KEY_F20）")
    ap.add_argument("--shortcuts", default="M-Pencil shortcuts",
                    help="笔的键盘节点名，配合 --eraser")
    args = ap.parse_args()

    pen = Pen(args)

    def _bye(_s, _f):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _bye)
    signal.signal(signal.SIGINT, _bye)
    try:
        pen.run()
    except SystemExit:
        pass


if __name__ == "__main__":
    main()
