# Runs on the Debian RAM boot after eight-stock-mount and eight-stock-fw apply + confirm: the stock stack.
eight-stock-run start 2>&1 | tail -6
sleep "${WAIT:-50}"
echo "--- $(cut -d' ' -f1 /proc/uptime)s"; eight-stock-run status | tr '\n' ';'; echo
for u in stock-capybara stock-frank stock-free-sleep stock-free-sleep-stream; do echo "$u: $(systemctl show -p ActiveState,SubState,NRestarts $u | tr '\n' ' ')"; done
journalctl -b --no-pager -o cat -u stock-capybara | grep -E "^\[(test|capybara)\]|Unhandled|Successfully" | tail -6 | cut -c1-150
journalctl -b --no-pager -o cat -u stock-frank --since "-25s" | grep -E "temps|Bedtemp|ambient|state:|dac_loop" | tail -5 | cut -c1-170
journalctl -b --no-pager -o cat -u stock-free-sleep-stream -n 2 | cut -c1-150
echo "watcher: $(journalctl -b -u eight-uart-unhold --no-pager -o cat | tail -5 | tr '\n' '|')"
uart-xon --status 0x11003000 0x11004000
grep -E "^[12]:" /proc/tty/driver/serial | cut -c1-120
for f in /tmp/stock-blocked.log /tmp/stock-systemctl.log /tmp/stock-fw-setenv.log; do [ -s $f ] && { echo "== $f ($(wc -l < $f) lines)"; tail -4 $f | cut -c1-180; }; done
[ -s /tmp/stock-nmcli.log ] && echo "nmcli stand-in: $(wc -l < /tmp/stock-nmcli.log) calls, kinds: $(awk '{ $1 = ""; sub(/ \(parent.*/, ""); print }' /tmp/stock-nmcli.log | sort | uniq -c | tr '\n' ';' | cut -c1-200)"
echo "dbus reboot requests denied: $(journalctl -b --no-pager -o cat -u dbus 2>/dev/null | grep -ci 'rejected send')"
awk '{print "eMMC sectors written since boot: " $7}' /sys/block/mmcblk0/stat
free -m | awk 'NR==2{print "mem used/total MB: " $3 "/" $2}'
eight-hold | tail -1
