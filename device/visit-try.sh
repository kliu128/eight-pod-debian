#!/bin/bash
# Mac side. Does the stock kernel boot (and get on the network) when kexec'd with this device tree?
# The visit ends by itself either way. usage: visit-try.sh <dtb> <tag>
cd "$(dirname "$0")"
DTB=$1; TAG=$2
./waitcold.sh 300 >/dev/null || { echo "hub is not on cold stock"; exit 3; }
if VISIT_DTB=$DTB ./visit.sh "$TAG" 150; then
	echo "RESULT $TAG ($(basename "$DTB")): BOOTS"
	./hub.sh 'grep -E "Kernel code|eightram|reserved" /proc/iomem | head -14 | tr "\n" ";"; echo; python3 /tmp/eight/ram.py regions 2>&1 | tr "\n" ";"; echo; cat /sys/class/net/wlan0/operstate' 2>&1 | cut -c1-600
	./hub.sh 'systemctl reboot' >/dev/null 2>&1; sleep 15
else
	echo "RESULT $TAG ($(basename "$DTB")): DOES NOT BOOT (or no network); the hub reset itself"
fi
./waitcold.sh 300
