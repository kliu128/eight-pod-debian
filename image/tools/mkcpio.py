#!/usr/bin/env python3
"""Write a newc cpio archive of a directory tree to stdout (no cpio binary needed).

    mkcpio.py SRC_DIR [ARCHIVE_PREFIX] > out.cpio
    mkcpio.py /tmp/stage eight-stage | gzip -1 > stage.cpio.gz

Every entry is owned by root:root; modes are taken from the source tree.
Pure stdlib, works with python3 >= 3.5 (runs on the stock Eight OS).
"""
import os
import stat
import sys


def entry(out, name, mode, data=b"", nlink=1, ino=[1]):
    name_b = name.encode() + b"\0"
    ino[0] += 1
    hdr = "070701" + "".join(
        "%08X" % v
        for v in (ino[0], mode, 0, 0, nlink, 0, len(data), 0, 0, 0, 0, len(name_b), 0)
    )
    out.write(hdr.encode())
    out.write(name_b)
    out.write(b"\0" * ((4 - (110 + len(name_b)) % 4) % 4))
    out.write(data)
    out.write(b"\0" * ((4 - len(data) % 4) % 4))


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    src = sys.argv[1].rstrip("/")
    prefix = sys.argv[2].strip("/") if len(sys.argv) > 2 else ""
    out = sys.stdout.buffer
    if prefix:
        parts = prefix.split("/")
        for i in range(1, len(parts) + 1):
            entry(out, "/".join(parts[:i]), stat.S_IFDIR | 0o755, nlink=2)
    for root, dirs, files in os.walk(src):
        dirs.sort()
        rel = os.path.relpath(root, src)
        base = prefix if rel == "." else (prefix + "/" + rel if prefix else rel)
        for d in dirs:
            p = os.path.join(root, d)
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                entry(out, base + "/" + d if base else d, stat.S_IFLNK | 0o777, os.readlink(p).encode())
            else:
                entry(out, base + "/" + d if base else d, stat.S_IFDIR | stat.S_IMODE(st.st_mode), nlink=2)
        dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(root, d))]
        for f in sorted(files):
            p = os.path.join(root, f)
            st = os.lstat(p)
            name = base + "/" + f if base else f
            if stat.S_ISLNK(st.st_mode):
                entry(out, name, stat.S_IFLNK | 0o777, os.readlink(p).encode())
            elif stat.S_ISREG(st.st_mode):
                with open(p, "rb") as fh:
                    entry(out, name, stat.S_IFREG | stat.S_IMODE(st.st_mode), fh.read())
    entry(out, "TRAILER!!!", 0, nlink=1)
    out.flush()


if __name__ == "__main__":
    main()
