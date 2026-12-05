# MSM8916-Linux-Actions

给 **高通 msm8916（OpenStick 系列 4G 棒子）** 构建 **Debian / Ubuntu 服务器版**镜像。

> **这不是 Armbian。** 产物是从 Debian / Ubuntu 官方源 bootstrap 出来的定制系统，
> 里面**没有任何 `armbian-*` 包**（没有 `armbian-config`、没有 BSP、没有 `armbianEnv.txt`）。
> 仓库名里的 "Armbian" 是历史遗留，已改为 `Linux`。和
> [ophub/amlogic-s9xxx-armbian](https://github.com/ophub/amlogic-s9xxx-armbian)
> 那类项目不同 —— 它们是在 Armbian 官方系统上换内核（保留了 Armbian 的完整性），
> 而我们是从零构建。原因见下方「为什么不是 Armbian」。

和同作者的 [MSM8916-ImmortalWrt-Actions](https://github.com/Ninethree093/ImmortalWrt-MSM8916-Actions) 是两条并行的线：

| | ImmortalWrt | 本仓库 |
| --- | --- | --- |
| 用户态 | OpenWrt（路由固件） | Debian / Ubuntu（通用 Linux 服务器） |
| 内核 | immortalwrt 源码 + target 补丁 | **纯 mainline**（kernel.org）+ 自维护设备树 |
| 产物 | squashfs 固件 + kmod 增量包 | ext4 根分区镜像，fastboot 直接刷 |

**刷完就能用的东西**（都在 jz02v10 上实测过，细节见「[当前状态](#当前状态)」）：

- 插 USB 出现网卡，`ssh root@192.168.100.1` 直接进；网络配坏了还有 USB 串口兜底
- **USB 主机模式**：接 USB 网卡当有线网关，实测 100 Mbps 链路
- **WiFi 热点** `MSM8916-Ninethree`，ping 网关 6 ms，客户端能正常上网（NAT 已配）
- **Docker 26.1.5** + 三个国内镜像加速，`docker pull` 不再卡
- **Cockpit**（90，中文应用 / 文件搜索 / 端口 / Docker / 温度 / 网络唤醒 六页）+ **DPanel**（8807，中文容器面板）
- 软件源走华为云，实测比默认源快 26 倍，且补上了 `trixie-security`
- 4G 待验证：镜像里带了 ModemManager / rmtfs / libqmi，但本机 aboot 屏蔽了 modem

## 目标发行版

只跟**当前稳定版**，不追 testing/开发版：

| 发行版 | suite | 说明 |
| --- | --- | --- |
| Debian 13 | `trixie` | 当前 stable，自带内核同为 6.12 LTS |
| Ubuntu 26.04.1 LTS | `resolute` | Resolute Raccoon，2026-04-23 发布 |

加新版本只需在 `config/distros.conf` 加一行——workflow 的下拉和矩阵都从这张表读。

## 与 ophub/amlogic-s9xxx-armbian 的关系

借鉴了它的**构建模型**，没有抄代码：

| ophub 的做法 | 本仓库对应 |
| --- | --- |
| 内核外置成独立产物，按家族复用 | 内核与机型、发行版都无关（同一个 `Image.gz`），只编一次，所有镜像共用 |
| 一份基线 + 派生 N 个变体 | 通用 rootfs 只做一次；机型差异只是 `extlinux.conf` 里 `DEVICETREE` 一行 |
| `model_database.conf` 数据驱动设备表 | `config/devices.conf` / `config/distros.conf` |
| 分层文件覆盖 | `scripts/overlay/{common,distro/<suite>,device/<board>}` |

**没照搬的**：它的 `rebuild` 是「解包 Armbian 镜像 → 换内核/u-boot → 封回去」，依赖 Armbian 的
「MBR + BOOTFS(FAT) + ROOTFS(ext4)」布局。msm8916 这边是 `lk2nd` + 单个 ext4 根分区，
布局不同，所以从 rootfs 直接造镜像；另外 Armbian 官方没有 msm8916 板级支持，
「重构现成镜像」的前提本身不成立。

## 命名约定

发行版在**每一层命名里都能区分**，不会出现"下了个镜像不知道是哪个系统"：

| 层 | Debian | Ubuntu |
| --- | --- | --- |
| Release tag | `MSM8916-Debian13-37` | `MSM8916-Ubuntu2604-37` |
| Release 标题 | `MSM8916 Debian 13 (trixie) · Ninethree 构建 #37` | `MSM8916 Ubuntu 26.04.1 LTS · ...` |
| 根文件系统 | `rootfs-msm8916-debian-trixie-jz02v10.img.zst` | `rootfs-msm8916-ubuntu-resolute-jz02v10.img.zst` |
| 内核镜像 | `boot-msm8916-debian-trixie-jz02v10.img` | `boot-msm8916-ubuntu-resolute-jz02v10.img` |
| 说明文件 | `msm8916-debian-trixie-jz02v10.INFO.txt` | `msm8916-ubuntu-resolute-jz02v10.INFO.txt` |
| Actions 任务名 | `debian-trixie / jz02v10` | `ubuntu-resolute / jz02v10` |

同一次运行里选 `both` 时，tag 会拼成 `MSM8916-Debian13-Ubuntu2604-37`，标题同理。

**构建逻辑只有一份**（`build-image.yml`，同时支持 `workflow_dispatch` 和
`workflow_call`）。一条流水线里除 `mmdebstrap` 的 suite 和源之外没有别的差异，
写两份必然漂移。

Actions 页面上是两个入口，点哪个就构建哪个发行版：

| 入口 | 文件 | 用途 |
| --- | --- | --- |
| `Build_MSM8916_Debian` | `build-debian.yml` | Debian 入口，固定 `distro=debian` |
| `Build_MSM8916_Ubuntu` | `build-ubuntu.yml` | Ubuntu 入口，固定 `distro=ubuntu` |
| （内部，不可直接运行） | `build-image.yml` | 真正的构建逻辑，只被上面两个以 `workflow_call` 调用 |

两个入口是**对称**的，输入完全一样（机型 / 内核系列 / 是否发布）。
想同时出两个发行版的镜像，就分别点两次——它们是两条独立的运行，会并行跑。

> ⚠️ **Ubuntu 分支尚未实机验证。** 配置行（`ubuntu | resolute | Ubuntu2604`）
> 和构建路径都已就绪，但还没在设备上跑过：`mmdebstrap` 的 Ubuntu 变体参数、
> `network-manager` 在 Ubuntu 下的包名差异、以及 Ubuntu 26.04 的
> `systemd` / `wpasupplicant` 版本行为都还没验证。第一次构建如果有问题，
> 大概率出在 `build-rootfs.sh` 里 `case "$DISTRO" in ubuntu)` 那一支。

> 内核是**跨发行版复用**的：同一份 `Image.gz` 同时喂给 Debian 和 Ubuntu，
> 所以内核不带发行版标识，只有 boot.img（含该发行版的 cmdline/根分区 UUID）带。

## 设备支持

13 个机型对应 **8 份设备树**（UFI001C 系列几个型号共用），完整列表见 `config/devices.conf`。
设备树放在 `dts/` 由本仓库单独维护。

和 mainline 6.12 的实际差异：

| 情况 | 文件 |
| --- | --- |
| 上游已有，直接覆盖 | `msm8916-thwc-ufi001c.dts`、`msm8916-yiming-uz801v3.dts` |
| 上游没有，本仓库自带 | jz02v10、ufi001b、gexing-sp970、ufi-mf32、ufi-mf601、xinxun-wf2，以及 `sp970.dtsi`、`mifi.dtsi` |

两条必须遵守的约束：

1. **不要覆盖上游也会 include 的 dtsi**。`msm8916-ufi.dtsi` 是上游 `msm8916-thwc-uf896.dts` 等设备共用的，
   直接覆盖会把它带坏。本仓库的版本改名为 `msm8916-ufi-openstick.dtsi`，与上游彻底分开。
2. **上游 `msm8916.dtsi` 引用了两个它自己没定义的标签**（`blsp_uart2_console_default` / `_sleep`，
   UART2 控制台引脚），主线把这段留给板级设备树。immortalwrt 的做法是改内核文件，
   本仓库不改内核，改为在 `dts/msm8916-openstick-console.dtsi` 里补一份定义。

## 工作流

`Build_MSM8916_Armbian.yml`，四个 job：

```
setup   读配置表算矩阵
  ↓
kernel  编 mainline 内核（Image.gz + 8 份 dtb + 模块），上传 artifact
  ↓
image   按 发行版 × 机型 并行：bootstrap rootfs → 装内核 → 铺 overlay → 造 ext4 镜像
  ↓
publish 全部成功才发版（残次品比没有更糟），每个镜像配 .sha256 和 .INFO.txt
```

参数：`distro`（debian / ubuntu / both）、`device`（13 个机型或 all）、`kver_major`（默认 6.12）。

## 刷机

```sh
# 1) 引导器只需刷一次
fastboot flash boot lk2nd.img

# 2) 刷根分区
zstd -d msm8916-debian-trixie-jz02v10.img.zst
fastboot flash rootfs msm8916-debian-trixie-jz02v10.img

# 3) 重启后约 30 秒，电脑上出现新网卡
ssh root@192.168.100.1      # root / 12345678，或 user / 12345678（有 sudo）
```

`root=` 用的是**文件系统 UUID**，不是 `/dev/mmcblk0pN`——各机型的 GPT 分区号并不统一，
硬编码分区号会把镜像绑死在某一份 GPT 上。

## 网络与标识

USB 网卡由 **NetworkManager** 的 `method=shared` 接管（`usb.nmconnection`）：
设备侧 192.168.100.1/24，NM 自己起 DHCP 和 NAT。这与社区那份能用的 Debian13
镜像做法一致，比手配 IP + 单独跑 dnsmasq 少一个服务、少一个失败点。

USB gadget 只挂 **RNDIS + ACM**：RNDIS 让宿主看到 usb0，ACM 留一个串口当控制台救急。

镜像里带构建者署名：

| 位置 | 内容 |
| --- | --- |
| `/etc/issue`、`/etc/motd` | 登录时显示「MSM8916 Armbian · Ninethree 构建」 |
| `/etc/os-release` | `BUILD_BY="Ninethree"`、`IMAGE_ID`、`IMAGE_VERSION` |
| USB 设备描述符 | manufacturer = `Ninethree` |
| Release 标题与 `INFO.txt` | 均标注入构建者 |

## USB 主机模式与有线网卡

设备可以当 **USB 主机**，插 USB 有线网卡上网。

**控制器**：msm8916 用的是 chipidea（`compatible = "qcom,ci-hdrc"`），
内核已内建 `USB_CHIPIDEA_HOST` / `USB_OTG`，无需额外配置。

**支持的网卡芯片**（全部编成内建，与社区那份 Debian13 一致）：

| 芯片 | 驱动 | 说明 |
| --- | --- | --- |
| RTL8152 / 8153 系列（含 **RTL8152B**） | `USB_RTL8152=y` | 最常用，百兆/千兆 |
| CoreChip **SR9900A** | `USB_NET_CDCETHER` / `USB_RTL8152` | 见下 |
| CoreChip SR9700 / SR9800 | `USB_NET_SR9700` / `SR9800` | 同厂前代 |
| ASIX AX8817x / AX88179 | `USB_NET_AX8817X` / `AX88179_178A` | 百兆/千兆 |
| SMSC 75xx / 95xx | `USB_NET_SMSC75XX` / `SMSC95XX` | 常见板载方案 |

关于 SR9900A：**主线没有 `USB_NET_SR9900` 这个驱动**。它实际是靠 CDC-ECM
或 SR9700/SR9800 认到的，所以上面那组必须全开。另外本仓库自带一个上游已接受的
补丁（`patches/0001-r8152-add-sr9900.patch`），把 `0x0fe6:0x9900` 加进 r8152
的 ID 表，让 r8152 也能直接驱动它——升到含该补丁的内核后可以删掉。

构建时会断言这个 ID 确实进了 `r8152.c`，补丁因上下文变化打不上会直接报错，
不会出现「编译通过但插上认不到卡」这种查不出来的情况。

> **单口限制**：这些棒子只有一个 USB 口，**主机模式和设备模式互斥**。
> 当设备（RNDIS，192.168.100.1）时不能同时插网卡；要当主机插网卡，
> 需要用 ID 脚接地的 OTG 线/转接，此时管理通道就变成那块网卡了。
> 另外主机模式下 VBUS 供电有限，大功率网卡建议用带供电的 HUB。

### 切换主机 / 设备模式

刷完机默认是**设备模式**（RNDIS，192.168.100.1），不会自动变主机。

```sh
usb-mode              # 看当前状态
usb-mode host         # 切主机，可插 USB 网卡；并记住，重启后仍是主机
usb-mode device       # 切回设备模式（默认）
usb-mode host --temp  # 只切这一次，重启后回到记住的值
```

原理：chipidea 在设备树声明 `usb-role-switch` 后会暴露一个 `role` 文件，
`usb-mode` 往里面写 `host` / `device`。路径按 glob 查找，不写死控制器名。

**实测结论（jz02v10 + USB 网卡）**：切到主机模式后插 USB 网卡，能从路由器
DHCP 到地址（实测 `192.168.10.44`），`ping` 1–2ms，22 / 90 / 3000 / 7991 均可访问。
也就是这颗 PHY 的 VBUS 供电确实支持主机模式。

三个注意点：

- **切过去就没有 USB 串口和 USB 网卡了**（gadget 被解绑）。动手前先确认
  WiFi 热点能 SSH：`ssh root@192.168.101.1`
- **第一次务必用 `--temp`**：`usb-mode host --temp` 只本次生效、不写
  `/etc/usb-mode`。万一切过去连不上，断电重启就回到设备模式，不会把自己锁死
- **供电有限**：棒子从电脑 USB 口取电（约 500mA）。U 盘、USB 网卡没问题，
  机械硬盘这类要接带外部供电的 Hub

切换会持久化到 `/etc/usb-mode`，开机由 `usb-mode.service` 应用，
且排在 `usb-gadget.service` 之前——主机模式下不会再去创建 gadget。

> 设备树里原本没有 `usb-role-switch`，就没有 `role` 文件，`echo host` 也无从下手。
> 参照那份能用的 Debian13 的 dtb 里有这一行，已给 `ufi-openstick.dtsi` 和
> `mifi.dtsi` 补上。

## WiFi 热点

开机自动起热点，不依赖 USB：

| 项 | 值 |
| --- | --- |
| SSID | `MSM8916-Ninethree` |
| 密码 | `12345678` |
| 设备地址 | 192.168.101.1（与 USB 的 192.168.100.1 分开） |

实现方式是 **hostapd 起 AP**（不走 NetworkManager，原因见下）。
`wifi-ap.service` → `wifi-ap-setup` 直接调 `hostapd`，再配 dnsmasq 发地址；
hostapd 起不来时自动退回 wpa_supplicant 的 `ap.conf`（能用但延迟差，见
[WiFi 热点的实测性能与调优](#wifi-热点的实测性能与调优)）。

为什么绕开 NetworkManager：实机验证过它的 AP 模式在 wcn36xx 上每次都
`supplicant-timeout`。而 wpa_supplicant 能起、但暴露不了 DTIM / HT 参数，
所以最终换成 hostapd。

改 SSID / 密码：编辑 `/etc/hostapd/wlan-ap.conf` 后 `systemctl restart wifi-ap`。

想改成连路由器：`wifi-mode client`，之后用 `nmtui` 选网络（这个命令会把
wlan0 还给 NetworkManager）。

**固件**：WCN3620 需要 Qualcomm 的二进制固件（`wcnss.*`），仓库里 `firmware/wcnss/`
带了一份，来源和替换方法见该目录下的 README。其中
`WCNSS_qcom_wlan_nv.bin` 是**每台设备专属的校准数据**，通用样本能开机但射频指标
未必最优，建议用自己的 `persist` 分区里那份替换。

驱动链：`qcom_wcnss_pil` → `qcom_wcnss_ctrl` → `wcn36xx`，
由 `/etc/modules-load.d/wcnss.conf` 按序加载（顺序不能乱，否则 `EPROBE_DEFER`）。

## USB 串口登录

USB gadget 带 ACM 功能，插到电脑上会出现一个 COM 口（Linux 上是 `/dev/ttyACM0`），
`getty@ttyGS0` 已启用——**这是一条完全不依赖网络的登录通道**，网络配坏时靠它救。
波特率随意（ACM 不需要波特率）。

## Windows 上 RNDIS 要手动装一次驱动

**Windows 不会自动给 USB gadget 的 RNDIS 装驱动**，设备管理器里会显示带感叹号的
「RNDIS」或「其他设备」（错误代码 28）。这不是固件的问题——社区那份能用的
Debian13 也一样，作者教程里的做法就是手动装一次：

```
右键该设备 → 更新驱动程序
→ 浏览我的电脑以查找驱动程序
→ 让我从计算机上的可用驱动程序列表中选取
→ 双击「网络适配器」→ 左侧厂商 Microsoft
→ 右侧「基于远程 NDIS 的 Internet 共享设备」
→ 下一步 → 提示不推荐，点「是」
```

装完拔插一次，网卡出现，DHCP 自动给 192.168.100.x。同一台电脑只需一次。

## 两个容易踩的 NetworkManager 坑

排查 usb0 拿不到 IP 时在实机上确认的，都已固化进镜像：

**① 配置文件属主必须是 root**，不只是权限 0600：

```
keyfile: load: "usb.nmconnection": failed to load connection:
        File owner (1001) is insecure
```

overlay 用 `cp -a` 拷入会把构建机的 uid 带进去，所以构建时统一
`chown -R root:root`。

**② NM 自带规则把所有 gadget 网卡标记为「不托管」**：

```
/usr/lib/udev/rules.d/85-nm-unmanaged.rules:
ENV{DEVTYPE}=="gadget", ENV{NM_UNMANAGED}="1"
```

结果是 usb0 即使 UP 也没有 IPv4，`nmcli device show usb0` 的 `GENERAL.REASON`
为 77（unmanaged via udev rule）。用 `90-nm-manage-gadget.rules`（序号必须
大于 85）清掉这个属性。

## 4G / 插卡

**镜像默认保留 4G 能力**：装了 `modemmanager`、`libqmi-utils`、`libmbim-utils`、`rmtfs`
并启用对应服务，内核侧 `QCOM_Q6V5_MSS` / `BAM_DMUX` / `RMNET` / `QRTR` / `WWAN`
本来就有。

用 4G 还差一步：**基带固件是每台设备专属的，不能打包**。需要从自己设备的
`modem` 分区（9008 全分区备份里的 `0.modem.fat`）取出 `image/` 下的文件，
放到 `/lib/firmware/`。参考固件作者的教程也是这个流程。

> 如果你的机器刷的是社区改版 aboot（屏蔽 modem 换内存，舍弃插卡），
> 那 4G 本来就用不了 —— 这是那个 aboot 的取舍，和本镜像无关。
> 本仓库作者自用机就是这种情况：`/dev/wwan*` 不存在、`remoteproc` 只有 WCNSS，
> 但 **WiFi 走的是另一个协处理器，完全不受影响**。

## 预装软件：fn-knock

镜像默认预装 [fn-knock](https://github.com/kci-lnk/fn-knock-turborepo) —— 自托管安全网关
（反向代理 + 认证 + WAF + DDNS + 内网穿透），Rust + Go + Vue，**运行时不需要 Node.js**，
数据用内置 SQLite。

| 项 | 值 |
| --- | --- |
| 管理面板 | `http://<设备IP>:7991`（首次访问设置管理密码） |
| 业务入口 | `7999` |
| 内部端口 | 7998 / 7997 / 7996（只监听 127.0.0.1） |
| 安装位置 | `/opt/fn-knock/<版本>`，`current` 软链指向它 |
| 数据 | `/var/lib/fn-knock` |
| 命令行 | `knock`（服务管理、端口配置、更新、日志） |

**为什么不跑官方 install.sh**：它要求 `/run/systemd/system` 存在、且从 `/dev/tty`
读菜单选项，CI 的 chroot 里两条都不满足。好在发布包里带齐了成品
（`bin/`、`config/fn-knock.env`、`systemd/fn-knock.service`、`release.json`），
构建时按官方安装后的最终布局铺一遍即可，等价于「装好但没启动」。

版本：构建时从 `cdn.fnknock.cn/linux/latest/arm64.env` 取最新版并校验 SHA256，
可用 `FN_KNOCK_VERSION` 固定版本、`WITH_FN_KNOCK=false` 跳过。

> ⚠️ **别把 7991 直接暴露到公网**（官方也这么警告）。远程管理请走 VPN，
> 或用 fn-knock 自己配带 HTTPS 和访问控制的反向代理。

## 预装软件：Docker

用 Debian 官方的 `docker.io`（引擎 + containerd + runc）和 `docker-compose-v2`
（提供 `docker compose`），开机自启。

```sh
docker --version
docker compose version
docker run --rm --memory 128m alpine uname -m   # 应该输出 aarch64
```

内核侧已确认齐备：命名空间全套、cgroup v2（含 MEMCG / CGROUP_BPF）、
`OVERLAY_FS`、`VETH`、`BRIDGE_NETFILTER`、`NF_NAT`、`SECCOMP`、`MACVLAN` / `IPVLAN`。

**日志限制**（`/etc/docker/daemon.json`）：默认的 `json-file` 日志会无限增长，
在 eMMC 上迟早撑爆磁盘，所以限制成单文件 10MB、最多 2 份 —— 每个容器封顶 20MB。

> ⚠️ **内存只有 464MB**。Docker 守护进程本身约占 50MB，跑容器请务必加
> `--memory` 限制，优先选 alpine 这类小镜像。真要跑多个服务，建议先上 zram
> （已默认启用，约 232MB）并观察 `free -m`。
>
> 镜像数据在 `/var/lib/docker`（eMMC 上）。每个镜像动辄几十到几百 MB，
> 留意 `docker system df`，必要时 `docker system prune`。

## 预装软件：Cockpit

轻量系统管理面板，**Debian 官方源**里的包，不用第三方脚本。

| 项 | 值 |
| --- | --- |
| 地址 | `https://<设备IP>:90`（自签证书，浏览器会提示，继续即可） |
| 登录 | 系统账号，即 `root` / `12345678` |
| 常驻内存 | 约 40–60 MB（对比 1Panel 的 ~150MB） |
| 启动方式 | socket 激活（`cockpit.socket`），不用时几乎不占资源 |

模块：

| 包 | 页面 | 中文 |
| --- | --- | --- |
| `cockpit-system` | 概览 / 服务 / 日志 / 终端 / 账户 | ✅ |
| `cockpit-networkmanager` | 网络（对接已有的 NetworkManager） | ✅ |
| `cockpit-storaged` | 磁盘、分区、挂载 | ✅ |
| **`cockpit-files`** | **文件浏览器**（上传/下载/在线编辑），来自 **trixie-backports** | ✅ |
| `cockpit-sosreport` | 生成诊断包（排障时把日志打包发出来） | ✅ |

侧栏另有六个自写页：

| 菜单项 | 作用 |
| --- | --- |
| **应用** | 预装服务的开关台：启动 / 停止 / 重启 / 打开 / 看日志，并列出每个应用的程序、配置、数据目录。数据源是 `svc json`，**往 `svc` 的表里加一行，这页自动多一个应用** |
| **文件搜索** | 全盘按文件名搜（`cockpit-files` 只能搜当前目录）。默认走 `plocate` 索引，可勾「实时扫描」走 `find` |
| **端口** | 所有监听端口与占用进程，标注是否仅本机、属于哪个容器。**只列不跳转** —— 同端口可能 http/https、面板可能挂在 `/ui`，猜的链接经常打不开 |
| **Docker** | Docker 守护进程的启动 / 停止 / 重启 + 状态与占用 |
| **温度** | CPU 0/1、CPU 2/3、GPU、4G、摄像头、PM8916 六路传感器，5 秒刷新，60/75°C 分级变色 |
| **网络唤醒** | 目标列表 + 一键发 WOL 魔术包，可增删目标（写 `/etc/wol/targets.conf`） |

六个都是自写的，各四个文件、纯前端零依赖零内存。页面和命令行是同一套逻辑
（应用页调 `svc`、温度页调 `temp`、搜索页调 `fsearch`、唤醒页调 `wol`），
页面出问题在终端能原样复现。

**为什么去掉了社区那个 Docker Manager**（`cockpit-dockermanager`）：
它只做容器管理、界面纯英文，而「把 Docker 停掉省内存」这个高频操作它反而
没有——在 464MB 的机器上，不用 Docker 时停掉能省下约 50MB 常驻。
容器管理交给 DPanel（中文）更合适。

想装回来的话：手动执行 `scripts/install-cockpit-dockermanager.sh`（脚本还留着）。

「端口」这个插件是自己写的（`usr/share/cockpit/ports/`，四个文件共 12KB，
纯前端零依赖），因为现成方案都不满足需求：

- Cockpit 官方**没有**端口视图（「服务」页只列 systemd 单元）
- 社区最接近的是 [portop](https://github.com/padovanl/portop)（315★，Go，
  同时有 TUI/Web/Cockpit 三种形态），但它**只展示不跳转**——JS 里
  `href` / `window.open` 出现 0 次，而且界面纯英文

自己写的好处是可以做成中文、按端口判断协议（443/8443/90 自动用 https）、
区分「0.0.0.0 监听」和「仅 127.0.0.1 监听」（后者不能从他机打开），
并把 `docker ps` 的端口映射关联成容器名。

**没装 45Drives 的 `cockpit-identities` / `cockpit-navigator`**：它们虽然进了
Debian 官方源，但**完全没有国际化**（仓库里没有 `po/` 目录，纯英文），
不符合本项目的中文要求。

**容器列表 / 日志 / 终端 / 文件管理**交给 DPanel（中文，见下一节）。
Cockpit 侧只留 Docker 的**启停**，因为「这台 464MB 的机器不用 Docker 时把它停掉」
是最高频的操作，为它单开一个中文页面值得。

**没装 `cockpit-podman`**：它管的是 Podman，会连带拉进第二个容器引擎。
本镜像用 Docker，两个引擎并存既费磁盘又费内存。

> 官方 Cockpit 确实**没有** Docker 模块（`cockpit-podman` 只管 Podman）。
> 社区这些年出现过几个，多数停更了（`Xantios/cockpit-docker` 停在 2023）。
> 唯一在维护的是 `chrisjbawden/cockpit-dockermanager`（230★），但纯英文、
> 且没有「停掉 Docker」这个动作用得多的功能。

## 预装软件：DPanel（中文 Docker 面板）

镜像里预置了 **DPanel Lite** 的 compose 模板和一条管理命令，但**镜像不预拉**——
首次启动要联网下载（约 80MB）。

```sh
dpanel            # 看状态 + 访问地址
dpanel up         # 拉镜像（如需要）并启动
dpanel logs       # 跟踪日志
dpanel update     # 拉新版并重建
dpanel down       # 停止
```

启动后访问 `http://<设备IP>:8807`，首次打开设置管理员账号。

**为什么选它**（对比见下）：

- **原生中文**（作者中文母语，文档/社区都是中文）比翻译版顺手
- **能管散装容器**，不只是 Compose 栈（Dockge 只能管栈）
- Go 写、月更（v1.11.3 / 2026-11-30）、4.2k star
- 用 **lite** 版本，不占 80/443，和 `fn-knock` 不冲突

**为什么镜像里不预拉镜像**：预拉等于把「2026 年 12 月的某个镜像」冻进固件，
两个月后就过期，还得重刷机才能升级。现在这样 `dpanel update` 就能升级。

> ⚠️ 面板挂了 `/var/run/docker.sock`，等于对宿主机有 root 权限。
> 密码要强，**不要**把 8807 暴露到公网。

### 容器管理有三种方式，按需选

| 方式 | 界面语言 | 能力 | 额外内存 |
| --- | --- | --- | --- |
| **`Cockpit` → Docker** | **中文** | Docker 守护进程启停 + 服务状态 + DPanel 开关 | ~0（前端页） |
| **`DPanel`** | **中文** | 容器 + 镜像 + 网络 + 卷 + Compose + 文件 | ~60MB |
| `docker` 命令行 | — | 全部 | 0 |

## 预装服务：`svc` 一键开关

镜像里预装了 12 个常用服务，但**默认全部不启动**——464MB 内存全开会爆，
所以约定是「装好、要用再开」。

**「开过就记住」**：`svc up` 在启动的同时 `systemctl enable`，所以断电重启后
它**仍然是启动状态**；`svc down` 会 `disable`。既不会每次重启都要手动拉一遍，
也不会因为装了一堆服务就把内存吃满 —— 状态完全由你自己的开关决定。

```sh
svc list              # 全部服务：状态 / 自启 / 端口 / 说明
svc up qbittorrent    # 启动 + 设为开机自启（简写 svc up qb 也行）
svc down qbittorrent  # 停止 + 取消自启
svc where dufs        # 程序 / 配置 / 数据 的实际路径
svc open filebrowser  # 只打印访问地址和初始账号
svc logs mihomo       # 跟日志
```

> 唯一例外：`typecho` 由 nginx（常开）+ php-fpm 两个单元组成，`svc up/down` 只动
> **php-fpm**，不会停 nginx（AriaNg 6801 还挂在上面）。
>
> 实现方式：给这 8 个单元补了 `[Install] WantedBy=multi-user.target`，
> 之前它们"刻意没有 `[Install]`"是为了物理上禁止自启 —— 现在改成由 `svc` 决定。

| 服务 | 地址 | 说明 |
| --- | --- | --- |
| Samba | `\\<设备IP>\share` | 账号 `user` / 12345678，共享目录 `/srv/files` |
| AriaNg + aria2 | `:6801` | AriaNg 中文界面，RPC 在 6800，密钥在 `/etc/aria2/aria2.conf` |
| qBittorrent | `:8082` | 中文 WebUI，首次密码在日志里 |
| Syncthing | `:8384` | 中文，同步目录 `/var/lib/syncthing` |
| FileBrowser Quantum | `:8081` | 中文文件管理，`admin` + 首启随机密码（`journalctl -u filebrowser | grep "initial admin password"`） |
| dufs | `:5050` | 极简文件服务 + WebDAV，`admin` / 12345678 |
| Typecho | `:8083` | 中文博客，首次打开是安装向导（选 SQLite） |
| Cloudflare Tunnel | — | token 写进 `/etc/cloudflared/tunnel.env` |
| frpc | — | 配置 `/etc/frp/frpc.toml` |
| mihomo + metacubexd | `:9090/ui` | 代理内核，端口全用默认值（7890 / 9090 + secret） |
| SimAdmin | `:3000` | SIM/eSIM、短信、蜂窝、DDNS、OTA（中文），首次打开设密码 |
| fn-knock | `:7991` | 安全网关（反代 / 认证 / WAF / 隧道），默认不自启 |

常驻内存实测（jz02v10）：smbd 26MB、qbittorrent-nox 41MB、syncthing 14MB、
aria2 11MB。**别同时开太多**，尤其 qBittorrent 跑大种子时。

nginx 是唯一常开的（约 8MB）：它给 AriaNg（6801）、Typecho（8083）当静态服务器。
metacubexd 现在由 mihomo 的 `external-ui` 自己托管，不再需要 nginx。

mihomo 这两个坑是实测出来的，改了配置记得别再踩：

- **`external-ui` 必须是 `-d` 目录（`/etc/mihomo`）的子路径**。写 `/opt/metacubexd`
  会被拒：`path is not subpath of home directory or SAFE_PATHS`。所以面板文件在
  `/etc/mihomo/ui`，配置里写 `external-ui: ui`。
- **模板里不放 `GEOIP,CN,DIRECT` 规则**。GEOIP 要 `geoip.metadb`，mihomo 启动时
  会去 GitHub 拉；设备自己还没代理时这一步必然超时，整个配置校验失败、服务起不来。
  等节点填好、确认能连 GitHub 之后再把这行加回去。
php-fpm 只在 `svc up typecho` 时拉起。

### 外接存储：插上自动挂

udev 规则 `61-automount.rules` + 模板单元 `automount@.service`，插 U 盘 / 移动硬盘 /
SD 卡后自动挂载，拔掉自动卸载（`BindsTo` 触发），**不需要手动 mount**：

| 挂载点 | 用途 |
| --- | --- |
| `/media/<卷标>` | 系统路径，Cockpit「存储」页可见 |
| `/srv/files/usb-<卷标>` | bind 副本，dufs / Samba / FileBrowser 直接能访问 |

支持 vfat / exfat / NTFS / ext4 / xfs / btrfs / f2fs / iso9660：

- vfat / exfat / NTFS 挂载即 `umask=000`，任何用户可读写、中文名正常
- **exfat 与 NTFS 走用户态驱动**（`exfat-fuse` / `ntfs-3g`）—— 本机内核只编了
  ext4 / vfat / f2fs，`-t exfat` 会直接报 `unknown filesystem type`
- 断开过的 ext4 盘（`checksum invalid / no journal found`）退到**只读 + 不加载
  journal**，日志里写明"以只读方式挂载"，至少能救数据
- 只认 **USB 总线存储**和 **mmcblk1（SD 卡槽）**，板载 eMMC（`mmcblk0`，rootfs 在
  `mmcblk0p14`）永远不碰

```sh
ls /media/                     # 看挂上了什么
journalctl -t automount -n 20  # 挂载/卸载日志
```

### 不在 `svc` 里的三条命令

**`temp`** —— 温度。直接读 `/sys/class/hwmon`，和 Cockpit「温度」页同源：

```sh
temp
# cpu0_1_thermal|temp|53000
# cpu2_3_thermal|temp|53000
# gpu_thermal|temp|53000
# modem_thermal|temp|54000
# ...
```

msm8916 的 tsens 驱动注册了 6 个传感器（cpu0_1 / cpu2_3 / gpu / modem /
camera / pm8916）。空载 45–55°C 正常，75°C 以上说明压不住，该关服务了。

**`wol`** —— 网络唤醒，给局域网里支持 WOL 的电脑 / NAS 发魔术包：

```sh
wol add nas AA:BB:CC:DD:EE:FF
wol            # 列出目标（顺带用 ARP 表标一下谁已经在线）
wol nas        # 发唤醒包
```

方向要说清楚：这是**本机去叫醒别人**。反过来做不到 —— USB 取电的 dongle
一断电就停，网卡也没有待机供电。目标机必须是有线网卡且 BIOS 里开了 WOL。

**`fw`** —— 可选防火墙（nftables），**默认关闭**：

```sh
fw status   # 看当前有没有在过滤
fw on       # 启用；90 秒内不 fw keep 会自动回滚，防止把自己关在门外
fw off      # 关闭（只删自己的表，不动 Docker / 热点的规则）
```

默认为什么关：镜像原本就**没有任何 INPUT 过滤**，只有 Docker 和热点留下的
NAT / FORWARD 规则。开了 `fw` 之后也只拦「上行侧新入站」——局域网与管理口
（`usb*`、`wlan*`、`eth*`、`docker*`、`tun*`）全放行，封的是 4G 侧
（`wwan*`、`rmnet*`）的入站扫描。FORWARD 一律不碰，否则热点共享和容器网络
会一起断。

## 自带使用说明：`msm8916-help`

登录时**不再打一大屏 MOTD**。那份内容（每种连法、12 个服务的开关与端口、
命令行工具、改热点/端口/机型、已知限制、排障）搬进了固件里的文档：

```sh
msm8916-help                                   # less 翻页，q 退出
less /usr/share/doc/msm8916/使用说明.md         # 直接看
```

理由很实际：原来那屏有 40 多行，SSH 一登录就刷过去，翻回去还得翻终端历史；
而且里面全是 `<设备IP>` 这种占位符，第一次看的人反而更懵。

`/etc/motd` 现在是**空文件**（不是删掉 —— 有些 PAM 配置会因文件缺失报警告）。

**顺带去掉了 Cockpit 那行动态提示。** Cockpit 的 `cockpit-issue.service` 会往
`/etc/issue.d/cockpit.issue` 里写：

```
Web console: https://jz02v10:90/ or https://192.168.10.44:90/
```

主机名和 IP 是取当次启动的，属于「本机此刻」而非通用信息，和 `/etc/issue`
的风格也不一致，所以删符号链接 + `systemctl mask cockpit-issue.service`。

登录后只剩 `/etc/issue` 那一行：

```
MSM8916 Debian (Ninethree) \n \l
```

## 预装编辑器与常用工具

Debian 的 minbase 里只有 `nano`，其余都是这次加的（arm64 原生包）：

| 工具 | 用途 | 体积 |
| --- | --- | --- |
| `nano` | 简单编辑器，上手最快 | 2.8 MB |
| `vim` / `vi` | Vim 9.1（**vim-tiny**），命令兼容、无语法高亮 | 1.5 MB |
| `tmux` | 多窗口、SSH 断了会话不丢 | 1.2 MB |
| `file` `tree` `zip` `ncdu` | 文件类型、目录树、压缩、磁盘占用排行 | ~1.2 MB |
| `htop` `ss` `iw` `iptables` | 进程、端口、无线、防火墙排查 | 已在镜像里 |

> 为什么是 `vim-tiny`：完整版 `vim` 会连带 `vim-runtime`（38 MB），而这台机器上
> 就是改配置、看日志，tiny 的命令完全兼容。想要语法高亮再 `apt install vim`。
>
> `vim-tiny` 只提供 `/usr/bin/vim.tiny` 和 `vi`（alternatives），**没有 `vim` 这个命令**，
> 所以构建时补了软链 `/usr/local/bin/vim` → `/usr/bin/vim.tiny`。以后装了完整版，
> 删掉这条软链（`rm /usr/local/bin/vim`）就会用回 `/usr/bin/vim`。

## 为什么不是 Armbian

一句话：**Armbian 的价值在 BSP 层，而 msm8916 没有 BSP 可用。**

Armbian 的 `armbian-bsp-cli-<board>` 是给 SBC 写的（Amlogic S905、RK3588 这类），
里面是 GPIO、电源管理、风扇曲线等板级配置；`armbian-config` 和 `armbianEnv.txt`
也都依赖这套。msm8916 随身 WiFi 棒不在支持列表里，套不上。

想验证的话，在设备上跑：

```sh
grep PRETTY_NAME /etc/os-release      # → Debian GNU/Linux 13 (trixie)
dpkg -l | grep -c armbian             # → 0
ls /etc/armbian-release               # → 不存在
```

没有 BSP 层**反而是好事**：没有私有补丁，`apt` 升级不会和发行版打架，出问题
直接对照 Debian 上游。代价是没有 `armbian-config`，那块能力由 Cockpit + DPanel
+ fn-knock 覆盖，功能上更强（Web UI、容器管理、文件管理）。

## 掉线排查：为什么 SSH 会断

实测现象：设备侧完全稳定（`carrier=1`、NetworkManager 自激活后无事件、无重启），
但电脑的 SSH 会话断过两次。dnsmasq 日志给出了原因：

```
04:17:33  DHCPINFORM  .108  → ACK .108      # 续租确认
04:37:38  DHCPDISCOVER .108  → OFFER .58    # 电脑重新发起发现
04:37:48  DHCPREQUEST  .58   → ACK  .58     # 换了地址
```

**是电脑侧重新初始化了网卡**（发的是 DISCOVER 而不是 REQUEST），重新拿地址时
从 `.108` 变成了 `.58` —— 地址一变，已有连接自然全断。

触发原因是 Windows 的 **USB 选择性暂停**（平衡计划里交流/直流都是启用）。
这类 RNDIS 网卡不暴露电源管理选项，所以只能在系统电源计划层面关掉它
（电源选项 → 更改计划设置 → 更改高级电源设置 → USB 设置）。

镜像侧做了两件事来**减轻后果**（即使还是重置，地址也不再变）：

1. gadget 固定 RNDIS 的 MAC（`host_addr` / `dev_addr`）—— 否则内核每次开机
   随机生成宿主 MAC，Windows 会当成新网卡
2. `dnsmasq-shared.d` 里按 MAC 把宿主地址钉死在 `192.168.100.20`，租期 12h

所以**从新版起电脑的地址会固定是 `192.168.100.20`**，不再随重连漂移。

> 想彻底不受 DHCP 影响，也可以在电脑上给这块网卡配静态地址
> `192.168.100.20/24`，不设网关。

### 开机卡死的教训：不要在 oneshot 里启动「排在自己之后」的服务

`usb-mode.service` 声明了 `Before=usb-gadget.service`（先设 role 再建 gadget，
逻辑上是对的）。但它在 `device` 分支里曾经调用 `systemctl restart usb-gadget.service`，
于是形成顺序环：

```
systemd 等 usb-mode 结束
usb-mode 等 restart 返回
restart 等 usb-gadget 启动，而 usb-gadget 排在 usb-mode 之后 → 等 usb-mode 结束
```

结果是整个启动卡住，gadget 永远建不起来 —— **USB 完全不枚举，电脑上什么设备都看不到，
只有板子红灯**。更麻烦的是没有 USB 就没有串口，连排查通道都没有了。

修正：开机路径（`--apply`）跳过那条 restart，gadget 由 `multi-user.target` 正常拉起
（它自己会读 `/etc/usb-mode`，主机模式下自动跳过）；只有交互式切换才重启 gadget。
另外给 `usb-mode.service` 加了 `TimeoutStartSec=20` —— 万一将来又出现类似阻塞，
最多拖 20 秒，不会把系统拖死。

## 软件源：为什么用华为云，以及为什么要补 security

镜像是从 Debian/Ubuntu 官方源 bootstrap 的，但装好之后 apt 用的是国内镜像。
选哪个不是拍脑袋定的，是实测出来的（同一时刻、同一台设备的真实下载速度）：

| 源 | 设备上实测 |
| --- | --- |
| **阿里云** | **0.36 MB/s**（9.2MB 索引要 25.7 秒） |
| 华为云 | 9.40 MB/s |
| 清华 TUNA | 7.27 MB/s |
| 腾讯云 | 6.75 MB/s |
| 中科大 | 3.08 MB/s |

阿里云对作者这条线路慢了 **26 倍**。用电脑测同样的 URL 得到 0.36 MB/s，
说明不是设备的问题，是这条线路到阿里的路由差。

> 结论：**换源前先测**。不同地区、不同运营商的最优源完全不同，
> 拿别人的推荐直接套很容易踩坑。

### 顺带修掉的一个更严重的问题

`mmdebstrap` 只会在 `/etc/apt/sources.list` 里写一行：

```
deb https://<mirror>/debian trixie main
```

**没有 `trixie-updates`，也没有 `trixie-security`** —— 也就是说系统装完就再也
收不到安全更新了。前几版镜像都是这个状态，属于设计缺陷，现已改成显式生成
三行（主仓库 / updates / security）。

### 关掉 Translation 索引

`apt update` 默认会额外下载 6.4MB 的 `Translation-en`。在 4×A53 上光解压就要
4 秒 CPU，纯浪费。加一条配置即可：

```sh
echo 'Acquire::Languages "none";' > /etc/apt/apt.conf.d/99no-translations.conf
```

实测 `apt update`：17.0MB / 30.7s → **10.2MB / 22.4s**。

> 文件名必须以 `.conf` 结尾——`apt.conf.d` 只读 `*.conf`，写成别的名字
> 会静默忽略（这条也踩过）。

## 与社区那份 Debian13 固件的对比

参照对象是社区作者基于 **Mobian**（Debian 的移动版）改的 Debian 13 镜像。
做这轮对比是为了回答一个问题：**我们缺什么、多什么、该学什么。**

包集合：参照 351 个 / 我们 310 个 / 共有 253 个。

### 参照有、我们没有（按体积）

| 类别 | 内容 | 体积 | 结论 |
| --- | --- | --- | --- |
| 桌面/GNOME 残留 | `libicu76`、`evolution-data-server`、`libcamel`、`alsa-*`、`libsoup`、`libsecret`、`xdg-user-dirs` | 62 MB | **不采纳**，服务器用不上 |
| perl 运行时 | `libperl5.40`、`perl-modules`、`perl` | 51 MB | **不采纳**，python3 已够 |
| 内核包 | `linux-image-6.19`、`linux-headers`、`linux-libc-dev` | 127 MB | **部分采纳**：headers 需要时可装（backports 已开） |
| 蓝牙 | `bluez`、`bluez-tools`、`bluez-obexd` | 7.6 MB | **暂不采纳**，`hci0` 确实在，但 464MB 内存下蓝牙栈不划算 |
| 网络工具 | **`curl`、`wget`、`rsync`**、`dnsmasq`(完整版)、`wireless-tools`、`iptables-persistent` | 7 MB | **已采纳**（前三个） |
| 邮件 | `exim4`、`bsd-mailx` | 4.8 MB | **不采纳**，默认 MTA 白占内存 |
| 调试 | **`htop`**、`gawk`、`bc` | 4.4 MB | **已采纳 htop** |
| modem | `ppp`、**`qrtr-tools`** | 1.9 MB | **已采纳 qrtr-tools**（4G 调试用 `qrtr-lookup`） |
| Mobian | `mobian-tweaks`、`mobile-tweaks` | 0.3 MB | 不采纳 |
| adb | `linux-adbd-utils` | ~0 | 可选，无串口时的调试通道 |

**最该补的是 `curl`/`wget`/`rsync`** —— 我们之前一个都没有，连最基本的
"下载个文件"都做不到（这次测网速就是因为没有 curl，只能用 python3 写脚本）。

### 参照最值得学的一处：热点 NAT

参照用 `netfilter-persistent` 静态规则解决了"客户端连上热点后能上网"：

```
*nat
-A POSTROUTING -s 192.168.0.0/16 -j MASQUERADE
*filter
-A FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
-A FORWARD -s 192.168.0.0/16 -j ACCEPT
```

**我们原来缺这个**：热点是 hostapd + dnsmasq 自己起的，不走 NetworkManager
的 shared 模式，所以 NM 不会代劳加 NAT；而 Docker 又把 `FORWARD` 默认策略改成了
`DROP`。结果是**客户端能拿到 192.168.101.x，但一个包也转发不出去** ——
随身 WiFi 最核心的用途没打通。

现在改成开机服务 `hotspot-nat.service`（不是静态规则），因为规则必须**排在 docker
之后**应用：先让 Docker 把 `DROP` 设好，再往 `FORWARD` 链首插 `ACCEPT`。

### 写法对比

| 项 | 参照 | 我们 | 判断 |
| --- | --- | --- | --- |
| 软件源 | 清华 + `main contrib non-free non-free-firmware` + updates + **backports** + `security.debian.org` + mobian 源 | 华为云 + 仅 `main` + updates + security | **已补** components 和 backports |
| 网络栈 | `dhcpcd` + `systemd-networkd` + `wpa_supplicant` + `NetworkManager` **四套并存** | 纯 NetworkManager（热点那部分自己管） | 我们的更干净，保持 |
| 开机服务 | 18 个，含 `exim4`（邮件服务器）、`linux-adbd-utils` | 18 个，全是必要的 | 保持 |
| boot cmdline | `root=PARTUUID=... no_framebuffer=true` | `root=UUID=... rootfstype=ext4 rootwait` | 都可行；他们靠 PARTUUID 免 initramfs 依赖，我们靠 initramfs 的 blkid |
| 扩容 | `openstick-expanddisk-startup.service` | `resize-rootfs.service` | 思路一致，互相印证 |
| 串口 console | 单个 getty | **曾有两个 getty 抢 ttyMSM0**（我们自己的 bug） | 已 mask 掉重复的 |

> 顺带修掉一个我们自己引入的问题：`getty@ttyMSM0` 和 `serial-getty@ttyMSM0`
> 同时运行、抢同一个 UART，表现是串口输出乱码、提示符重复。现在 mask 掉后者。


## WiFi 热点的实测性能与调优

这部分是实机调出来的，数字都是同一台设备（jz02v10）配同一部手机（OPPO-A5）
在同一位置测的。

### 默认配置的问题

最初用 **wpa_supplicant 的 AP 模式**（因为 NetworkManager 的 AP 激活在
wcn36xx 上必然 supplicant-timeout）。结果：

```
信号    : -48 dBm（很强，说明射频和校准都没问题）
延迟    : avg 15.8ms / max 94.6ms / mdev 28.5
丢包    : 15%
速率    : 一路塌到 1.0 Mbps
```

### 调到可用：换 hostapd + dtim_period=1

| 改动 | 作用 |
| --- | --- |
| wpa_supplicant → **hostapd** | 才能控制 DTIM / beacon / HT |
| **`dtim_period=1`** | 最关键的一条。默认 DTIM=2 时 AP 会为休眠客户端缓冲帧，延迟窜到 100ms+ |
| 信道 6 → **11** | 6 是最拥挤的默认值 |
| `ht_capab=[SHORT-GI-20]` | HT 开着没有副作用（见下），**但不能写 `RX-STBC*`**，wcn36xx 不支持，hostapd 会拒绝启动 |

调完：

```
延迟    : 6ms
丢包    : 0%
下行    : 8-13 Mbps
上行    : 20-29 Mbps
```

### 为什么下行只有上行的一半

采样 `iw dev wlan0 station dump` 100 秒（速率在 MCS 0-5 之间跳）：

```
retries : 0    全程
failed  : 0    全程
spurious: 56   全程没增长（那 56 次是断连时的残留，不是负载产生的）
load    : 0.41 峰值
```

链路干净、CPU 只用了一半，所以不是丢包也不是算力问题。真实原因是
**wcn36xx 的 AP 发送方向没有帧聚合**：26-52 Mbps 的 PHY 只跑出 10 Mbps
（效率 25-40%），而接收方向能到 60-80%。

**这是驱动层面的天花板，配置改不动。** 社区那些 OpenWrt 固件用同一个驱动，
AP 性能一样差。

### 所以热点的定位

- **应急通道**：没网线时能连上看一眼，够用
- **不要指望当主力 AP**：下行约 10 Mbps
- 要稳定高速：用 **USB 网卡（host 模式，实测跑满 100Mbps）**，或把设备切成
  **STA 模式**（`wifi-mode client`）连主路由，热点交给路由器

### 复现调优过程

```sh
iw dev wlan0 station dump        # 看 signal / bitrate / retries / failed
iw dev wlan0 survey dump         # 看信道噪声（wcn36xx 的数字不太可信）
dmesg | grep -c Spurious         # 采样前后对比，判断 TX 是否有问题
cat /proc/loadavg                # 排除 CPU 瓶颈
```

> 教训：判断"驱动有问题"要看**增量**，不能看累计值。我一开始看到
> `Spurious TX complete` 刷屏就断定 TX 路径失效，后来对比采样前后计数
> 才发现那 56 条是断连时的残留，全程一条没新增 —— 差点因此关掉 HT，
> 把简单问题搞复杂。

## Docker 拉不动镜像怎么办

国内直连 `registry-1.docker.io` 会超时，`docker pull` / `dpanel up` 都会卡在：

```
Error response from daemon: Get "https://registry-1.docker.io/v2/":
net/http: request canceled while waiting for connection (Client.Timeout exceeded while awaiting headers)
```

镜像里已经把 `registry-mirrors` 配好了（`/etc/docker/daemon.json`），实测数据：

| 镜像源 | 响应 | 延迟 |
| --- | --- | --- |
| `docker.m.daocloud.io` | 401 | **157 ms** |
| `docker.1ms.run` | 401 | 281 ms |
| `docker.1panel.live` | 200 | 1431 ms |
| `dockerproxy.net` | ✗ TLS 握手失败 | — |
| `163` / `baidubce` / `ustc` / `tencent` | ✗ 域名已下线 | — |

> 401 是**正常**的——说明服务活着，只是要先去换 token。只有超时/握手失败才是坏源。

### 换源工具

镜像源会失效（上面一半已经死了）。需要重配时推荐用
**[linuxmirrors.cn](https://linuxmirrors.cn/)**（`SuperManito/LinuxMirrors`，7.8k★）：

```sh
# Docker 安装 + 换源（交互式，含 registry 镜像选择）
bash <(curl -sSL https://linuxmirrors.cn/docker.sh)
```

镜像里这份 `registry-mirrors` 就是照它的列表挑的（它维护 30 条 registry
候选，daocloud / 1ms.run / 1panel 都在其中），再用实测延迟排序。

它也能换 Debian 的系统源：

```sh
bash <(curl -sSL https://linuxmirrors.cn/main.sh)
```

> 本项目的 Debian 源（华为云）是**实测**选的：同一台设备上华为 9.4 MB/s、
> 腾讯 6.75、清华 7.27、中科大 3.08、阿里 0.36。linuxmirrors.cn 页面给的是
> 通用建议（中科大/火山最快），不同地区不同运营商差别很大 —— 换之前先测。

## 系统更新

分三层，不要混为一谈：

| 层 | 怎么更新 | 要重刷吗 | 数据 |
| --- | --- | --- | --- |
| **用户态软件** | `apt update && apt upgrade` | 否 | 保留 |
| **内核 + 设备树** | `fastboot flash boot boot-<新版本>.img` | 否 | 保留 |
| **rootfs 大版本** | 重刷 rootfs 镜像 | 是 | **会清空，先备份** |

### 为什么内核不走 apt

内核是以裸文件形式放在 `/boot` 和 `/usr/lib/modules` 里的，**没有打包成
`linux-image-*` deb**。所以 `apt upgrade` 不会动内核 —— 这是刻意的：
避免 apt 在升级时把内核换成不适配这套 dts 的通用版本，直接把设备变砖。

### 更新内核 = 只刷 19MB 的 boot.img

```sh
# 电脑侧
fastboot flash boot boot-msm8916-debian-trixie-jz02v10.img
fastboot reboot
```

rootfs 分区完全不动，你的数据、装的服务、配置全在。这是最常用的一条路径 ——
内核升级、dts 修正（比如 USB 角色、LED 极性）都只需要这一步。

### 用户态更新注意

- 源已换成阿里云，`apt update` 走国内，速度正常
- **不要** `apt full-upgrade` 跨大版本（例如 trixie → forky）：没验证过，
  而且内核不会跟着升，容易出现用户态与内核不匹配
- 30 天以上没更新的话，先 `apt update` 看有没有被 hold 的包

### 预装软件各自更新

| 软件 | 命令 |
| --- | --- |
| DPanel | `dpanel update`（拉新镜像重建） |
| fn-knock | `knock` 进管理菜单，或重新执行官方安装脚本 |
| Cockpit | 跟着 `apt upgrade` 走（Debian 包） |
| Docker | 跟着 `apt upgrade` 走（Debian 包） |

## 当前状态

**M1 已实机跑通**（jz02v10 + 屏蔽 modem 的 aboot），下表每一项都是在设备上跑出来的，不是「应该能行」：

| 能力 | 状态 | 实机验证 |
| --- | --- | --- |
| 内核 6.18.66-msm8916-ninethree | ✅ | `uname -a` |
| rootfs 挂载 + systemd | ✅ | 登录后 systemctl 无 failed 单元 |
| USB 网卡（RNDIS） | ✅ | Windows 出现新网卡，`192.168.100.1` SSH 可登录 |
| USB 串口控制台 | ✅ | COM 口登录（`getty@ttyGS0`） |
| USB 主机模式（OTG 转接） | ✅ | 插 USB 网卡后 DHCP 到 `192.168.10.44`，链路 100 Mbps，22 / 90 / 7991 均可访问 |
| WiFi 热点（hostapd） | ✅ | 电脑/手机可连，ping 网关 **6 ms**（改前 30–180 ms） |
| 热点吞吐 | ⚠️ | 下行 8.06–13.29 Mbps，上行 20.41–28.74 Mbps（wcn36xx 无发送帧聚合，见下文） |
| 热点 NAT（客户端能上网） | ✅ | 手机连热点后访问外网正常，MASQUERADE 针对 `192.168.101.0/24` |
| WiFi 客户端（连路由器） | ✅ | `nmcli device wifi list` 能扫到周围热点 |
| 软件源（华为云） | ✅ | 实测比默认源快 26 倍；已补 `trixie-security` |
| 根分区自动扩容 | ✅ | `3.3G，可用 2.4G` |
| zram swap | ✅ | `231 MB`（约为内存一半） |
| Docker | ✅ | `26.1.5+dfsg1`，`docker.service` active，overlay2 |
| Docker 镜像加速 | ✅ | `daemon.json` 预置三个国内 mirror，`docker pull` 不再超时 |
| Cockpit | ✅ | 90 可登录，含**应用 / 文件搜索 / 端口 / Docker / 温度 / 网络唤醒**六页自写插件 |
| DPanel | ✅ | 8807 可打开，能从 Docker 页一键启停、看流式日志 |
| 温度传感器 | ✅ | `temp` 读出 6 路，空载 CPU 53°C / PM8916 47°C |
| 网络唤醒 | 🔧 | `wol` + Cockpit 页已就绪；需局域网里有支持 WOL 的目标机才能实测 |
| 防火墙 `fw` | 🔧 | nftables 已装，规则默认不启用；`fw on` 后只拦上行侧入站 |
| SimAdmin | 🔧 | v1.2.5 已装（`/opt/simadmin`，3000），本机 modem 被 aboot 屏蔽，蜂窝功能无法验证 |
| 4G / SIM | 🔧 | 镜像已带 ModemManager/rmtfs/libqmi；需自备基带固件（本机 aboot 屏蔽了 modem，用不了） |

一次构建产出的东西，从上到下对应「刷一次就够」：

```
boot.img      19 MB   内核 + dtb + initramfs，走 fastboot flash boot
rootfs.img    ~700 MB  mmdebstrap 出来的根文件系统，带上面所有预装软件
```

排查过程中确认的几个关键点（都已固化）：

- `root=UUID=` 内核不解析，必须靠 initramfs 的 `blkid`（`block/early-lookup.c` 只认 `/dev/`、`PARTUUID`、`PARTLABEL`）
- Debian 13 是 merged-usr，模块要装到 `usr/lib/modules`，且要用 chroot 视角验证
- NetworkManager 要求连接配置文件**属主是 root 且 0600**，否则整份跳过
- NM 自带 udev 规则把所有 gadget 网卡标记为不托管，需要覆盖
- NM 的 AP 模式在 wcn36xx 上必然 `supplicant-timeout`，热点改由 hostapd 直起（wpa_supplicant 兜底）

后续计划：

| 阶段 | 内容 |
| --- | --- |
| M1 | ✅ Debian 13 + jz02v10 跑通：USB 网卡 / 串口 / 主机模式 / 热点 / Docker / Cockpit / DPanel 全通 |
| M2 | 8 份 dtb 全部派生并逐机型验证；4G 需自备基带固件后验证 |
| M3 | 内核单独发 Release + rootfs 缓存，换内核不必重建 rootfs |
| M4 | Ubuntu 26.04 变体跑通同一套验收清单（工作流与命名已就绪，缺实机验证） |

## 许可证

自有文件（workflow、脚本、overlay、配置表）GPL-3.0，与同作者的另一个仓库一致。
`dts/` 下的设备树源自 Linux 内核（GPL-2.0），逐文件以 SPDX 为准。
