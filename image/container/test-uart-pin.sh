#!/bin/sh
# test-uart-pin.sh PATH-TO-eight-uart-pin
#
# Runs eight-uart-pin against made-up kernel numberings of the three serial ports, with the real
# namespace, mknod and bind-mount steps. Needs a privileged container (it mounts a made-up
# directory over /sys/class/tty inside the container); never run it on a hub.
set -u
PIN=${1:?path to eight-uart-pin}
[ -f /.dockerenv ] || { echo "test-uart-pin: this is not a container" >&2; exit 2; }
F=/tmp/faketty; FD=/tmp/fakedev; fail=0; n=0
ok() { n=$((n + 1)); echo "PASS  $*"; }
bad() { fail=1; echo "FAIL  $*"; }

# numbering NAME=ADDR...   ("-" as ADDR: a slot the kernel left unused)
numbering() {
	umount /sys/class/tty 2> /dev/null
	rm -rf $F $FD; mkdir -p $F $FD/serial8250
	for i in 0 1 2 3; do rm -f /dev/ttyS$i; mknod /dev/ttyS$i c 4 $((64 + i)); done
	for kv in "$@"; do
		t=${kv%%=*}; a=${kv#*=}; i=${t#ttyS}
		mkdir -p $F/$t; echo "4:$((64 + i))" > $F/$t/dev
		if [ "$a" = - ]; then ln -s $FD/serial8250 $F/$t/device
		else mkdir -p "$FD/$a.serial:0.0"; ln -s "$FD/$a.serial:0.0" $F/$t/device; fi
	done
	mount --bind $F /sys/class/tty || { echo "cannot mount the made-up /sys/class/tty" >&2; exit 2; }
}
# expect LABEL "ttyS0-dev ttyS1-dev ttyS2-dev" (hex minor numbers the program must see)
expect() {
	got=$("$PIN" /bin/sh -c 'stat -c %T /dev/ttyS0 /dev/ttyS1 /dev/ttyS2 | tr "\n" " "' 2> /tmp/err | tail -1)
	rc=$?
	if [ "$got" = "$2 " ] && [ $rc -eq 0 ]; then ok "$1: the program sees ttyS0 ttyS1 ttyS2 as minors $got"; else bad "$1: wanted minors '$2', got '$got' (exit $rc): $(tail -1 /tmp/err)"; fi
	out=$(stat -c %T /dev/ttyS0 /dev/ttyS1 /dev/ttyS2 | tr '\n' ' ')
	[ "$out" = "40 41 42 " ] && ok "$1: nothing changed outside the program's namespace" || bad "$1: /dev changed outside: $out"
}

# minors: 0x40 = kernel ttyS0, 0x41 = ttyS1, 0x42 = ttyS2, 0x43 = ttyS3
numbering ttyS0=11002000 ttyS1=11003000 ttyS2=11004000 ttyS3=-
expect "stock numbering" "40 41 42"
"$PIN" --check | grep -q 'matches the stock names: yes' && ok "stock numbering: --check says yes" || bad "stock numbering: --check"

numbering ttyS0=11004000 ttyS1=11002000 ttyS2=11003000 ttyS3=-
expect "numbering of the 2026-12-12 boot (sensor port first)" "41 42 40"
"$PIN" --check | grep -q 'matches the stock names: no' && ok "2026-12-12 numbering: --check says no" || bad "2026-12-12 numbering: --check"

numbering ttyS0=11003000 ttyS1=11002000 ttyS2=11004000 ttyS3=-
expect "frozen port first" "41 40 42"

numbering ttyS0=11003000 ttyS1=11004000 ttyS2=11002000 ttyS3=-
expect "both MCU ports moved down" "42 40 41"

numbering ttyS0=11002000 ttyS1=11003000 ttyS2=- ttyS3=11004000
expect "sensor port in the fourth slot" "40 41 43"

numbering ttyS0=11002000 ttyS1=- ttyS2=11004000 ttyS3=-
rm -f /tmp/ran
"$PIN" /bin/sh -c 'touch /tmp/ran' > /tmp/out 2>&1; rc=$?
if [ $rc -eq 1 ] && [ ! -e /tmp/ran ] && grep -q 'no serial port at 11003000' /tmp/out; then ok "frozen port missing: program not started, exit 1"; else bad "frozen port missing: exit $rc, ran=$([ -e /tmp/ran ] && echo yes || echo no): $(tail -1 /tmp/out)"; fi
"$PIN" --check > /tmp/out 2>&1; [ $? -eq 1 ] && ok "frozen port missing: --check exits 1" || bad "frozen port missing: --check"

numbering ttyS0=11002000 ttyS1=11003000 ttyS2=11004000 ttyS3=-
"$PIN" /bin/sh -c 'exit 7' > /dev/null 2>&1; [ $? -eq 7 ] && ok "the program's exit status is passed on" || bad "exit status"
"$PIN" /bin/sh -c 'echo $$' > /tmp/out 2> /dev/null & wait $!; [ "$(tail -1 /tmp/out)" = "$!" ] && ok "the program keeps the wrapper's process id (systemd main PID)" || bad "process id changed: $(tail -1 /tmp/out) vs $!"
"$PIN" > /dev/null 2>&1; [ $? -eq 2 ] && ok "no arguments: usage, exit 2" || bad "usage"

umount /sys/class/tty 2> /dev/null
[ $fail -eq 0 ] && echo "RESULT: PASS ($n checks)" || echo "RESULT: FAIL"
exit $fail
