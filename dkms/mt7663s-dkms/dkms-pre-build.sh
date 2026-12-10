#!/bin/bash
# SPDX-License-Identifier: ISC
#
# dkms-pre-build.sh KERNELVER [KERNEL_BUILD_DIR]
#
# Puts the mt7663s sources of exactly the kernel being built for next to this
# script, for the Kbuild file to compile:
#
#   mt76/*.h   mt76/mt7615/*.h   mt76/mt7615/{sdio,sdio_mcu}.c   mt7663s-objs.mk
#
# They are taken from /usr/src/linux-source-X.Y.tar.* (package linux-source-X.Y).
#
# The source has to be the one the target kernel was built from: mt7663s
# shares struct mt76_dev, struct mt7615_dev, ... with that kernel's mt76.ko,
# mt76-sdio.ko and mt7615-common.ko, and those are defined in headers private
# to the driver directory.  CONFIG_MODVERSIONS does not catch a mismatch
# there, because the CRCs stored in an out-of-tree module are copied from
# Module.symvers in linux-headers, not computed from the headers the module
# was compiled with.  So the upstream versions are compared, and must be equal:
#
#   kernel:  `make -s -C KERNEL_BUILD_DIR kernelversion`, e.g. 6.12.117
#   source:  VERSION, PATCHLEVEL, SUBLEVEL and EXTRAVERSION from the top-level
#            Makefile inside the tarball, put together the way kernelversion
#            does it
#
# The Debian revisions (6.12.117-1) are compared too where they can be found
# out, but a difference there is only logged.
#
# After a successful extraction the files are saved in /var/lib/mt7663s-dkms,
# one small archive per kernel, because /usr/src/linux-source-X.Y.tar.xz is
# replaced by every kernel update.  A later rebuild for a kernel that is still
# installed (reinstalling this package, `dkms build`) falls back to that copy.
# Without a matching tarball or saved copy the build fails.

set -euo pipefail

usage="usage: dkms-pre-build.sh KERNELVER [KERNEL_BUILD_DIR]"
kernelver=${1:?$usage}
kdir=${2:-/lib/modules/$kernelver/build}

# Where linux-source-X.Y.tar.* is looked for, and where copies are saved.
src_tree=${MT7663S_SRC_TREE:-/usr/src}
state_dir=${MT7663S_STATE_DIR:-/var/lib/mt7663s-dkms}
mt76=drivers/net/wireless/mediatek/mt76

cd "$(dirname "$0")"

log() { printf 'mt7663s-dkms: %s\n' "$*"; }

# DKMS sends the output of this script to make.log and prints only "Consult
# make.log" itself.  Look for the nearest ancestor process whose stderr is
# something else (the terminal, apt's log) to repeat errors there.  Best effort.
console=
pid=$PPID
while [[ $pid =~ ^[0-9]+$ ]] && ((pid > 1)); do
    if [[ -e /proc/$pid/fd/2 && ! /proc/$pid/fd/2 -ef /dev/stderr ]]; then
        console=/proc/$pid/fd/2
        break
    fi
    pid=$(sed -n 's/^PPid:[[:space:]]*//p' "/proc/$pid/status" 2>/dev/null) || break
done

die() {
    local line text
    text="mt7663s-dkms: ERROR: $1"
    shift
    for line in "$@"; do
        text+=$'\n'"mt7663s-dkms:   $line"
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

[[ -e $kdir/Makefile ]] ||
    die "no kernel headers for $kernelver in $kdir" \
        "Install linux-headers-$kernelver."

kver=$(env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL \
    make -s --no-print-directory -C "$kdir" kernelversion 2>/dev/null) || kver=
[[ $kver =~ ^([0-9]+\.[0-9]+) ]] ||
    die "cannot tell the kernel version of the headers in $kdir" \
        "\`make -C $kdir kernelversion\` printed: '$kver'"
series=${BASH_REMATCH[1]}

# Debian's headers also record the version of the package they come from:
#   #define LINUX_PACKAGE_ID " Debian 6.12.117-1"
kpkg=$(sed -n 's/^#define LINUX_PACKAGE_ID "[[:space:]]*[^[:space:]]*[[:space:]]\+\(.*\)"$/\1/p' \
    "$kdir/include/generated/package.h" 2>/dev/null) || kpkg=

kernel_desc="Linux $kver${kpkg:+ (Debian package version $kpkg)}"
fix=(
    "mt7663s has to be compiled from the source of exactly the kernel it is"
    "loaded into.  Install the matching source package and build again:"
    "    apt install linux-source-$series${kpkg:+=$kpkg}"
    "    dkms autoinstall -k $kernelver"
    "(or \`dpkg --configure -a\`, if this stopped a kernel installation)"
)

log "building for kernel $kernelver: $kernel_desc"

# --- the kernel source ------------------------------------------------------

tmp=$(mktemp -d ./.fetch.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

tarball=
for f in "$src_tree/linux-source-$series".tar.*; do
    if [[ -f $f ]]; then
        tarball=$f
        break
    fi
done
saved=$state_dir/$kernelver.tar.xz

origin=
from=
problem=()
if [[ -z $tarball ]]; then
    problem=("no kernel source for $kernelver"
        "kernel being built for: $kernel_desc"
        "kernel source: $src_tree/linux-source-$series.tar.xz is not installed")
else
    spkg=$(dpkg-query -S "$tarball" 2>/dev/null | head -n 1 | cut -d: -f1) || spkg=
    sver=
    [[ -z $spkg ]] || sver=$(dpkg-query -W -f '${Version}' "$spkg" 2>/dev/null) || sver=
    source_desc="$tarball${spkg:+ (package $spkg $sver)}"

    log "extracting from $source_desc"
    tar -xf "$tarball" -C "$tmp" --no-same-owner --no-same-permissions \
        --wildcards --anchored --no-wildcards-match-slash \
        '*/Makefile' \
        "*/$mt76/*.h" \
        "*/$mt76/mt7615/Makefile" \
        "*/$mt76/mt7615/*.[ch]" ||
        die "cannot extract the mt7663s sources from $tarball" \
            "tar failed, see its messages above (in make.log when run by DKMS)."

    top=$(echo "$tmp"/*/)
    top=${top%/}
    src_kver=$(makefile_kernelversion "$top/Makefile")
    if [[ $src_kver == "$kver" ]]; then
        origin=$source_desc
        if [[ -n $kpkg && -n $sver && $kpkg != "$sver" ]]; then
            log "WARNING: same upstream version $kver, but the kernel is Debian" \
                "$kpkg and the source is Debian $sver; building anyway"
        fi
    else
        problem=("installed kernel source does not match kernel $kernelver"
            "kernel being built for: $kernel_desc"
            "kernel source: Linux ${src_kver:-?} in $source_desc")
        rm -rf "$top"
    fi
fi

if [[ -n $origin ]]; then
    src=$top/$mt76

    # The kernel's own object list: "mt7663s-y := sdio.o sdio_mcu.o"
    objs=$(sed -e ':a' -e '/\\$/{N;s/\\\n/ /;ba' -e '}' "$src/mt7615/Makefile" |
        sed -n 's/^mt7663s-\(y\|objs\)[[:space:]]*[:+]\?=//p' | xargs)
    [[ -n $objs ]] ||
        die "Linux $kver has no mt7663s in $mt76/mt7615/Makefile" \
            "The driver was moved or removed upstream; this package needs an update."

    rm -rf mt76
    mkdir -p mt76/mt7615
    cp "$src"/*.h mt76/
    cp "$src"/mt7615/*.h mt76/mt7615/
    for o in $objs; do
        [[ $o =~ ^[A-Za-z0-9_-]+\.o$ && -f $src/mt7615/${o%.o}.c ]] ||
            die "unexpected object '$o' in the mt7663s-y list of Linux $kver" \
                "This package needs an update for that kernel."
        cp "$src/mt7615/${o%.o}.c" mt76/mt7615/
    done

    cat >mt7663s-objs.mk <<EOF
# Generated by dkms-pre-build.sh for kernel $kernelver
# kernel: $kernel_desc
# source: $origin
MT7663S_KERNELVERSION := $kver
MT7663S_OBJS := $objs
EOF

    # Keep a copy for later rebuilds for this kernel.
    if mkdir -p "$state_dir" 2>/dev/null &&
        tar -cJf "$state_dir/.$kernelver.tmp" mt76 mt7663s-objs.mk 2>/dev/null &&
        mv -f "$state_dir/.$kernelver.tmp" "$saved"; then
        log "saved a copy of the extracted sources as $saved"
    else
        rm -f "$state_dir/.$kernelver.tmp"
        log "WARNING: could not save a copy of the sources in $state_dir"
    fi
elif [[ -f $saved ]]; then
    log "${problem[0]}"
    log "using the copy saved by an earlier build instead: $saved"
    from="the saved copy of "
    rm -rf mt76 mt7663s-objs.mk
    tar -xJf "$saved" --no-same-owner mt76 mt7663s-objs.mk ||
        die "cannot unpack $saved" "${problem[@]:1}" "${fix[@]}"
    grep -qxF "MT7663S_KERNELVERSION := $kver" mt7663s-objs.mk ||
        die "$saved is not for Linux $kver" "${problem[@]:1}" "${fix[@]}"
else
    die "${problem[@]}" "${fix[@]}"
fi

# Forget saved copies of kernels that are gone.
for f in "$state_dir"/*.tar.xz; do
    k=${f##*/}
    k=${k%.tar.xz}
    [[ ! -e $f || -d /lib/modules/$k ]] || rm -f "$f"
done

rm -f .sources-*
: >".sources-$kernelver"
log "compiling $(sed -n 's/^MT7663S_OBJS := //p' mt7663s-objs.mk)" \
    "from $from$(sed -n 's/^# source: //p' mt7663s-objs.mk)"
