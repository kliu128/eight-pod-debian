# mt7663s-dkms

Debian's arm64 kernels (trixie 6.12 and later) set `CONFIG_MT7663U=m` and
`CONFIG_MT7921S=m` but not `CONFIG_MT7663S`. So they ship every module the
MT7663 SDIO WiFi driver needs (`mt76`, `mt76-sdio`, `mt76-connac-lib`,
`mt7615-common`, `mt7663-usb-sdio-common`) but not `mt7663s.ko` itself
(SDIO ID 037a:7603). `mt7663s-dkms` builds that one module with DKMS.

    mt7663s-dkms/          package source (dkms.conf, Makefile, Kbuild, dkms-pre-build.sh, debian/)
    build-deb.sh           -> ../build/debs/mt7663s-dkms_1.0_all.deb
    build-module.sh        -> ../build/modules/<kernel release>/mt7663s.ko{,.xz}

## How it works

The package contains no driver source. For every kernel DKMS builds for:

1. `dkms-pre-build.sh` (`PRE_BUILD`) asks the headers for the kernel's upstream
   version (`make -s -C /lib/modules/<release>/build kernelversion`, e.g.
   `6.12.117`) and unpacks from `/usr/src/linux-source-6.12.tar.xz` the
   top-level `Makefile`, `mt76/*.h` and `mt76/mt7615/{Makefile,*.h,*.c}`.
2. It builds the same string from `VERSION`/`PATCHLEVEL`/`SUBLEVEL`/
   `EXTRAVERSION` in the tarball's `Makefile`. The two must be equal. The
   Debian revisions (`LINUX_PACKAGE_ID` in the headers against the
   `linux-source-X.Y` package version) are compared too, but a difference
   there is only logged.
3. The object list is read from that kernel's own `mt7663s-y := sdio.o
   sdio_mcu.o` line. Those sources and the headers go to `mt76/` in the build
   directory, and a copy is saved as `/var/lib/mt7663s-dkms/<release>.tar.xz`.
4. `Kbuild` compiles them against linux-headers with the kernel's own config
   plus `CONFIG_MT7663S=m`. The module is installed in `updates/dkms`.

If the source does not match, the saved copy for that kernel is used (this is
what rebuilds older kernels after `linux-source-6.12` has moved on). If there
is none, the build fails and the reason is printed to the terminal and to
`make.log`.

The match matters because mt7663s shares `struct mt76_dev` and friends with
the kernel's own mt76 modules, and symbol CRCs do not protect against headers
of another version: an out-of-tree module copies its CRCs from
`Module.symvers`.

`AUTOINSTALL=yes`: the kernel hooks of the `dkms` package rebuild the module
when a kernel or its headers are installed. `BUILD_EXCLUSIVE_CONFIG` makes
DKMS skip kernels without `mt76-sdio`, and kernels that have `CONFIG_MT7663S`
themselves.

## Install on the device

    apt install --no-install-recommends ./mt7663s-dkms_1.0_all.deb firmware-mediatek

This pulls `dkms`, `linux-headers-arm64` and `linux-source` (about 150 MB for
the tarball). Without `--no-install-recommends`, `linux-source-6.12` also
brings `build-essential`, `bison`, `flex` and more, none of which is needed.
Keep `linux-image-arm64`, `linux-headers-arm64` and `linux-source` installed
and from the same suite, so that all three move together on a kernel update.
For a backports kernel:

    apt install -t trixie-backports linux-image-arm64 linux-headers-arm64 linux-source

Without DKMS, a prebuilt module can be copied instead. It only fits the exact
kernel release it was built for:

    install -D -m644 mt7663s.ko.xz /lib/modules/<release>/updates/mt7663s.ko.xz && depmod <release>

Firmware (`MODULE_FIRMWARE`): `mediatek/mt7663pr2h.bin`,
`mediatek/mt7663_n9_v3.bin`, `mediatek/mt7663pr2h_rebb.bin`,
`mediatek/mt7663_n9_rebb.bin`, all in `firmware-mediatek` (non-free-firmware).

## Rebuild

    ./build-deb.sh               # the .deb, in a debian:trixie container
    ./build-module.sh            # module for trixie main's linux-image-arm64
    ./build-module.sh security   # the same with trixie-security enabled

`build-module.sh` installs kernel, headers and the .deb in a clean arm64
container and fails unless: `dkms status` says installed; `modinfo` shows the
`sdio:c*v037Ad7603*` alias and a vermagic for that kernel; every module in
`modprobe --show-depends` belongs to the linux-image package; `depmod -e -E
Module.symvers` is silent; and every imported symbol's CRC equals the one in
`Module.symvers`. (`depmod -F /boot/System.map-*` cannot be used: Debian ships
a stub System.map.)

## Tested (2026-12-09, dkms 3.2.2-1~deb13u1)

| suite | linux-image-arm64 | kernel release | result |
| --- | --- | --- | --- |
| trixie main | 6.12.117-1 | 6.12.117+deb13-arm64 | built at package install |
| trixie-security | 6.12.121-1 | 6.12.121+deb13-arm64 | rebuilt by `apt-get dist-upgrade` (kernel postinst hook) |
| trixie-backports | 7.3.4-1~bpo13+1 | 7.3.4+deb13-arm64 | built from `linux-source-7.3` (headers postinst hook) |

Also tested: reinstalling the package with all three kernels present (6.12.117
came from the saved copy), removing a kernel, purging the package.

## Known limits

- Build-tested only. The module has never been loaded: there was no MT7663S
  hardware and no boot of these kernels.
- A kernel update whose `linux-source` did not come along fails: tested with
  `linux-source` held at 6.12.117-1, the postinst of
  `linux-image-6.12.121+deb13-arm64` stops with the mismatch message and apt
  exits with an error. `/vmlinuz` already points at the new kernel then, but
  it has no initrd and later hooks (bootloader) did not run. Installing the
  matching `linux-source-6.12` and `apt-get dist-upgrade` (or
  `dpkg --configure -a`) completed it.
- A kernel installed without its headers gets no module, and DKMS only prints
  that it skipped it. That is the case when only `linux-image-arm64` is taken
  from backports. (Read from the dkms hook; the test run for it was cut short
  by a full disk.)
- The device needs headers, compiler and the source tarball, and each build
  decompresses the whole tarball (4 s on the build host, expect much longer
  on a small SoC).
- 6.12 kernels have `CONFIG_MODVERSIONS=y`, so a module with wrong CRCs is
  refused. The 7.3 backports kernel has it off: there the version check in
  `dkms-pre-build.sh` is the only guard.
- Module signing: `CONFIG_MODULE_SIG=y` without `MODULE_SIG_FORCE`. The module
  is unsigned unless `openssl` is installed, in which case DKMS signs it with
  its own key (`/var/lib/dkms/mok.pub`). Unsigned or unknown-key modules load
  and taint the kernel, except under UEFI Secure Boot (lockdown), where the
  key has to be enrolled as a MOK.
- Deleting `/var/lib/mt7663s-dkms` (done on purge) loses the ability to
  rebuild for kernels older than the installed `linux-source`.
