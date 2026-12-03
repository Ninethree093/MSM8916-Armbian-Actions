#!/bin/bash
# 给 Cockpit 装 Docker 管理页（社区插件 cockpit-dockermanager）。
#
# 为什么用这个而不是 cockpit-podman / Portainer / DPanel：
#   它是一个**纯前端 Cockpit 插件** —— 22KB 的 app.js + index.html + manifest，
#   Architecture: all，control 里连 Depends 都没有。
#   运行时不占内存（在浏览器里跑），不需要独立端口，也不用装 Podman。
#   本镜像用的是 Docker，cockpit-podman 管的是 Podman，装它会拉进第二个引擎。
#
# 版本：上游 release 用固定的 "latest" tag，没有版本化 URL，所以只能取最新，
#       装完把实际版本打出来（当前是 1.0.9.1）。
set -euo pipefail

: "${OUT:?需要 OUT}"

URL="${CDM_URL:-https://github.com/chrisjbawden/cockpit-dockermanager/releases/download/latest/dockermanager.deb}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "  下载 dockermanager.deb"
curl -fsSL --retry 3 --connect-timeout 15 -o "$TMP/dockermanager.deb" "$URL"

# 基本校验：必须是 ar 归档（deb 的魔数）
head -c 8 "$TMP/dockermanager.deb" | grep -q '!<arch>' || {
  echo "::error::下载的不是有效 deb 包"; exit 1; }

# 用 dpkg-deb 读版本，顺便验证包结构
if command -v dpkg-deb >/dev/null 2>&1; then
  VER=$(dpkg-deb -f "$TMP/dockermanager.deb" Version 2>/dev/null || echo unknown)
  ARCH=$(dpkg-deb -f "$TMP/dockermanager.deb" Architecture 2>/dev/null || echo unknown)
else
  VER=unknown; ARCH=unknown
fi
echo "  版本 $VER，架构 $ARCH"
[ "$ARCH" != "arm64" ] && [ "$ARCH" != "all" ] && [ "$ARCH" != "unknown" ] && {
  echo "::error::架构 $ARCH 不是 all/arm64，装不进去"; exit 1; }

# 拷进 chroot 用 dpkg 注册（这样 apt 里能看到它，以后能正常卸载/升级）
sudo cp "$TMP/dockermanager.deb" "$OUT/tmp/dockermanager.deb"
if ! sudo chroot "$OUT" dpkg -i /tmp/dockermanager.deb >/dev/null 2>&1; then
  echo "  dpkg -i 失败，退回直接解包"
  sudo dpkg-deb -x "$TMP/dockermanager.deb" "$OUT"
fi
sudo rm -f "$OUT/tmp/dockermanager.deb"

# 断言：Cockpit 会扫 /usr/share/cockpit/*/ 下的 manifest.json
DIR="$OUT/usr/share/cockpit/dockermanager"
for f in manifest.json index.html app.js; do
  sudo test -f "$DIR/$f" || { echo "::error::缺少 $DIR/$f"; exit 1; }
done
echo "  已装到 /usr/share/cockpit/dockermanager（Cockpit 侧栏会出现 Docker Manager）"
