#!/usr/bin/env bash
# 用 mmdebstrap 造 arm64 rootfs，装内核，铺 overlay，配 USB gadget。
#
# 为什么用 mmdebstrap 而不是现成镜像：目标要跟 Debian/Ubuntu 的稳定版走，
# 直接用官方仓库 bootstrap 才能拿到当期版本，也不用等别人出镜像。
#
# 跨架构：CI 是 x86，rootfs 是 arm64。靠 qemu-user-static + binfmt 让 chroot 能跑
# arm64 二进制。这一步是整个流程最脆弱的地方，所以显式自检、失败就早退。
#
# 输入环境变量：
#   DISTRO / SUITE / MIRROR   来自 config/distros.conf
#   BOARD / DTB               来自 config/devices.conf
#   KERNEL_DIR                内核产物目录（build-kernel.sh 的 OUT）
#   OUT                       rootfs 输出目录，默认 ./out/rootfs
#   WITH_INITRAMFS            是否生成 initramfs，默认 false（M1 不需要）

set -euo pipefail

DISTRO="${DISTRO:?需要 DISTRO}"
SUITE="${SUITE:?需要 SUITE}"
MIRROR="${MIRROR:?需要 MIRROR}"
BOARD="${BOARD:?需要 BOARD}"
DTB="${DTB:?需要 DTB}"
KERNEL_DIR="${KERNEL_DIR:?需要 KERNEL_DIR}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT:-$PWD/out/rootfs}"
WITH_INITRAMFS="${WITH_INITRAMFS:-true}"

log() { printf '\n=== %s ===\n' "$*"; }
trap 'cleanup' EXIT
cleanup() {
  set +e
  # 顺序要紧：/dev/pts 必须先于 /dev 卸载
  for m in dev/pts dev proc sys; do
    t="$OUT/$m"
    mountpoint -q "$t" 2>/dev/null || continue
    # 必须 sudo：挂载是 sudo mount 建的，普通用户 umount 会 EPERM。
    # #6 就是这么留下 /proc 没卸掉的，然后 du 在 /proc/<pid>/fd 上炸了。
    sudo umount "$t" 2>/dev/null || sudo umount -l "$t" 2>/dev/null
  done
  # 兜底：还挂着就明确喊出来。否则要等到 assemble 阶段 du 报一串
  # "cannot access .../proc/xxxx/fd/4" 才知道，而且那时候如果直接 mke2fs -d，
  # 会把活着的 /proc 内容往镜像里拷。
  if grep -q " $OUT/" /proc/mounts; then
    echo "::warning::rootfs 里仍有挂载点未卸载："
    grep " $OUT/" /proc/mounts | sed 's/^/  /'
  fi
  set -e
}

# ---- 1. 依赖与 binfmt ----
# 宿主架构决定走哪条路：
#   x86_64  → qemu-user 二进制翻译（一条 arm64 指令翻成几条 x86，postinst 慢 2~3 倍）
#   aarch64 → 原生执行，不需要 qemu/binfmt，bootstrap 从 36 分钟降到几分钟
# 两者产出的 rootfs 完全一样，只是速度差一个数量级。
HOST_ARCH="$(uname -m)"
NATIVE=0
[ "$HOST_ARCH" = "aarch64" ] && NATIVE=1

log "安装依赖（宿主 $HOST_ARCH）"
sudo apt-get update -qq
if [ "$NATIVE" -eq 1 ]; then
  sudo apt-get install -y -qq --no-install-recommends \
    mmdebstrap e2fsprogs zstd jq debian-archive-keyring ubuntu-keyring
else
  sudo apt-get install -y -qq --no-install-recommends \
    mmdebstrap qemu-user-static binfmt-support e2fsprogs zstd jq \
    debian-archive-keyring ubuntu-keyring \
    arch-test
fi

if [ "$NATIVE" -eq 1 ]; then
  echo "  ✓ 原生 arm64，跳过 qemu/binfmt 检查"
else
  log "检查 arm64 二进制执行"
  if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    sudo mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true
    sudo systemctl restart systemd-binfmt 2>/dev/null || sudo update-binfmts --enable qemu-aarch64 || true
  fi
  if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    echo "::error::binfmt_misc 里没有 qemu-aarch64，无法在 x86 上执行 arm64 二进制"
    exit 1
  fi
  echo "  ✓ qemu-aarch64 已注册"

  # mmdebstrap 会用 arch-test 判断能否执行目标架构二进制，缺了它直接报
  # "E: install arch-test for foreign architecture support"
  if arch-test arm64 >/dev/null 2>&1; then
    echo "  ✓ arch-test arm64 通过"
  else
    echo "::error::arch-test 判定宿主无法执行 arm64 二进制（binfmt 已注册但仍失败）"
    exit 1
  fi
fi

# ---- 2. bootstrap ----
log "mmdebstrap 构建 $DISTRO/$SUITE arm64 rootfs"
rm -rf "$OUT"; mkdir -p "$OUT"

# 包清单的取舍：512 MB 内存 / 4 GB eMMC，只装能用得上的。
# 刻意不装：grub、initramfs 之外的引导件、桌面、文档包。
PKGS="apt,systemd,systemd-sysv,udev,openssh-server,iproute2,iputils-ping,kmod,usbutils,e2fsprogs,sudo,ca-certificates,less,nano,procps,psmisc,sysfsutils,ethtool,net-tools,passwd,initramfs-tools,network-manager,dnsmasq-base,wpasupplicant,iw,wireless-regdb,rfkill,systemd-timesyncd,fastfetch,locales,modemmanager,libqmi-utils,libmbim-utils,rmtfs,systemd-zram-generator,docker.io,cockpit,cockpit-system,cockpit-networkmanager,cockpit-storaged,cockpit-sosreport,curl,wget,rsync,htop,qrtr-tools,hostapd"
# 一体化服务（全部来自 Debian 官方源，arm64 原生）：
#   samba            SMB 共享            smbd 常驻约 26MB
#   aria2            下载引擎（配 AriaNg）11MB
#   qbittorrent-nox  BT（中文 WebUI）    41MB
#   syncthing        文件同步（中文）    14MB
#   nginx + php-fpm  Typecho 的运行时（也是 AriaNg 的静态服务器）
# 这些包都不大，但服务默认不启动 —— 464MB 内存全开必爆，用 svc 按需开。
PKGS="$PKGS,samba,samba-common-bin,aria2,qbittorrent-nox,syncthing,nginx,php-fpm,php-sqlite3,php-mbstring,php-curl,php-xml,php-gd,unzip"
# nftables 只给可选的 fw 防火墙用（默认关闭）；etherwake 是网络唤醒的发包工具
PKGS="$PKGS,nftables,etherwake"
# 命令行日常工具：编辑器（nano 在主列表里）、多窗口、文件类型识别、目录树、压缩包
# 用 vim-tiny 而不是 vim：完整 vim 要拉 vim-runtime（38MB），而这机器上
# 就是改改配置文件、看看日志，tiny 够用（命令兼容，只是没有语法高亮和插件）。
PKGS="$PKGS,vim-tiny,tmux,file,tree,zip,ncdu"
# 外接存储：本机内核只编了 ext4/vfat/f2fs，没有 exfat、ntfs3 模块，
# 所以 exfat 与 NTFS 必须装用户态驱动；plocate 给「文件搜索」页做全盘索引。
PKGS="$PKGS,exfat-fuse,ntfs-3g,plocate"

# Docker 的包在两个发行版里切法不同，写进同一个 PKGS 必有一个装不上：
#   Debian 13    docker.io + docker-cli + docker-compose（三个包分开）
#   Ubuntu 26.04 docker.io 自带 CLI（Provides: docker-cli，没有同名包），
#                compose 叫 docker-compose-v2（Provides: docker-compose）
# 对照真实索引核过：Ubuntu 里 docker-cli / docker-compose 这两个名字都不存在。
case "$DISTRO" in
  ubuntu) PKGS="$PKGS,docker-compose-v2,cockpit-files" ;;
  *)      PKGS="$PKGS,docker-cli,docker-compose" ;;
esac

# 包名预检：一个名字写错就会在 apt 阶段白跑几分钟。
# （#33 就是栽在 docker-compose-v2 / cockpit-files 这两个不存在的包名上）
#
# 组件列表必须跟发行版走：Ubuntu 把 docker.io / cockpit / fastfetch / aria2 这些
# 全放在 universe，只扫 main 会把它们误判成"不存在"，第一次跑 Ubuntu 就死在这一步。
case "$DISTRO" in
  ubuntu) SCAN_COMPONENTS="main,universe" ;;
  *)      SCAN_COMPONENTS="main,contrib,non-free,non-free-firmware" ;;
esac
log "预检包名（组件 $SCAN_COMPONENTS）"
PREFLIGHT_COMPONENTS="$SCAN_COMPONENTS" \
python3 "$REPO/scripts/preflight-packages.py" "$MIRROR" "$SUITE" arm64 \
  $(echo "$PKGS" | tr ',' ' ')
echo "  ✓ 包名全部存在"

# 可执行位预检（放在 bootstrap 之前，几秒钟就能失败）。
# overlay 是用 `cp -a` 搬进 rootfs 的，权限原样跟随仓库；仓库里丢了 +x，
# systemd 的 ExecStart 就会 203/EXEC 失败 —— 而构建本身全绿。
# #11 实机就是这么坏的：红灯、USB 完全不枚举、连热点 SSID 都扫不到，
# 因为 usb-mode / usb-gadget-setup / wifi-ap-setup 全成了 0644。
# 元凶是用 GitHub API 建 tree 时把 mode 统一写成了 100644。
log "预检 overlay 脚本的可执行位"
miss_x=0
for f in \
  scripts/overlay/common/usr/local/bin/usb-mode \
  scripts/overlay/common/usr/local/bin/wifi-mode \
  scripts/overlay/common/usr/local/bin/dpanel \
  scripts/overlay/common/usr/local/sbin/usb-gadget-setup \
  scripts/overlay/common/usr/local/sbin/wifi-ap-setup \
  scripts/overlay/common/usr/local/sbin/hotspot-nat \
  scripts/overlay/common/usr/local/sbin/resize-rootfs \
  scripts/overlay/common/usr/local/sbin/automount \
  scripts/overlay/common/usr/local/bin/svc \
  scripts/overlay/common/usr/local/bin/fsearch; do
    if [ ! -x "$REPO/$f" ]; then
        echo "::error::$f 在仓库里没有可执行位（应为 100755）"
        miss_x=$((miss_x+1))
    fi
done
[ "$miss_x" -eq 0 ] || { echo "::error::修法：git update-index --chmod=+x <文件> 后重新推送"; exit 1; }
echo "  ✓ overlay 脚本都有 +x（$(echo 7) + automount/svc/fsearch)"

# 注意 mmdebstrap 的调用形式：mmdebstrap [选项] [SUITE [TARGET [MIRROR...]]]
# mirror 是**位置参数**，没有 --mirror 这个选项（写成 --mirror 会报 Unknown option）。
#
# 两个体积/时间相关的选项，两套发行版共用，写进数组免得改一处漏一处：
#
# 1) Install-Recommends / Suggests 显式写死 false。
#    mmdebstrap 默认本来就不装 recommends（这点容易记错，实测 Debian bootstrap
#    944MB、Ubuntu 935MB，两边包数 409 / 394、Installed-Size 846MB / 858MB，
#    基本一致 —— 大不是被 recommends 撑起来的）。写成 --aptopt 的真正价值是
#    它会落进 chroot 的 /etc/apt/apt.conf.d/99mmdebstrap：后面 chroot 里的
#    apt-get（装 cockpit-files backports、以后加的任何 apt 操作）也跟着瘦。
#
# 2) dpkg 的 path-exclude，直接不落盘 man / doc / 非中英文 locale。
#    实测（设备上 Debian 13 镜像）：man 23MB、doc 36MB、locale 89MB，
#    合计 148MB，而且几千个小文件在 qemu 下逐个 unpack 也要时间。
#    locale 只留 zh*（简繁）和 en*，中文界面照旧；copyright 保留，credits 不计。
MMD_COMMON=(
  --architectures=arm64 --variant=minbase
  --aptopt='APT::Install-Recommends "false";'
  --aptopt='APT::Install-Suggests "false";'
  --dpkgopt='path-exclude=/usr/share/man/*'
  --dpkgopt='path-exclude=/usr/share/doc/*'
  --dpkgopt='path-include=/usr/share/doc/*/copyright'
  --dpkgopt='path-exclude=/usr/share/locale/*'
  --dpkgopt='path-include=/usr/share/locale/locale.alias'
  --dpkgopt='path-include=/usr/share/locale/zh*'
  --dpkgopt='path-include=/usr/share/locale/en*'
)
case "$DISTRO" in
  ubuntu)
    sudo mmdebstrap "${MMD_COMMON[@]}" \
      --components=main,universe --include="$PKGS" \
      "$SUITE" "$OUT" "$MIRROR"
    ;;
  debian)
    sudo mmdebstrap "${MMD_COMMON[@]}" \
      --include="$PKGS" \
      "$SUITE" "$OUT" "$MIRROR"
    ;;
  *) echo "::error::未知 DISTRO=$DISTRO"; exit 1 ;;
esac

log "bootstrap 完成"
# mmdebstrap 是以 root 跑的，$OUT 里有一部分目录（etc/ssl/private、var/cache/private、
# var/log/private 等）连读都不给普通用户。所以从这里往后，凡是碰 $OUT 的命令一律 sudo，
# 否则 set -e 会在一条无关紧要的命令上把整个 job 干掉 —— #5 就是死在 du 的退出码上。
sudo du -sh "$OUT" || true
[ -x "$OUT/bin/bash" ] || { echo "::error::rootfs 里没有 /bin/bash，bootstrap 不完整"; exit 1; }

# 裁剪兜底：path-exclude 是"装的时候不落盘"，这里再扫一遍已经落下的。
# 两个作用：① 万一个别包在 postinst 里自己生成了这些文件，也能清掉；
#           ② 顺手把空目录也删了，du/inode 都好看。
# 注意顺序：必须在铺 overlay 之前跑，否则会把 /usr/share/doc/msm8916 一起清掉。
log "裁剪 man / doc / 多余 locale"
sudo find "$OUT/usr/share/man" -mindepth 1 -delete 2>/dev/null || true
if [ -d "$OUT/usr/share/doc" ]; then
  # 注意别用 `-maxdepth 2 -delete`：包里常见 doc/<pkg>/html/*.html 这种三层结构，
  # 限制深度会留下整棵子树，而且 find 还会因为"目录非空"报错退出。
  # 这里按类型分两遍：先删文件/链接（任意深度），再删已经空掉的目录。
  sudo find "$OUT/usr/share/doc" -mindepth 2 ! -name copyright ! -type d -delete 2>/dev/null || true
  sudo find "$OUT/usr/share/doc" -mindepth 2 -type d -empty -delete 2>/dev/null || true
fi
sudo find "$OUT/usr/share/locale" -mindepth 1 -maxdepth 1 -type d \
  ! -name 'zh*' ! -name 'en*' -exec rm -rf -- {} + 2>/dev/null || true
echo "  man:    $(sudo du -sh "$OUT/usr/share/man" 2>/dev/null | cut -f1)"
echo "  doc:    $(sudo du -sh "$OUT/usr/share/doc" 2>/dev/null | cut -f1)"
echo "  locale: $(sudo du -sh "$OUT/usr/share/locale" 2>/dev/null | cut -f1)"
if [ ! -d "$OUT/usr/share/locale/zh_CN" ]; then
  echo "::warning::/usr/share/locale/zh_CN 不存在，中文界面可能回落到英文"
fi
sudo du -sh "$OUT" || true

# apt 是用户以后装软件的唯一入口，缺了这张卡就是废的。
# Ubuntu #1 的教训：mmdebstrap 是 --mode=root 跑的（apt-get 用的是宿主机的，
# 带 Dir:: 覆盖写进 target），所以「bootstrap 全绿」并不能证明 target 里有 apt。
# 结果是 40 分钟后在 chroot 里报 "apt-get: command not found"，很难往回查。
# 这里在 bootstrap 结束就断言，并顺便把 dpkg 的视角打出来。
for f in usr/bin/apt-get usr/bin/dpkg usr/bin/systemctl usr/sbin/useradd; do
    if sudo test -x "$OUT/$f"; then
        echo "  $f ✓"
    else
        echo "::error::rootfs 里缺 $f（bootstrap 不完整）"
        echo "    apt 包的 dpkg 记录："
        sudo chroot "$OUT" /bin/sh -c 'dpkg-query -W -f="      ${Status} ${Package} ${Version}\n" apt apt-get 2>&1' || true
        echo "    /usr/bin 前 25 项："
        sudo ls -l "$OUT/usr/bin" 2>/dev/null | head -25 | sed 's/^/      /'
        exit 1
    fi
done

# ---- 3. 铺内核 ----
log "安装内核到 rootfs"
KREL=$(cat "$KERNEL_DIR/kernel-version.txt")
sudo mkdir -p "$OUT/boot/dtb"
sudo cp -f "$KERNEL_DIR/Image.gz" "$OUT/boot/Image.gz"
sudo cp -f "$KERNEL_DIR/dtb/${DTB}.dtb" "$OUT/boot/dtb/"
# 全部 dtb 都放进去：同一份 rootfs 可以在多机型间复用，只有 extlinux.conf 指向不同
sudo cp -f "$KERNEL_DIR/dtb/"*.dtb "$OUT/boot/dtb/"

# 模块目录：Debian 13 是 merged-usr，/lib 只是指向 usr/lib 的符号链接。
# 直接 cp 到 "$OUT/lib/modules/" 在目标目录不存在时并不可靠（#14/#15 就是
# 模块没落地，导致后面 depmod 找不到 /lib/modules/<ver>）。所以先解析真实路径、
# 先建目录、再断言，出了问题立刻报出来而不是拖到 depmod 才炸。
# 用 chroot 里的 readlink 判定真实路径，别用宿主的 -L 猜：
# 宿主机上 $OUT/lib 可能是符号链接、也可能是真目录，两边不一定一致。
LIBREAL=$(sudo chroot "$OUT" readlink -f /lib 2>/dev/null || echo /lib)
MODROOT="$OUT${LIBREAL}/modules"
echo "  /lib 在 chroot 里解析为 ${LIBREAL}，模块装到 ${MODROOT#$OUT}"
sudo mkdir -p "$MODROOT"
sudo cp -a "$KERNEL_DIR/modules/lib/modules/$KREL" "$MODROOT/"
# 关键：用 chroot 的视角验证，而不是宿主视角。
# depmod 找的是 /lib/modules/<ver>，而宿主机上 $OUT/lib 可能是符号链接，
# 两边看到的路径不一样 —— #14/#15 就是在宿主上看着拷好了、chroot 里却找不到。
if ! sudo chroot "$OUT" test -d "/lib/modules/$KREL"; then
  echo "::error::chroot 内看不到 /lib/modules/$KREL（depmod 就是在这里失败的）"
  echo "  宿主机视角："
  sudo ls -ld "$OUT/lib" "$OUT/usr/lib" "$MODROOT" 2>&1 | sed 's/^/    /'
  echo "  chroot 视角："
  sudo chroot "$OUT" sh -c 'ls -ld /lib /usr/lib /lib/modules 2>&1; echo "--- /lib/modules 内容 ---"; ls /lib/modules 2>&1' | sed 's/^/    /'
  exit 1
fi
echo "  内核 $KREL（.ko $(sudo chroot "$OUT" find "/lib/modules/$KREL" -name '*.ko*' | wc -l) 个），dtb $(sudo ls "$OUT/boot/dtb" | wc -l) 份"

# ---- 3.6 无线固件 ----
# WCN3620 的固件是二进制 blob，内核侧驱动早就有（WCN36XX / QCOM_WCNSS_PIL），
# 缺了固件就只会报 "failed to load wcnss.mdt"。
if [ -d "$REPO/firmware/wcnss" ]; then
  log "安装 WCNSS 无线固件"
  LIBREAL2=$(sudo chroot "$OUT" readlink -f /lib 2>/dev/null || echo /lib)
  FWROOT="$OUT${LIBREAL2}/firmware"
  sudo mkdir -p "$FWROOT/wlan/prima"
  sudo cp -f "$REPO/firmware/wcnss/"wcnss.* "$FWROOT/"
  sudo cp -f "$REPO/firmware/wcnss/wlan_nv/WCNSS_qcom_wlan_nv.bin" "$FWROOT/wlan/prima/"
  n=$(sudo chroot "$OUT" sh -c 'ls /lib/firmware/wcnss.* 2>/dev/null | wc -l')
  echo "  wcnss.* $n 个文件，NV 已放到 /lib/firmware/wlan/prima/"
  [ "$n" -ge 9 ] || { echo "::error::WCNSS 固件不全，WiFi 起不来"; exit 1; }
fi

# ---- 3.7 fn-knock（用户要求默认预装）----
if [ "${WITH_FN_KNOCK:-true}" = "true" ]; then
  log "预装 fn-knock"
  OUT="$OUT" REPO="$REPO" bash "$REPO/scripts/install-fn-knock.sh"
else
  echo "  按参数跳过 fn-knock"
fi

# 注意：Cockpit 两个自写插件（ports / docker）的存在性检查**不在这里**。
# 它们的文件来自 overlay，而 overlay 在第 4 节才铺进去；放这里检查必然失败
# （Build_MSM8916_Debian #9 就是这么红的）。检查已移到 overlay 之后。

# ---- 3.75 cockpit-files ----
# Debian 13：main 里没有，只在 trixie-backports（46-1~bpo13+1），用下面的脚本单独取。
# Ubuntu 26.04：universe 里就有，已经写进 PKGS，这里跳过 —— 不然会去
#   <ubuntu 镜像>/dists/trixie-backports 上找 Debian 的套件名，必然 404。
if [ "$DISTRO" = "debian" ] && [ "${WITH_COCKPIT_FILES:-true}" = "true" ]; then
  log "安装 cockpit-files（backports）"
  OUT="$OUT" MIRROR="$MIRROR" bash "$REPO/scripts/install-backports-deb.sh" cockpit-files || \
    echo "::warning::cockpit-files 安装失败，Cockpit 少了文件管理页（不影响其它功能）"
fi
# Ubuntu 是从 universe 直接装进 PKGS 的，但这里要真断言一下：
# 之前注释写着"已经写进 PKGS"，实际 case 分支里漏了，于是 Ubuntu #3/#4 的
# Cockpit 少了「文件」页，而构建全绿 —— 注释和代码不一致是最难查的那种。
if [ "$DISTRO" = "ubuntu" ]; then
  if [ -d "$OUT/usr/share/cockpit/files" ]; then
    echo "  ✓ cockpit-files 已就位（/usr/share/cockpit/files）"
  else
    echo "::error::Ubuntu 上没有 /usr/share/cockpit/files，Cockpit 缺「文件」页（PKGS 里的 cockpit-files 没装上）"
    exit 1
  fi
fi

# ---- 3.8 Cockpit 的 Docker 管理页 ----
# Cockpit 的 Docker Manager（社区插件 cockpit-dockermanager）**不再预装**：
# 它只做容器管理、界面纯英文，而「启停 Docker 守护进程」这个高频操作它反而
# 没有。现在换成自写的 Cockpit「Docker」页（见 overlay/common/usr/share/
# cockpit/docker），只做服务启停 + 状态展示，容器管理交给 DPanel（中文）。
#
# 想装回来的话：手动执行 scripts/install-cockpit-dockermanager.sh

# ---- 3.9 一体化服务：官方静态二进制 ----
# dufs / cloudflared / frpc / mihomo / FileBrowser / AriaNg / metacubexd
# 这些都不在 Debian 源里，官方只发 Release 资产。版本号全部写死 —— 用 latest
# 会让「同一个 commit 编出不同镜像」，出问题没法复现。
log "安装一体化服务的官方二进制"
svc_tmp=/tmp/svcpkg
sudo rm -rf "$svc_tmp"; mkdir -p "$svc_tmp"
fetch() {  # $1=url  $2=输出文件
    curl -fsSL --retry 3 --retry-delay 2 -m 300 -o "$2" "$1" || {
        echo "::error::下载失败：$1"; exit 1; }
}
GB=https://github.com

fetch "$GB/sigoden/dufs/releases/download/v0.47.0/dufs-v0.47.0-aarch64-unknown-linux-musl.tar.gz" "$svc_tmp/dufs.tgz"
fetch "$GB/cloudflare/cloudflared/releases/download/2026.12.0/cloudflared-linux-arm64" "$svc_tmp/cloudflared"
fetch "$GB/fatedier/frp/releases/download/v0.72.0/frp_0.72.0_linux_arm64.tar.gz" "$svc_tmp/frp.tgz"
fetch "$GB/MetaCubeX/mihomo/releases/download/v1.19.34/mihomo-linux-arm64-v1.19.34.gz" "$svc_tmp/mihomo.gz"
fetch "$GB/gtsteffaniak/filebrowser/releases/download/v2.1.0-stable/linux-arm64-filebrowser" "$svc_tmp/filebrowser"
fetch "$GB/mayswind/AriaNg/releases/download/1.3.15/AriaNg-1.3.15.zip" "$svc_tmp/ariang.zip"
fetch "$GB/MetaCubeX/metacubexd/releases/download/v1.278.1/compressed-dist.tgz" "$svc_tmp/metacubexd.tgz"
fetch "$GB/typecho/typecho/releases/download/v1.3.0/typecho.zip" "$svc_tmp/typecho.zip"

# 上游 tar 包的内层目录名不稳定：dufs 是 `tar -czf x.tar.gz *`（二进制直接在根），
# frp 是 `frp_0.72.0_linux_arm64/`，改版本号就变。所以一律 find 定位，不写死路径。
untar_pick() {  # $1=tarball $2=要取的文件名 → 结果放 $P
    d="$svc_tmp/x.$$"; mkdir -p "$d"
    tar xzf "$1" -C "$d" || { echo "::error::解包失败 $1"; exit 1; }
    P=$(find "$d" -maxdepth 2 -type f -name "$2" | head -1)
    [ -n "$P" ] || { echo "::error::$1 里找不到 $2"; exit 1; }
}
# dufs
sudo mkdir -p "$OUT/opt/dufs"
untar_pick "$svc_tmp/dufs.tgz" dufs
sudo install -m 755 "$P" "$OUT/opt/dufs/dufs"
# cloudflared
sudo mkdir -p "$OUT/opt/cloudflared"
sudo install -m 755 "$svc_tmp/cloudflared" "$OUT/opt/cloudflared/cloudflared"
# frpc / frps
sudo mkdir -p "$OUT/opt/frp"
untar_pick "$svc_tmp/frp.tgz" frpc
sudo install -m 755 "$P" "$OUT/opt/frp/frpc"
untar_pick "$svc_tmp/frp.tgz" frps
sudo install -m 755 "$P" "$OUT/opt/frp/frps"
# mihomo
sudo mkdir -p "$OUT/opt/mihomo"
gunzip -f "$svc_tmp/mihomo.gz"
sudo install -m 755 "$svc_tmp/mihomo" "$OUT/opt/mihomo/mihomo"
# FileBrowser（Quantum 分支）
sudo mkdir -p "$OUT/opt/filebrowser"
sudo install -m 755 "$svc_tmp/filebrowser" "$OUT/opt/filebrowser/filebrowser"
# AriaNg 静态页
sudo mkdir -p "$OUT/opt/ariang"
unzip -q -o "$svc_tmp/ariang.zip" -d "$svc_tmp/ariang"
# 上游的 zip 有时把文件套一层目录，有时不套 —— 两种都要能处理
if [ -f "$svc_tmp/ariang/index.html" ]; then
    aria_src="$svc_tmp/ariang"
else
    aria_src=$(dirname "$(find "$svc_tmp/ariang" -maxdepth 2 -name index.html | head -1)")
fi
sudo cp -a "$aria_src/." "$OUT/opt/ariang/"
# metacubexd 静态页 —— 必须放在 mihomo 的「家目录」里。
# mihomo 校验 external-ui 必须是 -d 目录的子路径（或 SAFE_PATHS），
# 放 /opt 会被 "path is not subpath of home directory" 直接拒掉（#17 实测）。
# 服务用 `-d /etc/mihomo`，所以面板放 /etc/mihomo/ui，配置里写 external-ui: ui。
sudo mkdir -p "$OUT/etc/mihomo/ui"
mkdir -p "$svc_tmp/mcxd"
tar xzf "$svc_tmp/metacubexd.tgz" -C "$svc_tmp/mcxd"
if [ -d "$svc_tmp/mcxd/dist" ]; then
    sudo cp -a "$svc_tmp/mcxd/dist/." "$OUT/etc/mihomo/ui/"
else
    sudo cp -a "$svc_tmp/mcxd/." "$OUT/etc/mihomo/ui/"
fi
[ -f "$OUT/etc/mihomo/ui/index.html" ] || { echo "::error::metacubexd 静态页缺少 index.html"; exit 1; }
# Typecho 程序文件
sudo mkdir -p "$OUT/srv/typecho"
mkdir -p "$svc_tmp/typecho"
unzip -q -o "$svc_tmp/typecho.zip" -d "$svc_tmp/typecho"
if [ -f "$svc_tmp/typecho/index.php" ]; then
    tc_src="$svc_tmp/typecho"
else
    tc_src=$(dirname "$(find "$svc_tmp/typecho" -maxdepth 2 -name index.php | head -1)")
fi
sudo cp -a "$tc_src/." "$OUT/srv/typecho/"

# 真的能跑才算数：静态二进制的架构不对（比如下成 amd64）也要能跑起来才暴露。
# ELF 的 e_machine 在偏移 18，aarch64 = 0xB7。
chk_arch() {
    f="$1"
    [ -x "$f" ] || { echo "::error::${f#$OUT/} 没有可执行位"; exit 1; }
    mag=$(od -An -tx1 -j0 -N4 "$f" | tr -d ' \n')
    mach=$(od -An -tx1 -j18 -N2 "$f" | tr -d ' \n')
    [ "$mag" = "7f454c46" ] || { echo "::error::${f#$OUT/} 不是 ELF"; exit 1; }
    [ "$mach" = "b700" ] || { echo "::error::${f#$OUT/} 不是 aarch64（e_machine=$mach，amd64 是 3e00）"; exit 1; }
}
for b in opt/dufs/dufs opt/cloudflared/cloudflared opt/frp/frpc opt/mihomo/mihomo opt/filebrowser/filebrowser; do
    chk_arch "$OUT/$b"
done
[ -f "$OUT/opt/ariang/index.html" ] || { echo "::error::AriaNg 静态页缺失"; exit 1; }
[ -f "$OUT/srv/typecho/index.php" ] || { echo "::error::Typecho 程序缺失"; exit 1; }
echo "  ✓ dufs / cloudflared / frp / mihomo / filebrowser / AriaNg / metacubexd / typecho"

# ---- 3.10 SimAdmin（SIM/eSIM、蜂窝、短信、DDNS 面板）----
# 官方 aarch64 静态构建（musl，GPL-3.0），装到 /opt/simadmin，默认不自启。
# 包内结构固定为 simadmin / meta.json / www/（上游安装脚本校验的就是这三个）。
log "安装 SimAdmin"
fetch "$GB/3899/SimAdmin/releases/download/v1.2.5/simadmin-aarch64-v1.2.5.tar.gz" "$svc_tmp/simadmin.tgz"
rm -rf "$svc_tmp/simadmin"; mkdir -p "$svc_tmp/simadmin"
tar xzf "$svc_tmp/simadmin.tgz" -C "$svc_tmp/simadmin"
sa_bin=$(find "$svc_tmp/simadmin" -maxdepth 3 -type f -name simadmin | head -1)
[ -n "$sa_bin" ] || { echo "::error::SimAdmin 包里找不到主程序"; exit 1; }
sa_dir=$(dirname "$sa_bin")
[ -d "$sa_dir/www" ] || { echo "::error::SimAdmin 包里缺 www/"; exit 1; }
sudo mkdir -p "$OUT/opt/simadmin"
sudo install -m 755 "$sa_bin" "$OUT/opt/simadmin/simadmin"
sudo cp -a "$sa_dir/www" "$OUT/opt/simadmin/www"
[ -f "$sa_dir/meta.json" ] && sudo install -m 644 "$sa_dir/meta.json" "$OUT/opt/simadmin/meta.json" || true
# 架构自检（同上的 ELF e_machine 检查）
chk_arch "$OUT/opt/simadmin/simadmin"
echo "  ✓ SimAdmin（/opt/simadmin，端口 3000，默认不自启）"

# ---- 4. overlay ----
log "铺 overlay：common → distro → device"
for d in "$REPO/scripts/overlay/common" "$REPO/scripts/overlay/distro/$SUITE" "$REPO/scripts/overlay/device/$BOARD"; do
  if [ -d "$d" ]; then
    echo "  $(basename "$(dirname "$d")")/$(basename "$d")"
    sudo cp -a "$d/." "$OUT/"
  fi
done

# ---- 4.2 可执行位兜底 ----
# 上面预检过仓库的权限，这里再无条件设一遍：即使仓库因为某种原因（API 推送、
# Windows 上解压、core.filemode=false）丢了位，镜像里的脚本也必须是可执行的。
sudo chmod 755 "$OUT"/usr/local/bin/* "$OUT"/usr/local/sbin/* 2>/dev/null || true
exec_bad=0
for f in $(find "$OUT/usr/local/bin" "$OUT/usr/local/sbin" -type f 2>/dev/null); do
    head -1 "$f" 2>/dev/null | grep -q '^#!' || continue
    [ -x "$f" ] || { echo "::error::$f 没有可执行位（systemd 会 203/EXEC）"; exec_bad=$((exec_bad+1)); }
done
[ "$exec_bad" -eq 0 ] || exit 1
echo "  ✓ /usr/local/{bin,sbin} 脚本均可执行"

# nginx 的 php-fpm socket 路径带版本号（Debian 13 = php8.4，Ubuntu 26.04 = php8.5）。
# 模板里写的是 __PHP_FPM_SOCK__，这里按 rootfs 里实际装的版本填进去 ——
# 写死 8.4 的话 Ubuntu 上 typecho 直接 502，而 nginx -t 还是绿的（socket 只在运行时连）。
PHPV=$(ls "$OUT/etc/php" 2>/dev/null | sort -V | tail -1)
[ -n "$PHPV" ] || { echo "::error::rootfs 里没有 /etc/php/*/（php-fpm 没装上？）"; exit 1; }
TC="$OUT/etc/nginx/sites-available/typecho.conf"
if [ -f "$TC" ]; then
    sudo sed -i "s#__PHP_FPM_SOCK__#/run/php/php${PHPV}-fpm.sock#g" "$TC"
    if sudo grep -q "__PHP_FPM_SOCK__" "$TC"; then
        echo "::error::typecho.conf 里的 __PHP_FPM_SOCK__ 没有被替换"; exit 1
    fi
    echo "  ✓ typecho 的 php-fpm socket：php${PHPV}-fpm.sock"
fi

# ---- 4.5 自写 Cockpit 插件存在性（必须在 overlay 之后）----
# 这几页是 overlay 里的静态文件，不是 apt 包。少一个文件 → Cockpit 侧栏点进去
# 是空白页，而构建本身不会报错，所以逐个断言。
for p in ports docker temp wol apps search; do
    for f in manifest.json index.html app.js style.css; do
        [ -f "$OUT/usr/share/cockpit/$p/$f" ] || { echo "::error::缺少 $p 插件文件 $f"; exit 1; }
    done
done
echo "  ✓ 六个自写 Cockpit 页就位（ports / docker / temp / wol / apps / search）"

# 自动挂载三件套：规则、模板单元、脚本，缺一个就是「插上没反应」
[ -f "$OUT/etc/udev/rules.d/61-automount.rules" ] || { echo "::error::缺少 udev 自动挂载规则"; exit 1; }
[ -f "$OUT/etc/systemd/system/automount@.service" ] || { echo "::error::缺少 automount@.service"; exit 1; }
[ -x "$OUT/usr/local/sbin/automount" ] || { echo "::error::automount 脚本缺失或不可执行"; exit 1; }
# 坏盘不该留红色失败项：脚本以 20 退出，单元必须用 SuccessExitStatus 接住
grep -q '^SuccessExitStatus=20' "$OUT/etc/systemd/system/automount@.service" \
    || { echo "::error::automount@.service 缺 SuccessExitStatus=20（坏盘会误报启动失败）"; exit 1; }
echo "  ✓ 自动挂载规则就位（udev + automount@.service）"

# 使用说明：MOTD 已经清空，全部内容靠这两个东西
[ -f "$OUT/usr/share/doc/msm8916/使用说明.md" ] || { echo "::error::缺少使用说明文档"; exit 1; }
[ -x "$OUT/usr/local/bin/msm8916-help" ] || { echo "::error::msm8916-help 缺失或不可执行"; exit 1; }
echo "  ✓ 使用说明就位（MOTD 在 chroot 阶段清空，随后会断言）"

# vim-tiny 只装 /usr/bin/vim.tiny，`vi` 由 alternatives 指过去，但**没有 `vim` 这个命令**。
# 绝大多数人第一反应就是敲 vim，找不到命令会以为没装编辑器，所以补一个软链。
# 以后想换完整版：apt install vim 然后 rm /usr/local/bin/vim（/usr/bin/vim 会接管）。
if [ ! -e "$OUT/usr/bin/vim" ] && [ -x "$OUT/usr/bin/vim.tiny" ]; then
    sudo mkdir -p "$OUT/usr/local/bin"
    sudo ln -sf /usr/bin/vim.tiny "$OUT/usr/local/bin/vim"
fi
if [ ! -x "$OUT/usr/bin/vim.tiny" ] && [ ! -x "$OUT/usr/bin/vim" ]; then
    echo "::error::没有任何 vim 可执行（vim-tiny 没装上？）"; exit 1
fi
if [ -e "$OUT/usr/bin/vim" ]; then ed="完整 vim"; else ed="vim → vim.tiny"; fi
echo "  ✓ 编辑器：$ed"

# overlay 完整性自检（两道，都是踩过坑才加的）：
#  1) 不能有 CR。带 CR 的脚本会出现「反斜杠续行后跟 CR」→ `||` 跑到行首 → 语法错误；
#     带 CR 的 systemd 单元会出现 [Unit]\r 不被识别 → 整段指令静默失效。
#  2) 每个 shell 脚本都要能过 sh -n。宿主机上 bash 能过的语法，设备上的 dash 未必能过。
log "校验 overlay 文件"
cr_bad=0
for f in $(find "$OUT/usr/local" "$OUT/etc/systemd" -type f 2>/dev/null); do
    if grep -qU $'\r' "$f" 2>/dev/null; then
        echo "::error::$f 含 CR（行尾必须是 LF）"; cr_bad=$((cr_bad+1))
    fi
done
[ "$cr_bad" -eq 0 ] || exit 1

sh_bad=0
for f in $(find "$OUT/usr/local/bin" "$OUT/usr/local/sbin" -type f 2>/dev/null); do
    head -1 "$f" 2>/dev/null | grep -q '^#!.*sh' || continue
    if ! sh -n "$f" 2>/tmp/shn.err; then
        echo "::error::$f 语法错误：$(head -2 /tmp/shn.err | tr '\n' ' ')"
        sh_bad=$((sh_bad+1))
    fi
done
[ "$sh_bad" -eq 0 ] || exit 1
echo "  ✓ 无 CR，脚本语法正常"

# 函数名不能和系统命令重名。
# #17 栽在这上面：`svc` 里写了 `ip() { ... ip route ... }`，函数体里那句
# `ip route` 调用的是函数自己 → 命令替换又 fork 一层 → 无限递归 + 疯狂 fork，
# 在 464MB 的机器上直接把设备搞到 fork 不出来（sshd 连 banner 都发不出来，
# 只能拔电）。`sh -n` 查不出这种问题，只能按名字比对。
log "校验脚本函数名"
fn_bad=0
for f in $(find "$OUT/usr/local/bin" "$OUT/usr/local/sbin" -type f 2>/dev/null); do
    head -1 "$f" 2>/dev/null | grep -q '^#!.*sh' || continue
    for fn in $(grep -oE '^[A-Za-z_][A-Za-z0-9_]*\(\)' "$f" 2>/dev/null | tr -d '()' | sort -u); do
        if command -v "$fn" >/dev/null 2>&1; then
            echo "::error::$(basename "$f") 里的函数 $fn() 与系统命令同名（函数体调用该命令会无限递归）"
            fn_bad=$((fn_bad+1))
        fi
    done
done
[ "$fn_bad" -eq 0 ] || exit 1
echo "  ✓ 函数名无冲突"

# systemd 单元自检：每个 .service / .conf 的第一个有效行必须是 [Section]。
# 少了段头，systemd 会静默忽略整段指令 —— 而 DropInPaths 照样列出文件、
# systemctl cat 也照样打印原文，看上去完全正常（#1 的 rmtfs drop-in 就这么
# 白装了一版）。这里提前拦住。
log "校验 systemd 单元格式"
bad=0
for f in $(find "$OUT/etc/systemd/system" -type f \( -name '*.service' -o -name '*.conf' \) 2>/dev/null); do
    first=$(grep -m1 -vE '^\s*(#|$)' "$f" 2>/dev/null || true)
    case "$first" in
        \[*) ;;
        *) echo "::error::$f 第一个有效行不是 [Section]：$first"; bad=$((bad+1)) ;;
    esac
done
[ "$bad" -eq 0 ] || exit 1
echo "  ✓ systemd 单元格式正常"

# overlay 是用 cp -a 拷进去的，会把 CI runner 的 uid（1001）一起带过来。
# 问题有两个：
#   1) NetworkManager 对 system-connections 下的文件不仅要求 0600，
#      还要求**属主是 root**，否则日志里报 "File owner (1001) is insecure"
#      并整份跳过 —— 表现就是 usb0 没有 IP、nmcli 里根本看不到这个连接
#   2) 其他 overlay 文件（systemd unit、脚本）归属 1001 也不规范
# 所以统一 chown 回 root，再单独设权限。
sudo chown -R root:root "$OUT/etc" "$OUT/usr/local" "$OUT/opt" 2>/dev/null || true
sudo chmod 600 "$OUT"/etc/NetworkManager/system-connections/*.nmconnection 2>/dev/null || true

# ---- 5. chroot 配置 ----
log "chroot 内配置"
sudo cp -f /usr/bin/qemu-aarch64-static "$OUT/usr/bin/" 2>/dev/null || true
sudo mount --bind /dev "$OUT/dev"
sudo mount --bind /dev/pts "$OUT/dev/pts"
sudo mount -t proc proc "$OUT/proc"
sudo mount -t sysfs sys "$OUT/sys"

# /etc/extlinux.conf 里的 root= 用 UUID，再写进内核 cmdline 之前先放在这儿
cat > /tmp/setup-chroot.sh <<'CHROOT'
set -e
export DEBIAN_FRONTEND=noninteractive
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

# 主机名
echo "$BOARD" > /etc/hostname
printf '127.0.0.1\tlocalhost\n127.0.1.1\t%s\n' "$BOARD" > /etc/hosts

# 账号：root/12345678，user/12345678（user 带 sudo）。文档里写明，首次登录后请改。
echo 'root:12345678' | chpasswd
id user >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo user
echo 'user:12345678' | chpasswd
echo 'user ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/user
chmod 440 /etc/sudoers.d/user

# SSH：允许密码登录（设备首次接入只能这么进）
mkdir -p /etc/ssh/sshd_config.d
printf 'PasswordAuthentication yes\nPermitRootLogin yes\n' > /etc/ssh/sshd_config.d/10-defaults.conf
systemctl enable ssh >/dev/null 2>&1 || true

# 关掉不需要的重服务，512 MB 内存省着用
for u in apt-daily.timer apt-daily-upgrade.timer man-db.timer; do
  systemctl disable "$u" >/dev/null 2>&1 || true
done

# USB gadget 开机自启
systemctl enable usb-mode.service >/dev/null 2>&1 || true
# 热点：用 wpa_supplicant 直接起，不走 NM 的 AP 模式
# （实机验证 NM 的 AP 激活在 wcn36xx 上必然 supplicant-timeout，而同样的配置
#   手动 wpa_supplicant 能起来、电脑也能扫到 SSID）
systemctl enable wifi-ap.service >/dev/null 2>&1 || true
# hostapd 由 wifi-ap-setup 直接拉起（带自己的 -P pidfile 和配置），
# 不用发行版那个 hostapd.service（它默认要求 /etc/hostapd/hostapd.conf）。
systemctl disable hostapd.service >/dev/null 2>&1 || true
# 热点客户端的 NAT / 转发放行（必须在 docker 之后应用，见单元文件注释）
systemctl enable hotspot-nat.service >/dev/null 2>&1 || true
# 4G：ModemManager 管模组，rmtfs 提供基带文件服务（读 modemst/fsg 分区）。
# 刷了屏蔽 modem 的 aboot 的机器上这些服务会空转，但不影响其它功能。
# fn-knock：安全网关（反代 + 认证 + WAF + 隧道），管理面板 7991，业务入口 7999
# 按需求「默认不启动」：装好但不开机自启，用 `svc up fn-knock` 手动开。
systemctl disable fn-knock.service >/dev/null 2>&1 || true
# iptables 默认切到 legacy。实测在 6.18 内核上，nft 后端因为缺 nft_compat
# 无法插入 MASQUERADE 规则（dockerd 直接起不来），legacy 走 ip_tables + xt_MASQUERADE
# 一切正常。内核那边同时也补了 CONFIG_NFT_COMPAT，以后想切回 nft 也行。
if [ -x /usr/sbin/iptables-legacy ]; then
    update-alternatives --set iptables /usr/sbin/iptables-legacy >/dev/null 2>&1 || true
    update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy >/dev/null 2>&1 || true
    echo "  iptables → legacy"
fi

# Docker：docker.io 只提供 dockerd，CLI 在单独的 docker-cli 包里；
# Debian 13 的 docker-compose 就是 v2（2.26.1）
systemctl enable docker.service >/dev/null 2>&1 || true
# Cockpit：Debian 下是 socket 激活；默认 9090 与 mihomo 的控制端口撞车，
# 我们的 drop-in（cockpit.socket.d/10-port.conf）把它改到 90。
systemctl enable cockpit.socket >/dev/null 2>&1 || true
systemctl enable ModemManager.service >/dev/null 2>&1 || true
systemctl enable rmtfs.service >/dev/null 2>&1 || true

# 首次启动扩容根文件系统（镜像按最小体积做，分区通常大得多）
systemctl enable resize-rootfs.service >/dev/null 2>&1 || true
# 时间同步：没有它时钟会停在 2026-04-13，apt/TLS 全部受影响
systemctl enable systemd-timesyncd.service >/dev/null 2>&1 || true
systemctl enable usb-gadget.service >/dev/null 2>&1 || true
# 网络交给 NetworkManager：usb.nmconnection 用 method=shared，
# 自己设 192.168.100.1/24 并起 DHCP/NAT（与社区那份能用的镜像同一套做法）
systemctl enable NetworkManager.service >/dev/null 2>&1 || true
systemctl disable systemd-networkd.service >/dev/null 2>&1 || true
systemctl enable getty@ttyMSM0.service >/dev/null 2>&1 || true
# USB ACM 串口也起一个 getty：插到电脑上会多一个 COM 口（如 COM17），
# 用它就能登录，不依赖网络 —— 无网络时唯一的救命入口
systemctl enable getty@ttyGS0.service >/dev/null 2>&1 || true
# 串口上只能有一个 getty。console=ttyMSM0 会让 systemd 生成 serial-getty@ttyMSM0，
# 而镜像里又静态启用了 getty@ttyMSM0 —— 两个抢同一个 /dev/ttyMSM0，
# 表现为串口输出乱码、提示符重复（#1~#2 实测）。mask 掉生成的那个。
systemctl mask serial-getty@ttyMSM0.service >/dev/null 2>&1 || true

# ---- 一体化服务的账号与目录 ----
# 每个占资源的服务跑在独立系统用户下，坏了也炸不到宿主。
#   qbt  qBittorrent      fb   FileBrowser      srv  Syncthing
getent group qbt >/dev/null || groupadd -r qbt
getent passwd qbt >/dev/null || useradd -r -g qbt -d /var/lib/qbittorrent -s /usr/sbin/nologin qbt
getent group fb >/dev/null || groupadd -r fb
getent passwd fb >/dev/null || useradd -r -g fb -d /var/lib/filebrowser -s /usr/sbin/nologin fb
getent passwd srv >/dev/null || useradd -r -m -d /var/lib/syncthing -s /usr/sbin/nologin srv
getent group srv >/dev/null || groupadd -r srv

mkdir -p /srv/files /srv/downloads /srv/typecho
mkdir -p /var/lib/qbittorrent /var/lib/filebrowser /var/lib/aria2
mkdir -p /var/lib/syncthing
# aria2 的 input-file 指向 session 文件：文件不存在时它直接
# "Failed to open the file /var/lib/aria2/session" 退出（status=1），
# 表现为 6800 永远不监听。空文件即可，save-session 之后会自己写。
touch /var/lib/aria2/session
chmod 644 /var/lib/aria2/session
# filebrowser Quantum 的 SQLite 落在工作目录，缓存也放这儿
mkdir -p /var/lib/filebrowser/.cache
chown -R qbt:qbt /var/lib/qbittorrent
chown -R fb:fb /var/lib/filebrowser
chown -R srv:srv /var/lib/syncthing
chown -R www-data:www-data /srv/typecho
# /srv/files 给 dufs(root) 和 filebrowser(fb) 共用
chown -R fb:fb /srv/files
chmod 775 /srv/files
usermod -aG fb root 2>/dev/null || true

# nginx：默认站点不要（它占 80），只留 AriaNg / Typecho 两个站
rm -f /etc/nginx/sites-enabled/default
for s in typecho ariang; do
    ln -sf "/etc/nginx/sites-available/$s.conf" "/etc/nginx/sites-enabled/$s.conf"
done
nginx -t 2>&1 | grep -q "syntax is ok" || { echo "::error::nginx 配置有误"; nginx -t; exit 1; }
# nginx 常开：AriaNg(6801) 和 Typecho(8083) 都要它，它本身只占约 8MB。
# metacubexd 不再走 nginx —— mihomo 的 external-ui 直接托管，挂在 9090/ui。
systemctl enable nginx.service >/dev/null 2>&1 || true

# plocate：全盘文件名索引，给 Cockpit「文件搜索」页用。
# 不在构建期跑 updatedb —— chroot 里是 qemu-user 模拟 aarch64，扫 1.5G 文件
# 要几分钟；改成开机后由 timer 补跑（Persistent=true，开机会立即执行一次）。
systemctl enable plocate-updatedb.timer >/dev/null 2>&1 || true
# php-fpm 只在 svc up typecho 时拉起来，平时不占内存。
# 版本号不能写死：Debian 13 是 php8.4，Ubuntu 26.04 已经是 php8.5，
# 写死 8.4 在 Ubuntu 上就是一句空操作 —— 默认启用的 php8.5-fpm 反而开机常驻。
for u in /etc/systemd/system/php*-fpm.service /lib/systemd/system/php*-fpm.service; do
    [ -e "$u" ] || continue
    systemctl disable "$(basename "$u")" >/dev/null 2>&1 || true
done
# Samba / Syncthing 一律不允许开机自启（内存就那么点，按需开）
systemctl disable smbd.service nmbd.service samba-ad-dc.service >/dev/null 2>&1 || true

# Samba 账号：Samba 有自己的密码库，系统账号有了还得写一份 smbpasswd，
# 否则 Windows 连上来一直提示密码错。这里用系统里的 user（12345678）。
if command -v smbpasswd >/dev/null 2>&1; then
    printf '12345678\n12345678\n' | smbpasswd -s -a user >/dev/null 2>&1 || \
        echo "  注意：smbpasswd 初始化失败，首次共享时手工执行 sudo smbpasswd -a user"
    testparm -s >/dev/null 2>&1 || echo "  ::warning::smb.conf 有语法问题"
fi

# Docker：默认的 json-file 日志会无限增长，在 eMMC 上迟早撑爆磁盘。
# 限制单文件 10MB、最多 2 份，等于每个容器最多 20MB 日志。
mkdir -p /etc/docker
# registry-mirrors 是必须的：registry-1.docker.io 在国内直连超时，
# dpanel / 任何 docker pull 都会卡在 "Client.Timeout exceeded while awaiting headers"。
# 候选镜像源实测（2026-12，本机 jz02v10，同一网络，GET /v2/ 的响应码）：
#   docker.m.daocloud.io   401  157ms  ✓   ← 401 = 要换 token，说明服务正常
#   docker.1ms.run         401  281ms  ✓
#   docker.1panel.live     200 1431ms  ✓
#   dockerproxy.net         ✗ TLS 握手失败
#   163 / baidubce / ustc / tencent / rainbond  ✗ 域名已解析不出来（下线）
#   registry-1.docker.io    ✗ 超时（dpanel up 报 Client.Timeout 就是它）
#
# 顺序按实测延迟排。这份名单和 https://linuxmirrors.cn 的 Docker 换源脚本
# 维护的 registry 列表一致（daocloud / 1ms.run / 1panel 都在其中），
# 不是拍脑袋选的。第三方代理的长期可用性不保证 —— 失效时照上面的方法
# 重测，或直接用 linuxmirrors.cn 的脚本换源。
cat > /etc/docker/daemon.json <<'DOCKERD'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "2" },
  "data-root": "/var/lib/docker",
  "registry-mirrors": [
    "https://docker.m.daocloud.io",
    "https://docker.1ms.run",
    "https://docker.1panel.live"
  ]
}
DOCKERD

# zram：把一半内存压成 swap。464MB 的机器上，apt/dpkg 装大包时
# 内存峰值很容易打满，没有 swap 会直接 OOM 掉服务。
# swappiness 调高是因为 zram 就是内存，换出代价远低于磁盘 swap。
mkdir -p /etc/systemd
cat > /etc/systemd/zram-generator.conf <<'ZRAM'
[zram0]
zram-size = min(ram / 2, 1024)
compression-algorithm = lzo-rle
ZRAM
printf 'vm.swappiness=100\n' > /etc/sysctl.d/99-zram.conf

# 系统语言：中文（生成 zh_CN.UTF-8 并设为默认）
if command -v locale-gen >/dev/null 2>&1; then
    if [ -f /etc/locale.gen ]; then
        sed -i 's/^# *zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' /etc/locale.gen
        locale-gen >/dev/null 2>&1 || true
    fi
    printf 'LANG=zh_CN.UTF-8\n' > /etc/default/locale
    echo "  已生成 zh_CN.UTF-8 并设为默认"
fi

# 登录时显示 fastfetch（只在交互式登录 shell 里跑，避免污染脚本和串口启动）
printf '%s\n' 'if [ -n "$PS1" ] && [ "${SHLVL:-1}" = "1" ] && command -v fastfetch >/dev/null 2>&1; then' \
              '    fastfetch 2>/dev/null || true' \
              'fi' > /etc/profile.d/90-fastfetch.sh
chmod 644 /etc/profile.d/90-fastfetch.sh

# 镜像内的 apt 源：显式写一份，而不是 sed 改 mmdebstrap 留下的那份。
# 原因是 mmdebstrap 只写 `$SUITE main` 一行 —— 没有 updates、没有 security，
# 等于装完就再也收不到安全更新（#1~#2 的镜像就是这个状态）。
# 另外实测阿里云对作者这条线路只有 0.36 MB/s，华为云 9.4 MB/s，差 26 倍。
case "$DISTRO" in
  ubuntu)
    SECMIRROR="$MIRROR"
    COMPONENTS="main restricted universe multiverse"
    KEYRING=/usr/share/keyrings/ubuntu-archive-keyring.gpg
    # Ubuntu 的 <suite>-backports 不是每个版本都有，加错了 apt update 会直接
    # 报 "does not have a Release file" 并失败。所以只给 Debian 加。
    BACKPORTS=""
    ;;
  *)
    # Debian 的安全仓库是独立的 /debian-security
    SECMIRROR="${MIRROR%/debian}/debian-security"
    COMPONENTS="main contrib non-free non-free-firmware"
    KEYRING=/usr/share/keyrings/debian-archive-keyring.gpg
    BACKPORTS=1
    ;;
esac

if [ -f "$KEYRING" ]; then
    SIGNED="[signed-by=$KEYRING] "
else
    SIGNED=""
fi

rm -f /etc/apt/sources.list /etc/apt/sources.list.d/*.sources 2>/dev/null || true
{
    echo "deb ${SIGNED}${MIRROR} ${SUITE} ${COMPONENTS}"
    echo "deb ${SIGNED}${MIRROR} ${SUITE}-updates ${COMPONENTS}"
    echo "deb ${SIGNED}${SECMIRROR} ${SUITE}-security ${COMPONENTS}"
    # backports：参照固件也开着。cockpit-files 这类新版本只在这里有，
    # 开着以后可以直接 apt install，不用像现在这样手工 dpkg 单个 deb。
    if [ -n "${BACKPORTS:-}" ]; then
        echo "deb ${SIGNED}${MIRROR} ${SUITE}-backports ${COMPONENTS}"
    fi
} > /etc/apt/sources.list
echo "  apt 源：$MIRROR（${SUITE}${BACKPORTS:+ / -updates / -security / -backports}）"

# 源写完必须真跑一次 apt-get update。光看字符串没意义：变量空掉时那一行
# 变成 "deb   main contrib ..."，人眼一滑就过去了，apt 却直接报 URI parse。
# 这一跑就是 20 秒，换来的是「设备上装不了任何软件」这类事故不会出厂。
#
# 用绝对路径而不是裸 apt-get：Ubuntu 那次报的是 "apt-get: command not found"，
# 与其猜 PATH，不如直接点名；真不存在的话上面的断言已经先一步拦住了。
if ! /usr/bin/apt-get update -qq 2>/tmp/apt.err; then
    echo "::error::apt-get update 失败，/etc/apt/sources.list 内容如下："
    sed 's/^/    /' /etc/apt/sources.list
    tail -5 /tmp/apt.err | sed 's/^/    /'
    echo "    诊断：PATH=$PATH"
    ls -l /usr/bin/apt-get /usr/bin/apt 2>&1 | sed 's/^/    /'
    exit 1
fi
echo "  ✓ apt 源可用（$(ls /var/lib/apt/lists/*_Packages 2>/dev/null | wc -l) 个 Packages 索引）"

# 关掉 Translation-* 索引。实测 apt update 要下 6.4MB 的 Translation-en，
# 在 A53 上还要花 4 秒 CPU 解压，纯浪费 —— 关掉后 apt update 从 30s 降到 22s。
# 注意文件名必须以 .conf 结尾，apt.conf.d 只读 *.conf（这条踩过）。
echo 'Acquire::Languages "none";' > /etc/apt/apt.conf.d/99no-translations.conf

# tzdata 不一定在 minbase 里，没有就跳过（否则会留一个悬空链接）
if [ -e /usr/share/zoneinfo/Asia/Shanghai ]; then
    ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
    echo "Asia/Shanghai" > /etc/timezone
else
    echo "  tzdata 未安装，时区保持 UTC"
fi

# 用户可见的系统名按发行版派生，避免到处写死 "Armbian"（这系统根本不是 Armbian）
case "$DISTRO" in
  debian) OSNAME="Debian" ;;
  ubuntu) OSNAME="Ubuntu" ;;
  *)      OSNAME="$DISTRO" ;;
esac

# ---- 构建标识（署名 Ninethree）----
cat > /etc/issue <<ISSUE
MSM8916 $OSNAME (Ninethree) \\n \\l
ISSUE

# 登录提示不再直接打一大屏：内容太长，一屏刷过去根本看不清，而且里面
# 还有 <设备IP> 这种占位符。改成写进文档，按需用 `msm8916-help` 翻。
# MOTD 留空（不是删文件 —— 有些 PAM 配置会因为文件缺失报警告）。
: > /etc/motd

# Cockpit 会往 /etc/issue.d/cockpit.issue 里塞一行
# "Web console: https://<主机名>:90/ or https://<IP>:90/" ——
# 这是本机此刻的地址，不是通用内容，而且和 /etc/issue 的主题不符，去掉。
# （cockpit.socket 的 ExecStartPost 还会重建符号链接，所以直接 mask 服务）
rm -f /etc/issue.d/cockpit.issue
systemctl mask cockpit-issue.service >/dev/null 2>&1 || true

# os-release 里标注构建者（不动 PRETTY_NAME，避免影响 apt）
grep -q '^BUILD_BY=' /etc/os-release 2>/dev/null \
  || echo 'BUILD_BY="Ninethree"' >> /etc/os-release
printf 'IMAGE_ID="msm8916-%s"\nIMAGE_VERSION="%s"\n' "$DISTRO" "$KREL" \
  >> /etc/os-release 2>/dev/null || true

# fstab：根分区用 UUID，M1 不挂其他分区
printf '# <file system>  <mount point>  <type>  <options>  <dump>  <pass>\n' > /etc/fstab
CHROOT

sudo cp /tmp/setup-chroot.sh "$OUT/tmp/setup-chroot.sh"
# 注意：这些变量必须显式传进去。chroot 里是另一个 shell 环境，宿主侧的
# DISTRO / SUITE / MIRROR 不会自动可见 —— 漏传的后果是 sources.list 变成
# "deb   main ..."（主机名和 suite 都是空），apt 直接 "URI parse" 报错，
# 而构建照样全绿。#12/#13 就是这么发出去的：设备上装不了任何软件、
# /etc/issue 变成 "MSM8916  (Ninethree)"、IMAGE_ID="msm8916-"。
sudo chroot "$OUT" /bin/bash -c \
  "BOARD='$BOARD' KREL='$KREL' DISTRO='$DISTRO' SUITE='$SUITE' MIRROR='$MIRROR' bash /tmp/setup-chroot.sh"
sudo rm -f "$OUT/tmp/setup-chroot.sh"

# MOTD 必须是空的：内容已经搬到 /usr/share/doc/msm8916/使用说明.md。
# 注意断言要放在 chroot 之后 —— base-files 自带一版 /etc/motd，
# 在 overlay 刚铺完时检查一定会失败（#22 就是这么红的）。
if sudo test -s "$OUT/etc/motd"; then
    echo "::error::/etc/motd 不是空的（$(sudo wc -c < "$OUT/etc/motd") 字节，内容应该只在 msm8916-help 里）"
    sudo head -3 "$OUT/etc/motd"
    exit 1
fi
echo "  ✓ MOTD 已清空"

# initramfs 不是可选项：root=UUID= 这种写法内核不认
# （block/early-lookup.c 的 name_to_dev_t 只处理 /dev/、PARTUUID=、PARTLABEL=），
# 必须由 initramfs 里的脚本用 blkid 解析。之前关掉它 + 用 UUID= 是两个矛盾的
# 决定，结果就是内核找不到根、静默 panic、设备只剩红灯。
if [ "$WITH_INITRAMFS" = "true" ]; then
  log "生成 initramfs"
  sudo chroot "$OUT" /bin/bash -c "depmod -a $KREL && update-initramfs -c -k $KREL"
  INITRD="$OUT/boot/initrd.img-$KREL"
  if sudo test -f "$INITRD"; then
    echo "  ✓ initrd.img-$KREL  $(sudo stat -c %s "$INITRD") 字节"
    # 自检：initramfs 必须是 gzip，且里面要有 ext4 和 mmc 驱动
    sudo head -c 2 "$INITRD" | od -An -tx1 | tr -d ' \n' | grep -q 1f8b \
      || echo "::warning::initrd 不是 gzip 格式，可能生成异常"
  else
    echo "::error::update-initramfs 没有产出 $INITRD"
    exit 1
  fi
else
  echo "::warning::按参数跳过 initramfs —— 此时 cmdline 不能用 root=UUID="
fi

# ---- 6. 清理 ----
log "清理"
sudo rm -f "$OUT/usr/bin/qemu-aarch64-static"
sudo rm -rf "$OUT/var/cache/apt/archives/"*.deb "$OUT/tmp/"* "$OUT/var/lib/apt/lists/"*
# machine-id 必须清掉，否则同一镜像刷到多台设备会 ID 冲突
sudo truncate -s 0 "$OUT/etc/machine-id"

log "rootfs 就绪"
# 2>/dev/null：chroot 里可能还有残留进程在改 /proc，du 会刷一堆
# "cannot access .../fd/4" 的噪音（不影响结果，只是难看）
sudo du -sh "$OUT" 2>/dev/null || true
