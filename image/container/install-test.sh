#!/bin/bash
# Offline test of the slot-b install (runs inside the eightpod-builder container, privileged;
# started by image/install-test.sh). Nothing here goes near the device.
#
#   install-test.sh disk      a 16 GiB sparse disk image with the hub's partition table (same
#                             numbers, labels, start sectors, sizes up to rootfs_b) and
#                             stand-ins for what the hub holds: vendor kernel FIT on boot_a
#                             and boot_b, a vendor root with the WiFi calibration file,
#                             persist. A copy of the hub's U-Boot environment (4 KiB) sits
#                             in the unused sectors before the first partition: QEMU has no
#                             eMMC boot areas a test could use (see ENVOFF below).
#   install-test.sh install   "RAM system" = chroot into the image's own squashfs + overlay,
#                             with what eight-stage would have imported; everything locked
#                             read-only like the RAM run does; then eight-install: refusals,
#                             --dry-run, the real install, and checks of the result
#   install-test.sh boot      QEMU: kernel + initrd unpacked from the FIT image on boot_b
#                             (what a kexec rehearsal loads), root=PARTLABEL=rootfs_b on an
#                             emulated SD card (mmcblk0), to multi-user; report from inside
#   install-test.sh upgrade   chroot into the installed root, boot_b mounted as fstab says:
#                             apt dist-upgrade to the newer kernel in trixie-security (two
#                             kernels on the 166 MiB FAT), eight-fw-setenv against a copy of the
#                             hub's real environment, no-space / corruption / purge cases
#   install-test.sh uboot [case ...]
#                             QEMU: upstream U-Boot 2022.04 (uboot-build.sh) as the firmware,
#                             its stored environment = the bytes of the hub's own, so the
#                             hub's bootcmd, slot scripts and addresses run as they are.
#                             Cases (default: all that apply):
#                               slot-a          the environment as the hub has it today
#                               exhausted       slot b with no retries left -> slot a
#                               bad-env         environment with a bad CRC -> defaults -> slot a
#                               corrupt-fit     Debian FIT with a flipped byte -> stock-fallback
#                               no-conf         no extlinux.conf on boot_b -> U-Boot prompt
#                               trial-fallback  slot b, 1 retry: Debian boots from the FIT, does
#                                               not prove itself, reboots -> slot a
#                               healthy         slot b: Debian boots, gives the retries back
#                                               (eight-fw-setenv), reboots, twice
#                               upgraded        after "upgrade": the new kernel's FIT boots
#   install-test.sh purge     (after upgrade) removing the old kernel removes its FIT
#   install-test.sh all       disk install boot uboot upgrade "uboot upgraded" purge
#   install-test.sh clean     delete the scratch directory
#
#   /out      the full build under test (logs: /out/install-test/)
#   /cache    scratch: /cache/install<WORK_TAG>
#   /install  install/ of the project;  /envtest  build/envtest (copy of the hub's boot1)
set -euo pipefail
OUT=/out IMG=/image
TAG=${WORK_TAG:--full}
WORK=/cache/work$TAG
D=/cache/install$TAG
L=$OUT/install-test
DISK=$D/disk.img
R=$D/ram
MEM=${QEMU_MEM:-1024}
# its=off: see qemu-test.sh. 1024 MB: U-Boot then sits just below 0x80000000, as on the hub.
# acpi=off: with ACPI on, the machine has no pl061 GPIO block once a firmware (-bios) is
# loaded, but has one without: the device tree dumped for the FIT images (virt_dtb) would
# name a device the U-Boot runs do not have (the kernel dies reading its ID).
MACH="-M virt,gic-version=3,its=off,acpi=off -cpu cortex-a53 -smp 2 -m $MEM"
# The disk: an SD card behind an SDHCI controller = mmcblk0 in Linux, "mmc 0" in U-Boot.
# QEMU's eMMC model (the one with boot areas) cannot be put on a command line, so the
# U-Boot environment, which the hub keeps at the start of mmcblk0boot1, is kept here at
# ENVOFF of the card itself: sector 128, in the unused space between the partition table
# and the first partition (sector 1024). Same 4 KiB, same format, same bytes.
DISK_BYTES=$((16 * 1024 * 1048576))
ENVOFF=65536
QDISK="-device sdhci-pci -drive if=none,id=mmc0,format=raw,file=$DISK -device sd-card,drive=mmc0"
TEST_APPEND="eight.testwdt=i6300esb systemd.show_status=1 eight.testpoweroff"
mkdir -p "$D" "$L"

log() { echo ">>> $*"; }
RESULTS=()
ok() { RESULTS+=("PASS  $*"); echo "    PASS  $*"; }
bad() { RESULTS+=("FAIL  $*"); echo "    FAIL  $*"; }
expect() { # $1 = what; rest = command that must succeed
	local what=$1
	shift
	if "$@" > /dev/null 2>&1; then ok "$what"; else bad "$what"; fi
}
summary() {
	echo
	log "summary ($1)"
	printf '%s\n' "${RESULTS[@]}" | tee "$L/$1.result"
	if printf '%s\n' "${RESULTS[@]}" | grep -q '^FAIL'; then return 1; fi
}

# ---------------------------------------------------------------- loop devices, mounts
loopnode() { # privileged containers have a static /dev: make the node losetup will pick
	local n
	n=$(losetup -f)
	[ -b "$n" ] || mknod "$n" b 7 "${n#/dev/loop}"
}
LOOP=
attach() { # the disk image, with partition nodes
	[ -z "$LOOP" ] || return 0
	loopnode
	LOOP=$(losetup -f --show -P "$DISK")
	local p n
	sleep 1
	# (the kernel keeps a loop device's read-only flag across detach and attach)
	blockdev --setrw "$LOOP"
	for p in /sys/block/"${LOOP#/dev/}"/"${LOOP#/dev/}"p*; do
		n=/dev/$(basename "$p")
		[ -b "$n" ] && [ "$(stat -c '%t:%T' "$n")" = "$(awk -F: '{ printf "%x:%x", $1, $2 }' "$p/dev")" ] || {
			[ ! -e "$n" ] || unlink "$n"
			# shellcheck disable=SC2046
			mknod "$n" b $(tr ':' ' ' < "$p/dev")
		}
		blockdev --setrw "$n"
	done
}
detach() {
	[ -n "$LOOP" ] || return 0
	sync
	local n
	# leave no read-only flag behind on a loop device another test may get next
	for n in "$LOOP"p*; do
		[ -b "$n" ] || continue
		blockdev --setrw "$n" 2> /dev/null || true
		unlink "$n"
	done
	blockdev --setrw "$LOOP" 2> /dev/null || true
	losetup -d "$LOOP" 2> /dev/null || true
	LOOP=
}
SQLOOP=
mount_lower() { # the image's own root file system, read-only
	mkdir -p "$D/lower"
	mountpoint -q "$D/lower" && return 0
	local sq=$WORK/rootfs.squashfs want
	want=$(awk '$1 == "rootfs.squashfs" { print $2 }' "$OUT/manifest.txt")
	if [ ! -f "$sq" ] || [ "$(stat -c %s "$sq")" != "$want" ]; then
		sq=$D/rootfs.squashfs
		if [ ! -f "$sq" ] || [ "$(stat -c %s "$sq")" != "$want" ]; then (cd "$D" && cpio -i --quiet -u rootfs.squashfs < "$OUT/initrd-base.cpio"); fi
	fi
	loopnode
	SQLOOP=$(losetup -f --show -r "$sq")
	mount -t squashfs -o ro "$SQLOOP" "$D/lower"
	log "lower layer: $sq on $SQLOOP ($(stat -c %s "$sq") bytes)"
}
kernfs() { # $1 = root: what a chroot needs
	mountpoint -q "$1/proc" || mount -t proc proc "$1/proc"
	mountpoint -q "$1/sys" || mount -t sysfs -o ro sysfs "$1/sys"
	mountpoint -q "$1/dev" || mount --rbind /dev "$1/dev"
	mountpoint -q "$1/run" || mount -t tmpfs -o mode=0755 tmpfs "$1/run"
	mountpoint -q "$1/tmp" || mount -t tmpfs tmpfs "$1/tmp"
}
enter_ram() { # the "RAM system": lower + overlay, as the hub's RAM boot has it
	mount_lower
	mkdir -p "$D/ram-upper" "$D/ram-work" "$R"
	mountpoint -q "$R" || mount -t overlay overlay -o "lowerdir=$D/lower,upperdir=$D/ram-upper,workdir=$D/ram-work" "$R"
	kernfs "$R"
}
leave() {
	local m
	for m in "$D/t/boot/uboot" "$D/t" "$R" "$D/m"; do
		mountpoint -q "$m" 2> /dev/null || continue
		umount -R "$m" 2> /dev/null || umount -Rl "$m" 2> /dev/null || true
	done
	if mountpoint -q "$D/lower" 2> /dev/null; then umount "$D/lower" 2> /dev/null || umount -l "$D/lower" || true; fi
	[ -z "$SQLOOP" ] || losetup -d "$SQLOOP" 2> /dev/null || true
	detach
}
trap leave EXIT
inr() { # run a command in the RAM system
	chroot "$R" /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		HOME=/root TERM=dumb LC_ALL=C DEBIAN_FRONTEND=noninteractive "$@"
}
REL=$(sed -n 's/^kernel release: //p' "$OUT/manifest.txt" | head -n 1)

# ---------------------------------------------------------------- disk
virt_dtb() { # the device tree of the QEMU machine every test here boots
	[ -s "$D/virt.dtb" ] && return 0
	# shellcheck disable=SC2086
	qemu-system-aarch64 $MACH -nic none -device i6300esb -device sdhci-pci -machine dumpdtb="$D/virt.dtb" -display none > "$D/dumpdtb.log" 2>&1 || true
	[ -s "$D/virt.dtb" ] || { cat "$D/dumpdtb.log" >&2; exit 1; }
}
phase_disk() {
	RESULTS=()
	leave
	rm -f "$DISK"
	virt_dtb
	log "disk image: 16 GiB sparse (QEMU wants a power of two), the hub's partition table"
	python3 - "$DISK" "$DISK_BYTES" 0 << 'PY'
import struct, sys, uuid, zlib
path = sys.argv[1]
TOTAL, SKIP = int(sys.argv[2]), int(sys.argv[3])
SECTORS = (TOTAL - SKIP) // 512
parts = [("bootloaders", 1024, 8192), ("recovery", 12288, 340786), ("firmware", 356352, 755080),
         ("boot_a", 1114112, 340786), ("rootfs_a", 1454904, 12582912), ("boot_b", 14041088, 340786),
         ("rootfs_b", 14381880, 12582912), ("persist", 26964792, 2097152)]
LINUX = uuid.UUID("0fc63daf-8483-4772-8e79-3d69d8477de4").bytes_le
ent = b""
for name, start, size in parts:
    ent += LINUX + uuid.uuid4().bytes_le + struct.pack("<QQQ", start, start + size - 1, 0) + name.encode("utf-16le").ljust(72, b"\0")
ent = ent.ljust(128 * 128, b"\0")
ecrc = zlib.crc32(ent)
guid = uuid.uuid4().bytes_le
def header(cur, backup, entlba):
    h = struct.pack("<8sIIIIQQQQ16sQIII", b"EFI PART", 0x10000, 92, 0, 0, cur, backup, 34, SECTORS - 34, guid, entlba, 128, 128, ecrc)
    h = h[:16] + struct.pack("<I", zlib.crc32(h)) + h[20:]
    return h.ljust(512, b"\0")
mbr = bytearray(512)
mbr[446:462] = struct.pack("<BBBBBBBBII", 0, 0, 2, 0, 0xEE, 0xFF, 0xFF, 0xFF, 1, min(SECTORS - 1, 0xFFFFFFFF))
mbr[510:512] = b"\x55\xaa"
with open(path, "wb") as f:
    f.truncate(TOTAL)
    f.seek(SKIP)
    f.write(mbr); f.write(header(1, SECTORS - 1, 2)); f.write(ent)
    f.seek(SKIP + (SECTORS - 33) * 512); f.write(ent); f.write(header(SECTORS - 1, 1, SECTORS - 33))
PY
	# the U-Boot environment
	if [ -s /envtest/boot1.img ]; then
		dd if=/envtest/boot1.img of="$DISK" bs=4096 count=1 seek=$((ENVOFF / 4096)) conv=notrunc status=none
		log "U-Boot environment at offset $ENVOFF: the first 4 KiB of the hub's own mmcblk0boot1 (build/envtest/boot1.img)"
	else
		python3 - "$DISK" "$ENVOFF" "$IMG/container/uboot/hub-default-env.txt" << 'PY'
import struct, sys, zlib
env = b"".join(l.rstrip(b"\n") + b"\0" for l in open(sys.argv[3], "rb") if b"=" in l)
env = env.replace(b"retry_boot_a=5", b"retry_boot_a=4").replace(b"retry_boot_b=5", b"retry_boot_b=4")
data = (env + b"\0").ljust(0x1000 - 4, b"\0")
with open(sys.argv[1], "r+b") as f:
    f.seek(int(sys.argv[2])); f.write(struct.pack("<I", zlib.crc32(data)) + data)
PY
		log "U-Boot environment at offset $ENVOFF: made from image/container/uboot/hub-default-env.txt (no build/envtest/boot1.img)"
	fi
	enter_ram
	attach
	local n
	for n in 1 2 3 4 5 6 7 8; do echo "    ${LOOP}p$n $(sed -n 's/^PARTNAME=//p' "/sys/class/block/${LOOP#/dev/}p$n/uevent") start=$(cat "/sys/class/block/${LOOP#/dev/}p$n/start") sectors=$(cat "/sys/class/block/${LOOP#/dev/}p$n/size")"; done

	# stand-in for the vendor kernel: a FIT like the vendor's (gzip kernel at 0x64000000, fdt at
	# 0x44000000, sha256), plus a tiny ramdisk that says which slot's root it was told to use
	local S=$D/standin
	rm -rf "$S"
	mkdir -p "$S"/{bin,proc,sys,dev} "$R/run/itest"
	install -m 0755 "$(command -v busybox)" "$S/bin/busybox"
	for a in sh mount cat echo sleep poweroff uname; do ln -sf busybox "$S/bin/$a"; done
	cat > "$S/init" << 'EOS'
#!/bin/sh
export PATH=/bin
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t devtmpfs devtmpfs /dev
echo "STOCK-STANDIN: vendor kernel stand-in $(uname -r) cmdline=[$(cat /proc/cmdline)]"
sleep 1
poweroff -f
EOS
	chmod +x "$S/init"
	python3 "$IMG/tools/mkcpio.py" "$S" | gzip -9 > "$R/run/itest/standin.cpio.gz"
	gzip -9 -n -c "$OUT/vmlinuz" > "$R/run/itest/Image.gz"
	cp "$D/virt.dtb" "$R/run/itest/virt.dtb"
	cat > "$R/run/itest/stock.its" << 'ITS'
/dts-v1/;
/ {
	description = "Kernel fitImage stand-in for the vendor OS";
	#address-cells = <1>;
	images {
		kernel-1 {
			description = "Linux kernel";
			data = /incbin/("/run/itest/Image.gz");
			type = "kernel"; arch = "arm64"; os = "linux"; compression = "gzip";
			load = <0x64000000>; entry = <0x64000000>;
			hash-1 { algo = "sha256"; };
		};
		ramdisk-1 {
			description = "stand-in initramfs";
			data = /incbin/("/run/itest/standin.cpio.gz");
			type = "ramdisk"; arch = "arm64"; os = "linux"; compression = "none";
			hash-1 { algo = "sha256"; };
		};
		fdt-test.dtb {
			description = "Flattened Device Tree blob";
			data = /incbin/("/run/itest/virt.dtb");
			type = "flat_dt"; arch = "arm64"; compression = "none";
			load = <0x44000000>;
			hash-1 { algo = "sha256"; };
		};
	};
	configurations {
		default = "conf-test.dtb";
		conf-test.dtb {
			description = "1 Linux kernel, FDT blob";
			kernel = "kernel-1"; ramdisk = "ramdisk-1"; fdt = "fdt-test.dtb";
			hash-1 { algo = "sha256"; };
		};
	};
};
ITS
	inr mkimage -f /run/itest/stock.its /run/itest/fitImage > "$L/disk-mkimage.log" 2>&1 || { cat "$L/disk-mkimage.log"; exit 1; }
	cp "$R/run/itest/fitImage" "$D/stock-fitImage"

	log "file systems (boot_a / boot_b: FAT16 with the hub's geometry)"
	head -c $((4 * 1048576)) /dev/urandom > "${LOOP}p1"
	head -c 1048576 /dev/urandom > "${LOOP}p2"
	head -c 1048576 /dev/urandom > "${LOOP}p3"
	mkdir -p "$D/m"
	for n in 4 6; do
		inr mkfs.vfat -F 16 -s 8 -R 8 -r 512 -n "$([ $n = 4 ] && echo boot_a || echo boot_b)" "${LOOP}p$n" > /dev/null
		mount -t vfat "${LOOP}p$n" "$D/m"
		mkdir -p "$D/m/extlinux"
		printf 'default Yocto\nlabel Yocto\n   kernel /fitImage\n' > "$D/m/extlinux/extlinux.conf"
		cp "$D/stock-fitImage" "$D/m/fitImage"
		if [ $n = 6 ]; then
			# boot_b as the hub's is today, after the boot tests through its U-Boot: a test
			# FIT, a verified copy of boot_a's kernel, slot b's own (older) vendor kernel,
			# the test menu and the vendor's menu under another name
			head -c 15000000 /dev/urandom > "$D/m/proof.itb"
			cp "$D/stock-fitImage" "$D/m/stock-fitImage"
			echo "older vendor kernel of slot b" >> "$D/m/fitImage"
			cp "$D/m/extlinux/extlinux.conf" "$D/m/extlinux/extlinux.conf.stock"
			printf 'default proof\nlabel proof\n   kernel /proof.itb\n   append panic=10 iomem=relaxed rdinit=/init\nlabel stock-fallback\n   kernel /stock-fitImage\n   append root=PARTLABEL=rootfs_a rootwait\n' > "$D/m/extlinux/extlinux.conf"
			echo "    boot_b: $(cd "$D/m" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')"
		fi
		umount "$D/m"
	done
	inr mkfs.ext4 -q -F -L rootfs_a -N 8192 -E lazy_itable_init=1,lazy_journal_init=1 "${LOOP}p5"
	mount "${LOOP}p5" "$D/m"
	mkdir -p "$D/m/etc" "$D/m/lib/firmware" "$D/m/opt/eight"
	printf 'ID=eightlayer\nNAME="Eight Layer"\nVERSION="4.0.28 (kirkstone)"\nPRETTY_NAME="Eight Layer 4.0.28 (kirkstone) [test stand-in]"\n' > "$D/m/etc/os-release"
	# 1536 bytes that start with the chip id, like the vendor's calibration file
	{ printf '\143\166'; head -c 1534 /dev/urandom; } > "$D/m/lib/firmware/EEPROM_MT7663.bin"
	echo "vendor software stand-in" > "$D/m/opt/eight/marker"
	umount "$D/m"
	inr mkfs.ext4 -q -F -L old_rootfs_b -N 8192 -E lazy_itable_init=1,lazy_journal_init=1 "${LOOP}p7"
	inr mkfs.ext4 -q -F -L persist -E lazy_itable_init=1,lazy_journal_init=1 "${LOOP}p8"
	mount "${LOOP}p8" "$D/m"
	mkdir -p "$D/m/system-connections" "$D/m/eight-backup"
	echo "persist stand-in" > "$D/m/marker"
	umount "$D/m"
	sync
	expect "disk: 8 partitions with the hub's labels" test "$(for n in 1 2 3 4 5 6 7 8; do sed -n 's/^PARTNAME=//p' "/sys/class/block/${LOOP#/dev/}p$n/uevent"; done | tr '\n' ' ')" = "bootloaders recovery firmware boot_a rootfs_a boot_b rootfs_b persist "
	log "disk image uses $(du -m "$DISK" | cut -f1) MB of the volume"
	leave
	summary disk
}

# ---------------------------------------------------------------- install
fit_shape() { # $1 = FIT [$2 = node]: nodes in file order with their properties; payloads, hash values, times and descriptions left out
	local f=$1 n=${2:-/} q c
	echo "node $n"
	for q in $(fdtget -p "$f" "$n"); do
		case "$q" in
		data | value | timestamp | description) echo "  $q" ;;
		*) echo "  $q = $(fdtget "$f" "$n" "$q")" ;;
		esac
	done
	for c in $(fdtget -l "$f" "$n"); do fit_shape "$f" "${n%/}/$c"; done
}
others_hash() { # everything the installer must not write
	local n
	for n in 1 2 3 4 5 8; do printf 'p%s %s\n' "$n" "$(sha256sum < "${LOOP}p$n" | cut -d' ' -f1)"; done
	printf 'first-MiB(partition table, U-Boot environment) %s\n' "$(head -c 1048576 "$LOOP" | sha256sum | cut -d' ' -f1)"
}
ro_flags() {
	local n
	printf 'disk=%s ' "$(blockdev --getro "$LOOP")"
	for n in 1 2 3 4 5 6 7 8; do printf 'p%s=%s ' "$n" "$(blockdev --getro "${LOOP}p$n")"; done
}
run_installer() { # $1 = log name; rest = arguments; the exit status is the installer's
	local name=$1 rc=0
	shift
	inr env EIGHT_DISK="$LOOP" EIGHT_INSTALL_LOWER="$SQLOOP" EIGHT_INSTALL_ANY_KERNEL=1 EIGHT_WIFI_MAC=02:11:22:33:44:55 \
		/usr/local/sbin/eight-install "$@" > "$L/$name.log" 2>&1 || rc=$?
	return $rc
}
phase_install() {
	RESULTS=()
	[ -f "$DISK" ] || phase_disk
	RESULTS=()
	leave
	rm -rf "$D/ram-upper" "$D/ram-work"
	enter_ram
	attach
	virt_dtb
	# the image must hold the scripts as they are in the source tree now
	local f stale=
	for f in usr/local/sbin/eight-boot-sync usr/local/sbin/eight-fw-setenv usr/local/sbin/eight-wifi-cal etc/initramfs-tools/hooks/eight-board; do
		cmp -s "$IMG/rootfs-full/$f" "$D/lower/$f" || stale="$stale $f"
	done
	cmp -s /install/eight-install "$D/lower/usr/local/sbin/eight-install" || stale="$stale eight-install"
	if [ -n "$stale" ]; then bad "the image under test is older than the sources:$stale (rebuild it)"; else ok "the image holds the current scripts"; fi

	log "what eight-stage imports on the hub, as stand-ins"
	mkdir -p "$R/etc/NetworkManager/system-connections" "$R/opt/tailscale" "$R/var/lib/tailscale" "$R/run/itest" "$R/boot/stock"
	cat > "$R/etc/NetworkManager/system-connections/test-wifi.nmconnection" << 'EOS'
[connection]
id=test-wifi
uuid=5c6f0c2e-3b1b-4d0e-9d0b-111111111111
type=wifi

[wifi]
mode=infrastructure
ssid=qemu-dummy
cloned-mac-address=02:11:22:33:44:55

[wifi-security]
key-mgmt=wpa-psk
psk=not-a-real-secret

[ipv4]
method=auto
EOS
	chmod 0600 "$R/etc/NetworkManager/system-connections/test-wifi.nmconnection"
	rm -f "$R"/etc/ssh/ssh_host_*
	ssh-keygen -q -t ed25519 -N '' -C qemu-dummy -f "$R/etc/ssh/ssh_host_ed25519_key"
	printf '#!/bin/sh\n# stand-in for the vendor tailscaled\ncase "$*" in *--cleanup*) exit 0 ;; esac\nexec sleep infinity\n' > "$R/opt/tailscale/tailscaled"
	printf '#!/bin/sh\nexit 0\n' > "$R/opt/tailscale/tailscale"
	chmod 0755 "$R/opt/tailscale/tailscaled" "$R/opt/tailscale/tailscale"
	echo '{"_stand-in": true}' > "$R/var/lib/tailscale/tailscaled.state"
	chmod -R go-rwx "$R/var/lib/tailscale"
	printf 'PORT="41641"\nFLAGS=""\n' > "$R/etc/default/tailscaled"
	printf "STOCK_MAC='02:11:22:33:44:55'\nDEADMAN_MIN='600'\nHEALTH_MIN='600'\nSTAGE_EPOCH='%s'\n" "$(date +%s)" > "$R/etc/eight-test.env"
	echo "stand-in" > "$R/boot/stock/Image"
	cp "$D/virt.dtb" "$R/run/itest/virt.dtb"
	# stand-in for install/stack/eight-stack-copy: the interface only
	cat > "$R/run/itest/fake-stack-copy" << 'EOS'
#!/bin/sh
# eight-stack-copy <vendor root, read-only> <new root>  |  eight-stack-copy --check <root>
set -eu
if [ "$1" = --check ]; then
	[ -s "$2/opt/fake-stack/marker" ] && [ -s "$2/etc/systemd/system/eight-stack.target" ]
	echo "fake-stack-copy: --check $2: ok"
	echo checked > "$2/opt/fake-stack/checked"
	exit 0
fi
[ -f "$1/opt/eight/marker" ]
mkdir -p "$2/opt/fake-stack" "$2/etc/systemd/system"
cp "$1/opt/eight/marker" "$2/opt/fake-stack/marker"
printf '[Unit]\nDescription=stand-in for the vendor + free-sleep stack\n[Install]\nWantedBy=multi-user.target\n' > "$2/etc/systemd/system/eight-stack.target"
echo "fake-stack-copy: copied from $1 to $2"
EOS
	# what the tests need inside the installed system: a report on the console
	cat > "$R/run/itest/post-hook" << 'EOS'
#!/bin/sh
set -eu
T=$1
cat > "$T/usr/local/sbin/eight-test-report" << 'EOR'
#!/bin/sh
p() { echo "EIGHT-TEST: $*" > /dev/console; }
st=$(systemctl is-system-running --wait 2>&1)
p "state=$st uptime=$(cut -d' ' -f1 /proc/uptime)"
p "kernel $(uname -r) cmdline=[$(cat /proc/cmdline)]"
p "root: $(findmnt -no SOURCE,FSTYPE,OPTIONS / | tr -s ' ')"
p "boot-uboot: $(findmnt -no SOURCE,FSTYPE,OPTIONS /boot/uboot | tr -s ' ' | cut -c1-80)"
p "persistent: $(findmnt -no SOURCE,FSTYPE,OPTIONS /persistent | tr -s ' ' | cut -c1-80) marker=[$(cat /persistent/marker 2> /dev/null)]"
p "partlabels: $(ls /dev/disk/by-partlabel | tr '\n' ' ')"
p "root-is-rootfs_b: $([ "$(readlink -f /dev/disk/by-partlabel/rootfs_b)" = "$(findmnt -no SOURCE /)" ] && echo yes || echo NO)"
p "failed-units: [$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')]"
p "units: $(for u in ssh NetworkManager tailscaled eight-wdt-guard eight-stack.target systemd-journald; do printf '%s=%s ' "$u" "$(systemctl is-active "$u")"; done)"
p "marker: $(tr '\n' ' ' < /etc/eight-installed | cut -c1-200)"
p "watchdog: [$(dmesg | grep -m1 'eight-initrd: mtk_wdt' | cut -c1-80)] initrd-freed: [$(dmesg | grep -m1 'Freeing initrd memory' | cut -c1-60)] userspace-wdt: $(ls /dev/watchdog* 2> /dev/null | tr '\n' ' ')"
p "journal: $(ls /var/log/journal 2> /dev/null | wc -l) machine dir(s), $(journalctl --disk-usage 2>&1 | tail -n 1)"
p "boot-sync: $(eight-boot-sync --check 2>&1 | tail -n 2 | tr '\n' '|' | cut -c1-300)"
p "fw-setenv: $(eight-fw-setenv --show 2>&1 | tail -n 1 | cut -c1-120)"
p "stack: [$(cat /opt/fake-stack/marker 2> /dev/null)] wifi-profile: $(stat -c '%a' /etc/NetworkManager/system-connections/test-wifi.nmconnection 2> /dev/null) hostkey: $(cut -d' ' -f3 /etc/ssh/ssh_host_ed25519_key.pub 2> /dev/null)"
p "persist-write: $(touch /persistent/.eight-test 2> /dev/null && echo ok || echo FAILED; rm -f /persistent/.eight-test) root-write: $(touch /var/tmp/.eight-test && echo ok || echo FAILED)"
# (the test disk keeps the U-Boot environment on the card itself: /etc/fw_env.test)
export EIGHT_FW_ENV_CONFIG=/etc/fw_env.test
ubenv() { fw_printenv -c /etc/fw_env.test current_slot boot_b_success retry_boot_b 2>&1 | tr '\n' ' '; }
p "uboot-env: $(ubenv)"
# One line of /persistent/eight-test-plan per boot says what this boot does next:
#   refill    what eight-boot-health does in a boot that has proven itself
#   reboot | poweroff
PLAN=/persistent/eight-test-plan
step=
if [ -s "$PLAN" ]; then step=$(sed -n 1p "$PLAN"); sed -i 1d "$PLAN"; fi
case " $step " in
*" refill "*)
	eight-fw-setenv boot_b_success 0 > /dev/null 2>&1; r1=$?
	eight-fw-setenv retry_boot_b 3 > /dev/null 2>&1; r2=$?
	p "refill: eight-fw-setenv exit status $r1 $r2; uboot-env now: $(ubenv) saved-copies=$(ls /var/lib/eight-boot/env 2> /dev/null | wc -l)"
	;;
esac
p "plan: [$step]"
p "DONE"
sync
case " $step " in
*" reboot "*) systemctl reboot ;;
*" poweroff "*) systemctl poweroff ;;
*) if grep -q eight.testpoweroff /proc/cmdline; then systemctl poweroff; fi ;;
esac
EOR
chmod 0755 "$T/usr/local/sbin/eight-test-report"
echo "/dev/mmcblk0 0x10000 0x1000" > "$T/etc/fw_env.test"
printf '[Unit]\nDescription=test report on the console\n[Service]\nType=simple\nExecStart=/usr/local/sbin/eight-test-report\n[Install]\nWantedBy=multi-user.target\n' > "$T/etc/systemd/system/eight-test-report.service"
systemctl --root="$T" enable eight-test-report.service
EOS
	chmod 0755 "$R/run/itest/fake-stack-copy" "$R/run/itest/post-hook"

	log "everything read-only, as in a RAM run with the emmc overlay"
	local n
	blockdev --setro "$LOOP"
	for n in 1 2 3 4 5 6 7 8; do blockdev --setro "${LOOP}p$n"; done
	others_hash > "$D/others.before"
	local flags0 b6 b7
	flags0=$(ro_flags)
	b6=$(sha256sum < "${LOOP}p6" | cut -d' ' -f1)
	b7=$(head -c $((256 * 1048576)) "${LOOP}p7" | sha256sum | cut -d' ' -f1)

	log "refusals"
	local rc
	# a disk with another partition table
	rm -f "$D/other.img"
	truncate -s 64M "$D/other.img"
	python3 - "$D/other.img" << 'PY'
import struct, sys, uuid, zlib
SECTORS = 64 * 2048
parts = [("bootloaders", 1024, 8192), ("boot_b", 12288, 40000), ("rootfs_b", 60000, 60000)]
LINUX = uuid.UUID("0fc63daf-8483-4772-8e79-3d69d8477de4").bytes_le
ent = b"".join(LINUX + uuid.uuid4().bytes_le + struct.pack("<QQQ", s, s + n - 1, 0) + name.encode("utf-16le").ljust(72, b"\0") for name, s, n in parts).ljust(128 * 128, b"\0")
guid = uuid.uuid4().bytes_le
def header(cur, backup, entlba):
    h = struct.pack("<8sIIIIQQQQ16sQIII", b"EFI PART", 0x10000, 92, 0, 0, cur, backup, 34, SECTORS - 34, guid, entlba, 128, 128, zlib.crc32(ent))
    return (h[:16] + struct.pack("<I", zlib.crc32(h)) + h[20:]).ljust(512, b"\0")
mbr = bytearray(512); mbr[446:462] = struct.pack("<BBBBBBBBII", 0, 0, 2, 0, 0xEE, 0xFF, 0xFF, 0xFF, 1, SECTORS - 1); mbr[510:512] = b"\x55\xaa"
with open(sys.argv[1], "r+b") as f:
    f.write(mbr); f.write(header(1, SECTORS - 1, 2)); f.write(ent)
    f.seek((SECTORS - 33) * 512); f.write(ent); f.write(header(SECTORS - 1, 1, SECTORS - 33))
PY
	loopnode
	local OL p
	OL=$(losetup -f --show -P "$D/other.img")
	sleep 1
	blockdev --setrw "$OL"
	for p in /sys/block/"${OL#/dev/}"/"${OL#/dev/}"p*; do
		[ ! -e "/dev/$(basename "$p")" ] || unlink "/dev/$(basename "$p")"
		# shellcheck disable=SC2046
		mknod "/dev/$(basename "$p")" b $(tr ':' ' ' < "$p/dev")
	done
	rc=0
	inr env EIGHT_DISK="$OL" EIGHT_INSTALL_LOWER="$SQLOOP" EIGHT_INSTALL_ANY_KERNEL=1 /usr/local/sbin/eight-install --yes --no-stack > "$L/refuse-table.log" 2>&1 || rc=$?
	if [ $rc != 0 ] && grep -q 'not the partition table this installer knows\|has no partition' "$L/refuse-table.log" && grep -q 'nothing was written' "$L/refuse-table.log"; then ok "refuses a disk with another partition table"; else bad "refuses a disk with another partition table (exit status $rc)"; fi
	for p in "$OL"p*; do [ ! -b "$p" ] || unlink "$p"; done
	blockdev --setrw "$OL" 2> /dev/null || true
	losetup -d "$OL"
	# target mounted
	mount -o ro "${LOOP}p7" "$R/mnt"
	rc=0
	run_installer refuse-mounted --yes --no-stack || rc=$?
	umount "$R/mnt"
	if [ $rc != 0 ] && grep -q 'is mounted' "$L/refuse-mounted.log" && grep -q 'nothing was written' "$L/refuse-mounted.log"; then ok "refuses while rootfs_b is mounted"; else bad "refuses while rootfs_b is mounted (exit status $rc)"; fi
	# an installed system
	touch "$R/etc/eight-installed"
	rc=0
	run_installer refuse-installed --yes --no-stack || rc=$?
	rm -f "$R/etc/eight-installed"
	if [ $rc != 0 ] && grep -q 'this is an installed system' "$L/refuse-installed.log"; then ok "refuses to run from an installed system"; else bad "refuses to run from an installed system (exit status $rc)"; fi
	# no network identity to carry over
	mv "$R/var/lib/tailscale/tailscaled.state" "$R/run/itest/state.away"
	rc=0
	run_installer refuse-notailscale --yes --no-stack || rc=$?
	mv "$R/run/itest/state.away" "$R/var/lib/tailscale/tailscaled.state"
	if [ $rc != 0 ] && grep -q 'would be unreachable' "$L/refuse-notailscale.log"; then ok "refuses without Tailscale state to carry over"; else bad "refuses without Tailscale state (exit status $rc)"; fi

	log "dry run"
	rc=0
	run_installer dry-run --dry-run --stack-copy /run/itest/fake-stack-copy || rc=$?
	sed 's/^/    /' "$L/dry-run.log" | tail -n 22
	if [ $rc = 0 ] && grep -q 'DRY RUN passed' "$L/dry-run.log"; then ok "dry run passes"; else bad "dry run (exit status $rc)"; fi
	expect "dry run and refusals wrote nothing to boot_b" test "$(sha256sum < "${LOOP}p6" | cut -d' ' -f1)" = "$b6"
	expect "dry run and refusals wrote nothing to rootfs_b" test "$(head -c $((256 * 1048576)) "${LOOP}p7" | sha256sum | cut -d' ' -f1)" = "$b7"
	expect "dry run left the write protection as it was" test "$(ro_flags)" = "$flags0"

	log "install"
	local t0
	t0=$(date +%s)
	rc=0
	run_installer install --yes --stack-copy /run/itest/fake-stack-copy --post-hook /run/itest/post-hook --test-fdt /run/itest/virt.dtb --test-append "$TEST_APPEND" || rc=$?
	sed 's/^/    /' "$L/install.log"
	log "eight-install took $(($(date +%s) - t0)) s, exit status $rc"
	if [ $rc = 0 ] && grep -q '^=== done' "$L/install.log"; then ok "eight-install --yes: exit status 0"; else bad "eight-install --yes (exit status $rc)"; fi
	others_hash > "$D/others.after"
	if cmp -s "$D/others.before" "$D/others.after"; then ok "bootloaders, recovery, firmware, boot_a, rootfs_a, persist and the partition table are byte-identical after the install"; else bad "another partition changed: $(diff "$D/others.before" "$D/others.after" | tr '\n' ' ')"; fi
	expect "write protection is back as it was (all read-only)" test "$(ro_flags)" = "$flags0"

	log "the result"
	mkdir -p "$D/t" "$D/m" "$D/x"
	mount -o ro "${LOOP}p7" "$D/t"
	mount -o ro "${LOOP}p6" "$D/m"
	local T=$D/t
	expect "fstab: /, /boot/uboot (ro), /persistent by PARTLABEL" sh -c "grep -q '^PARTLABEL=rootfs_b  */ ' $T/etc/fstab && grep -q '^PARTLABEL=boot_b  */boot/uboot  *vfat  *ro,' $T/etc/fstab && grep -q '^PARTLABEL=persist  */persistent ' $T/etc/fstab"
	expect "marker /etc/eight-installed, fw_env.config for mmcblk0boot1" sh -c "grep -q '^installer=' $T/etc/eight-installed && grep -qx '/dev/mmcblk0boot1 0x0000 0x1000' $T/etc/fw_env.config"
	expect "the image itself has neither" sh -c "[ ! -e $D/lower/etc/eight-installed ] && [ ! -e $D/lower/etc/fw_env.config ]"
	expect "fresh machine-id" sh -c "[ -s $T/etc/machine-id ] && ! cmp -s $T/etc/machine-id $D/lower/etc/machine-id"
	expect "WiFi profile carried over, mode 600" test "$(stat -c %a "$T/etc/NetworkManager/system-connections/test-wifi.nmconnection")" = 600
	expect "SSH host key carried over" cmp -s "$R/etc/ssh/ssh_host_ed25519_key" "$T/etc/ssh/ssh_host_ed25519_key"
	expect "Tailscale binaries, state (private) and defaults carried over" sh -c "[ -x $T/opt/tailscale/tailscaled ] && [ -s $T/var/lib/tailscale/tailscaled.state ] && [ \"\$(stat -c %a $T/var/lib/tailscale)\" = 700 ] && [ -s $T/etc/default/tailscaled ]"
	expect "authorized_keys carried over" cmp -s "$R/root/.ssh/authorized_keys" "$T/root/.ssh/authorized_keys"
	expect "WiFi calibration data in the board device tree (1536 bytes) and kept as a file" sh -c "[ \"\$(fdtget -t bx $T/boot/dtb/mt8365-eight-pod.dtb /soc/mmc@11250000/wifi@1 mediatek,eeprom-data | wc -w)\" = 1536 ] && [ \"\$(stat -c %s $T/usr/local/share/eight/EEPROM_MT7663.bin)\" = 1536 ] && grep -q wifi_calibration=yes $T/etc/eight-installed"
	expect "stack copy script ran, then its --check; eight-stack.target enabled" sh -c "[ -s $T/opt/fake-stack/marker ] && [ -s $T/opt/fake-stack/checked ] && [ -L $T/etc/systemd/system/multi-user.target.wants/eight-stack.target ] && grep -q stack=yes $T/etc/eight-installed"
	expect "the image carries the real stack copy script with the files it needs, and sudo" sh -c "S=$R/usr/local/lib/eight-install/stack; [ -x \$S/eight-stack-copy ] && [ -x \$S/eight-firewall ] && [ -f \$S/dbus-eight-vendor-power.conf ] && [ -f \$S/tmpfiles-eight-stack.conf ] && [ -f \$S/units/eight-stack.target ] && [ -x $R/usr/bin/sudo ]"
	expect "persistent journal configured, install log kept" sh -c "grep -q Storage=persistent $T/etc/systemd/journald.conf.d/20-installed.conf && [ -s $T/var/log/eight-install.log ]"
	expect "ext4 without features the vendor's e2fsprogs 1.46 lacks" sh -c "! dumpe2fs -h ${LOOP}p7 2> /dev/null | grep '^Filesystem features' | grep -Eq 'orphan_file|metadata_csum_seed'"
	local fits conf
	fits=$(cd "$D/m" && ls ./*.itb 2> /dev/null | tr '\n' ' ')
	conf=$D/m/extlinux/extlinux.conf
	echo "    boot_b: $(cd "$D/m" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')"
	sed 's/^/      /' "$conf"
	expect "boot_b holds exactly: one Debian FIT, stock-fitImage, extlinux/extlinux.conf (proof.itb, slot b's old vendor kernel and the old menu files are gone)" test "$(cd "$D/m" && find . -type f | sed 's|^\./||' | sed 's/debian-.*\.itb/DEBIAN.itb/' | sort | tr '\n' ' ')" = "DEBIAN.itb extlinux/extlinux.conf stock-fitImage "
	expect "the stock-fitImage that was on boot_b was verified against boot_a and kept, not rewritten" grep -q 'stock-fitImage: .* already on boot_b, read back and compared' "$L/install.log"
	expect "the old menu files of boot_b are kept in /var/lib/eight-boot/before-install" sh -c "grep -q 'kernel /proof.itb' $T/var/lib/eight-boot/before-install/extlinux_extlinux.conf && grep -q 'label Yocto' $T/var/lib/eight-boot/before-install/extlinux_extlinux.conf.stock"
	expect "stock-fitImage is a byte copy of boot_a's fitImage" cmp -s "$D/stock-fitImage" "$D/m/stock-fitImage"
	expect "extlinux.conf: only default/label/kernel/append lines" sh -c "! grep -qvE '^(default [^ ]+|label [^ ]+|   kernel /[^ ]+|   append .*)\$' $conf"
	expect "extlinux.conf: default entry = the Debian FIT with root=PARTLABEL=rootfs_b" sh -c "grep -q '^default l0\$' $conf && grep -A2 '^label l0\$' $conf | grep -q 'kernel /debian-.*\.itb' && grep -A2 '^label l0\$' $conf | grep -q 'append root=PARTLABEL=rootfs_b rootwait '"
	expect "extlinux.conf: last entry = stock-fallback, the vendor kernel with root=PARTLABEL=rootfs_a" sh -c "[ \"\$(sed -n 's/^label //p' $conf | tail -n 1)\" = stock-fallback ] && tail -n 2 $conf | grep -q 'kernel /stock-fitImage' && tail -n 1 $conf | grep -qx '   append root=PARTLABEL=rootfs_a rootwait'"
	expect "append lines are at most 250 characters" sh -c "! grep -E '^   append .{251,}' $conf"
	rm -rf "$D/x"
	# shellcheck disable=SC2086
	if python3 /install/fit-extract.py "$D/m"/$fits "$D/x" > "$L/fit-extract.log" 2>&1; then ok "fit-extract.py: every sha256 in the FIT is right"; else bad "fit-extract.py"; fi
	sed 's/^/    /' "$L/fit-extract.log"
	expect "FIT kernel = /boot/vmlinuz-$REL of rootfs_b" cmp -s "$D/x/Image" "$T/boot/vmlinuz-$REL"
	expect "FIT ramdisk = /boot/initrd.img-$REL of rootfs_b" cmp -s "$D/x/initrd.img" "$T/boot/initrd.img-$REL"
	expect "FIT device tree = the menu's (test: QEMU's)" cmp -s "$D/x/board.dtb" "$T/boot/dtb/test.dtb"
	if [ -s /proof/proof.its ]; then
		enter_ram
		mkdir -p "$R/run/itest/proof"
		cp -f /proof/proof.its /proof/Image.gz /proof/board.dtb /proof/initrd "$R/run/itest/proof/"
		inr sh -c 'cd /run/itest/proof && mkimage -f proof.its proof.itb' > "$L/proof-mkimage.log" 2>&1 || true
		fit_shape "$R/run/itest/proof/proof.itb" > "$L/shape-proof.txt" 2>&1 || true
		# shellcheck disable=SC2086
		fit_shape "$D/m"/$fits > "$L/shape-debian.txt" 2>&1 || true
		if [ -s "$L/shape-proof.txt" ] && cmp -s "$L/shape-proof.txt" "$L/shape-debian.txt"; then
			ok "FIT structure (nodes, their order, properties, load addresses, hash nodes) is identical to the FIT that booted on the hub (build/proofJ/in/proof.its, built here with the image's mkimage): $(grep -c '^node' "$L/shape-debian.txt") nodes"
		else
			bad "FIT structure differs from the FIT that booted on the hub"
			diff "$L/shape-proof.txt" "$L/shape-debian.txt" | head -n 20 | sed 's/^/      /' || true
		fi
	else
		echo "    (no build/proofJ/in/proof.its: the FIT structure is not compared with the one proven on the hub)"
	fi
	expect "FIT layout: kernel gzip at 0x64000000, fdt at 0x44000000, ramdisk without load address" sh -c "grep -q 'kernel-1 .*gzip .*load 0x64000000' $L/fit-extract.log && grep -q 'fdt-1 .*load 0x44000000' $L/fit-extract.log && ! grep 'ramdisk-1' $L/fit-extract.log | grep -q load"
	enter_ram
	cp "$T/boot/initrd.img-$REL" "$R/run/itest/initrd.img"
	inr lsinitramfs /run/itest/initrd.img > "$D/initrd.list" 2> /dev/null || true
	unlink "$R/run/itest/initrd.img"
	expect "initrd: watchdog hook, mtk_wdt, ext4, the SD/eMMC host drivers" sh -c "grep -q 'scripts/init-top/00-eight-wdt' $D/initrd.list && grep -q '/mtk_wdt.ko' $D/initrd.list && grep -q '/ext4.ko' $D/initrd.list && grep -q '/mtk-sd.ko' $D/initrd.list && grep -q '/sdhci-pci.ko' $D/initrd.list"
	# a FIT for the real board device tree, for the numbers (not written anywhere)
	{
		echo "kernel (vmlinuz-$REL): $(stat -c %s "$T/boot/vmlinuz-$REL") bytes"
		echo "initrd (initrd.img-$REL): $(stat -c %s "$T/boot/initrd.img-$REL") bytes, $(wc -l < "$D/initrd.list") files"
		echo "board device tree with calibration: $(stat -c %s "$T/boot/dtb/mt8365-eight-pod.dtb") bytes (test FIT uses QEMU's: $(stat -c %s "$T/boot/dtb/test.dtb") bytes)"
		# shellcheck disable=SC2086
		echo "Debian FIT on boot_b: $(stat -c %s "$D/m"/$fits) bytes; with the board device tree it would be $(($(stat -c %s "$D/m"/$fits) - $(stat -c %s "$T/boot/dtb/test.dtb") + $(stat -c %s "$T/boot/dtb/mt8365-eight-pod.dtb"))) bytes"
		echo "stock-fitImage stand-in: $(stat -c %s "$D/m/stock-fitImage") bytes (the hub's: 12574388)"
		echo "boot_b: $(df -k --output=size,used,avail "$D/m" | tail -n 1 | awk '{printf "%d kB total, %d kB used, %d kB free", $1, $2, $3}')"
		echo "rootfs_b: $(df -m --output=size,used,avail "$T" | tail -n 1 | awk '{printf "%d MB total, %d MB used, %d MB free", $1, $2, $3}') (without the real software stack)"
		echo "image root (squashfs content): $(du -sxm "$D/lower" | cut -f1) MB"
	} | tee "$L/numbers.txt" | sed 's/^/    /'
	umount "$D/m" "$D/t"
	leave
	summary install
}

# ---------------------------------------------------------------- boot
phase_boot() {
	RESULTS=()
	[ -f "$DISK" ] || { echo "no disk image: run 'install' first" >&2; exit 1; }
	leave
	attach
	mkdir -p "$D/m"
	mount -o ro "${LOOP}p6" "$D/m"
	local append fit
	append=$(awk '$1 == "append" { $1 = ""; sub(/^[ \t]+/, ""); print; exit }' "$D/m/extlinux/extlinux.conf")
	fit=$(ls "$D/m"/debian-*.itb | head -n 1)
	rm -rf "$D/x"
	python3 /install/fit-extract.py "$fit" "$D/x" > /dev/null
	umount "$D/m"
	detach
	log "QEMU: the FIT's kernel + initrd, append [$append], disk = SD card (changes are not kept)"
	rm -f "$L/boot.log"
	local t0 rc=0
	t0=$(date +%s)
	# shellcheck disable=SC2086
	timeout 1500 qemu-system-aarch64 $MACH -nic none -device i6300esb $QDISK -snapshot \
		-kernel "$D/x/Image" -initrd "$D/x/initrd.img" -append "$append" \
		-display none -monitor none -serial "file:$L/boot.log" || rc=$?
	log "QEMU ended after $(($(date +%s) - t0)) s, exit status $rc"
	grep -a 'EIGHT-TEST:\|eight-initrd:\|Freeing initrd\|Run /init' "$L/boot.log" | tr -d '\r' | sed 's/^/    /' | cut -c1-330
	check_report "$L/boot.log" "$REL"
	summary boot
}
check_report() { # $1 = console log, $2 = kernel release expected
	local g=$1
	rep() { grep -a "EIGHT-TEST: $1" "$g" | tr -d '\r' | tail -n 1; }
	expect "installed system reaches multi-user with state=running" sh -c "grep -a 'EIGHT-TEST: state=running' $g"
	expect "kernel $2 with root=PARTLABEL=rootfs_b on the command line" sh -c "grep -a 'EIGHT-TEST: kernel $2 cmdline=\[root=PARTLABEL=rootfs_b rootwait' $g"
	expect "root file system: rootfs_b, ext4, read-write" sh -c "grep -a 'EIGHT-TEST: root: /dev/mmcblk0p7 ext4 rw' $g && grep -a 'EIGHT-TEST: root-is-rootfs_b: yes' $g"
	expect "/boot/uboot: boot_b, vfat, read-only" sh -c "grep -a 'EIGHT-TEST: boot-uboot: /dev/mmcblk0p6 vfat ro' $g"
	expect "/persistent: persist, ext4, read-write, writable" sh -c "grep -a 'EIGHT-TEST: persistent: /dev/mmcblk0p8 ext4 rw.*marker=\[persist stand-in\]' $g && grep -a 'EIGHT-TEST: persist-write: ok root-write: ok' $g"
	expect "no failed units" sh -c "grep -a 'EIGHT-TEST: failed-units: \[\]' $g"
	expect "ssh, NetworkManager, tailscaled, watchdog guard, eight-stack.target active" sh -c "grep -a 'EIGHT-TEST: units: ssh=active NetworkManager=active tailscaled=active eight-wdt-guard=active eight-stack.target=active' $g"
	expect "initrd ran the watchdog hook first" sh -c "grep -a 'eight-initrd: mtk_wdt' $g"
	expect "journal is persistent" sh -c "grep -a 'EIGHT-TEST: journal: 1 machine dir' $g"
	expect "eight-boot-sync --check inside the running system: in sync" sh -c "grep -a 'EIGHT-TEST: boot-sync: .*in sync' $g"
	expect "fw_printenv inside the running system reads the U-Boot environment" sh -c "grep -a 'EIGHT-TEST: uboot-env: current_slot=[ab] boot_b_success=[01] retry_boot_b=[0-9]' $g"
	expect "report complete" sh -c "grep -a 'EIGHT-TEST: DONE' $g"
}

# ---------------------------------------------------------------- upgrade
enter_target() { # the installed root, as it is when it runs: / rw, /boot/uboot ro
	attach
	blockdev --setrw "$LOOP"
	blockdev --setrw "${LOOP}p6"
	blockdev --setrw "${LOOP}p7"
	mkdir -p "$D/t"
	mountpoint -q "$D/t" || mount -t ext4 -o rw,noatime "${LOOP}p7" "$D/t"
	mountpoint -q "$D/t/boot/uboot" || mount -t vfat -o ro,noatime,umask=0077 "${LOOP}p6" "$D/t/boot/uboot"
	kernfs "$D/t"
	mountpoint -q "$D/t/etc/resolv.conf" || { [ -e "$D/t/etc/resolv.conf" ] || : > "$D/t/etc/resolv.conf"; mount --bind /etc/resolv.conf "$D/t/etc/resolv.conf"; }
}
intg() { # run a command in the installed root
	chroot "$D/t" /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		HOME=/root TERM=dumb LC_ALL=C DEBIAN_FRONTEND=noninteractive EIGHT_FW_ENV_CONFIG=/var/tmp/fw_env.test "$@"
}
bootb() { # what is on boot_b
	(cd "$D/t/boot/uboot" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')
}
envval() { # $1 = name: its value in the test copy of the hub's environment
	python3 - "$D/t/var/tmp/boot1.img" "$1" << 'PY'
import struct, sys, zlib
d = open(sys.argv[1], 'rb').read()[:0x1000]
ok = struct.unpack('<I', d[:4])[0] == zlib.crc32(d[4:])
env = dict(e.split(b'=', 1) for e in d[4:].split(b'\0\0')[0].split(b'\0') if b'=' in e)
print(('%s crc=%s vars=%d' % (env.get(sys.argv[2].encode(), b'?').decode(), 'ok' if ok else 'BAD', len(env))))
PY
}
phase_upgrade() {
	RESULTS=()
	[ -f "$DISK" ] || { echo "no disk image: run 'install' first" >&2; exit 1; }
	leave
	enter_target
	local T=$D/t rc
	[ -e "$T/etc/eight-installed" ] || { echo "rootfs_b of the disk image is not an installed system" >&2; exit 1; }
	# the hub's real U-Boot environment (a copy), where eight-fw-setenv writes in this test
	if [ -s /envtest/boot1.img ]; then
		cp /envtest/boot1.img "$T/var/tmp/boot1.img"
	else
		log "no /envtest/boot1.img: eight-fw-setenv is tested against an empty file (expect refusals)"
		head -c $((4 * 1048576)) /dev/zero > "$T/var/tmp/boot1.img"
	fi
	echo "/var/tmp/boot1.img 0x0000 0x1000" > "$T/var/tmp/fw_env.test"
	cp "$T/var/tmp/boot1.img" "$D/boot1.orig"
	rm -rf "$T/var/lib/eight-boot/env"

	log "U/fw-setenv: against a copy of the hub's environment"
	intg eight-fw-setenv --show > "$L/u-fwsetenv.log" 2>&1 || true
	sed 's/^/    /' "$L/u-fwsetenv.log"
	expect "--show reads the hub's environment: CRC ok, 34 variables, current_slot=a" sh -c "grep -q 'CRC ok, 34 variables' $L/u-fwsetenv.log && grep -qx '  current_slot=a' $L/u-fwsetenv.log"
	rc=0; intg eight-fw-setenv bootcmd "echo pwned" >> "$L/u-fwsetenv.log" 2>&1 || rc=$?
	expect "refuses a variable that is not on the list (bootcmd), exit status 2" test "$rc" = 2
	rc=0; intg eight-fw-setenv retry_boot_b 12 >> "$L/u-fwsetenv.log" 2>&1 || rc=$?
	expect "refuses a value that is not allowed (retry_boot_b 12)" test "$rc" = 2
	rc=0; intg eight-fw-setenv current_slot a >> "$L/u-fwsetenv.log" 2>&1 || rc=$?
	expect "a value that is already there is not written" sh -c "[ $rc = 0 ] && cmp -s $T/var/tmp/boot1.img $D/boot1.orig && [ ! -d $T/var/lib/eight-boot/env ]"
	rc=0; intg eight-fw-setenv retry_boot_b 1 >> "$L/u-fwsetenv.log" 2>&1 || rc=$?
	expect "retry_boot_b 4 -> 1: written, CRC valid, 34 variables" test "$rc $(envval retry_boot_b)" = "0 1 crc=ok vars=34"
	expect "... only the first 4 KiB differ, by the value and the CRC" python3 -c "
a=open('$D/boot1.orig','rb').read(); b=open('$T/var/tmp/boot1.img','rb').read()
d=[i for i in range(len(a)) if a[i]!=b[i]]
assert len(a)==len(b) and 0<len(d)<=5 and max(d)<0x1000, d"
	expect "... the replaced 4 KiB were saved first (first.bin + before-*.bin = the original)" sh -c "cmp -s -n 4096 $D/boot1.orig $T/var/lib/eight-boot/env/first.bin && [ \"\$(stat -c %s $T/var/lib/eight-boot/env/first.bin)\" = 4096 ] && ls $T/var/lib/eight-boot/env/before-*.bin"
	intg eight-fw-setenv retry_boot_b 4 >> "$L/u-fwsetenv.log" 2>&1 || true
	expect "set back to 4: the environment is byte-identical to the hub's again" cmp -s "$T/var/tmp/boot1.img" "$D/boot1.orig"
	# a damaged environment must never be written to
	cp "$T/var/tmp/boot1.img" "$D/boot1.good"
	printf 'X' | dd of="$T/var/tmp/boot1.img" bs=1 seek=100 conv=notrunc 2> /dev/null
	cp "$T/var/tmp/boot1.img" "$D/boot1.bad"
	rc=0; intg eight-fw-setenv retry_boot_b 2 >> "$L/u-fwsetenv.log" 2>&1 || rc=$?
	expect "bad CRC: refuses (exit status 1) and leaves every byte as it is" sh -c "[ $rc = 1 ] && cmp -s $T/var/tmp/boot1.img $D/boot1.bad && grep -q 'BAD CRC' $L/u-fwsetenv.log"
	cp "$D/boot1.good" "$T/var/tmp/boot1.img"
	tail -n 12 "$L/u-fwsetenv.log" | sed 's/^/    /'

	log "U/sync: state after the install"
	intg eight-boot-sync --check > "$L/u-check0.log" 2>&1 && ok "eight-boot-sync --check: in sync" || bad "eight-boot-sync --check after the install"
	sed 's/^/    /' "$L/u-check0.log"
	expect "boot_b is mounted read-only again after a sync" sh -c "findmnt -no OPTIONS $T/boot/uboot | tr ',' '\n' | grep -qx ro"
	local fit0
	fit0=$(cd "$T/boot/uboot" && ls debian-*.itb)

	log "U/initrd: a rebuilt initrd is a new FIT image (update-initramfs -> post-update hook)"
	echo "# test: changes the initrd" > "$T/etc/initramfs-tools/conf.d/eight-test"
	intg update-initramfs -u -k "$REL" > "$L/u-initrd.log" 2>&1 || true
	grep 'eight-boot-sync' "$L/u-initrd.log" | sed 's/^/    /'
	local fit1
	fit1=$(cd "$T/boot/uboot" && ls debian-*.itb | tr '\n' ' ')
	expect "one FIT again, under a new name; the old one is gone" sh -c "[ \"\$(echo $fit1 | wc -w)\" = 1 ] && [ \"$fit1\" != \"$fit0 \" ]"
	expect "extlinux.conf names the new FIT; stock-fallback is still the last entry" sh -c "grep -q \"kernel /${fit1% }\" $T/boot/uboot/extlinux/extlinux.conf && [ \"\$(sed -n 's/^label //p' $T/boot/uboot/extlinux/extlinux.conf | tail -n 1)\" = stock-fallback ] && [ -s $T/boot/uboot/stock-fitImage ]"

	log "U/nospace: boot_b too full for a new FIT"
	mount -o remount,rw "$T/boot/uboot"
	local free
	free=$(df -k --output=avail "$T/boot/uboot" | tail -n 1 | tr -d ' ')
	head -c $(((free - 20000) * 1024)) /dev/zero > "$T/boot/uboot/filler.bin"
	mount -o remount,ro "$T/boot/uboot"
	cp "$T/boot/uboot/extlinux/extlinux.conf" "$D/conf.before"
	echo "# test: changes the initrd again" > "$T/etc/initramfs-tools/conf.d/eight-test"
	intg update-initramfs -u -k "$REL" > "$L/u-nospace.log" 2>&1 || true
	grep -A6 '^####' "$L/u-nospace.log" | head -n 12 | sed 's/^/    /'
	expect "the hook reports BOOT PARTITION NOT UPDATED (not enough space), update-initramfs itself succeeds" sh -c "grep -q 'BOOT PARTITION NOT UPDATED' $L/u-nospace.log && grep -q 'not enough space' $L/u-nospace.log"
	expect "extlinux.conf and the FIT it names are untouched; no temporary file left" sh -c "cmp -s $D/conf.before $T/boot/uboot/extlinux/extlinux.conf && [ -s $T/boot/uboot/${fit1% } ] && ! ls $T/boot/uboot/*.new $T/boot/uboot/extlinux/*.new 2> /dev/null | grep -q ."
	rc=0; intg eight-boot-sync --check > /dev/null 2>&1 || rc=$?
	expect "--check now says: not in sync (exit status 1)" test "$rc" = 1
	mount -o remount,rw "$T/boot/uboot"; rm -f "$T/boot/uboot/filler.bin"; mount -o remount,ro "$T/boot/uboot"
	intg eight-boot-sync > "$L/u-nospace-fix.log" 2>&1 && ok "with room again: eight-boot-sync succeeds" || bad "eight-boot-sync after the filler was removed"
	rm -f "$T/etc/initramfs-tools/conf.d/eight-test"

	log "U/reserved: a device tree with more reserved memory regions than the vendor U-Boot is proven with"
	cp "$T/boot/dtb/test.dtb" "$D/test.dtb.keep"
	cp "$T/boot/uboot/extlinux/extlinux.conf" "$D/conf.before"
	local fitr
	fitr=$(cd "$T/boot/uboot" && ls debian-*.itb | tr '\n' ' ')
	# three /reserved-memory nodes and one /memreserve/ entry = 4
	intg sh -c 'dtc -I dtb -O dts /boot/dtb/test.dtb 2> /dev/null | sed "s|^/dts-v1/;|/dts-v1/;\n/memreserve/ 0x50000000 0x1000;|" | dtc -I dts -O dtb -o /boot/dtb/test.dtb - 2> /dev/null && for r in a b c; do fdtput -cp /boot/dtb/test.dtb /reserved-memory/test-$r; done'
	echo "    test device tree: /reserved-memory: $(fdtget -l "$T/boot/dtb/test.dtb" /reserved-memory | tr '\n' ' '); /memreserve/ entries: $(dtc -I dtb -O dts "$T/boot/dtb/test.dtb" 2> /dev/null | grep -c '^/memreserve/')"
	rc=0; intg eight-boot-sync > "$L/u-reserved.log" 2>&1 || rc=$?
	sed 's/^/    /' "$L/u-reserved.log" | head -n 8
	expect "4 reserved regions (3 nodes + 1 /memreserve/): eight-boot-sync refuses, exit status $rc" sh -c "[ $rc != 0 ] && grep -q 'reserves 4 memory regions' $L/u-reserved.log"
	expect "... and boot_b is as it was: same menu, same FIT, no temporary file" sh -c "cmp -s $D/conf.before $T/boot/uboot/extlinux/extlinux.conf && [ \"\$(cd $T/boot/uboot && ls debian-*.itb | tr '\n' ' ')\" = \"$fitr\" ] && ! ls $T/boot/uboot/*.new $T/boot/uboot/extlinux/*.new 2> /dev/null | grep -q ."
	# exactly three: accepted
	cp "$D/test.dtb.keep" "$T/boot/dtb/test.dtb"
	intg sh -c 'for r in a b c; do fdtput -cp /boot/dtb/test.dtb /reserved-memory/test-$r; done'
	rc=0; intg eight-boot-sync > "$L/u-reserved3.log" 2>&1 || rc=$?
	expect "3 reserved regions: accepted (exit status $rc), a new FIT is on boot_b" sh -c "[ $rc = 0 ] && [ \"\$(cd $T/boot/uboot && ls debian-*.itb | tr '\n' ' ')\" != \"$fitr\" ]"
	# the board's own device tree, as the installer left it (with the WiFi calibration data)
	cp "$T/boot/dtb/mt8365-eight-pod.dtb" "$T/boot/dtb/test.dtb"
	rc=0; intg eight-boot-sync > "$L/u-boarddtb.log" 2>&1 || rc=$?
	local nres bfit
	nres=$(fdtget -l "$T/boot/dtb/mt8365-eight-pod.dtb" /reserved-memory | tr '\n' ' ')
	bfit=$(cd "$T/boot/uboot" && ls debian-*.itb | head -n 1)
	expect "the board device tree of the image (reserved memory: $nres) is accepted: FIT of $(stat -c %s "$T/boot/uboot/$bfit") bytes" sh -c "[ $rc = 0 ] && [ \"\$(echo $nres | wc -w)\" -le 3 ] && echo '$nres' | grep -q 'eightram@70000000' && [ \"$bfit \" != \"$fitr\" ]"
	echo "Debian FIT with the board device tree (kernel $REL): $(stat -c %s "$T/boot/uboot/$bfit") bytes; reserved-memory nodes: $nres" >> "$L/numbers.txt"
	cp "$D/test.dtb.keep" "$T/boot/dtb/test.dtb"
	intg eight-boot-sync > "$L/u-reserved-back.log" 2>&1 && ok "with the original device tree again: eight-boot-sync succeeds" || bad "eight-boot-sync with the original device tree again"

	log "U/corrupt: a FIT image that changed on the medium"
	local fit2
	fit2=$(cd "$T/boot/uboot" && ls debian-*.itb | head -n 1)
	mount -o remount,rw "$T/boot/uboot"
	printf 'X' | dd of="$T/boot/uboot/$fit2" bs=1 seek=20000000 conv=notrunc 2> /dev/null
	mount -o remount,ro "$T/boot/uboot"
	rc=0; intg eight-boot-sync --verify > "$L/u-corrupt.log" 2>&1 || rc=$?
	expect "--verify finds the changed byte (SHA256 MISMATCH, exit status 1)" sh -c "[ $rc = 1 ] && grep -q 'SHA256 MISMATCH' $L/u-corrupt.log"
	mount -o remount,rw "$T/boot/uboot"; rm -f "$T/boot/uboot/$fit2"; mount -o remount,ro "$T/boot/uboot"
	intg eight-boot-sync --verify > "$L/u-corrupt-fix.log" 2>&1 && ok "FIT deleted: the sync builds it again and --verify passes" || bad "sync after deleting the corrupt FIT"

	log "U/upgrade: apt dist-upgrade (trixie-updates, trixie-security)"
	local t0
	t0=$(date +%s)
	{
		intg apt-get -o Acquire::Retries=3 update
		intg apt-get -y -o Dpkg::Options::=--force-confold dist-upgrade
	} > "$L/u-upgrade.log" 2>&1 && ok "apt-get dist-upgrade: exit status 0" || bad "apt-get dist-upgrade"
	log "upgrade took $(($(date +%s) - t0)) s"
	grep -E 'eight-boot-sync:|eight-menu-guard:|eight-boot-trial:|eight-fw-setenv:|^Setting up linux-image|dkms.*(install|built)' "$L/u-upgrade.log" | cut -c1-240 | sed 's/^/    /'
	local kernels newrel
	kernels=$(cd "$T/boot" && ls vmlinuz-* | sed 's/^vmlinuz-//' | sort -V | tr '\n' ' ')
	newrel=$(echo "$kernels" | tr ' ' '\n' | grep -v "^$REL\$" | grep . | tail -n 1 || true)
	echo "    kernels now: $kernels"
	if [ -z "$newrel" ]; then
		bad "no newer kernel came with the upgrade (nothing newer than $REL in the suites?): the two-kernel case was not exercised"
	else
		echo "$newrel" > "$D/newrel"
		expect "two kernels installed: $REL and $newrel" test "$(echo "$kernels" | wc -w)" = 2
		expect "DKMS built mt7663s for $newrel" sh -c "ls $T/lib/modules/$newrel/updates/dkms/mt7663s.ko*"
		expect "DKMS built mt76 with the reorder fix for $newrel" sh -c "ls $T/lib/modules/$newrel/updates/dkms/mt76.ko* && grep -q '^mt76-reorder-fix: fix applied' $T/var/lib/dkms/mt76-reorder-fix/*/$newrel/*/log/make.log"
		expect "Debian menu: default l0 = $newrel" sh -c "grep -q '^default l0' $T/boot/extlinux/extlinux.conf && grep -A3 '^label l0' $T/boot/extlinux/extlinux.conf | grep -q \"vmlinuz-$newrel\""
		local san
		san=$(printf '%s' "$newrel" | tr -c 'A-Za-z0-9._-' '_')
		echo "    boot_b: $(bootb)"
		sed 's/^/      /' "$T/boot/uboot/extlinux/extlinux.conf"
		expect "boot_b: two Debian FIT images (new + old), stock-fitImage, extlinux.conf - nothing else" test "$(cd "$T/boot/uboot" && find . -type f | sed 's|^\./||' | sed 's/debian-.*\.itb/DEBIAN.itb/' | sort | tr '\n' ' ')" = "DEBIAN.itb DEBIAN.itb extlinux/extlinux.conf stock-fitImage "
		expect "boot_b menu: l0 = $newrel (default), l1 = $REL, then stock-fallback" sh -c "[ \"\$(sed -n 's/^label //p' $T/boot/uboot/extlinux/extlinux.conf | tr '\n' ' ')\" = 'l0 l1 stock-fallback ' ] && grep -A1 '^label l0' $T/boot/uboot/extlinux/extlinux.conf | grep -q \"kernel /debian-$san-\" && grep -q '^default l0' $T/boot/uboot/extlinux/extlinux.conf"
		intg eight-boot-sync --verify > "$L/u-verify2.log" 2>&1 && ok "eight-boot-sync --verify: both FIT images and stock-fitImage match" || bad "eight-boot-sync --verify after the upgrade"
		sed 's/^/    /' "$L/u-verify2.log"
		expect "eight-boot-trial notes the new default kernel as on trial and writes nothing to the U-Boot environment (installed system: boot_b_success stays 0, every boot of slot b is a trial)" sh -c "grep -q 'eight-boot-trial: new default kernel $newrel noted as trial pending' $L/u-upgrade.log && cmp -s $T/var/tmp/boot1.img $D/boot1.orig"
		{
			echo "after the upgrade (two kernels: $REL + $newrel):"
			for f in "$T"/boot/uboot/debian-*.itb "$T/boot/uboot/stock-fitImage"; do echo "  ${f##*/}: $(stat -c %s "$f") bytes"; done
			echo "  boot_b: $(df -k --output=size,used,avail "$T/boot/uboot" | tail -n 1 | awk '{printf "%d kB total, %d kB used, %d kB free", $1, $2, $3}')"
			echo "  with the hub's 12574388-byte stock-fitImage instead of the $(stat -c %s "$T/boot/uboot/stock-fitImage")-byte stand-in: $(($(df -k --output=avail "$T/boot/uboot" | tail -n 1) - (12574388 - $(stat -c %s "$T/boot/uboot/stock-fitImage")) / 1024)) kB free"
			echo "  rootfs_b: $(df -m --output=used,avail "$T" | tail -n 1 | awk '{printf "%d MB used, %d MB free", $1, $2}')"
		} | tee -a "$L/numbers.txt" | sed 's/^/    /'

		log "U/third: a third FIT while two are there (rebuilt initrd of the default kernel)"
		echo "# test" > "$T/etc/initramfs-tools/conf.d/eight-test"
		intg update-initramfs -u -k "$newrel" > "$L/u-third.log" 2>&1 || true
		grep 'eight-boot-sync' "$L/u-third.log" | sed 's/^/    /'
		rm -f "$T/etc/initramfs-tools/conf.d/eight-test"
		expect "still two Debian FIT images + stock-fitImage, in sync" sh -c "[ \"\$(ls $T/boot/uboot/debian-*.itb | wc -l)\" = 2 ] && [ -s $T/boot/uboot/stock-fitImage ]"
		intg eight-boot-sync --check > /dev/null 2>&1 && ok "--check: in sync" || bad "--check after the third FIT"

	fi
	expect "boot_b is mounted read-only again" sh -c "findmnt -no OPTIONS $T/boot/uboot | tr ',' '\n' | grep -qx ro"
	fsck_both u
	summary upgrade
}
fsck_both() { # $1 = log prefix
	leave
	attach
	enter_ram
	inr fsck.vfat -n "${LOOP}p6" > "$L/$1-fsck-vfat.log" 2>&1 && ok "fsck.vfat -n boot_b: clean after all of the above" || bad "fsck.vfat -n boot_b: $(tail -n 2 "$L/$1-fsck-vfat.log" | tr '\n' ' ')"
	inr e2fsck -fn "${LOOP}p7" > "$L/$1-e2fsck.log" 2>&1 && ok "e2fsck -fn rootfs_b: clean" || bad "e2fsck -fn rootfs_b: $(tail -n 2 "$L/$1-e2fsck.log" | tr '\n' ' ')"
	leave
}
phase_purge() {
	RESULTS=()
	[ -s "$D/newrel" ] || { echo "no second kernel: run 'upgrade' first" >&2; exit 1; }
	leave
	enter_target
	local T=$D/t newrel san
	newrel=$(cat "$D/newrel")
	san=$(printf '%s' "$newrel" | tr -c 'A-Za-z0-9._-' '_')
	if [ -e "$T/boot/vmlinuz-$REL" ]; then
		log "P/purge: removing the old kernel removes its FIT (postrm hook)"
		# (with its headers: they depend on "this image or its unsigned twin", and apt would
		# install the twin to keep them)
		intg apt-get -y purge "linux-image-$REL*" "linux-headers-$REL" > "$L/p-purge.log" 2>&1 || true
		grep -E 'eight-boot-sync:|eight-menu-guard:' "$L/p-purge.log" | cut -c1-200 | sed 's/^/    /'
		if [ -e "$T/boot/vmlinuz-$REL" ]; then
			bad "linux-image-$REL could not be purged (see p-purge.log)"
		else
			expect "boot_b: one Debian FIT ($newrel) + stock-fitImage; menu: l0, stock-fallback" sh -c "[ \"\$(ls $T/boot/uboot/debian-*.itb | wc -l)\" = 1 ] && ls $T/boot/uboot/debian-$san-*.itb && [ \"\$(sed -n 's/^label //p' $T/boot/uboot/extlinux/extlinux.conf | tr '\n' ' ')\" = 'l0 stock-fallback ' ]"
		fi
	else
		bad "linux-image-$REL is not installed any more"
	fi
	fsck_both p
	summary purge
}

# ---------------------------------------------------------------- U-Boot
UBOOT=/cache/uboot-2022.04/u-boot.bin
UL=$OUT/uboot-test
UBRC=0
envraw() { # the 4 KiB of the environment in the disk image
	dd if="$DISK" bs=4096 skip=$((ENVOFF / 4096)) count=1 status=none
}
envget() { # name ...: "name=value ... crc=ok|BAD" from the disk image
	envraw | python3 -c '
import struct, sys, zlib
d = sys.stdin.buffer.read()
env = dict(e.split(b"=", 1) for e in d[4:].split(b"\0\0")[0].split(b"\0") if b"=" in e)
out = ["%s=%s" % (n, env.get(n.encode(), b"?").decode()) for n in sys.argv[1:]]
out.append("crc=" + ("ok" if struct.unpack("<I", d[:4])[0] == zlib.crc32(d[4:]) else "BAD"))
print(" ".join(out))' "$@"
}
envrestore() { # the environment the disk image was made with
	[ -s "$D/env.orig" ] || envraw > "$D/env.orig"
	dd if="$D/env.orig" of="$DISK" bs=4096 seek=$((ENVOFF / 4096)) count=1 conv=notrunc status=none
}
envset() { # name value [name value ...]: with the real eight-fw-setenv, on the disk image
	enter_ram
	mkdir -p "$R/run/itest"
	[ -e "$R/run/itest/disk.img" ] || : > "$R/run/itest/disk.img"
	mountpoint -q "$R/run/itest/disk.img" || mount --bind "$DISK" "$R/run/itest/disk.img"
	printf '/run/itest/disk.img 0x%x 0x1000\n' "$ENVOFF" > "$R/run/itest/fw_env.disk"
	while [ $# -ge 2 ]; do
		if ! inr env EIGHT_FW_FORCE=1 EIGHT_FW_ENV_CONFIG=/run/itest/fw_env.disk EIGHT_BOOT_STATE=/run/itest/state \
			eight-fw-setenv "$1" "$2" >> "$UL/envset.log" 2>&1; then
			tail -n 6 "$UL/envset.log"
			echo "eight-fw-setenv $1 $2 failed" >&2
			return 1
		fi
		shift 2
	done
	sync
}
plan() { # the lines of /persistent/eight-test-plan (none = no plan)
	attach
	mkdir -p "$D/m"
	mount "${LOOP}p8" "$D/m"
	: > "$D/m/eight-test-plan"
	[ $# = 0 ] || printf '%s\n' "$@" > "$D/m/eight-test-plan"
	umount "$D/m"
}
bootb_do() { # run a command with boot_b of the image mounted read-write at $D/m
	attach
	mkdir -p "$D/m"
	mount -t vfat "${LOOP}p6" "$D/m"
	local rc=0
	"$@" || rc=$?
	umount "$D/m"
	return $rc
}
ubrun() { # $1 = case, $2 = time limit in seconds; console: $UL/$1.txt. Disk changes are not kept.
	leave
	local t0 raw="${UL:?}/${1:?}.raw"
	: > "$raw"
	: > "$UL/$1.rc"
	UBRC=0
	t0=$(date +%s)
	# shellcheck disable=SC2086
	{
		timeout "$2" qemu-system-aarch64 $MACH -nic none -device i6300esb $QDISK -snapshot -bios "$UBOOT" \
			-display none -monitor none -serial stdio < /dev/null 2> "$UL/$1.qemu-err" || echo $? > "$UL/$1.rc"
	} | python3 -u -c '
import sys, time
t0 = time.time()
raw = open(sys.argv[1], "wb")
tl = open(sys.argv[2], "w")
buf = b""
while True:
    b = sys.stdin.buffer.read1(65536)
    if not b:
        break
    raw.write(b)
    raw.flush()
    buf += b
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        tl.write("%7.1f  %s\n" % (time.time() - t0, line.decode("latin1").rstrip("\r")))
    tl.flush()
' "$raw" "$UL/$1.times" || true
	[ ! -s "$UL/$1.rc" ] || UBRC=$(cat "$UL/$1.rc")
	tr -d '\r' < "$raw" > "$UL/$1.txt"
	: > "$raw"
	log "$1: QEMU ended after $(($(date +%s) - t0)) s, exit status $UBRC (124 = stopped at the time limit)"
	grep -aE 'U-Boot 20|Loading Environment|bad CRC|Retry boot count|Cannot boot|Booting on|Saving Environment|Retrieving file|^append:|## Loading|Hash Integrity|Bad Data Hash|Uncompressing|Loading Ramdisk|Loading Device Tree|Loading fdt|Starting kernel|Linux version|eight-initrd:|EIGHT-TEST:|STOCK-STANDIN|^=> |SCRIPT FAILED|rror|annot|nable to|ailed|Skipping' "$UL/$1.txt" | cut -c1-300 | sed 's/^/    /' || true
}
has() { grep -aqE -- "$2" "$UL/$1.txt"; }
STANDIN_A='STOCK-STANDIN: .*cmdline=\[ ?root=PARTLABEL=rootfs_a rootwait\]'

uc_slot_a() {
	log "U-Boot/slot-a: the environment as the hub has it today ($(envget current_slot boot_a_success retry_boot_a boot_b_success retry_boot_b))"
	plan
	ubrun slot-a 600
	expect "slot-a: U-Boot reads the hub's environment (no CRC warning)" sh -c "grep -aq 'Loading Environment from MMC... OK' $UL/slot-a.txt && ! grep -aq 'bad CRC' $UL/slot-a.txt"
	expect "slot-a: the hub's bootcmd goes to boot_a and loads the vendor-style menu and /fitImage" sh -c "grep -aq 'Booting on boot_a' $UL/slot-a.txt && grep -aq 'Retrieving file: /extlinux/extlinux.conf' $UL/slot-a.txt && grep -aq 'Retrieving file: /fitImage' $UL/slot-a.txt"
	expect "slot-a: FIT hashes verified, kernel unpacked, device tree copied to 0x44000000" sh -c "[ \"\$(grep -ac 'Hash Integrity ... sha256+ OK' $UL/slot-a.txt)\" -ge 3 ] && grep -aq 'Uncompressing Kernel Image' $UL/slot-a.txt && grep -aqi 'Loading fdt from 0x[0-9a-f]* to 0x44000000' $UL/slot-a.txt"
	expect "slot-a: the stand-in vendor kernel runs with root=PARTLABEL=rootfs_a rootwait (from bootcmd_slot; the label has no append)" has slot-a "$STANDIN_A"
	expect "slot-a: nothing was saved to the environment; QEMU ended by power-off" sh -c "! grep -aq 'Saving Environment' $UL/slot-a.txt && [ $UBRC = 0 ]"
}
uc_exhausted() {
	envset current_slot b boot_b_success 0 retry_boot_b 0
	log "U-Boot/exhausted: $(envget current_slot boot_b_success retry_boot_b)"
	plan
	ubrun exhausted 600
	envrestore
	expect "exhausted: 'Cannot boot on slot b', current_slot saved as a, then boot_a" sh -c "grep -aq 'Cannot boot on slot b' $UL/exhausted.txt && grep -aq 'Saving Environment to MMC' $UL/exhausted.txt && grep -aq 'Booting on boot_a' $UL/exhausted.txt && ! grep -aq 'Booting on boot_b' $UL/exhausted.txt"
	expect "exhausted: the stand-in vendor kernel runs with root=PARTLABEL=rootfs_a" has exhausted "$STANDIN_A"
}
uc_bad_env() {
	envrestore
	printf 'X' | dd of="$DISK" bs=1 seek=$((ENVOFF + 200)) conv=notrunc status=none
	log "U-Boot/bad-env: $(envget current_slot)"
	plan
	ubrun bad-env 600
	envrestore
	expect "bad-env: U-Boot reports the bad CRC and uses its built-in environment" has bad-env 'bad CRC, using default environment'
	expect "bad-env: ... which boots slot a: the stand-in vendor kernel runs with root=PARTLABEL=rootfs_a" sh -c "grep -aq 'Booting on boot_a' $UL/bad-env.txt && grep -aqE '$STANDIN_A' $UL/bad-env.txt"
}
flip() { # $1 = file, $2 = offset: invert one byte
	python3 - "$1" "$2" << 'PY'
import sys
with open(sys.argv[1], "r+b") as f:
    f.seek(int(sys.argv[2])); b = f.read(1); f.seek(int(sys.argv[2])); f.write(bytes([b[0] ^ 0xFF]))
PY
}
uc_corrupt_fit() {
	envset current_slot b boot_b_success 0 retry_boot_b 3
	local fit off before
	attach
	mkdir -p "$D/m"
	mount -t vfat "${LOOP}p6" "$D/m"
	fit=$(awk '$1 == "default" { d = $2 } $1 == "label" { l = $2 } $1 == "kernel" && l == d { print $2; exit }' "$D/m/extlinux/extlinux.conf")
	before=$(sha256sum < "$D/m$fit" | cut -d' ' -f1)
	off=$(($(stat -c %s "$D/m$fit") - 2 * 1048576))
	flip "$D/m$fit" "$off"
	umount "$D/m"
	log "U-Boot/corrupt-fit: one byte of $fit changed at offset $off (inside the ramdisk); $(envget current_slot boot_b_success retry_boot_b)"
	plan
	ubrun corrupt-fit 600
	envrestore
	attach
	mount -t vfat "${LOOP}p6" "$D/m"
	flip "$D/m$fit" "$off"
	[ "$(sha256sum < "$D/m$fit" | cut -d' ' -f1)" = "$before" ] || bad "corrupt-fit: could not restore $fit on the disk image"
	umount "$D/m"
	expect "corrupt-fit: U-Boot loads the Debian FIT and rejects it (bad hash), without starting a kernel from it" sh -c "grep -aq 'Retrieving file: /debian-' $UL/corrupt-fit.txt && grep -aq 'Bad Data Hash' $UL/corrupt-fit.txt && ! grep -aq 'EIGHT-TEST' $UL/corrupt-fit.txt"
	expect "corrupt-fit: it goes on to the last label: /stock-fitImage with append root=PARTLABEL=rootfs_a rootwait" sh -c "grep -aq 'Retrieving file: /stock-fitImage' $UL/corrupt-fit.txt && grep -aq '^append: root=PARTLABEL=rootfs_a rootwait' $UL/corrupt-fit.txt"
	expect "corrupt-fit: the stand-in vendor kernel runs with root=PARTLABEL=rootfs_a (not left at the U-Boot prompt)" has corrupt-fit "$STANDIN_A"
}
uc_no_conf() {
	envset current_slot b boot_b_success 0 retry_boot_b 3
	bootb_do mv "$D/m/extlinux/extlinux.conf" "$D/m/extlinux/extlinux.away"
	log "U-Boot/no-conf: boot_b without extlinux.conf; $(envget current_slot boot_b_success retry_boot_b)"
	plan
	ubrun no-conf 90
	envrestore
	bootb_do mv "$D/m/extlinux/extlinux.away" "$D/m/extlinux/extlinux.conf"
	expect "no-conf: U-Boot goes to boot_b, cannot read the menu, starts no kernel and stays at its prompt (stopped by the time limit)" sh -c "grep -aq 'Booting on boot_b' $UL/no-conf.txt && ! grep -aq 'Starting kernel' $UL/no-conf.txt && grep -aq '^=> ' $UL/no-conf.txt && [ $UBRC = 124 ]"
}
debian_checks() { # $1 = case, $2 = kernel release, $3 = number of Debian boots
	local san relre
	san=$(printf '%s' "$2" | tr -c 'A-Za-z0-9._-' '_')
	relre=$(printf '%s' "$2" | sed 's/[.+]/\\&/g')
	expect "$1: U-Boot loads the Debian FIT of $2 from boot_b, verifies the three sha256 hashes, unpacks the kernel, moves the ramdisk" sh -c "grep -aq 'Retrieving file: /debian-$san-' $UL/$1.txt && [ \"\$(grep -ac 'Hash Integrity ... sha256+ OK' $UL/$1.txt)\" -ge $((3 * $3)) ] && grep -aq 'Uncompressing Kernel Image' $UL/$1.txt && grep -aq 'Loading Ramdisk to' $UL/$1.txt"
	expect "$1: the kernel command line is exactly the menu's append line (U-Boot's own bootargs are replaced)" has "$1" "EIGHT-TEST: kernel $relre cmdline=\[root=PARTLABEL=rootfs_b rootwait [^]]*\]"
	expect "$1: Debian reaches multi-user (state=running) on rootfs_b, /boot/uboot read-only, /persistent read-write, no failed units ($3 boot(s))" sh -c "[ \"\$(grep -ac 'EIGHT-TEST: state=running' $UL/$1.txt)\" = $3 ] && [ \"\$(grep -ac 'EIGHT-TEST: root: /dev/mmcblk0p7 ext4 rw' $UL/$1.txt)\" = $3 ] && [ \"\$(grep -ac 'EIGHT-TEST: boot-uboot: /dev/mmcblk0p6 vfat ro' $UL/$1.txt)\" = $3 ] && [ \"\$(grep -ac 'EIGHT-TEST: failed-units: \[\]' $UL/$1.txt)\" = $3 ] && [ \"\$(grep -ac 'EIGHT-TEST: persist-write: ok root-write: ok' $UL/$1.txt)\" = $3 ]"
	expect "$1: the initrd took the watchdog over before anything else" sh -c "[ \"\$(grep -ac 'eight-initrd: mtk_wdt' $UL/$1.txt)\" -ge $3 ]"
}
uc_trial_fallback() {
	envset current_slot b boot_b_success 0 retry_boot_b 1
	log "U-Boot/trial-fallback: $(envget current_slot boot_b_success retry_boot_b); Debian will reboot without giving the retries back"
	plan "reboot"
	ubrun trial-fallback 2400
	envrestore
	plan
	expect "trial-fallback: first boot: U-Boot counts retry_boot_b down to 0, saves it, goes to boot_b" sh -c "grep -aq 'Retry boot count on slot b: 0' $UL/trial-fallback.txt && grep -aq 'Booting on boot_b' $UL/trial-fallback.txt"
	debian_checks trial-fallback "$REL" 1
	expect "trial-fallback: Debian sees through fw_printenv what U-Boot saved (current_slot=b boot_b_success=0 retry_boot_b=0)" has trial-fallback 'EIGHT-TEST: uboot-env: current_slot=b boot_b_success=0 retry_boot_b=0'
	expect "trial-fallback: after the reboot U-Boot says 'Cannot boot on slot b' and boots slot a: the stand-in vendor kernel runs" sh -c "[ \"\$(grep -ac 'U-Boot 2022.04' $UL/trial-fallback.txt)\" = 2 ] && grep -aq 'Cannot boot on slot b' $UL/trial-fallback.txt && grep -aq 'Booting on boot_a' $UL/trial-fallback.txt && grep -aqE '$STANDIN_A' $UL/trial-fallback.txt && [ $UBRC = 0 ]"
}
uc_healthy() {
	envset current_slot b boot_b_success 0 retry_boot_b 3
	log "U-Boot/healthy: $(envget current_slot boot_b_success retry_boot_b); Debian gives the retries back and reboots; again, then powers off"
	plan "refill reboot" "refill poweroff"
	ubrun healthy 3600
	envrestore
	plan
	expect "healthy: two boots, each time U-Boot counts 3 -> 2 and goes to boot_b; never 'Cannot boot'" sh -c "[ \"\$(grep -ac 'U-Boot 2022.04' $UL/healthy.txt)\" = 2 ] && [ \"\$(grep -ac 'Retry boot count on slot b: 2' $UL/healthy.txt)\" = 2 ] && [ \"\$(grep -ac 'Booting on boot_b' $UL/healthy.txt)\" = 2 ] && ! grep -aq 'Cannot boot' $UL/healthy.txt && ! grep -aq 'Booting on boot_a' $UL/healthy.txt"
	debian_checks healthy "$REL" 2
	expect "healthy: in each boot eight-fw-setenv puts retry_boot_b back to 3 (exit status 0), and U-Boot reads that on the next boot" sh -c "[ \"\$(grep -ac 'EIGHT-TEST: refill: eight-fw-setenv exit status 0 0; uboot-env now: current_slot=b boot_b_success=0 retry_boot_b=3' $UL/healthy.txt)\" = 2 ] && [ \"\$(grep -ac 'EIGHT-TEST: uboot-env: current_slot=b boot_b_success=0 retry_boot_b=2' $UL/healthy.txt)\" = 2 ] && [ $UBRC = 0 ]"
}
uc_upgraded() {
	local newrel
	newrel=$(cat "$D/newrel")
	envset current_slot b boot_b_success 0 retry_boot_b 3
	log "U-Boot/upgraded: the disk after the kernel upgrade; $(envget current_slot boot_b_success retry_boot_b)"
	plan "refill poweroff"
	ubrun upgraded 2400
	envrestore
	plan
	expect "upgraded: U-Boot counts 3 -> 2 and goes to boot_b" sh -c "grep -aq 'Retry boot count on slot b: 2' $UL/upgraded.txt && grep -aq 'Booting on boot_b' $UL/upgraded.txt"
	debian_checks upgraded "$newrel" 1
	expect "upgraded: the boot gives the retries back and powers off" sh -c "grep -aq 'EIGHT-TEST: refill: eight-fw-setenv exit status 0 0; uboot-env now: current_slot=b boot_b_success=0 retry_boot_b=3' $UL/upgraded.txt && [ $UBRC = 0 ]"
}
phase_uboot() {
	RESULTS=()
	[ -f "$DISK" ] || { echo "no disk image: run 'install' first" >&2; exit 1; }
	[ -s "$UBOOT" ] || { echo "no $UBOOT: run image/install-test.sh uboot-build" >&2; exit 1; }
	mkdir -p "$UL"
	leave
	: > "$UL/envset.log"
	envrestore
	log "U-Boot: $(strings "$UBOOT" | grep -m1 'U-Boot 20'), $(stat -c %s "$UBOOT") bytes; environment in the image: $(envget current_slot boot_a_success retry_boot_a boot_b_success retry_boot_b)"
	local cases=("$@") c two=
	attach
	mkdir -p "$D/m"
	mount -o ro "${LOOP}p6" "$D/m"
	[ "$(find "$D/m" -maxdepth 1 -name 'debian-*.itb' | wc -l)" = 2 ] && two=1
	log "boot_b of the image: $(cd "$D/m" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')"
	umount "$D/m"
	leave
	if [ ${#cases[@]} = 0 ]; then
		if [ -n "$two" ] && [ -s "$D/newrel" ]; then cases=(upgraded); else cases=(slot-a exhausted bad-env corrupt-fit no-conf trial-fallback healthy); fi
	fi
	for c in "${cases[@]}"; do
		case "$c" in
		slot-a) uc_slot_a ;;
		exhausted) uc_exhausted ;;
		bad-env) uc_bad_env ;;
		corrupt-fit) uc_corrupt_fit ;;
		no-conf) uc_no_conf ;;
		trial-fallback) uc_trial_fallback ;;
		healthy) uc_healthy ;;
		upgraded) uc_upgraded ;;
		*) echo "unknown U-Boot case $c" >&2; exit 2 ;;
		esac
	done
	envrestore
	leave
	expect "the disk image's environment is the original again" sh -c "dd if=$DISK bs=4096 skip=$((ENVOFF / 4096)) count=1 status=none | cmp -s - $D/env.orig"
	L=$UL summary "uboot-$(echo "${cases[*]}" | tr ' ' '+')"
}

case "${1:-all}" in
disk) phase_disk ;;
install) phase_install ;;
boot) phase_boot ;;
upgrade) phase_upgrade ;;
purge) phase_purge ;;
uboot)
	shift
	phase_uboot "$@"
	;;
all)
	rc=0
	phase_disk || rc=1
	phase_install || rc=1
	phase_boot || rc=1
	phase_uboot || rc=1
	phase_upgrade || rc=1
	phase_uboot upgraded || rc=1
	phase_purge || rc=1
	exit $rc
	;;
clean)
	leave
	find "$D" -mindepth 1 -delete 2> /dev/null || true
	rmdir "$D" 2> /dev/null || true
	;;
*)
	sed -n '2,/^#   \/install/p' "$0" | sed 's/^# \{0,1\}//'
	exit 2
	;;
esac
