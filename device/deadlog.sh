#!/bin/bash
# Mac side. For a test kernel that was placed with "kexec --mem-min=0x90200000" and died before it
# could log anything: after the hub has cold-booted the stock OS, start a stock visit with
# ../build/visit-dbg.dtb (the usual RAM log regions plus the window 0x92000000-0x93000000,
# where that kernel's static log buffer lies), save the RAM logs and the window, then ask the
# stock OS for a clean reboot. Prints the dead kernel's log text if the window still holds it.
set -euo pipefail
cd "$(dirname "$0")"
H=./hub.sh
D=../build/ramlogs/$(date -u +%H%M%S)-dead; mkdir -p "$D"
WIN=${WIN:-0x92000000}
VISIT_DTB=${VISIT_DTB:-../build/visit-dbg.dtb} ./visit.sh ramd 200
$H 'cd /tmp/eight; rm -rf ramdump; python3 ram.py dump ramdump; python3 ram.py raw '"$WIN"' 0x1000000 /tmp/eight/window.bin && gzip -1 -f /tmp/eight/window.bin' | tee "$D/dump.txt"
$H 'cd /tmp/eight/ramdump 2>/dev/null && tar -cf - . 2>/dev/null' | tar -C "$D" -xf - 2>/dev/null || true
$H 'cat /tmp/eight/window.bin.gz' > "$D/window-92000000.bin.gz" || true
$H 'systemctl reboot' >/dev/null 2>&1 || true
# the board device tree reserves only the region at 0x70000000 now: logs elsewhere are leftovers from older runs
best=$(ls "$D"/ramlog-070000000-*-ok.bin 2>/dev/null | tail -1 || true)
[ -n "$best" ] || best=$(ls "$D"/ramlog-*-ok.bin 2>/dev/null | sed 's/.*-seq\([0-9]*\)-ok.bin/\1 &/' | sort -n | tail -1 | cut -d' ' -f2- || true)
if [ -n "$best" ] && gunzip -c "$best" > "$D/log.txt" 2>/dev/null; then echo "saved $D/log.txt ($(wc -c < "$D/log.txt" | tr -d ' ') bytes) from $(basename "$best")"; fi
if gunzip -c "$D/window-92000000.bin.gz" > "$D/window.bin" 2>/dev/null; then
	LC_ALL=C strings -n 6 "$D/window.bin" > "$D/window-strings.txt" || true
	echo "window: $(wc -c < "$D/window.bin" | tr -d ' ') bytes, $(wc -l < "$D/window-strings.txt" | tr -d ' ') strings; 'Linux version' lines:"
	grep -a "Linux version" "$D/window-strings.txt" | cut -c1-120 | head -5 || true
fi
sleep 15
./waitcold.sh 300
