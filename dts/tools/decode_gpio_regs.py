#!/usr/bin/env python3
"""Decode a raw dump of the MT8365 GPIO/pinctrl block (0x10005000, words 0x000..0x9fc)
taken read-only from the running vendor kernel.  Register layout from
drivers/pinctrl/mediatek/pinctrl-mt8365.c + pinctrl-mtk-common.c (linux 6.12)."""
import re, sys, json

def load(path):
    for line in open(path):
        w = line.split()
        if len(w) > 600 and all(re.fullmatch(r"[0-9a-f]{8}", x) for x in w):
            return [int(x, 16) for x in w]
    raise SystemExit("no register dump line found")

def parse_tables(src):
    txt = open(src).read()
    spec = {int(a): (int(b, 16), int(c), int(d), int(e)) for a, b, c, d, e in
            re.findall(r"MTK_PIN_PUPD_SPEC_SR\((\d+), (0x[0-9a-fA-F]+), (\d+), (\d+), (\d+)\)", txt)}
    drv = {int(a): (int(b, 16), int(c), int(d)) for a, b, c, d in
           re.findall(r"MTK_PIN_DRV_GRP\((\d+), (0x[0-9a-fA-F]+), (\d+), (\d+)\)", txt)}
    ies_blk = txt[txt.index("mt8365_ies_set[]"):txt.index("mt8365_smt_set[]")]
    ies = [(int(a), int(b), int(c, 16), int(d)) for a, b, c, d in
           re.findall(r"MTK_PIN_IES_SMT_SPEC\((\d+), (\d+), (0x[0-9a-fA-F]+), (\d+)\)", ies_blk)]
    return spec, drv, ies

# drive groups (min, max, low_bit, high_bit, step) per pinctrl-mt8365.c mt8365_drv_grp[];
# encoding per mtk_pconf_set_driving(): field = mA / step - 1 at bit (pin_bit + low_bit)
DRV_GRP = {0: (4, 16, 1, 2, 4), 1: (2, 8, 1, 2, 2), 2: (2, 16, 0, 2, 2)}

def decode(regs, spec, drv, ies, pin):
    r = lambda off: regs[off // 4]
    bit = lambda base: (r(base + (pin // 32) * 0x10) >> (pin % 32)) & 1
    d = {"pin": pin}
    d["mode"] = (r(0x1E0 + (pin // 10) * 0x10) >> ((pin % 10) * 3)) & 7
    d["dir"] = "out" if bit(0x140) else "in"
    d["dout"] = bit(0x0A0)
    d["din"] = bit(0x000)
    if pin in spec:
        off, pupd, r1, r0 = spec[pin]
        v = r(off)
        rr = ((v >> r1) & 1) << 1 | ((v >> r0) & 1)
        d["pull"] = "none" if rr == 0 else ("down" if (v >> pupd) & 1 else "up") + "-R1R0_%d%d" % (rr >> 1, rr & 1)
    else:
        d["pull"] = ("up" if bit(0x900) else "down") if bit(0x860) else "none"
    for a, b, off, sh in ies:
        if a <= pin <= b:
            d["ies"] = (r(off) >> sh) & 1
    if pin in drv:
        off, sh, grp = drv[pin]
        mn, mx, low, high, step = DRV_GRP[grp]
        val = (r(off) >> (sh + low)) & ((1 << (high - low + 1)) - 1)
        d["drv_mA"] = (val + 1) * step
    return d

if __name__ == "__main__":
    dump, src = sys.argv[1], sys.argv[2]
    pins = [int(p) for p in sys.argv[3:]]
    regs = load(dump)
    spec, drv, ies = parse_tables(src)
    out = [decode(regs, spec, drv, ies, p) for p in pins]
    for d in out:
        print("pin %3d mode=%d dir=%-3s dout=%d din=%d pull=%-12s ies=%s drv=%smA" % (
            d["pin"], d["mode"], d["dir"], d["dout"], d["din"], d["pull"], d.get("ies", "?"), d.get("drv_mA", "?")))
