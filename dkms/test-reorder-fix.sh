#!/bin/sh
# Build the patched mt76.ko with mt76-reorder-fix-dkms in a clean debian:trixie
# arm64 container, next to mt7663s-dkms, and check that it can take the place
# of the mt76.ko of the linux-image package (check-mt76-ko.py), and that the
# A-MSDU collection of the patched source behaves (test-amsdu-logic.sh).
#
#   ./test-reorder-fix.sh            kernel of linux-image-arm64 in trixie main only
#   ./test-reorder-fix.sh security   the same with trixie-security enabled
#
# The patched module is copied to build/modules/<kernel release>/mt76-reorder-fix/.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
fix=$(ls "$root"/build/debs/mt76-reorder-fix-dkms_*_all.deb | tail -n 1)
drv=$(ls "$root"/build/debs/mt7663s-dkms_*_all.deb | tail -n 1)
mkdir -p "$root/build/modules"

docker run --rm --platform linux/arm64 \
    -e SECURITY="${1:-}" \
    -v "$fix:/tmp/debs/$(basename "$fix"):ro" \
    -v "$drv:/tmp/debs/$(basename "$drv"):ro" \
    -v "$here/check-mt76-ko.py:/tmp/check-mt76-ko.py:ro" \
    -v "$here/test-amsdu-logic.sh:/tmp/amsdu/test-amsdu-logic.sh:ro" \
    -v "$here/amsdu-harness.c:/tmp/amsdu/amsdu-harness.c:ro" \
    -v "$root/image/rootfs-full/usr/local/sbin/eight-mt76-trial:/tmp/eight-mt76-trial:ro" \
    -v "$root/build/modules:/out" \
    debian:trixie bash -euo pipefail -c '
export DEBIAN_FRONTEND=noninteractive
key=/usr/share/keyrings/debian-archive-keyring.pgp

rm -f /etc/apt/sources.list.d/*
printf "Types: deb\nURIs: http://deb.debian.org/debian\nSuites: trixie\nComponents: main\nSigned-By: $key\n" \
    >/etc/apt/sources.list.d/debian.sources
if [ "$SECURITY" = security ]; then
    printf "Types: deb\nURIs: http://deb.debian.org/debian-security\nSuites: trixie-security\nComponents: main\nSigned-By: $key\n" \
        >/etc/apt/sources.list.d/security.sources
fi
apt-get -q update >/dev/null

section() { printf "\n=== %s\n" "$*"; }
fail() { echo "FAILED: $*"; exit 1; }

image=$(apt-cache depends --no-recommends --no-suggests linux-image-arm64 |
    sed -n "s/^ *Depends: \(linux-image-[0-9].*\)/\1/p" | head -n 1)
R=${image#linux-image-}
section "kernel release $R: install linux-image, linux-headers, python3 and both dkms packages"
# gcc and libc6-dev: for the A-MSDU test program (the module build has its own compiler)
apt-get -q -y install --no-install-recommends "linux-image-$R" "linux-headers-$R" python3 gcc libc6-dev /tmp/debs/*.deb \
    >/tmp/apt.log 2>&1 || { tail -n 60 /tmp/apt.log; exit 1; }
sed -n "/^Setting up mt76-reorder-fix-dkms/,/^Setting up [^m]/p" /tmp/apt.log | head -n 40
dpkg-query -W "linux-image-$R" "linux-headers-$R" "linux-source*" dkms mt7663s-dkms mt76-reorder-fix-dkms

# "dkms status" can exit 1 with nothing wrong (its last test is the result), and grep -q on a
# pipe can kill it under pipefail: take the text, look at it afterwards
status() { dkms status "$@" 2>&1 || true; }
has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }

section "dkms status"
st=$(status); echo "$st"
has "$st" "mt76-reorder-fix/$(dpkg-query -W -f "\${Version}" mt76-reorder-fix-dkms), $R, aarch64: installed" || {
    cat /var/lib/dkms/mt76-reorder-fix/*/build/make.log 2>/dev/null | tail -n 40 || true; fail "mt76-reorder-fix not installed for $R"; }
has "$st" "mt7663s/$(dpkg-query -W -f "\${Version}" mt7663s-dkms), $R, aarch64: installed" || fail "mt7663s not installed for $R"

section "what the pre-build step did"
grep -h "^mt76-reorder-fix:" /var/lib/dkms/mt76-reorder-fix/*/"$R"/*/log/make.log
grep -hq "^mt76-reorder-fix: fix applied: mt76_rx_poll_complete()" /var/lib/dkms/mt76-reorder-fix/*/"$R"/*/log/make.log || fail "the reorder fix was not applied"
grep -hq "^mt76-reorder-fix: fix applied: mt76_rx_release_burst()" /var/lib/dkms/mt76-reorder-fix/*/"$R"/*/log/make.log || fail "the A-MSDU fix was not applied"
grep -hq "^mt76-reorder-fix: exports checked: [1-9]" /var/lib/dkms/mt76-reorder-fix/*/"$R"/*/log/make.log || fail "the exports were not checked"
grep -hE "warning|error" /var/lib/dkms/mt76-reorder-fix/*/"$R"/*/log/make.log | head -n 10 || true

section "which mt76.ko the kernel would load"
ko=/lib/modules/$R/updates/dkms/mt76.ko.xz
# While the rebuilt module is installed, DKMS keeps the one of the linux-image package ($orig)
# in its own tree ($kept) and puts it back when the rebuilt one is removed.
orig=/lib/modules/$R/kernel/drivers/net/wireless/mediatek/mt76/mt76.ko.xz
kept=/var/lib/dkms/mt76-reorder-fix/original_module/$R/aarch64/mt76.ko.xz
[ -f "$kept" ] && [ ! -e "$orig" ] || fail "expected DKMS to keep the linux-image module as $kept"
[ "$(modinfo -k "$R" -F filename mt76)" = "$ko" ] || fail "modinfo finds $(modinfo -k "$R" -F filename mt76), not $ko"
echo "modinfo -k $R -F filename mt76: $ko"
deps=$(modprobe --dry-run --show-depends -S "$R" mt7663s); echo "$deps" | sed "s/^/  /"
has "$deps" " $ko" || fail "mt7663s would not pull the patched mt76"

section "depmod -n -e -E Module.symvers $R (unresolved symbols, CRC mismatches)"
depmod -n -e -E "/lib/modules/$R/build/Module.symvers" "$R" 2>&1 >/dev/null | tee /tmp/depmod.err
[ ! -s /tmp/depmod.err ] || fail "depmod reported problems"
echo "no warnings"

section "patched mt76.ko against the one of linux-image-$R"
xz -dc "$ko" >/tmp/mt76-patched.ko
xz -dc "$kept" >/tmp/mt76-orig.ko
python3 /tmp/check-mt76-ko.py /tmp/mt76-patched.ko /tmp/mt76-orig.ko || fail "check-mt76-ko.py"

V=$(dpkg-query -W -f "\${Version}" mt76-reorder-fix-dkms)
S=/var/lib/mt76-reorder-fix-dkms

section "A-MSDU collection: the source as built, and the unmodified source"
# DKMS empties its build directory: make the patched file again, the way dkms-pre-build.sh does,
# from the copy of the unmodified sources that the build saved
mkdir -p /tmp/unmod /tmp/patched && tar -xJf "$S/$R.tar.xz" -C /tmp/unmod
cp /tmp/unmod/mac80211.c /tmp/patched/mac80211.c
(cd "/usr/src/mt76-reorder-fix-$V" && ./apply-reorder-fix.sh /tmp/patched/mac80211.c && ./apply-amsdu-fix.sh /tmp/patched/mac80211.c) | sed "s/^/  /"
echo "patched mac80211.c: sha256 $(sha256sum /tmp/patched/mac80211.c | cut -c1-64)"
sh /tmp/amsdu/test-amsdu-logic.sh /tmp/patched/mac80211.c || fail "the A-MSDU collection of the patched source"
if sh /tmp/amsdu/test-amsdu-logic.sh /tmp/unmod/mac80211.c >/tmp/unmod.log 2>&1; then fail "the test passes on the unmodified source: it proves nothing"; fi
echo "unmodified source: $(grep -c "^FAIL " /tmp/unmod.log) of $(grep -c "^\(ok  \|FAIL\) " /tmp/unmod.log) sequences fail, as they should"
# B = id of the boot being played; /tmp/taint = /sys/module/mt76/taint (there while mt76 is loaded)
trial() { EIGHT_MT76_BOOT_ID=$B EIGHT_MT76_REL=$R EIGHT_MT76_TAINT_FILE=/tmp/taint EIGHT_MT76_GOOD_FILE=/tmp/good sh /tmp/eight-mt76-trial "$@"; }
is_orig() { [ "$(modinfo -k "$R" -F filename mt76)" = "$orig" ] && [ ! -e "$ko" ]; }
is_fix() { [ "$(modinfo -k "$R" -F filename mt76)" = "$ko" ]; }

section "check-exports.sh: refuses another CRC, a missing export, an extra export"
ks=/lib/modules/$R/build
ce() { (cd /tmp/ce && sh "/usr/src/mt76-reorder-fix-$V/check-exports.sh" "$ks"); }
mkdir -p /tmp/ce
awk -F"\t" "\$3 ~ /mediatek\/mt76\/mt76\$/" "$ks/Module.symvers" >/tmp/ce/good
[ "$(wc -l </tmp/ce/good)" -gt 50 ] || fail "Module.symvers of the headers lists no mt76 exports"
cp /tmp/ce/good /tmp/ce/Module.symvers; ce || fail "check-exports.sh refuses the exports of the kernel itself"
sed "1s/^0x......../0xdeadbeef/" /tmp/ce/good >/tmp/ce/Module.symvers
if ce 2>/tmp/ce/err; then fail "check-exports.sh accepted another CRC"; fi; sed "s/^/  /" /tmp/ce/err
sed 1d /tmp/ce/good >/tmp/ce/Module.symvers
if ce 2>/tmp/ce/err; then fail "check-exports.sh accepted a missing export"; fi; sed "s/^/  /" /tmp/ce/err
{ cat /tmp/ce/good; printf "0x12345678\tmt76_not_in_the_kernel\tx\tEXPORT_SYMBOL_GPL\t\n"; } >/tmp/ce/Module.symvers
if ce 2>/tmp/ce/err; then fail "check-exports.sh accepted an extra export"; fi; sed "s/^/  /" /tmp/ce/err

section "trial boot: the package was installed in this boot, mt76 of linux-image is loaded"
B=boot0; rm -f /tmp/good; : >/tmp/taint
trial check
[ ! -e "$S/trying-$R" ] && is_fix || fail "a check with mt76 loaded must not start a trial"

section "trial boot: first boot with the rebuilt module, then proven"
B=boot1; rm -f /tmp/taint
trial check
[ "$(sed -n 1p "$S/trying-$R")" = boot1 ] || fail "check did not start a trial"
[ "$(sed -n 2p "$S/trying-$R")" = "$(sha256sum "$ko" | cut -d" " -f1)" ] || fail "the trial mark lacks the checksum of the module"
echo OE >/tmp/taint
trial check
[ "$(sed -n 1p "$S/trying-$R")" = boot1 ] && is_fix || fail "a second check in the boot on trial must change nothing"
if trial proven; then fail "proven without a good boot must not succeed"; fi
echo "uptime 150s" >/tmp/good; : >/tmp/taint
trial proven
[ -e "$S/trying-$R" ] && [ ! -e "$S/proven-$R" ] || fail "a good boot with the linux-image module loaded must not prove the rebuilt one"
echo OE >/tmp/taint
trial proven
[ -e "$S/proven-$R" ] && [ ! -e "$S/trying-$R" ] || fail "a good boot with the rebuilt module loaded must prove it"
B=boot2; rm -f /tmp/taint
trial check
is_fix && [ ! -e "$S/trying-$R" ] && [ -e "$S/proven-$R" ] || fail "a proven module must be left alone"
trial status

section "trial boot: another build of the module after one was proven"
cp -p "$ko" /tmp/ko.keep; printf x >>"$ko"
B=boot2b
trial check
[ ! -e "$S/proven-$R" ] && [ "$(sed -n 1p "$S/trying-$R")" = boot2b ] || fail "a changed module file must be on trial again"
cp -p /tmp/ko.keep "$ko"; rm -f "$S/trying-$R"
echo boot1 >"$S/proven-$R"    # a mark of package 1.0: no checksum
B=boot2c
trial check
[ ! -e "$S/proven-$R" ] && [ "$(sed -n 1p "$S/trying-$R")" = boot2c ] || fail "a proven mark without a checksum must not count"
echo OE >/tmp/taint; echo "uptime 150s" >/tmp/good
trial proven
[ "$(sed -n 2p "$S/proven-$R")" = "$(sha256sum "$ko" | cut -d" " -f1)" ] || fail "the proven mark lacks the checksum of the module"
B=boot2d; rm -f /tmp/taint
trial check
[ -e "$S/proven-$R" ] && [ ! -e "$S/trying-$R" ] || fail "the same file, proven, must be left alone"

section "trial boot: the boot with the rebuilt module never counted as good"
rm -f "$S/proven-$R" /tmp/good
B=boot3
trial check
[ "$(sed -n 1p "$S/trying-$R")" = boot3 ] || fail "check did not start a trial"
B=boot4
trial check
is_orig || fail "after a failed trial modprobe must find the linux-image module, found $(modinfo -k "$R" -F filename mt76)"
[ -e "$S/disabled-$R" ] && [ ! -e "$S/trying-$R" ] || fail "markers after a failed trial: $(ls "$S")"
has "$(modprobe --dry-run --show-depends -S "$R" mt7663s)" " $orig" || fail "mt7663s would not pull the linux-image mt76"
xz -dc "$orig" | cmp - /tmp/mt76-orig.ko || fail "the linux-image module that came back is not the original"
v=$(dpkg --verify "linux-image-$R" 2>&1 || true)
[ -z "$v" ] || { echo "$v"; fail "linux-image-$R does not verify after the revert"; }
echo "dpkg --verify linux-image-$R: clean"
depmod -n -e -E "/lib/modules/$R/build/Module.symvers" "$R" 2>&1 >/dev/null | tee /tmp/depmod.err
[ ! -s /tmp/depmod.err ] || fail "depmod reported problems after the revert"
echo "--- what the kernel hook would run now: dkms autoinstall -k $R"
rc=0; dkms autoinstall -k "$R" >/tmp/auto.log 2>&1 || rc=$?
sed "s/^/  /" /tmp/auto.log; echo "  exit status $rc"
is_orig || fail "dkms autoinstall brought the rebuilt module back for a disabled kernel"
status | sed "s/^/  /"
B=boot5
trial check
is_orig || fail "check on a disabled kernel changed something"
trial status

section "trial boot: retry"
trial retry
is_fix && [ ! -e "$S/disabled-$R" ] && [ ! -e "$S/trying-$R" ] || fail "retry did not install the rebuilt module"
[ -f "$kept" ] || fail "after retry DKMS does not keep the linux-image module"
xz -dc "$ko" >/tmp/mt76-retry.ko
python3 /tmp/check-mt76-ko.py /tmp/mt76-retry.ko /tmp/mt76-orig.ko >/dev/null || fail "module after retry"
echo "retry: ok"

section "kernels without a matching source are skipped (dkms exit status 77)"
dkms unbuild "mt76-reorder-fix/$V" -k "$R" >/dev/null
mv "$S/$R.tar.xz" /tmp/saved-copy.tar.xz
mkdir -p /tmp/fake
printf "#!/bin/sh\ncase \"\$*\" in *linux-source-6.12*) echo 6.12.9999-1 ;; *) exec /usr/bin/dpkg-query \"\$@\" ;; esac\n" >/tmp/fake/dpkg-query
chmod +x /tmp/fake/dpkg-query
rc=0; PATH=/tmp/fake:$PATH dkms build "mt76-reorder-fix/$V" -k "$R" >/tmp/skip.log 2>&1 || rc=$?
sed "s/^/  /" /tmp/skip.log; echo "  exit status $rc"
[ "$rc" = 77 ] || fail "expected dkms exit status 77, got $rc"
is_orig || fail "a skipped kernel must keep the linux-image module"
mv /tmp/saved-copy.tar.xz "$S/$R.tar.xz"
echo "--- and what the kernel hook runs brings it back: dkms autoinstall -k $R"
dkms autoinstall -k "$R" >/tmp/back.log 2>&1 || { cat /tmp/back.log; fail "autoinstall after the skip test"; }
grep -h "Autoinstall on" /tmp/back.log | sed "s/^/  /"
is_fix || fail "autoinstall did not install the rebuilt module"

section "rebuild from the saved copy (linux-source gone), then remove the package"
ls -l /var/lib/mt76-reorder-fix-dkms/
mv /usr/src/linux-source-*.tar.xz /tmp/
dkms uninstall "mt76-reorder-fix/$V" -k "$R" >/dev/null && dkms unbuild "mt76-reorder-fix/$V" -k "$R" >/dev/null
[ "$(modinfo -k "$R" -F filename mt76)" = "$orig" ] || fail "after uninstall modinfo should find the original"
dkms install "mt76-reorder-fix/$V" -k "$R" >/tmp/rebuild.log 2>&1 || { cat /tmp/rebuild.log; fail "rebuild from the saved copy"; }
grep -h "saved by an earlier build" /var/lib/dkms/mt76-reorder-fix/*/"$R"/*/log/make.log || fail "the rebuild did not use the saved copy"
echo "--- how dkms reads dkms.conf (for the record)"
sed -n "/^read_conf()/,/^}/p" /usr/sbin/dkms | grep -n "source \|safe_source" | head -n 5 || true
xz -dc "$ko" >/tmp/mt76-rebuilt.ko
python3 /tmp/check-mt76-ko.py /tmp/mt76-rebuilt.ko /tmp/mt76-orig.ko >/dev/null || fail "rebuilt module differs"
echo "rebuilt from the saved copy: ok"
apt-get -q -y remove mt76-reorder-fix-dkms >/tmp/remove.log 2>&1 || { cat /tmp/remove.log; fail "package removal"; }
[ ! -e "$ko" ] && [ "$(modinfo -k "$R" -F filename mt76)" = "$orig" ] || fail "after removal modinfo should find the original"
echo "package removed: mt76 is the linux-image module again"

section "result"
mkdir -p "/out/$R/mt76-reorder-fix"
cp /tmp/mt76-patched.ko "/out/$R/mt76-reorder-fix/mt76.ko"
(cd "/out/$R/mt76-reorder-fix" && sha256sum mt76.ko)
echo "PASS for $R"
'
