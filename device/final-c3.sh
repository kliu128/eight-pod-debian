# Runs on the Debian RAM boot while the stock stack is up: note the port settings the firmware daemon
# uses, stop the stack, and test with real MCU data what a plain open does to the transmitter under the
# old and the new register map (reads and new-map registers only, never LCR). Then start the stack again.
echo "ttyS1: $(stty -F /dev/ttyS1 -a | head -1) | ttyS2: $(stty -F /dev/ttyS2 -a | head -1)"
eight-stock-run stop > /dev/null 2>&1
sleep 2
B=0x11004000
systemctl stop eight-uart-unhold
try() { # $1 = label: 12 plain opens of the sensor port, count how often the transmitter ends up held
	held=0; n=0; rel_a=0; rel_b=0
	while [ $n -lt 12 ]; do
		n=$((n + 1))
		exec 3<> /dev/ttyS2
		sleep 0.2
		s=$(uart-xon --status $B)
		[ $n = 1 ] && echo "   first open: $s $(grep '^2:' /proc/tty/driver/serial | grep -o 'rx:[0-9]*\( [a-z]*:[0-9]*\)*')"
		case "$s" in *HELD*)
			held=$((held + 1))
			if m=$(uart-xon $B 2); then rel_a=$((rel_a + 1)); [ $held = 1 ] && echo "   $m"
			elif m=$(UART_XON_KEEP_MAP=1 uart-xon $B 3); then rel_b=$((rel_b + 1)); echo "   round $n: only released with the new map kept selected: $m"
			else echo "   round $n: NOT released: $m"; fi ;;
		esac
		exec 3>&-
		sleep 0.1
	done
	echo "$1: transmitter held after $held of 12 opens (released: $rel_a with the map switched per access, $rel_b with it kept)"
}
try "plain opens while the MCU sends"
exec 3<> /dev/ttyS2; sleep 0.1
case "$(uart-xon --status $B)" in *HELD*) uart-xon $B 3 ;; esac
echo "left as: $(uart-xon --status $B)"
exec 3>&-
systemctl start eight-uart-unhold
echo "watcher: $(systemctl is-active eight-uart-unhold)"
eight-stock-run start > /dev/null 2>&1
sleep "${WAIT:-45}"
eight-stock-run status | tr '\n' ';'; echo
echo "watcher: $(journalctl -b -u eight-uart-unhold --no-pager -o cat | tail -4 | tr '\n' '|')"
uart-xon --status 0x11003000 0x11004000
grep -E "^[12]:" /proc/tty/driver/serial | cut -c1-120
journalctl -b --no-pager -o cat -u stock-frank --since "-20s" | grep -E "temps|Bedtemp|ambient|state:" | tail -3 | cut -c1-170
eight-hold | tail -1
