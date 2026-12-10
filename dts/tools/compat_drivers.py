#!/usr/bin/env python3
"""Map every enabled node's compatible strings to the 6.12 driver source that
matches them and to the Kconfig symbol (and its value in Debian's arm64 config).

  xz -dc linux-source-6.12.tar.xz | compat_drivers.py scan board.dtb > hits.json
  compat_drivers.py report board.dtb hits.json config-arm64
"""
import json, os, re, sys, tarfile
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dtinfo

def node_compats(dtb):
    root = dtinfo.load(dtb)
    return [(n.path, dtinfo.strings(n.props["compatible"])) for n in root.walk()
            if "compatible" in n.props and n.enabled()]

def scan(dtb):
    wanted = sorted({c for _, cs in node_compats(dtb) for c in cs})
    needles = {c: ('"%s"' % c).encode() for c in wanted}
    hits, makefiles = {c: [] for c in wanted}, {}
    tf = tarfile.open(fileobj=sys.stdin.buffer, mode="r|")
    for m in tf:
        if not m.isfile():
            continue
        name = m.name.split("/", 1)[1] if "/" in m.name else m.name
        top = name.split("/", 1)[0]
        if top not in ("drivers", "arch", "kernel", "sound", "net", "lib"):
            continue
        if name.startswith("arch/") and not name.startswith("arch/arm64/"):
            continue
        base = os.path.basename(name)
        if base in ("Makefile", "Kbuild"):
            makefiles[name] = tf.extractfile(m).read().decode("utf-8", "replace")
        elif name.endswith(".c") and "/boot/dts/" not in name:
            data = tf.extractfile(m).read()
            for c, nd in needles.items():
                if nd in data:
                    hits[c].append(name)
    json.dump({"hits": hits, "makefiles": makefiles}, sys.stdout)

def mk_lines(text):
    return [l for l in re.sub(r"\\\n", " ", text).splitlines() if not l.lstrip().startswith("#")]

def symbol_for(path, makefiles, depth=0):
    """Kconfig symbol gating drivers/.../foo.c, resolving composite objects."""
    d, obj = os.path.dirname(path), os.path.basename(path)[:-2] + ".o"
    mk = makefiles.get(d + "/Makefile") or makefiles.get(d + "/Kbuild")
    if mk is None or depth > 4:
        return None
    lines = mk_lines(mk)
    for l in lines:
        m = re.match(r"\s*obj-\$\((CONFIG_\w+)\)\s*[+:]?=(.*)", l)
        if m and obj in m.group(2).split():
            return m.group(1)
    for l in lines:
        m = re.match(r"\s*([\w-]+)-(y|objs|\$\((CONFIG_\w+)\))\s*[+:]?=(.*)", l)
        if m and m.group(1) != "obj" and obj in m.group(4).split():
            if m.group(3):
                return m.group(3)
            s = symbol_for(d + "/" + m.group(1) + ".c", makefiles, depth + 1)
            if s:
                return s
    for l in lines:
        m = re.match(r"\s*obj-y\s*[+:]?=(.*)", l)
        if m and obj in m.group(1).split():
            return dir_symbol(d, makefiles)
    return None

def dir_symbol(d, makefiles):
    parent, name = os.path.dirname(d), os.path.basename(d) + "/"
    mk = makefiles.get(parent + "/Makefile")
    if mk is None:
        return None
    for l in mk_lines(mk):
        m = re.match(r"\s*obj-\$\((CONFIG_\w+)\)\s*[+:]?=(.*)", l)
        if m and name in m.group(2).split():
            return m.group(1)
    return "(obj-y)"

def cfg_value(cfg, sym):
    if sym is None or not sym.startswith("CONFIG_"):
        return "?"
    m = re.search(r"^%s=(.*)$" % re.escape(sym), cfg, re.M)
    if m:
        return m.group(1)
    return "unset" if re.search(r"^# %s is not set$" % re.escape(sym), cfg, re.M) else "absent"

def report(dtb, hits_json, config):
    j = json.load(open(hits_json))
    hits, makefiles, cfg = j["hits"], j["makefiles"], open(config).read()
    seen = set()
    for path, comps in node_compats(dtb):
        key = tuple(comps)
        if key in seen:
            continue
        seen.add(key)
        rows = []
        for c in comps:
            for f in hits.get(c, []):
                sym = symbol_for(f, makefiles)
                rows.append((c, f, sym, cfg_value(cfg, sym)))
        if not rows:
            print("%s\t%s\t-\t-\t-" % (path, comps[0]))
        for c, f, sym, val in rows:
            print("%s\t%s\t%s\t%s\t%s" % (path, c, f, sym, val))

if __name__ == "__main__":
    if sys.argv[1] == "scan":
        scan(sys.argv[2])
    else:
        report(*sys.argv[2:5])
