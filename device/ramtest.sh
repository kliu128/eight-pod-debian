#!/bin/bash
# Mac side. Does RAM content survive a watchdog reset, the boot loader and a stock cold boot?
#   visit 1: write a known pattern into the reserved regions, let the visit end by watchdog reset
#   cold boot, then visit 2: compare. Ends with a clean reboot. Stock kernel only, nothing on flash.
set -euo pipefail
cd "$(dirname "$0")"
H=./hub.sh
./visit.sh ram1 120
$H 'cd /tmp/eight; python3 ram.py testwrite; timeout 30 systemctl stop free-sleep free-sleep-stream capybara frank nats-server 2>/dev/null; journalctl --sync; sync; echo u > /proc/sysrq-trigger; echo "quiesced at uptime $(cut -d. -f1 /proc/uptime)s"' 2>&1 | tail -12
sleep 20
./waitcold.sh 300
./visit.sh ram2 150
$H 'cd /tmp/eight; python3 ram.py testcheck'
$H 'systemctl reboot' >/dev/null 2>&1 || true
sleep 15
./waitcold.sh 300
