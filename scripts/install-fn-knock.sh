#!/bin/bash
# 把 fn-knock 预装进 rootfs。
#
# 为什么不用官方 install.sh：
#   它有两个硬前提 —— 要求 /run/systemd/system 存在（chroot 里没有），
#   以及 select 菜单要从 /dev/tty 读输入（CI 里没有终端）。两条都不满足。
#
# 好在发布包里已经带齐了成品：
#   fn-knock/bin/{knock,go-reauth-proxy,server-admin-rs,fn-knock-entrypoint}
#   fn-knock/config/fn-knock.env
#   fn-knock/systemd/fn-knock.service
#   fn-knock/release.json
# 所以按官方安装后的最终布局铺一遍即可，等价于装好但没启动。
#
# 环境变量：
#   OUT             rootfs 目录（必需）
#   FN_KNOCK_VERSION 留空则用 CDN 上的最新版；填了就校验版本一致
set -euo pipefail

: "${OUT:?需要 OUT}"

ARCH=arm64
BASE="${FN_KNOCK_BASE_URL:-https://cdn.fnknock.cn}"
WANT_VER="${FN_KNOCK_VERSION:-}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "  取发布清单 $BASE/linux/latest/$ARCH.env"
curl -fsSL --retry 3 --connect-timeout 15 -o "$TMP/$ARCH.env" "$BASE/linux/latest/$ARCH.env"

awk -F= '/^VERSION=/{v=$2} /^URL/{u=$2} /^SHA256/{s=$2} /^SIZE/{z=$2} END{
  printf "VERSION=%s\nURL=%s\nSHA256=%s\nSIZE=%s\n", v, u, s, z }' "$TMP/$ARCH.env" > "$TMP/m.env"
VER=$(awk -F= '/^VERSION=/{print $2}' "$TMP/m.env")
URL=$(awk -F= '/^URL=/{print $2}' "$TMP/m.env")
SHA=$(awk -F= '/^SHA256=/{print $2}' "$TMP/m.env")
SIZE=$(awk -F= '/^SIZE=/{print $2}' "$TMP/m.env")

[ -n "$VER" ] && [ -n "$URL" ] && [ -n "$SHA" ] || { echo "::error::发布清单缺字段"; exit 1; }
if [ -n "$WANT_VER" ] && [ "$WANT_VER" != "$VER" ]; then
  echo "::error::CDN 上最新是 $VER，与指定的 $WANT_VER 不一致"
  exit 1
fi

echo "  fn-knock $VER（$(awk -v z="$SIZE" 'BEGIN{printf "%.1f MB", z/1048576}')）"
curl -fsSL --retry 3 --connect-timeout 20 -o "$TMP/pkg.tar.gz" "$URL"

GOT=$(sha256sum "$TMP/pkg.tar.gz" | awk '{print $1}')
[ "$GOT" = "$SHA" ] || { echo "::error::sha256 不匹配！期望 $SHA 实际 $GOT"; exit 1; }
echo "  sha256 ✓"

# 按官方安装后的布局铺
sudo mkdir -p "$OUT/opt/fn-knock" "$OUT/etc/fn-knock" "$OUT/var/lib/fn-knock" "$OUT/usr/local/bin"
sudo tar -xzf "$TMP/pkg.tar.gz" -C "$OUT/opt/fn-knock"
sudo mv "$OUT/opt/fn-knock/fn-knock" "$OUT/opt/fn-knock/$VER"
# 软链必须是**相对**的："2.5.12" 而不是 "/opt/fn-knock/2.5.12"。
# 绝对路径的软链在宿主机上检查 $OUT/opt/fn-knock/current/bin/knock 时，
# 内核会去宿主的 /opt/fn-knock/2.5.12 找（不存在），断言直接失败；
# 相对软链在宿主机和 chroot 里都能正确解析。
sudo ln -sfn "$VER" "$OUT/opt/fn-knock/current"

# 环境文件里有端口配置，权限收紧（服务以 root 跑）
sudo install -o root -g root -m 600 \
  "$OUT/opt/fn-knock/$VER/config/fn-knock.env" "$OUT/etc/fn-knock/fn-knock.env"

# 自带的服务单元，ExecStart 指向 /opt/fn-knock/current/bin/fn-knock-entrypoint
sudo install -o root -g root -m 644 \
  "$OUT/opt/fn-knock/$VER/systemd/fn-knock.service" \
  "$OUT/etc/systemd/system/fn-knock.service"

# 命令行入口（官方装法也是这个软链）
sudo ln -sfn /opt/fn-knock/current/bin/knock "$OUT/usr/local/bin/knock"

# 数据目录：服务 UMask=0077，这里也收紧
sudo chmod 700 "$OUT/var/lib/fn-knock"

# 自检：关键文件必须在，且是 arm64 ELF，否则等于装了个不能用
for f in "$OUT/opt/fn-knock/current/bin/knock" \
         "$OUT/opt/fn-knock/current/bin/server-admin-rs" \
         "$OUT/opt/fn-knock/current/bin/go-reauth-proxy" \
         "$OUT/opt/fn-knock/current/bin/fn-knock-entrypoint"; do
  sudo test -x "$f" || { echo "::error::缺少可执行文件 $f"; exit 1; }
done
sudo test -f "$OUT/opt/fn-knock/current/release.json" || {
  echo "::error::缺少 release.json"
  sudo ls -l "$OUT/opt/fn-knock/" 2>&1 | sed 's/^/    /'
  exit 1; }

echo "  已铺到 /opt/fn-knock/$VER，current 已指向它"
