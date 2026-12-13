#!/bin/bash
# Runs inside the eightpod-builder container (privileged, arm64).
#   /image  (ro)  image/ directory of the project
#   /in     (ro)  build/ directory of the project: dtb/, modules/, debs/, stage-in/
#   /out          output directory (build/ for the default lean image, build-full/, ...)
#   /cache        named docker volume: cached base rootfs + work area
#   /install (ro) install/ directory of the project, if there is one (full variant: the
#                 installer and its helpers are put into the image)
# Environment:
#   VARIANT=lean|full   lean: the test image. full: the upgrade-drill image (apt sources,
#                       dkms + headers + linux-source + mt7663s-dkms + mt76-reorder-fix-dkms,
#                       image/rootfs-full/)
#   WORK_TAG            suffix of the work directory /cache/work<tag> (one per output dir)
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LC_ALL=C

IMG=/image OUT=/out CACHE=/cache
IN=/in
[ -d "$IN" ] || IN=$OUT
VARIANT=${VARIANT:-lean}
WORK=/cache/work${WORK_TAG:-}
case "$VARIANT" in lean | full) ;; *) echo "unknown VARIANT=$VARIANT" >&2; exit 2 ;; esac
SUITE=trixie
MIRROR=http://deb.debian.org/debian
COMPONENTS=main,non-free-firmware

PKGS="systemd systemd-sysv libpam-systemd udev dbus kmod openssh-server network-manager wpasupplicant
iproute2 iw wireless-regdb firmware-mediatek bluez kexec-tools device-tree-compiler
i2c-tools gpiod apt ca-certificates curl zstd xz-utils less vim-tiny systemd-timesyncd
python3-minimal nftables iptables rfkill procps iputils-ping netbase e2fsprogs
initramfs-tools linux-image-arm64"
# u-boot-menu is installed from a customize hook, after its config exists.

# full variant, on top of the above. All of it comes from trixie main at image build
# time, so headers and linux-source-6.12 are exactly the image kernel's version and
# trixie-security has a newer set to upgrade to. linux-headers pulls gcc-14; dkms pulls
# make, patch, dpkg-dev.
# More packages come from image/packages.d/*.list (see extra_packages below): they are
# installed on top of the cached base, so adding one does not rebuild the base.
PKGS_FULL="dkms linux-headers-arm64 linux-source-6.12 squashfs-tools"
DKMS_DEB=$(ls "$IN"/debs/mt7663s-dkms_*_all.deb 2> /dev/null | tail -n 1 || true)
# mt76.ko with the receive reorder fix (dkms/mt76-reorder-fix-dkms)
FIX_DEB=$(ls "$IN"/debs/mt76-reorder-fix-dkms_*_all.deb 2> /dev/null | tail -n 1 || true)

DPKGOPTS=(
	'path-exclude=/usr/share/man/*'
	'path-exclude=/usr/share/doc/*'
	'path-include=/usr/share/doc/*/copyright'
	'path-exclude=/usr/share/info/*'
	'path-exclude=/usr/share/locale/*'
	'path-include=/usr/share/locale/locale.alias'
	'path-exclude=/usr/share/lintian/*'
	'path-exclude=/usr/share/bug/*'
	'path-exclude=/usr/share/zsh/*'
	# firmware: keep only what the MT7663 (WiFi + BT) needs, plus the regulatory db
	'path-exclude=/usr/lib/firmware/*'
	'path-exclude=/lib/firmware/*'
	'path-include=/usr/lib/firmware/mediatek'
	'path-include=/usr/lib/firmware/mediatek/mt7663*'
	'path-include=/usr/lib/firmware/regulatory*'
	'path-include=/lib/firmware/mediatek'
	'path-include=/lib/firmware/mediatek/mt7663*'
	'path-include=/lib/firmware/regulatory*'
)

log() { echo ">>> $*"; }

mkdir -p "$CACHE" "$WORK" "$OUT"
log "variant $VARIANT, work directory $WORK"
# One cached base tar per variant: base-<key>.tar (lean) and base-full-<key>.tar.
# Building a new one only removes older ones of the same variant.
if [ "$VARIANT" = full ]; then
	[ -n "$DKMS_DEB" ] || { echo "VARIANT=full needs build/debs/mt7663s-dkms_*_all.deb (dkms/build-deb.sh)" >&2; exit 1; }
	[ -n "$FIX_DEB" ] || { echo "VARIANT=full needs build/debs/mt76-reorder-fix-dkms_*_all.deb (dkms/build-deb.sh)" >&2; exit 1; }
	INCLUDE="$PKGS $PKGS_FULL"
	KEY=$( (echo "$SUITE $MIRROR $COMPONENTS $INCLUDE u-boot-menu full v2 $(sha256sum < "$DKMS_DEB") $(sha256sum < "$FIX_DEB")"; printf '%s\n' "${DPKGOPTS[@]}") | sha256sum | cut -c1-16)
	BASEPFX=base-full-
else
	INCLUDE=$PKGS
	KEY=$( (echo "$SUITE $MIRROR $COMPONENTS $PKGS u-boot-menu v3"; printf '%s\n' "${DPKGOPTS[@]}") | sha256sum | cut -c1-16)
	BASEPFX=base-
fi
BASE="$CACHE/$BASEPFX$KEY.tar"

# ---------------------------------------------------------------- base rootfs
if [ ! -f "$BASE" ] || [ ! -s "$BASE" ]; then
	log "building base rootfs (cache key $KEY)"
	if [ "$VARIANT" = full ]; then
		find "$CACHE" -mindepth 1 -maxdepth 1 -name 'base-full-*' -exec rm -rf {} +
	else
		find "$CACHE" -mindepth 1 -maxdepth 1 -name 'base-*' ! -name 'base-full-*' -exec rm -rf {} +
	fi
	args=()
	for o in "${DPKGOPTS[@]}"; do args+=("--dpkgopt=$o"); done
	if [ "$VARIANT" = full ]; then
		# mt7663s-dkms: its postinst builds the module for the image kernel with DKMS
		# (PRE_BUILD takes the sources from /usr/src/linux-source-6.12.tar.xz)
		# mt76-reorder-fix-dkms: the same for mt76.ko with the receive reorder fix
		install -m 0644 "$DKMS_DEB" "$WORK/mt7663s-dkms.deb"
		install -m 0644 "$FIX_DEB" "$WORK/mt76-reorder-fix-dkms.deb"
		args+=(
			"--customize-hook=copy-in $WORK/mt7663s-dkms.deb $WORK/mt76-reorder-fix-dkms.deb /tmp"
			'--customize-hook=chroot "$1" apt-get install -y --no-install-recommends /tmp/mt7663s-dkms.deb /tmp/mt76-reorder-fix-dkms.deb'
			'--customize-hook=rm -f "$1/tmp/mt7663s-dkms.deb" "$1/tmp/mt76-reorder-fix-dkms.deb"'
			# "dkms status" can exit 1 with nothing wrong when a module replaces one of the kernel
			'--customize-hook=chroot "$1" dkms status || true'
		)
	fi
	# shellcheck disable=SC2086
	mmdebstrap --mode=root --variant=apt --architectures=arm64 \
		--components="$COMPONENTS" \
		--include="$(echo $INCLUDE | tr ' ' ',')" \
		--aptopt='APT::Install-Recommends "false"' \
		--aptopt='Acquire::Retries "3"' \
		--customize-hook='mkdir -p "$1/etc/default" && printf "U_BOOT_ROOT=\"root=PARTLABEL=rootfs_b\"\n" > "$1/etc/default/u-boot"' \
		--customize-hook='chroot "$1" apt-get install -y --no-install-recommends -o Dpkg::Options::=--force-confold u-boot-menu' \
		"${args[@]}" \
		--customize-hook='rm -f "$1"/boot/initrd.img-* "$1"/boot/extlinux/extlinux.conf' \
		"$SUITE" "$CACHE/$BASEPFX$KEY.partial.tar" "$MIRROR"
	mv "$CACHE/$BASEPFX$KEY.partial.tar" "$BASE"
else
	log "using cached base rootfs $BASE"
fi

# ---------------------------------------------------------------- customize
ROOT="$WORK/rootfs"
if [ -d "$ROOT" ]; then
	find "$ROOT" -xdev -depth -delete
fi
mkdir -p "$ROOT"
log "unpacking base rootfs"
tar -xf "$BASE" -C "$ROOT" --numeric-owner

# ---------------------------------------------------------------- extra packages
# image/packages.d/NAME.list      packages for the full variant (the one that gets installed)
# image/packages.d/NAME.all.list  packages for every variant
# One package per line, "#" starts a comment. They are installed with apt on top of the
# cached base, from the one suite the base was built from (its /etc/apt/sources.list), so
# the versions match the base. Downloaded .debs and the package lists are kept in the cache
# volume (/cache/apt-extra): a rebuild needs the network only for packages it has not seen.
extra_packages() {
	local f
	for f in "$IMG"/packages.d/*.list; do
		[ -f "$f" ] || continue
		case "$f" in
		*.all.list) ;;
		*) [ "$VARIANT" = full ] || continue ;;
		esac
		sed 's/#.*//' "$f"
	done | tr -s ' \t' '\n' | { grep -E '^[a-z0-9][a-z0-9.+:-]*$' || true; } | sort -u | tr '\n' ' '
}
EXTRA_PKGS=$(extra_packages)
if [ -n "$EXTRA_PKGS" ]; then
	log "extra packages (image/packages.d): $EXTRA_PKGS"
	mkdir -p "$CACHE/apt-extra/archives/partial" "$CACHE/apt-extra/lists/partial"
	extra_cleanup() {
		rm -f "$ROOT/usr/sbin/policy-rc.d"
		local m
		for m in "$ROOT/proc" "$ROOT/var/lib/apt/lists" "$ROOT/var/cache/apt/archives"; do
			mountpoint -q "$m" && umount "$m" || true
		done
	}
	trap extra_cleanup EXIT
	(
		# one build at a time in the shared download cache
		flock -w 1800 9 || { echo "could not lock $CACHE/apt-extra" >&2; exit 1; }
		mount --bind "$CACHE/apt-extra/archives" "$ROOT/var/cache/apt/archives"
		mount --bind "$CACHE/apt-extra/lists" "$ROOT/var/lib/apt/lists"
		mount -t proc proc "$ROOT/proc"
		printf '#!/bin/sh\nexit 101\n' > "$ROOT/usr/sbin/policy-rc.d"
		chmod 0755 "$ROOT/usr/sbin/policy-rc.d"
		cat /etc/resolv.conf > "$ROOT/etc/resolv.conf"
		apt_extra() { chroot "$ROOT" apt-get -y --no-install-recommends -o Acquire::Retries=3 -o Dpkg::Options::=--force-confold "$@"; }
		# shellcheck disable=SC2086
		if ! ls "$CACHE"/apt-extra/lists/*_Packages* > /dev/null 2>&1 || ! apt_extra install $EXTRA_PKGS > "$WORK/apt-extra.log" 2>&1; then
			chroot "$ROOT" apt-get -o Acquire::Retries=3 update > "$WORK/apt-extra.log" 2>&1 || { cat "$WORK/apt-extra.log" >&2; exit 1; }
			apt_extra install $EXTRA_PKGS >> "$WORK/apt-extra.log" 2>&1 || { cat "$WORK/apt-extra.log" >&2; exit 1; }
		fi
	) 9> "$CACHE/apt-extra/lock"
	extra_cleanup
	trap - EXIT
	grep -E '^(Setting up|The following NEW)' "$WORK/apt-extra.log" | sed 's/^/    /' || true
	for p in $EXTRA_PKGS; do
		chroot "$ROOT" dpkg-query -W -f '${Status}' "$p" 2> /dev/null | grep -q 'install ok installed' || { echo "extra package $p is not installed" >&2; exit 1; }
	done
fi

REL=$(ls "$ROOT/lib/modules" | head -n 1)
log "kernel release: $REL"

overlay() { # $1 = directory under /image whose files are copied over the root
	(cd "$IMG/$1" && find . -type f | sort) | while read -r f; do
		f=${f#./}
		mode=0644
		case "$f" in
		usr/local/sbin/* | usr/local/bin/*) mode=0755 ;;
		# hooks run by run-parts / initramfs-tools must be executable
		etc/kernel/*.d/* | etc/initramfs-tools/hooks/* | etc/initramfs-tools/scripts/*/* | etc/initramfs/post-update.d/*) mode=0755 ;;
		esac
		install -D -o root -g root -m "$mode" "$IMG/$1/$f" "$ROOT/$f"
	done
}
log "installing overlay files"
overlay rootfs
if [ "$VARIANT" = full ]; then
	log "installing overlay files of the full variant (image/rootfs-full)"
	overlay rootfs-full
	# one deb822 file with all three suites replaces the lean pair
	rm -f "$ROOT/etc/apt/sources.list.d/debian-updates-security.sources.disabled"
	# DKMS's own kernel hooks abort the kernel's postinst when a build fails; dkms-eight
	# (rootfs-full) makes the same call and lets the remaining hooks run. A deleted
	# conffile stays deleted when the dkms package is upgraded.
	rm -f "$ROOT/etc/kernel/postinst.d/dkms" "$ROOT/etc/kernel/header_postinst.d/dkms"
	install -d "$ROOT/var/lib/eight-boot" "$ROOT/var/log/eight-drill"
fi
gcc -O2 -static -o "$ROOT/usr/local/sbin/wdt-arm" "$IMG/src/wdt-arm.c"
strip "$ROOT/usr/local/sbin/wdt-arm"
install -m 0755 "$ROOT/usr/local/sbin/wdt-arm" "$OUT/wdt-arm"
gcc -O2 -static -o "$ROOT/usr/local/sbin/gpio-pulse" "$IMG/src/gpio-pulse.c"
strip "$ROOT/usr/local/sbin/gpio-pulse"
install -m 0755 "$ROOT/usr/local/sbin/gpio-pulse" "$OUT/gpio-pulse"
gcc -O2 -static -o "$ROOT/usr/local/sbin/mmio32" "$IMG/src/mmio32.c"
strip "$ROOT/usr/local/sbin/mmio32"
gcc -O2 -Wall -static -o "$ROOT/usr/local/sbin/uart-xon" "$IMG/src/uart-xon.c"
strip "$ROOT/usr/local/sbin/uart-xon"
# reset-surviving RAM log; only used when device/overlay-ramlog adds its service
gcc -O2 -static -o "$ROOT/usr/local/sbin/ramlog" "$IMG/src/ramlog.c"
strip "$ROOT/usr/local/sbin/ramlog"
install -D -m 0755 "$IMG/tools/mkcpio.py" "$ROOT/usr/local/bin/mkcpio.py"
if [ "$VARIANT" = full ] && [ -f /install/eight-install ]; then
	# the installer travels with the image it installs: /usr/local/sbin/eight-install and
	# everything else of install/ under /usr/local/lib/eight-install
	install -m 0755 /install/eight-install "$ROOT/usr/local/sbin/eight-install"
	install -d "$ROOT/usr/local/lib/eight-install"
	(cd /install && find . -type f ! -name eight-install ! -name '.*' | sort) | while read -r f; do
		f=${f#./}
		mode=0644
		[ ! -x "/install/$f" ] || mode=0755
		install -D -o root -g root -m "$mode" "/install/$f" "$ROOT/usr/local/lib/eight-install/$f"
	done
	log "installer: /usr/local/sbin/eight-install + $(find "$ROOT/usr/local/lib/eight-install" -type f | wc -l) file(s) in /usr/local/lib/eight-install"
fi
ln -sf /opt/tailscale/tailscale "$ROOT/usr/local/bin/tailscale"

# root ssh: key-only, keys = the Mac's public keys
install -d -m 0700 "$ROOT/root/.ssh"
if [ -s "$IN/stage-in/authorized_keys" ]; then
	install -m 0600 "$IN/stage-in/authorized_keys" "$ROOT/root/.ssh/authorized_keys"
	log "authorized_keys: $(wc -l < "$ROOT/root/.ssh/authorized_keys") key(s)"
else
	log "WARNING: no authorized_keys supplied (build/stage-in/authorized_keys)"
fi

# identity / first-boot
rm -f "$ROOT/etc/machine-id" "$ROOT/var/lib/dbus/machine-id"
tr -d - < /proc/sys/kernel/random/uuid > "$ROOT/etc/machine-id"
: > "$ROOT/etc/fstab.tmp" && rm -f "$ROOT/etc/fstab" "$ROOT/etc/fstab.tmp"
rm -f "$ROOT/etc/resolv.conf" && : > "$ROOT/etc/resolv.conf"
rm -f "$ROOT/etc/apt/sources.list"
# clock: never start earlier than the image build time (systemd-timesyncd reads this)
install -d "$ROOT/var/lib/systemd/timesync"
touch "$ROOT/var/lib/systemd/timesync/clock"
touch "$ROOT/usr/lib/clock-epoch"

# keep dpkg lean on later installs/upgrades too
if [ -f "$ROOT/etc/dpkg/dpkg.cfg.d/99mmdebstrap" ]; then
	mv "$ROOT/etc/dpkg/dpkg.cfg.d/99mmdebstrap" "$ROOT/etc/dpkg/dpkg.cfg.d/eight-lean"
fi

# predictable interface names off: wlan0 stays wlan0
install -d "$ROOT/etc/systemd/network"
ln -sf /dev/null "$ROOT/etc/systemd/network/99-default.link"
# no automatic GPT partition discovery / mounting of the eMMC
install -d "$ROOT/etc/systemd/system-generators"
ln -sf /dev/null "$ROOT/etc/systemd/system-generators/systemd-gpt-auto-generator"
ln -sf /dev/null "$ROOT/etc/systemd/system-generators/systemd-ssh-generator"

# kexec-tools must not turn "reboot" into a kexec of the running kernel
if [ -f "$ROOT/etc/default/kexec" ]; then
	sed -i 's/^LOAD_KEXEC=.*/LOAD_KEXEC=false/' "$ROOT/etc/default/kexec"
fi

sc() { chroot "$ROOT" systemctl "$@" 2>&1 | sed 's/^/    /' || true; }
log "enabling/masking units"
sc enable eight-stage.service eight-wdt-guard.service deadman.service net-health.service tailscaled.service eight-stage-post.service eight-sdio-fixup.service eight-uart-unhold.service
sc enable ssh.service NetworkManager.service systemd-timesyncd.service
[ "$VARIANT" != full ] || sc enable eight-boot-success.path eight-mt76-trial-proven.path
sc mask serial-getty@.service getty@.service console-getty.service \
	NetworkManager-wait-online.service systemd-networkd-wait-online.service \
	systemd-firstboot.service \
	e2scrub_all.timer e2scrub_reap.service fstrim.timer \
	kexec-load.service kexec.service systemd-pstore.service
# Automatic updates (unattended-upgrades): only the image that gets installed has them.
# Drop-ins on the two apt services keep them off while that image runs from RAM.
if [ "$VARIANT" = full ]; then
	sc enable apt-daily.timer apt-daily-upgrade.timer
else
	sc mask apt-daily.timer apt-daily-upgrade.timer
fi
sc set-default multi-user.target

# out-of-tree WiFi module
if [ "$VARIANT" = full ]; then
	# built by DKMS in the base rootfs (mt7663s-dkms postinst), not the prebuilt one
	MOD=$(ls "$ROOT/lib/modules/$REL/updates/dkms"/mt7663s.ko* 2> /dev/null | head -n 1 || true)
	[ -n "$MOD" ] || { echo "full variant: DKMS did not install mt7663s for $REL" >&2; chroot "$ROOT" dkms status >&2 || true; exit 1; }
	log "mt7663s built by DKMS: ${MOD#"$ROOT"} ($(chroot "$ROOT" dkms status | tr '\n' ';' || true))"
	# the core module with the receive reorder fix must be the one modprobe finds
	FIXMOD=$(ls "$ROOT/lib/modules/$REL/updates/dkms"/mt76.ko* 2> /dev/null | head -n 1 || true)
	[ -n "$FIXMOD" ] || { echo "full variant: DKMS did not install the rebuilt mt76 for $REL" >&2; chroot "$ROOT" dkms status >&2 || true; exit 1; }
	[ "$(chroot "$ROOT" modinfo -k "$REL" -F filename mt76)" = "${FIXMOD#"$ROOT"}" ] ||
		{ echo "full variant: modinfo does not find the rebuilt mt76 for $REL" >&2; exit 1; }
	log "mt76 rebuilt by DKMS: ${FIXMOD#"$ROOT"} ($(cat "$ROOT"/var/lib/dkms/mt76-reorder-fix/*/"$REL"/*/log/make.log 2> /dev/null | sed -n 's/^mt76-reorder-fix: fix //p' | head -n 1))"
	HAVE_MT7663S="yes (DKMS)"
else
	MOD=$(ls "$IN/modules/$REL"/mt7663s.ko* 2> /dev/null | head -n 1 || true)
	if [ -n "$MOD" ]; then
		install -D -m 0644 "$MOD" "$ROOT/lib/modules/$REL/updates/$(basename "$MOD")"
		log "installed $(basename "$MOD") into /lib/modules/$REL/updates"
		HAVE_MT7663S=yes
	else
		log "WARNING: build/modules/$REL/mt7663s.ko not found - image has NO WiFi driver for the MT7663"
		HAVE_MT7663S=no
	fi
fi
depmod -b "$ROOT" "$REL"
MT7663S_INFO="-"
if [ "$HAVE_MT7663S" != no ]; then
	# autoloads via its SDIO modalias; also load it explicitly at boot
	echo mt7663s > "$ROOT/etc/modules-load.d/eight-wifi.conf"
	MT7663S_INFO="aliases: $(grep ' mt7663s$' "$ROOT/lib/modules/$REL/modules.alias" | cut -d' ' -f2 | tr '\n' ' '); depends: $(modinfo -b "$ROOT" -k "$REL" -F depends mt7663s); vermagic: $(modinfo -b "$ROOT" -k "$REL" -F vermagic mt7663s); load chain: $(modprobe -d "$ROOT" -S "$REL" --show-depends mt7663s | sed 's#.*/##' | tr '\n' ' ')"
	log "mt7663s: $MT7663S_INFO"
fi

# device trees from the dts agent
HAVE_DTB=no
if ls "$IN"/dtb/*.dtb > /dev/null 2>&1; then
	install -d "$ROOT/boot/dtb"
	install -m 0644 "$IN"/dtb/*.dtb "$ROOT/boot/dtb/"
	HAVE_DTB="$(ls "$IN"/dtb/*.dtb | xargs -n1 basename | tr '\n' ' ')"
	log "installed DTBs: $HAVE_DTB"
else
	log "WARNING: no build/dtb/*.dtb yet"
fi

# full variant: Debian's own initrd for the image kernel, with the hooks and the eightram
# boot method of rootfs-full (/etc/initramfs-tools). The first boot of the image does not
# use it (it starts from the busybox /init below); eight-kexec-menu and the real install do.
INITRD_INFO="-"
if [ "$VARIANT" = full ]; then
	log "update-initramfs -c -k $REL"
	mount -t proc proc "$ROOT/proc"
	if ! chroot "$ROOT" update-initramfs -c -k "$REL" > "$WORK/update-initramfs.log" 2>&1; then
		umount "$ROOT/proc"
		cat "$WORK/update-initramfs.log" >&2
		exit 1
	fi
	chroot "$ROOT" lsinitramfs "/boot/initrd.img-$REL" > "$WORK/lsinitramfs.txt"
	umount "$ROOT/proc"
	sed 's/^/    /' "$WORK/update-initramfs.log"
	for want in 'scripts/eightram$' 'scripts/init-top/00-eight-wdt$' '/mtk_wdt\.ko' '/loop\.ko' '/squashfs\.ko' '/overlay\.ko' '/i6300esb\.ko' 'bin/cp$'; do
		grep -q "$want" "$WORK/lsinitramfs.txt" || { echo "initrd.img-$REL lacks $want" >&2; exit 1; }
	done
	INITRD_INFO="/boot/initrd.img-$REL, $(stat -c %s "$ROOT/boot/initrd.img-$REL") bytes, $(wc -l < "$WORK/lsinitramfs.txt") files; init-top order: $(chroot "$ROOT" sh -c "unmkinitramfs /boot/initrd.img-$REL /tmp/ir && cat /tmp/ir/scripts/init-top/ORDER /tmp/ir/main/scripts/init-top/ORDER 2> /dev/null; rm -rf /tmp/ir" | sed -n 's#^/scripts/init-top/\([^ ]*\) .*#\1#p' | tr '\n' ' ')"
	log "initrd: $INITRD_INFO"
fi

# u-boot-menu run (lean: informational, nothing boots from it in RAM;
# full: eight-kexec-menu boots its default entry)
UBOOT_OUT="(u-boot-update failed)"
if chroot "$ROOT" u-boot-update > "$WORK/u-boot-update.log" 2>&1; then
	UBOOT_OUT=$(cat "$ROOT/boot/extlinux/extlinux.conf")
else
	log "WARNING: u-boot-update failed:"
	sed 's/^/    /' "$WORK/u-boot-update.log"
fi
GUARD_OUT="-"
if [ "$VARIANT" = full ]; then
	# record the default kernel; nothing is armed and nothing is logged at build time
	GUARD_OUT=$(chroot "$ROOT" /usr/local/sbin/eight-menu-guard --no-arm 2>&1) || { echo "$GUARD_OUT" >&2; echo "eight-menu-guard failed on the image's own menu" >&2; exit 1; }
	UBOOT_OUT=$(cat "$ROOT/boot/extlinux/extlinux.conf")
	echo "$GUARD_OUT" | sed 's/^/    /'
	grep -q "^[[:space:]]*fdt /boot/dtb/mt8365-eight-pod.dtb" "$ROOT/boot/extlinux/extlinux.conf" || { echo "extlinux.conf has no fdt line" >&2; exit 1; }
	grep -q "^[[:space:]]*initrd /boot/initrd.img-$REL" "$ROOT/boot/extlinux/extlinux.conf" || { echo "extlinux.conf has no initrd line" >&2; exit 1; }
	# fw_setenv is in the image (libubootenv-tool), but nothing may be able to use it by
	# accident: no /etc/fw_env.config until eight-install writes one into the installed
	# system, and eight-fw-setenv only logs unless /etc/eight-installed exists.
	[ ! -e "$ROOT/etc/fw_env.config" ] || { echo "/etc/fw_env.config must not be in the image" >&2; exit 1; }
	[ ! -e "$ROOT/etc/eight-installed" ] || { echo "/etc/eight-installed must not be in the image" >&2; exit 1; }
	for t in mkimage fw_setenv fw_printenv fsck.vfat mkfs.ext4 dtc flock; do
		chroot "$ROOT" sh -c "command -v $t" > /dev/null || { echo "the full image lacks $t (image/packages.d)" >&2; exit 1; }
	done
fi

# trim
rm -rf "$ROOT"/var/lib/apt/lists/* "$ROOT"/var/cache/apt/*.bin "$ROOT"/var/cache/apt/archives/*.deb \
	"$ROOT"/var/log/*.log "$ROOT"/var/log/apt "$ROOT"/var/cache/debconf/*-old
[ "$VARIANT" = full ] || rm -rf "$ROOT"/boot/initrd.img-*
rm -rf "$ROOT"/run/eight-fw-setenv.log "$ROOT"/tmp/ir
find "$ROOT" -xdev -name __pycache__ -type d -prune -exec rm -rf {} + 2> /dev/null || true

log "rootfs size: $(du -sm --apparent-size "$ROOT" | cut -f1) MB apparent; modules $(du -sm "$ROOT/lib/modules" | cut -f1) MB; firmware $(du -sk "$ROOT/lib/firmware" | cut -f1) kB"

# ---------------------------------------------------------------- squashfs
SQ="$WORK/rootfs.squashfs"
mk() { # $1=out, rest = compressor options
	local out=$1
	shift
	mksquashfs "$ROOT" "$out" -noappend -no-progress -quiet -b 1M "$@" > /dev/null
}
COMP=${COMP:-}
[ -n "$COMP" ] || COMP=$(cat "$CACHE/comp-choice" 2> /dev/null || true)
# the compressor comparison is the lean build's business (its result is cached)
[ -n "$COMP" ] || [ "$VARIANT" != full ] || COMP=xz
if [ -z "$COMP" ]; then
	log "comparing squashfs compressors"
	mk "$WORK/sq.xz" -comp xz -Xdict-size 100%
	mk "$WORK/sq.zstd" -comp zstd -Xcompression-level 22
	X=$(stat -c %s "$WORK/sq.xz") Z=$(stat -c %s "$WORK/sq.zstd")
	log "  xz: $X bytes, zstd-22: $Z bytes"
	if [ "$X" -le "$Z" ]; then COMP=xz; mv "$WORK/sq.xz" "$SQ"; rm -f "$WORK/sq.zstd"; else COMP=zstd; mv "$WORK/sq.zstd" "$SQ"; rm -f "$WORK/sq.xz"; fi
	echo "$COMP" > "$CACHE/comp-choice"
	echo "xz=$X zstd22=$Z" > "$CACHE/comp-sizes"
else
	case "$COMP" in
	xz) mk "$SQ" -comp xz -Xdict-size 100% ;;
	zstd) mk "$SQ" -comp zstd -Xcompression-level 22 ;;
	*) echo "unknown COMP=$COMP" >&2; exit 1 ;;
	esac
fi
log "squashfs ($COMP): $(stat -c %s "$SQ") bytes"

# ---------------------------------------------------------------- initramfs
IR="$WORK/initramfs"
if [ -d "$IR" ]; then find "$IR" -xdev -depth -delete; fi
mkdir -p "$IR"/{bin,dev,proc,sys,run,tmp,mnt/ro,mnt/rw,newroot,lib/modules-early}
install -m 0755 "$(command -v busybox)" "$IR/bin/busybox"
for a in sh mount umount insmod rmmod lsmod mkdir rmdir mv cp rm cat echo sleep reboot switch_root \
	losetup ls ln dmesg grep sed cut tr head tail sync mknod uname free df ps kill true false find test \[ ; do
	ln -sf busybox "$IR/bin/$a"
done
install -m 0755 "$IMG/initramfs/init" "$IR/init"

early_mod() { # $1 = module name; copies it and its deps (decompressed) and prints basenames in load order
	modprobe -d "$ROOT" -S "$REL" --show-depends "$1" 2> /dev/null | while read -r kind path _; do
		[ "$kind" = insmod ] || continue
		b=$(basename "$path")
		b=${b%.xz}; b=${b%.zst}; b=${b%.gz}
		if [ ! -f "$IR/lib/modules-early/$b" ]; then
			case "$path" in
			*.xz) xz -dc "$path" > "$IR/lib/modules-early/$b" ;;
			*.zst) zstd -dc "$path" > "$IR/lib/modules-early/$b" ;;
			*.gz) gzip -dc "$path" > "$IR/lib/modules-early/$b" ;;
			*) cp "$path" "$IR/lib/modules-early/$b" ;;
			esac
		fi
		echo "$b"
	done
}
: > "$IR/lib/modules-early/order"
WDT_DEPS=$(early_mod mtk_wdt | tr '\n' ' ')
[ -f "$IR/lib/modules-early/mtk_wdt.ko" ] || { echo "mtk_wdt.ko missing from the kernel package" >&2; exit 1; }
for d in $WDT_DEPS; do [ "$d" = mtk_wdt.ko ] || echo "$d" >> "$IR/lib/modules-early/order.wdt"; done
if [ -s "$IR/lib/modules-early/order.wdt" ]; then
	echo "mtk_wdt has module dependencies: $(cat "$IR/lib/modules-early/order.wdt" | tr '\n' ' ') - /init must load them first" >&2
	exit 1
fi
rm -f "$IR/lib/modules-early/order.wdt"
for m in loop squashfs overlay; do
	for b in $(early_mod "$m"); do
		grep -qx "$b" "$IR/lib/modules-early/order" || echo "$b" >> "$IR/lib/modules-early/order"
	done
done
# test-only watchdog drivers for QEMU (never loaded on the device)
early_mod i6300esb > /dev/null
early_mod softdog > /dev/null
EARLY=$(ls "$IR/lib/modules-early" | grep -v '^order$' | tr '\n' ' ')
log "early modules: $EARLY (load order after mtk_wdt: $(tr '\n' ' ' < "$IR/lib/modules-early/order"))"

ln -f "$SQ" "$IR/rootfs.squashfs" 2> /dev/null || cp "$SQ" "$IR/rootfs.squashfs"
log "writing initrd-base.cpio (uncompressed newc)"
(cd "$IR" && { find . -mindepth 1 ! -name rootfs.squashfs | sort; echo ./rootfs.squashfs; } | cpio -o -H newc --quiet > "$OUT/initrd-base.cpio.tmp")
mv "$OUT/initrd-base.cpio.tmp" "$OUT/initrd-base.cpio"
rm -f "$IR/rootfs.squashfs"

# ---------------------------------------------------------------- kernel + manifest
install -m 0644 "$ROOT/boot/vmlinuz-$REL" "$OUT/vmlinuz"
KFILE=$(file -b "$OUT/vmlinuz")
case "$KFILE" in
*"ARM64 boot executable Image"*) ln -sf vmlinuz "$OUT/Image"; KNOTE="vmlinuz is already an uncompressed arm64 Image; build/Image is a symlink to it" ;;
*gzip*) gzip -dc "$OUT/vmlinuz" > "$OUT/Image"; KNOTE="vmlinuz is gzip-compressed; build/Image is the decompressed copy" ;;
*) KNOTE="UNRECOGNISED kernel image format" ;;
esac
install -m 0644 "$ROOT/boot/config-$REL" "$OUT/config-$REL"
install -d "$OUT/debian-dtb"
cp "$ROOT/usr/lib/linux-image-$REL/mediatek/mt8365-evk.dtb" "$OUT/debian-dtb/" 2> /dev/null || true
if [ "$IN" != "$OUT" ]; then
	# a self-contained output directory: what the device scripts send along with the image
	[ ! -f "$IN/kexec-static" ] || install -m 0755 "$IN/kexec-static" "$OUT/kexec-static"
	if ls "$IN"/dtb/*.dtb > /dev/null 2>&1; then
		install -d "$OUT/dtb"
		install -m 0644 "$IN"/dtb/*.dtb "$OUT/dtb/"
	fi
fi

KVER=$(chroot "$ROOT" dpkg-query -W -f '${Version}' "linux-image-$REL")
CMDLINE="console=ttyS0,921600n8 panic=10 net.ifnames=0 systemd.gpt_auto=0 watchdog.open_timeout=120 iomem=relaxed"
sz() { stat -c %s "$1"; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
{
	echo "Eight Pod Debian RAM image - manifest$([ "$VARIANT" = lean ] || echo " ($VARIANT variant)")"
	echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo
	echo "kernel package: linux-image-$REL $KVER (Debian $SUITE, main only)"
	echo "kernel release: $REL"
	echo "kernel file:    $KFILE"
	echo "                $KNOTE"
	echo
	echo "files (bytes, sha256):"
	for f in vmlinuz initrd-base.cpio kexec-static wdt-arm gpio-pulse; do
		[ -f "$OUT/$f" ] && printf '  %-18s %10d  %s\n' "$f" "$(sz "$OUT/$f")" "$(sha "$OUT/$f")"
	done
	printf '  %-18s %10d  (inside initrd-base.cpio, %s)\n' rootfs.squashfs "$(sz "$SQ")" "$COMP"
	[ -f "$CACHE/comp-sizes" ] && echo "  squashfs compressor comparison: $(cat "$CACHE/comp-sizes") -> $COMP"
	echo "  kexec payload (vmlinuz + initrd-base.cpio): $(( ($(sz "$OUT/vmlinuz") + $(sz "$OUT/initrd-base.cpio")) / 1048576 )) MiB, plus the staged cpio.gz"
	echo
	echo "initramfs early modules (plain .ko, insmod by /init):"
	echo "  first: mtk_wdt.ko"
	echo "  then:  $(tr '\n' ' ' < "$IR/lib/modules-early/order")"
	echo "  test-only (eight.testwdt=): i6300esb.ko softdog.ko"
	echo
	echo "mt7663s.ko installed: $HAVE_MT7663S"
	echo "  $MT7663S_INFO"
	echo "DTBs in /boot/dtb:    $HAVE_DTB"
	echo
	echo "recommended kernel command line:"
	echo "  $CMDLINE"
	echo "  (watchdog.open_timeout: WATCHDOG_CORE is built in, so this is a core parameter. It only"
	echo "   matters if the watchdog is already running on arrival: the kernel then stops petting it"
	echo "   120 s after mtk_wdt loads unless systemd has opened /dev/watchdog0.)"
	echo
	echo "recommended kexec (on the stock OS, from a tmpfs):"
	echo "  cat initrd-base.cpio stage.cpio.gz > initrd.img"
	echo "  ./kexec-static --kexec-syscall -l vmlinuz --initrd=initrd.img --dtb=<board>.dtb --command-line=\"$CMDLINE\""
	echo "  (--kexec-syscall, short -c, is REQUIRED: kexec-tools 2.0.29 otherwise tries kexec_file_load"
	echo "   first, the stock 5.15 kernel has CONFIG_KEXEC_FILE=y, and on arm64 that path ignores --dtb"
	echo "   and hands the new kernel the RUNNING device tree.)"
	echo "  sync; ./kexec-static -e"
	echo
	echo "stage cpio (gzip ok), everything below eight-stage/ is optional:"
	sed -n 's/^#   /  /p' "$IMG/rootfs/usr/local/sbin/eight-stage"
	echo "  build with: python3 mkcpio.py <dir> eight-stage | gzip -1 > stage.cpio.gz"
	echo
	echo "u-boot-update output (/boot/extlinux/extlinux.conf, informational):"
	echo "$UBOOT_OUT" | sed 's/^/  /'
	echo
	if [ "$VARIANT" = full ]; then
		echo "full variant (upgrade drill):"
		echo "  apt sources: trixie, trixie-updates, trixie-security (main non-free-firmware), nothing pinned"
		echo "  added packages: $PKGS_FULL $(basename "$DKMS_DEB") $(basename "$FIX_DEB")"
		echo "  dkms status: $(chroot "$ROOT" dkms status | tr '\n' ';' || true)"
		echo "  Debian initrd: $INITRD_INFO"
		echo "  $(echo "$GUARD_OUT" | tail -n 1)"
		echo "  extra packages (image/packages.d): $EXTRA_PKGS"
		echo "  U-Boot environment: in this RAM image eight-fw-setenv only logs (/run/eight-fw-setenv.log) and"
		echo "    there is no /etc/fw_env.config; eight-install writes one into the installed system, where"
		echo "    eight-fw-setenv writes boot_b_success / retry_boot_b / current_slot for real"
		echo "  install to slot b: eight-install --dry-run, then eight-install (see its --help)"
		echo "  on the device, after the image is up (each command reports PASS/FAIL, long steps run detached):"
		echo "    eight-hold 180                    # keep the dead-man timer away for the drill"
		echo "    eight-upgrade-drill status"
		echo "    eight-upgrade-drill upgrade       # apt-get update && dist-upgrade; DKMS, initrd, boot menu"
		echo "    eight-upgrade-drill kexec -n      # rehearsal: build + kexec -l, memory peak, no hand-over"
		echo "    eight-upgrade-drill kexec         # boot the menu's default entry in RAM (boot=eightram)"
		echo "    eight-upgrade-drill status        # after reconnecting: running kernel = menu default"
		echo "  DKMS failure drill (any time before the kexec):"
		echo "    eight-upgrade-drill break-dkms    # newest kernel loses mt7663s -> demoted in the menu"
		echo "    eight-upgrade-drill unbreak-dkms  # module rebuilt -> default again"
		echo
	fi
	echo "installed packages: $(chroot "$ROOT" dpkg-query -W -f '${Package}\n' | wc -l)"
} > "$OUT/manifest.txt"
chroot "$ROOT" dpkg-query -W -f '${Package} ${Version}\n' > "$OUT/packages.txt"
cat "$OUT/manifest.txt"
