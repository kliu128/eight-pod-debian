#!/bin/bash
# Container test of the automatic-update settings of an installed hub
# (image/rootfs-full/etc/apt/apt.conf.d/52eight-unattended-upgrades and the drop-ins of the
# apt timers and services), on the Mac in Docker. Never touches the device, needs no build.
#
#   image/auto-upgrades-test.sh [suite]     suite: trixie (default)
#
# Needs a kernel update and another update waiting in that suite's archives (the test
# installs the release's kernel and lets the security suite offer the newer one); says so
# and exits 77 when the archives have none.
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
exec docker run --rm --platform linux/arm64 -v "$R/image:/image:ro" \
	"debian:${1:-trixie}" /image/container/auto-upgrades-test.sh
