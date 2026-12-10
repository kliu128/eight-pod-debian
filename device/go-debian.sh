#!/bin/bash
# Mac side. Stage everything in the hub's RAM disk and kexec from the stock OS into the Debian RAM image.
# usage: go-debian.sh [noemmc|emmc] ["extra kernel args"]
# env:   BUILD=<dir>  OVERLAY="<dir> [<dir>...]"  DEADMAN_MIN (20)  HEALTH_MIN (5)  WDT (armed|off)  WIFI (wifireset|nowifireset)  POST=<script run after boot>
#        WIFI_PREFER: SSID of the saved WiFi network the RAM system uses first; empty = the stock order
#        local.env (not in git; see local.env.example) can hold defaults for these
set -euo pipefail
cd "$(dirname "$0")"
if [ -f ./local.env ]; then . ./local.env; fi
B=${BUILD:-../build}   # BUILD=../build-full boots the full (apt/DKMS) variant; the DTBs always come from ../build
D=../build/dtb
VARIANT=${1:-noemmc}; EXTRA=${2:-}
case "$VARIANT" in
noemmc) DTB=$D/mt8365-eight-pod-noemmc.dtb ;;
emmc) DTB=$D/mt8365-eight-pod.dtb ;;
*) echo "usage: $0 [noemmc|emmc] [extra args]"; exit 2 ;;
esac
# iomem=relaxed: lets root read/poke the GPIO and watchdog registers through /dev/mem (reset-line
# verification in the return path, diagnostics); test image only.
CMDLINE="console=ttyS0,921600n8 panic=10 net.ifnames=0 systemd.gpt_auto=0 watchdog.open_timeout=120 iomem=relaxed $EXTRA"
H=./hub.sh
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# refuse to start from anything but the stock OS
$H 'grep -q "Eight Layer" /etc/os-release && [ "$(uname -r)" = 5.15.47-mtk+gd011e19cfc68 ]' || { echo "hub is not running the stock OS"; exit 1; }
$H 'mkdir -p /tmp/eight && chmod 700 /tmp/eight'
put() { # local remote : skip when the remote copy already matches
	local want; want=$(sha "$1")
	if [ "$($H "sha256sum $2 2>/dev/null | cut -d' ' -f1")" = "$want" ]; then echo "same $2"; else $H --put "$1" "$2"; fi
}
for f in stock-assets.sh stage.sh go-kexec.sh poke.py; do put $f /tmp/eight/$f; done
put ../build/kexec-static /tmp/eight/kexec
put $B/vmlinuz /tmp/eight/vmlinuz
put "$DTB" /tmp/eight/board.dtb
put $B/initrd-base.cpio /tmp/eight/initrd-base.cpio
# OVERLAY="<local dir> ...": files copied over the Debian root at boot (quick fixes without an image rebuild)
$H 'rm -rf /tmp/eight/eight-root'
for o in ${OVERLAY:-}; do COPYFILE_DISABLE=1 tar -C "$o" -cf - . | $H 'mkdir -p /tmp/eight/eight-root && tar -C /tmp/eight/eight-root -xf - && chown -R -h 0:0 /tmp/eight/eight-root && echo "overlay files: $(find /tmp/eight/eight-root ! -type d | wc -l)"'; done
if [ -n "${POST:-}" ]; then put "$POST" /tmp/eight/post.sh; else $H 'rm -f /tmp/eight/post.sh'; fi
$H "set -e; cd /tmp/eight; chmod +x *.sh kexec
[ -f stock/Image ] || sh ./stock-assets.sh >/dev/null
DEADMAN_MIN=${DEADMAN_MIN:-20} HEALTH_MIN=${HEALTH_MIN:-5} WIFI_PREFER='${WIFI_PREFER-}' sh ./stage.sh
cat initrd-base.cpio stage.cpio.gz > initrd.img
rm -f stage.cpio.gz
ls -la initrd.img | awk '{print \$5, \$9}'
echo \"before: boot_id=\$(cut -c1-8 /proc/sys/kernel/random/boot_id) utc=\$(date -u +%T)\"
sh ./go-kexec.sh vmlinuz board.dtb initrd.img '$CMDLINE' ${WDT:-armed} ${WIFI:-wifireset}"
date -u +"sent %T"
