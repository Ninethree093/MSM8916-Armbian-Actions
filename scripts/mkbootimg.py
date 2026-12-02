#!/usr/bin/env python3
"""生成 Android boot image（v0 头，2 KiB 页）。

为什么自己写而不是用 mkbootimg / abootimg：
  - OpenWrt 那边的配方是 `mkbootimg --kernel <Image.gz+dtb> --ramdisk /dev/null`，
    已在实机验证能启动。我们要复刻的是这个**结果**，不是那个工具。
  - #9 里 abootimg 返回 0 却没产出文件，行为不可控；mkbootimg 又不在
    Ubuntu 仓库里。v0 头结构固定，自己拼反而更可控、可自检。

关键点：DTB 直接拼在 kernel 后面（appended dtb），不占单独的 dtb 段，
所以 dt_size 置 0。这与 OpenWrt 的 `kernel-bin | gzip | append-dtb` 一致。

用法：
  mkbootimg.py <Image.gz> <board.dtb> <cmdline> <name> <out.img> [ramdisk]

带 ramdisk 时按 header v0 的段顺序排布：header | kernel(含尾部dtb) | ramdisk，
每段按 page 对齐。这与社区那份能启动的 Debian13 boot.img 一致
（kernel_size 含 dtb，ramdisk 紧随其后）。
"""
import struct
import sys

PAGE = 2048
MAGIC = b'ANDROID!'

# 装载地址必须与「实机验证能启动」的那份镜像一致。
#
# OpenWrt 的 Build/aboot-img 调用 mkbootimg 时**没有传任何地址参数**，
# 所以那些值就是 mkbootimg 的默认值：
#     base          = 0x10000000
#     kernel_offset = 0x00008000  -> kernel_addr = 0x10008000
#     tags_offset   = 0x00000100  -> tags_addr   = 0x10000100
#     ramdisk/second 无 ramdisk 时为 0
#
# 之前这里填 0x80008000 是照着「msm8916 DRAM 从 0x80000000 开始」猜的，
# 与验证过的镜像不一致 —— 而 boot.img 是唯一没在实机验证过的环节，
# 不该在这种地方引入差异。
# 取值照抄社区那份「能启动的 Debian13」boot.img，而不是自己算。
# 三个能启动的镜像（OpenWrt / Debian13 / 社区包）地址各不相同，
# 说明这个字段对 lk1st 基本无意义；既然无意义，就不该自己发明，
# 直接用同一类镜像（Debian + initramfs）验证过的值。
KERNEL_ADDR = 0x80080000
RAMDISK_ADDR = 0x82000000
TAGS_ADDR = 0x81E00000
SECOND_ADDR = 0


def pad(data, page=PAGE):
    return data + b'\x00' * ((page - len(data) % page) % page)


def build(kernel_path, dtb_path, cmdline, name, ramdisk_path=None):
    with open(kernel_path, 'rb') as fh:
        kernel = fh.read()
    with open(dtb_path, 'rb') as fh:
        dtb = fh.read()
    ramdisk = b''
    if ramdisk_path:
        with open(ramdisk_path, 'rb') as fh:
            ramdisk = fh.read()

    if dtb[:4] != b'\xd0\x0d\xfe\xed':
        raise SystemExit('DTB 魔数不对，不是有效的设备树：' + dtb_path)
    if kernel[:2] != b'\x1f\x8b':
        raise SystemExit('kernel 不是 gzip 格式，期望 Image.gz：' + kernel_path)

    payload = kernel + dtb   # appended dtb

    hdr = MAGIC
    hdr += struct.pack('<10I',
                       len(payload),    # kernel_size（含尾部 dtb）
                       KERNEL_ADDR,
                       len(ramdisk),    # ramdisk_size
                       RAMDISK_ADDR if ramdisk else 0,
                       0,               # second_size
                       SECOND_ADDR,
                       TAGS_ADDR,
                       PAGE,
                       0,               # dt_size：dtb 已在 kernel 尾部，此处留 0
                       0)               # unused
    hdr += name.encode('utf-8')[:16].ljust(16, b'\x00')
    hdr += cmdline.encode('utf-8')[:512].ljust(512, b'\x00')
    hdr += b'\x00' * 32      # id（老字段，已废弃）
    hdr += b'\x00' * 1024    # extra_cmdline

    if len(hdr) != 1632:
        raise SystemExit('头部长度异常：%d' % len(hdr))
    img = pad(hdr) + pad(payload)
    if ramdisk:
        img += pad(ramdisk)
    return img, len(payload)


def verify(img, expect_payload, expect_ramdisk=0):
    if img[:8] != MAGIC:
        raise SystemExit('自检失败：魔数不对')
    ksize, kaddr, rsize, raddr, ssize, _, taddr, page, dtsize, _ = struct.unpack_from('<10I', img, 8)
    if rsize != expect_ramdisk:
        raise SystemExit('自检失败：ramdisk_size=%d 期望 %d' % (rsize, expect_ramdisk))
    if page != PAGE:
        raise SystemExit('自检失败：page_size=%d' % page)
    if ksize != expect_payload:
        raise SystemExit('自检失败：kernel_size=%d 期望 %d' % (ksize, expect_payload))
    if ssize:
        raise SystemExit('自检失败：不该有 second')
    name = img[48:64].rstrip(b'\x00').decode('utf-8', 'replace')
    cmd = img[64:576].rstrip(b'\x00').decode('utf-8', 'replace')
    return ksize, kaddr, taddr, name, cmd


def main():
    if len(sys.argv) not in (6, 7):
        raise SystemExit(__doc__)
    kernel_path, dtb_path, cmdline, name, out = sys.argv[1:6]
    ramdisk_path = sys.argv[6] if len(sys.argv) == 7 else None
    img, raw_len = build(kernel_path, dtb_path, cmdline, name, ramdisk_path)

    rlen = len(open(ramdisk_path, 'rb').read()) if ramdisk_path else 0
    ksize, kaddr, taddr, n, cmd = verify(img, raw_len, rlen)
    with open(out, 'wb') as fh:
        fh.write(img)

    print('  ✓ %s  %d 字节' % (out.split('/')[-1], len(img)))
    print('    magic=ANDROID! page=%d kernel=%d (含尾部 dtb) kernel_addr=0x%08x' % (PAGE, ksize, kaddr))
    print('    ramdisk=%d 字节' % rlen)
    print('    name=%r' % n)
    print('    cmdline=%s' % cmd)


if __name__ == '__main__':
    main()
