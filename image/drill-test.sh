#!/bin/bash
# Offline validation of the upgrade drill (VARIANT=full image), on the Mac in Docker.
# Needs build-full/ (VARIANT=full image/build.sh). Never touches the device or build/.
#
#   image/drill-test.sh a       chroot: upgrade, DKMS, boot menu, guard, break/unbreak
#   image/drill-test.sh a2      chroot: DKMS broken BEFORE the upgrade (new kernel demoted)
#   image/drill-test.sh b1      QEMU: upgraded kernel + Debian initrd + RAM root, direct boot
#   image/drill-test.sh b2      QEMU: first-stage image -> eight-upgrade-drill kexec -> menu kernel
#   image/drill-test.sh clean   delete the scratch directory in the docker volume
#   OUT_DIR=<dir>               the full build to test (default build-full)
# b1 and b2 use the root phase a leaves behind. Logs: <OUT_DIR>/drill/
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
OUT=${OUT_DIR:-build-full}
case "$OUT" in /*) ;; *) OUT="$R/$OUT" ;; esac
[ -f "$OUT/initrd-base.cpio" ] || { echo "no $OUT/initrd-base.cpio: run VARIANT=full image/build.sh first" >&2; exit 1; }
if [ "$OUT" = "$R/build-full" ]; then TAG=-full; else TAG="-full-$(basename "$OUT" | tr -c 'A-Za-z0-9_.\n-' '_')"; fi
exec docker run --rm --privileged -e WORK_TAG="$TAG" -e QEMU_MEM="${QEMU_MEM:-}" \
	-v "$R/image:/image:ro" -v "$OUT:/out" -v eightpod-cache:/cache \
	eightpod-builder /image/container/drill-test.sh "$@"
