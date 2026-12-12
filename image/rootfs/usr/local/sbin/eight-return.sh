#!/bin/sh
# eight-return.sh <reason> [detail]
#
# Leave the RAM test system and go back to the stock OS.
#
#   EIGHT_RETURN_MODE=cold   (default for reason "ok") reset the SoC: cold boot through
#                            U-Boot into the stock OS. Always works; logs are lost.
#   EIGHT_RETURN_MODE=kexec  (default otherwise) collect logs and kexec into the stock
#                            kernel for a short, self-ending VISIT:
#                              /proc/device-tree/chosen/eight-test-{reason,detail,log}   (log is gzip)
#                              kernel command line: eighttest=return eightreason=<reason>
#                                eightlog=<base64url gzip summary> watchdog.open_timeout=<s>
#                            watchdog.open_timeout makes the stock kernel stop feeding the
#                            hardware watchdog after STOCK_VISIT_S (150) seconds, because the
#                            stock OS never opens it: the visit ends in a cold boot into a
#                            pristine stock OS whether or not WiFi worked during it.
#
# Nothing here can strand the box: eight-wdt-guard resets the SoC if this script is still
# running 120 s after it started, and every fallback below is a SoC reset.
# EIGHT_RETURN_DRYRUN=1 stops before anything irreversible (it never resets).
#
# INSTALLED SYSTEM (/etc/eight-installed): the same command, but it is "eight-slot stock"
# plus a clean reboot: U-Boot is pointed at the stock slot and the stock OS cold-boots. The
# log is kept as <UTC time>-<reason>.log.gz in /persistent/eight-debian/return-logs (the
# partition both systems share; /var/log/eight-return if that is not mounted), last 5 only.
# Nothing calls this by itself there: a dead network reboots Debian, and U-Boot goes back to
# the stock OS when boots keep failing (/usr/local/lib/eight/policy.sh).
reason=$(printf '%s' "${1:-unknown}" | tr -cd 'A-Za-z0-9_.:-')
detail=$(printf '%s' "${2:-}" | tr -cd 'A-Za-z0-9_.:,=/-')
[ -n "$reason" ] || reason=unknown
MODE=${EIGHT_RETURN_MODE:-}
if [ -z "$MODE" ]; then
	if [ "$reason" = ok ]; then MODE=cold; else MODE=kexec; fi
fi
DRY=${EIGHT_RETURN_DRYRUN:-}
W=/run/eight-return
STOCK=/boot/stock
MAXLOG=1000000 # the whole DTB must stay below the arm64 2 MiB FDT limit
VISIT=${STOCK_VISIT_S:-150}

say() {
	echo "eight-return: $*"
	echo "eight-return: $*" > /dev/kmsg 2> /dev/null
}
up() {
	read -r _u _r < /proc/uptime
	echo "${_u%%.*}"
}

# Survive the SSH session dying when WiFi goes down: unless started by systemd
# (deadman/net-health) or as a dry run, re-run as a transient unit.
if [ -z "${INVOCATION_ID:-}" ] && [ -z "$DRY" ] && [ -z "${EIGHT_RETURN_FG:-}" ]; then
	if systemd-run --quiet --collect --unit=eight-return \
		--setenv=EIGHT_RETURN_MODE="$MODE" --setenv=STOCK_VISIT_S="$VISIT" \
		/usr/local/sbin/eight-return.sh "$reason" "$detail"; then
		echo "eight-return: running as eight-return.service (mode $MODE)"
		exit 0
	fi
	echo "eight-return: could not detach, continuing in the foreground"
fi
trap '' HUP PIPE TERM INT

mkdir -p "$W"
exec 9> "$W/lock"
if ! flock -n 9; then
	echo "eight-return: already running"
	exit 0
fi
# From here eight-wdt-guard gives this script 120 s before it resets the SoC.
[ -n "$DRY" ] || up > /run/eight-return.started

cold_reset() {
	if [ -n "$DRY" ]; then
		say "dry run: would reset the SoC now ($*)"
		rm -f /run/eight-return.started
		exit 1
	fi
	say "SoC reset ($*)"
	echo b > /proc/sysrq-trigger
	sleep 3
	reboot -f
	sleep 3
	systemctl reboot --force --force
	# Still alive: stop the guard so the watchdog stops being fed, and wait for it to bite.
	pkill -KILL -f /usr/local/sbin/eight-wdt-guard
	while :; do sleep 60; done
}

sect() {
	echo "===== $* ====="
	timeout -k 2 8 "$@" 2>&1
	echo
}

collect() {
	# $1 = number of journal lines to keep
	echo "eight-return reason=$reason detail=$detail mode=$MODE"
	echo "date=$(date -u) uptime=$(cut -d' ' -f1 /proc/uptime)s kernel=$(uname -r)"
	echo "cmdline=$(cat /proc/cmdline)"
	echo "model=$(tr -d '\0' < /proc/device-tree/model 2> /dev/null)"
	echo
	# things that cannot block first
	sect dmesg
	sect cat /sys/kernel/debug/devices_deferred
	sect sh -c 'for d in /sys/bus/sdio/devices/* /sys/bus/mmc/devices/*; do [ -e "$d" ] && echo "$d: $(tr "\n" " " < "$d/uevent")"; done'
	sect sh -c 'ls /sys/class/net /sys/class/ieee80211 /sys/class/bluetooth /sys/class/mmc_host 2>&1 | tr "\n" " "'
	sect lsmod
	sect cat /sys/kernel/debug/gpio
	sect cat /sys/kernel/debug/regulator/regulator_summary
	sect sh -c 'cat /sys/class/thermal/thermal_zone*/type /sys/class/thermal/thermal_zone*/temp'
	sect sh -c 'ls -l /dev/watchdog* /dev/ttyS* /dev/i2c-* /dev/gpiochip* /dev/mmcblk* 2>&1'
	sect free -m
	sect systemctl --no-pager --failed
	sect journalctl -b --no-pager -o short-monotonic -n "$1"
	# these talk to the network stack and may block if a driver is stuck
	sect ip -br addr
	sect ip route
	sect rfkill
	sect iw dev
	sect iw reg get
	sect nmcli general status
	sect nmcli device status
	sect nmcli -f NAME,TYPE,DEVICE,STATE connection show
	sect nmcli -f SSID,BSSID,CHAN,SIGNAL,SECURITY device wifi list --rescan no
	sect /opt/tailscale/tailscale status
	sect systemctl --no-pager -n 15 status NetworkManager wpa_supplicant tailscaled ssh eight-stage deadman net-health eight-wdt-guard
	echo "===== end of log ====="
}

# A ~1 kB summary for the stock kernel command line (survives in the stock journal).
summary() {
	{
		echo "r=$reason d=$detail up=$(cut -d' ' -f1 /proc/uptime) k=$(uname -r)"
		echo "net=$(ls /sys/class/net 2> /dev/null | tr '\n' ',') phy=$(ls /sys/class/ieee80211 2> /dev/null | tr '\n' ',') hci=$(ls /sys/class/bluetooth 2> /dev/null | tr '\n' ',')"
		echo "sdio=$(ls /sys/bus/sdio/devices 2> /dev/null | tr '\n' ',') mmc=$(ls /sys/bus/mmc/devices 2> /dev/null | tr '\n' ',') host=$(ls /sys/class/mmc_host 2> /dev/null | tr '\n' ',')"
		echo "mod=$(lsmod 2> /dev/null | awk 'NR>1{print $1}' | grep -E '^(mt76|mt7663|btmtk|mtk_sd|clk_mt8365|mt6357|mtk_wdt|mediatek_cpufreq)' | tr '\n' ',')"
		echo "defer=$(tr '\n' ';' < /sys/kernel/debug/devices_deferred 2> /dev/null | cut -c1-300)"
		echo "fail=$(timeout -k 1 5 systemctl --failed --no-legend 2> /dev/null | awk '{print $2}' | tr '\n' ',')"
		dmesg 2> /dev/null | grep -iE 'mt76|mt7663|mmc2|sdio|pwrseq|msdc|firmware|regulator.*fail|error|fail' | grep -viE 'audit|systemd' | tail -n 14 | cut -c1-110
	} 2> /dev/null | gzip -9 | base64 -w0 | tr '+/' '-_' | tr -d '='
}

# ---------------------------------------------------------------- installed system
# There "back to the stock OS" is a slot switch: keep the log on disk, point U-Boot at the
# stock slot (eight-slot stock) and reboot. Nothing is kexec'd. If the U-Boot environment
# cannot be written this system stays up: a reboot would only boot Debian again.
if [ -e /etc/eight-installed ]; then
	say "installed system: reason=$reason detail=$detail -> eight-slot stock, then reboot"
	mountpoint -q /sys/kernel/debug || mount -t debugfs debugfs /sys/kernel/debug 2> /dev/null
	# /persistent is shared with the stock OS, so the log can be read from there afterwards
	KEEPDIR=/var/log/eight-return
	if mountpoint -q /persistent 2> /dev/null && [ -w /persistent ]; then KEEPDIR=/persistent/eight-debian/return-logs; fi
	KEEP=5
	: > "$W/log.txt"
	collect 3000 > "$W/log.txt" 2>&1 &
	cpid=$!
	i=0
	while kill -0 "$cpid" 2> /dev/null; do
		i=$((i + 1))
		if [ $i -gt 80 ]; then
			say "log collection still running after 40 s, using what is there"
			kill -KILL "$cpid" 2> /dev/null
			break
		fi
		sleep 0.5
	done
	name="$(date -u +%Y%m%dT%H%M%SZ)-$reason.log.gz"
	if mkdir -p "$KEEPDIR" && head -c 6000000 "$W/log.txt" | gzip -9 -c > "$KEEPDIR/$name"; then
		say "log kept: $KEEPDIR/$name ($(stat -c %s "$KEEPDIR/$name") bytes)"
		ls -1t "$KEEPDIR"/*.log.gz 2> /dev/null | tail -n +$((KEEP + 1)) | while read -r old; do rm -f "$old"; done
	else
		say "WARNING: could not keep the log in $KEEPDIR"
	fi
	if [ -n "$DRY" ]; then
		say "dry run: would now run 'eight-slot stock' and reboot"
		rm -f /run/eight-return.started
		exit 0
	fi
	if /usr/local/sbin/eight-slot stock; then
		# the reboot has its own limit (eight-wdt-guard: /run/eight-shutdown.started)
		. /usr/local/lib/eight/policy.sh
		e8_settings
		e8_up > "$E8_SHUTDOWN"
		rm -f /run/eight-return.started
		say "rebooting into the stock OS"
		# from here on this script must end when systemd stops it: with TERM still
		# ignored the shutdown would wait 90 s for it
		trap - TERM INT HUP
		e8_reboot_now eight-return
	fi
	say "ERROR: U-Boot could not be pointed at the stock slot: NOT rebooting (that would boot Debian again)"
	rm -f /run/eight-return.started
	exit 1
fi

say "reason=$reason detail=$detail mode=$MODE"
mountpoint -q /sys/kernel/debug || mount -t debugfs debugfs /sys/kernel/debug 2> /dev/null

if [ "$MODE" = cold ]; then
	cold_reset "mode cold, reason $reason"
fi
[ -f "$STOCK/Image" ] && [ -f "$STOCK/stock.dtb" ] || cold_reset "no stock kernel staged"

# Logs: at most 40 s in total; whatever has been written by then is used.
: > "$W/log.txt"
collect 3000 > "$W/log.txt" 2>&1 &
cpid=$!
i=0
while kill -0 "$cpid" 2> /dev/null; do
	i=$((i + 1))
	if [ $i -gt 80 ]; then
		say "log collection still running after 40 s, using what is there"
		kill -KILL "$cpid" 2> /dev/null
		break
	fi
	sleep 0.5
done
head -c 6000000 "$W/log.txt" | gzip -9 -c > "$W/log.gz"
if [ "$(stat -c %s "$W/log.gz")" -gt "$MAXLOG" ]; then
	head -c 900000 "$W/log.txt" | gzip -9 -c > "$W/log.gz"
fi
say "log: $(stat -c %s "$W/log.txt") bytes, $(stat -c %s "$W/log.gz") gzip'd, sha256 $(sha256sum "$W/log.gz" | cut -c1-16)"

# Build the return DTB: stock DTB + /chosen/eight-test-*.
dtc -q -I dtb -O dts -o "$W/return.dts" "$STOCK/stock.dtb" || cold_reset "dtc decompile failed"
cat >> "$W/return.dts" << EOF

/ {
	chosen {
		eight-test-reason = "$reason";
		eight-test-detail = "$detail";
		eight-test-log = /incbin/("$W/log.gz");
	};
};
EOF
dtc -q -I dts -O dtb -o "$W/return.dtb" "$W/return.dts" || cold_reset "dtc compile failed"
[ "$(stat -c %s "$W/return.dtb")" -lt 2000000 ] || cold_reset "return DTB too large"
[ "$(fdtget -ts "$W/return.dtb" /chosen eight-test-reason)" = "$reason" ] || cold_reset "return DTB verification failed"
# kexec-tools (arm64) silently refuses a DTB whose kaslr-seed is not zero.
if fdtget -t x "$W/return.dtb" /chosen kaslr-seed > /dev/null 2>&1; then
	fdtput -t x "$W/return.dtb" /chosen kaslr-seed 0 0 || cold_reset "could not clear kaslr-seed"
fi
base=$(fdtget -ts "$STOCK/stock.dtb" /chosen bootargs 2> /dev/null |
	sed -e 's/ *eighttest=[^ ]*//g' -e 's/ *eightreason=[^ ]*//g' -e 's/ *eightlog=[^ ]*//g' -e 's/ *watchdog\.open_timeout=[^ ]*//g')
case "$base" in *root=*) ;; *) base=" root=PARTLABEL=rootfs_a rootwait" ;; esac
args="$base eighttest=return eightreason=$reason watchdog.open_timeout=$VISIT"
sum=$(summary)
# arm64 COMMAND_LINE_SIZE is 2048
if [ $((${#args} + ${#sum} + 10)) -lt 2000 ]; then args="$args eightlog=$sum"; fi
say "return DTB: $(stat -c %s "$W/return.dtb") bytes, command line ${#args} chars, stock visit ${VISIT}s"

# --kexec-syscall: kexec-tools >= 2.0.27 otherwise prefers kexec_file_load, which on arm64
#   ignores --dtb. --no-checks: skip the purgatory's SHA-256 pass, which runs with the caches
#   off and can outlast the 31 s watchdog on this SoC.
set -- --kexec-syscall --no-checks -l "$STOCK/Image" --dtb="$W/return.dtb" --command-line="$args"
[ -f "$STOCK/initrd" ] && set -- "$@" --initrd="$STOCK/initrd"
out=$(kexec "$@" 2>&1) || cold_reset "kexec -l failed: $(printf '%s' "$out" | tail -n 3 | tr '\n' ' ')"
[ "$(cat /sys/kernel/kexec_loaded)" = 1 ] || cold_reset "kexec image not loaded"
say "stock kernel loaded"

if [ -n "$DRY" ]; then
	say "dry run: stopping before the WiFi reset, watchdog hand-over and kexec -e (kexec -u to unload)"
	rm -f /run/eight-return.started
	exit 0
fi

# Board steps (unbind the SDIO host and the pwrseq, pulse the MT7663 reset line), watchdog
# hand-over (kill eight-wdt-guard, wdt-arm, unbind the driver, MT8365 register check and
# pet) and "kexec -e": /usr/local/sbin/eight-handover, shared with eight-kexec-menu.
# It never returns; every failure in it is a SoC reset.
EIGHT_HANDOVER_TAG=eight-return EIGHT_HANDOVER_NEXT="the stock kernel" \
	EIGHT_HANDOVER_NOWIFI="the stock visit may have no WiFi (it still ends by itself)" \
	/usr/local/sbin/eight-handover
cold_reset "hand-over ended without a kexec (status $?)"
