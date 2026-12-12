#!/bin/bash
# Mac side: boot the Debian installed in slot b by kexec from the stock OS, with exactly the
# kernel, initrd and device tree U-Boot would load from boot_b (taken out of the FIT image
# there, every sha256 checked) and the append line of its menu.
# The U-Boot environment is not touched and must point at slot a: any reset or reboot of the
# rehearsed system lands in the stock OS. Use it after eight-install, before to-debian.sh.
# usage: rehearse-installed.sh
set -euo pipefail
cd "$(dirname "$0")"
H=./hub.sh
$H 'grep -q "Eight Layer" /etc/os-release' || { echo "the hub is not running the stock OS"; exit 1; }
$H 'mkdir -p /tmp/eight && chmod 700 /tmp/eight'
for f in go-kexec.sh poke.py; do $H --put $f /tmp/eight/$f > /dev/null; done
$H --put ../build/kexec-static /tmp/eight/kexec > /dev/null
$H --put ../install/fit-extract.py /tmp/eight/fit-extract.py > /dev/null
$H 'set -e; cd /tmp/eight; chmod +x kexec go-kexec.sh
[ "$(fw_printenv -n current_slot)" = a ] || { echo "current_slot is not a: a reset would not land in the stock OS"; exit 1; }
mkdir -p bb; mountpoint -q bb || mount -o ro /dev/disk/by-partlabel/boot_b bb
ITB=$(sed -n "s|^   kernel /||p" bb/extlinux/extlinux.conf | head -n 1)
APPEND=$(sed -n "s/^   append //p" bb/extlinux/extlinux.conf | head -n 1)
rm -rf x; python3 fit-extract.py "bb/$ITB" x; rc=$?
umount bb
[ $rc = 0 ] && [ -s x/Image ] && [ -s x/initrd.img ] && [ -s x/board.dtb ] || { echo "could not unpack $ITB"; exit 1; }
echo "from boot_b:/$ITB: Image $(stat -c %s x/Image), initrd $(stat -c %s x/initrd.img), dtb $(stat -c %s x/board.dtb) bytes"
echo "append: $APPEND"
echo "before: boot_id=$(cut -c1-8 /proc/sys/kernel/random/boot_id) utc=$(date -u +%T)"
sh ./go-kexec.sh x/Image x/board.dtb x/initrd.img "$APPEND" armed wifireset'
date -u +"sent %T"
