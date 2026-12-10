#!/bin/sh
# Build build/debs/mt7663s-dkms_<version>_all.deb from dkms/mt7663s-dkms in a
# debian:trixie container.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=$(dirname "$here")/build/debs
mkdir -p "$out"

docker run --rm -v "$here/mt7663s-dkms:/src:ro" -v "$out:/out" debian:trixie sh -euc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -q update
    apt-get -q -y install --no-install-recommends debhelper dh-dkms
    cp -a /src /tmp/mt7663s-dkms
    cd /tmp/mt7663s-dkms
    # -d: the package is only scripts, build-essential is not needed
    dpkg-buildpackage -b -d -us -uc
    cp ../mt7663s-dkms_*_all.deb /out/
    dpkg-deb -I ../mt7663s-dkms_*_all.deb
    dpkg-deb -c ../mt7663s-dkms_*_all.deb
'
ls -l "$out"
