#!/bin/sh
# Mac side: make the stock OS the next boot (U-Boot's current_slot=a). Works on either OS:
# on Debian through eight-slot, on the stock OS with its fw_setenv (read back afterwards).
# Without --yes it only shows what it would write.
# usage: to-stock.sh [--yes] [--reboot]
#   --reboot   on Debian: reboot into the stock OS right away
cd "$(dirname "$0")" || exit 1
for a in "$@"; do
	case "$a" in --yes | --reboot) ;; *) echo "usage: to-stock.sh [--yes] [--reboot]" >&2; exit 2 ;; esac
done
exec ./hub.sh "sh -s -- to-stock $*" < slot-hub.sh
