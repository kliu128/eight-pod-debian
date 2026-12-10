#!/bin/sh
# Build mt7663s.ko with the .deb in a clean debian:trixie arm64 container,
# check the result and copy it to build/modules/<kernel release>/.
#
#   ./build-module.sh            kernel of linux-image-arm64 in trixie main only
#   ./build-module.sh security   the same with trixie-security enabled
#
# The module is built for the kernel that the linux-image-arm64 metapackage
# of the enabled suites depends on.  The checks are the ones in README.md;
# the script fails if one of them does.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
deb=$(ls "$root"/build/debs/mt7663s-dkms_*_all.deb | tail -n 1)
mkdir -p "$root/build/modules"

docker run --rm --platform linux/arm64 \
    -e SECURITY="${1:-}" \
    -v "$deb:/tmp/$(basename "$deb"):ro" \
    -v "$root/build/modules:/out" \
    debian:trixie bash -euo pipefail -c '
export DEBIAN_FRONTEND=noninteractive
key=/usr/share/keyrings/debian-archive-keyring.pgp

rm -f /etc/apt/sources.list.d/*
printf "Types: deb\nURIs: http://deb.debian.org/debian\nSuites: trixie\nComponents: main\nSigned-By: $key\n" \
    >/etc/apt/sources.list.d/debian.sources
if [ "$SECURITY" = security ]; then
    printf "Types: deb\nURIs: http://deb.debian.org/debian-security\nSuites: trixie-security\nComponents: main\nSigned-By: $key\n" \
        >/etc/apt/sources.list.d/security.sources
fi
apt-get -q update

section() { printf "\n=== %s\n" "$*"; }

section "kernel of the linux-image-arm64 metapackage"
apt-cache policy linux-image-arm64 | sed -n "1,2p;/Candidate/p"
image=$(apt-cache depends --no-recommends --no-suggests linux-image-arm64 |
    sed -n "s/^ *Depends: \(linux-image-[0-9].*\)/\1/p" | head -n 1)
R=${image#linux-image-}
echo "kernel release: $R"

section "apt-get install --no-install-recommends linux-image-$R linux-headers-$R mt7663s-dkms"
apt-get -q -y install --no-install-recommends "linux-image-$R" "linux-headers-$R" /tmp/mt7663s-dkms_*_all.deb \
    >/tmp/apt.log 2>&1 || { cat /tmp/apt.log; exit 1; }
sed -n "/^Setting up mt7663s-dkms/,/depmod/p" /tmp/apt.log
dpkg-query -W "linux-image-$R" "linux-headers-$R" "linux-source*" "linux-headers-arm64" dkms mt7663s-dkms

fail() { echo "FAILED: $*"; exit 1; }
ko=/lib/modules/$R/updates/dkms/mt7663s.ko.xz

section "dkms status"
dkms status
dkms status | grep -q "^mt7663s/.*, $R, .*: installed" || fail "not installed for $R"

section "modinfo -k $R mt7663s"
modinfo -k "$R" mt7663s
[ "$(modinfo -k "$R" -F filename mt7663s)" = "$ko" ] || fail "module is not in updates/dkms"
modinfo -k "$R" -F alias mt7663s | grep -qx "sdio:c\*v037Ad7603\*" || fail "sdio alias missing"
case "$(modinfo -k "$R" -F vermagic mt7663s)" in "$R "*) ;; *) fail "vermagic is not for $R" ;; esac

section "modprobe --dry-run --show-depends -S $R mt7663s, and the package owning each module"
modprobe --dry-run --show-depends -S "$R" mt7663s >/tmp/deps
while read -r _ f _; do
    pkg=$(dpkg -S "$(realpath "$f")" 2>/dev/null | cut -d: -f1) || pkg=
    printf "%-34s %s\n" "${pkg:-(none: built by dkms)}" "$f"
    [ -n "$pkg" ] || [ "$f" = "$ko" ] || fail "$f is not from a package"
done </tmp/deps

# /boot/System.map-* is only a stub in Debian, so depmod -F cannot be used;
# Module.symvers in linux-headers has every symbol the kernel and its modules
# export, with CRCs.
section "depmod -n -e -E Module.symvers $R (unresolved symbols, CRC mismatches)"
depmod -n -e -E "/lib/modules/$R/build/Module.symvers" "$R" 2>&1 >/dev/null | tee /tmp/depmod.err
[ ! -s /tmp/depmod.err ] || fail "depmod reported problems"
echo "no warnings"

section "symbols mt7663s imports, against Module.symvers of linux-headers-$R"
xz -dc "$ko" >/tmp/mt7663s.ko
modprobe --dump-modversions /tmp/mt7663s.ko >/tmp/imports || true
if [ -s /tmp/imports ]; then
    awk -F"\t" "
        NR == FNR { crc[\$2] = \$1; mod[\$2] = \$3; next }
        { split(\$0, a, /[ \t]+/)
          if (!(a[2] in crc)) { print \"MISSING \" a[2]; bad++ }
          else if (crc[a[2]] != a[1]) { print \"CRC MISMATCH \" a[2]; bad++ }
          else from[mod[a[2]]]++ }
        END { for (m in from) printf \"%3d matching CRCs  %s\n\", from[m], m; exit bad != 0 }
    " "/lib/modules/$R/build/Module.symvers" /tmp/imports | sort -k4 || fail "symbol check"
else
    echo "kernel built without CONFIG_MODVERSIONS, nothing to compare"
fi

section "result"
mkdir -p "/out/$R"
cp "$ko" "/out/$R/mt7663s.ko.xz"
cp /tmp/mt7663s.ko "/out/$R/mt7663s.ko"
{
    echo "mt7663s for $R, built $(date -u +%Y-%m-%dT%H:%MZ) by dkms/build-module.sh"
    dpkg-query -W -f "\${Package} \${Version}\n" "linux-image-$R" "linux-headers-$R" "linux-source-*" mt7663s-dkms dkms
    grep "^mt7663s-dkms:" "/var/lib/dkms/mt7663s/"*"/$R/"*/log/make.log
    (cd "/out/$R" && sha256sum mt7663s.ko mt7663s.ko.xz)
} >"/out/$R/build-info.txt"
cat "/out/$R/build-info.txt"
'
