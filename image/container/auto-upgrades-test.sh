#!/bin/bash
# Runs in a plain Debian container (image/auto-upgrades-test.sh).
#  1. the release's kernel metapackage is installed while the security suite has a newer one
#  2. control: Debian's own unattended-upgrades settings would upgrade that kernel
#  3. with the hub's settings, the run the timer starts (apt.systemd.daily) installs the
#     other updates, leaves the kernel alone, removes nothing and asks for no reboot
#  4. the timer and service drop-ins parse and say what they should
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
SRC=/image/rootfs-full/etc
CONF=52eight-unattended-upgrades
fails=0
ok() { echo "ok    $*"; }
bad() { echo "FAIL  $*"; fails=$((fails + 1)); }
check() { local what=$1; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }
. /etc/os-release
CN=$VERSION_CODENAME
LOG=/var/log/unattended-upgrades/unattended-upgrades.log

printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod 0755 /usr/sbin/policy-rc.d
apt-get -qq -o Acquire::Retries=3 update
ver_in() { apt-cache madison "$1" | awk -F'|' -v s="$2/" '{gsub(/ /, "", $2); split($3, a, " "); if (index(a[2], s) == 1) { print $2; exit }}'; }
OLD=$(ver_in linux-image-arm64 "$CN")
NEW=$(apt-cache policy linux-image-arm64 | awk '/Candidate:/{print $2}')
echo "kernel metapackage: $CN has ${OLD:-none}, the candidate is ${NEW:-none}"
if [ -z "$OLD" ] || [ "$OLD" = "$NEW" ]; then
	echo "SKIP  no kernel update is waiting in the archives right now: nothing to hold back"
	exit 77
fi

echo "== installing linux-image-arm64=$OLD, unattended-upgrades, systemd"
apt-get -y -qq --no-install-recommends -o Acquire::Retries=3 -o Dpkg::Use-Pty=0 install \
	"linux-image-arm64=$OLD" unattended-upgrades systemd > /tmp/install.log 2>&1 || { tail -30 /tmp/install.log; exit 1; }
images() { dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 'linux-image-[0-9]*' | awk '$1 == "ii" {print $2}' | tr '\n' ' '; }
OLDIMG=$(images)

upgradable() { apt list --upgradable 2> /dev/null | awk -F/ '/upgradable from/{print $1}'; }
others() { upgradable | grep -Ev '^linux-' || true; }
if [ -z "$(others)" ]; then
	# nothing else is waiting: put one package back to the release's version
	O=$(ver_in openssl "$CN"); N=$(apt-cache policy openssl | awk '/Candidate:/{print $2}')
	if [ -n "$O" ] && [ "$O" != "$N" ]; then
		apt-get -y -qq --no-install-recommends --allow-downgrades install "openssl=$O" "libssl3t64=$O" > /tmp/downgrade.log 2>&1 || true
	fi
fi
OTHERS=$(others | tr '\n' ' ')
echo "waiting updates: kernel $(upgradable | grep -E '^linux-' | tr '\n' ' ')/ others: ${OTHERS:-none}"
if [ -z "$OTHERS" ]; then
	echo "SKIP  only the kernel has an update waiting: cannot show that other updates go in"
	exit 77
fi
dpkg-query -W -f '${Package}\n' | sort > /tmp/pkgs.before

will() { sed -n 's/^Packages that will be upgraded: //p' "$1" | tr ' ' '\n'; }

echo "== control: Debian's own settings"
unattended-upgrade --dry-run -d > /tmp/control.log 2>&1 || true
check "control: without the hub's settings the kernel would be upgraded" sh -c "sed -n 's/^Packages that will be upgraded: //p' /tmp/control.log | tr ' ' '\n' | grep -qx linux-image-arm64"

echo "== the hub's settings"
install -m 0644 "$SRC/apt/apt.conf.d/$CONF" /etc/apt/apt.conf.d/
dump=$(apt-config dump)
for kv in 'APT::Periodic::Update-Package-Lists "1"' 'APT::Periodic::Unattended-Upgrade "1"' \
	'Unattended-Upgrade::Automatic-Reboot "false"' 'Unattended-Upgrade::Remove-Unused-Kernel-Packages "false"' \
	'Unattended-Upgrade::Remove-New-Unused-Dependencies "false"' 'Unattended-Upgrade::Remove-Unused-Dependencies "false"'; do
	check "apt-config: $kv" grep -qF "$kv;" <<< "$dump"
done
for p in linux-image- linux-headers- linux-kbuild- linux-source- firmware- initramfs-tools u-boot- libubootenv; do
	check "apt-config: held back: $p" grep -qF "Unattended-Upgrade::Package-Blacklist:: \"$p\";" <<< "$dump"
done
# the names that must be held, and names that must not be caught by accident
check "held-back patterns against package names" python3 - <<'PY'
import re, subprocess, sys
pats = [l.split('"')[1] for l in subprocess.run(["apt-config", "dump"], capture_output=True, text=True).stdout.splitlines()
        if l.startswith("Unattended-Upgrade::Package-Blacklist:: ")]
held = ["linux-image-arm64", "linux-image-6.12.121+deb13-arm64", "linux-headers-arm64", "linux-headers-6.12.121+deb13-common",
        "linux-kbuild-6.12.121+deb13", "linux-source-6.12", "firmware-mediatek", "firmware-misc-nonfree", "firmware-linux-free",
        "initramfs-tools", "initramfs-tools-core", "initramfs-tools-bin", "u-boot-menu", "u-boot-tools", "libubootenv-tool", "libubootenv0.1"]
free = ["libc6", "openssl", "libssl3t64", "openssh-server", "wpasupplicant", "network-manager", "systemd", "udev", "kmod",
        "linux-libc-dev", "linux-base", "libudev1", "dkms", "sudo", "tzdata", "python3.13"]
is_held = lambda n: any(re.match(p, n) for p in pats)   # as unattended-upgrade matches them
wrong = [n for n in held if not is_held(n)] + ["!" + n for n in free if is_held(n)]
print("    patterns:", " ".join(pats))
if wrong: print("    wrong:", " ".join(wrong))
sys.exit(1 if wrong else 0)
PY

unattended-upgrade --dry-run -d > /tmp/dry.log 2>&1 || true
grep -E '^(Allowed origins are|Initial blacklist)' /tmp/dry.log | cut -c1-400 | sed 's/^/    /'
check "dry run: the -updates suite is an allowed origin" grep -q "^Allowed origins are:.*codename=$CN-updates" /tmp/dry.log
check "dry run: the release and its security suite still are" sh -c "grep '^Allowed origins are:' /tmp/dry.log | grep -q 'codename=$CN,label=Debian,' && grep '^Allowed origins are:' /tmp/dry.log | grep -q 'codename=$CN-security,label=Debian-Security'"
check "dry run: no kernel package among the packages to upgrade" sh -c "! sed -n 's/^Packages that will be upgraded: //p' /tmp/dry.log | tr ' ' '\n' | grep -q '^linux-'"
for p in $OTHERS; do
	check "dry run: $p will be upgraded" sh -c "sed -n 's/^Packages that will be upgraded: //p' /tmp/dry.log | tr ' ' '\n' | grep -qxF '$p'"
done
check "dry run: says the kernel is held back" grep -qiE "blacklisted.*linux-image-arm64|linux-image-arm64.*(blacklist|kept back)" /tmp/dry.log

echo "== the run the timers start (apt.systemd.daily update, then install)"
rm -f /var/lib/apt/periodic/*
: > "$LOG"   # the dry runs above wrote to it too
/usr/lib/apt/apt.systemd.daily update > /tmp/daily-update.log 2>&1 || { bad "apt.systemd.daily update"; tail -5 /tmp/daily-update.log; }
/usr/lib/apt/apt.systemd.daily install > /tmp/daily-install.log 2>&1 || { bad "apt.systemd.daily install"; tail -5 /tmp/daily-install.log; }
check "it ran unattended-upgrade (log written)" test -s "$LOG"
grep -E "Packages that will be upgraded|All upgrades installed|ERROR|WARNING" "$LOG" | cut -c1-300 | sed 's/^/    /' || true
check "log: all upgrades installed" grep -q "All upgrades installed" "$LOG"
check "log: no error" sh -c "! grep -q ' ERROR ' '$LOG'"
check "linux-image-arm64 is still $OLD" test "$(dpkg-query -W -f '${Version}' linux-image-arm64)" = "$OLD"
check "the installed kernel images are the same as before ($(images))" test "$(images)" = "$OLDIMG"
left=$(others | tr '\n' ' ')
check "no other update is left waiting (${left:-none})" test -z "$left"
check "the kernel update is still waiting" sh -c "apt list --upgradable 2>/dev/null | grep -q '^linux-image-arm64/'"
dpkg-query -W -f '${Package}\n' | sort > /tmp/pkgs.after
gone=$(comm -23 /tmp/pkgs.before /tmp/pkgs.after | tr '\n' ' ')
check "no package was removed (${gone:-none})" test -z "$gone"
check "no package is half-installed" sh -c "! dpkg -l | grep -Eq '^(iU|iF|iH|rc) '"
check "no reboot was scheduled" sh -c "! pgrep -x shutdown > /dev/null && [ ! -e /run/systemd/shutdown/scheduled ]"

echo "== timer and service drop-ins"
for u in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service; do
	install -d "/etc/systemd/system/$u.d"
	install -m 0644 "$SRC/systemd/system/$u.d/10-eight.conf" "/etc/systemd/system/$u.d/"
done
out=$(systemd-analyze verify apt-daily.timer apt-daily-upgrade.timer 2>&1 | grep -E "apt-daily|10-eight" || true)
check "systemd-analyze verify has nothing to say about them${out:+: $out}" test -z "$out"
cal() { sed -n 's/^OnCalendar=//p' "$SRC/systemd/system/$1.d/10-eight.conf" | grep -v '^$'; }
lists=$(cal apt-daily.timer); upg=$(cal apt-daily-upgrade.timer)
check "one schedule each: lists '$lists', upgrade '$upg'" test "$(printf '%s\n' "$lists" "$upg" | wc -l)" = 2
check "both schedules parse" sh -c "systemd-analyze calendar '$lists' > /dev/null && systemd-analyze calendar '$upg' > /dev/null"
tod() { systemd-analyze calendar "$1" | sed -n 's/.*Normalized form: \*-\*-\* \([0-9:]*\)$/\1/p' | awk -F: '{print $1 * 60 + $2}'; }
check "the lists are refreshed at least 60 minutes before the upgrade ($(tod "$lists") -> $(tod "$upg"))" test $(( $(tod "$upg") - $(tod "$lists") )) -ge 60
for u in apt-daily.timer apt-daily-upgrade.timer; do
	f=$SRC/systemd/system/$u.d/10-eight.conf
	check "$u: the default schedule is cleared first" sh -c "grep -n '^OnCalendar=' '$f' | head -n 1 | grep -q ':OnCalendar=\$'"
	check "$u: not persistent" grep -qx 'Persistent=false' "$f"
done
check "apt-daily.service: installed hub only" grep -qx 'ConditionPathExists=/etc/eight-installed' "$SRC/systemd/system/apt-daily.service.d/10-eight.conf"
check "apt-daily-upgrade.service: installed hub only" grep -qx 'ConditionPathExists=/etc/eight-installed' "$SRC/systemd/system/apt-daily-upgrade.service.d/10-eight.conf"
check "apt-daily-upgrade.service: runs eight-kernel-prune afterwards, failure tolerated" grep -qx 'ExecStartPost=-/usr/local/sbin/eight-kernel-prune' "$SRC/systemd/system/apt-daily-upgrade.service.d/10-eight.conf"
check "eight-kernel-prune parses and is executable" sh -c "sh -n /image/rootfs-full/usr/local/sbin/eight-kernel-prune && test -x /image/rootfs-full/usr/local/sbin/eight-kernel-prune"
prune=$(/image/rootfs-full/usr/local/sbin/eight-kernel-prune --dry-run 2>&1 | tail -n 1)
check "eight-kernel-prune --dry-run: nothing to remove here ($prune)" test "$prune" = "eight-kernel-prune: no old kernel to remove"
check "apt-daily-upgrade.service: only in a boot that counts as good" grep -qx 'ConditionPathExists=/run/eight-boot-healthy' "$SRC/systemd/system/apt-daily-upgrade.service.d/10-eight.conf"

echo
if [ "$fails" = 0 ]; then echo "RESULT: PASS"; else echo "RESULT: $fails FAILED"; exit 1; fi
