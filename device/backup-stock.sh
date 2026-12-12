#!/bin/bash
# Runs ON THE HUB while the stock OS is up (hub.sh 'bash -s' < backup-stock.sh).
# Saves, under /persistent/eight-backup, everything a Debian install in slot b overwrites
# (boot_b, rootfs_b, the U-Boot environment) plus the small areas nothing here ever writes
# (bootloaders, recovery, firmware, boot_a, partition table), so the hub can be put back
# exactly as it was. Reads the eMMC, writes only that directory. rootfs_a is the running root
# and is not imaged here (image it from the other slot, where it is not mounted).
#
# Each image NAME.img.gz has NAME.img.sha256 next to it: the sha256 of the uncompressed image,
# taken while it was read. Every archive is read back and compared before the run counts as good.
set -euo pipefail
B=/persistent/eight-backup
grep -q "Eight Layer" /etc/os-release || { echo "not the stock OS"; exit 1; }
mkdir -p "$B"; chmod 700 "$B"
cd "$B"
log() { echo "$(date -u +%T) $*"; }
part() { # label -> device
	for d in /sys/class/block/mmcblk0p*; do
		if [ "$(sed -n 's/^PARTNAME=//p' "$d/uevent")" = "$1" ]; then echo "/dev/$(basename "$d")"; return; fi
	done
	return 1
}
need=$((5 * 1024 * 1024))
[ "$(df -k "$B" | tail -1 | awk '{print $4}')" -gt "$need" ] || { echo "less than 5 GiB free on /persistent"; exit 1; }

log "environment and partition table"
fw_printenv > uboot-env.txt
for d in /sys/class/block/mmcblk0*; do
	n=$(basename "$d")
	echo "$n $(sed -n 's/^PARTNAME=//p' "$d/uevent") start=$(cat "$d/start" 2> /dev/null || echo -) sectors=$(cat "$d/size")"
done > partitions.txt
total=$(cat /sys/class/block/mmcblk0/size)
dd if=/dev/mmcblk0 of=gpt-head.bin bs=512 count=34 status=none
dd if=/dev/mmcblk0 of=gpt-tail.bin bs=512 skip=$((total - 33)) count=33 status=none

image() { # name device
	local name=$1 dev=$2 want got
	log "$name <- $dev ($(($(cat /sys/class/block/"$(basename "$dev")"/size) / 2048)) MiB)"
	dd if="$dev" bs=4M status=none | tee >(sha256sum | cut -d' ' -f1 > "$name.img.sha256.tmp") | gzip -1 > "$name.img.gz.tmp"
	sync
	# the hash file is written by a subshell: wait for it to be complete
	for _ in 1 2 3 4 5 6 7 8 9 10; do [ "$(wc -c < "$name.img.sha256.tmp")" -ge 64 ] && break; sleep 1; done
	want=$(cat "$name.img.sha256.tmp")
	got=$(gzip -dc "$name.img.gz.tmp" | sha256sum | cut -d' ' -f1)
	[ -n "$want" ] && [ "$want" = "$got" ] || { echo "VERIFY FAILED $name: read $want, archive $got"; exit 1; }
	mv "$name.img.sha256.tmp" "$name.img.sha256"
	mv "$name.img.gz.tmp" "$name.img.gz"
	log "$name ok: $(du -m "$name.img.gz" | cut -f1) MiB compressed, sha256 ${want%"${want#????????????}"}..."
}
image boot0 /dev/mmcblk0boot0
image boot1 /dev/mmcblk0boot1
image bootloaders "$(part bootloaders)"
image boot_b "$(part boot_b)"
image boot_a "$(part boot_a)"
image recovery "$(part recovery)"
image firmware "$(part firmware)"
image rootfs_b "$(part rootfs_b)"
sync
log "DONE: $(du -sm "$B" | cut -f1) MiB in $B, $(df -m "$B" | tail -1 | awk '{print $4}') MiB left on /persistent"
ls -la "$B" | awk 'NR>1 {print $5, $9}'
