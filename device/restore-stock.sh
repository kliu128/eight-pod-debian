#!/bin/bash
# Mac side: put slot b of the hub back to the vendor images that backup-stock.sh saved in
# /persistent/eight-backup (boot_b.img.gz, rootfs_b.img.gz and the sha256 of each image).
# Run it while the STOCK OS is up and U-Boot points at it (to-stock.sh --yes, reboot).
#
#   restore-stock.sh            show what would be written (fast checks only)
#   restore-stock.sh --verify   also read both archives: sha256 and size must match. Minutes.
#                               Writes nothing.
#   restore-stock.sh --yes      verify, then write boot_b and rootfs_b and read both back
#
# Only those two partitions are written. The U-Boot environment is not touched: with
# current_slot=a the stock OS boots whatever boot_b_success / retry_boot_b say (the values
# from before the install are in /persistent/eight-backup/uboot-env.txt).
# The long modes run detached on the hub (they survive a dropped connection) and are
# followed from here; the hub-side log is /tmp/eight/restore.log.
set -euo pipefail
cd "$(dirname "$0")"
H=./hub.sh
MODE=plan
case "${1:-}" in
'') ;;
--verify) MODE=verify ;;
--yes) MODE=write ;;
*) sed -n '2,/^# followed from here/p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
if [ "$MODE" = plan ]; then
	exec $H 'bash -s -- plan' < restore-stock-hub.sh
fi
$H 'mkdir -p /tmp/eight && chmod 700 /tmp/eight'
$H --put restore-stock-hub.sh /tmp/eight/restore-stock-hub.sh > /dev/null
# the fast checks first, in the foreground: a refusal shows at once
$H 'bash /tmp/eight/restore-stock-hub.sh plan' | sed '/^RESULT: PLAN OK/d'
$H "cd /tmp/eight && : > restore.log && setsid nohup bash ./restore-stock-hub.sh $MODE >> restore.log 2>&1 < /dev/null & echo \"started on the hub ($MODE)\""
seen=0
T0=$(date +%s)
while :; do
	sleep 10
	out=$(EIGHT_TIMEOUT=8 $H 'cat /tmp/eight/restore.log' 2> /dev/null || true)
	n=$(printf '%s\n' "$out" | grep -c . || true)
	if [ "$n" -gt "$seen" ]; then
		printf '%s\n' "$out" | sed -n "$((seen + 1)),\$p"
		seen=$n
	fi
	if printf '%s\n' "$out" | grep -q '^RESULT: '; then
		printf '%s\n' "$out" | grep -q '^RESULT: \(VERIFIED\|RESTORED\)' && exit 0
		exit 1
	fi
	if [ $(($(date +%s) - T0)) -gt 5400 ]; then
		echo "no result after 90 min; the run may still be going on the hub: hub.sh 'cat /tmp/eight/restore.log'"
		exit 3
	fi
done
