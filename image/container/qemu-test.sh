#!/bin/bash
# QEMU smoke tests for the RAM image (runs inside the eightpod-builder container).
#   qemu-test.sh [boot|wdt|guard|all]
#     wdt (default)  boot, dry run, then a real return: watchdog hand-over (emulated i6300esb with
#                    nowayout=1, so it stays armed), kexec into a stand-in "stock" kernel that has
#                    no watchdog driver; PASS = SECOND: lines, then the watchdog resets the machine
#     guard          eight-return.sh is replaced (via the /eight-root overlay) by one that hangs;
#                    PASS = eight-wdt-guard prints HARD LIMIT and the machine resets
#     installed [scenario ...]   the installed-system policy: qemu-test-installed.sh
# Logs: /out/qemu/<test>.log
# WORK_TAG (set by build.sh, one per output directory) keeps the scratch files of
# concurrent runs apart: /cache/qemu<tag>
set -euo pipefail
if [ "${1:-}" = installed ]; then
	shift
	exec "$(dirname "$0")/qemu-test-installed.sh" "$@"
fi
OUT=/out IMG=/image T=/cache/qemu${WORK_TAG:-} Q=/out/qemu
MEM=${QEMU_MEM:-1536}
mkdir -p "$T" "$Q"
find "$T" -mindepth 1 -delete

KERNEL=$OUT/vmlinuz
BASE=$OUT/initrd-base.cpio
# its=off: with an ITS the first kernel enables LPIs and a kexec'd kernel must reuse its LPI tables in
# place, which (without EFI memreserve) land inside the new kernel image and corrupt it. The MT8365
# has no ITS, so this is a QEMU-only trap.
MACH="-M virt,gic-version=3,its=off -cpu cortex-a53 -smp 2 -m $MEM"
ARGS1="console=ttyAMA0 panic=10 net.ifnames=0 systemd.gpt_auto=0 watchdog.open_timeout=120 systemd.journald.forward_to_console=1 systemd.show_status=1"

log() { echo ">>> $*"; }

# --- the machine's own DTB plays the role of the "stock" DTB for the kexec back
qemu-system-aarch64 $MACH -nic none -device i6300esb -machine dumpdtb="$T/virt.dtb" -nographic > "$T/dumpdtb.log" 2>&1 || true
[ -s "$T/virt.dtb" ] || { echo "could not dump the virt DTB:" >&2; cat "$T/dumpdtb.log" >&2; exit 1; }
fdtput -ts "$T/virt.dtb" /chosen bootargs " root=/dev/ram0 console=ttyAMA0 panic=5 rdinit=/init"

# --- tiny second-stage initramfs: stands in for the stock OS after the kexec back
S2=$T/second
mkdir -p "$S2"/{bin,proc,sys,dev}
install -m 0755 "$(command -v busybox)" "$S2/bin/busybox"
for a in sh mount cat echo sleep reboot tr wc sha256sum gunzip head grep ls; do ln -sf busybox "$S2/bin/$a"; done
cat > "$S2/init" <<'EOS'
#!/bin/sh
export PATH=/bin
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t devtmpfs devtmpfs /dev
C=/proc/device-tree/chosen
echo "SECOND: kernel $(cat /proc/sys/kernel/osrelease) cmdline=[$(cat /proc/cmdline)]"
echo "SECOND: eight-test-reason=[$(tr -d '\0' < $C/eight-test-reason)] detail=[$(tr -d '\0' < $C/eight-test-detail)]"
echo "SECOND: eight-test-log $(wc -c < $C/eight-test-log) bytes gzip, sha256 $(sha256sum < $C/eight-test-log | cut -c1-16), $(gunzip -c $C/eight-test-log | wc -c) bytes text"
echo "SECOND: log head: $(gunzip -c $C/eight-test-log | head -n 2 | tr '\n' '|')"
echo "SECOND: log sections: $(gunzip -c $C/eight-test-log | grep -c '^=====')"
if grep -q eight.waitwdt /proc/cmdline; then
	# i6300esb has two stages of <timeout> each: up to 2 x 31 s after the last ping
	echo "SECOND: waiting 80 s for the armed watchdog to bite"
	sleep 80
	echo "SECOND: WATCHDOG DID NOT FIRE"
fi
echo "SECOND: done, rebooting"
reboot -f
EOS
chmod +x "$S2/init"
python3 "$IMG/tools/mkcpio.py" "$S2" | gzip -9 > "$T/second.cpio.gz"

mkstage() { # $1 = name, $2 = extra bootargs for the "stock" kernel, $3 = HEALTH_MIN, $4 = "hang" for a hanging eight-return.sh
	local d=$T/stage-$1 o=$T/root-$1
	mkdir -p "$d"/{nm,ssh,stock}
	cat > "$d/env" <<EOS
STOCK_MAC=02:11:22:33:44:55
DEADMAN_MIN=15
HEALTH_MIN=${3:-2}
STAGE_EPOCH=$(date +%s)
EVIL=\$(touch /pwned)
EOS
	cat > "$d/nm/test-wifi.nmconnection" <<'EOS'
[connection]
id=test-wifi
uuid=5c6f0c2e-3b1b-4d0e-9d0b-111111111111
type=wifi
interface-name=wlan0

[wifi]
mode=infrastructure
ssid=qemu-dummy
mac-address-randomization=1

[wifi-security]
key-mgmt=wpa-psk
psk=not-a-real-secret

[ipv4]
method=auto
EOS
	ssh-keygen -q -t ed25519 -N '' -C qemu-dummy -f "$d/ssh/ssh_host_ed25519_key"
	cp "$KERNEL" "$d/stock/Image"
	cp "$T/virt.dtb" "$d/stock/stock.dtb"
	[ -z "$2" ] || fdtput -ts "$d/stock/stock.dtb" /chosen bootargs " root=/dev/ram0 console=ttyAMA0 panic=5 rdinit=/init $2"
	cp "$T/second.cpio.gz" "$d/stock/initrd"
	cat > "$d/post.sh" <<'EOS'
#!/bin/sh
p() { echo "POST: $*"; }
p "uptime $(cut -d' ' -f1 /proc/uptime)s system=$(systemctl is-system-running)"
p "root: $(findmnt -no SOURCE,FSTYPE,OPTIONS / | cut -c1-120)"
p "lower: loop0 backing file $(cat /sys/block/loop0/loop/backing_file 2>&1), squashfs module: $(lsmod | grep -c '^squashfs')"
for u in eight-stage deadman net-health ssh NetworkManager systemd-timesyncd tailscaled dbus; do p "unit $u: $(systemctl is-active $u) / $(systemctl is-enabled $u 2>/dev/null)"; done
p "failed units: $(systemctl --failed --no-legend | tr '\n' ';')"
p "sshd listening: $(ss -ltnp | grep -c ':22 ')"
p "host key: $(cat /etc/ssh/ssh_host_ed25519_key.pub | cut -d' ' -f3)"
p "authorized_keys: $(wc -l < /root/.ssh/authorized_keys) keys"
p "env: $(tr '\n' ' ' < /etc/eight-test.env) ; /pwned exists: $([ -e /pwned ] && echo YES || echo no)"
p "nm file: $(stat -c '%a %U' /etc/NetworkManager/system-connections/test-wifi.nmconnection) $(grep -E '^(interface-name|cloned-mac|mac-address)' /etc/NetworkManager/system-connections/test-wifi.nmconnection | tr '\n' ' ')"
p "nmcli: $(nmcli -t -f NAME,TYPE connection show | tr '\n' ' ')"
p "stage dir gone: $([ -e /eight-stage ] && echo NO || echo yes); /boot/stock: $(ls /boot/stock | tr '\n' ' ')"
p "hold: $(eight-hold)"
p "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
p "watchdog: $(ls /dev/watchdog* 2>/dev/null | tr '\n' ' ') pid1 fds: $(ls -l /proc/1/fd | grep -c watchdog) wdt module: $(lsmod | grep -E 'i6300esb|softdog|mtk_wdt' | cut -d' ' -f1 | tr '\n' ' ')"
p "kexec loaded: $(cat /sys/kernel/kexec_loaded); kexec units: $(systemctl is-enabled kexec-load.service 2>&1)"
p "modules loaded: $(lsmod | wc -l); mem: $(free -m | awk 'NR==2{print $2" total "$3" used "$7" avail"}')"
p "gpio chips: $(gpiodetect 2>&1 | tr '\n' ';')"
/usr/local/sbin/gpio-pulse /dev/gpiochip0 5 50 2>&1 | sed 's/^/POST:   /'
p "gpio line 5 after pulse: $(gpioinfo -c gpiochip0 5 2>&1 | tr -s ' \t' ' ') ; holder processes: $(pgrep -c gpio-pulse)"
pkill gpio-pulse
p "dry run of the return path:"
EIGHT_RETURN_DRYRUN=1 /usr/local/sbin/eight-return.sh dryrun-check test=1 2>&1 | sed 's/^/POST:   /'
kexec -u; rm -f /run/eight-return/lock
p "return.dtb: $(fdtget -ts /run/eight-return/return.dtb /chosen eight-test-reason) $(stat -c %s /run/eight-return/return.dtb) bytes"
p "end"
EOS
	python3 "$IMG/tools/mkcpio.py" "$d" eight-stage | gzip -1 > "$T/stage-$1.cpio.gz"
	if [ "${4:-}" = hang ]; then
		mkdir -p "$o/usr/local/sbin"
		cat > "$o/usr/local/sbin/eight-return.sh" <<'EOS'
#!/bin/sh
echo "FAKE-RETURN: started with [$*], hanging for ever" > /dev/kmsg
[ -n "$EIGHT_RETURN_DRYRUN" ] && exit 0
read -r u r < /proc/uptime
echo "${u%%.*}" > /run/eight-return.started
while :; do sleep 60; done
EOS
		chmod 0755 "$o/usr/local/sbin/eight-return.sh"
		python3 "$IMG/tools/mkcpio.py" "$o" eight-root | gzip -1 >> "$T/stage-$1.cpio.gz"
	fi
	cat "$BASE" "$T/stage-$1.cpio.gz" > "$T/initrd-$1.img"
	log "stage-$1.cpio.gz $(stat -c %s "$T/stage-$1.cpio.gz") bytes; initrd-$1.img $(stat -c %s "$T/initrd-$1.img") bytes"
}

run() { # $1 = name, $2 = kernel args, rest = extra qemu args
	local name=$1 args=$2
	shift 2
	log "QEMU $name: guest RAM ${MEM}M, TCG, timeout 25 min"
	set +e
	timeout 1500 qemu-system-aarch64 $MACH -nographic -no-reboot -nic none \
		-kernel "$KERNEL" -initrd "$T/initrd-$name.img" -append "$args" "$@" \
		< /dev/null > "$Q/$name.log" 2>&1
	local rc=$?
	set -e
	log "QEMU $name exited rc=$rc, log $(wc -l < "$Q/$name.log") lines"
	return 0
}

summ() { # $1 = name
	local f=$Q/$1.log
	echo "---- $1: key lines"
	grep -aE "eight-init:|eight-stage:|eight-deadman:|eight-net-health:|eight-return:|eight-wdt-guard:|FAKE-RETURN|sysrq|POST:|SECOND:|Reached target (Multi-User|Basic|Network)|Kernel command line|watchdog|Watchdog|Bye|kexec|Starting new kernel|Linux version|FATAL|Kernel panic|i6300" "$f" | sed 's/\r$//' | cut -c1-230 | awk '!seen[$0]++' | head -150
}

WHAT=${1:-wdt}
if [ "$WHAT" = boot ] || [ "$WHAT" = all ]; then
	mkstage boot ""
	run boot "$ARGS1"
	summ boot
fi
if [ "$WHAT" = wdt ] || [ "$WHAT" = all ]; then
	mkstage wdt "eight.waitwdt"
	run wdt "$ARGS1 eight.testwdt=i6300esb eight.testwdtargs=nowayout=1" -device i6300esb -action watchdog=reset
	summ wdt
	if grep -aq "SECOND: eight-test-log" "$Q/wdt.log" && grep -aq "SECOND: waiting" "$Q/wdt.log" && ! grep -aq "DID NOT FIRE" "$Q/wdt.log"; then
		log "RESULT wdt: PASS (returned with the log, and the armed watchdog reset the stand-in kernel)"
	else
		log "RESULT wdt: FAIL"
	fi
fi
if [ "$WHAT" = guard ] || [ "$WHAT" = all ]; then
	mkstage guard "" 1 hang
	run guard "$ARGS1 eight.testwdt=i6300esb eight.testwdtargs=nowayout=1" -device i6300esb -action watchdog=reset
	summ guard | grep -aE "eight-wdt-guard|FAKE-RETURN|eight-net-health:|overlay|sysrq" | tail -12
	if grep -aq "HARD LIMIT.*eight-return.sh stalled" "$Q/guard.log" && ! grep -aq "SECOND:" "$Q/guard.log"; then
		log "RESULT guard: PASS (hung return was cut short by a reset at $(grep -a 'HARD LIMIT' "$Q/guard.log" | head -1 | sed 's/.*HARD LIMIT at \(uptime [0-9]*s\).*/\1/'))"
	else
		log "RESULT guard: FAIL"
	fi
fi
find "$T" -mindepth 1 -delete
