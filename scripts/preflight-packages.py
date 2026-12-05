#!/usr/bin/env python3
"""在调用 mmdebstrap 之前，对照镜像索引检查包名是否真实存在。

为什么需要：mmdebstrap --include 里只要有一个包名写错，整个 bootstrap 会在
apt 阶段失败（E: Unable to locate package），而此时已经跑了几分钟。
#33 就是栽在 docker-compose-v2 和 cockpit-files 这两个不存在的包名上 —— 
而且这类错误用 HTTP 200 是查不出来的（packages.debian.org 对不存在的包
也可能返回 200），必须看 Packages 索引。

用法： preflight-packages.py <mirror> <suite> <arch> <pkg1> <pkg2> ...
      （要扫的组件由环境变量 PREFLIGHT_COMPONENTS 指定，逗号分隔，默认 main）
退出码：0 全部存在；1 有缺失（并打印缺失清单）
"""
import sys
import os
import lzma
import gzip
import urllib.request

UA = {"User-Agent": "preflight/1.0"}


def fetch_index(mirror, suite, arch, component="main"):
    base = mirror.rstrip("/")
    for ext, dec in ((".xz", lzma.decompress), (".gz", gzip.decompress)):
        url = f"{base}/dists/{suite}/{component}/binary-{arch}/Packages{ext}"
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=180) as r:
                return dec(r.read()).decode("utf-8", "replace")
        except Exception:
            continue
    raise SystemExit(f"取不到 {suite}/{component}/binary-{arch} 的 Packages 索引")


def parse_names(text):
    names = set()
    for line in text.split("\n"):
        if line.startswith("Package: "):
            names.add(line[9:].strip())
    return names


def main():
    if len(sys.argv) < 5:
        raise SystemExit(__doc__)
    mirror, suite, arch = sys.argv[1], sys.argv[2], sys.argv[3]
    wanted = [p for p in sys.argv[4:] if p]

    # 组件列表按发行版给（环境变量），默认只扫 main：
    #   Debian 13   main,contrib,non-free,non-free-firmware
    #   Ubuntu 26.04 main,universe   ← docker.io / cockpit / fastfetch 都在 universe
    # 只扫 main 会把 Ubuntu 的一半包误判成"不存在"，而报错信息听起来像包名写错，
    # 极难排查；所以这里按组件逐个取索引，取不到的组件只警告不致命。
    comps = [c.strip() for c in os.environ.get("PREFLIGHT_COMPONENTS", "main").split(",") if c.strip()]
    have = set()
    empty = []
    for c in comps:
        try:
            idx = parse_names(fetch_index(mirror, suite, arch, c))
        except SystemExit as e:
            empty.append(c)
            print(f"  警告：跳过组件 {c}（{e}）")
            continue
        if not idx:
            empty.append(c)
            print(f"  警告：组件 {c} 的索引是空的")
            continue
        have |= idx
    if not have:
        print("::error::所有组件的 Packages 索引都取不到，检查 mirror/suite")
        return 1
    print(f"  索引含 {len(have)} 个包（{suite}/{arch}，组件 {','.join(c for c in comps if c not in empty)}）")

    missing = [p for p in wanted if p not in have]
    if missing:
        print("::error::以下包名在索引里不存在，构建必然失败：")
        for m in missing:
            print(f"    {m}")
        # 给点提示：常见的是包名写错、该包在 backports，或者两个发行版叫法不同
        for m in missing:
            base = m.split("-v")[0]
            near = sorted(x for x in have if x.startswith(base) and x != m)[:6]
            if near:
                print(f"    {m} 可能想问：{', '.join(near)}")
        return 1
    print(f"  ✓ {len(wanted)} 个包名全部存在")
    return 0


if __name__ == "__main__":
    sys.exit(main())
