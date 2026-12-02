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
  mkbootimg.py <Image.gz> <board.dtb> <cmdline> <name> <out.img>
"""
import struct
import sys

PAGE = 2048
MAGIC = b'ANDROID!'

# arm64 常用装载地址。lk2nd/LK 主要用 kernel_addr 和 tags_addr，
# arm64 不使用 ATAGS，tags_addr 实际不起作用，给个常规值即可。
KERNEL_ADDR = 0x80008000
RAMDISK_ADDR = 0x81000000
SECOND_ADDR = 0x80F00000
TAGS_ADDR = 0x80000100


def pad(data, page=PAGE):
    return data + b'\x00' * ((page - len(data) % page) % page)


def build(kernel_path, dtb_path, cmdline, name):
    with open(kernel_path, 'rb') as fh:
        kernel = fh.read()
    with open(dtb_path, 'rb') as fh:
        dtb = fh.read()

    if dtb[:4] != b'\xd0\x0d\xfe\xed':
        raise SystemExit('DTB 魔数不对，不是有效的设备树：' + dtb_path)
    if kernel[:2] != b'\x1f\x8b':
        raise SystemExit('kernel 不是 gzip 格式，期望 Image.gz：' + kernel_path)

    payload = kernel + dtb   # appended dtb

    hdr = MAGIC
    hdr += struct.pack('<10I',
                       len(payload),    # kernel_size（含尾部 dtb）
                       KERNEL_ADDR,
                       0,               # ramdisk_size（无 ramdisk）
                       RAMDISK_ADDR,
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
    return pad(hdr) + pad(payload), len(payload)


def verify(img, expect_payload):
    if img[:8] != MAGIC:
        raise SystemExit('自检失败：魔数不对')
    ksize, kaddr, rsize, _, ssize, _, taddr, page, dtsize, _ = struct.unpack_from('<10I', img, 8)
    if page != PAGE:
        raise SystemExit('自检失败：page_size=%d' % page)
    if ksize != expect_payload:
        raise SystemExit('自检失败：kernel_size=%d 期望 %d' % (ksize, expect_payload))
    if rsize or ssize:
        raise SystemExit('自检失败：不该有 ramdisk/second')
    name = img[48:64].rstrip(b'\x00').decode('utf-8', 'replace')
    cmd = img[64:576].rstrip(b'\x00').decode('utf-8', 'replace')
    return ksize, kaddr, taddr, name, cmd


def main():
    if len(sys.argv) != 6:
        raise SystemExit(__doc__)
    kernel_path, dtb_path, cmdline, name, out = sys.argv[1:6]
    img, raw_len = build(kernel_path, dtb_path, cmdline, name)

    ksize, kaddr, taddr, n, cmd = verify(img, raw_len)
    with open(out, 'wb') as fh:
        fh.write(img)

    print('  ✓ %s  %d 字节' % (out.split('/')[-1], len(img)))
    print('    magic=ANDROID! page=%d kernel=%d (含尾部 dtb) kernel_addr=0x%08x' % (PAGE, ksize, kaddr))
    print('    name=%r' % n)
    print('    cmdline=%s' % cmd)


if __name__ == '__main__':
    main()
