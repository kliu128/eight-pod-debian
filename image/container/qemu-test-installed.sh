#!/bin/bash
# QEMU tests of the INSTALLED-system policy (runs inside the eightpod-builder container):
#   image/build.sh test installed [scenario ...]        (qemu-test.sh passes "installed" on)
#
# The lean RAM image is booted with an /eight-root overlay that makes it look installed:
# the marker /etc/eight-installed, short policy times in /etc/default/eight-boot, a stub
# eight-fw-setenv / fw_printenv pair that keeps a fake U-Boot environment in
# /var/lib/fake-env, and a stub "iw" through which a test switches "the network" on and off
# (EIGHT_HEALTH_REQUIRE="wifi"). Nothing of the real boot chain (U-Boot, FIT, eMMC) is in it.
#
#   healthy    network up: the retry counter is given back once, eight-hold and the dead-man
#              timer are inert; then an outage: maintenance window respected, restart step,
#              WiFi card step, clean reboot at the limit, no reset before it
#   refused    outage while the last outage reboot is recent: steps repeat, NO reboot and no
#              reset well past every limit; recovery when the network returns
#   never      network never up: clean reboot at the boot limit, retry counter NOT given back
#   neverhard  as above with eight-net-health dead: eight-wdt-guard resets at limit + 150 s
#   continued  boot after an outage reboot, network down: no reboot at the boot limit, no
#              reset; when the network returns the boot counts as good and the flag is cleared
#   shutdown   a shutdown that hangs is ended by eight-wdt-guard; eight-slot against the fake
#              environment
#   return     eight-return.sh: with an environment that cannot be written it stays up (a
#              reboot would boot Debian again); otherwise log kept, current_slot=a, reboot
#   ram        no marker: the new units are skipped, eight-hold works as before
#   all        every scenario, one after the other (about 45 minutes)
# Logs: /out/qemu/installed-<scenario>.log
set -euo pipefail
OUT=/out IMG=/image T=/cache/qemu${WORK_TAG:-}-inst Q=/out/qemu
MEM=${QEMU_MEM:-1536}
mkdir -p "$T" "$Q"
find "$T" -mindepth 1 -delete

KERNEL=$OUT/vmlinuz
BASE=$OUT/initrd-base.cpio
MACH="-M virt,gic-version=3,its=off -cpu cortex-a53 -smp 2 -m $MEM"
ARGS="console=ttyAMA0 panic=10 net.ifnames=0 systemd.gpt_auto=0 watchdog.open_timeout=120 systemd.journald.forward_to_console=1 systemd.show_status=1 eight.testwdt=i6300esb eight.testwdtargs=nowayout=1"

log() { echo ">>> $*"; }

# test policy: every time is short (seconds)
HOLD=30 BOOTLIM=150 RESTART=20 REBIND=40 REBOOT=90 EVERY=3600 SHUT=60

DRIVER_HEAD='#!/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/tailscale
p() { echo "POST: $*"; }
up() { cut -d. -f1 /proc/uptime; }
waitfile() { _i=0; while [ ! -e "$1" ] && [ "$_i" -lt "$2" ]; do sleep 2; _i=$((_i + 2)); done; [ -e "$1" ]; }
fwlog() { tr "\n" ";" < /run/eight-fw-setenv.log 2> /dev/null; }
'

mk() { # $1 = scenario; reads the driver script from stdin. Options in $2: "ram", "never", "pending", "deadhealth", "hang"
	local name=$1 opts=" ${2:-} " d=$T/stage-$1 o=$T/root-$1
	mkdir -p "$d/ssh" "$o/usr/local/sbin" "$o/etc/default" "$o/var/lib/fake-env" "$o/var/lib/eight-boot" "$o/etc/systemd/system"
	cat > "$d/env" <<EOS
DEADMAN_MIN=15
HEALTH_MIN=2
STAGE_EPOCH=$(date +%s)
EOS
	ssh-keygen -q -t ed25519 -N '' -C qemu-dummy -f "$d/ssh/ssh_host_ed25519_key"
	cat > "$d/post.sh" <<'EOS'
#!/bin/sh
# the driver runs as its own unit: a stage hook may only run for ten minutes
systemd-run --quiet --collect --unit=test-driver -p StandardOutput=journal+console -p StandardError=journal+console /usr/local/sbin/test-driver
EOS
	{ printf '%s' "$DRIVER_HEAD"; cat; } > "$o/usr/local/sbin/test-driver"
	cat > "$o/usr/local/sbin/iw" <<'EOS'
#!/bin/sh
# test stub: one WiFi interface whose link is up unless a flag file says otherwise
if [ "$1" = dev ] && [ -z "$2" ]; then
	printf 'phy#0\n\tInterface wlan0\n'
elif [ "$1" = dev ] && [ "$3" = link ]; then
	if [ -e /run/test-net-down ] || [ -e /etc/test-net-never ]; then echo "Not connected."; else echo "Connected to 02:00:00:00:00:01 (on $2)"; fi
fi
exit 0
EOS
	if [[ "$opts" != *" ram "* ]]; then
		: > "$o/etc/eight-installed"
		cat > "$o/etc/default/eight-boot" <<EOS
EIGHT_HEALTH_REQUIRE="wifi"
EIGHT_HEALTHY_HOLD_S="$HOLD"
EIGHT_BOOT_NET_LIMIT_S="$BOOTLIM"
EIGHT_OUTAGE_RESTART_S="$RESTART"
EIGHT_OUTAGE_REBIND_S="$REBIND"
EIGHT_OUTAGE_REBIND="yes"
EIGHT_OUTAGE_REBOOT_S="$REBOOT"
EIGHT_OUTAGE_REBOOT_EVERY_S="$EVERY"
EIGHT_SHUTDOWN_HARD_S="$SHUT"
EOS
		cat > "$o/usr/local/sbin/eight-fw-setenv" <<'EOS'
#!/bin/sh
# test stub: one NAME VALUE per call, logged, kept in the fake environment
printf '%s\n' "$*" >> /run/eight-fw-setenv.log
[ $# = 2 ] || exit 2
if [ -e /run/test-setenv-fail ]; then
	echo "FAKE-SETENV: failing on purpose: $*" > /dev/kmsg
	exit 1
fi
echo "FAKE-SETENV: $*" > /dev/kmsg
echo "$2" > "/var/lib/fake-env/$1"
EOS
		cat > "$o/usr/local/sbin/fw_printenv" <<'EOS'
#!/bin/sh
# test stub: fw_printenv -n NAME from the fake environment
[ "$1" = -n ] && [ -r "/var/lib/fake-env/$2" ] || exit 1
cat "/var/lib/fake-env/$2"
EOS
		# as U-Boot leaves it when it boots slot b with 3 retries left
		echo b > "$o/var/lib/fake-env/current_slot"
		echo 1 > "$o/var/lib/fake-env/boot_a_success"
		echo 4 > "$o/var/lib/fake-env/retry_boot_a"
		echo 0 > "$o/var/lib/fake-env/boot_b_success"
		echo 2 > "$o/var/lib/fake-env/retry_boot_b"
		echo 0 > "$o/var/lib/fake-env/force_recovery"
	fi
	[[ "$opts" != *" never "* ]] || : > "$o/etc/test-net-never"
	if [[ "$opts" == *" pending "* ]]; then
		: > "$o/var/lib/eight-boot/outage-pending"
		date +%s > "$o/var/lib/eight-boot/outage-reboot"
	fi
	if [[ "$opts" == *" deadhealth "* ]]; then
		printf '#!/bin/sh\necho "FAKE-NET-HEALTH: doing nothing, for ever" > /dev/kmsg\nwhile :; do sleep 60; done\n' > "$o/usr/local/sbin/eight-net-health"
	fi
	if [[ "$opts" == *" hang "* ]]; then
		cat > "$o/etc/systemd/system/test-hang.service" <<'EOS'
[Unit]
Description=test: a unit whose stop takes for ever
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=/bin/sleep 900
TimeoutStopSec=900
EOS
	fi
	chmod 0755 "$o"/usr/local/sbin/*
	python3 "$IMG/tools/mkcpio.py" "$d" eight-stage | gzip -1 > "$T/stage-$name.cpio.gz"
	python3 "$IMG/tools/mkcpio.py" "$o" eight-root | gzip -1 >> "$T/stage-$name.cpio.gz"
	cat "$BASE" "$T/stage-$name.cpio.gz" > "$T/initrd-$name.img"
}

run() { # $1 = scenario, $2 = timeout in seconds
	local name=$1 f=$Q/installed-$1.log rc
	log "QEMU installed-$name: guest RAM ${MEM}M, TCG, timeout $2 s"
	set +e
	timeout "$2" qemu-system-aarch64 $MACH -nographic -no-reboot -nic none \
		-kernel "$KERNEL" -initrd "$T/initrd-$name.img" -append "$ARGS" \
		-device i6300esb -action watchdog=reset < /dev/null > "$f" 2>&1
	rc=$?
	set -e
	log "QEMU installed-$name exited rc=$rc ($([ $rc = 124 ] && echo 'TIMEOUT: the machine never reset' || echo 'the machine reset or rebooted')), log $(wc -l < "$f") lines"
	QRC=$rc
	rm -f "$T/initrd-$name.img"
	echo "---- installed-$name: key lines"
	grep -aE "eight-net-health:|eight-wdt-guard:|eight-boot-health:|eight-wifi-rebind:|eight-slot:|eight-return:|eight-deadman:|FAKE-NET-HEALTH|FAKE-SETENV|POST:|sysrq|Reached target Multi-User|reboot: Restarting|Emergency (Sync|Remount)" "$f" |
		sed 's/\r$//' | cut -c1-260 | awk '!seen[$0]++' | head -120
}

# ---------------------------------------------------------------- checks
OKS=0 BADS=0
F=
chk() { # $1 = what, rest = command
	local what=$1
	shift
	if "$@" > /dev/null 2>&1; then
		OKS=$((OKS + 1))
		echo "  ok    $what"
	else
		BADS=$((BADS + 1))
		echo "  FAIL  $what"
	fi
}
has() { grep -aqE -e "$1" "$F"; }
hasnt() { ! grep -aqE -e "$1" "$F"; }
count() { grep -acE -e "$1" "$F" || true; }
line() { grep -anE -e "$1" "$F" | head -n 1 | cut -d: -f1; }
before() { # the first line matching $1 comes before the first matching $2
	local a b
	a=$(line "$1") b=$(line "$2")
	[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
num() { # $1 = sed expression that prints one number from the first line matching $2
	{ grep -aE -e "$2" "$F" || true; } | head -n 1 | sed -n "$1" | tr -dc '0-9'
}
between() { [ -n "$1" ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; }
start() {
	F=$Q/installed-$1.log
	OKS=0 BADS=0
	echo "---- installed-$1: checks"
}
RESULTS=()
finish() {
	if [ "$BADS" = 0 ]; then
		RESULTS+=("PASS  installed-$1 ($OKS checks)")
		log "RESULT installed-$1: PASS ($OKS checks)"
	else
		RESULTS+=("FAIL  installed-$1 ($BADS of $((OKS + BADS)) checks failed)")
		log "RESULT installed-$1: FAIL ($BADS of $((OKS + BADS)) checks failed)"
	fi
}
GOOD='eight-boot-health: boot of .* counts as good'
SHUTDOWN_OK() { has 'eight-boot-health: shutdown began at uptime' && has 'eight-wdt-guard: shutdown in progress: exiting'; }

# ---------------------------------------------------------------- scenarios
t_healthy() {
	mk healthy "" <<'EOS'
waitfile /run/eight-boot-healthy 240 && p "counted as good at uptime $(up)s: $(cat /run/eight-boot-healthy)" || p "NOT counted as good by uptime $(up)s"
p "fw-setenv log: [$(fwlog)] fake env: retry_boot_b=$(cat /var/lib/fake-env/retry_boot_b) boot_b_success=$(cat /var/lib/fake-env/boot_b_success)"
p "hold: $(eight-hold 2>&1 | head -n 1)"
p "hold 30: $(eight-hold 30 2>&1 | head -n 1) / deadline files: $(ls /run/eight-deadman.deadline 2> /dev/null | wc -l)"
p "units: deadman=$(systemctl is-active deadman) boot-health=$(systemctl is-active eight-boot-health) stamp=$(systemctl is-active eight-shutdown-stamp) net-health=$(systemctl is-active net-health) guard=$(systemctl is-active eight-wdt-guard)"
p "failed units: [$(systemctl --failed --no-legend | tr '\n' ';')]"
eight-boot-health status 2>&1 | sed 's/^/POST: status: /'
p "return dry run:"
EIGHT_RETURN_DRYRUN=1 eight-return.sh test-dry a=1 2>&1 | sed 's/^/POST:   /'
p "kept logs: $(ls /var/log/eight-return 2> /dev/null | wc -l)"
sleep 15
p "fw-setenv log later: [$(fwlog)]"
eight-boot-health maintenance 1 2>&1 | sed 's/^/POST: /'
touch /run/test-net-down
p "network down at uptime $(up)s, maintenance window 60 s"
sleep 600
p "STILL UP at uptime $(up)s"
EOS
	run healthy 780
	start healthy
	chk "network proven after the hold time" has "eight-net-health: the network has held for ${HOLD}s: proven"
	chk "boot counted as good" has "$GOOD"
	chk "retry counter given back, and only that" has 'POST: fw-setenv log: \[retry_boot_b 3;\] fake env: retry_boot_b=3 boot_b_success=0'
	chk "written once (same log later)" has 'POST: fw-setenv log later: \[retry_boot_b 3;\]'
	chk "eight-hold says there is no dead-man timer" has 'POST: hold: dead-man: none'
	chk "eight-hold 30 changes nothing (no deadline file)" has 'POST: hold 30: dead-man: none.* / deadline files: 0'
	chk "deadman.service not running; the other units are" has 'POST: units: deadman=inactive boot-health=active stamp=active net-health=active guard=active'
	chk "no failed units" has 'POST: failed units: \[\]'
	chk "guard runs with the installed limits" has 'eight-wdt-guard: feed=1; installed system'
	chk "return dry run keeps a log and stops" has "POST:   eight-return: dry run: would now run 'eight-slot stock' and reboot"
	chk "return dry run: log kept" has 'POST: kept logs: 1'
	chk "maintenance window respected" has 'eight-net-health: maintenance window until uptime'
	chk "restart step" has 'eight-net-health: unhealthy for [0-9]+s: wifi=down -> restarting wpa_supplicant and NetworkManager'
	chk "WiFi card step" has 'eight-net-health: unhealthy for [0-9]+s: wifi=down -> re-probing the WiFi card'
	chk "WiFi card step ran the script (not this board: status 3)" has 'eight-net-health: eight-wifi-rebind ended with status 3'
	chk "outage reboot" has 'eight-net-health: unhealthy for [0-9]+s: wifi=down -> reboot \(last outage reboot: never\)'
	chk "order: restart before card step" before 'restarting wpa_supplicant' 're-probing the WiFi card'
	chk "order: card step before reboot" before 're-probing the WiFi card' '-> reboot \(last outage'
	local down rb dur
	down=$(num 's/.*network down at uptime \([0-9]*\)s.*/\1/p' 'POST: network down at uptime')
	dur=$(num 's/.*unhealthy for \([0-9]*\)s.*/\1/p' '-> reboot \(last outage')
	rb=$(num 's/.*began at uptime \([0-9]*\)s.*/\1/p' 'shutdown began at uptime')
	chk "reboot ${dur:-?}s after the maintenance window ended (limit ${REBOOT}s)" between "${dur:-}" "$REBOOT" $((REBOOT + 40))
	chk "reboot not before window + limit (down at ${down:-?}s, shutdown at ${rb:-?}s)" between "$((${rb:-0} - ${down:-0}))" $((60 + REBOOT - 10)) $((60 + REBOOT + 60))
	chk "clean shutdown: stamp written, guard leaves the watchdog armed" SHUTDOWN_OK
	chk "no hard limit, no early reset" hasnt 'HARD LIMIT'
	chk "the machine did reboot" test "$QRC" != 124
	finish healthy
}

t_refused() {
	mk refused "" <<'EOS'
waitfile /run/eight-boot-healthy 240 && p "counted as good at uptime $(up)s" || p "NOT counted as good by uptime $(up)s"
mkdir -p /var/lib/eight-boot
echo $(($(date +%s) - 600)) > /var/lib/eight-boot/outage-reboot
touch /run/test-net-down
T=$(up)
p "network down at uptime ${T}s; the last outage reboot is stamped 600 s ago"
while [ $(($(up) - T)) -lt 430 ]; do sleep 10; done
p "still up $(($(up) - T))s into the outage; guard=$(systemctl is-active eight-wdt-guard)"
p "ladder: $(cat /run/eight-net-ladder 2>&1)"
p "outcomes: $(cut -d' ' -f5- /var/lib/eight-boot/boots.log | tr '\n' '|')"
rm -f /run/test-net-down
sleep 25
p "after recovery: last healthy check $(($(up) - $(cat /run/eight-net-ok)))s ago; ladder files: $(ls /run/eight-net-ladder 2> /dev/null | wc -l); fw-setenv log: [$(fwlog)]"
p "rebooting"
systemctl reboot
EOS
	run refused 900
	start refused
	chk "boot counted as good first" has "$GOOD"
	chk "restart step, more than once (a new round every ${REBOOT}s)" test "$(count 'restarting wpa_supplicant and NetworkManager')" -ge 3
	chk "card step only once per boot" test "$(count 're-probing the WiFi card')" = 1
	chk "reboot refused: the last one is too recent" has "eight-net-health: unhealthy for [0-9]+s, but the last outage reboot was [0-9]+s ago \(at most one per ${EVERY}s\): staying up"
	chk "refusal said once" test "$(count 'staying up')" = 1
	chk "no outage reboot" hasnt '-> reboot \(last outage'
	chk "still up 430 s into the outage (guard limit would be $((REBOOT + 300)) s)" has 'POST: still up 4[3-9][0-9]s into the outage; guard=active'
	chk "outcome log has the steps and the refusal" has 'POST: outcomes: .*outage-step restart-network.*outage-reboot-refused'
	chk "recovery when the network returns" has 'eight-net-health: healthy again at uptime [0-9]+s \(outage: [0-9]+s\)'
	chk "after recovery: heartbeat fresh, ladder cleared, nothing more written" has 'POST: after recovery: last healthy check [0-9]s ago; ladder files: 0; fw-setenv log: \[retry_boot_b 3;\]'
	chk "no hard limit" hasnt 'HARD LIMIT'
	chk "clean shutdown at the end" SHUTDOWN_OK
	finish refused
}

t_never() {
	mk never "never" <<'EOS'
while [ "$(up)" -lt 125 ]; do sleep 5; done
p "at uptime $(up)s: good files: $(ls /run/eight-boot-healthy 2> /dev/null | wc -l); fw-setenv log: [$(fwlog)]; waiting for: $(cat /run/eight-boot-health.state 2>&1)"
p "ladder: $(cat /run/eight-net-ladder 2>&1)"
sleep 400
p "STILL UP at uptime $(up)s"
EOS
	run never 600
	start never
	chk "restart step tried" has 'eight-net-health: unhealthy for [0-9]+s: wifi=down -> restarting wpa_supplicant and NetworkManager'
	chk "card step skipped (network never worked in this boot)" has 'WiFi card not re-probed \(the card was probed at boot'
	chk "reboot at the boot limit" has 'eight-net-health: the network has not proven itself by uptime [0-9]+s: wifi=down -> reboot \(U-Boot counts this boot as failed\)'
	local at
	at=$(num 's/.*by uptime \([0-9]*\)s.*/\1/p' 'has not proven itself by uptime')
	chk "at uptime ${at:-?}s (limit ${BOOTLIM}s)" between "${at:-}" "$BOOTLIM" $((BOOTLIM + 30))
	chk "boot NOT counted as good" hasnt "$GOOD"
	chk "nothing written to the environment" has 'POST: at uptime [0-9]+s: good files: 0; fw-setenv log: \[\]; waiting for: waiting: network-not-proven'
	chk "clean shutdown" SHUTDOWN_OK
	chk "no hard limit needed" hasnt 'HARD LIMIT'
	chk "the machine did reboot" test "$QRC" != 124
	chk "not still up later" hasnt 'POST: STILL UP'
	finish never
}

t_neverhard() {
	mk neverhard "never deadhealth" <<'EOS'
while [ "$(up)" -lt $((150 + 100)) ]; do sleep 5; done
p "at uptime $(up)s: still up (no soft reboot: eight-net-health is a dummy); fw-setenv log: [$(fwlog)]"
sleep 400
p "STILL UP at uptime $(up)s"
EOS
	run neverhard 700
	start neverhard
	chk "the dummy eight-net-health ran" has 'FAKE-NET-HEALTH'
	chk "no soft reboot" hasnt 'eight-net-health: the network has not proven itself'
	chk "guard: hard limit" has 'eight-wdt-guard: HARD LIMIT at uptime [0-9]+s: the network has not proven itself in this boot'
	local at
	at=$(num 's/.*HARD LIMIT at uptime \([0-9]*\)s.*/\1/p' 'HARD LIMIT at uptime')
	chk "at uptime ${at:-?}s (limit ${BOOTLIM}s + 150 s)" between "${at:-}" $((BOOTLIM + 150)) $((BOOTLIM + 150 + 20))
	chk "still up before that" has 'POST: at uptime 2[5-9][0-9]s: still up'
	chk "sync and remount before the reset" has 'Emergency Sync|sysrq: Emergency Remount'
	chk "boot NOT counted as good" hasnt "$GOOD"
	chk "the machine did reset" test "$QRC" != 124
	chk "not still up later" hasnt 'POST: STILL UP'
	finish neverhard
}

t_continued() {
	mk continued "never pending" <<'EOS'
while [ "$(up)" -lt 470 ]; do sleep 10; done
p "still up at uptime $(up)s in a boot that continues an outage; good files: $(ls /run/eight-boot-healthy 2> /dev/null | wc -l); fw-setenv log: [$(fwlog)]"
p "ladder: $(cat /run/eight-net-ladder 2>&1)"
rm -f /etc/test-net-never
waitfile /run/eight-boot-healthy 150 && p "counted as good at uptime $(up)s: $(cat /run/eight-boot-healthy)" || p "NOT counted as good by uptime $(up)s"
p "pending flags: $(ls /var/lib/eight-boot/outage-pending 2> /dev/null | wc -l); fw-setenv log: [$(fwlog)]"
p "outcomes: $(cut -d' ' -f5- /var/lib/eight-boot/boots.log | tr '\n' '|')"
p "rebooting"
systemctl reboot
EOS
	run continued 900
	start continued
	chk "guard knows the boot continues an outage" has 'eight-wdt-guard: feed=1; installed system.*this boot continues an outage'
	chk "eight-net-health knows too" has 'eight-net-health: installed system.*THIS BOOT CONTINUES AN OUTAGE'
	chk "no reboot at the boot limit" hasnt 'has not proven itself'
	chk "outage reboot refused (the last one was this boot's)" has 'eight-net-health: unhealthy for [0-9]+s, but the last outage reboot was [0-9]+s ago'
	chk "still up at uptime 470 s (limits: $((BOOTLIM + 150)) and $((REBOOT + 300)) s)" has 'POST: still up at uptime 4[7-9][0-9]s in a boot that continues an outage; good files: 0; fw-setenv log: \[\]'
	chk "no hard limit" hasnt 'HARD LIMIT'
	chk "network back: proven, boot counted as good" has "$GOOD"
	chk "outage flag cleared, retries given back" has 'POST: pending flags: 0; fw-setenv log: \[retry_boot_b 3;\]'
	chk "outcome log: outage over, healthy" has 'POST: outcomes: .*outage-over.*healthy'
	chk "clean shutdown at the end" SHUTDOWN_OK
	finish continued
}

t_shutdown() {
	mk shutdown "hang" <<'EOS'
waitfile /run/eight-boot-healthy 240 && p "counted as good at uptime $(up)s" || p "NOT counted as good by uptime $(up)s"
eight-slot status 2>&1 | sed 's/^/POST: slot status: /'
eight-slot stock 2>&1 | sed 's/^/POST: slot stock: /'
p "after stock: current_slot=$(cat /var/lib/fake-env/current_slot); log [$(fwlog)]"
eight-slot status 2>&1 | grep -E "running:|NOTE" | sed 's/^/POST: slot status after stock: /'
eight-slot debian 2>&1 | sed 's/^/POST: slot debian: /'
p "after debian (refused): current_slot=$(cat /var/lib/fake-env/current_slot)"
echo 1 > /var/lib/fake-env/boot_b_success
eight-slot debian --force 2>&1 | sed 's/^/POST: slot debian --force: /'
p "after debian --force: current_slot=$(cat /var/lib/fake-env/current_slot) boot_b_success=$(cat /var/lib/fake-env/boot_b_success) retry_boot_b=$(cat /var/lib/fake-env/retry_boot_b); log [$(fwlog)]"
p "stop of the stamp unit by hand must not count as a shutdown:"
systemctl stop eight-shutdown-stamp
p "stamp files after the stop: $(ls /run/eight-shutdown.started 2> /dev/null | wc -l)"
systemctl start eight-shutdown-stamp
systemctl start test-hang.service
p "rebooting at uptime $(up)s with a unit whose stop hangs"
systemctl reboot
EOS
	run shutdown 600
	start shutdown
	chk "boot counted as good" has "$GOOD"
	chk "eight-slot status: variables and prediction" has 'POST: slot status:   next boot: slot b \(Debian\) as a trial: retry_boot_b 3 -> 2'
	chk "eight-slot status: no boot partition in this test" has 'POST: slot status:   boot partition of slot b: /boot/uboot .* is not mounted'
	chk "eight-slot stock writes current_slot=a" has 'POST: after stock: current_slot=a; log \[retry_boot_b 3;current_slot a;\]'
	chk "eight-slot stock: prediction afterwards" has 'POST: slot stock:   after: next boot: slot a \(stock\), marked good'
	chk "eight-slot status says what runs" has 'POST: slot status after stock:   running: the installed Debian, kernel 6\.'
	chk "eight-slot status: Debian running with current_slot=a is explained" has 'POST: slot status after stock:   NOTE: Debian is running although current_slot=a'
	chk "eight-slot debian refused without a boot partition" has 'POST: slot debian: eight-slot: REFUSED'
	chk "nothing written by the refusal" has 'POST: after debian \(refused\): current_slot=a'
	chk "eight-slot debian --force: flag cleared, then the slot" has 'POST: after debian --force: current_slot=b boot_b_success=0 retry_boot_b=3; log \[retry_boot_b 3;current_slot a;boot_b_success 0;current_slot b;\]'
	chk "stopping the stamp unit by hand writes no stamp" has 'POST: stamp files after the stop: 0'
	chk "shutdown stamp at the reboot" has 'eight-boot-health: shutdown began at uptime'
	chk "guard ends the hung shutdown" has "eight-wdt-guard: HARD LIMIT at uptime [0-9]+s: shutdown or reboot started at [0-9]+s did not finish in ${SHUT}s"
	local a b
	a=$(num 's/.*began at uptime \([0-9]*\)s.*/\1/p' 'shutdown began at uptime')
	b=$(num 's/.*HARD LIMIT at uptime \([0-9]*\)s.*/\1/p' 'HARD LIMIT at uptime')
	chk "after ${SHUT}s (began ${a:-?}s, reset ${b:-?}s)" between "$((${b:-0} - ${a:-0}))" "$SHUT" $((SHUT + 15))
	chk "the machine did reset" test "$QRC" != 124
	finish shutdown
}

t_return() {
	mk return "" <<'EOS'
waitfile /run/eight-boot-healthy 240 && p "counted as good at uptime $(up)s" || p "NOT counted as good by uptime $(up)s"
touch /run/test-setenv-fail
p "eight-return.sh with an environment that cannot be written, at uptime $(up)s"
eight-return.sh test-nowrite x=1 > /run/test-return1.out 2>&1
p "it ended with status $?: $(tail -n 1 /run/test-return1.out)"
T=$(up)
while [ $(($(up) - T)) -lt 150 ]; do sleep 10; done
p "still up $(($(up) - T))s later: current_slot=$(cat /var/lib/fake-env/current_slot); return flag files: $(ls /run/eight-return.started 2> /dev/null | wc -l); guard=$(systemctl is-active eight-wdt-guard); kept logs: $(ls /var/log/eight-return 2> /dev/null | wc -l)"
rm -f /run/test-setenv-fail
systemctl reset-failed eight-return.service 2> /dev/null
# the second time its output pipe is closed under it, as when the session that started it dies
p "eight-return.sh again, with its output cut off, at uptime $(up)s"
eight-return.sh test-return x=2 2>&1 | head -n 1 > /dev/null
sleep 200
p "STILL UP at uptime $(up)s"
EOS
	run return 600
	start return
	chk "boot counted as good" has "$GOOD"
	chk "first run: the write was attempted and failed" has 'FAKE-SETENV: failing on purpose: current_slot a'
	chk "first run: status 1" has 'POST: it ended with status 1: eight-return: ERROR'
	chk "first run: says what it does" has 'eight-return: installed system: reason=test-nowrite detail=x=1 -> eight-slot stock, then reboot'
	chk "first run: log kept" has 'eight-return: log kept: /var/log/eight-return/[0-9TZ]+-test-nowrite.log.gz'
	chk "first run: no reboot when the slot cannot be written" has 'eight-return: ERROR: U-Boot could not be pointed at the stock slot: NOT rebooting'
	chk "first run: still up 150 s later, slot unchanged, no return deadline left, guard alive" has 'POST: still up 1[5-9][0-9]s later: current_slot=b; return flag files: 0; guard=active; kept logs: 1'
	chk "second run: slot written (although nothing could be printed)" has 'FAKE-SETENV: current_slot a'
	chk "second run: log kept" has 'eight-return: log kept: /var/log/eight-return/[0-9TZ]+-test-return.log.gz'
	chk "second run: reboot" has 'eight-return: rebooting into the stock OS'
	chk "order: slot written before the reboot" before 'FAKE-SETENV: current_slot a' 'eight-return: rebooting into the stock OS'
	chk "the shutdown is not held up by the script itself (guard exits, watchdog armed)" has 'eight-wdt-guard: shutdown in progress: exiting'
	chk "no hard limit" hasnt 'HARD LIMIT'
	chk "the machine did reboot" test "$QRC" != 124
	chk "not still up later" hasnt 'POST: STILL UP'
	finish return
}

t_ram() {
	mk ram "ram" <<'EOS'
sleep 20
p "units: deadman=$(systemctl is-active deadman) boot-health=$(systemctl is-active eight-boot-health) stamp=$(systemctl is-active eight-shutdown-stamp) net-health=$(systemctl is-active net-health) guard=$(systemctl is-active eight-wdt-guard)"
p "failed units: [$(systemctl --failed --no-legend | tr '\n' ';')]"
p "hold: $(eight-hold 2>&1 | head -n 1)"
p "hold 30: $(eight-hold 30 2>&1 | head -n 1) / deadline: $(cat /run/eight-deadman.deadline)"
p "slot: $(eight-slot status 2>&1 | head -n 1)"
p "slot stock: $(eight-slot stock 2>&1 | head -n 1) (status $?)"
p "boot-health: $(eight-boot-health status 2>&1 | head -n 1)"
p "maintenance: $(eight-boot-health maintenance 5 2>&1 | head -n 1); file: $(ls /run/eight-maintenance 2> /dev/null | wc -l)"
p "installed-only state: $(ls /run/eight-net-proven /run/eight-boot-healthy /run/eight-shutdown.started /var/lib/eight-boot/boots.log 2> /dev/null | wc -l) files"
p "end"
sync
echo b > /proc/sysrq-trigger
EOS
	run ram 400
	start ram
	chk "guard runs with the RAM limits" has 'eight-wdt-guard: feed=1; hard limits: deadline\+150s, network 270s, return 120s'
	chk "eight-net-health runs with the RAM rules" has 'eight-net-health: require \[wifi route reach tailscale\], limit 120s'
	chk "dead-man timer armed" has 'eight-deadman: armed, returning to stock at uptime 900s'
	chk "units: dead-man on, the installed-only units skipped" has 'POST: units: deadman=active boot-health=inactive stamp=inactive net-health=active guard=active'
	chk "no failed units" has 'POST: failed units: \[\]'
	chk "eight-hold shows the timer" has 'POST: hold: dead-man: returns to stock in'
	chk "eight-hold 30 re-arms it" has 'POST: hold 30: dead-man: returns to stock in 30 min / deadline: [0-9]+'
	chk "eight-slot changes nothing" has 'POST: slot stock: eight-slot: this is the RAM test system'
	chk "eight-boot-health says so" has 'POST: boot-health: eight-boot-health: RAM test system'
	chk "no maintenance window, no installed-only state" has 'POST: maintenance: .*not an installed system.*; file: 0'
	chk "no installed-only state files" has 'POST: installed-only state: 0 files'
	finish ram
}

ALL="healthy refused never neverhard continued shutdown return ram"
[ $# -gt 0 ] || set -- all
for s in "$@"; do
	case "$s" in
	all) for x in $ALL; do "t_$x"; done ;;
	healthy | refused | never | neverhard | continued | shutdown | return | ram) "t_$s" ;;
	*) echo "unknown scenario $s (one of: $ALL all)" >&2; exit 2 ;;
	esac
done
echo
log "installed-system tests:"
for r in "${RESULTS[@]}"; do echo "    $r"; done
find "$T" -mindepth 1 -delete
case "${RESULTS[*]}" in *FAIL*) exit 1 ;; esac
