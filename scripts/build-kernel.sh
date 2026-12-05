#!/usr/bin/env bash
# 编译 mainline 内核（默认 6.18.x LTS），产出 Image.gz + 我们自维护的 dtb + 内核模块。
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

KVER_MAJOR="${KVER_MAJOR:-6.18}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT:-$PWD/out/kernel}"
WORK="${WORK:-$PWD/work/kernel}"
ARCH=arm64
CROSS=aarch64-linux-gnu-
# 原生 arm64 宿主（GitHub 的 ubuntu-24.04-arm runner）上跑，就不该再套一层交叉
# 编译器：本地 gcc 就是 arm64，CROSS 留空 make 才会走本地工具链。
# x86 宿主维持交叉编译不变。
if [ "$(uname -m)" = "aarch64" ]; then
    CROSS=""
fi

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

# ---- 2.5 DTS 语法预检 ----
# dtc 的块注释里只要出现 */ 就会提前闭合，后面的内容变成裸 token 直接语法错误。
# 这种错要等整个内核编到 dtbs 才暴露（#17 就是），所以先数一遍开闭数量。
log "DTS 注释配对预检"
python3 - "$REPO/dts" <<'PYCHK'
import sys, pathlib
bad = []
for f in sorted(pathlib.Path(sys.argv[1]).glob('*.ds*')):
    s = f.read_text(encoding='utf-8', errors='replace')
    o, c = s.count('/*'), s.count('*/')
    if o != c:
        bad.append((f.name, o, c))
for n, o, c in bad:
    print('  ✗ %-36s /* %d 个, */ %d 个' % (n, o, c))
if bad:
    raise SystemExit('块注释开闭不配对 —— 多半是注释正文里写了 */')
print('  ✓ %d 个文件注释配对正常' % len(list(pathlib.Path(sys.argv[1]).glob('*.ds*'))))
PYCHK

# ---- 3. 铺自维护 DTS ----
log "覆盖 DTS"
cp -f "$REPO/dts/"*.dts  arch/arm64/boot/dts/qcom/
cp -f "$REPO/dts/"*.dtsi arch/arm64/boot/dts/qcom/
ls -1 "$REPO/dts/"*.dts | while read -r f; do echo "  $(basename "$f")"; done

# ---- 3.5 应用本地补丁 ----
log "应用本地补丁"
if [ -d "$REPO/patches" ]; then
  for pf in "$REPO"/patches/*.patch; do
    [ -e "$pf" ] || continue
    echo "  $(basename "$pf")"
    patch -p1 --forward --batch --fuzz=3 < "$pf" || true
  done
fi

# 断言：SR9900 的 USB ID 必须真的进了 r8152 的 ID 表。
# 补丁如果因为上下文变化没打上，编译照样能过，只是插上 SR9900A 认不到卡 ——
# 那种失败在 CI 里完全看不出来，所以这里硬检查。
if ! grep -q '0x0fe6, 0x9900' drivers/net/usb/r8152.c; then
  echo "  ↳ 补丁没打上，用 sed 兜底插入"
  sed -i 's|^\t{ USB_DEVICE(VENDOR_ID_ASUS,    0x1976) },$|&\n\t{ USB_DEVICE(0x0fe6, 0x9900) },|' \
    drivers/net/usb/r8152.c
fi
if grep -q '0x0fe6, 0x9900' drivers/net/usb/r8152.c; then
  echo "  ✓ r8152 已包含 SR9900 (0x0fe6:0x9900)"
else
  echo "::error::SR9900 的 USB ID 没能加进 r8152，插上会认不到网卡"
  exit 1
fi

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
for sym in CONFIG_MODULES CONFIG_EXT4_FS CONFIG_USB_GADGET CONFIG_USB_CONFIGFS CONFIG_DEVTMPFS_MOUNT \
           CONFIG_USB_CHIPIDEA_HOST CONFIG_USB_RTL8152 CONFIG_USB_NET_CDCETHER CONFIG_USB_USBNET; do
  if grep -q "^${sym}=y" .config; then
    echo "  ✓ $sym"
  else
    echo "::error::$sym 未启用（设备将无法通过 USB 访问）"
    miss=$((miss+1))
  fi
done
[ "$miss" -eq 0 ] || exit 1

# 片段里的符号如果依赖没满足（或者这个内核版本根本没有该符号），olddefconfig 会
# **静默丢掉**，日志里一个字都没有。结果就是"我明明写了 CONFIG_USB_NET_QMI_WWAN"，
# 插上 4G 棒才发现没有 wwan0。这里点名打出来，不致命但必须可见。
dropped=0
while IFS= read -r line; do
  case "$line" in
    CONFIG_*=*) ;;
    *) continue ;;
  esac
  sym=${line%%=*}
  grep -q "^${sym}=" .config || { echo "  ! 未生效：$sym"; dropped=$((dropped+1)); }
done < "$REPO/config/kernel-fragment.config"
[ "$dropped" -eq 0 ] || echo "::warning::片段里有 $dropped 个符号没进 .config（多半是内核版本里没有这个名字）"

# ---- 5. 编译 ----
log "编译 Image.gz + modules"
make -j"$(nproc)" ARCH=$ARCH CROSS_COMPILE=$CROSS Image.gz modules

log "登记并编译 DTB"
mkdir -p "$OUT/dtb"
# 先把设备表里第 4 列取出来。注意顺序：**先滤掉注释行再取列**，
# 否则表头注释里的 "dtb" 会被当成机型名，去编一个不存在的 dtb.dtb。
grep -v '^[[:space:]]*#' "$REPO/config/devices.conf" \
  | grep -v '^[[:space:]]*$' \
  | cut -d'|' -f4 | sed 's/^ *//; s/ *$//' | sort -u > "$WORK/dtb-list.txt"
echo "需要 $(wc -l < "$WORK/dtb-list.txt") 份 dtb: $(tr '\n' ' ' < "$WORK/dtb-list.txt")"

# 光把 .dts 拷进目录不会被打包，必须登记到 qcom/Makefile 的 dtb-y 里。
# 这些 dts 里有一部分上游 6.12 还没有，所以无论有没有都要登记一次
# （重复登记同一个 dtb 是无害的，make 只会编一次）。
QMK=arch/arm64/boot/dts/qcom/Makefile
for d in $(cat "$WORK/dtb-list.txt"); do
  grep -q "\b${d}\.dtb\b" "$QMK" || echo "dtb-\$(CONFIG_ARCH_QCOM) += ${d}.dtb" >> "$QMK"
done

# 直接 make dtbs：CONFIG_ARCH_QCOM=y 会带上整个 qcom 目录，
# 比逐个指定目标可靠（单个 dtb 目标的路径解析在不同版本上不一致）。
make -j"$(nproc)" ARCH=$ARCH CROSS_COMPILE=$CROSS dtbs

while read -r d; do
  src="arch/arm64/boot/dts/qcom/${d}.dtb"
  if [ ! -f "$src" ]; then
    echo "::error::${d}.dtb 没有生成"
    exit 1
  fi
  cp -f "$src" "$OUT/dtb/"
  echo "  ✓ ${d}.dtb  $(stat -c %s "$src") 字节"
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
