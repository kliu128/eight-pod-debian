#!/bin/sh
# Mac side: which OS the hub runs, the U-Boot slot variables, what boots next, the backups.
# Works on the stock OS and on Debian. Reads only.
# usage: slot-status.sh
cd "$(dirname "$0")" || exit 1
exec ./hub.sh 'sh -s -- status' < slot-hub.sh
