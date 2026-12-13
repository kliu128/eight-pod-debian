#!/bin/sh
# Mac side: what the hub's automatic updates did last, what is waiting, when the next run
# is. For the installed Debian system. Reads only.
# usage: update-status.sh
cd "$(dirname "$0")" || exit 1
exec ./hub.sh 'sh -s' <<'HUB'
LOG=/var/log/unattended-upgrades/unattended-upgrades.log
command -v unattended-upgrade > /dev/null || { echo "unattended-upgrades is not installed here ($(uname -r))"; exit 1; }
echo "running kernel $(uname -r), up $(( $(cut -d. -f1 /proc/uptime) / 3600 )) h"
echo "--- timers"
systemctl list-timers --all --no-pager 2> /dev/null | grep -E 'NEXT|apt-daily' | cut -c1-140
for u in apt-daily.service apt-daily-upgrade.service; do
	echo "$u: last result $(systemctl show "$u" -p Result --value), conditions met: $(systemctl show "$u" -p ConditionResult --value)"
done
echo "--- last runs ($LOG)"
grep -E 'Packages that will be upgraded|All upgrades installed|No packages found|ERROR|WARNING|kept back' "$LOG" 2> /dev/null | tail -n 8 | cut -c1-200
echo "--- waiting now (kernel, firmware and boot tools wait for an apt upgrade by hand)"
apt list --upgradable 2> /dev/null | grep 'upgradable from' | cut -c1-120
[ ! -e /run/reboot-required ] || echo "a package asks for a reboot: $(tr '\n' ' ' < /run/reboot-required.pkgs 2> /dev/null)"
true
HUB
