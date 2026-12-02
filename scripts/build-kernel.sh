#!/usr/bin/env bash
# 编译 mainline 内核（默认 6.12.x LTS），产出 Image.gz + 我们自维护的 dtb + 内核模块。
#
# 设计取向：
#   - 源码来自 kernel.org 官方 tarball（「纯 mainline」），不依赖任何第三方 fork
#   - 配置用 vendored 的 msm8916_defconfig 打底 + config/kernel-fragment.config 补
#     USB gadget 等 Debian 侧必需项（细节见 fragment 里的注释）
#   - DTS 用 dts/ 目录里自维护的 11 个文件覆盖到 arch/arm64/boot/dts/qcom/
#   - 只编我们需要的 8 个 dtb，不跑 make dtbs（arm64 全量有两千多个，纯浪费）
#
# 输入环境变量：
#   KVER_MAJOR  内核系列，默认 6.12
#   OUT         产物目录，默认 ./out/kernel
# 产物：
#   $OUT/Image.gz  $OUT/dtb/*.dtb  $OUT/modules/lib/modules/<ver>/**  $OUT/kernel-version.txt

set -euo pipefail

KVER_MAJOR="${KVER_MAJOR:-6.12}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT:-$PWD/out/kernel}"
WORK="${WORK:-$PWD/work/kernel}"
ARCH=arm64
CROSS=aarch64-linux-gnu-

log() { printf '\n=== %s ===\n' "$*"; }

# ---- 1. 选出该系列最新的稳定版 ----
log "解析 kernel.org 上 ${KVER_MAJOR}.x 的最新版本"
VER=$(curl -fsSL https://www.kernel.org/releases.json \
      | jq -r --arg p "${KVER_MAJOR}." \
        '[.releases[].version | select(startswith($p))] | sort_by(split(".")|map(tonumber)) | last')
[ -n "$VER" ] && [ "$VER" != "null" ] || { echo "::error::找不到 ${KVER_MAJOR}.x 的稳定版本"; exit 1; }
echo "选定版本: $VER"

mkdir -p "$WORK" "$OUT"
cd "$WORK"

# ---- 2. 下载并解包 ----
TARBALL="linux-${VER}.tar.xz"
if [ ! -f "$TARBALL" ]; then
  URL="https://cdn.kernel.org/pub/linux/kernel/v${KVER_MAJOR%%.*}.x/${TARBALL}"
  log "下载 $URL"
  curl -fL --retry 3 -o "$TARBALL" "$URL"
fi
[ -d "linux-${VER}" ] || tar -xf "$TARBALL"
cd "linux-${VER}"

# ---- 3. 铺自维护 DTS ----
log "覆盖 DTS"
cp -f "$REPO/dts/"*.dts  arch/arm64/boot/dts/qcom/
cp -f "$REPO/dts/"*.dtsi arch/arm64/boot/dts/qcom/
ls -1 "$REPO/dts/"*.dts | while read -r f; do echo "  $(basename "$f")"; done

# ---- 4. 配置：defconfig + fragment ----
log "生成内核配置"
cp -f "$REPO/config/msm8916_defconfig" arch/arm64/configs/
make ARCH=$ARCH CROSS_COMPILE=$CROSS msm8916_defconfig
ARCH=$ARCH scripts/kconfig/merge_config.sh -m .config "$REPO/config/kernel-fragment.config" >/dev/null
make ARCH=$ARCH CROSS_COMPILE=$CROSS olddefconfig

KREL=$(make -s ARCH=$ARCH CROSS_COMPILE=$CROSS kernelrelease)
echo "内核版本: $KREL"

# 关键项自检：缺了 USB gadget 就等于设备是块砖，早点报错比编完才发现好
log "配置自检"
miss=0
for sym in CONFIG_MODULES CONFIG_EXT4_FS CONFIG_USB_GADGET CONFIG_USB_CONFIGFS CONFIG_DEVTMPFS_MOUNT; do
  if grep -q "^${sym}=y" .config; then
    echo "  ✓ $sym"
  else
    echo "::error::$sym 未启用（设备将无法通过 USB 访问）"
    miss=$((miss+1))
  fi
done
[ "$miss" -eq 0 ] || exit 1

# ---- 5. 编译 ----
log "编译 Image.gz + modules"
make -j"$(nproc)" ARCH=$ARCH CROSS_COMPILE=$CROSS Image.gz modules

log "编译 DTB（只编设备表里用到的）"
mkdir -p "$OUT/dtb"
cut -d'|' -f4 "$REPO/config/devices.conf" | sed 's/^ *//; s/ *$//' | grep -v '^#' | grep -v '^$' | sort -u > "$WORK/dtb-list.txt"
while read -r d; do
  make -j"$(nproc)" ARCH=$ARCH CROSS_COMPILE=$CROSS "arch/arm64/boot/dts/qcom/${d}.dtb"
  cp -f "arch/arm64/boot/dts/qcom/${d}.dtb" "$OUT/dtb/"
  echo "  ✓ ${d}.dtb  $(stat -c %s "arch/arm64/boot/dts/qcom/${d}.dtb") 字节"
done < "$WORK/dtb-list.txt"

# ---- 6. 收集产物 ----
log "收集"
cp -f arch/arm64/boot/Image.gz "$OUT/"
rm -rf "$OUT/modules"
make -s ARCH=$ARCH CROSS_COMPILE=$CROSS INSTALL_MOD_PATH="$OUT/modules" modules_install
# 去掉 build/source 软链，它们指向 CI 里的绝对路径，拷到 rootfs 里是死链
rm -f "$OUT/modules/lib/modules/${KREL}/build" "$OUT/modules/lib/modules/${KREL}/source"
echo "$KREL" > "$OUT/kernel-version.txt"

log "产物"
du -sh "$OUT/Image.gz" "$OUT/dtb" "$OUT/modules"
echo "DTS 数: $(ls "$OUT/dtb" | wc -l)"
