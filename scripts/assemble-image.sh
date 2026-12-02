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

log() { printf '\n=== %s ===\n' "$*"; }
mkdir -p "$OUT"

UUID=$(uuidgen)
KREL=$(cat "$KERNEL_DIR/kernel-version.txt" 2>/dev/null || echo unknown)
NAME="msm8916-${DISTRO}-${SUITE}-${BOARD}"

# ---- 1. extlinux.conf ----
log "写 extlinux.conf（devicetree=$DTB, root=UUID=$UUID）"
sudo mkdir -p "$ROOTFS/boot/extlinux"
sudo tee "$ROOTFS/boot/extlinux/extlinux.conf" >/dev/null <<EOF
# 由 MSM8916-Armbian-Actions 生成
# lk2nd 读这份配置来决定加载哪个内核和设备树
DEFAULT msm8916
PROMPT 1
TIMEOUT 10

LABEL msm8916
    LINUX /boot/Image.gz
    DEVICETREE /boot/dtb/${DTB}.dtb
    APPEND root=UUID=${UUID} rootfstype=ext4 rootwait rw console=ttyMSM0,115200n8 loglevel=4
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
IMG="$OUT/${NAME}.img"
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
CMDLINE="root=UUID=${UUID} rootfstype=ext4 rootwait rw console=ttyMSM0,115200n8"
BOOTIMG="$OUT/boot-${BOARD}.img"
if command -v abootimg >/dev/null 2>&1; then
  # 不吞输出：abootimg 可能返回 0 却不生成文件（#9 就是这样），
  # 把它的原话记下来，否则下次还是瞎猜。
  set +e
  aboot_out=$(sudo abootimg --create "$BOOTIMG" -k "$KERNEL_DIR/Image.gz" -c "$CMDLINE" 2>&1)
  aboot_rc=$?
  set -e
  if [ "$aboot_rc" -eq 0 ] && [ -f "$BOOTIMG" ]; then
    sudo chown "$(id -u):$(id -g)" "$BOOTIMG"
    echo "  ✓ boot-${BOARD}.img  $(stat -c %s "$BOOTIMG") 字节（内核 + cmdline）"
    echo "    注意：这份 boot.img 不含设备树，靠 lk2nd 自己带 dtb"
  else
    echo "::warning::abootimg 没生成 boot.img（返回码 $aboot_rc），只发布 rootfs 镜像"
    echo "  abootimg 输出：${aboot_out:-（空）}"
    rm -f "$BOOTIMG"
  fi
else
  echo "::warning::环境里没有 abootimg，跳过 boot.img"
fi

# ---- 6. 压缩 + 校验 ----
log "压缩"
zstd -q -10 -T0 --rm "$IMG" -o "${IMG}.zst"
( cd "$OUT" && sha256sum "${NAME}.img.zst" > "${NAME}.img.zst.sha256" )

# ---- 7. 说明文件 ----
cat > "$OUT/${NAME}.INFO.txt" <<EOF
MSM8916 Armbian 镜像
================================================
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
2. 刷本镜像到 rootfs 分区：
     fastboot flash rootfs ${NAME}.img.zst   # 先 zstd -d 解开
3. 重启后约 30 秒，电脑上会出现一块新网卡，
   设备地址 192.168.68.1，DHCP 会给你 192.168.68.x

备用引导方式（如果 lk2nd 没能从 rootfs 里读到 extlinux.conf）：
     fastboot flash boot boot-${BOARD}.img
  这个 boot.img 是标准 Android boot image，含内核和 root= 命令行，
  不含设备树（由 lk2nd 提供）。

默认账号：root / 1234，user / 1（user 有 sudo）。首次登录后请立即修改。

注意事项
------------------------------------------------
- 默认设备树是 ${DTB}.dtb。/boot/dtb 里同时带了设备表里全部 8 份机型 dtb，
  换机型只需改 /boot/extlinux/extlinux.conf 里 DEVICETREE 那一行，不必重刷镜像
- root= 用的是文件系统 UUID，与设备上的 GPT 分区号无关
- 校验：sha256sum -c ${NAME}.img.zst.sha256
EOF

log "产物"
ls -lh "$OUT"
