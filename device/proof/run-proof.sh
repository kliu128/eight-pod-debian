#!/bin/bash
# Mac side: run one proof boot of ../../build/<name>/proof.itb through the hub's U-Boot.
#   run-proof.sh [name=proof]
# Stages the image on boot_b, arms slot b for exactly one attempt, reboots stock and waits for
# the hub to come back. Prints when the next stock kernel started, relative to the reboot request
# (a plain stock reboot is about 24 s; anything the slot b attempt costs comes on top).
# Log: ../../build/proof-runs/<name>-<time>.log
set -uo pipefail
cd "$(dirname "$0")/.."
NAME=${1:-proof}
ITB=../build/$NAME/proof.itb
[ -s "$ITB" ] || { echo "missing $ITB"; exit 1; }
mkdir -p ../build/proof-runs
L=../build/proof-runs/$NAME-$(date -u +%H%M%S).log
exec > >(tee "$L") 2>&1
H=./hub.sh
echo "$(date -u +%T) proof boot of $NAME ($(shasum -a 256 "$ITB" | cut -c1-12))"
$H --put "$ITB" /tmp/eight-proof.itb > /dev/null && $H --put proof/proof-hub.sh /tmp/eight-proof-hub.sh > /dev/null || { echo "upload failed"; exit 1; }
EIGHT_TIMEOUT=20 $H "bash /tmp/eight-proof-hub.sh stage /tmp/eight-proof.itb $(shasum -a 256 "$ITB" | cut -d' ' -f1)" | tail -2
BEFORE=$(EIGHT_TIMEOUT=10 $H 'cut -c1-8 /proc/sys/kernel/random/boot_id')
EIGHT_TIMEOUT=15 $H 'bash /tmp/eight-proof-hub.sh arm && sync' || { echo "ARM FAILED, not rebooting"; exit 1; }
T0=$(date +%s)
EIGHT_TIMEOUT=10 $H 'systemctl reboot' > /dev/null 2>&1
while :; do
	el=$(($(date +%s) - T0))
	out=$(EIGHT_TIMEOUT=4 $H 'echo "kernel=$(uname -r) id=$(cut -c1-8 /proc/sys/kernel/random/boot_id) up=$(cut -d" " -f1 /proc/uptime) slot=$(fw_printenv -n current_slot) retry_b=$(fw_printenv -n retry_boot_b) cmdline=[$(cat /proc/cmdline)] end"' 2> /dev/null | tail -1)
	id=$(echo "$out" | sed -n 's/.* id=\([0-9a-f]*\) .*/\1/p')
	if [ -n "$id" ] && [ "$id" != "$BEFORE" ]; then
		now=$(($(date +%s) - T0))
		up=$(echo "$out" | sed -n 's/.* up=\([0-9.]*\) .*/\1/p')
		echo "$(date -u +%T) BACK at +${now}s: $out"
		echo "RESULT $NAME: next kernel started $(python3 -c "print(round($now - $up, 1))") s after the reboot request (plain reboot: about 24 s)"
		exit 0
	fi
	[ "$el" -le 900 ] || { echo "$(date -u +%T) NOT BACK after ${el}s"; exit 3; }
	sleep 2
done
