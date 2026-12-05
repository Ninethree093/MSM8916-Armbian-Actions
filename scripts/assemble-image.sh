#!/usr/bin/env bash
# 把 rootfs 目录打成可直接 fastboot flash 的 ext4 镜像，并写好 extlinux.conf。
#
# 关键点：root= 用 UUID 而不是 /dev/mmcblk0pN。
#   各机型的 GPT 分区号并不统一（OpenWrt 那套用 p14，OpenStick 官方镜像用 p20），
#   硬编码分区号等于把镜像绑死在某一份 GPT 上。用 UUID 就与布局无关。
#
# 用 mke2fs -d 直接从目录造镜像，不 loop mount，CI 里不需要额外权限，也不会污染宿主。
#
# 输入环境变量：
#   ROOTFS  rootfs 目录
#   BOARD / DTB / DISTRO / SUITE
#   KERNEL_DIR  内核产物目录（读版本号写进说明）
#   OUT     产物目录，默认 ./out/image

set -euo pipefail

ROOTFS="${ROOTFS:?需要 ROOTFS}"
BOARD="${BOARD:?需要 BOARD}"
DTB="${DTB:?需要 DTB}"
DISTRO="${DISTRO:-debian}"
SUITE="${SUITE:?需要 SUITE}"
KERNEL_DIR="${KERNEL_DIR:-}"
OUT="${OUT:-$PWD/out/image}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

log() { printf '\n=== %s ===\n' "$*"; }
mkdir -p "$OUT"

UUID=$(uuidgen)
KREL=$(cat "$KERNEL_DIR/kernel-version.txt" 2>/dev/null || echo unknown)
NAME="msm8916-${DISTRO}-${SUITE}-${BOARD}"

# ---- 1. extlinux.conf ----
log "写 extlinux.conf（devicetree=$DTB, root=UUID=$UUID）"
sudo mkdir -p "$ROOTFS/boot/extlinux"
sudo tee "$ROOTFS/boot/extlinux/extlinux.conf" >/dev/null <<EOF
# 由 MSM8916-Linux-Actions 生成
# lk2nd 读这份配置来决定加载哪个内核和设备树
DEFAULT msm8916
PROMPT 1
TIMEOUT 10

LABEL msm8916
    LINUX /boot/Image.gz
    DEVICETREE /boot/dtb/${DTB}.dtb
    APPEND earlycon console=tty0 root=UUID=${UUID} rootfstype=ext4 rootwait rw console=ttyMSM0,115200n8 loglevel=4
EOF
sudo chmod 644 "$ROOTFS/boot/extlinux/extlinux.conf"

# ---- 2. 前置检查：rootfs 里不能有残留挂载 ----
# 如果 /proc、/sys、/dev 还挂着，du 会在一堆瞬时文件上报错，
# 更严重的是 mke2fs -d 会把活着的 /proc 内容当普通文件拷进镜像。
if grep -q " $ROOTFS/" /proc/mounts; then
  echo "::error::rootfs 里还有挂载点未卸载，先卸载再打包："
  grep " $ROOTFS/" /proc/mounts | sed 's/^/  /'
  exit 1
fi

# ---- 3. 算镜像大小 ----
# 留 15% 余量 + 64 MB 给 ext4 的日志和元数据；太小会在首次启动写盘时出错
BYTES=$(sudo du -sb --exclude=proc --exclude=sys --exclude=dev "$ROOTFS" 2>/dev/null | cut -f1)
if [ -z "$BYTES" ]; then
  echo "::error::算不出 rootfs 大小"
  exit 1
fi
BLOCKS=$(( BYTES / 4096 ))
BLOCKS=$(( BLOCKS + BLOCKS * 15 / 100 + 16384 ))
# 命名成 rootfs-/boot- 一对，产物列表里一眼能看出哪个刷哪里
IMG="$OUT/rootfs-${NAME}.img"
log "rootfs $(numfmt --to=iec "$BYTES") → 镜像 $(( BLOCKS * 4096 / 1048576 )) MB"

# ---- 4. 造 ext4 ----
rm -f "$IMG"
sudo mke2fs -q -t ext4 -F -b 4096 -L rootfs -U "$UUID" -d "$ROOTFS" "$IMG" "$BLOCKS"
sudo chown "$(id -u):$(id -g)" "$IMG"

# 自检：镜像里必须能看到内核、设备树和 extlinux
log "镜像自检"
for p in boot/Image.gz "boot/dtb/${DTB}.dtb" boot/extlinux/extlinux.conf; do
  if sudo debugfs -R "stat /$p" "$IMG" 2>/dev/null | grep -q 'Inode:'; then
    echo "  ✓ /$p"
  else
    echo "::error::镜像里缺少 /$p"
    exit 1
  fi
done

# ---- 5. 生成 boot.img（Android boot image）----
# 单 rootfs 方案下内核在 /boot，由 lk2nd 读 extlinux.conf 加载。
# 但 lk2nd 对 extlinux 的支持我们没在真机验证过，所以再给一个传统
# Android boot image：lk2nd 可以直接按它引导内核，两条路都留着。
# 造不出来不算失败（只告警），不能让一个可选的备用产物挡住整个发布。
CMDLINE="earlycon console=tty0 root=UUID=${UUID} rootfstype=ext4 rootwait rw console=ttyMSM0,115200n8"
BOOTIMG="$OUT/boot-${NAME}.img"
# 配方照搬 OpenWrt 那边验证过的做法（target/linux/msm89xx/image/Makefile）：
#   KERNEL = kernel-bin | gzip | append-dtb | aboot-img
# 也就是 Image.gz 后面直接拼上 dtb，再用 mkbootimg 包一层，无 ramdisk。
# 自己写生成器而不用 abootimg：见 scripts/mkbootimg.py 开头的原因说明。
# initramfs 必须有：root=UUID= 要靠它解析
INITRD="$ROOTFS/boot/initrd.img-${KREL}"
if sudo test -f "$INITRD"; then
  # 直接用 rootfs 里的那份，不往产物目录拷 —— 否则会被当成发布附件上传
  INITRD_ARG="$INITRD"
  echo "  initramfs: $(sudo stat -c %s "$INITRD_ARG") 字节"
else
  echo "::error::找不到 $INITRD —— 没有 initramfs 的话 root=UUID= 挂不上根"
  exit 1
fi

if ! python3 "$REPO/scripts/mkbootimg.py" \
      "$KERNEL_DIR/Image.gz" "$KERNEL_DIR/dtb/${DTB}.dtb" \
      "$CMDLINE" "$BOARD" "$BOOTIMG" "$INITRD_ARG"; then
  echo "::error::boot.img 生成失败"
  exit 1
fi

# ---- 6. 压缩 + 校验 ----
log "压缩"
zstd -q -10 -T0 --rm "$IMG" -o "${IMG}.zst"
( cd "$OUT" && sha256sum "rootfs-${NAME}.img.zst" > "rootfs-${NAME}.img.zst.sha256" )

# ---- 7. 说明文件 ----
# INFO.txt 里的"官方源"字样要跟着发行版走，别在 Ubuntu 镜像里写 Debian
case "$DISTRO" in
    ubuntu) OS_LABEL="Ubuntu" ;;
    *)      OS_LABEL="Debian" ;;
esac
if [ "$DISTRO" = "ubuntu" ]; then
    DOCKER_LABEL="Ubuntu 官方 \`docker.io\`（自带 CLI）+ \`docker-compose-v2\`，开机自启。"
else
    DOCKER_LABEL="Debian 官方 \`docker.io\` + \`docker-compose\`（v2），开机自启。"
fi
cat > "$OUT/${NAME}.INFO.txt" <<EOF
MSM8916 Debian/Ubuntu 镜像   ·   Ninethree 构建
================================================
构建者        : Ninethree
发行版        : ${DISTRO} ${SUITE}
机型          : ${BOARD}
设备树        : ${DTB}.dtb
内核          : ${KREL}
rootfs UUID   : ${UUID}
构建时间(UTC) : $(date -u +%Y-%m-%dT%H:%M:%SZ)

刷机方法
------------------------------------------------
1. 先刷引导器（只需一次）：
     fastboot flash boot lk2nd.img
2. 刷根文件系统（先 zstd -d 解开）：
     fastboot flash rootfs rootfs-${NAME}.img
3. 重启后约 30 秒，可以两条路连进去：

   ① USB 网卡（RNDIS）
      电脑上出现一块新网卡，设备地址 192.168.100.1，
      DHCP 给电脑分配 192.168.100.10~100

   ② WiFi 热点（开机自动开，不用配）
      SSID: MSM8916-Ninethree    密码: 12345678
      连上后设备地址 192.168.101.1

   ③ USB 串口（最可靠，不依赖网络）
      电脑上出现一个 COM 口，波特率随意，直接是登录终端

   默认账号 root / 12345678（user / 12345678，带 sudo）。

刷 boot.img（内核 + 设备树 + 命令行，Android boot image 格式）：
     fastboot flash boot boot-${NAME}.img

  两种引导方式二选一或都刷：
  - boot.img：内核与 dtb 都在里面，lk2nd 按 Android boot image 引导
  - extlinux.conf：内核在 rootfs 的 /boot，lk2nd 读配置加载
  用 boot.img 时 root= 命令行已内嵌，与 extlinux.conf 里的 UUID 一致。

默认账号：root / 12345678，user / 12345678（user 有 sudo）。首次登录后请立即修改。

Windows 用户注意（重要）
------------------------------------------------
Windows 不会自动给 RNDIS 装驱动，设备管理器里会看到一个带感叹号的
「RNDIS」或「其他设备」（错误代码 28）。手动装一次即可，这是社区的标准做法：

  右键该设备 → 更新驱动程序
  → 浏览我的电脑以查找驱动程序
  → 让我从计算机上的可用驱动程序列表中选取
  → 双击「网络适配器」→ 左侧厂商选 Microsoft
  → 右侧选「基于远程 NDIS 的 Internet 共享设备」
  → 下一步 → 提示不推荐该驱动，点「是」

装完拔插一次，电脑上就会出现网卡，DHCP 自动分配 192.168.100.x。
同一台电脑只需做一次，换固件也不用重做。

不想用热点的话（把 wlan0 还给 NetworkManager，之后可以连路由器）：
     wifi-mode client        # 关热点
     wifi-mode ap            # 想开回来

注意：热点是 hostapd 直接起的，不归 NetworkManager 管。
      \`nmcli con down WIFI\` 这类写法在本镜像里**无效**——那是参照固件
      （热点是一个 NM 连接）的做法，别照抄。

预装软件：DPanel Lite（中文 Docker 面板）
------------------------------------------------
镜像里预置了 compose 模板，首次启动需联网拉镜像（约 80MB）。

  dpanel up         启动（之后访问 http://<设备IP>:8807）
  dpanel            看状态
  dpanel update     升级
  dpanel down       停止

面板可管理容器 / 镜像 / 网络 / 卷 / Compose，原生中文界面。
注意：它挂了 docker.sock，等于宿主机 root 权限，密码要强，别暴露到公网。

预装软件：Cockpit
------------------------------------------------
轻量系统管理面板（${OS_LABEL} 官方源），常驻内存约 40-60MB。

  https://<设备IP>:90        ← 自签证书，浏览器提示继续即可
  登录：root / 12345678

功能：服务与日志、终端、CPU/内存曲线、网络（NetworkManager）、磁盘挂载、
文件浏览器（上传/下载/在线编辑）、诊断包生成。全部中文界面。

侧栏另有四页自写工具（纯前端，不占内存）：
  端口        监听端口一览，HTTP 类可直接点开
  Docker      服务启停 / DPanel 卡片 / 镜像加速说明
  温度        CPU/GPU/4G/电源各传感器实时温度（读 sysfs，5 秒刷新）
  网络唤醒    给局域网里的电脑/NAS 发 WOL 魔术包

  应用        预装服务的开关台（启动/停止/重启/打开/日志 + 程序与配置路径）
  文件搜索    全盘文件名搜索（自带文件浏览器只能搜当前目录）

预装软件：一体化服务（默认全部不自启）
------------------------------------------------
464MB 内存装不下十几个服务同时跑，所以约定是「装好、默认不启、按需开」。
「开过就记住」：svc up 会同时 enable，断电重启后仍是启动状态；svc down 取消。

  svc list                 看全部服务（状态 / 自启 / 端口）
  svc up <名字>            启动 + 设为开机自启
  svc down <名字>          停止 + 取消自启
  svc where <名字>         程序 / 配置 / 数据 的实际路径
  svc open <名字>          打印访问地址与初始密码提示

  samba 445   aria2 6800/6801   qbittorrent 8082   syncthing 8384
  filebrowser 8081   dufs 5050   typecho 8083   mihomo 9090/ui
  simadmin 3000   fn-knock 7991   cloudflared / frpc 无面板

另有几条独立命令（不是常驻服务）：
  temp                     各温度传感器读数
  wol add/list/<名字>      网络唤醒（需目标机 BIOS 开启 WOL）
  fw status/on/off         可选防火墙，默认关闭；只拦上行侧入站，
                           局域网口全放行，fw on 后 90 秒内 fw keep 确认
  fsearch [-f] <关键字>    全盘文件名搜索（默认 plocate 索引，-f 现场扫描）

外接存储（插上自动挂）
------------------------------------------------
U 盘 / 移动硬盘 / SD 卡插上即挂，拔掉即卸，不用手动 mount：

  /media/<卷标>              系统路径（Cockpit「存储」页可见）
  /srv/files/usb-<卷标>      bind 副本，dufs / Samba / FileBrowser 能直接看到

支持 vfat / exfat / NTFS / ext4 / xfs / btrfs / f2fs / iso9660。
exfat 与 NTFS 走用户态驱动（exfat-fuse / ntfs-3g）——本机内核没有这两个模块。
断电过的 ext4 盘会自动退到只读（不加载 journal），至少能读出数据。

  ls /media/
  journalctl -t automount -n 20

使用说明（登录时不再刷屏，随时打开）
------------------------------------------------
  msm8916-help                                # 打开完整说明（less 翻页，q 退出）
  less /usr/share/doc/msm8916/使用说明.md

里面写了：每种连接方式、12 个服务的开关与端口、外接存储自动挂载、
命令行工具、改热点/端口/机型的方法、已知限制和排障。

编辑器与常用工具（都已预装）
------------------------------------------------
  nano / vim / vi           编辑器（vim 是 vim-tiny，命令兼容但无语法高亮；
                            /usr/local/bin/vim 是硬链到 vim.tiny 的软链）
  tmux                      多窗口/断线不丢会话
  file tree zip ncdu       文件类型、目录树、打压缩包、磁盘占用排行
  htop ss iw iptables      进程、端口、无线、防火墙排查

登录提示（MOTD）是空的：内容都搬到 msm8916-help 里了。
Cockpit 那行动态的 "Web console: ..." 也已去掉（不是通用内容）。

预装软件：Docker
------------------------------------------------
${DOCKER_LABEL}

  docker --version
  docker compose version
  docker run --rm --memory 128m alpine uname -m

容器日志已限制为单文件 10MB / 最多 2 份（/etc/docker/daemon.json），
避免 json-file 日志把 eMMC 写满。

本机内存 464MB，跑容器请加 --memory 限制，优先用小镜像。

预装软件：fn-knock
------------------------------------------------
自托管安全网关（反向代理 + 认证 + WAF + DDNS + 内网穿透），已随镜像装好并开机自启。

  管理面板  http://<设备IP>:7991    ← 第一次打开会让你设置管理密码
  业务入口  7999
  命令行    knock                   ← 服务管理 / 端口配置 / 更新 / 日志

注意：不要把 7991 直接暴露到公网，远程管理请走 VPN 或配好 HTTPS 反代。

关于 4G / 插卡
------------------------------------------------
本镜像保留 4G 能力：已安装 modemmanager / libqmi-utils / libmbim-utils / rmtfs，
并启用 ModemManager 与 rmtfs 服务。

还差一步：**基带固件是每台设备专属的，不能随镜像分发**。
从你自己设备的 modem 分区（9008 全分区备份里的 0.modem.fat）取出 image/ 下的
文件，放到 /lib/firmware/ 之后重启即可。

如果你的机器刷的是「屏蔽 modem 释放内存」的 aboot，插卡本来就不可用 ——
那是那个 aboot 的取舍；WiFi 走另一个协处理器，不受影响。

注意事项
------------------------------------------------
- 默认设备树是 ${DTB}.dtb。/boot/dtb 里同时带了设备表里全部 8 份机型 dtb，
  换机型只需改 /boot/extlinux/extlinux.conf 里 DEVICETREE 那一行，不必重刷镜像
- root= 用的是文件系统 UUID，与设备上的 GPT 分区号无关
- 校验：sha256sum -c ${NAME}.img.zst.sha256
EOF

log "产物"
ls -lh "$OUT"
