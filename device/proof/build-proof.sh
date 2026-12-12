#!/bin/bash
# Mac side: build the proof-boot image, a FIT with the Debian kernel, the board device tree and a
# tiny initramfs (static busybox + ramlog + ./init). Same FIT layout as the installed system's
# images, so the hub's U-Boot is shown to accept it before anything depends on that.
#
#   KERNEL=../../build-full/vmlinuz DTB=../../build/dtb/mt8365-eight-pod.dtb ./build-proof.sh
# Output: ../../build/proof/proof.itb (+ proof.its, initrd, sha256)
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
KERNEL=${KERNEL:-$ROOT/build-full/vmlinuz}
DTB=${DTB:-$ROOT/build/dtb/mt8365-eight-pod.dtb}
NAME=${NAME:-proof}   # output name; variants are for bisecting what the hub's U-Boot accepts
NORD=${NORD:-0}       # 1: leave the ramdisk out of the FIT
OUT=$ROOT/build/$NAME
mkdir -p "$OUT/in"
cp "$KERNEL" "$OUT/in/Image"
cp "$DTB" "$OUT/in/board.dtb"
cp init "$OUT/in/init"
cp "$ROOT/image/src/ramlog.c" "$OUT/in/ramlog.c"
cat > "$OUT/in/proof.its" << 'EOF'
/dts-v1/;
/ {
	description = "Eight Pod Debian proof boot";
	#address-cells = <1>;
	images {
		kernel-1 {
			description = "Linux kernel";
			data = /incbin/("Image.gz");
			type = "kernel";
			arch = "arm64";
			os = "linux";
			compression = "gzip";
			load = <0x64000000>;
			entry = <0x64000000>;
			hash-1 { algo = "sha256"; };
		};
		fdt-1 {
			description = "Flattened Device Tree blob";
			data = /incbin/("board.dtb");
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			load = <0x44000000>;
			hash-1 { algo = "sha256"; };
		};
		ramdisk-1 {
			description = "initramfs";
			data = /incbin/("initrd");
			type = "ramdisk";
			arch = "arm64";
			os = "linux";
			compression = "none";
			hash-1 { algo = "sha256"; };
		};
	};
	configurations {
		default = "conf-1";
		conf-1 {
			description = "1 Linux kernel, FDT blob, ramdisk";
			kernel = "kernel-1";
			fdt = "fdt-1";
			ramdisk = "ramdisk-1";
			hash-1 { algo = "sha256"; };
		};
	};
};
EOF
if [ "$NORD" = 1 ]; then
	sed -i.bak -e '/ramdisk-1 {/,/^\t\t};/d' -e '/ramdisk = "ramdisk-1";/d' "$OUT/in/proof.its" && rm -f "$OUT/in/proof.its.bak"
fi
docker run --rm --platform linux/arm64 -v "$OUT":/o debian:trixie bash -euc '
export DEBIAN_FRONTEND=noninteractive
apt-get -qq update > /dev/null
apt-get -qq install -y --no-install-recommends busybox-static u-boot-tools device-tree-compiler gcc libc6-dev cpio gzip > /dev/null
cd /o/in
rm -rf r && mkdir -p r/bin r/proc r/sys r/dev r/sys/kernel
cp /bin/busybox r/bin/busybox
for a in sh mount cat cut sed grep tr od gzip sleep echo head dmesg; do ln -s busybox r/bin/$a; done
gcc -O2 -static -o r/bin/ramlog ramlog.c && strip r/bin/ramlog
install -m 755 init r/init
(cd r && find . | LC_ALL=C sort | cpio -o -H newc --quiet -R 0:0 | gzip -9 > ../initrd)
gzip -9 -n -c Image > Image.gz
mkimage -f proof.its /o/proof.itb > mkimage.log 2>&1 || { cat mkimage.log; exit 1; }
mkimage -l /o/proof.itb | grep -E "Image|Type|Compression|Load|Entry|Hash|Data Size|Kernel|FDT|Init Ramdisk|Default" | sed "s/^/  /"
'
( cd "$OUT" && shasum -a 256 proof.itb > proof.itb.sha256 && ls -la proof.itb | awk '{printf "proof.itb %.1f MiB\n", $5/1048576}' )
