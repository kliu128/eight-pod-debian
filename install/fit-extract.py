#!/usr/bin/env python3
"""fit-extract.py FIT [OUTDIR]

Check a FIT image and, with OUTDIR, unpack what its default configuration boots:
    OUTDIR/Image       the kernel, unpacked if it is stored gzip'd
    OUTDIR/initrd.img  the ramdisk
    OUTDIR/board.dtb   the device tree
Every sha256 in the image is verified first. Runs anywhere python3 does - also on the
vendor OS, to boot the installed slot b by kexec with exactly the bytes U-Boot would load:

    mount -o ro /dev/mmcblk0p6 /mnt && fit-extract.py /mnt/debian-<...>.itb /tmp/x
    kexec --kexec-syscall -l /tmp/x/Image --initrd=/tmp/x/initrd.img --dtb=/tmp/x/board.dtb \\
          --command-line="<the append line of /mnt/extlinux/extlinux.conf>"
"""
import gzip
import hashlib
import os
import struct
import sys


def parse(d):
    magic, total, off_struct, off_strings, _, _, _, _, size_strings, size_struct = struct.unpack('>10I', d[:40])
    if magic != 0xd00dfeed:
        raise SystemExit('not a FIT image (no device tree magic)')
    if total > len(d):
        raise SystemExit('FIT image is truncated: header says %d bytes, file has %d' % (total, len(d)))
    s = d[off_struct:off_struct + size_struct]
    strs = d[off_strings:off_strings + size_strings]

    def name(o):
        return strs[o:strs.index(b'\0', o)].decode()
    i = 0
    path = []
    props = {}
    while i < len(s):
        tok = struct.unpack('>I', s[i:i + 4])[0]
        i += 4
        if tok == 1:
            e = s.index(b'\0', i)
            path.append(s[i:e].decode())
            i = (e + 4) & ~3
        elif tok == 2:
            path.pop()
        elif tok == 3:
            ln, no = struct.unpack('>II', s[i:i + 8])
            i += 8
            props['/'.join(path) + ':' + name(no)] = s[i:i + ln]
            i = (i + ln + 3) & ~3
        elif tok == 9:
            break
    return props


def text(b):
    return b.rstrip(b'\0').decode()


def main():
    if len(sys.argv) not in (2, 3):
        raise SystemExit(__doc__)
    fit = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) == 3 else None
    d = open(fit, 'rb').read()
    p = parse(d)
    print('%s: %d bytes, "%s"' % (fit, len(d), text(p.get(':description', b''))))
    images = sorted({k.split(':')[0].split('/')[2] for k in p if k.startswith('/images/') and k.count('/') >= 2})
    for im in images:
        base = '/images/' + im
        data = p.get(base + ':data')
        if data is None:
            raise SystemExit('%s: no data property (external data is not supported)' % im)
        h = p.get(base + '/hash-1:value')
        algo = text(p.get(base + '/hash-1:algo', b''))
        if h is None or algo != 'sha256':
            raise SystemExit('%s: no sha256 hash-1' % im)
        if hashlib.sha256(data).digest() != h:
            raise SystemExit('%s: SHA256 MISMATCH' % im)
        load = p.get(base + ':load')
        print('  %-10s %-8s %-5s %9d bytes  sha256 ok%s' % (
            im, text(p.get(base + ':type', b'')), text(p.get(base + ':compression', b'')), len(data),
            '  load 0x%x' % struct.unpack('>I', load)[0] if load else ''))
    conf = text(p.get('/configurations:default', b''))
    if not conf:
        raise SystemExit('no default configuration')
    c = '/configurations/' + conf
    kernel, ramdisk, fdt = (text(p.get(c + ':' + k, b'')) for k in ('kernel', 'ramdisk', 'fdt'))
    print('  default configuration %s: kernel=%s ramdisk=%s fdt=%s' % (conf, kernel, ramdisk or '-', fdt or '-'))
    if not kernel:
        raise SystemExit('the default configuration names no kernel')
    k = p['/images/%s:data' % kernel]
    if text(p['/images/%s:compression' % kernel]) == 'gzip':
        k = gzip.decompress(k)
    if k[56:60] != b'ARM\x64':
        raise SystemExit('the kernel is not an arm64 Image')
    to, isz, fl = struct.unpack('<3Q', k[8:32])
    print('  kernel Image: %d bytes unpacked, text_offset 0x%x, image_size 0x%x, flags 0x%x' % (len(k), to, isz, fl))
    if out:
        os.makedirs(out, exist_ok=True)
        open(os.path.join(out, 'Image'), 'wb').write(k)
        wrote = ['Image']
        if ramdisk:
            open(os.path.join(out, 'initrd.img'), 'wb').write(p['/images/%s:data' % ramdisk])
            wrote.append('initrd.img')
        if fdt:
            open(os.path.join(out, 'board.dtb'), 'wb').write(p['/images/%s:data' % fdt])
            wrote.append('board.dtb')
        print('  wrote to %s: %s' % (out, ' '.join(wrote)))


if __name__ == '__main__':
    main()
