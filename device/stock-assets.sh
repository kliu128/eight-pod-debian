#!/bin/sh
# Runs on the STOCK hub. Extracts the stock kernel Image (from /boot/fitImage) and the live
# device tree into RAM (/tmp/eight/stock). Reads flash, writes only tmpfs.
set -eu
D=/tmp/eight/stock
mkdir -p "$D"
python3 - "$D" <<'PY'
import struct, sys, gzip, hashlib
out = sys.argv[1]
d = open('/boot/fitImage', 'rb').read()
magic, total, off_struct, off_strings, _, _, _, _, size_strings, size_struct = struct.unpack('>10I', d[:40])
assert magic == 0xd00dfeed
s = d[off_struct:off_struct + size_struct]
strs = d[off_strings:off_strings + size_strings]
def name(o): return strs[o:strs.index(b'\0', o)].decode()
i = 0; path = []; props = {}
while i < len(s):
    tok = struct.unpack('>I', s[i:i + 4])[0]; i += 4
    if tok == 1:
        e = s.index(b'\0', i); path.append(s[i:e].decode()); i = (e + 4) & ~3
    elif tok == 2:
        path.pop()
    elif tok == 3:
        ln, no = struct.unpack('>II', s[i:i + 8]); i += 8
        props['/'.join(path) + ':' + name(no)] = s[i:i + ln]; i = (i + ln + 3) & ~3
    elif tok == 9:
        break
k = props['/images/kernel-1:data']
comp = props['/images/kernel-1:compression'].rstrip(b'\0').decode()
h = props.get('/images/kernel-1/hash-1:value')
if h is not None:
    assert hashlib.sha256(k).digest() == h, 'kernel hash mismatch'
img = gzip.decompress(k) if comp == 'gzip' else k
assert img[56:60] == b'ARM\x64', 'not an arm64 Image'
open(out + '/Image', 'wb').write(img)
to, isz, fl = struct.unpack('<3Q', img[8:32])
print('stock Image %d bytes, text_offset 0x%x, image_size 0x%x, flags 0x%x' % (len(img), to, isz, fl))
PY
cat /sys/firmware/fdt > "$D/stock.dtb"
ls -la "$D"
