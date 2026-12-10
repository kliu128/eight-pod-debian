#!/bin/bash
# Offline validation of the full variant (runs inside the eightpod-builder container,
# privileged; started by image/drill-test.sh). Nothing here goes near the device.
#
#   drill-test.sh a      native speed, chroot into the image's own rootfs.squashfs + an
#                        overlay: eight-upgrade-drill status / upgrade / break-dkms /
#                        unbreak-dkms, and the trial-boot bookkeeping
#   drill-test.sh a2     same, but DKMS is broken BEFORE the upgrade: the new kernel must
#                        install, be demoted, and come back with unbreak-dkms
#   drill-test.sh b1     QEMU: boot the upgraded kernel + Debian's initrd + the RAM root that
#                        eight-kexec-menu --build-only made of the phase-a root (boot=eightram,
#                        nothing slimmed; rootfstype=ramfs added because a 1536 MB guest's
#                        rootfs tmpfs is too small for it), then let it return to a stand-in
#                        stock kernel
#   drill-test.sh b2     QEMU, the real path: a first-stage image holding the upgraded root
#                        (slimmed to fit 1536 MB, see slim()), boot it with the image kernel,
#                        run "eight-upgrade-drill kexec" in it, second boot = the menu's
#                        default entry, watchdog armed all the way
#   drill-test.sh dev-sync  copy the current image/rootfs* files into the phase-a root
#   drill-test.sh clean  unmount and delete the scratch directory
#
#   /out    build-full/ (image as built)      logs: /out/drill/
#   /cache  scratch: /cache/drill<WORK_TAG>   (phase b needs the upper layer phase a leaves)
set -euo pipefail
OUT=/out IMG=/image
TAG=${WORK_TAG:--full}
WORK=/cache/work$TAG
D=/cache/drill$TAG
L=$OUT/drill
R=$D/root
MEM=${QEMU_MEM:-1536}
# its=off: see qemu-test.sh
mach() { echo "-M virt,gic-version=3,its=off -cpu cortex-a53 -smp 2 -m $MEM"; }
QARGS="console=ttyAMA0 eight.testwdt=i6300esb eight.testwdtargs=nowayout=1 systemd.journald.forward_to_console=1 systemd.show_status=1"
mkdir -p "$D" "$L"

log() { echo ">>> $*"; }
now() { date +%s; }

# ---------------------------------------------------------------- mounts
loopnode() { # privileged containers have a static /dev: make the node losetup will pick
	local n
	n=$(losetup -f)
	[ -b "$n" ] || mknod "$n" b 7 "${n#/dev/loop}"
}
mount_lower() { # the image's own root file system, read-only
	mkdir -p "$D/lower"
	mountpoint -q "$D/lower" && return 0
	local sq=$WORK/rootfs.squashfs want
	want=$(awk '$1 == "rootfs.squashfs" { print $2 }' "$OUT/manifest.txt")
	if [ ! -f "$sq" ] || [ "$(stat -c %s "$sq")" != "$want" ]; then
		sq=$D/rootfs.squashfs
		[ -f "$sq" ] || (cd "$D" && cpio -i --quiet rootfs.squashfs < "$OUT/initrd-base.cpio")
	fi
	loopnode
	mount -t squashfs -o loop,ro "$sq" "$D/lower"
	log "lower layer: $sq ($(stat -c %s "$sq") bytes, the squashfs inside $OUT/initrd-base.cpio)"
}
kernfs() { # $1 = root: what a chroot needs
	mountpoint -q "$1/proc" || mount -t proc proc "$1/proc"
	mountpoint -q "$1/sys" || mount -t sysfs -o ro sysfs "$1/sys"
	mountpoint -q "$1/dev" || mount --rbind /dev "$1/dev"
	mountpoint -q "$1/run" || mount -t tmpfs -o mode=0755 tmpfs "$1/run"
	mountpoint -q "$1/tmp" || mount -t tmpfs tmpfs "$1/tmp"
	mountpoint -q "$1/etc/resolv.conf" || mount --bind /etc/resolv.conf "$1/etc/resolv.conf"
}
UP=upper
enter() { # the phase-a root: lower + upper
	mount_lower
	mkdir -p "$D/$UP" "$D/ovwork-$UP" "$R"
	mountpoint -q "$R" || mount -t overlay overlay -o "lowerdir=$D/lower,upperdir=$D/$UP,workdir=$D/ovwork-$UP" "$R"
	kernfs "$R"
}
leave() {
	local m
	for m in "$D/slim" "$R"; do
		mountpoint -q "$m" 2> /dev/null || continue
		umount -R "$m" 2> /dev/null || umount -Rl "$m" 2> /dev/null || true
	done
	if mountpoint -q "$D/lower" 2> /dev/null; then umount "$D/lower" 2> /dev/null || umount -l "$D/lower" || true; fi
}
trap leave EXIT
inr() { # run a command in the phase-a root
	chroot "$R" /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		HOME=/root TERM=dumb LC_ALL=C DEBIAN_FRONTEND=noninteractive "$@"
}

# ---------------------------------------------------------------- phase a
RESULTS=()
step() { # $1 = name, $2 = PASS|FAIL expected in the RESULT line; rest = command in the root
	local name=$1 want=$2 t0 rc=0 line
	shift 2
	t0=$(now)
	log "A/$name: $*"
	inr "$@" > "$L/a-$name.log" 2>&1 || rc=$?
	sed 's/^/    /' "$L/a-$name.log"
	line=$(grep '^RESULT ' "$L/a-$name.log" | tail -n 1 || true)
	if echo "$line" | grep -q ": $want"; then
		RESULTS+=("PASS  $name: $line (exit status $rc, $(($(now) - t0)) s)")
	else
		RESULTS+=("FAIL  $name: wanted $want, got: ${line:-no RESULT line} (exit status $rc, $(($(now) - t0)) s)")
	fi
	log "A/$name took $(($(now) - t0)) s; overlay upper now $(du -sm "$D/$UP" | cut -f1) MB"
}
expect() { # $1 = what; rest = command (in the container) that must succeed
	local what=$1
	shift
	if "$@" > /dev/null 2>&1; then RESULTS+=("PASS  $what"); else RESULTS+=("FAIL  $what"); fi
}
phase_a() {
	leave
	rm -rf "$D/upper" "$D/ovwork-upper" "$D/slim-upper" "$D/slim-work"
	enter
	local old new peak sampler
	old=$(inr sh -c 'linux-version list | linux-version sort --reverse | head -n 1')

	step status-before PASS eight-upgrade-drill status

	# the writable overlay is RAM on the device: sample how big it gets during the upgrade
	echo 0 > "$D/upper-peak"
	(
		while :; do
			s=$(du -sm "$D/upper" 2> /dev/null | cut -f1)
			[ "${s:-0}" -le "$(cat "$D/upper-peak")" ] || echo "$s" > "$D/upper-peak"
			sleep 5
		done
	) &
	sampler=$!
	step upgrade PASS eight-upgrade-drill upgrade
	kill "$sampler" 2> /dev/null || true
	wait "$sampler" 2> /dev/null || true
	peak=$(cat "$D/upper-peak")
	new=$(inr sh -c 'linux-version list | linux-version sort --reverse | head -n 1')
	log "A: kernel $old -> $new; overlay upper: peak about $peak MB during the upgrade, $(du -sm "$D/upper" | cut -f1) MB after it"
	[ "$new" != "$old" ] && RESULTS+=("PASS  a newer kernel was installed: $old -> $new") || RESULTS+=("FAIL  no newer kernel installed")

	log "A: evidence after the upgrade"
	{
		echo "--- /boot/extlinux/extlinux.conf"
		grep -v '^[[:space:]]*$' "$R/boot/extlinux/extlinux.conf"
		echo "--- lsinitramfs /boot/initrd.img-$new | grep (boot method, early watchdog, modules)"
		inr lsinitramfs "/boot/initrd.img-$new" | grep -E 'scripts/eightram|scripts/init-top/(00-eight-wdt|ORDER)|/(mtk_wdt|loop|squashfs|overlay|i6300esb)\.ko|^usr/bin/cp$|^bin/cp$' || true
		echo "--- init-top order in that initrd"
		inr sh -c "rm -rf /tmp/ir && unmkinitramfs /boot/initrd.img-$new /tmp/ir && cat /tmp/ir/scripts/init-top/ORDER /tmp/ir/main/scripts/init-top/ORDER 2> /dev/null | head -n 3; rm -rf /tmp/ir" || true
		echo "--- dkms status"
		inr dkms status || true
		echo "--- modinfo -k $new mt7663s"
		inr modinfo -k "$new" mt7663s | grep -E '^(filename|vermagic|depends)' || true
		echo "--- packages"
		inr dpkg-query -W -f '${Package} ${Version} ${db:Status-Abbrev}\n' 'linux-image-*' 'linux-headers-*' 'linux-source-*' 'linux-kbuild-*' dkms mt7663s-dkms u-boot-menu || true
		echo "--- eight-menu-guard --check"
		inr eight-menu-guard --check && echo "exit status 0" || echo "exit status $?"
		echo "--- /run/eight-fw-setenv.log"
		cat "$R/run/eight-fw-setenv.log" 2> /dev/null || echo "(none)"
		echo "--- fw_setenv installed? $(inr sh -c 'command -v fw_setenv || echo no')"
	} 2>&1 | tee "$L/a-evidence-upgrade.log" | sed 's/^/    /'
	expect "extlinux.conf: first entry and default are $new, each entry has linux/initrd/fdt" sh -c "
		awk '\$1 == \"linux\" { print \$2; exit }' '$R/boot/extlinux/extlinux.conf' | grep -qx '/boot/vmlinuz-$new' &&
		[ \"\$(grep -c '^[[:space:]]*fdt /boot/dtb/mt8365-eight-pod.dtb' '$R/boot/extlinux/extlinux.conf')\" = \"\$(grep -c '^label ' '$R/boot/extlinux/extlinux.conf')\" ] &&
		[ \"\$(grep -c '^[[:space:]]*initrd /boot/initrd.img-' '$R/boot/extlinux/extlinux.conf')\" = \"\$(grep -c '^label ' '$R/boot/extlinux/extlinux.conf')\" ] &&
		grep -qx 'default l0' '$R/boot/extlinux/extlinux.conf'"
	expect "initrd.img-$new holds scripts/eightram, init-top/00-eight-wdt, mtk_wdt, loop, squashfs, overlay" sh -c "
		for w in 'scripts/eightram\$' 'scripts/init-top/00-eight-wdt\$' '/mtk_wdt\\.ko' '/loop\\.ko' '/squashfs\\.ko' '/overlay\\.ko'; do grep -q \"\$w\" '$L/a-evidence-upgrade.log' || exit 1; done"
	expect "stub log after the upgrade: trial armed (boot_b_success 0, retry_boot_b 3)" sh -c "
		[ \"\$(tr '\n' ';' < '$R/run/eight-fw-setenv.log')\" = 'boot_b_success 0;retry_boot_b 3;' ]"

	step break-dkms PASS eight-upgrade-drill break-dkms
	{
		echo "--- default line: $(grep '^default' "$R/boot/extlinux/extlinux.conf"); entries: $(awk '$1 == "label" { l = $2 } $1 == "linux" { printf "%s=%s ", l, $2 }' "$R/boot/extlinux/extlinux.conf")"
		echo "--- /run/eight-fw-setenv.log"
		cat "$R/run/eight-fw-setenv.log"
	} | tee "$L/a-evidence-break.log" | sed 's/^/    /'
	expect "after break-dkms: default l1 (the old kernel $old), $new still listed first" sh -c "
		grep -qx 'default l1' '$R/boot/extlinux/extlinux.conf' &&
		awk '\$1 == \"linux\" { print \$2; exit }' '$R/boot/extlinux/extlinux.conf' | grep -qx '/boot/vmlinuz-$new'"
	expect "stub log after break-dkms: 4 calls, trial re-armed for the fallback kernel" sh -c "[ \"\$(wc -l < '$R/run/eight-fw-setenv.log')\" = 4 ]"

	step unbreak-dkms PASS eight-upgrade-drill unbreak-dkms
	expect "after unbreak-dkms: default l0 = $new again" sh -c "
		grep -qx 'default l0' '$R/boot/extlinux/extlinux.conf' && ls '$R/lib/modules/$new/updates/dkms/'mt7663s.ko*"
	expect "stub log after unbreak-dkms: 6 calls" sh -c "[ \"\$(wc -l < '$R/run/eight-fw-setenv.log')\" = 6 ]"

	log "A: boot marked good only once /run/eight-net-ok exists (eight-boot-success.service runs this)"
	{
		echo "--- without /run/eight-net-ok"
		inr eight-boot-trial success && echo "exit status 0" || echo "exit status $?"
		echo "--- with /run/eight-net-ok"
		echo 123 > "$R/run/eight-net-ok"
		inr eight-boot-trial success && echo "exit status 0" || echo "exit status $?"
		inr eight-boot-trial show
		rm -f "$R/run/eight-net-ok"
	} 2>&1 | tee "$L/a-evidence-success.log" | sed 's/^/    /'
	expect "boot success: refused without net-ok, then boot_b_success 1 logged" sh -c "
		grep -q 'exit status 1' '$L/a-evidence-success.log' && [ \"\$(tail -n 2 '$R/run/eight-fw-setenv.log' | head -n 1)\" = 'boot_b_success 1' ]"

	step status-after PASS eight-upgrade-drill status

	echo "$old" > "$D/kernel-old"
	echo "$new" > "$D/kernel-new"
	summary a
}

# A kernel upgrade whose DKMS build fails: break first, then upgrade. Own upper layer,
# thrown away afterwards (phase b uses the one phase a leaves).
phase_a2() {
	leave
	UP=upper2
	rm -rf "$D/upper2" "$D/ovwork-upper2"
	enter
	local old new
	RESULTS=()
	old=$(inr sh -c 'linux-version list | linux-version sort --reverse | head -n 1')
	step a2-break-only PASS eight-upgrade-drill break-dkms --only
	step a2-upgrade-broken PASS eight-upgrade-drill upgrade
	new=$(inr sh -c 'linux-version list | linux-version sort --reverse | head -n 1')
	{
		echo "--- packages"
		inr dpkg-query -W -f '${Package} ${Version} ${db:Status-Abbrev}\n' 'linux-image-*' 'linux-headers-*' 'linux-source-*' | grep -v ' un ' || true
		echo "--- dkms status"
		inr dkms status || true
		echo "--- default line: $(grep '^default' "$R/boot/extlinux/extlinux.conf"); entries: $(awk '$1 == "label" { l = $2 } $1 == "linux" { printf "%s=%s ", l, $2 }' "$R/boot/extlinux/extlinux.conf")"
		echo "--- /run/eight-fw-setenv.log: $(cat "$R/run/eight-fw-setenv.log" 2> /dev/null | tr '\n' ';')"
	} 2>&1 | tee "$L/a2-evidence.log" | sed 's/^/    /'
	[ "$new" != "$old" ] && RESULTS+=("PASS  the new kernel $new was installed although its DKMS build failed") || RESULTS+=("FAIL  no new kernel installed")
	expect "new kernel listed first but default is l1 = $old; nothing written to the U-Boot environment" sh -c "
		grep -qx 'default l1' '$R/boot/extlinux/extlinux.conf' &&
		awk '\$1 == \"linux\" { print \$2; exit }' '$R/boot/extlinux/extlinux.conf' | grep -qx '/boot/vmlinuz-$new' &&
		[ ! -s '$R/run/eight-fw-setenv.log' ]"
	step a2-unbreak PASS eight-upgrade-drill unbreak-dkms
	expect "after unbreak-dkms: default l0 = $new, module built, trial armed" sh -c "
		grep -qx 'default l0' '$R/boot/extlinux/extlinux.conf' && ls '$R/lib/modules/$new/updates/dkms/'mt7663s.ko* &&
		[ \"\$(tr '\n' ';' < '$R/run/eight-fw-setenv.log')\" = 'boot_b_success 0;retry_boot_b 3;' ]"
	step a2-status-after PASS eight-upgrade-drill status
	summary a2
	leave
	rm -rf "$D/upper2" "$D/ovwork-upper2"
}

summary() { # $1 = phase
	local r bad=0
	echo
	echo "==== phase $1: summary"
	for r in "${RESULTS[@]}"; do
		echo "  $r"
		case "$r" in FAIL*) bad=1 ;; esac
	done
	if [ "$bad" = 0 ]; then log "RESULT $1: PASS"; else log "RESULT $1: FAIL"; fi
}

# ---------------------------------------------------------------- QEMU pieces (as in qemu-test.sh)
virt_dtb() { # $1 = out: the machine's own DTB
	# shellcheck disable=SC2046
	qemu-system-aarch64 $(mach) -nic none -device i6300esb -machine dumpdtb="$1" -nographic > "$D/dumpdtb.log" 2>&1 || true
	[ -s "$1" ] || { echo "could not dump the virt DTB:" >&2; cat "$D/dumpdtb.log" >&2; exit 1; }
}
second_cpio() { # $1 = out: tiny initramfs that stands in for the stock OS after the kexec back
	local s=$D/second
	rm -rf "$s"
	mkdir -p "$s"/{bin,proc,sys,dev}
	install -m 0755 "$(command -v busybox)" "$s/bin/busybox"
	for a in sh mount cat echo sleep reboot tr wc sha256sum gunzip head grep ls; do ln -sf busybox "$s/bin/$a"; done
	cat > "$s/init" << 'EOS'
#!/bin/sh
export PATH=/bin
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t devtmpfs devtmpfs /dev
C=/proc/device-tree/chosen
echo "SECOND: kernel $(cat /proc/sys/kernel/osrelease) cmdline=[$(cat /proc/cmdline)]"
echo "SECOND: eight-test-reason=[$(tr -d '\0' < $C/eight-test-reason)] detail=[$(tr -d '\0' < $C/eight-test-detail)]"
echo "SECOND: eight-test-log $(wc -c < $C/eight-test-log) bytes gzip, $(gunzip -c $C/eight-test-log | wc -c) bytes text"
if grep -q eight.waitwdt /proc/cmdline; then
	# i6300esb has two stages of <timeout> each: up to 2 x 31 s after the last ping
	echo "SECOND: waiting 80 s for the armed watchdog to bite"
	sleep 80
	echo "SECOND: WATCHDOG DID NOT FIRE"
fi
echo "SECOND: done, rebooting"
reboot -f
EOS
	chmod +x "$s/init"
	python3 "$IMG/tools/mkcpio.py" "$s" | gzip -9 > "$1"
	rm -rf "$s"
}
stage_common() { # $1 = dir, $2 = HEALTH_MIN, $3 = extra env line: what go-debian.sh stages on the device
	local d=$1
	rm -rf "$d"
	mkdir -p "$d"/{nm,ssh,stock}
	cat > "$d/env" << EOS
STOCK_MAC=02:11:22:33:44:55
DEADMAN_MIN=60
HEALTH_MIN=$2
STAGE_EPOCH=$(date +%s)
${3:-}
EOS
	cat > "$d/nm/test-wifi.nmconnection" << 'EOS'
[connection]
id=test-wifi
uuid=5c6f0c2e-3b1b-4d0e-9d0b-111111111111
type=wifi

[wifi]
mode=infrastructure
ssid=qemu-dummy

[wifi-security]
key-mgmt=wpa-psk
psk=not-a-real-secret

[ipv4]
method=auto
EOS
	ssh-keygen -q -t ed25519 -N '' -C drill-dummy -f "$d/ssh/ssh_host_ed25519_key"
	cp "$OUT/vmlinuz" "$d/stock/Image"
	cp "$D/virt.dtb" "$d/stock/stock.dtb"
	fdtput -ts "$d/stock/stock.dtb" /chosen bootargs " root=/dev/ram0 console=ttyAMA0 panic=5 rdinit=/init eight.waitwdt"
	cp "$D/second.cpio.gz" "$d/stock/initrd"
}
post_report() { # $1 = tag: shell text for a post.sh that reports the state of the boot
	cat << EOS
p() { echo "$1: \$*"; }
p "kernel \$(uname -r) uptime \$(cut -d' ' -f1 /proc/uptime)s system=\$(systemctl is-system-running)"
p "cmdline: \$(cat /proc/cmdline)"
p "root: \$(findmnt -no SOURCE,FSTYPE,OPTIONS / | cut -c1-110)"
p "lower: loop0 backing file \$(cat /sys/block/loop0/loop/backing_file 2>&1), \$(df -m / | awk 'NR==2{print \$3" MB used in the overlay"}')"
for u in eight-stage eight-wdt-guard deadman net-health ssh NetworkManager systemd-timesyncd dbus eight-boot-success.path; do p "unit \$u: \$(systemctl is-active \$u)"; done
p "failed units: \$(systemctl --failed --no-legend | tr '\n' ';')"
p "sshd listening: \$(ss -ltnp | grep -c ':22 '); host key: \$(cut -d' ' -f3 /etc/ssh/ssh_host_ed25519_key.pub)"
p "nmcli: \$(nmcli -t -f NAME,TYPE connection show | tr '\n' ' ')"
p "env: \$(tr '\n' ' ' < /etc/eight-test.env)"
p "/boot/stock: \$(ls /boot/stock | tr '\n' ' ')"
p "watchdog0: \$(cat /sys/class/watchdog/watchdog0/identity) state=\$(cat /sys/class/watchdog/watchdog0/state) nowayout=\$(cat /sys/class/watchdog/watchdog0/nowayout) timeout=\$(cat /sys/class/watchdog/watchdog0/timeout); held by: \$(for q in /proc/[0-9]*; do ls -l \$q/fd 2> /dev/null | grep -q '/dev/watchdog' && tr '\0' ' ' < \$q/cmdline; done)"
p "wdt modules: \$(lsmod | grep -E '^(i6300esb|softdog|mtk_wdt)' | cut -d' ' -f1 | tr '\n' ' '); mt7663s: \$(modinfo -F filename mt7663s 2>&1) loaded=\$(lsmod | grep -c '^mt7663s')"
p "mem: \$(free -m | awk 'NR==2{print \$2" total "\$3" used "\$7" avail"}')"
p "menu default: \$(awk '\$1 == "default" { print \$2 }' /boot/extlinux/extlinux.conf); kernels: \$(ls /boot/vmlinuz-* | tr '\n' ' ')"
[ ! -s /var/log/eight-kexec-menu.last ] || sed "s/^/$1: kexec-menu.last: /" /var/log/eight-kexec-menu.last
EOS
}
qemu() { # $1 = name, $2 = kernel, $3 = initrd, $4 = kernel args
	local t0 rc=0
	t0=$(now)
	log "QEMU $1: guest RAM ${MEM}M, TCG, 2 vCPUs, timeout 30 min"
	log "  -kernel $2 ($(stat -c %s "$2") bytes) -initrd $3 ($(stat -c %s "$3") bytes)"
	log "  -append $4"
	# Guest RAM is a file on the scratch volume, not anonymous memory: QEMU keeps a second
	# copy of the initrd, and a guest that touches all of its RAM would push the process
	# past what the 2 GiB Docker VM has (it was OOM-killed there). File pages can be
	# written back and dropped instead.
	# shellcheck disable=SC2046
	timeout 1800 qemu-system-aarch64 $(mach) -accel tcg,tb-size=128 -nographic -no-reboot -nic none \
		-object "memory-backend-file,id=ram,size=${MEM}M,mem-path=$D/guest-ram,share=on,discard-data=on" \
		-machine memory-backend=ram \
		-kernel "$2" -initrd "$3" -append "$4" -device i6300esb -action watchdog=reset \
		< /dev/null > "$L/$1.log" 2>&1 || rc=$?
	rm -f "$D/guest-ram"
	log "QEMU $1 exited rc=$rc after $(($(now) - t0)) s, log $(wc -l < "$L/$1.log") lines: $L/$1.log"
}
keylines() { # $1 = name
	grep -aE "eight-init:|eight-initrd:|eight-stage:|eight-net-health:|eight-return:|eight-kexec-menu:|eight-handover:|eight-wdt-guard:|eight-menu-guard:|eight-boot-trial:|POST[0-9]*:|SECOND:|RESULT |Reached target.*(Multi-User|Basic System)|Kernel command line|Linux version|Unpacking initramfs|Freeing initrd|i6300|Starting new kernel|Bye|Kernel panic|FATAL|Out of memory|oom-kill" "$L/$1.log" |
		sed 's/\r$//' | cut -c1-250 | awk '!seen[$0]++' | head -n 260
}
has() { [ "$(tr -d '\r' < "$L/$1.log" | grep -acE "$2")" -gt 0 ]; }
re() { printf '%s' "$1" | sed 's/[.+]/\\&/g'; } # a kernel release as an ERE

# ---------------------------------------------------------------- phase b1
phase_b1() {
	[ -d "$D/upper" ] || { echo "run phase a first" >&2; exit 1; }
	enter
	local new old k i c t0
	new=$(cat "$D/kernel-new")
	old=$(cat "$D/kernel-old")
	local N
	N=$(re "$new")
	virt_dtb "$D/virt.dtb"
	second_cpio "$D/second.cpio.gz"
	stage_common "$R/var/tmp/drill-stage" 2
	{
		echo '#!/bin/sh'
		post_report POST
		echo 'eight-upgrade-drill status 2>&1 | sed "s/^/POST:   /"'
		echo 'p end'
	} > "$R/var/tmp/drill-stage/post.sh"

	log "B1: eight-kexec-menu --build-only in the upgraded root (native speed; memory figures are this 2 GiB Docker VM's)"
	t0=$(now)
	inr eight-kexec-menu --build-only --force --stage /var/tmp/drill-stage 2>&1 | tee "$L/b1-build.log" | sed 's/^/    /'
	log "B1: build took $(($(now) - t0)) s"
	k=$(sed -n 's/^KERNEL=//p' "$L/b1-build.log")
	i=$(sed -n 's/^INITRD=//p' "$L/b1-build.log")
	c=$(sed -n 's/^CMDLINE=//p' "$L/b1-build.log")
	[ -n "$k" ] && [ -n "$i" ] && [ -n "$c" ] || { log "RESULT b1: FAIL (eight-kexec-menu --build-only gave no result)"; exit 1; }
	RESULTS=()
	[ "$k" = "/boot/vmlinuz-$new" ] && RESULTS+=("PASS  eight-kexec-menu picked the default entry's kernel $k") || RESULTS+=("FAIL  kernel is $k, not /boot/vmlinuz-$new")
	if [ "$c" = "$(sed -n 's/^[[:space:]]*append //p' "$R/boot/extlinux/extlinux.conf" | head -n 1 | sed 's/root=[^ ]*/boot=eightram/')" ]; then
		RESULTS+=("PASS  command line = the default entry's append with root=... replaced: $c")
	else
		RESULTS+=("FAIL  command line: $c")
	fi
	for a in boot=eightram watchdog.open_timeout=120 net.ifnames=0; do
		case " $c " in *" $a "*) ;; *) RESULTS+=("FAIL  $a is not on the command line") ;; esac
	done

	# rootfstype=ramfs, in this test only: the unslimmed upgraded root does not fit the
	# rootfs tmpfs of a 1536 MB guest (half of what the initrd leaves); the 4 GB board has room
	qemu b1 "$R$k" "$R$i" "$c $QARGS rootfstype=ramfs"
	rm -rf "$R/var/tmp/eight-kexec" "$R/var/tmp/drill-stage"
	echo "---- b1: key lines"
	keylines b1
	has b1 "Linux version $N" && RESULTS+=("PASS  booted kernel $new") || RESULTS+=("FAIL  did not boot $new")
	has b1 "eight-initrd: test watchdog i6300esb loaded" && RESULTS+=("PASS  init-top/00-eight-wdt loaded the watchdog driver in the initrd") || RESULTS+=("FAIL  watchdog driver not loaded by the initrd")
	has b1 "eight-initrd: root: /rootfs.squashfs" && RESULTS+=("PASS  boot=eightram mounted the appended squashfs + tmpfs overlay") || RESULTS+=("FAIL  eightram did not mount the root")
	has b1 "POST: kernel $N " && has b1 "Reached target.*Multi-User" && has b1 "POST: failed units: *\$" && RESULTS+=("PASS  multi-user reached on $new, no failed units") || RESULTS+=("FAIL  multi-user / failed units (see POST: lines)")
	for u in eight-wdt-guard net-health ssh NetworkManager eight-boot-success.path; do
		has b1 "POST: unit $u: active" && RESULTS+=("PASS  unit $u active") || RESULTS+=("FAIL  unit $u not active")
	done
	has b1 "POST: nmcli: .*test-wifi" && has b1 "POST: sshd listening: [1-9].*drill-dummy" && RESULTS+=("PASS  staged WiFi profile and ssh host key in place") || RESULTS+=("FAIL  staged WiFi profile / host key missing")
	has b1 "POST:   RESULT status: PASS" && RESULTS+=("PASS  eight-upgrade-drill status inside the booted system: PASS") || RESULTS+=("FAIL  eight-upgrade-drill status inside the booted system")
	if has b1 "SECOND: eight-test-log" && has b1 "SECOND: waiting" && ! has b1 "DID NOT FIRE"; then
		RESULTS+=("PASS  return path from $new: stand-in stock kernel got the log, armed watchdog reset it")
	else
		RESULTS+=("FAIL  return path from $new")
	fi
	summary b1
}

# ---------------------------------------------------------------- phase b2
# What "slimmed" means, exactly. The real path needs the payload (Debian initrd + root
# squashfs) several times over in RAM at once: as the first-stage image's own squashfs,
# as the new file on the overlay tmpfs, in kexec's buffer, in the loaded segments, plus
# what the kernel parks while loading. The unslimmed upgraded root (484 MB payload) fits
# the 4 GB board, not a 1536 MB guest. So from the upgraded phase-a root this drops, and
# nothing else:
#   /usr/src/linux-*                     headers of both kernels, the linux-source tarball
#   /usr/lib/gcc /usr/libexec/gcc /usr/bin/aarch64-linux-gnu-*
#   /usr/lib/aarch64-linux-gnu/lib{asan,tsan,hwasan,lsan,ubsan}.so*      compiler, binutils
#   /usr/lib/linux-image-*               the kernel packages' device trees of other boards
#   /var/tmp/* /var/cache/apt /var/lib/apt/lists /var/lib/eight-drill     scratch, apt caches
#   in /lib/modules/<both>/kernel:       sound, and of drivers: media gpu scsi usb iio
#       infiniband hid md clk input ata hwmon staging phy target nvme mtd,
#       net/{ethernet,usb,can,phy,dsa,wwan} and net/wireless/<all but mediatek>;
#       of fs: bcachefs btrfs xfs ocfs2 smb nfs nfsd ceph gfs2 f2fs
#   then depmod and "update-initramfs -u" for both kernels: same hooks and scripts, the
#   two Debian initrds just hold fewer modules (MODULES=most of a smaller tree).
# Kernels, DKMS state, mt7663s, the boot menu, all scripts and credentials stay.
slim() { # $1 = root
	local s=$1 rel k d
	rm -rf "$s"/usr/src/linux-* "$s/usr/lib/gcc" "$s/usr/libexec/gcc" "$s"/usr/bin/aarch64-linux-gnu-* \
		"$s"/usr/lib/aarch64-linux-gnu/lib{asan,tsan,hwasan,lsan,ubsan}.so* "$s"/usr/lib/linux-image-* \
		"$s"/var/tmp/* "$s"/var/cache/apt/archives/*.deb "$s"/var/cache/apt/*.bin "$s"/var/lib/apt/lists/* "$s/var/lib/eight-drill"
	mount -t proc proc "$s/proc"
	for k in "$s"/lib/modules/*/kernel; do
		rel=$(basename "$(dirname "$k")")
		rm -rf "$k/sound"
		for d in media gpu scsi usb iio infiniband hid md clk input ata hwmon staging phy target nvme mtd \
			net/ethernet net/usb net/can net/phy net/dsa net/wwan; do rm -rf "$k/drivers/$d"; done
		for d in "$k"/drivers/net/wireless/*; do [ "$(basename "$d")" = mediatek ] || rm -rf "$d"; done
		for d in bcachefs btrfs xfs ocfs2 smb nfs nfsd ceph gfs2 f2fs; do rm -rf "$k/fs/$d"; done
		chroot "$s" depmod "$rel"
		chroot "$s" update-initramfs -u -k "$rel" > /dev/null
		log "  $rel: modules $(du -sm "$s/lib/modules/$rel" | cut -f1) MB, initrd.img $(($(stat -c %s "$s/boot/initrd.img-$rel") / 1048576)) MB, $(chroot "$s" lsinitramfs "/boot/initrd.img-$rel" | grep -cE 'scripts/eightram$|scripts/init-top/00-eight-wdt$|/(mtk_wdt|loop|squashfs|overlay|i6300esb)\.ko') of 7 eightram pieces in it"
	done
	umount "$s/proc"
}
phase_b2() {
	[ -d "$D/upper" ] || { echo "run phase a first" >&2; exit 1; }
	leave
	mount_lower
	local new old s=$D/slim ir=$D/ir st=$D/stage1 er=$D/eroot args1
	new=$(cat "$D/kernel-new")
	old=$(cat "$D/kernel-old")
	local N O
	N=$(re "$new")
	O=$(re "$old")
	rm -rf "$D/slim-upper" "$D/slim-work" "$ir" "$st" "$er"
	mkdir -p "$D/slim-upper" "$D/slim-work" "$s"
	# the phase-a upper layer, read-only, as the middle layer
	mount -t overlay overlay -o "lowerdir=$D/upper:$D/lower,upperdir=$D/slim-upper,workdir=$D/slim-work" "$s"
	log "B2: slimming the upgraded root ($(du -sm --apparent-size "$s" | cut -f1) MB before)"
	slim "$s"
	log "B2: $(du -sm --apparent-size "$s" | cut -f1) MB after"
	mksquashfs "$s" "$D/slim.squashfs" -noappend -no-progress -quiet -b 1M -comp xz -Xdict-size 100% > /dev/null
	umount "$s"
	rm -rf "$D/slim-upper" "$D/slim-work"

	# first-stage image: the busybox initramfs of the build, with this squashfs instead of its own
	mkdir -p "$ir"
	(cd "$ir" && cpio -i --quiet -d -m -f rootfs.squashfs < "$OUT/initrd-base.cpio")
	mv "$D/slim.squashfs" "$ir/rootfs.squashfs"
	(cd "$ir" && { find . -mindepth 1 ! -name rootfs.squashfs | sort; echo ./rootfs.squashfs; } | cpio -o -H newc --quiet > "$D/initrd-b2.img")
	log "B2: first-stage image: squashfs $(stat -c %s "$ir/rootfs.squashfs") bytes (xz), cpio $(stat -c %s "$D/initrd-b2.img") bytes"
	rm -rf "$ir"

	virt_dtb "$D/virt.dtb"
	second_cpio "$D/second.cpio.gz"
	# boot 1: long health limit, post.sh starts the drill's kexec step
	stage_common "$st" 60
	{
		echo '#!/bin/sh'
		post_report POST1
		echo 'p "fdt named by the menu: $(sha256sum /boot/dtb/mt8365-eight-pod.dtb | cut -c1-16) (the test put the virt machine DTB there), kaslr-seed $(fdtget -t x /boot/dtb/mt8365-eight-pod.dtb /chosen kaslr-seed 2>&1)"'
		echo 'p "starting: eight-upgrade-drill kexec"'
		echo "eight-upgrade-drill kexec --stage /root/stage2 --extra \"$QARGS\" 2>&1 | sed 's/^/POST1:   /'"
		echo 'p "eight-upgrade-drill kexec returned: the hand-over did not happen"'
		echo 'p "kexec -l output: $(tr "\n" "|" < /var/log/eight-kexec-menu.kexec-l.log 2>&1 | cut -c1-600)"'
		echo 'p "mem: $(free -m | awk "/^Mem:/ {print \$2, \"total\", \$3, \"used\", \$7, \"avail\"}")"'
		# nothing more to see: end the guest instead of waiting for the dead-man timer
		echo 'sleep 3; echo 1 > /proc/sys/kernel/sysrq; echo o > /proc/sysrq-trigger'
	} > "$st/post.sh"
	python3 "$IMG/tools/mkcpio.py" "$st" eight-stage | gzip -1 > "$D/stage-b2.cpio.gz"
	# /eight-root: the menu's fdt file becomes the machine's DTB; the stage for boot 2
	mkdir -p "$er/boot/dtb" "$er/root/stage2"
	chmod 0700 "$er/root"
	cp "$D/virt.dtb" "$er/boot/dtb/mt8365-eight-pod.dtb"
	cat > "$er/root/stage2/env" << EOS
STOCK_MAC=02:11:22:33:44:55
DEADMAN_MIN=60
HEALTH_MIN=60
HEALTH_REQUIRE=none
STAGE_EPOCH=$(date +%s)
EOS
	{
		echo '#!/bin/sh'
		post_report POST2
		echo 'i=0; while [ $i -lt 30 ] && ! systemctl is-active -q eight-boot-success.service; do sleep 2; i=$((i + 1)); done'
		echo 'p "net-ok: $(cat /run/eight-net-ok 2>&1); eight-boot-success.service: $(systemctl is-active eight-boot-success.service)"'
		echo 'p "fw-setenv log: $(tr "\n" ";" < /run/eight-fw-setenv.log 2>&1)"'
		echo 'eight-boot-trial show 2>&1 | sed "s/^/POST2:   /"'
		echo 'p "returning to the stock stand-in"'
		echo '/usr/local/sbin/eight-return.sh drill-done b2'
	} > "$er/root/stage2/post.sh"
	python3 "$IMG/tools/mkcpio.py" "$er" eight-root | gzip -1 >> "$D/stage-b2.cpio.gz"
	cat "$D/stage-b2.cpio.gz" >> "$D/initrd-b2.img"
	rm -rf "$st" "$er" "$D/stage-b2.cpio.gz"

	args1="console=ttyAMA0 panic=10 net.ifnames=0 systemd.gpt_auto=0 watchdog.open_timeout=120 systemd.journald.forward_to_console=1 systemd.show_status=1 eight.testwdt=i6300esb eight.testwdtargs=nowayout=1"
	qemu b2 "$OUT/vmlinuz" "$D/initrd-b2.img" "$args1"
	rm -f "$D/initrd-b2.img"
	echo "---- b2: key lines"
	keylines b2
	RESULTS=()
	has b2 "POST1: kernel $O " && RESULTS+=("PASS  boot 1: first-stage image on the image kernel $old") || RESULTS+=("FAIL  boot 1 did not come up on $old")
	has b2 "eight-kexec-menu:   kernel  /boot/vmlinuz-$N" && has b2 "eight-kexec-menu:   initrd  /boot/initrd.img-$N" && has b2 "eight-kexec-menu:   fdt     /boot/dtb/mt8365-eight-pod.dtb" &&
		RESULTS+=("PASS  eight-kexec-menu took kernel, initrd and fdt from the menu's default entry") || RESULTS+=("FAIL  eight-kexec-menu did not report the menu's files")
	has b2 "eight-kexec-menu: menu kernel $N loaded" && RESULTS+=("PASS  kexec -l of the menu kernel + initrd + appended root") || RESULTS+=("FAIL  kexec -l")
	has b2 "eight-kexec-menu: .*watchdog .*armed|eight-kexec-menu: watchdog" && RESULTS+=("PASS  shared hand-over ran (watchdog armed, kexec -e)") || RESULTS+=("FAIL  hand-over messages missing")
	has b2 "POST2: kernel $N " && has b2 "POST2: failed units: *\$" && RESULTS+=("PASS  boot 2: kernel $new, multi-user, no failed units") || RESULTS+=("FAIL  boot 2 not up on $new without failed units")
	has b2 "POST2: cmdline: .*boot=eightram" && ! has b2 "POST2: cmdline: .*root=" && RESULTS+=("PASS  boot 2 command line: the menu's append with root= replaced by boot=eightram") || RESULTS+=("FAIL  boot 2 command line")
	has b2 "POST2: kexec-menu.last: kernel: /boot/vmlinuz-$N" && RESULTS+=("PASS  boot 2 carries the record of the menu files it was booted from") || RESULTS+=("FAIL  no kexec-menu.last in boot 2")
	has b2 "POST2: watchdog0: .*nowayout=1.*held by: .*eight-wdt-guard" && RESULTS+=("PASS  boot 2: emulated watchdog (nowayout) taken over by eight-wdt-guard") || RESULTS+=("FAIL  boot 2: watchdog not held by eight-wdt-guard")
	has b2 "POST2: nmcli: .*test-wifi" && has b2 "POST2: sshd listening: [1-9].*drill-dummy" && has b2 "POST2: /boot/stock: .*Image" && RESULTS+=("PASS  boot 2: WiFi profile, ssh host key, /boot/stock survived via the squashfs") || RESULTS+=("FAIL  boot 2: credentials did not survive")
	has b2 "POST2: net-ok: [0-9].*eight-boot-success.service: active" && has b2 "POST2: fw-setenv log: .*boot_b_success 1;" && RESULTS+=("PASS  boot 2: /run/eight-net-ok -> eight-boot-success.service -> stub logged boot_b_success 1") || RESULTS+=("FAIL  boot 2: boot not marked good")
	if has b2 "SECOND: eight-test-reason=\[drill-done\]" && has b2 "SECOND: waiting" && ! has b2 "DID NOT FIRE"; then
		RESULTS+=("PASS  boot 3: eight-return.sh from $new reached the stock stand-in; the watchdog, armed through both kexecs, reset it")
	else
		RESULTS+=("FAIL  return to the stock stand-in / watchdog")
	fi
	summary b2
}

case "${1:-}" in
a) phase_a ;;
a2) phase_a2 ;;
b1) phase_b1 ;;
b2) phase_b2 ;;
dev-sync)
	# development aid: copy the current image/rootfs and image/rootfs-full files over the
	# phase-a root and regenerate its initrds (saves an image rebuild + phase a)
	enter
	for o in rootfs rootfs-full; do
		(cd "$IMG/$o" && find . -type f | sort) | while read -r f; do
			f=${f#./}
			mode=0644
			case "$f" in
			usr/local/sbin/* | usr/local/bin/* | etc/kernel/*.d/* | etc/initramfs-tools/hooks/* | etc/initramfs-tools/scripts/*/*) mode=0755 ;;
			esac
			install -D -o root -g root -m "$mode" "$IMG/$o/$f" "$R/$f"
		done
	done
	inr update-initramfs -u -k all
	;;
clean)
	leave
	rm -rf "$D"
	log "removed $D"
	;;
*)
	sed -n '2,/^#   \/cache/p' "$0" | sed 's/^# \{0,1\}//'
	exit 2
	;;
esac
