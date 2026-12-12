#!/usr/bin/env python3
# SPDX-License-Identifier: ISC
"""check-mt76-ko.py PATCHED.ko ORIGINAL.ko

Compares a rebuilt mt76.ko with the one of the linux-image package (both
uncompressed) and fails unless the rebuilt one can take its place:

  - same vermagic and dependencies,
  - exports the same symbols with the same CRCs (the other mt76 modules of the
    linux-image package were linked against those),
  - imports the same symbols with the same CRCs,
  - every function has the same size, except the ones named with --changed
    (default: mt76_rx_poll_complete and mt76_rx, the two functions the fixes
    are compiled into), which must differ, and the ones named with --may-change
    (default: the static A-MSDU helpers that the compiler may or may not keep
    as functions of their own). A function behind a changed one may gain or
    lose alignment padding (nop) because it starts at another offset; that is
    accepted if its instructions are otherwise the same.
"""
import struct, sys

def load(path):
    d = open(path, "rb").read()
    assert d[:4] == b"\x7fELF" and d[4] == 2 and d[5] == 1, path + ": not a little-endian ELF64 file"
    shoff, = struct.unpack_from("<Q", d, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", d, 0x3A)
    secs = []
    for i in range(shnum):
        name, typ, flags, addr, off, size, link, info, align, entsize = struct.unpack_from("<IIQQQQIIQQ", d, shoff + i * shentsize)
        secs.append([name, typ, off, size, link, entsize])
    stro = secs[shstrndx][2]
    def cstr(base, o):
        e = d.index(b"\0", base + o)
        return d[base + o:e].decode()
    for s in secs: s[0] = cstr(stro, s[0])
    out = {"exports": {}, "imports": {}, "modinfo": {}, "funcs": {}, "code": {}}
    out["nksym"] = sum(s[3] for s in secs if s[0] in ("__ksymtab", "__ksymtab_gpl")) // 12
    for name, typ, off, size, link, entsize in secs:
        if name == "__versions":
            for o in range(off, off + size, 64):
                crc, = struct.unpack_from("<Q", d, o)
                out["imports"][d[o + 8:o + 64].split(b"\0", 1)[0].decode()] = crc
        elif name == ".modinfo":
            for kv in d[off:off + size].split(b"\0"):
                if b"=" in kv:
                    k, v = kv.decode().split("=", 1)
                    out["modinfo"].setdefault(k, []).append(v)
        elif typ == 2:  # SHT_SYMTAB
            so = secs[link][2]
            for o in range(off, off + size, 24):
                st_name, st_info, st_other, st_shndx, st_value, st_size = struct.unpack_from("<IBBHQQ", d, o)
                if st_shndx == 0 or st_shndx >= len(secs):
                    continue
                n = cstr(so, st_name)
                if st_info & 15 == 2:  # STT_FUNC, defined
                    out["funcs"].setdefault(n, []).append(st_size)
                    o0 = secs[st_shndx][2] + st_value
                    out["code"].setdefault(n, []).append(tuple(struct.unpack_from("<%dI" % (st_size // 4), d, o0)))
                elif n.startswith("__crc_") and secs[st_shndx][0].startswith("__kcrctab"):
                    # SYMBOL_CRC() of <module>.mod.c: a label in front of the 32-bit CRC; the
                    # module linker script collects them in __kcrctab and __kcrctab_gpl
                    out["exports"][n[6:]] = struct.unpack_from("<I", d, secs[st_shndx][2] + st_value)[0]
    return out

NOP = 0xD503201F

def shape(words):
    """The instructions of an arm64 function without nop and without the offsets of
    pc-relative instructions, which move when padding is added or removed."""
    out = []
    for w in words:
        if w == NOP: continue
        if w & 0x7C000000 == 0x14000000: w &= 0xFC000000      # b, bl
        elif w & 0xFF000010 == 0x54000000: w &= 0xFF00001F    # b.cond
        elif w & 0x7E000000 == 0x34000000: w &= 0xFF00001F    # cbz, cbnz
        elif w & 0x7E000000 == 0x36000000: w &= 0xFFF8001F    # tbz, tbnz
        elif w & 0x1F000000 == 0x10000000: w &= 0x9F00001F    # adr, adrp
        elif w & 0x3B000000 == 0x18000000: w &= 0xFF00001F    # ldr (literal)
        out.append(w)
    return out

def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    changed = set()
    for a in sys.argv[1:]:
        if a.startswith("--changed="): changed |= set(a.split("=", 1)[1].split(","))
    if not changed: changed = {"mt76_rx_poll_complete", "mt76_rx"}
    may = set()
    for a in sys.argv[1:]:
        if a.startswith("--may-change="): may |= set(a.split("=", 1)[1].split(","))
    if not may: may = {"mt76_rx_release_amsdu", "mt76_rx_release_burst", "mt76_rx_amsdu_bystander"}
    new, old = load(args[0]), load(args[1])
    bad = []
    def check(what, ok, detail=""):
        print("%-4s %s%s" % ("ok" if ok else "FAIL", what, (": " + detail) if detail else ""))
        if not ok: bad.append(what)
    for k in ("vermagic", "depends", "name", "license"):
        check("modinfo %s is the same" % k, new["modinfo"].get(k) == old["modinfo"].get(k), "%s" % (new["modinfo"].get(k),))
    for kind in ("exports", "imports"):
        a, b = new[kind], old[kind]
        diff = sorted(s for s in set(a) | set(b) if a.get(s) != b.get(s))
        check("%s: %d symbols, same names and CRCs as the original" % (kind, len(a)), bool(a) and not diff, " ".join(diff[:8]))
    # the same exports again, from the size of the kernel's symbol tables (12 bytes per entry
    # with CONFIG_HAVE_ARCH_PREL32_RELOCATIONS): a module without __crc_ symbols must not pass
    for m, what in ((new, "rebuilt"), (old, "original")):
        check("%s module: one CRC for every exported symbol (%d)" % (what, m["nksym"]), m["nksym"] > 0 and m["nksym"] == len(m["exports"]))
    fa, fb = new["funcs"], old["funcs"]
    diff = sorted(n for n in set(fa) | set(fb) if sorted(fa.get(n, [])) != sorted(fb.get(n, [])))
    def padding_only(n):
        a, b = new["code"].get(n, []), old["code"].get(n, [])
        return len(a) == len(b) == 1 and shape(a[0]) == shape(b[0])
    padded = [n for n in diff if n not in changed and n not in may and padding_only(n)]
    unexpected = [n for n in diff if n not in changed and n not in may and n not in padded]
    check("functions: %d, all the same size except %s" % (len(fa), ", ".join(sorted(changed))), not unexpected,
          " ".join("%s %s->%s" % (n, fb.get(n), fa.get(n)) for n in unexpected[:8]))
    for n in padded:
        print("     %s: same instructions, alignment padding differs (size %s -> %s)" % (n, fb.get(n), fa.get(n)))
    for n in sorted(may):
        if n in diff: print("     %s: %s -> %s (helper of the A-MSDU collection)" % (n, fb.get(n), fa.get(n)))
    for n in sorted(changed):
        check("%s differs from the original (the fix is compiled in)" % n, n in diff, "size %s -> %s" % (fb.get(n), fa.get(n)))
    print("RESULT: %s" % ("FAILED: " + "; ".join(bad) if bad else "the rebuilt mt76.ko can replace the original"))
    sys.exit(1 if bad else 0)

main()
