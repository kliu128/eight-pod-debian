#!/bin/sh
# Build build/debs/<package>_<version>_all.deb for each DKMS package in this
# directory (mt7663s-dkms, mt76-reorder-fix-dkms) in a debian:trixie container.
#
#   ./build-deb.sh                          all of them
#   ./build-deb.sh mt76-reorder-fix-dkms    one
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=$(dirname "$here")/build/debs
mkdir -p "$out"
[ $# -gt 0 ] || set -- mt7663s-dkms mt76-reorder-fix-dkms
for p in "$@"; do [ -f "$here/$p/debian/control" ] || { echo "no package $p in $here" >&2; exit 1; }; done

docker run --rm -e PKGS="$*" -v "$here:/src:ro" -v "$out:/out" debian:trixie sh -euc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -q update
    apt-get -q -y install --no-install-recommends debhelper dh-dkms
    for p in $PKGS; do
        rm -rf /tmp/build && mkdir /tmp/build
        cp -a "/src/$p" /tmp/build/
        cd "/tmp/build/$p"
        # -d: the package is only scripts, build-essential is not needed
        dpkg-buildpackage -b -d -us -uc
        cp ../"$p"_*_all.deb /out/
        dpkg-deb -I ../"$p"_*_all.deb
        dpkg-deb -c ../"$p"_*_all.deb
        cd /
    done
'
ls -l "$out"
