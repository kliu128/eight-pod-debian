#!/bin/sh
# Rebuild the Eight Sleep Pod hub DTBs for Debian trixie's 6.12 kernel.
#
#   ./build.sh            -> ../build/dtb/mt8365-eight-pod{,-noemmc}.dtb
#
# Needs a C preprocessor and dtc.  Kernel-side inputs (mt8365.dtsi,
# mt6357.dtsi, include/dt-bindings) come from Debian's linux-source-6.12
# (trixie/main; exact version in ksrc/VERSION), a subset of which lives in
# ksrc/linux-source-6.12.  Point KSRC at a full tree to use another one.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
KSRC=${KSRC:-$here/ksrc/linux-source-6.12}
OUT=${OUT:-$here/../build/dtb}
CPP=${CPP:-cc -E}
DTC=${DTC:-dtc}

[ -f "$KSRC/arch/arm64/boot/dts/mediatek/mt8365.dtsi" ] || {
	echo "build.sh: no mt8365.dtsi under $KSRC" >&2
	exit 1
}

mkdir -p "$OUT"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for board in mt8365-eight-pod mt8365-eight-pod-noemmc; do
	# Same preprocessing the kernel's scripts/Makefile.lib does for dtbs.
	$CPP -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
		-I "$KSRC/include" \
		-I "$KSRC/arch/arm64/boot/dts/mediatek" \
		-o "$tmp/$board.dts.pp" "$here/$board.dts"
	$DTC -I dts -O dtb -b 0 \
		-i "$KSRC/arch/arm64/boot/dts/mediatek" \
		-o "$OUT/$board.dtb" "$tmp/$board.dts.pp"
	echo "built $OUT/$board.dtb ($(wc -c < "$OUT/$board.dtb" | tr -d ' ') bytes)"
done
