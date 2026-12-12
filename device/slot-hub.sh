#!/bin/sh
# Runs ON THE HUB, on either OS (slot-status.sh, to-stock.sh and to-debian.sh send it over
# ssh: hub.sh 'sh -s -- <command> [options]' < slot-hub.sh).
#
#   status                       what runs, the U-Boot slot variables, what boots next, backups
#   to-stock  [--yes] [--reboot]            next boot: the stock OS    (current_slot=a)
#   to-debian [--yes] [--reboot] [--force]  next boot: Debian in slot b (retry_boot_b=3,
#                                           boot_b_success=0, current_slot=b)
#             --once (from the stock OS only): retry_boot_b=1, a single attempt. For the
#             first boot of a new install: one failed boot and U-Boot is back on slot a.
# Without --yes nothing is written: the command shows what it would write.
#
# Which OS is running is read from the system itself (/etc/eight-installed, /etc/os-release,
# the kernel, the root partition), never from current_slot. The two can differ:
#   - the vendor U-Boot tries the other entries of a slot's menu when the default one does
#     not load. Slot b's menu ends with "stock-fallback" (the vendor kernel with rootfs_a),
#     so the stock OS can be running while current_slot=b and retry_boot_b has been counted
#     down. status says so; to-stock and to-debian work from that state like from any other.
#   - Debian started by kexec from the stock OS runs while current_slot=a.
# (U-Boot also leaves its 16 s watchdog running when it starts a kernel: a kernel that hangs
# early is reset and that boot has been counted against retry_boot_b.)
#
# On the installed Debian the writes are done by eight-slot (through eight-fw-setenv). On
# the stock OS they are done with the vendor's own fw_setenv in ONE call (one write of the
# environment for all variables), then every variable is read back and the rest of the
# environment is compared with what it was. Before a write on the stock OS the environment
# must be the one this script knows: stored CRC correct (fw_setenv would otherwise write
# its built-in defaults over it), the vendor's slot logic present, sane values. If not,
# nothing is written. Only current_slot, retry_boot_b and boot_b_success are ever written.
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
CMD=${1:-status}
[ $# -gt 0 ] && shift
YES= REBOOT= FORCE= ONCE=
for a in "$@"; do
	case "$a" in
	--yes) YES=1 ;;
	--reboot) REBOOT=1 ;;
	--force) FORCE=1 ;;
	--once) ONCE=1 ;;
	*) echo "unknown option $a" >&2; exit 2 ;;
	esac
done
RETRIES=3
BACKUP=/persistent/eight-backup
# tests only: a directory that stands for the mounted boot_b (no mount, no rootfs_b check)
TEST_BOOTB=${EIGHT_SLOT_TEST_BOOTB:-}

# (never fails: a result must not depend on whether a message could be printed, e.g. when
# the ssh session has gone away)
say() {
	echo "$*" 2> /dev/null
	return 0
}
die() {
	echo "REFUSED: $*" >&2
	exit 1
}

# ---------------------------------------------------------------- what is running
if [ -e /etc/eight-installed ]; then
	OS=debian
elif grep -q "Eight Layer" /etc/os-release 2> /dev/null; then
	OS=stock
elif grep -q '^ID=debian' /etc/os-release 2> /dev/null; then
	OS=debian-ram
else
	OS=unknown
fi
osname() {
	case "$OS" in
	debian) echo "Debian, installed" ;;
	stock) echo "the stock OS" ;;
	debian-ram) echo "Debian from RAM (test system; a reset boots the stock OS)" ;;
	*) echo "an unknown system" ;;
	esac
}
rootpart() { # label and device of the running root
	mm=$(mountpoint -d / 2> /dev/null) || { echo "unknown"; return; }
	for d in /sys/class/block/*; do
		[ "$(cat "$d/dev" 2> /dev/null)" = "$mm" ] || continue
		l=$(sed -n 's/^PARTNAME=//p' "$d/uevent" 2> /dev/null)
		echo "${l:-no label} (${d##*/})"
		return
	done
	echo "not a partition ($mm)"
}

# ---------------------------------------------------------------- the U-Boot environment
get() { fw_printenv -n "$1" 2> /dev/null; }
readvars() {
	CS=$(get current_slot) SA=$(get boot_a_success) RA=$(get retry_boot_a)
	SB=$(get boot_b_success) RB=$(get retry_boot_b) FR=$(get force_recovery)
	[ -n "$CS" ]
}
num() { case "$1" in '' | *[!0-9]*) return 1 ;; esac; }
predict() { # same logic as the vendor's distro_bootcmd / find_slot / check_<x>_slot
	if [ "$FR" = 1 ]; then echo "recovery (force_recovery=1)"; return; fi
	cur=$CS
	case "$cur" in a) other=b ;; *) cur=b; other=a ;; esac
	for s in $cur $other; do
		if [ "$s" = a ]; then ok=$SA rt=$RA name="stock"; else ok=$SB rt=$RB name="Debian"; fi
		sw=
		[ "$s" = "$cur" ] || sw="; current_slot is rewritten to $s (slot $cur is out of retries)"
		if [ "$ok" != 0 ]; then echo "slot $s ($name), marked good$sw"; return; fi
		if num "$rt" && [ "$rt" -gt 0 ]; then echo "slot $s ($name) as a trial: retry_boot_$s $rt -> $((rt - 1))$sw"; return; fi
	done
	echo "recovery (neither slot is bootable)"
}
showvars() { # $1 = prefix
	echo "$1current_slot=$CS boot_a_success=$SA retry_boot_a=$RA boot_b_success=$SB retry_boot_b=$RB force_recovery=${FR:-unset}"
	echo "$1next boot: $(predict)"
}
# Stock OS only: the stock OS runs, yet U-Boot's current_slot is b. Explain which of the
# ways into that state this is. Sets FALLBACK=1 when this boot came through slot b's menu.
FALLBACK=
slotnote() { # $1 = prefix; needs readvars
	[ "$OS" = stock ] && [ "$CS" = b ] || return 0
	if [ "$SB" = 0 ] && num "$RB" && [ "$RB" -lt "$RETRIES" ]; then
		FALLBACK=1
		echo "$1NOTE: the stock OS is running although current_slot=b. U-Boot went to slot b for this"
		echo "$1  boot (retry_boot_b is down to $RB), the Debian entry of its menu did not load, and it"
		echo "$1  took the menu's last entry, stock-fallback: the vendor kernel with the stock root."
		echo "$1  Each boot like this costs one retry; at 0 U-Boot sets current_slot=a by itself."
	elif [ "$SB" != 0 ]; then
		FALLBACK=1
		echo "$1NOTE: the stock OS is running although current_slot=b, and slot b is marked good"
		echo "$1  (boot_b_success=$SB), so U-Boot does not count its boots. If this boot came through"
		echo "$1  slot b's stock-fallback entry, every boot will, until current_slot is a again."
	else
		echo "$1NOTE: the stock OS is running and current_slot=b with all $RETRIES retries: the switch to"
		echo "$1  Debian was written during this boot and takes effect at the next reboot."
	fi
	echo "$1  kernel arguments of this boot: $(cut -c1-160 /proc/cmdline)"
	echo "$1  to-stock.sh --yes points U-Boot at slot a again; to-debian.sh --yes gives slot b its retries back."
}
# Stock OS: is the stored environment intact and the one this script knows?
env_known() {
	[ -r /etc/fw_env.config ] || { echo "no /etc/fw_env.config"; return 1; }
	command -v python3 > /dev/null || { echo "no python3 to check the stored CRC"; return 1; }
	crc=$(python3 -c '
import struct, sys, zlib
cfg = [l.split() for l in open("/etc/fw_env.config") if l.strip() and not l.lstrip().startswith("#")][0]
dev, off, size = cfg[0], int(cfg[1], 0), int(cfg[2], 0)
with open(dev, "rb") as f:
    f.seek(off)
    b = f.read(size)
print("ok" if len(b) == size and struct.unpack("<I", b[:4])[0] == (zlib.crc32(b[4:]) & 0xffffffff) else "BAD")
' 2>&1)
	[ "$crc" = ok ] || { echo "the stored environment's CRC is not valid ($crc)"; return 1; }
	[ "$(get bootcmd)" = "run distro_bootcmd" ] || { echo "bootcmd is not 'run distro_bootcmd'"; return 1; }
	for v in distro_bootcmd bootcmd_slot find_slot check_a_slot check_b_slot boot_start; do
		[ -n "$(get "$v")" ] || { echo "the vendor's $v is missing"; return 1; }
	done
	case "$(get check_b_slot)" in *retry_boot_b*boot_b_success* | *boot_b_success*retry_boot_b*) ;; *) echo "check_b_slot is not the vendor's retry logic"; return 1 ;; esac
	case "$CS" in a | b) ;; *) echo "current_slot='$CS'"; return 1 ;; esac
	case "$SA$SB" in 00 | 01 | 10 | 11) ;; *) echo "boot_a_success='$SA' boot_b_success='$SB'"; return 1 ;; esac
	num "$RA" && num "$RB" || { echo "retry_boot_a='$RA' retry_boot_b='$RB'"; return 1; }
	return 0
}
# everything in the environment that this script never writes, as one digest
others() { fw_printenv 2> /dev/null | grep -vE '^(current_slot|retry_boot_b|boot_b_success)=' | sha256sum | cut -c1-16; }
# Stock OS: setvars NAME VALUE [NAME VALUE ...]: one fw_setenv call = one write of the
# environment; then every variable is read back, the CRC is checked again and all other
# variables must be what they were.
setvars() {
	pairs="$*"
	need=
	while [ $# -ge 2 ]; do
		[ "$(get "$1")" = "$2" ] || need="$need $1=$2"
		shift 2
	done
	if [ -z "$need" ]; then
		say "  already set: $pairs"
		return 0
	fi
	before=$(others)
	# shellcheck disable=SC2086
	fw_setenv $pairs || { echo "ERROR: fw_setenv $pairs failed (status $?)" >&2; return 1; }
	# shellcheck disable=SC2086
	set -- $pairs
	while [ $# -ge 2 ]; do
		got=$(get "$1")
		[ "$got" = "$2" ] || { echo "ERROR: wrote $1=$2 but read back '$got'" >&2; return 1; }
		shift 2
	done
	readvars
	p=$(env_known) || { echo "ERROR: after the write the environment is not sound: $p" >&2; return 1; }
	[ "$(others)" = "$before" ] || { echo "ERROR: variables other than the ones written have changed (compare fw_printenv with $BACKUP/uboot-env.txt)" >&2; return 1; }
	say "  wrote in one write:$need (read back ok, CRC ok, nothing else changed)"
	return 0
}
part() { # partition label -> device
	for d in /sys/class/block/mmcblk0p*; do
		if [ "$(sed -n 's/^PARTNAME=//p' "$d/uevent" 2> /dev/null)" = "$1" ]; then
			echo "/dev/$(basename "$d")"
			return 0
		fi
	done
	return 1
}
# What would U-Boot find in the files of boot_b? Prints lines:
#   "P <problem>"  U-Boot could not boot Debian from it
#   "N <note>"     worth knowing, not a reason to refuse
#   "I <text>"     what the default entry is
# (the same check as in eight-slot on the Debian side)
menu_check() { # $1 = directory holding the files of boot_b
	_c=$1/extlinux/extlinux.conf
	[ -s "$_c" ] || { echo "P boot_b has no /extlinux/extlinux.conf"; return; }
	_d=$(awk '$1 == "default" { print $2; exit }' "$_c")
	# label TAB kernel TAB length of append TAB append, in file order
	_m=$(awk '
		function flush() { if (l != "") print l "\t" k "\t" length(a) "\t" a }
		$1 == "label" { flush(); l = $2; k = "-"; a = ""; next }
		l != "" && ($1 == "kernel" || $1 == "linux") { k = $2 }
		l != "" && $1 == "append" { $1 = ""; sub(/^[ \t]+/, ""); a = $0 }
		END { flush() }' "$_c")
	[ -n "$_d" ] || _d=$(printf '%s\n' "$_m" | head -n 1 | cut -f1)
	_line=$(printf '%s\n' "$_m" | awk -F'\t' -v w="$_d" '$1 == w { print; exit }')
	[ -n "$_line" ] || { echo "P boot_b: extlinux.conf has no entry '$_d' (its default)"; return; }
	_k=$(printf '%s\n' "$_line" | cut -f2)
	_len=$(printf '%s\n' "$_line" | cut -f3)
	_a=$(printf '%s\n' "$_line" | cut -f4)
	if [ "$_k" = - ]; then echo "P boot_b: extlinux.conf names no kernel for its default entry '$_d'"; return; fi
	if [ ! -s "$1/${_k#/}" ]; then echo "P boot_b: extlinux.conf's default entry '$_d' names $_k, which is not there"; return; fi
	if command -v od > /dev/null 2>&1 && [ "$(od -An -tx1 -N4 "$1/${_k#/}" | tr -d ' \n')" != d00dfeed ]; then
		echo "P boot_b: $_k is not a FIT image (it does not start with the FIT magic)"
	fi
	[ "${_len:-0}" -le 255 ] || echo "P boot_b: the append line of '$_d' has $_len characters: this U-Boot fails an entry above 255"
	case "$_k" in
	*debian*) ;;
	*) echo "P boot_b boots '$_k': that is not a Debian image made by eight-boot-sync (still the vendor's old slot b?)" ;;
	esac
	case "$_a" in *rootfs_b*) ;; *) echo "N the default entry does not name rootfs_b (append: ${_a:-none})" ;; esac
	# the last entry is the way back when the default one does not load
	_last=$(printf '%s\n' "$_m" | tail -n 1)
	_ll=$(printf '%s\n' "$_last" | cut -f1)
	_lk=$(printf '%s\n' "$_last" | cut -f2)
	case "$(printf '%s\n' "$_last" | cut -f4)" in
	*rootfs_a*)
		if [ "$_ll" = "$_d" ] || [ ! -s "$1/${_lk#/}" ]; then
			echo "N the last entry ($_ll) names $_lk, which is not there: no way back to the stock OS in the same boot if the Debian image does not load"
		fi
		;;
	*) echo "N the menu does not end with an entry for the stock OS (stock-fallback): if the Debian image does not load, U-Boot has nothing else to try in that boot" ;;
	esac
	echo "I default entry '$_d': $_k; last entry: $_ll"
}
# Stock OS: does slot b hold something U-Boot can boot as Debian? Same line format as
# menu_check. Looks without changing anything: boot_b is mounted read-only for a moment
# (FAT: no writes), rootfs_b is read with debugfs.
slot_b_check() {
	if [ -n "$TEST_BOOTB" ]; then
		menu_check "$TEST_BOOTB"
		return
	fi
	pb=$(part boot_b) || { echo "P no partition labelled boot_b"; return; }
	pr=$(part rootfs_b) || { echo "P no partition labelled rootfs_b"; return; }
	m=/run/eight-slot-check
	mkdir -p "$m" || { echo "P cannot make $m"; return; }
	if ! mount -t vfat -o ro "$pb" "$m" 2> /dev/null; then
		rmdir "$m" 2> /dev/null
		echo "P boot_b ($pb) cannot be mounted read-only as FAT"
		return
	fi
	menu_check "$m"
	umount "$m" 2> /dev/null
	rmdir "$m" 2> /dev/null
	if command -v debugfs > /dev/null 2>&1; then
		debugfs -R 'stat /etc/eight-installed' "$pr" 2> /dev/null | grep -q 'Inode:' || echo "P rootfs_b ($pr) has no /etc/eight-installed: not an installed Debian"
	else
		echo "N rootfs_b not looked at (no debugfs here)"
	fi
}
problems() { printf '%s\n' "$1" | sed -n 's/^P //p'; }
notes() { printf '%s\n' "$1" | sed -n 's/^N //p'; }
reboot_soon() {
	say "rebooting in 3 s"
	setsid nohup sh -c 'sleep 3; sync; systemctl reboot' > /dev/null 2>&1 < /dev/null &
}

# ---------------------------------------------------------------- commands
say "the hub runs $(osname): kernel $(uname -r), root $(rootpart), up $(cut -d. -f1 /proc/uptime)s"
case "$CMD" in
status)
	case "$OS" in
	debian) eight-slot status ;;
	debian-ram) say "  the RAM test system does not read the U-Boot environment" ;;
	*)
		if readvars; then
			showvars "  "
			slotnote "  "
			p=$(env_known) || say "  NOTE: this is not the environment the slot tools know: $p"
		else
			say "  U-Boot environment: not readable (fw_printenv)"
		fi
		;;
	esac
	if [ -d "$BACKUP" ]; then
		say "  backups in $BACKUP:"
		for n in boot_b rootfs_b boot1; do
			if [ -s "$BACKUP/$n.img.gz" ] && [ -s "$BACKUP/$n.img.sha256" ]; then
				say "    $n.img.gz $(($(wc -c < "$BACKUP/$n.img.gz") / 1048576)) MiB, sha256 of the image $(cut -c1-12 "$BACKUP/$n.img.sha256")..."
			else
				say "    $n.img.gz: MISSING"
			fi
		done
		[ -s "$BACKUP/uboot-env.txt" ] && say "    uboot-env.txt: slot variables at backup time: $(grep -E '^(current_slot|boot_[ab]_success|retry_boot_[ab])=' "$BACKUP/uboot-env.txt" | tr '\n' ' ')"
	else
		say "  backups: no $BACKUP"
	fi
	if [ -d /persistent/eight-debian/return-logs ]; then
		say "  logs of returns from Debian: $(ls -1t /persistent/eight-debian/return-logs 2> /dev/null | head -n 3 | tr '\n' ' ')"
	fi
	;;
to-stock)
	case "$OS" in
	debian)
		say "will run on the hub: eight-slot stock$([ -n "$REBOOT" ] && echo ', then reboot')   (writes current_slot=a through eight-fw-setenv)"
		[ -n "$YES" ] || { say "nothing written (no --yes)"; eight-slot status; exit 0; }
		eight-slot stock || exit 1
		if [ -n "$REBOOT" ]; then
			# detached: the ssh session ends with the reboot
			systemd-run --quiet --collect --unit=eight-to-stock /usr/local/sbin/eight-slot stock --reboot ||
				{ echo "ERROR: could not start the reboot; current_slot is a, reboot by hand" >&2; exit 1; }
			say "reboot started; the stock OS should answer in about a minute"
		fi
		;;
	stock)
		readvars || die "the U-Boot environment cannot be read"
		showvars "  now:   "
		slotnote "  "
		if [ "$CS" = a ]; then
			say "current_slot is already a: nothing to write. The stock OS is what boots."
			[ -n "$REBOOT" ] && [ -n "$YES" ] && reboot_soon
			exit 0
		fi
		p=$(env_known) || die "$p"
		say "will write with fw_setenv: current_slot=a   (retry_boot_b and boot_b_success stay as they are:"
		say "  U-Boot does not look at slot b while current_slot=a and slot a is marked good)"
		[ "$SA" != 0 ] || say "WARNING: boot_a_success=0: U-Boot counts the boots of slot a too (retry_boot_a=$RA). Not written by this tool."
		[ -n "$YES" ] || { say "nothing written (no --yes)"; exit 0; }
		setvars current_slot a || exit 1
		readvars
		showvars "  after: "
		[ -n "$REBOOT" ] && reboot_soon
		;;
	debian-ram)
		say "nothing to do: a reset of the RAM test system boots the stock OS (eight-return.sh ok)"
		;;
	*) die "unknown system" ;;
	esac
	;;
to-debian)
	case "$OS" in
	debian)
		[ -z "$ONCE" ] || die "--once is for the stock OS (the first boot of a new install)"
		say "will run on the hub: eight-slot debian$([ -n "$FORCE" ] && echo ' --force')   (writes retry_boot_b=$RETRIES, boot_b_success=0, current_slot=b through eight-fw-setenv)"
		[ -n "$YES" ] || { say "nothing written (no --yes)"; eight-slot status; exit 0; }
		eight-slot debian ${FORCE:+--force} || exit 1
		if [ -n "$REBOOT" ]; then
			systemd-run --quiet --collect --unit=eight-to-debian /bin/sh -c '. /usr/local/lib/eight/policy.sh; e8_settings; e8_reboot_now to-debian' ||
				{ echo "ERROR: could not start the reboot" >&2; exit 1; }
			say "reboot started"
		fi
		;;
	stock)
		readvars || die "the U-Boot environment cannot be read"
		showvars "  now:   "
		slotnote "  "
		p=$(env_known) || die "$p"
		r=$(slot_b_check)
		p=$(problems "$r" | head -n 1)
		if [ -n "$p" ]; then
			[ -n "$FORCE" ] || die "$p. U-Boot would have nothing to boot as Debian in slot b (--force writes anyway)"
			say "WARNING: $p (--force)"
		else
			say "  slot b: $(printf '%s\n' "$r" | sed -n 's/^I //p'); rootfs_b is an installed Debian"
		fi
		notes "$r" | while read -r n; do say "WARNING: $n"; done
		if [ -n "$FALLBACK" ]; then
			say "WARNING: in THIS boot U-Boot already tried slot b and ended in the stock OS. Unless slot b has"
			say "  been repaired since (eight-install, eight-boot-sync), the next boot will do the same."
		fi
		TRY=$RETRIES
		[ -z "$ONCE" ] || TRY=1
		say "will write with fw_setenv, in one write: retry_boot_b=$TRY boot_b_success=0 current_slot=b"
		say "  (boot_b_success stays 0: U-Boot counts every boot of slot b and returns to the stock OS"
		say "   after $TRY boot(s) that Debian did not mark healthy)"
		[ -n "$YES" ] || { say "nothing written (no --yes)"; exit 0; }
		setvars retry_boot_b "$TRY" boot_b_success 0 current_slot b || exit 1
		readvars
		showvars "  after: "
		[ -n "$REBOOT" ] && reboot_soon
		;;
	debian-ram) die "the RAM test system cannot switch slots; do it from the stock OS" ;;
	*) die "unknown system" ;;
	esac
	;;
*)
	echo "usage: status | to-stock [--yes] [--reboot] | to-debian [--yes] [--reboot] [--force] [--once]" >&2
	exit 2
	;;
esac
exit 0
