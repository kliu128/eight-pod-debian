#!/bin/bash
# Build a statically linked aarch64 kexec from Debian's kexec-tools source.
# Runs inside a debian:trixie arm64 container; writes /out/kexec-static.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
cat > /etc/apt/sources.list.d/debian.sources <<SRC
Types: deb deb-src
URIs: http://deb.debian.org/debian
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
SRC
apt-get update -qq
apt-get install -y -qq --no-install-recommends build-essential dpkg-dev zlib1g-dev liblzma-dev libzstd-dev file ca-certificates >/dev/null
mkdir -p /src && cd /src
apt-get source -qq kexec-tools >/dev/null
cd kexec-tools-*/
dpkg-parsechangelog -S Version > /tmp/kexec-version
# Debian patches are already applied by dpkg-source (3.0 quilt).
./configure --sbindir=/sbin LDFLAGS=-static --without-xen >/tmp/configure.log 2>&1 || { tail -30 /tmp/configure.log; exit 1; }
grep -E "zlib|lzma|zstd" /tmp/configure.log | tail -5 || true
make -j"$(nproc)" >/tmp/make.log 2>&1 || { tail -40 /tmp/make.log; exit 1; }
strip build/sbin/kexec
install -m 0755 build/sbin/kexec /out/kexec-static
file /out/kexec-static
/out/kexec-static --version
echo "debian source version: $(cat /tmp/kexec-version)"
ls -la /out/kexec-static
