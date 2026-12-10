#!/bin/sh
# Mac side: ssh to the hub over Tailscale, pinning the SSH host keys that Tailscale publishes for it.
# usage: hub.sh '<remote command>'   |   hub.sh --put <local> <remote>
# env:   EIGHT_HOST (eight-pod)  the hub's machine name on the tailnet
#        EIGHT_IP                its address, to skip the lookup
#        EIGHT_KH                known_hosts file (default: ~/.cache/eight-pod/known_hosts)
#        EIGHT_TIMEOUT (15)      ssh connect timeout in seconds
# Settings can also live in local.env next to this script (not in git; see local.env.example).
HERE=$(dirname "$0")
[ -f "$HERE/local.env" ] && . "$HERE/local.env"
HOST=${EIGHT_HOST:-eight-pod}
KH="${EIGHT_KH:-${XDG_CACHE_HOME:-$HOME/.cache}/eight-pod/known_hosts}"
# an empty file (no such peer last time) is looked up again
if [ ! -s "$KH" ]; then
  mkdir -p "$(dirname "$KH")"
  tailscale status --json | EIGHT_HOST="$HOST" EIGHT_IP="${EIGHT_IP:-}" python3 -I -c '
import json,os,sys
d=json.load(sys.stdin)
for p in d["Peer"].values():
    if p.get("HostName")==os.environ["EIGHT_HOST"]:
        ip=os.environ["EIGHT_IP"] or p["TailscaleIPs"][0]
        for k in p.get("sshHostKeys") or []: print(ip+" "+k)' > "$KH"
fi
IP=${EIGHT_IP:-$(sed -n '1s/ .*//p' "$KH")}
if [ -z "$IP" ]; then
  echo "hub.sh: no tailnet peer named '$HOST' that publishes SSH host keys" >&2
  exit 1
fi
SSH="ssh -o BatchMode=yes -o ConnectTimeout=${EIGHT_TIMEOUT:-15} -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$KH -o ServerAliveInterval=10 root@$IP"
if [ "$1" = "--put" ]; then
  L=$2; R=$3
  SUM=$(shasum -a 256 "$L" | awk '{print $1}')
  $SSH "mkdir -p \"\$(dirname '$R')\" && cat > '$R' && sha256sum '$R'" < "$L" | awk -v s="$SUM" '{ if ($1==s) print "ok " $2; else { print "SHA MISMATCH " $2; exit 1 } }'
else
  exec $SSH "$@"
fi
