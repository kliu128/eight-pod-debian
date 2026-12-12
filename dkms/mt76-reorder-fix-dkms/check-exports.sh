#!/bin/sh
# SPDX-License-Identifier: ISC
#
# check-exports.sh KERNEL_BUILD_DIR
#
# Run in the build directory after kbuild. Fails unless the rebuilt mt76.ko
# exports exactly the symbols, with exactly the CRCs, that the mt76.ko of the
# kernel does according to Module.symvers of its headers. The kernel's other
# mt76 modules were linked against those, and the CRCs cover the types the
# functions use (struct mt76_dev and friends): a rebuilt module that passes is
# one they will load with and that agrees with them about those types.
set -eu
kdir=${1:?usage: check-exports.sh KERNEL_BUILD_DIR}
[ -s Module.symvers ] || { echo "mt76-reorder-fix: ERROR: kbuild left no Module.symvers in $(pwd)" >&2; exit 1; }
[ -s "$kdir/Module.symvers" ] || { echo "mt76-reorder-fix: ERROR: no $kdir/Module.symvers" >&2; exit 1; }
awk -F '\t' '
    NR == FNR { if ($3 ~ /(^|\/)drivers\/net\/wireless\/mediatek\/mt76\/mt76$/) { crc[$2] = $1; want++ } next }
    {
        have++
        if (!($2 in crc)) { print "mt76-reorder-fix:   " $2 " is not exported by the mt76.ko of the kernel" > "/dev/stderr"; bad++ }
        else if (crc[$2] != $1) { print "mt76-reorder-fix:   " $2 ": CRC " $1 ", the kernel has " crc[$2] > "/dev/stderr"; bad++ }
        seen[$2] = 1
    }
    END {
        for (s in crc) if (!(s in seen)) { print "mt76-reorder-fix:   " s " is missing from the rebuilt module" > "/dev/stderr"; bad++ }
        if (!want) { print "mt76-reorder-fix: ERROR: Module.symvers of the kernel lists no exports of mt76" > "/dev/stderr"; exit 1 }
        if (bad) { print "mt76-reorder-fix: ERROR: the rebuilt mt76.ko does not match the kernel in " bad " exported symbol(s); it is not installed" > "/dev/stderr"; exit 1 }
        print "mt76-reorder-fix: exports checked: " have " symbols with the CRCs of the kernel"
    }
' "$kdir/Module.symvers" Module.symvers
