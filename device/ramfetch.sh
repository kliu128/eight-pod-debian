#!/bin/bash
# Mac side. After the hub has cold-booted the stock OS: start a short stock kexec visit that can
# see the reserved RAM log regions, save every valid log to ../build/ramlogs/<time>/, then ask
# the stock OS for a clean reboot. The visit ends by itself (watchdog) if anything goes wrong.
set -euo pipefail
cd "$(dirname "$0")"
H=./hub.sh
D=../build/ramlogs/$(date -u +%H%M%S); mkdir -p "$D"
./visit.sh ramr 150
$H 'cd /tmp/eight; rm -rf ramdump; python3 ram.py dump ramdump' | tee "$D/dump.txt"
$H 'cd /tmp/eight/ramdump 2>/dev/null && tar -cf - . 2>/dev/null' | tar -C "$D" -xf - 2>/dev/null || true
$H 'systemctl reboot' >/dev/null 2>&1 || true
# the board device tree reserves only the region at 0x70000000 now: logs elsewhere are leftovers from older runs
best=$(ls "$D"/ramlog-070000000-*-ok.bin 2>/dev/null | tail -1 || true)
[ -n "$best" ] || best=$(ls "$D"/ramlog-*-ok.bin 2>/dev/null | sed 's/.*-seq\([0-9]*\)-ok.bin/\1 &/' | sort -n | tail -1 | cut -d' ' -f2- || true)
if [ -n "$best" ] && gunzip -c "$best" > "$D/log.txt" 2>/dev/null; then echo "saved $D/log.txt ($(wc -c < "$D/log.txt" | tr -d ' ') bytes) from $(basename "$best")"; head -3 "$D/log.txt" | cut -c1-200; else echo "no intact log found (see $D)"; fi
sleep 15
./waitcold.sh 300
