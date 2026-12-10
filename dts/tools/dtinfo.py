#!/usr/bin/env python3
"""Small helpers over `dtc -I dtb -O dts` output: enabled nodes + compatibles,
and the pin configuration actually referenced by enabled devices."""
import re, subprocess, sys

class Node:
    def __init__(self, name, parent=None):
        self.name, self.parent, self.props, self.children = name, parent, {}, []
    @property
    def path(self):
        if self.parent is None:
            return "/"
        p = self.parent.path
        return (p if p.endswith("/") else p + "/") + self.name
    def enabled(self):
        n = self
        while n is not None:
            s = n.props.get("status")
            if s is not None and s.strip('"') not in ("okay", "ok"):
                return False
            n = n.parent
        return True
    def walk(self):
        yield self
        for c in self.children:
            yield from c.walk()

def parse(dts_text):
    root, cur = None, None
    for raw in dts_text.splitlines():
        line = raw.strip()
        if not line or line.startswith("/dts-v1/") or line.startswith("/memreserve/"):
            continue
        m = re.match(r"^(?:[\w,.+-]+:\s*)*([\w,.+@/-]+)\s*\{$", line)
        if m:
            n = Node(m.group(1), cur)
            if cur is None:
                root = n
            else:
                cur.children.append(n)
            cur = n
            continue
        if line == "};":
            cur = cur.parent
            continue
        m = re.match(r"^([\w,.+#?-]+)(?:\s*=\s*(.*))?;$", line)
        if m and cur is not None:
            cur.props[m.group(1)] = m.group(2) if m.group(2) is not None else True
    return root

def load(path):
    if path.endswith(".dtb"):
        txt = subprocess.run(["dtc", "-I", "dtb", "-O", "dts", "-q", path], check=True,
                             capture_output=True, text=True).stdout
    else:
        txt = open(path).read()
    return parse(txt)

def cells(v):
    if v is True or v is None:
        return []
    out = []
    for grp in re.findall(r"<([^>]*)>", v):
        out += [int(x, 0) for x in grp.split()]
    return out

def strings(v):
    return re.findall(r'"([^"]*)"', v) if isinstance(v, str) else []

def by_phandle(root):
    return {cells(n.props["phandle"])[0]: n for n in root.walk() if "phandle" in n.props}

def pin_states(root):
    """{(pin): {(consumer path, state name): {'func': n, conf...}}} for enabled consumers."""
    ph = by_phandle(root)
    res = {}
    for n in root.walk():
        if not n.enabled() or "pinctrl-names" not in n.props:
            continue
        names = strings(n.props["pinctrl-names"])
        for i, st in enumerate(names):
            for h in cells(n.props.get("pinctrl-%d" % i)):
                grp = ph.get(h)
                if grp is None:
                    continue
                for sub in grp.walk():
                    if "pinmux" not in sub.props:
                        continue
                    conf = {k: (cells(v)[0] if cells(v) else True) for k, v in sub.props.items()
                            if k not in ("pinmux", "phandle")}
                    for c in cells(sub.props["pinmux"]):
                        res.setdefault(c >> 8, {})[(n.path, st)] = dict(func=c & 0xff, **conf)
    return res

if __name__ == "__main__":
    cmd, path = sys.argv[1], sys.argv[2]
    root = load(path)
    if cmd == "nodes":
        for n in root.walk():
            if "compatible" in n.props and n.enabled():
                print("%s\t%s" % (n.path, " ".join(strings(n.props["compatible"]))))
    elif cmd == "disabled":
        for n in root.walk():
            if "compatible" in n.props and not n.enabled() and (n.parent is None or n.parent.enabled()):
                print("%s\t%s" % (n.path, " ".join(strings(n.props["compatible"]))))
    elif cmd == "pins":
        ps = pin_states(root)
        for pin in sorted(ps):
            for (cons, st), c in sorted(ps[pin].items()):
                extra = " ".join("%s%s" % (k, "" if v is True else "=%s" % v) for k, v in sorted(c.items()) if k != "func")
                print("pin %3d func %d  %-28s %-10s %s" % (pin, c["func"], cons.split("/")[-1], st, extra))
