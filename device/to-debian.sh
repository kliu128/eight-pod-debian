#!/bin/sh
# Mac side: make Debian (slot b) the next boot: retry_boot_b=3, boot_b_success=0, then
# current_slot=b. Works on either OS. Every boot of Debian is then a trial for U-Boot: three
# boots that Debian does not mark healthy and the hub is back on the stock OS by itself.
# On the stock OS it first checks that slot b holds an installed Debian that U-Boot can
# boot, and that the U-Boot environment is intact. Without --yes it only shows what it would write.
# usage: to-debian.sh [--yes] [--reboot] [--force] [--once]
#   --reboot   reboot right after the switch
#   --force    write although slot b does not look bootable
#   --once     from the stock OS: a single attempt (retry_boot_b=1), for the first boot of a new install
cd "$(dirname "$0")" || exit 1
for a in "$@"; do
	case "$a" in --yes | --reboot | --force | --once) ;; *) echo "usage: to-debian.sh [--yes] [--reboot] [--force] [--once]" >&2; exit 2 ;; esac
done
exec ./hub.sh "sh -s -- to-debian $*" < slot-hub.sh
