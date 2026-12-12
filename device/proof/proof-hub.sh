#!/bin/bash
# Runs ON THE HUB under the stock OS. Stages and arms the proof boot (see ./init).
#
#   proof-hub.sh stage <proof.itb> <sha256>   write the proof image and a boot menu to boot_b
#   proof-hub.sh arm                          select slot b for exactly one attempt
#   proof-hub.sh status                       slot variables, what booted, how
#
# Writes: the boot_b partition (stage) and three U-Boot variables (arm). Nothing else.
# Needs the backup from backup-stock.sh, so both can be put back.
set -euo pipefail
B=/persistent/eight-backup
M=/tmp/eight-bootb
MA=/tmp/eight-boota
part() {
	for d in /sys/class/block/mmcblk0p*; do
		if [ "$(sed -n 's/^PARTNAME=//p' "$d/uevent")" = "$1" ]; then echo "/dev/$(basename "$d")"; return; fi
	done
	return 1
}
stock() { grep -q "Eight Layer" /etc/os-release || { echo "REFUSED: not the stock OS"; exit 1; }; }
env1() { fw_printenv -n "$1" 2> /dev/null || echo "(unset)"; }

case "${1:-}" in
stage)
	stock
	itb=$2 want=$3
	[ "$(sha256sum "$itb" | cut -d' ' -f1)" = "$want" ] || { echo "REFUSED: upload does not match its sha256"; exit 1; }
	for n in boot_b boot1; do [ -s "$B/$n.img.gz" ] && [ -s "$B/$n.img.sha256" ] || { echo "REFUSED: no backup of $n"; exit 1; }; done
	[ "$(env1 current_slot)" = a ] || { echo "REFUSED: current_slot is not a"; exit 1; }
	pb=$(part boot_b) pa=$(part boot_a)
	mkdir -p "$M" "$MA"
	mountpoint -q "$M" && umount "$M"; mountpoint -q "$MA" && umount "$MA"
	mount -t vfat -o ro "$pa" "$MA"
	mount -t vfat -o rw "$pb" "$M"
	echo "boot_b before:"; (cd "$M" && find . -type f -exec ls -la {} + | awk '{print "  " $5, $9}')
	cp "$itb" "$M/proof.itb"
	cp "$MA/fitImage" "$M/stock-fitImage"
	mkdir -p "$M/extlinux"
	[ -e "$M/extlinux/extlinux.conf.stock" ] || cp "$M/extlinux/extlinux.conf" "$M/extlinux/extlinux.conf.stock"
	{
		echo "default proof"
		echo "label proof"
		echo "   kernel /proof.itb"
		echo "   append panic=10 iomem=relaxed rdinit=/init"
		echo "label stock-fallback"
		echo "   kernel /stock-fitImage"
		echo "   append root=PARTLABEL=rootfs_a rootwait"
	} > "$M/extlinux/extlinux.new"
	sync
	mv "$M/extlinux/extlinux.new" "$M/extlinux/extlinux.conf"
	sync
	sa=$(sha256sum "$MA/fitImage" | cut -d' ' -f1)
	umount "$M"; umount "$MA"
	# read everything back from the device after a fresh mount
	mount -t vfat -o ro "$pb" "$M"
	ok=1
	[ "$(sha256sum "$M/proof.itb" | cut -d' ' -f1)" = "$want" ] || { echo "VERIFY FAILED: proof.itb"; ok=0; }
	[ "$(sha256sum "$M/stock-fitImage" | cut -d' ' -f1)" = "$sa" ] || { echo "VERIFY FAILED: stock-fitImage"; ok=0; }
	echo "boot_b after:"; (cd "$M" && find . -type f -exec ls -la {} + | awk '{print "  " $5, $9}')
	echo "menu:"; sed 's/^/  | /' "$M/extlinux/extlinux.conf"
	df -m "$M" | tail -1 | awk '{print "boot_b free MiB: " $4}'
	umount "$M"
	[ $ok = 1 ] && echo "STAGED OK" || { echo "STAGE FAILED"; exit 1; }
	;;
arm)
	stock
	[ "$(env1 current_slot)" = a ] || { echo "REFUSED: current_slot is not a"; exit 1; }
	fw_printenv > /tmp/eight-env-before-proof.txt
	# libubootenv's fw_setenv takes name/value pairs and stores them in one write
	fw_setenv current_slot b boot_b_success 0 retry_boot_b 1
	got="$(env1 current_slot) $(env1 boot_b_success) $(env1 retry_boot_b) $(env1 boot_a_success)"
	[ "$got" = "b 0 1 1" ] || { echo "READ-BACK WRONG: $got (wanted b 0 1 1)"; exit 1; }
	n=$(fw_printenv | wc -l)
	[ "$n" = "$(wc -l < /tmp/eight-env-before-proof.txt)" ] || { echo "READ-BACK WRONG: variable count changed to $n"; exit 1; }
	fw_printenv -n bootcmd > /dev/null || { echo "READ-BACK WRONG: bootcmd missing"; exit 1; }
	echo "ARMED: slot b, one attempt (boot_b_success=0 retry_boot_b=1)"
	;;
status)
	echo "os: $(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | tr -d '"') kernel $(uname -r) up $(cut -d' ' -f1 /proc/uptime)s"
	echo "cmdline: [$(cat /proc/cmdline)]"
	echo "slot: current_slot=$(env1 current_slot) boot_a_success=$(env1 boot_a_success) retry_boot_a=$(env1 retry_boot_a) boot_b_success=$(env1 boot_b_success) retry_boot_b=$(env1 retry_boot_b) force_recovery=$(env1 force_recovery)"
	;;
*)
	echo "usage: $0 stage <proof.itb> <sha256> | arm | status"; exit 2
	;;
esac
