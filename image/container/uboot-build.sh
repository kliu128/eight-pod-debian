#!/bin/sh
# Build upstream U-Boot v2022.04 for QEMU's "virt" machine (qemu_arm64_defconfig plus
# uboot/qemu-hub.config), for "image/install-test.sh uboot". Runs in a debian:bookworm container (its
# gcc 12 builds this U-Boot release as is); started by image/install-test.sh uboot-build.
# Output: /cache/uboot-2022.04/u-boot.bin (kept in the docker volume; rebuilt only when
# the configuration fragment or the default environment change).
set -eu
V=2022.04
D=/cache/uboot-$V
SRC=/image/container/uboot
# the release tarball; the first source that answers is used
URLS="https://github.com/u-boot/u-boot/archive/refs/tags/v$V.tar.gz https://source.denx.de/u-boot/u-boot/-/archive/v$V/u-boot-v$V.tar.gz https://ftp.denx.de/pub/u-boot/u-boot-$V.tar.bz2"
KEY=$(cat "$SRC/qemu-hub.config" "$SRC/hub-default-env.txt" "$0" | sha256sum | cut -c1-16)
mkdir -p "$D"
if [ -s "$D/u-boot.bin" ] && [ "$(cat "$D/key" 2> /dev/null)" = "$KEY" ]; then
	echo ">>> $D/u-boot.bin is up to date ($(stat -c %s "$D/u-boot.bin") bytes)"
	exit 0
fi
echo ">>> build tools"
export DEBIAN_FRONTEND=noninteractive
apt-get -q update > /tmp/apt.log 2>&1 || { tail -n 5 /tmp/apt.log; exit 1; }
apt-get -q -y --no-install-recommends install build-essential bison flex bc libssl-dev xxd \
	python3 python3-dev python3-setuptools swig ca-certificates curl bzip2 gzip >> /tmp/apt.log 2>&1 || { tail -n 20 /tmp/apt.log; exit 1; }
if [ ! -s "$D/u-boot-$V.tar" ]; then
	for u in $URLS; do
		echo ">>> $u"
		if curl -fsSL --connect-timeout 20 --retry 2 -o "$D/u-boot.part" "$u"; then
			echo "$u" > "$D/source-url"
			mv "$D/u-boot.part" "$D/u-boot-$V.tar"
			break
		fi
	done
	[ -s "$D/u-boot-$V.tar" ] || { echo "could not download the U-Boot $V source"; exit 1; }
fi
echo ">>> source: $(cat "$D/source-url"), sha256 $(sha256sum "$D/u-boot-$V.tar" | cut -d' ' -f1)"
B=/tmp/u-boot-src
mkdir -p "$B"
# (gzip or bzip2, top directory u-boot-<something>)
tar -xf "$D/u-boot-$V.tar" -C "$B" --strip-components=1
grep -q "^VERSION = ${V%%.*}\$" "$B/Makefile" && grep -q "^PATCHLEVEL = ${V#*.}\$" "$B/Makefile" || { echo "this is not U-Boot $V: $(sed -n '3,4p' "$B/Makefile" | tr '\n' ' ')"; exit 1; }
cd "$B"
cp "$SRC/hub-default-env.txt" hub-default-env.txt
make -s qemu_arm64_defconfig
cat "$SRC/qemu-hub.config" >> .config
make -s olddefconfig
# options this release keeps outside Kconfig
EXTRA=
grep -q '^config SYS_MMC_ENV_PART' env/Kconfig || EXTRA="$EXTRA -DCONFIG_SYS_MMC_ENV_PART=0"
grep -q '^config SYS_MMC_ENV_DEV' env/Kconfig || EXTRA="$EXTRA -DCONFIG_SYS_MMC_ENV_DEV=0"
# Two changes that make this U-Boot behave like the hub's where the test set-up or the
# release differ:
# 1. PCI is set up before the environment is read: the test's disk is behind a PCI SD
#    controller, the hub's eMMC needs no bus scan. (Not a Kconfig option in this release.)
grep -q 'defined(CONFIG_PCI_INIT_R) && defined(CONFIG_SYS_EARLY_PCI_INIT)' common/board_r.c || { echo "common/board_r.c: no early PCI initialisation to switch on"; exit 1; }
EXTRA="$EXTRA -DCONFIG_SYS_EARLY_PCI_INIT"
# 2. sysboot, label with a "kernel" line only: this release then passes U-Boot's own
#    device tree to bootm ("bootm <fit> - <fdtcontroladdr>"), which drops the ramdisk and
#    the device tree of the FIT. The hub's U-Boot runs "bootm <fit>" (proven on the hub:
#    ramdisk and device tree come from the FIT), like releases before 2022.01 did.
[ "$(grep -c 'bootm_argv\[3\] = env_get("fdtcontroladdr");' boot/pxe_utils.c)" = 1 ] || { echo "boot/pxe_utils.c: expected exactly one fdtcontroladdr fallback"; exit 1; }
sed -i 's|bootm_argv\[3\] = env_get("fdtcontroladdr");|bootm_argv[3] = NULL; /* eight test: as the hub U-Boot */|' boot/pxe_utils.c
echo ">>> source changes: -DCONFIG_SYS_EARLY_PCI_INIT; boot/pxe_utils.c: $(grep -c 'eight test: as the hub U-Boot' boot/pxe_utils.c) line (no fdtcontroladdr fallback in sysboot)"
echo ">>> configuration (asked for / got)"
grep -v '^#' "$SRC/qemu-hub.config" | grep . | while IFS='=' read -r k v; do
	printf '    %s=%s / %s\n' "$k" "$v" "$(grep "^$k=" .config | cut -d= -f2- || true)"
done
echo "    extra compiler flags:${EXTRA:- none}"
echo "    CONFIG_SYS_BOOTM_LEN: $(grep -rhs 'define CONFIG_SYS_BOOTM_LEN' include/configs/qemu-arm.h include/config_fallbacks.h common/bootm.c boot/bootm.c | tr -s ' \t' ' ' | tr '\n' ';') $(grep '^CONFIG_SYS_BOOTM_LEN' .config || true)"
echo "    CONFIG_SYS_CBSIZE: $(grep -rhs 'define CONFIG_SYS_CBSIZE' include/configs/qemu-arm.h include/config_fallbacks.h | tr -s ' \t' ' ' | tr '\n' ';') $(grep '^CONFIG_SYS_CBSIZE' .config || true)"
echo "    environment defaults of this board that are NOT in the hub's (dropped by the default-env file): $(grep -c 'fdt_addr=' include/configs/qemu-arm.h) x fdt_addr= in qemu-arm.h"
echo ">>> make ($(nproc) jobs)"
if ! make -s -j"$(nproc)" KCFLAGS="$EXTRA" u-boot.bin > /tmp/make.log 2>&1; then
	tail -n 40 /tmp/make.log
	exit 1
fi
grep -i 'warning' /tmp/make.log | head -n 5 || true
strings u-boot.bin | grep -m1 'U-Boot 20' || true
install -m 0644 u-boot.bin "$D/u-boot.bin"
install -m 0644 .config "$D/config"
echo "$KEY" > "$D/key"
echo ">>> $D/u-boot.bin: $(stat -c %s "$D/u-boot.bin") bytes"
