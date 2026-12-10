#!/bin/bash
# Mac side. Start a self-ending stock "visit": kexec from the cold-booted stock OS into the same
# stock kernel with ../build/visit.dtb (reserved RAM log regions), watchdog armed, WiFi chip reset,
# and watchdog.open_timeout=<N> so the visit resets itself N s after it starts, whatever happens.
# Waits until the visit answers, then prints its boot id.
# usage: visit.sh <tag> [N=150]
set -euo pipefail
cd "$(dirname "$0")"
TAG=$1; N=${2:-150}
H=./hub.sh
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
$H 'grep -q "Eight Layer" /etc/os-release && [ "$(uname -r)" = 5.15.47-mtk+gd011e19cfc68 ]' || { echo "hub is not running the stock OS"; exit 1; }
$H 'grep -q eighttest /proc/cmdline' && { echo "hub is in a kexec visit already"; exit 1; }
$H 'mkdir -p /tmp/eight && chmod 700 /tmp/eight'
put() { local want; want=$(sha "$1"); if [ "$($H "sha256sum $2 2>/dev/null | cut -d' ' -f1")" = "$want" ]; then :; else $H --put "$1" "$2" >/dev/null; fi; }
for f in stock-assets.sh go-kexec.sh poke.py; do put $f /tmp/eight/$f; done
put ../build/kexec-static /tmp/eight/kexec
put ${VISIT_DTB:-../build/visit.dtb} /tmp/eight/visit.dtb
BEFORE=$($H 'cut -c1-8 /proc/sys/kernel/random/boot_id')
$H "set -e; cd /tmp/eight; chmod +x *.sh kexec; [ -f stock/Image ] || sh ./stock-assets.sh > /dev/null
sh ./go-kexec.sh stock/Image visit.dtb - \"\$(cat /proc/cmdline) eighttest=$TAG watchdog.open_timeout=$N\" armed wifireset ${VISIT_CPU:-max}" 2>&1 | grep -v kcore
T0=$(date +%s)
while :; do
	el=$(( $(date +%s) - T0 ))
	out=$(EIGHT_TIMEOUT=5 $H 'echo "id=$(cut -c1-8 /proc/sys/kernel/random/boot_id) up=$(cut -d. -f1 /proc/uptime) tag=$(grep -o "eighttest=[a-z0-9]*" /proc/cmdline) end"' 2>/dev/null | tail -1 || true)
	id=$(echo "$out" | sed -n 's/^id=\([0-9a-f]*\) .*/\1/p')
	if [ -n "$id" ] && [ "$id" != "$BEFORE" ]; then
		case "$out" in
		*"tag=eighttest=$TAG "*) echo "$(date -u +%T) +${el}s visit up: $out"; $H 'mkdir -p /tmp/eight && chmod 700 /tmp/eight'; $H --put ram.py /tmp/eight/ram.py >/dev/null; exit 0 ;;
		*) echo "$(date -u +%T) +${el}s hub cold-booted without the visit being seen: $out"; exit 2 ;;
		esac
	fi
	[ "$el" -le 300 ] || { echo "$(date -u +%T) hub not back after ${el}s"; exit 3; }
	sleep 4
done
