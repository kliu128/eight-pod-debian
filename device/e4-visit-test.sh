#!/bin/bash
# Mac side. E4: prove the "self-ending stock visit" on the real stock kernel, with no Debian involved.
#   kexec stock -> stock (classic syscall, explicit DTB, watchdog armed, WiFi chip reset) with
#   watchdog.open_timeout=<N> appended to the stock command line. The stock OS never opens
#   /dev/watchdog, so its kernel must stop feeding the hardware watchdog N s after the driver
#   probes, and the SoC must reset ~31 s later and cold-boot the normal stock OS.
# Before the reset is due the stock file systems are synced and remounted read-only, so the
# reset hits a quiesced system.
# usage: e4-visit-test.sh [N=90]
set -euo pipefail
cd "$(dirname "$0")"
N=${1:-90}
H=./hub.sh
B=../build
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
$H 'grep -q "Eight Layer" /etc/os-release && [ "$(uname -r)" = 5.15.47-mtk+gd011e19cfc68 ]' || { echo "hub is not running the stock OS"; exit 1; }
$H 'grep -q eighttest /proc/cmdline' && { echo "hub is in a kexec'd boot already; cold-boot it first"; exit 1; }
$H 'mkdir -p /tmp/eight && chmod 700 /tmp/eight'
put() { local want; want=$(sha "$1"); if [ "$($H "sha256sum $2 2>/dev/null | cut -d' ' -f1")" = "$want" ]; then echo "same $2"; else $H --put "$1" "$2"; fi; }
for f in stock-assets.sh go-kexec.sh poke.py; do put $f /tmp/eight/$f; done
put $B/kexec-static /tmp/eight/kexec
BEFORE=$($H 'cut -c1-8 /proc/sys/kernel/random/boot_id')
$H "set -e; cd /tmp/eight; chmod +x *.sh kexec; [ -f stock/Image ] || sh ./stock-assets.sh > /dev/null
echo \"open_timeout now: \$(cat /sys/module/watchdog/parameters/open_timeout)\"
sh ./go-kexec.sh stock/Image stock/stock.dtb - \"\$(cat /proc/cmdline) eighttest=e4 watchdog.open_timeout=$N\" armed wifireset"
T0=$(date +%s); echo "$(date -u +%T) sent (boot before: $BEFORE)"
visit=; quiesced=
while :; do
	el=$(( $(date +%s) - T0 ))
	out=$(EIGHT_TIMEOUT=5 $H 'echo "id=$(cut -c1-8 /proc/sys/kernel/random/boot_id) up=$(cut -d. -f1 /proc/uptime) ot=$(cat /sys/module/watchdog/parameters/open_timeout) e4=$(grep -c eighttest=e4 /proc/cmdline) wlan=$(cat /sys/class/net/wlan0/operstate 2>&1)"' 2>/dev/null | tail -1 || true)
	id=$(echo "$out" | sed -n 's/^id=\([0-9a-f]*\) .*/\1/p'); up=$(echo "$out" | sed -n 's/.* up=\([0-9]*\) .*/\1/p')
	if [ -n "$id" ] && [ "$id" != "$BEFORE" ]; then
		case "$out" in
		*"e4=1"*)
			if [ -z "$visit" ]; then visit=$id; echo "$(date -u +%T) +${el}s VISIT up: $out"
				EIGHT_TIMEOUT=8 $H 'dmesg | grep -iE "Kernel command line|mtk-wdt|mmc2" | cut -c1-230 | head -8; python3 - <<PY
import ctypes,mmap,os
fd=os.open("/dev/mem",os.O_RDONLY|os.O_SYNC)
def rd(a):
    m=mmap.mmap(fd,0x1000,mmap.MAP_SHARED,mmap.PROT_READ,offset=a&~0xfff); return ctypes.c_uint32.from_buffer_copy(m[a&0xffc:(a&0xffc)+4]).value
print("WDT_MODE=0x%08x WDT_STA=0x%08x gpio126_dout=%d" % (rd(0x10007000), rd(0x1000700c), (rd(0x100050d0)>>30)&1))
PY
systemctl is-active tailscaled frank capybara | tr "\n" " "' 2>&1 | sed 's/^/    /' || true
			fi
			if [ -z "$quiesced" ] && [ "${up:-0}" -ge $((N - 45)) ]; then
				quiesced=1
				echo "$(date -u +%T) +${el}s quiescing the stock OS (uptime ${up}s): $(EIGHT_TIMEOUT=8 $H 'timeout 40 systemctl stop free-sleep free-sleep-stream capybara frank nats-server 2>/dev/null; journalctl --sync; sync; mount -o remount,ro /persistent 2>&1; echo u > /proc/sysrq-trigger; sleep 1; grep -E " (/|/persistent) " /proc/mounts | cut -d" " -f2,4 | cut -c1-40 | tr "\n" ";"' 2>&1 | tail -1)"
			fi
			if [ "${up:-0}" -ge $((N + 90)) ]; then
				echo "$(date -u +%T) +${el}s FAIL: still up at uptime ${up}s, the watchdog did not end the visit; rebooting cleanly"
				EIGHT_TIMEOUT=8 $H 'systemctl reboot' || true; exit 1
			fi ;;
		*)
			echo "$(date -u +%T) +${el}s COLD BOOT up: $out"
			if [ -n "$visit" ]; then echo "RESULT: PASS - the visit ended by itself and the hub cold-booted the stock OS"; exit 0; fi
			echo "RESULT: the kexec'd visit was never seen (the hub reset before answering, or the kexec failed)"; exit 2 ;;
		esac
	fi
	if [ "$el" -gt 600 ]; then echo "$(date -u +%T) TIMEOUT after ${el}s: hub not back (last: ${out:-no answer})"; exit 3; fi
	sleep 5
done
