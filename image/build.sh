#!/bin/bash
# Build the Eight Pod Debian RAM image on the Mac (Docker, arm64).
#
#   image/build.sh            build build/vmlinuz, build/initrd-base.cpio, build/manifest.txt
#   image/build.sh test       ... then run the QEMU smoke tests (logs in build/qemu/)
#   image/build.sh kexec      (re)build build/kexec-static only
#   COMP=xz|zstd image/build.sh   force the squashfs compressor
#
#   VARIANT=full image/build.sh   the upgrade-drill image: apt sources (trixie, -updates,
#                             -security), dkms + linux-headers + linux-source-6.12 +
#                             mt7663s-dkms + mt76-reorder-fix-dkms (the modules are built by
#                             DKMS in the image),
#                             squashfs-tools and the drill scripts of image/rootfs-full/.
#                             Output: build-full/ (never build/).
#   OUT_DIR=<dir> image/build.sh  write the artifacts to <dir> (relative to the project)
#                             instead of build/ (lean) or build-full/ (full)
#
# Inputs are always read from build/, and only read: build/dtb/*.dtb,
# build/modules/<release>/mt7663s.ko (lean), build/debs/*.deb (full), build/kexec-static,
# build/stage-in/authorized_keys. The one thing written there is authorized_keys, and only
# by the default lean build (as before) or when it does not exist yet.
#
# Re-runs are fast: the debootstrapped base rootfs is cached in the docker
# volume "eightpod-cache" (one base tar per variant); only the overlay, squashfs
# and cpio are redone. Each output directory has its own work area in that volume.
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
IN="$R/build"
VARIANT=${VARIANT:-lean}
case "$VARIANT" in
lean) DEF_OUT="$R/build" ;;
full) DEF_OUT="$R/build-full" ;;
*) echo "unknown VARIANT=$VARIANT (lean or full)" >&2; exit 2 ;;
esac
if [ -n "${OUT_DIR:-}" ]; then
	case "$OUT_DIR" in /*) OUT=$OUT_DIR ;; *) OUT="$R/$OUT_DIR" ;; esac
else
	OUT=$DEF_OUT
fi
mkdir -p "$IN/stage-in" "$OUT"
OUT=$(cd "$OUT" && pwd)
if [ "$VARIANT" = full ] && [ "$OUT" = "$IN" ]; then
	echo "VARIANT=full must not be built into build/ (those artifacts are the lean image)" >&2
	exit 2
fi
# work area inside the cache volume: the historical one for the default lean build
if [ "$OUT" = "$IN" ]; then
	TAG=""
elif [ "$OUT" = "$DEF_OUT" ]; then
	TAG="-$VARIANT"
else
	TAG="-$VARIANT-$(basename "$OUT" | tr -c 'A-Za-z0-9_.\n-' '_')"
fi

# root's authorized_keys = this Mac's PUBLIC keys
if [ "$OUT" = "$IN" ] || [ ! -s "$IN/stage-in/authorized_keys" ]; then
	cat "$HOME"/.ssh/*.pub > "$IN/stage-in/authorized_keys" 2> /dev/null || true
fi

docker build -q -t eightpod-builder -f "$R/image/Dockerfile.builder" "$R/image" > /dev/null
docker volume create eightpod-cache > /dev/null

if [ "${1:-}" = kexec ] || [ ! -x "$IN/kexec-static" ]; then
	docker run --rm -v "$R/image/container:/scripts:ro" -v "$IN:/out" debian:trixie /scripts/build-kexec.sh
	[ "${1:-}" = kexec ] && exit 0
fi

# install/ (the slot-b installer) goes into the full image when it exists
INSTALL_MOUNT=()
[ ! -d "$R/install" ] || INSTALL_MOUNT=(-v "$R/install:/install:ro")
docker run --rm --privileged -e COMP="${COMP:-}" -e VARIANT="$VARIANT" -e WORK_TAG="$TAG" \
	-v "$R/image:/image:ro" -v "$IN:/in:ro" -v "$OUT:/out" -v eightpod-cache:/cache \
	${INSTALL_MOUNT[@]+"${INSTALL_MOUNT[@]}"} \
	eightpod-builder /image/container/build-rootfs.sh

if [ "${1:-}" = test ]; then
	shift
	docker run --rm --privileged -e WORK_TAG="$TAG" -e QEMU_MEM="${QEMU_MEM:-}" \
		-v "$R/image:/image:ro" -v "$OUT:/out" -v eightpod-cache:/cache \
		eightpod-builder /image/container/qemu-test.sh "$@"
fi
