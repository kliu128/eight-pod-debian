#!/bin/bash
# Offline test of the slot-b install (install/eight-install, eight-boot-sync,
# eight-fw-setenv), on the Mac in Docker. Never touches the device.
# Needs a full build (VARIANT=full image/build.sh).
#
#   image/install-test.sh disk      disk image with the hub's partition table + stand-ins
#   image/install-test.sh install   eight-install: refusals, dry run, install, checks
#   image/install-test.sh boot      QEMU: boot the installed system (root=PARTLABEL=rootfs_b)
#   image/install-test.sh upgrade   kernel upgrade on the installed root: two kernels on boot_b
#   image/install-test.sh uboot [case ...]   upstream U-Boot 2022.04 with the hub's stored
#                                   environment and boot scripts: FIT boot, slot fallback,
#                                   reboots (builds that U-Boot first, once, in a
#                                   debian:bookworm container: image/container/uboot-build.sh)
#   image/install-test.sh purge     (after upgrade) removing the old kernel removes its FIT
#   image/install-test.sh all       all of the above, in an order that works
#   image/install-test.sh uboot-build   only build that U-Boot
#   image/install-test.sh clean     delete the scratch directories in the docker volume
#   OUT_DIR=<dir>                   the full build to test (default build-full)
# Logs: <OUT_DIR>/install-test/ and <OUT_DIR>/uboot-test/
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
OUT=${OUT_DIR:-build-full}
case "$OUT" in /*) ;; *) OUT="$R/$OUT" ;; esac
[ -f "$OUT/initrd-base.cpio" ] || { echo "no $OUT/initrd-base.cpio: run VARIANT=full image/build.sh first" >&2; exit 1; }
if [ "$OUT" = "$R/build-full" ]; then TAG=-full; else TAG="-full-$(basename "$OUT" | tr -c 'A-Za-z0-9_.\n-' '_')"; fi
ENVTEST=()
[ ! -d "$R/build/envtest" ] || ENVTEST=(-v "$R/build/envtest:/envtest:ro")
# the sources of the FIT image that booted on the hub: the test compares structures with it
[ ! -s "$R/build/proofJ/in/proof.its" ] || ENVTEST+=(-v "$R/build/proofJ/in:/proof:ro")
if [ "${1:-}" = uboot-build ] || [ "${1:-}" = uboot ] || [ "${1:-}" = all ]; then
	docker run --rm -v "$R/image:/image:ro" -v eightpod-cache:/cache debian:bookworm /image/container/uboot-build.sh
	[ "$1" != uboot-build ] || exit 0
fi
exec docker run --rm --privileged -e WORK_TAG="$TAG" -e QEMU_MEM="${QEMU_MEM:-}" \
	-v "$R/image:/image:ro" -v "$R/install:/install:ro" -v "$OUT:/out" -v eightpod-cache:/cache \
	${ENVTEST[@]+"${ENVTEST[@]}"} \
	eightpod-builder /image/container/install-test.sh "$@"
