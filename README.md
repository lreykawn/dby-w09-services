# dby-w09-services

```
Copyright (C) 2026 The dby-w09 Project
SPDX-License-Identifier: GPL-2.0-only
```

![deploy](https://img.shields.io/badge/deploy-self--extract-3fb950?style=flat-square)
![rootfs](https://img.shields.io/badge/rootfs-Ubuntu_24.04-e95420?style=flat-square)
![license](https://img.shields.io/badge/license-GPL--2.0--only-blue?style=flat-square)

华为 MatePad 11（`DBY-W09`，SM8250）运行 Linux 时，SD 卡系统内属于本项目的部分：systemd 单元、收敛式修复与自检、手写笔桥、生产内核配置，以及一个可打包为单文件自解压包的部署器。

内核补丁在 `dby-w09-kernel`，路径登记在 `dby-w09-port`。本仓库是在设备上实际运行的单元与脚本。

## 目录

- [固件加载时序](#固件加载时序)
- [组成](#组成)
- [三条命令](#三条命令)
- [启动顺序](#启动顺序)
- [打包与部署](#打包与部署)
- [手写笔](#手写笔)
- [内核配置](#内核配置)
- [工具](#工具)
- [排障](#排障)
- [许可](#许可)
- [归属与致谢](#归属与致谢)
- [相关项目](#相关项目)

## 固件加载时序

rootfs 位于 SD 卡，约 7 秒后才可见；需要固件的子系统在 1 秒内开始 probe。

```
adsp / slpi   remoteproc   → qcom/sm8250/huawei/dby-w09/*.mdt    -2 (ENOENT)
ath11k_pci                 → ath11k/QCA6390/hw2.0/amss.bin       -2
hci_uart_qca               → qca/htbtfw20.tlv, qca/htnv20.bin     -2
aa00000.video-codec        → qcom/dby-w09/venus.mdt              -2
```

内核在 `request_firmware` 失败后不会重试。此时卡已挂载、系统已启动，但没有声音、WiFi、蓝牙与视频硬解，日志中只有一条 `deferred probe pending (reason unknown)`。

本仓库的处理方式是在 `local-fs.target` 之后按依赖顺序重新启动这些子系统。顺序是硬性约束：QCA6390 同时提供 WiFi 与蓝牙，WiFi 必须先完成初始化。

## 组成

| 路径 | 内容 | 规模 |
|:--|:--|:--|
| `units/` | systemd 单元及其调用的脚本 | 47 个文件（16 service / 3 timer / 19 脚本 / 9 辅助：wrapper、DBus 配置、C 源） |
| `pen/` | 手写笔桥，发布版 | 1 个脚本 2,206 行 + 单元 |
| `pen-bridge/` | 手写笔开发工具：配对、抓包、HPP 探测、回放 | 24 个文件 |
| `tools/` | 装机、固件提取、打包、摄像头与噪声取证 | 10 个脚本 |
| `config/dby-w09.config` | 生产内核配置 | 12,192 行，3,570 项 `=y` |

## 三条命令

`dby-setup` 部署，`dby-repair` 修复，`dby-selfcheck` 只读检查。安装完成后执行：

```bash
sudo dby-setup                  # 装文件 → 启用服务 → 收敛修复 → 自检
sudo dby-setup --dry-run        # 只报告将要修改的内容
sudo dby-setup --no-sound       # 自检不打开功放
sudo dby-setup --undo 20261130-221512 # 整体退回某次改动前的备份
```

`dby-setup` 遵循三条原则：幂等，内容相同的文件不重写，第二次执行应输出「0 项改动」；可回退，覆盖前保存至 `/var/lib/dby/backup/<时间戳>/`，时间戳格式为 `YYYYMMDD-HHMMSS`，保留原路径结构；不假设结果，安装结束后执行一次自检并输出实际状态。

```bash
sudo dby-repair                 # 将已知会失效的组件收敛回可用状态
sudo dby-repair --dry-run       # 只报告
sudo dby-repair --list          # 列出阶段
sudo dby-repair --only audio    # 仅修复指定阶段，逗号分隔
```

`selfcheck` 只读，报告当前状态；`repair` 修改系统，将状态收敛回正常。`repair` 采用收敛方式：每个阶段先判断目标状态，已达成则跳过，因此在状态正常的设备上执行应全部为 SKIP。阶段顺序即依赖顺序：

```
proc → pci → bt → audio → cam → pen → sensor → perf → ui → time → misc → linux
```

ADSP 未启动则声卡不存在，声卡不存在则路由无法设置；ath11k 完成前操作蓝牙会使 combo 芯片进入异常状态。

```bash
dby-selfcheck                    # 只读
dby-selfcheck --full             # 实际录制 1 秒、抓取一帧、写一次闪光灯寄存器
dby-selfcheck --full --sound     # 同时打开播放流（写静音数据，功放通电）
```

默认路径只读，不修改状态，可随时执行。会占用设备的验证放在 `--full` 中。节点存在不代表功能正常：声卡已注册仍可能在打开流时返回 `-EINVAL`，subdev 全部绑定仍可能无法取帧。会发声的检查必须显式授权。

## 启动顺序

| 单元 | 时机 | 内容 |
|:--|:--|:--|
| `dby-late-bringup.service` | `local-fs.target` 之后 | 按顺序重启 ADSP、DPCM 路由、SLPI、ath11k、蓝牙、Venus |
| `dby-boot-marker.service` | 启动稳定后 | 将当前内核镜像标记为 good，作为 A/B 回滚判据 |
| `dby-selfcheck.timer` | `OnBootSec=60` | 启动 60 秒后执行自检。间隔取 60 是因为 ath11k 链路训练、蓝牙初始化、手写笔重连均在此之后稳定，过早判定会将初始化中误报为 FAIL |
| `dby-repair.timer` | 周期 | 收敛式修复 |
| `dby-watchdog.timer` | 周期 | 只记录新出现的失败，不重复输出 |
| `dby-suspend-probe` | `systemd-suspend` 的 `ExecStartPre` | 休眠前检查 |

单元编写约定：

- 单元内不使用静默 `exit 0`。要么通过 `ConditionPathExists=` 明确跳过，要么以非零状态退出并记录日志。服务 active 但功能不可用的情况多数来自静默成功。
- 不在 `dby-late-bringup` 中 stop 或 restart `bluetooth.service`。该单元 `Before=bluetooth.target`，而 `bluetooth.service` 属于该 target，服务内部等待其启停会形成循环，导致 systemd 死锁、整机挂起。在 `bluetoothd` 运行期间执行 rebind 同样可在数秒内返回。
- 修改第三方提供的文件时只使用 drop-in 或 wrapper，不直接编辑文件。发行版包升级时不会冲突，`dpkg -V` 保持干净。

## 打包与部署

```bash
./tools/mk-bundle.sh --refresh --host root@192.168.1.50   # 先从设备抓取定制层
./tools/mk-bundle.sh                                     # 生成 dist/dby-setup.run
scp dist/dby-setup.run root@192.168.1.50:/root/ && ssh root@192.168.1.50 'sh /root/dby-setup.run'
```

产物是自解压 shell 脚本：脚本本体、`__DBY_PAYLOAD_BELOW__` 标记与一段 `tar.gz`。设备上执行时按字节偏移切出载荷，解压到临时目录，再以 `--bundle` 参数递归调用自身。目标机不需要网络、git 或 Python。

以下两点需要注意：

- `units/` 是权威来源，会覆盖从设备抓回的快照。否则新编写的单元（例如 `dby-repair.timer`）无法进入包内，因为快照来自设备，而设备上尚未安装该单元。
- 单元模板包含 `@DESKTOP_USER@` 与 `@DESKTOP_UID@` 占位符，安装时替换。从设备抓回的是已渲染的单元，包含具体用户名，必须以 `units/` 下带占位符的版本为准，否则包在其他设备上安装时会写入固定用户名。

## 手写笔

M-Pencil 在 Linux 上有两条独立链路：

| 链路 | 来源 | 提供数据 |
|:--|:--|:--|
| 面板扫描 | `novatek-n9z` 驱动 → `Novatek N9Z Stylus` | 悬浮坐标、`BTN_TOOL_PEN` |
| BLE HID | 手写笔主动上报的 report `0x55`（17 字节） | 四路 16 位压力，偏移 3 / 5 / 7 / 9 |

BlueZ 5.72 的 HOG 在读取手写笔 CCC 描述符时返回 `Read Not Permitted`，无法创建 `hidraw` 节点。手写笔本身持续上报 `0x55` 通知，不需要 CCC 订阅。因此 `matepad-pen` 直接从 HCI monitor 通道提取 ATT 通知，无需为 BlueZ 打补丁。代价是桥需要 root 权限（raw HCI 通道、EVIOCGRAB、`/dev/uinput`），且报告边界须自行计算，使用 `dd` 按固定 `bs` 读取会将相邻 report 拼接，导致 report ID 错位。

两条链路合并为一个虚拟平板设备，同时执行掌拒：笔尖接触期间（含抬笔 holdoff）丢弃手指事件，并将该期间已按下的触点标记为 blocked，直至其抬起。否则笔离开面板时手掌会被识别为一次点击。

```bash
matepad-pen [-v] [--tip 25] [--holdoff 150] [--no-touch] [--palm-major 0]
```

手写笔默认不会主动连接。HarmonyOS 将已配对的 HID 设备写入控制器白名单，设备出现即发起连接；BlueZ 只重连 A2DP / HFP 一类 profile（`plugins/policy.c`，由 `ReconnectUUIDs` 控制），HID 不在其中。手写笔广播时也不带 LE discoverable 标志，桌面「添加设备」不会列出。因此 `matepad-pen-pair` 按地址与名称配对，不依赖用户操作。此外需将 HarmonyOS 已协商的 LTK 交给 BlueZ（`units/matepad-bt-import`）。缺少 LTK 时表现为可悬停但无法点击，因为手写笔要求加密而本机无对应密钥。

## 内核配置

`config/dby-w09.config` 是生产用 `defconfig`，`CONFIG_LOCALVERSION="-dby-w09"`。

该设备为单一 FIT 内建镜像，没有 `/lib/modules` 与模块树。设为 `=m` 的驱动不会被 `make Image` 编译，也不会出现在设备上，依赖它的 consumer 持续返回 `-EPROBE_DEFER`。已遇到三次该问题：`TYPEC_QCOM_PMIC`、`RFKILL`、`PCI_PWRCTRL_PWRSEQ`。`tools/dby-config-fix.sh` 在出包前将应为 `=y` 的项改为 `=y`。

## 工具

| 脚本 | 用途 |
|:--|:--|
| `tools/dby-bootstrap.sh` | 从本机 OEM 分区提取 adsp / slpi / venus / a650_zap 固件至 `/lib/firmware`。这些固件随设备个体提供，不可随镜像分发 |
| `tools/dby-config-fix.sh` | 内核配置收敛，`=m` 改为 `=y` |
| `tools/dby-chroot.sh` | 在已 root 的 HarmonyOS 上 chroot 进入 Linux。不更换内核，使用 Android 内核的 VFS，`/data` 的 FBE 由其自行解密 |
| `tools/mk-bundle.sh` | 生成自解压包 |
| `tools/cam-check.sh` | 摄像头四层定位：内核绑定、media 拓扑、sensor 出流、用户态取帧 |
| `tools/raw2png.py` | RAW10 转 PNG，含最小软件 ISP（CAMSS 仅提供 VDI 直通） |
| `tools/analyze-noise.py` | 以二阶差分的 MAD 估计通道噪声 σ，对比各组信噪比 |
| `tools/dby-ctx.py` | 读取 fscrypt 上下文：mode、flags、描述符、nonce |
| `tools/pen-grab.sh`、`pen-wait-pair.sh` | 捕获仅在唤醒后短暂广播的手写笔并立即配对 |

`pen-bridge/` 为完整的取证工具集：`pen-rawcap.py`（保留 report 边界的原始抓包）、`pen-hpp.py`（按 HPP 流程发送匹配码）、`probe-att.py`、`pen-rec.py` 与 `summarize-evdev.py`（录制与统计）、`pair-*.sh`（多个配对路径实现，保留原因是不同 BlueZ 版本行为不同）。

## 排障

现象与判据的完整对照表位于 `dby-w09-port` 的 `docs/TROUBLESHOOTING.md`，按功能编号索引。

先执行以下三条命令：

```bash
systemctl --failed                       # 实际失败的单元
journalctl -b -u dby-late-bringup        # 固件重启是否完成
dby-selfcheck --full                     # 功能层是否可用
```

## 许可

本仓库按 GPL-2.0-only 发布，全文见 [`LICENSE`](LICENSE)。`BSD-3-Clause-Clear.txt` 对应内核补丁 `0006` 涉及的 `ath11k` 文件，本仓库不包含该文件，仅保留许可文本。

> [!NOTE]
> `NOTICE` 当前正文复制自内核仓库，内容为 `0001`–`0015` 与板级 dts，与本仓库内容不一致。

以下内容不在本仓库：厂商固件、触摸固件、HarmonyOS `/data` 主密钥、SSH 主机密钥、账号密码、每台设备唯一的标定数据。这些内容或者不允许再分发，或者只能在设备本地生成。

## 归属与致谢

| 内容 | 来源 | 处理方式 |
|:--|:--|:--|
| U-Boot 与用户态方案 | [youzjuzi/dby-w09-linux](https://github.com/youzjuzi/dby-w09-linux) | 作为起点，后续独立修改 |
| 平板模式接口 | [CoWave-Fall/linux-on-arm-matepad11](https://github.com/CoWave-Fall/linux-on-arm-matepad11) | 参考接口定义 |
| 手写笔 HPP 流程 | [CoWave-Fall/linux-on-arm-matepad11](https://github.com/CoWave-Fall/linux-on-arm-matepad11) | 参考流程，代码重写 |

本项目与华为、HarmonyOS、MatePad、Qualcomm 无隶属关系，名称与商标归各自所有者。

## 相关项目

| 仓库 | 关系 |
|:--|:--|
| `dby-w09-kernel` | 42 个内核补丁，本仓库的 `dby-rproc-start`、`dby-pci-rebind` 重启它们创建的设备 |
| `dby-w09-port` | 登记册，本仓库每个单元与路径在其中有编号、状态与 verify |
| `snowpath` | HarmonyOS 侧安装器。其写入的账号载荷由 rootfs 侧的 `dby-firstboot` 读取并清零，该组件不在本仓库 |
