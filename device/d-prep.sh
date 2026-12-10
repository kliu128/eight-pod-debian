# runs on the hub (Debian RAM system, full image) before the menu kexec test
echo "boot $(cut -c1-8 /proc/sys/kernel/random/boot_id) kernel $(uname -r) up $(cut -d' ' -f1 /proc/uptime)"
eight-hold 150 | tail -n 1
for d in /sys/block/mmcblk0 /sys/block/mmcblk0boot0 /sys/block/mmcblk0boot1; do echo "$(basename $d) ro=$(cat $d/ro) force_ro=$(cat $d/force_ro)"; done
echo "partitions not read-only: [$(for p in /dev/mmcblk0p*; do [ "$(blockdev --getro $p)" = 0 ] && echo $p; done | tr '\n' ' ')] mounted from eMMC: [$(grep -c mmcblk /proc/mounts)]"
nmcli -t -f DEVICE,STATE,CONNECTION device | head -n 1
echo "--- regenerate the initrd of the running kernel (adds the eMMC read-only rule)"
update-initramfs -u -k "$(uname -r)" 2>&1 | tail -n 4
lsinitramfs "/boot/initrd.img-$(uname -r)" | grep -E "00-eight-emmc-ro|sbin/blockdev|scripts/eightram|init-top/00-eight-wdt|mtk_wdt|mtk-sd|modprobe.d/eight|mt7663s|btmtksdio"
echo "--- console and clock drivers for the initrd"
grep -E "CONFIG_VT_CONSOLE=|CONFIG_DUMMY_CONSOLE=|CONFIG_SERIAL_8250_MT6577=|CONFIG_COMMON_CLK_MT8365=|CONFIG_MTK_PMIC_WRAP=|CONFIG_PINCTRL_MT8365=" "/boot/config-$(uname -r)" | tr '\n' ' '; echo
echo "initrd: clk modules $(lsinitramfs "/boot/initrd.img-$(uname -r)" | grep -c "clk-mt8365"), all clk $(lsinitramfs "/boot/initrd.img-$(uname -r)" | grep -c "/drivers/clk/"), 8250_mtk $(lsinitramfs "/boot/initrd.img-$(uname -r)" | grep -c "8250_mtk"); conf/modules: $(T=$(mktemp -d); (cd $T && unmkinitramfs "/boot/initrd.img-$(uname -r)" . 2>/dev/null; cat conf/modules main/conf/modules 2>/dev/null | grep -v "^#" | tr '\n' ' '); rm -rf $T)"
echo "consoles now: $(tr '\n' ';' < /proc/consoles) tty0: $(ls /dev/tty0 2>&1)"
ls -la /boot/initrd.img-* | cut -c24-
echo "-d --mem-min=0x90200000" > /run/eight-kexec.opts
echo "--- regenerate the boot menu from /etc/default/u-boot"
u-boot-update 2>&1 | tail -n 1
grep -E "^[[:space:]]*(default|linux|initrd|fdt|append)" /boot/extlinux/extlinux.conf | cut -c1-200
grep -c "disconnected and down" /usr/local/sbin/eight-handover; grep -c "eight-handover" /usr/local/sbin/eight-return.sh
eight-upgrade-drill status 2>&1 | grep -E "PASS|FAIL|RESULT" | cut -c1-200
