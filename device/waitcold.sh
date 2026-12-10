#!/bin/bash
# Mac side. Wait until the hub answers from a cold-booted stock OS (no eighttest on the command line).
# usage: waitcold.sh [max seconds=420]
cd "$(dirname "$0")"
T0=$(date +%s); MAX=${1:-420}
while :; do
	el=$(( $(date +%s) - T0 ))
	out=$(EIGHT_TIMEOUT=5 ./hub.sh 'echo "kernel=$(uname -r) id=$(cut -c1-8 /proc/sys/kernel/random/boot_id) up=$(cut -d. -f1 /proc/uptime) visit=$(grep -c eighttest /proc/cmdline) end"' 2>/dev/null | tail -1 || true)
	case "$out" in *"5.15.47-mtk"*"visit=0 end") echo "$(date -u +%T) +${el}s cold stock: $out"; exit 0 ;; esac
	[ "$el" -le "$MAX" ] || { echo "$(date -u +%T) no cold stock boot after ${el}s (last: ${out:-nothing})"; exit 3; }
	sleep 5
done
