# Runs on the stock OS after the final return: state, services, bootloader variables, and the
# hashes of every eMMC area that stock itself does not write (same list as the baseline).
echo "kernel $(uname -r) boot $(cut -c1-8 /proc/sys/kernel/random/boot_id) up $(cut -d' ' -f1 /proc/uptime)s cmdline [$(cat /proc/cmdline)]"
for u in frank capybara free-sleep free-sleep-stream nats-server NetworkManager tailscaled; do printf '%s=%s ' $u "$(systemctl is-active $u 2>&1)"; done; echo
echo "failed units: [$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')]"
fw_printenv 2> /dev/null | grep -E "^(boot_a_success|boot_b_success|retry_boot_a|retry_boot_b)=" | tr '\n' ' '; echo
echo "short_boots=$(cat /persistent/oops-watchdog/short_boots 2> /dev/null)"
for p in mmcblk0boot0 mmcblk0boot1 mmcblk0p1 mmcblk0p2 mmcblk0p3 mmcblk0p4 mmcblk0p6 mmcblk0p7; do
	echo "$(sha256sum < /dev/$p | cut -d' ' -f1) $p $(cat /sys/class/block/$p/size)"
done
