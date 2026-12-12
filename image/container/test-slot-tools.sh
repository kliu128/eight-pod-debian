#!/bin/bash
# Tests of the slot tools against a FAKE U-Boot environment. Runs inside a throw-away
# container (it overwrites /etc/os-release and files under /usr/local of that container):
#
#   docker run --rm --privileged -v "$PWD/image:/image:ro" -v "$PWD/device:/device:ro" \
#       eightpod-builder /image/container/test-slot-tools.sh
#
# Covers device/slot-hub.sh as it runs on the stock OS (status, to-stock, to-debian in every
# state the slot variables can be in, the checks of slot b's menu, the refusals, the
# read-back) and eight-slot's view of the same menu on the Debian side. The real fw_setenv,
# the real environment and the real partitions are not part of it.
set -u
[ -e /.dockerenv ] || [ -n "${EIGHT_TEST_ANYWHERE:-}" ] || { echo "run this in the builder container (see the header)"; exit 2; }
W=/tmp/slot-test
E=$W/env
B=$W/bootb
find "$W" -mindepth 1 -delete 2> /dev/null
mkdir -p "$E" "$B/extlinux" /usr/local/sbin /usr/local/lib/eight

# ---------------------------------------------------------------- fakes
cat > /usr/local/sbin/fw_printenv <<'EOS'
#!/bin/sh
E=/tmp/slot-test/env
if [ "${1:-}" = -n ]; then
	[ -r "$E/$2" ] || exit 1
	cat "$E/$2"
else
	for f in "$E"/*; do echo "${f##*/}=$(cat "$f")"; done
fi
EOS
cat > /usr/local/sbin/fw_setenv <<'EOS'
#!/bin/sh
# name value [name value ...]; behaviour for tests in /tmp/slot-test/setenv-mode
E=/tmp/slot-test/env
echo "$*" >> /tmp/slot-test/setenv.log
case "$(cat /tmp/slot-test/setenv-mode 2> /dev/null)" in
fail) exit 1 ;;
lie) exit 0 ;;
extra) echo 9 > "$E/retry_boot_a" ;;
esac
while [ $# -ge 2 ]; do echo "$2" > "$E/$1"; shift 2; done
EOS
chmod 0755 /usr/local/sbin/fw_printenv /usr/local/sbin/fw_setenv
mkblob() { # $1 = ok | bad
	python3 - "$1" <<'PY'
import struct, sys, zlib
body = b"bootcmd=run distro_bootcmd\0current_slot=a\0\0".ljust(0x1000 - 4, b"\0")
crc = zlib.crc32(body) & 0xffffffff
if sys.argv[1] == "bad":
    crc ^= 1
open("/tmp/slot-test/env.bin", "wb").write(struct.pack("<I", crc) + body)
PY
}
echo "/tmp/slot-test/env.bin 0x0000 0x1000" > /etc/fw_env.config
setenv() { # name=value ...
	local kv
	for kv in "$@"; do echo "${kv#*=}" > "$E/${kv%%=*}"; done
}
vendor_env() {
	find "$E" -mindepth 1 -delete
	setenv "bootcmd=run distro_bootcmd" "distro_bootcmd=if test \${force_recovery} = 1; then run bootcmd_recovery; else run bootcmd_slot; fi" \
		"bootcmd_slot=run find_slot; run boot_start" "find_slot=run check_\${current_slot}_slot" \
		"check_a_slot=if test \${boot_a_success} -eq 0; then if test \${retry_boot_a} -eq 0; then echo no; fi; fi" \
		"check_b_slot=if test \${boot_b_success} -eq 0; then if test \${retry_boot_b} -eq 0; then echo no; fi; fi" \
		"boot_start=sysboot mmc 0:\${part} any" force_recovery=0 \
		current_slot=a boot_a_success=1 retry_boot_a=4 boot_b_success=1 retry_boot_b=4
	mkblob ok
	: > $W/setenv.log
	: > $W/setenv-mode
}
fit() { printf '\xd0\x0d\xfe\xed%s' "fake fit" > "$1"; }
good_menu() {
	find "$B" -mindepth 1 -delete
	mkdir -p "$B/extlinux"
	fit "$B/debian-6.12.117-abc.itb"
	fit "$B/stock-fitImage"
	cat > "$B/extlinux/extlinux.conf" <<'EOS'
default l0
label l0
   kernel /debian-6.12.117-abc.itb
   append root=PARTLABEL=rootfs_b rootwait console=ttyS0,921600n8 watchdog.open_timeout=120
label stock-fallback
   kernel /stock-fitImage
   append root=PARTLABEL=rootfs_a rootwait
EOS
}
as_stock() {
	rm -f /etc/eight-installed
	printf 'ID=eight\nNAME="Eight Layer"\n' > /etc/os-release
}
hub() { EIGHT_SLOT_TEST_BOOTB=$B sh /device/slot-hub.sh "$@" > $W/out 2>&1; RC=$?; }
envis() { # name=value ...: the fake environment holds exactly these values
	local kv
	for kv in "$@"; do [ "$(cat "$E/${kv%%=*}")" = "${kv#*=}" ] || return 1; done
}

OKS=0 BADS=0
chk() {
	local what=$1
	shift
	if "$@" > /dev/null 2>&1; then
		OKS=$((OKS + 1))
		echo "  ok    $what"
	else
		BADS=$((BADS + 1))
		echo "  FAIL  $what"
		sed 's/^/        | /' $W/out | head -n 30
	fi
}
out() { grep -qE -- "$1" $W/out; }
noout() { ! grep -qE -- "$1" $W/out; }
log_is() { [ "$(tr '\n' ';' < $W/setenv.log)" = "$1" ]; }
rc() { [ "$RC" = "$1" ]; }

# ---------------------------------------------------------------- stock side
echo "---- slot-hub.sh on the stock OS"
as_stock
vendor_env
good_menu
hub status
chk "status: says the stock OS runs, not derived from the slot" out '^the hub runs the stock OS: kernel '
chk "status: vendor state: next boot slot a, no note" out 'next boot: slot a \(stock\), marked good'
chk "status: no NOTE, nothing written" noout NOTE
chk "status: nothing written" log_is ""

hub to-stock --yes
chk "to-stock from slot a: nothing to write" out 'current_slot is already a: nothing to write'
chk "to-stock from slot a: no fw_setenv call" log_is ""

hub to-debian
chk "to-debian without --yes: shows the plan" out 'will write with fw_setenv, in one write: retry_boot_b=3 boot_b_success=0 current_slot=b'
chk "to-debian without --yes: says what slot b holds" out "slot b: default entry 'l0': /debian-6.12.117-abc.itb; last entry: stock-fallback"
chk "to-debian without --yes: nothing written" log_is ""
chk "to-debian without --yes: status 0" rc 0

hub to-debian --yes
chk "to-debian --yes: one fw_setenv call for all three" log_is "retry_boot_b 3 boot_b_success 0 current_slot b;"
chk "to-debian --yes: environment as wanted" envis current_slot=b boot_b_success=0 retry_boot_b=3 boot_a_success=1 retry_boot_a=4
chk "to-debian --yes: read back, CRC, nothing else changed" out 'wrote in one write: retry_boot_b=3 boot_b_success=0 current_slot=b \(read back ok, CRC ok, nothing else changed\)'
chk "to-debian --yes: prediction afterwards" out 'after: next boot: slot b \(Debian\) as a trial: retry_boot_b 3 -> 2'

: > $W/setenv.log
hub status
chk "stock running, current_slot=b, 3 retries: 'written during this boot'" out 'NOTE: the stock OS is running and current_slot=b with all 3 retries'
hub to-debian --yes
chk "to-debian again: already set, no write" log_is ""

# U-Boot went to slot b, the Debian entry did not load, stock-fallback booted the stock OS
setenv retry_boot_b=2
hub status
chk "fallback boot: status still says the stock OS runs" out '^the hub runs the stock OS'
chk "fallback boot: explained" out 'NOTE: the stock OS is running although current_slot=b. U-Boot went to slot b'
chk "fallback boot: names stock-fallback and the retries left" out 'retry_boot_b is down to 2'
chk "fallback boot: next boot predicted from the variables" out 'next boot: slot b \(Debian\) as a trial: retry_boot_b 2 -> 1'
hub to-debian
chk "fallback boot: to-debian warns that this boot already failed" out 'WARNING: in THIS boot U-Boot already tried slot b'
chk "fallback boot: to-debian without --yes writes nothing" log_is ""
hub to-stock
chk "fallback boot: to-stock shows the plan" out 'will write with fw_setenv: current_slot=a'
chk "fallback boot: to-stock without --yes writes nothing" log_is ""
hub to-stock --yes
chk "fallback boot: to-stock --yes writes current_slot=a only" log_is "current_slot a;"
chk "fallback boot: slot b's variables left alone" envis current_slot=a boot_b_success=0 retry_boot_b=2
chk "fallback boot: prediction afterwards" out 'after: next boot: slot a \(stock\), marked good'
: > $W/setenv.log
setenv current_slot=b retry_boot_b=1
hub to-debian --yes
chk "fallback boot: to-debian --yes gives the retries back" envis current_slot=b boot_b_success=0 retry_boot_b=3
chk "fallback boot: one write" log_is "retry_boot_b 3 boot_b_success 0 current_slot b;"

setenv boot_b_success=1 retry_boot_b=4
hub status
chk "stock running, current_slot=b, slot b marked good: explained" out 'slot b is marked good'

echo "---- slot-hub.sh: what is in slot b"
menu_case() { # $1 = what, $2 = pattern expected in a refusal
	vendor_env
	hub to-debian --yes
	chk "$1: refused" out "REFUSED: .*$2"
	chk "$1: status 1, nothing written" [ "$RC" = 1 -a ! -s $W/setenv.log ]
}
good_menu; rm "$B/debian-6.12.117-abc.itb"
menu_case "image missing" 'names /debian-6.12.117-abc.itb, which is not there'
good_menu; echo "not a fit" > "$B/debian-6.12.117-abc.itb"
menu_case "image is not a FIT" 'is not a FIT image'
good_menu; sed -i "s|console=ttyS0,921600n8|$(printf 'x%.0s' $(seq 1 240))|" "$B/extlinux/extlinux.conf"
menu_case "append too long" 'characters: this U-Boot fails an entry above 255'
good_menu; rm "$B/extlinux/extlinux.conf"
menu_case "no menu" 'boot_b has no /extlinux/extlinux.conf'
good_menu; printf 'default primary\nlabel primary\n   kernel /fitImage\n' > "$B/extlinux/extlinux.conf"; fit "$B/fitImage"
menu_case "the vendor's old slot b" "boots '/fitImage': that is not a Debian image"
good_menu; sed -i 's/^default l0/default l7/' "$B/extlinux/extlinux.conf"
menu_case "default names no entry" "has no entry 'l7'"

vendor_env
good_menu; rm "$B/debian-6.12.117-abc.itb"
hub to-debian --yes --force
chk "--force writes although the image is missing" envis current_slot=b boot_b_success=0 retry_boot_b=3
chk "--force says so" out 'WARNING: .*which is not there \(--force\)'

vendor_env
good_menu; sed -i '/^label stock-fallback/,$d' "$B/extlinux/extlinux.conf"
hub to-debian --yes
chk "no stock-fallback entry: warned" out 'WARNING: the menu does not end with an entry for the stock OS'
chk "no stock-fallback entry: still written" envis current_slot=b retry_boot_b=3
vendor_env
good_menu; rm "$B/stock-fitImage"
hub to-debian
chk "stock-fallback names a missing file: warned" out 'WARNING: the last entry \(stock-fallback\) names /stock-fitImage, which is not there'

echo "---- slot-hub.sh: refusals and the read-back"
good_menu
vendor_env; mkblob bad
hub to-debian --yes
chk "bad CRC: to-debian refused, nothing written" [ "$RC" = 1 -a ! -s $W/setenv.log ]
chk "bad CRC: says why" out "REFUSED: the stored environment's CRC is not valid"
setenv current_slot=b boot_b_success=0 retry_boot_b=2
hub to-stock --yes
chk "bad CRC: to-stock refused, nothing written" [ "$RC" = 1 -a ! -s $W/setenv.log ]
vendor_env; rm "$E/find_slot"
hub to-debian --yes
chk "not the vendor's slot logic: refused" out "REFUSED: the vendor's find_slot is missing"
vendor_env; echo fail > $W/setenv-mode
hub to-debian --yes
chk "fw_setenv fails: error, status 1" [ "$RC" = 1 ]
chk "fw_setenv fails: reported" out 'ERROR: fw_setenv .* failed'
vendor_env; echo lie > $W/setenv-mode
hub to-debian --yes
chk "fw_setenv writes nothing but says ok: caught by the read-back" out "ERROR: wrote retry_boot_b=3 but read back '4'"
chk "... status 1" rc 1
vendor_env; echo extra > $W/setenv-mode
hub to-debian --yes
chk "another variable changed by the write: caught" out 'ERROR: variables other than the ones written have changed'
chk "... status 1" rc 1
vendor_env
hub to-debian --yes --bogus
chk "unknown option: status 2, nothing written" [ "$RC" = 2 -a ! -s $W/setenv.log ]

# the session that started the command goes away: its output cannot be printed any more
vendor_env
good_menu
(
	trap '' PIPE
	sleep 0.3
	EIGHT_SLOT_TEST_BOOTB=$B sh /device/slot-hub.sh to-debian --yes
	echo $? > $W/rc
) 2> /dev/null | true
cut1() { [ "$(cat $W/rc)" = 0 ] && envis current_slot=b boot_b_success=0 retry_boot_b=3; }
chk "output cut off: to-debian still writes and ends with status 0" cut1

# ---------------------------------------------------------------- Debian side
echo "---- eight-slot on the installed Debian"
printf 'ID=debian\n' > /etc/os-release
: > /etc/eight-installed
cp /image/rootfs/usr/local/lib/eight/policy.sh /usr/local/lib/eight/policy.sh
cp /image/rootfs/usr/local/sbin/eight-slot /usr/local/sbin/eight-slot
cat > /usr/local/sbin/eight-fw-setenv <<'EOS'
#!/bin/sh
echo "$*" >> /tmp/slot-test/setenv.log
[ $# = 2 ] || exit 2
echo "$2" > "/tmp/slot-test/env/$1"
EOS
chmod 0755 /usr/local/sbin/eight-slot /usr/local/sbin/eight-fw-setenv
mkdir -p /boot/uboot
mountpoint -q /boot/uboot || mount -t tmpfs none /boot/uboot
B=/boot/uboot
slot() { eight-slot "$@" > $W/out 2>&1; RC=$?; }
vendor_env
setenv current_slot=b boot_b_success=0 retry_boot_b=3
good_menu
slot status
chk "status: says Debian runs" out 'running: the installed Debian, kernel '
chk "status: menu ok, with what it boots" out "boot partition of slot b: ok \(default entry 'l0': /debian-6.12.117-abc.itb; last entry: stock-fallback\)"
chk "status: no NOTE when current_slot=b" noout NOTE
setenv current_slot=a
slot status
chk "status: Debian running with current_slot=a is explained" out 'NOTE: Debian is running although current_slot=a'
chk "status: next boot from the variables" out 'next boot: slot a \(stock\), marked good'
: > $W/setenv.log
slot debian
chk "debian: one variable per call, slot last" log_is "current_slot b;"
setenv current_slot=a boot_b_success=1 retry_boot_b=1
: > $W/setenv.log
slot debian
chk "debian: retries, flag, then slot" log_is "retry_boot_b 3;boot_b_success 0;current_slot b;"
good_menu; rm "$B/debian-6.12.117-abc.itb"
setenv current_slot=a
: > $W/setenv.log
slot debian
chk "debian: refused when the image is missing, nothing written" [ "$RC" = 1 -a ! -s $W/setenv.log ]
good_menu; sed -i '/^label stock-fallback/,$d' "$B/extlinux/extlinux.conf"
slot status
chk "status: missing stock-fallback entry is noted" out 'note: the menu does not end with an entry for the stock OS'
good_menu; sed -i "s|console=ttyS0,921600n8|$(printf 'x%.0s' $(seq 1 240))|" "$B/extlinux/extlinux.conf"
slot status
chk "status: append too long is a problem" out 'boot partition of slot b: the append line of .l0. has [0-9]+ characters'
setenv current_slot=b
: > $W/setenv.log
slot stock
chk "stock: writes current_slot=a only" log_is "current_slot a;"
setenv current_slot=b
(
	trap '' PIPE
	sleep 0.3
	eight-slot stock
	echo $? > $W/rc
) 2> /dev/null | true
cut2() { [ "$(cat $W/rc)" = 0 ] && envis current_slot=a; }
chk "output cut off: eight-slot stock still writes and ends with status 0" cut2
slot status
chk "status ends with status 0" rc 0
umount /boot/uboot 2> /dev/null

echo
if [ "$BADS" = 0 ]; then
	echo ">>> RESULT slot tools: PASS ($OKS checks)"
else
	echo ">>> RESULT slot tools: FAIL ($BADS of $((OKS + BADS)) checks failed)"
	exit 1
fi
