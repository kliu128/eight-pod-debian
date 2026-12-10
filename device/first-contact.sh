#!/bin/sh
# Runs on the STOCK hub (read-only): what is running now, and what the stock journal kept
# about the boots before this one.
echo "now: $(date -u +%FT%TZ) kernel=$(uname -r) uptime=$(cut -d' ' -f1 /proc/uptime)s boot_id=$(cut -c1-8 /proc/sys/kernel/random/boot_id)"
echo "cmdline: $(cut -c1-200 /proc/cmdline)"
echo "u-boot env: $(fw_printenv 2>/dev/null | grep -E '^(current_slot|boot_._success|retry_boot_.)=' | tr '\n' ' ')"
echo "wlan0: $(cat /sys/class/net/wlan0/operstate 2>&1) watchdog.open_timeout=$(cat /sys/module/watchdog/parameters/open_timeout 2>&1) handle_boot_enabled=$(cat /sys/module/watchdog/parameters/handle_boot_enabled 2>&1)"
echo "services: $(systemctl is-active frank capybara free-sleep free-sleep-stream nats-server tailscaled 2>&1 | tr '\n' ' ')"
echo "--- boots in the journal"
journalctl --list-boots --no-pager 2>&1 | tail -6
for b in -1 -2 -3; do
	journalctl -b $b -k --no-pager -o short-monotonic 2>/dev/null | grep -q . || continue
	echo "--- boot $b: $(journalctl -b $b --no-pager -o short-iso 2>/dev/null | sed -n '1p' | cut -c1-25) .. $(journalctl -b $b --no-pager -o short-iso 2>/dev/null | tail -1 | cut -c1-25)"
	journalctl -b $b -k --no-pager -o short-monotonic 2>/dev/null |
		grep -iE "Linux version|Kernel command line|Machine model|mmc2|sdio|wlan|mt76|wdt|watchdog|eighttest|reboot|Rebooting" |
		cut -c1-260 | head -40
done
