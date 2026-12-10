# Runs on a fresh Debian RAM boot (full image, eMMC visible and read-only): basics.
echo "boot $(cut -c1-8 /proc/sys/kernel/random/boot_id) $(uname -r) up $(cut -d' ' -f1 /proc/uptime)s"
echo "health: $(journalctl -b -u net-health --no-pager -o cat | tail -2 | tr '\n' '|')"
set -- $(ip -4 route show default | awk '{ for (i = 1; i < NF; i++) { if ($i == "via") g = $(i + 1); if ($i == "dev") d = $(i + 1) } } END { print g, d }')
echo "gateway $1 on $2: $(ping -n -q -c 2 -W 2 -I "$2" "$1" 2>&1 | tail -2 | tr '\n' ' ')"
for d in mmcblk0 mmcblk0boot0 mmcblk0boot1; do printf '%s ro=%s ' $d "$(cat /sys/block/$d/ro)"; done
echo "writable partitions: [$(for p in /dev/mmcblk0p*; do [ "$(blockdev --getro $p)" = 0 ] && echo $p; done | tr '\n' ' ')] mounted from eMMC: $(grep -c mmcblk /proc/mounts)"
echo "watcher: $(systemctl is-active eight-uart-unhold) | $(journalctl -b -u eight-uart-unhold --no-pager -o cat | tail -4 | tr '\n' '|')"
echo "failed units: $(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"
uart-xon --status 0x11003000 0x11004000
eight-hold | head -1
