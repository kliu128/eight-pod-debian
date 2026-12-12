# /usr/local/lib/eight/policy.sh - settings and helpers of the INSTALLED system.
# Sourced (POSIX sh) by eight-wdt-guard, eight-net-health, eight-boot-health, eight-slot,
# eight-hold and eight-return.sh. Nothing in here runs in the RAM test system: every caller
# checks /etc/eight-installed first.
#
# The installed system boots from flash (slot b), so a reset boots Debian again and the
# RAM rules ("when in doubt, reset: that lands in the stock OS") do not apply. Instead:
#
#   U-Boot      boot_b_success stays 0 for good, so EVERY boot of slot b is a trial: U-Boot
#               decrements retry_boot_b before it boots the slot and falls back to slot a (the
#               stock OS) when the counter is 0.
#   healthy     eight-boot-health puts retry_boot_b back to EIGHT_RETRIES once the boot has
#               proven itself: network health held for EIGHT_HEALTHY_HOLD_S, multi-user.target
#               reached, and the units of EIGHT_HEALTH_UNITS up with nothing failed.
#   never ok    a boot whose network has not proven itself by uptime EIGHT_BOOT_NET_LIMIT_S is
#               rebooted (eight-net-health; eight-wdt-guard resets it 150 s later if that did
#               not work). EIGHT_RETRIES such boots in a row and U-Boot boots the stock OS.
#   outage      once the network has proven itself in this boot, losing it does not spend the
#               retries quickly: restart the network services, then re-probe the WiFi card,
#               and reboot only after EIGHT_OUTAGE_REBOOT_S, at most once per
#               EIGHT_OUTAGE_REBOOT_EVERY_S. The boot after such a reboot is a continuation of
#               the outage (no "never ok" reboot) until the network proves itself again.
#   maintenance eight-boot-health maintenance <minutes>: no network reboots while it lasts.
#
# Numbers: /etc/default/eight-boot (the defaults below are used where it says nothing).

E8_MARK=/etc/eight-installed
E8_STATE=/var/lib/eight-boot
E8_LOG=$E8_STATE/boots.log
E8_OUTAGE_STAMP=$E8_STATE/outage-reboot   # epoch of the last reboot that an outage caused
E8_OUTAGE_PENDING=$E8_STATE/outage-pending # exists from such a reboot until the network proves itself
E8_REBIND_PROVEN=$E8_STATE/rebind-proven   # eight-wifi-rebind worked once on this hardware
E8_NETOK=/run/eight-net-ok                 # uptime of the last healthy check (heartbeat)
E8_NETPROVEN=/run/eight-net-proven         # uptime at which the network had held for the hold time
E8_BOOTHEALTHY=/run/eight-boot-healthy     # written by eight-boot-health when the boot counts as good
E8_MAINT=/run/eight-maintenance            # uptime at which the maintenance window ends
E8_SHUTDOWN=/run/eight-shutdown.started    # uptime at which a shutdown or reboot began
E8_LADDER=/run/eight-net-ladder            # what eight-net-health is doing about an outage (text)

e8_installed() { [ -e "$E8_MARK" ]; }

e8_up() {
	read -r _e8u _e8r < /proc/uptime
	echo "${_e8u%%.*}"
}

e8_num() { # $1 = value, $2 = default: prints $1 if it is a plain number, else $2
	case "$1" in '' | *[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac
}

e8_first() { # $1 = file: prints its first word if that is a plain number, else nothing
	_e8v=
	[ -r "$1" ] && read -r _e8v _e8r < "$1" 2> /dev/null
	case "$_e8v" in '' | *[!0-9]*) ;; *) echo "$_e8v" ;; esac
}

e8_settings() {
	EIGHT_SLOT=b
	EIGHT_RETRIES=3
	EIGHT_SUCCESS_NO=0
	EIGHT_SUCCESS_YES=1
	EIGHT_STOCK_SLOT=a
	EIGHT_HEALTH_REQUIRE="wifi route reach tailscale"
	# eight-frank is named on its own: a unit that keeps restarting is not "failed", and frank is
	# not started when its serial ports cannot be pinned (eight-uart-pin)
	EIGHT_HEALTH_UNITS="eight-stack.target eight-frank.service"
	EIGHT_BOOT_NET_LIMIT_S=600
	EIGHT_HEALTHY_HOLD_S=120
	EIGHT_OUTAGE_RESTART_S=180
	EIGHT_OUTAGE_REBIND_S=480
	EIGHT_OUTAGE_REBIND=auto
	EIGHT_OUTAGE_REBOOT_S=1800
	EIGHT_OUTAGE_REBOOT_EVERY_S=21600
	EIGHT_MAINT_MAX_MIN=120
	EIGHT_SHUTDOWN_HARD_S=300
	EIGHT_RETURN_KEEP=5
	# shellcheck disable=SC1091
	[ -r /etc/default/eight-boot ] && . /etc/default/eight-boot
	: "${EIGHT_VAR_SUCCESS:=boot_${EIGHT_SLOT}_success}"
	: "${EIGHT_VAR_RETRY:=retry_boot_${EIGHT_SLOT}}"
	EIGHT_RETRIES=$(e8_num "$EIGHT_RETRIES" 3)
	EIGHT_BOOT_NET_LIMIT_S=$(e8_num "$EIGHT_BOOT_NET_LIMIT_S" 600)
	EIGHT_HEALTHY_HOLD_S=$(e8_num "$EIGHT_HEALTHY_HOLD_S" 120)
	EIGHT_OUTAGE_RESTART_S=$(e8_num "$EIGHT_OUTAGE_RESTART_S" 180)
	EIGHT_OUTAGE_REBIND_S=$(e8_num "$EIGHT_OUTAGE_REBIND_S" 480)
	EIGHT_OUTAGE_REBOOT_S=$(e8_num "$EIGHT_OUTAGE_REBOOT_S" 1800)
	EIGHT_OUTAGE_REBOOT_EVERY_S=$(e8_num "$EIGHT_OUTAGE_REBOOT_EVERY_S" 21600)
	EIGHT_MAINT_MAX_MIN=$(e8_num "$EIGHT_MAINT_MAX_MIN" 120)
	EIGHT_SHUTDOWN_HARD_S=$(e8_num "$EIGHT_SHUTDOWN_HARD_S" 300)
	EIGHT_RETURN_KEEP=$(e8_num "$EIGHT_RETURN_KEEP" 5)
	EIGHT_HEALTH_REQUIRE=$(echo "$EIGHT_HEALTH_REQUIRE" | tr ',' ' ')
}

# End of the maintenance window as an uptime; 0 = none was set in this boot.
e8_maint_until() {
	_e8m=$(e8_first "$E8_MAINT")
	echo "${_e8m:-0}"
}

# May an outage reboot happen now? At most one per EIGHT_OUTAGE_REBOOT_EVERY_S.
#   $1 = extra seconds it must have been allowed for (eight-wdt-guard, which only steps in
#        when eight-net-health did not act)
# Sets E8_SINCE (seconds since the last one, "never" if there was none).
e8_outage_reboot_allowed() {
	_e8last=$(e8_first "$E8_OUTAGE_STAMP")
	if [ -z "$_e8last" ]; then
		E8_SINCE=never
		return 0
	fi
	_e8now=$(date +%s)
	if [ "$_e8now" -ge "$_e8last" ]; then
		E8_SINCE=$((_e8now - _e8last))
	else
		# the clock is behind the stamp (no RTC, no network yet): only this boot's uptime is certain
		E8_SINCE=$(e8_up)
	fi
	[ "$E8_SINCE" -ge $((EIGHT_OUTAGE_REBOOT_EVERY_S + ${1:-0})) ]
}

# One line per event in the persistent log of boot outcomes (kept short).
#   $1 = outcome (boot, healthy, never-healthy-reboot, outage-reboot, hard-reset, to-stock, ...)
e8_record() {
	_e8o=$1
	shift
	mkdir -p "$E8_STATE" 2> /dev/null
	printf '%s boot=%s up=%ss kernel=%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		"$(cut -c1-8 /proc/sys/kernel/random/boot_id 2> /dev/null)" "$(e8_up)" "$(uname -r)" "$_e8o" "$*" \
		>> "$E8_LOG" 2> /dev/null
	if [ "$(wc -l < "$E8_LOG" 2> /dev/null || echo 0)" -gt 300 ]; then
		tail -n 200 "$E8_LOG" > "$E8_LOG.tmp" 2> /dev/null && mv -f "$E8_LOG.tmp" "$E8_LOG"
	fi
	return 0
}

# Read one U-Boot variable (fw_printenv of libubootenv-tool). Empty if it cannot be read.
e8_getenv() {
	command -v fw_printenv > /dev/null 2>&1 || return 1
	timeout -k 2 10 fw_printenv -n "$1" 2> /dev/null
}

# What U-Boot will boot next, from the variables as they are now (same logic as the
# vendor's distro_bootcmd / find_slot / check_<x>_slot). Prints one line.
#   $1 current_slot  $2 boot_a_success  $3 retry_boot_a  $4 boot_b_success  $5 retry_boot_b  $6 force_recovery
e8_predict() {
	if [ "$6" = 1 ]; then
		echo "recovery (force_recovery=1)"
		return
	fi
	_e8cur=$1
	case "$_e8cur" in a) _e8other=b ;; *) _e8cur=b; _e8other=a ;; esac
	for _e8s in $_e8cur $_e8other; do
		if [ "$_e8s" = a ]; then _e8ok=$2 _e8rt=$3; else _e8ok=$4 _e8rt=$5; fi
		_e8name=$([ "$_e8s" = "$EIGHT_SLOT" ] && echo Debian || echo stock)
		_e8sw=$([ "$_e8s" = "$_e8cur" ] || echo "; current_slot is rewritten to $_e8s (slot $_e8cur is out of retries)")
		if [ "$_e8ok" != 0 ]; then
			echo "slot $_e8s ($_e8name), marked good$_e8sw"
			return
		fi
		if [ "$(e8_num "$_e8rt" 0)" -gt 0 ]; then
			echo "slot $_e8s ($_e8name) as a trial: retry_boot_$_e8s $_e8rt -> $((_e8rt - 1))$_e8sw"
			return
		fi
	done
	echo "recovery (neither slot is bootable)"
}

# Clean reboot that cannot hang for ever: eight-wdt-guard resets the SoC when
# $E8_SHUTDOWN is older than EIGHT_SHUTDOWN_HARD_S. Does not return.
#   $1 = who says so (message prefix)
e8_reboot_now() {
	_e8who=${1:-eight}
	[ -e "$E8_SHUTDOWN" ] || e8_up > "$E8_SHUTDOWN"
	timeout -k 2 20 sync
	echo "$_e8who: rebooting" > /dev/kmsg 2> /dev/null
	systemctl --no-block reboot 2> /dev/null || reboot
	_e8i=0
	while [ "$_e8i" -lt 24 ]; do
		sleep 5
		_e8i=$((_e8i + 1))
	done
	echo "$_e8who: still up 120 s after 'systemctl reboot': forcing it" > /dev/kmsg 2> /dev/null
	reboot -f
	sleep 10
	echo b > /proc/sysrq-trigger
	while :; do sleep 60; done
}
