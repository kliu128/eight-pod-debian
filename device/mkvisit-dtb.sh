#!/bin/bash
# Mac side. Builds ../build/visit.dtb = the hub's own boot device tree (../build/stock-fdt.dtb, read
# from /sys/firmware/fdt) plus "no-map" reserved-memory regions. A stock kernel started with this
# tree leaves those RAM regions alone and lets root read/write them through /dev/mem: a place for
# logs that survives a SoC reset without touching flash.
set -euo pipefail
cd "$(dirname "$0")/../build"
REGIONS=${REGIONS:-"0x58000000 0x70000000 0x90000000 0xb0000000 0xd0000000 0xe8000000 0x110000000 0x130000000"}
SIZE=${SIZE:-0x200000}
{
	echo; echo "/ { reserved-memory {"
	for a in $REGIONS; do printf '\t\teightram@%x { no-map; reg = <0x%x 0x%x 0x0 %s>; };\n' "$a" $((a >> 32)) $((a & 0xffffffff)) "$SIZE"; done
	echo "}; };"
} > visit-extra.dtsi
docker run --rm -v "$PWD":/w eightpod-builder:latest sh -c 'cd /w && dtc -q -I dtb -O dts -o /tmp/v.dts stock-fdt.dtb && cat visit-extra.dtsi >> /tmp/v.dts && dtc -q -I dts -O dtb -o visit.dtb /tmp/v.dts && fdtget -l visit.dtb /reserved-memory | tr "\n" " "; echo; fdtget -ts visit.dtb /chosen bootargs; ls -la stock-fdt.dtb visit.dtb | awk "{print \$5, \$9}"'
