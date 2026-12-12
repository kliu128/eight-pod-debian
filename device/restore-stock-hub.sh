#!/bin/bash
# Runs ON THE HUB while the stock OS is up (restore-stock.sh sends or uploads it).
# Puts slot b back to what backup-stock.sh saved before Debian was installed.
#
#   plan     checks only: what would be written. Fast, reads nothing big.
#   verify   plan, then read both archives and compare them with the recorded sha256 and
#            with the size of the partition they belong to. Writes nothing.
#   write    verify, then write boot_b and rootfs_b from the archives and read both back.
#
# The only things ever written are the two partitions labelled boot_b and rootfs_b (and,
# for verify/write, small scratch files next to this script). Not the U-Boot environment,
# not slot a, not the boot loaders, not /persistent.
# Refuses unless: this is the stock OS, running from rootfs_a, with current_slot=a, and
# neither target partition is mounted.
set -euo pipefail
MODE=${1:-plan}
B=${EIGHT_BACKUP_DIR:-/persistent/eight-backup}
T=${EIGHT_RESTORE_WORK:-/tmp/eight}
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

log() { echo "$(date -u +%T) $*"; }
fail() {
	echo "RESULT: FAILED - $*"
	exit 1
}
part() { # partition label -> device
	local d
	for d in /sys/class/block/mmcblk0p*; do
		if [ "$(sed -n 's/^PARTNAME=//p' "$d/uevent")" = "$1" ]; then
			echo "/dev/$(basename "$d")"
			return 0
		fi
	done
	return 1
}
bytes() { echo $(($(cat "/sys/class/block/$(basename "$1")/size") * 512)); }

case "$MODE" in plan | verify | write) ;; *) echo "usage: restore-stock-hub.sh plan|verify|write" >&2; exit 2 ;; esac

# ---------------------------------------------------------------- checks
grep -q "Eight Layer" /etc/os-release 2> /dev/null || fail "this is not the stock OS (run it after to-stock.sh and a reboot)"
ROOTA=$(part rootfs_a) || fail "no partition labelled rootfs_a"
[ "$(mountpoint -d /)" = "$(cat "/sys/class/block/$(basename "$ROOTA")/dev")" ] || fail "the running root is not rootfs_a ($ROOTA)"
CS=$(fw_printenv -n current_slot 2> /dev/null || true)
# (the stock OS can be running with current_slot=b: U-Boot's stock-fallback entry of slot b)
[ "$CS" = a ] || fail "current_slot is '$CS', not a: U-Boot would boot slot b next. Point it at the stock OS first (to-stock.sh --yes), then run this again"
NAMES="boot_b rootfs_b"
declare -A DEV WANT
for n in $NAMES; do
	d=$(part "$n") || fail "no partition labelled $n"
	[ "$d" != "$ROOTA" ] || fail "$n resolves to the running root"
	! grep -q "^$d " /proc/mounts || fail "$d ($n) is mounted: unmount it first"
	[ -s "$B/$n.img.gz" ] || fail "no $B/$n.img.gz"
	w=$(tr -d ' \n' < "$B/$n.img.sha256" 2> /dev/null || true)
	[[ "$w" =~ ^[0-9a-f]{64}$ ]] || fail "$B/$n.img.sha256 does not hold a sha256"
	DEV[$n]=$d
	WANT[$n]=$w
done
log "the stock OS on rootfs_a ($ROOTA), current_slot=a"
for n in $NAMES; do
	log "$([ "$MODE" = write ] && echo 'WILL WRITE' || echo 'would write') ${DEV[$n]} ($n, $(($(bytes "${DEV[$n]}") / 1048576)) MiB) <- $B/$n.img.gz ($(($(wc -c < "$B/$n.img.gz") / 1048576)) MiB, image sha256 ${WANT[$n]:0:12}...)"
done
log "nothing else is written: not the U-Boot environment, not slot a, not the boot loaders"
if [ "$MODE" = plan ]; then
	echo "RESULT: PLAN OK - restore-stock.sh --verify reads the archives, restore-stock.sh --yes writes"
	exit 0
fi

# ---------------------------------------------------------------- one run at a time
mkdir -p "$T"
if ! mkdir "$T/restore.lock" 2> /dev/null; then
	fail "another run holds $T/restore.lock (remove that directory if none is running)"
fi
trap 'rmdir "$T/restore.lock" 2> /dev/null || true' EXIT

# ---------------------------------------------------------------- verify the archives
for n in $NAMES; do
	log "reading $n.img.gz ..."
	got=$(gzip -dc "$B/$n.img.gz" | tee >(wc -c > "$T/restore.$n.size") | sha256sum | cut -d' ' -f1)
	for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$T/restore.$n.size" ] && break; sleep 1; done
	size=$(tr -d ' \n' < "$T/restore.$n.size")
	[ "$got" = "${WANT[$n]}" ] || fail "$n.img.gz unpacks to sha256 $got, the backup recorded ${WANT[$n]}"
	[ "$size" = "$(bytes "${DEV[$n]}")" ] || fail "$n.img.gz unpacks to $size bytes, ${DEV[$n]} has $(bytes "${DEV[$n]}")"
	log "$n.img.gz ok: sha256 and size match"
done
if [ "$MODE" = verify ]; then
	echo "RESULT: VERIFIED - both archives are intact and fit their partitions; nothing was written"
	exit 0
fi

# ---------------------------------------------------------------- write and read back
for n in $NAMES; do
	d=${DEV[$n]}
	! grep -q "^$d " /proc/mounts || fail "$d ($n) got mounted meanwhile"
	log "writing $d ($n) ..."
	gzip -dc "$B/$n.img.gz" | dd of="$d" bs=4M iflag=fullblock conv=fsync status=none || fail "writing $d failed: $n is INCOMPLETE, run this again"
	sync
	blockdev --flushbufs "$d" 2> /dev/null || true
	log "reading $d back ..."
	got=$(dd if="$d" bs=4M status=none | sha256sum | cut -d' ' -f1)
	[ "$got" = "${WANT[$n]}" ] || fail "$d reads back as sha256 $got, expected ${WANT[$n]}: $n is NOT restored, run this again"
	log "$n restored and read back: sha256 ${got:0:12}..."
done
echo "RESULT: RESTORED - boot_b and rootfs_b are the vendor images again (U-Boot variables untouched: $(fw_printenv current_slot boot_b_success retry_boot_b 2> /dev/null | tr '\n' ' '))"
