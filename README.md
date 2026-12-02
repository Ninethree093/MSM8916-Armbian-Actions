# MSM8916-Armbian-Actions

给 **高通 msm8916（OpenStick 系列 4G 棒子）** 构建 **Debian / Ubuntu 服务器版**镜像。

和同作者的 [MSM8916-ImmortalWrt-Actions](https://github.com/Ninethree093/ImmortalWrt-MSM8916-Actions) 是两条并行的线：

| | ImmortalWrt | 本仓库 |
| --- | --- | --- |
| 用户态 | OpenWrt（路由固件） | Debian / Ubuntu（通用 Linux 服务器） |
| 内核 | immortalwrt 源码 + target 补丁 | **纯 mainline**（kernel.org）+ 自维护设备树 |
| 产物 | squashfs 固件 + kmod 增量包 | ext4 根分区镜像，fastboot 直接刷 |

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
zstd -d msm8916-debian-trixie-openstick-jz02v10.img.zst
fastboot flash rootfs msm8916-debian-trixie-openstick-jz02v10.img

# 3) 重启后约 30 秒，电脑上出现新网卡
ssh root@192.168.68.1      # root/1234，或 user/1（有 sudo）
```

`root=` 用的是**文件系统 UUID**，不是 `/dev/mmcblk0pN`——各机型的 GPT 分区号并不统一，
硬编码分区号会把镜像绑死在某一份 GPT 上。

## 网络与标识

USB 网卡由 **NetworkManager** 的 `method=shared` 接管（`usb.nmconnection`）：
设备侧 192.168.68.1/24，NM 自己起 DHCP 和 NAT。这与社区那份能用的 Debian13
镜像做法一致，比手配 IP + 单独跑 dnsmasq 少一个服务、少一个失败点。

USB gadget 只挂 **RNDIS + ACM**：RNDIS 让宿主看到 usb0，ACM 留一个串口当控制台救急。

镜像里带构建者署名：

| 位置 | 内容 |
| --- | --- |
| `/etc/issue`、`/etc/motd` | 登录时显示「MSM8916 Armbian · Ninethree 构建」 |
| `/etc/os-release` | `BUILD_BY="Ninethree"`、`IMAGE_ID`、`IMAGE_VERSION` |
| USB 设备描述符 | manufacturer = `Ninethree` |
| Release 标题与 `INFO.txt` | 均标注入构建者 |

## 当前状态

**M1 阶段，尚未实机验证。** 这条链里最不确定的是「x86 上跨架构 bootstrap + chroot 配置」，
以及 lk2nd 对 `extlinux.conf` 的具体读法。等第一版镜像跑通后再更新这里。

后续计划：

| 阶段 | 内容 |
| --- | --- |
| M1 | Debian 13 + jz02v10 单机型跑通，USB 网卡能登录 |
| M2 | 8 份 dtb 全部派生；WiFi / modem 固件按机型叠加 |
| M3 | 内核单独发 Release + rootfs 缓存，换内核不必重建 rootfs |
| M4 | Ubuntu 变体 + 中文文档 |

## 许可证

自有文件（workflow、脚本、overlay、配置表）GPL-3.0，与同作者的另一个仓库一致。
`dts/` 下的设备树源自 Linux 内核（GPL-2.0），逐文件以 SPDX 为准。
