#!/bin/bash
# 从 backports（或任意 suite）装一个包进 rootfs。
#
# 场景：cockpit-files 只在 trixie-backports 里（46-1~bpo13+1），main 里没有。
# 不想给 mmdebstrap 加 backports 源（会牵动整个 bootstrap 的解析），也不想
# 在 chroot 里跑 apt-get（chroot 的 DNS 不一定通），所以：
#   1. 在宿主机读 backports 的 Packages 索引，拿到 Filename + SHA256
#   2. 下载并用 SHA256 校验
#   3. 拷进 chroot 用 dpkg -i 注册（失败退回 dpkg-deb -x）
#
# 用法： install-backports-deb.sh <包名> [suite]
# 环境： OUT（必需）、MIRROR（必需）、ARCH（默认 arm64）
set -euo pipefail

: "${OUT:?需要 OUT}"
: "${MIRROR:?需要 MIRROR}"
PKG="${1:?需要包名}"
SUITE="${2:-trixie-backports}"
ARCH="${ARCH:-arm64}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "  查 $SUITE/$ARCH 索引，找 $PKG"
python3 - "$MIRROR" "$SUITE" "$ARCH" "$PKG" "$TMP/meta.txt" <<'PY'
import sys, lzma, gzip, urllib.request
mirror, suite, arch, pkg, outpath = sys.argv[1:6]
UA = {"User-Agent": "fetch-deb/1.0"}
text = None
for ext, dec in ((".xz", lzma.decompress), (".gz", gzip.decompress)):
    url = f"{mirror.rstrip('/')}/dists/{suite}/main/binary-{arch}/Packages{ext}"
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=180) as r:
            text = dec(r.read()).decode("utf-8", "replace")
        break
    except Exception:
        continue
if text is None:
    raise SystemExit(f"取不到 {suite} 的索引")
want = None
for blk in text.split("\n\n"):
    if f"\nPackage: {pkg}\n" in "\n" + blk + "\n":
        want = blk
        break
if want is None:
    raise SystemExit(f"{suite} 里没有 {pkg}")
fields = {}
for line in want.split("\n"):
    if ": " in line and not line.startswith(" "):
        k, v = line.split(": ", 1)
        fields[k] = v.strip()
for k in ("Package", "Version", "Filename", "SHA256"):
    if k not in fields:
        raise SystemExit(f"{pkg} 缺少字段 {k}")
with open(outpath, "w") as f:
    f.write(f"{fields['Version']}\n{fields['Filename']}\n{fields['SHA256']}\n")
print(f"  {fields['Package']} {fields['Version']}")
PY

VERSION=$(sed -n 1p "$TMP/meta.txt")
FILENAME=$(sed -n 2p "$TMP/meta.txt")
SHA=$(sed -n 3p "$TMP/meta.txt")
echo "  下载 $FILENAME"
curl -fsSL --retry 3 --connect-timeout 20 -o "$TMP/pkg.deb" "${MIRROR%/}/$FILENAME"
GOT=$(sha256sum "$TMP/pkg.deb" | awk '{print $1}')
[ "$GOT" = "$SHA" ] || { echo "::error::sha256 不匹配：期望 $SHA 实际 $GOT"; exit 1; }
echo "  sha256 ✓"

sudo cp "$TMP/pkg.deb" "$OUT/tmp/backports.deb"
if sudo chroot "$OUT" dpkg -i /tmp/backports.deb >/dev/null 2>&1; then
    echo "  已用 dpkg 注册"
else
    echo "  dpkg -i 未成功（可能缺依赖），退回直接解包"
    sudo dpkg-deb -x "$TMP/pkg.deb" "$OUT"
fi
sudo rm -f "$OUT/tmp/backports.deb"
echo "  装好 $PKG $VERSION"
