#!/bin/bash
# Mac side. E4a: prove on the real stock kernel, WITHOUT a kexec and with the network up the whole
# time, that the kernel stops feeding the hardware watchdog once watchdog.open_timeout has passed
# and that the SoC then resets and cold-boots the stock OS by itself.
# How: set the watchdog core's open_timeout parameter to N at run time and re-bind the mtk-wdt
# driver. Re-binding registers the (already running) watchdog again, which is the same code path
# as a boot with watchdog.open_timeout=N on the command line: the kernel feeds it until N seconds
# after registration and then stops, because the stock OS never opens /dev/watchdog.
# Outcomes: reset at about N s = PASS. Reset within ~35 s = the re-bind failed (inconclusive, hub
# cold-boots). No reset = FAIL; the hub is still reachable and a backstop on the hub reboots it.
# usage: e4a-rebind-test.sh [N=90]
set -euo pipefail
cd "$(dirname "$0")"
N=${1:-90}
H=./hub.sh
[ "$N" -ge 75 ] || { echo "N must be >= 75 so that a failed re-bind (reset within ~31 s) cannot be mistaken for a pass"; exit 1; }
PRE='k=$(uname -r); e=$(grep -c eighttest /proc/cmdline); ot=$(cat /sys/module/watchdog/parameters/open_timeout); up=$(cut -d. -f1 /proc/uptime)
held=0; for p in /proc/[0-9]*; do ls -l $p/fd 2>/dev/null | grep -q -- "-> /dev/watchdog" && held=1; done
mode=$(python3 /tmp/eight/poke.py rd 0x10007000); echo "kernel=$k eighttest=$e open_timeout=$ot uptime=$up held=$held WDT_MODE=$mode wlan=$(cat /sys/class/net/wlan0/operstate)"'
$H 'mkdir -p /tmp/eight && chmod 700 /tmp/eight'
$H --put poke.py /tmp/eight/poke.py >/dev/null; $H --put e4a-hub.sh /tmp/eight/e4a-hub.sh >/dev/null
pre=$($H "$PRE" | tail -1); echo "pre: $pre"
case "$pre" in *"kernel=5.15.47-mtk+gd011e19cfc68 eighttest=0 open_timeout=0 "*"held=0 WDT_MODE=0x"*[13579bdf]" wlan=up") ;; *) echo "preconditions not met; nothing done"; exit 1 ;; esac
up0=$(echo "$pre" | sed -n 's/.* uptime=\([0-9]*\) .*/\1/p'); [ "$up0" -ge 120 ] || { echo "hub has been up only ${up0}s; wait until it has settled"; exit 1; }
BEFORE=$($H 'cut -c1-8 /proc/sys/kernel/random/boot_id')
$H "cd /tmp/eight; rm -f e4a.t0; setsid nohup sh ./e4a-hub.sh $N > e4a.log 2>&1 < /dev/null & echo started"
T0=$(date +%s); echo "$(date -u +%T) started on boot $BEFORE (N=$N)"
last_rel=; off=; shown=0; told=
while :; do
	now=$(date +%s); el=$((now - T0))
	out=$(EIGHT_TIMEOUT=5 $H 'echo "id=$(cut -c1-8 /proc/sys/kernel/random/boot_id) up=$(cut -d. -f1 /proc/uptime) t0=$(cat /tmp/eight/e4a.t0 2>/dev/null || echo -) sta=$(python3 /tmp/eight/poke.py rd 0x1000700c 2>/dev/null || echo -) end"' 2>/dev/null | tail -1 || true)
	id=$(echo "$out" | sed -n 's/^id=\([0-9a-f]*\) .*/\1/p'); up=$(echo "$out" | sed -n 's/.* up=\([0-9]*\) .*/\1/p'); t0=$(echo "$out" | sed -n 's/.* t0=\([0-9]*\) .*/\1/p')
	if [ "$id" = "$BEFORE" ] && [ -n "$t0" ]; then
		last_rel=$((up - t0)); off=$((now - up + t0))   # Mac time of the re-bind
		if [ -z "$told" ]; then told=1; echo "$(date -u +%T) hub log so far:"; $H 'cat /tmp/eight/e4a.log' 2>/dev/null | sed 's/^/    /' || true; fi
		if [ $((last_rel / 20)) -gt "$shown" ]; then shown=$((last_rel / 20)); echo "$(date -u +%T) old boot still answering ${last_rel}s after the re-bind"; fi
		if [ "$last_rel" -ge $((N + 60)) ]; then
			echo "RESULT: FAIL - still up ${last_rel}s after the re-bind; the stock kernel kept feeding the watchdog. Hub log:"; $H 'cat /tmp/eight/e4a.log' | sed 's/^/    /' || true
			echo "the hub-side backstop reboots it at $((N + 180))s"; exit 1
		fi
	elif [ -n "$id" ] && [ "$id" != "$BEFORE" ]; then
		echo "$(date -u +%T) NEW BOOT: $out"
		if [ -z "$off" ]; then echo "RESULT: inconclusive - the hub reset before the re-bind was seen"; exit 2; fi
		hi=$((now - up - off))
		echo "reset happened between ${last_rel}s and ${hi}s after the re-bind (N=$N; a failed re-bind would reset by ~31 s; the backstop is at $((N + 180))s)"
		if [ "$last_rel" -ge 45 ] && [ "$hi" -le $((N + 45)) ]; then echo "RESULT: PASS - the stock kernel fed the watchdog until the open timeout, then the SoC reset and cold-booted stock"; exit 0; fi
		if [ "$hi" -le 40 ]; then echo "RESULT: inconclusive - reset right after the re-bind (the re-bind itself failed)"; exit 2; fi
		echo "RESULT: unclear timing, see the numbers above"; exit 2
	fi
	if [ "$el" -gt 600 ]; then echo "$(date -u +%T) TIMEOUT after ${el}s: hub not answering (last: ${out:-nothing}; last old-boot answer ${last_rel:-never}s after the re-bind)"; exit 3; fi
	sleep 4
done
