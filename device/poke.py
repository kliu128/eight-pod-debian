# Runs on the STOCK hub. Tiny /dev/mem helpers (true 32-bit register accesses).
#   poke.py rd <addr>         - read one 32-bit register (no side effects for the registers used here)
#   poke.py wdtpet            - restart the hardware watchdog counter (same write the kernel's ping does)
#   poke.py gpio <pin> <0|1>  - set an MT8365 GPIO output latch via the DOUT SET/CLR registers
#   poke.py gpiostat <pin>    - print MODE/DIR/DOUT/DIN of one pin (read-only)
import ctypes, mmap, os, sys
def reg(addr, write=False):
    fd = os.open('/dev/mem', (os.O_RDWR if write else os.O_RDONLY) | os.O_SYNC)
    prot = mmap.PROT_READ | (mmap.PROT_WRITE if write else 0)
    m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, prot, offset=addr & ~0xfff)
    if write:
        return ctypes.c_uint32.from_buffer(m, addr & 0xfff)
    return ctypes.c_uint32.from_buffer_copy(m[addr & 0xffc:(addr & 0xffc) + 4])
G = 0x10005000
cmd = sys.argv[1]
if cmd == 'rd':
    print('0x%08x' % reg(int(sys.argv[2], 0)).value)
elif cmd == 'wdtpet':
    reg(0x10007008, True).value = 0x1971
elif cmd == 'gpio':
    pin, val = int(sys.argv[2]), int(sys.argv[3])
    reg(G + 0x0A0 + (pin >> 5) * 0x10 + (4 if val else 8), True).value = 1 << (pin & 31)
elif cmd == 'gpiostat':
    pin = int(sys.argv[2])
    bit = lambda base: (reg(G + base + (pin >> 5) * 0x10).value >> (pin & 31)) & 1
    mode = (reg(G + 0x1E0 + (pin // 10) * 0x10).value >> ((pin % 10) * 3)) & 7
    print('gpio%d mode=%d dir=%d dout=%d din=%d' % (pin, mode, bit(0x140), bit(0x0A0), bit(0x000)))
else:
    sys.exit('unknown command')
