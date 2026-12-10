# Runs on the STOCK hub inside a kexec "visit" started with ../build/visit.dtb, where the regions
# below are reserved (no-map) RAM: untouched by the kernel, reachable through /dev/mem.
#   ram.py regions            - show how /proc/iomem classifies each region
#   ram.py testwrite          - fill each region with a known pattern (DRAM survival test)
#   ram.py testcheck          - compare each region with that pattern, count flipped bits
#   ram.py dump <dir>         - save every region that holds a valid log (written by eight-ramlog)
# All accesses are aligned 32-bit words (the mapping is device-type memory).
import ctypes, hashlib, mmap, os, struct, sys, zlib
REGIONS = [0x58000000, 0x70000000, 0x90000000, 0xb0000000, 0xd0000000, 0xe8000000, 0x110000000, 0x130000000]
SIZE = 0x200000
MAGIC = b'EIGHTRAM'
def iomem_kind(addr):
    kind = 'not listed'
    for line in open('/proc/iomem'):
        if line.startswith(' '):
            continue
        rng, name = line.strip().split(' : ', 1)
        lo, hi = (int(x, 16) for x in rng.split('-'))
        if lo <= addr and addr + SIZE - 1 <= hi:
            kind = name
    return kind
def mapping(addr, write):
    fd = os.open('/dev/mem', (os.O_RDWR if write else os.O_RDONLY) | os.O_SYNC)
    m = mmap.mmap(fd, SIZE, mmap.MAP_SHARED, mmap.PROT_READ | (mmap.PROT_WRITE if write else 0), offset=addr)
    os.close(fd)
    return m
def read_words(addr, nbytes):
    m = mapping(addr, True)   # from_buffer needs a writable buffer; nothing is written here
    n = (nbytes + 3) // 4
    words = (ctypes.c_uint32 * n).from_buffer(m)[:]
    return struct.pack('<%dI' % n, *words)[:nbytes]
def write_bytes(addr, data):
    data += b'\0' * (-len(data) % 4)
    m = mapping(addr, True)
    n = len(data) // 4
    (ctypes.c_uint32 * n).from_buffer(m)[:] = struct.unpack('<%dI' % n, data)
def pattern(addr, n):
    out = bytearray(); i = 0
    while len(out) < n:
        out += hashlib.sha256(b'%x:%d' % (addr, i)).digest(); i += 1
    return bytes(out[:n])
def header(seq, payload):
    return MAGIC + struct.pack('<III', seq, len(payload), zlib.crc32(payload) & 0xffffffff) + b'\0' * 12
cmd = sys.argv[1] if len(sys.argv) > 1 else ''
if cmd == 'regions':
    for a in REGIONS: print('0x%09x %s' % (a, iomem_kind(a)))
elif cmd in ('testwrite', 'testcheck'):
    n = SIZE - 4096
    for a in REGIONS:
        kind = iomem_kind(a)
        if kind.lower() != 'reserved':
            print('0x%09x SKIPPED (iomem says: %s)' % (a, kind)); continue
        want = pattern(a, n)
        if cmd == 'testwrite':
            write_bytes(a, header(1, want) + want)
            got = read_words(a, 32 + n)
            print('0x%09x written, read-back %s' % (a, 'ok' if got == header(1, want) + want else 'MISMATCH'))
        else:
            got = read_words(a, 32 + n)
            hdr_ok = got[:32] == header(1, want)
            bad_bits = 0; bad_bytes = 0; first = -1
            if got[32:] != want:
                for i, (x, y) in enumerate(zip(got[32:], want)):
                    if x != y:
                        bad_bytes += 1; bad_bits += bin(x ^ y).count('1')
                        if first < 0: first = i
            print('0x%09x header %s, %d wrong bytes, %d flipped bits of %d%s' % (a, 'ok' if hdr_ok else 'BAD', bad_bytes, bad_bits, n * 8, '' if first < 0 else ', first at +0x%x' % first))
elif cmd == 'dump':
    out = sys.argv[2]; os.makedirs(out, exist_ok=True)
    for a in REGIONS:
        kind = iomem_kind(a)
        if kind.lower() != 'reserved':
            print('0x%09x SKIPPED (iomem says: %s)' % (a, kind)); continue
        h = read_words(a, 32)
        if h[:8] != MAGIC:
            print('0x%09x no log header' % a); continue
        seq, ln, crc = struct.unpack('<III', h[8:20])
        if ln > SIZE - 32:
            print('0x%09x header with impossible length %d' % (a, ln)); continue
        data = read_words(a, 32 + ln)[32:]
        ok = (zlib.crc32(data) & 0xffffffff) == crc
        open('%s/ramlog-%09x-seq%d-%s.bin' % (out, a, seq, 'ok' if ok else 'damaged'), 'wb').write(data)
        print('0x%09x seq %d, %d bytes, crc %s' % (a, seq, ln, 'ok' if ok else 'MISMATCH'))
elif cmd == 'raw':
    # raw <addr> <size> <file>: save a reserved (no-map) window as it is, 1 MiB at a time
    addr = int(sys.argv[2], 0); size = int(sys.argv[3], 0)
    fd = os.open('/dev/mem', os.O_RDWR | os.O_SYNC)
    with open(sys.argv[4], 'wb') as f:
        for off in range(0, size, 0x100000):
            n = min(0x100000, size - off)
            m = mmap.mmap(fd, n, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=addr + off)
            words = (ctypes.c_uint32 * (n // 4)).from_buffer(m)[:]
            f.write(struct.pack('<%dI' % (n // 4), *words))
            del words; m.close()
    os.close(fd)
    print('0x%09x: %d bytes saved to %s' % (addr, size, sys.argv[4]))
else:
    sys.exit('usage: ram.py regions|testwrite|testcheck|dump <dir>|raw <addr> <size> <file>')
