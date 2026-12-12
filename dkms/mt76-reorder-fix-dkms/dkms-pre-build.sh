#!/bin/bash
# SPDX-License-Identifier: ISC
#
# dkms-pre-build.sh KERNELVER [KERNEL_BUILD_DIR]
#
# Puts the sources of mt76.ko of exactly the kernel being built for next to
# this script, with the two receive fixes applied, for the Kbuild file to compile:
#
#   *.c *.h      top level of drivers/net/wireless/mediatek/mt76
#   mt76-objs.mk the kernel's own object list for mt76.ko
#   fix-status   one line per fix: what was done to mac80211.c
#
# They are taken from /usr/src/linux-source-X.Y.tar.* (package linux-source-X.Y).
# mt76.ko defines struct mt76_dev and friends for Debian's other mt76 modules,
# so the source must be the one the target kernel was built from: the upstream
# versions are compared and must be equal (see mt7663s-dkms for the reasoning).
# A copy of the unmodified files is saved in /var/lib/mt76-reorder-fix-dkms,
# one small archive per kernel, for later rebuilds for a kernel that is still
# installed after linux-source has moved on.
#
# Fix 1 (apply-reorder-fix.sh), in mt76_rx_poll_complete():
#
#   -	if (mtk_wed_device_active(&dev->mmio.wed))
#   +	if ((mt76_is_mmio(dev) && mtk_wed_device_active(&dev->mmio.wed)))
#   		__skb_queue_tail(&frames, skb);
#   	else
#   		mt76_rx_aggr_reorder(skb, &frames);
#
# dev->mmio shares a union with dev->usb and dev->sdio.  On an SDIO device
# mmio.wed.ops is sdio.txrx_worker.state, so frames skipped the reorder buffer
# whenever the SDIO worker was scheduled or running.
#
# Fix 2 (apply-amsdu-fix.sh), in mt76_rx_release_burst(): a beacon or probe
# response that arrives between two subframes of an A-MSDU (SDIO and USB have
# one receive stream) no longer ends the A-MSDU.  Before, the first part was
# handed on alone and the rest was thrown away by the reorder buffer as old.
#
# After the build, check-exports.sh (called by the Makefile) refuses a module
# whose exported symbols or CRCs differ from those of the kernel's mt76.ko.
set -euo pipefail

usage="usage: dkms-pre-build.sh KERNELVER [KERNEL_BUILD_DIR]"
kernelver=${1:?$usage}
kdir=${2:-/lib/modules/$kernelver/build}

src_tree=${MT76_FIX_SRC_TREE:-/usr/src}
state_dir=${MT76_FIX_STATE_DIR:-/var/lib/mt76-reorder-fix-dkms}
mt76=drivers/net/wireless/mediatek/mt76

cd "$(dirname "$0")"

# DKMS sends the output of this script to make.log only; errors also go to the
# terminal when there is one.
console=
if { : >/dev/tty; } 2>/dev/null; then console=/dev/tty; fi

log() { printf 'mt76-reorder-fix: %s\n' "$*"; }
die() {
    local line text
    text="mt76-reorder-fix: ERROR: $1"
    shift
    for line in "$@" "(this kernel keeps the mt76.ko of its linux-image package)"; do
        text+=$'\n'"mt76-reorder-fix:   $line"
    done
    printf '%s\n' "$text" >&2
    if [[ -n $console ]]; then
        { printf '\n%s\n' "$text" >"$console"; } 2>/dev/null || true
    fi
    exit 1
}

# What `make kernelversion` would print for the top-level Makefile $1.
makefile_kernelversion() {
    awk -F '[ \t]*=[ \t]*' '
        $1 == "VERSION"      { v = $2 }
        $1 == "PATCHLEVEL"   { p = $2 }
        $1 == "SUBLEVEL"     { s = $2 }
        $1 == "EXTRAVERSION" { e = $2 }
        $1 == "NAME"         { exit }
        END { print v (p != "" ? "." p (s != "" ? "." s : "") : "") e }
    ' "$1"
}

# --- the kernel being built for ---------------------------------------------
[[ -e $kdir/Makefile ]] || die "no kernel headers for $kernelver in $kdir" "Install linux-headers-$kernelver."
kver=$(env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL \
    make -s --no-print-directory -C "$kdir" kernelversion 2>/dev/null) || kver=
[[ $kver =~ ^([0-9]+\.[0-9]+) ]] ||
    die "cannot tell the kernel version of the headers in $kdir" "\`make -C $kdir kernelversion\` printed: '$kver'"
series=${BASH_REMATCH[1]}
kpkg=$(sed -n 's/^#define LINUX_PACKAGE_ID "[[:space:]]*[^[:space:]]*[[:space:]]\+\(.*\)"$/\1/p' \
    "$kdir/include/generated/package.h" 2>/dev/null) || kpkg=
log "building for kernel $kernelver: Linux $kver${kpkg:+ (Debian package version $kpkg)}"

# --- the kernel source ------------------------------------------------------
tmp=$(mktemp -d ./.fetch.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
saved=$state_dir/$kernelver.tar.xz
work=$tmp/src
mkdir "$work"
origin=
why=

tarball=
for f in "$src_tree/linux-source-$series".tar.*; do
    if [[ -f $f ]]; then tarball=$f; break; fi
done
if [[ -z $tarball ]]; then
    why="$src_tree/linux-source-$series.tar.xz is not installed"
else
    spkg=$(dpkg-query -S "$tarball" 2>/dev/null | head -n 1 | cut -d: -f1) || spkg=
    sver=
    [[ -z $spkg ]] || sver=$(dpkg-query -W -f '${Version}' "$spkg" 2>/dev/null) || sver=
    log "extracting from $tarball${spkg:+ (package $spkg $sver)}"
    mkdir "$tmp/x"
    tar -xf "$tarball" -C "$tmp/x" --no-same-owner --no-same-permissions \
        --wildcards --anchored --no-wildcards-match-slash \
        '*/Makefile' "*/$mt76/Makefile" "*/$mt76/*.[ch]" ||
        die "cannot extract the mt76 sources from $tarball" "tar failed, see its messages above."
    top=$(echo "$tmp"/x/*/)
    top=${top%/}
    src_kver=$(makefile_kernelversion "$top/Makefile")
    if [[ $src_kver == "$kver" ]]; then
        cp "$top/$mt76"/*.[ch] "$work/"
        cp "$top/$mt76/Makefile" "$work/Makefile.kernel"
        printf '%s\n' "$kver" >"$work/KERNELVERSION"
        origin="$tarball${spkg:+ (package $spkg $sver)}"
        [[ -z $kpkg || -z $sver || $kpkg == "$sver" ]] ||
            log "WARNING: same upstream version $kver, but the kernel is Debian $kpkg and the source is Debian $sver"
        # Keep the unmodified files for later rebuilds for this kernel.
        if mkdir -p "$state_dir" 2>/dev/null &&
            tar -cJf "$state_dir/.$kernelver.tmp" -C "$work" . 2>/dev/null &&
            mv -f "$state_dir/.$kernelver.tmp" "$saved"; then
            log "saved a copy of the unmodified sources as $saved"
        else
            rm -f "$state_dir/.$kernelver.tmp"
            log "WARNING: could not save a copy of the sources in $state_dir"
        fi
    else
        why="the installed source is Linux ${src_kver:-?} ($tarball), the kernel is Linux $kver"
    fi
    rm -rf "$tmp/x"
fi

if [[ -z $origin ]]; then
    [[ -f $saved ]] ||
        die "no kernel source for $kernelver: $why" \
            "Install the matching source and build again:" \
            "    apt install linux-source-$series${kpkg:+=$kpkg}" \
            "    dkms autoinstall -k $kernelver"
    log "$why"
    log "using the copy saved by an earlier build instead: $saved"
    tar -xJf "$saved" -C "$work" --no-same-owner || die "cannot unpack $saved"
    [[ $(cat "$work/KERNELVERSION" 2>/dev/null) == "$kver" ]] || die "$saved is not for Linux $kver"
    origin="the saved copy $saved"
fi

# --- the object list of mt76.ko, as the kernel's Makefile has it --------------
sed -e ':a' -e '/\\$/{N;s/\\\n/ /;ba' -e '}' "$work/Makefile.kernel" |
    grep -E '^(mt76-(y|objs|\$\(CONFIG_[A-Za-z0-9_]+\))|CFLAGS_trace\.o)[[:space:]]*[:+]?=' >"$tmp/objs" || true
grep -Eq '^mt76-(y|objs)[[:space:]]*[:+]?=.*[[:space:]]mac80211\.o' "$tmp/objs" ||
    die "cannot find the object list of mt76.ko in $mt76/Makefile of Linux $kver" \
        "The driver was reorganised upstream; this package needs an update."

# --- the fix ------------------------------------------------------------------
grep -q 'define mt76_is_mmio(' "$work/mt76.h" || die "Linux $kver has no mt76_is_mmio() in mt76.h; this package needs an update."
status=$(./apply-reorder-fix.sh "$work/mac80211.c") ||
    die "mt76_rx_poll_complete() of Linux $kver does not look as expected (see the message above)" \
        "This package needs an update for that kernel."
log "fix $status"
grep -q 'mt76_skb_get_hdr(' "$work/mt76.h" && grep -q 'u32 reorder_time;' "$work/mt76.h" ||
    die "mt76.h of Linux $kver lacks mt76_skb_get_hdr() or status->reorder_time; this package needs an update."
status2=$(./apply-amsdu-fix.sh "$work/mac80211.c") ||
    die "mt76_rx_release_burst() of Linux $kver does not look as expected (see the message above)" \
        "This package needs an update for that kernel."
log "fix $status2"

# --- hand over to kbuild ------------------------------------------------------
rm -f ./*.c ./*.h mt76-objs.mk fix-status .sources-*
cp "$work"/*.[ch] .
{
    echo "# Generated by dkms-pre-build.sh for kernel $kernelver (Linux $kver)"
    echo "# source: $origin"
    cat "$tmp/objs"
} >mt76-objs.mk
printf '%s\n' "$status" "$status2" >fix-status

# Forget saved copies of kernels that are gone.
for s in "$state_dir"/*.tar.xz; do
    k=${s##*/}
    k=${k%.tar.xz}
    [[ ! -e $s || -d /lib/modules/$k ]] || rm -f "$s"
done

: >".sources-$kernelver"
log "compiling mt76.ko from $origin"
