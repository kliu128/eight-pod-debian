#!/bin/bash
# Mac side: watch the hub after a hand-off and report every state it shows up in.
#   watch.sh <previous boot id prefix> [max minutes]
# Prints one line per new boot seen (kernel, model, command line). For a stock "visit" after a
# kexec return it saves /chosen/eight-test-log to ../build/returns/ and prints the reason.
# Exits when it sees Debian, or a stock boot that is not a return visit, or on timeout.
# env: HOLD_MIN=<n>  on first contact with Debian run "eight-hold <n>" (extends the dead-man)
#      VISIT_REBOOT=0  do not reboot the stock OS after saving a return visit's log (default: clean
#                      reboot, so the visit ends in a normal cold boot instead of the watchdog reset)
cd "$(dirname "$0")"
LAST=${1:-none}; MAXMIN=${2:-25}
TS=$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)
R=../build/returns; mkdir -p "$R"
end=$(( $(date +%s) + MAXMIN * 60 )); ts_prev=
decode() { python3 -I -c '
import sys,base64,gzip,re
m=re.search(r"eightlog=([A-Za-z0-9_-]+)",sys.stdin.read())
if m:
    s=m.group(1); s+="="*(-len(s)%4)
    try: print(gzip.decompress(base64.urlsafe_b64decode(s)).decode(errors="replace"))
    except Exception as e: print("eightlog decode failed:",e)'; }
while [ "$(date +%s)" -lt "$end" ]; do
	on=$($TS status 2>/dev/null | grep -E "eight-pod" | grep -q offline && echo offline || echo online)
	if [ "$on" != "$ts_prev" ]; then echo "$(date -u +%T) tailscale: $on"; ts_prev=$on; fi
	out=$(EIGHT_TIMEOUT=6 ./hub.sh 'echo "kernel=$(uname -r) boot_id=$(cut -c1-8 /proc/sys/kernel/random/boot_id) uptime=$(cut -d" " -f1 /proc/uptime) model=[$(tr -d "\0" < /proc/device-tree/model)] cmdline=[$(cut -c1-160 /proc/cmdline)]"' 2>/dev/null | tail -1)
	id=$(echo "$out" | sed -n 's/.*boot_id=\([0-9a-f]*\).*/\1/p')
	if [ -n "$id" ] && [ "$id" != "$LAST" ]; then
		LAST=$id
		echo "$(date -u +%T) UP ${out:0:330}"
		case "$out" in
		*deb13*)
			if [ -n "${HOLD_MIN:-}" ]; then echo "$(date -u +%T) hold: $(EIGHT_TIMEOUT=8 ./hub.sh "eight-hold $HOLD_MIN" 2>&1 | tail -1 | cut -c1-150)"; fi
			exit 0 ;;
		*eighttest=return*)
			f=$R/return-$(date -u +%H%M%S)
			EIGHT_TIMEOUT=8 ./hub.sh 'cat /proc/device-tree/chosen/eight-test-log' > "$f.log.gz" 2>/dev/null
			EIGHT_TIMEOUT=8 ./hub.sh 'cat /proc/cmdline' > "$f.cmdline" 2>/dev/null
			if gunzip -c "$f.log.gz" > "$f.log" 2>/dev/null; then echo "$(date -u +%T) RETURN VISIT: log saved $f.log ($(wc -c < "$f.log") bytes): $(head -1 "$f.log" | cut -c1-150)"; else echo "$(date -u +%T) RETURN VISIT: no log in /chosen"; fi
			decode < "$f.cmdline" | sed 's/^/    summary: /' | cut -c1-200 | head -24
			EIGHT_TIMEOUT=8 ./hub.sh 'echo "visit: uptime=$(cut -d" " -f1 /proc/uptime) wdt_open_timeout=$(cat /sys/module/watchdog/parameters/open_timeout 2>&1) wlan=$(cat /sys/class/net/wlan0/operstate 2>&1)"' 2>/dev/null | tail -1
			if [ "${VISIT_REBOOT:-1}" = 1 ] && [ -s "$f.log" ]; then
				EIGHT_TIMEOUT=8 ./hub.sh 'systemctl reboot' > /dev/null 2>&1; echo "$(date -u +%T) asked the stock OS for a clean reboot"
			fi
			;;
		*)
			# cold-booted stock: look for a summary left on the previous boot's command line
			EIGHT_TIMEOUT=10 ./hub.sh 'journalctl -k -b -1 --no-pager -o cat 2>/dev/null | grep -m1 "Kernel command line"' > "$R/prev-cmdline-$id.txt" 2>/dev/null
			if grep -q eightlog= "$R/prev-cmdline-$id.txt"; then echo "$(date -u +%T) previous boot was a return visit:"; decode < "$R/prev-cmdline-$id.txt" | sed 's/^/    summary: /' | cut -c1-200 | head -24; fi
			exit 0 ;;
		esac
	fi
	sleep 6
done
echo "$(date -u +%T) TIMEOUT: hub not back after $MAXMIN min (last answer: ${out:-none}, tailscale: $ts_prev)"
