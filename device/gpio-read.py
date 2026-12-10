# Read-only dump of MT8365 GPIO state (direction, output latch, input level, mux mode) via /dev/mem.
# Layout from drivers/pinctrl/mediatek/pinctrl-mt8365.c: 32 pins per DIR/DOUT/DIN register (stride 0x10),
# 10 pins per MODE register (3 bits each).
import mmap, os, struct, sys
BASE = 0x10005000
fd = os.open('/dev/mem', os.O_RDONLY | os.O_SYNC)
m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ, offset=BASE)
def r(off): return struct.unpack('<I', m[off:off + 4])[0]
for pin in [int(a) for a in sys.argv[1:]]:
    port, bit = pin >> 5, pin & 31
    din = (r(0x000 + port * 0x10) >> bit) & 1
    dout = (r(0x0A0 + port * 0x10) >> bit) & 1
    direction = (r(0x140 + port * 0x10) >> bit) & 1
    mode = (r(0x1E0 + (pin // 10) * 0x10) >> (3 * (pin % 10))) & 7
    print('gpio%-3d mode=%d dir=%s dout=%d din=%d' % (pin, mode, 'out' if direction else 'in ', dout, din))
