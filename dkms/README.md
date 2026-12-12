# DKMS packages for the MT7663 SDIO WiFi

Two packages, both of which build from the `linux-source-X.Y` package that matches each kernel and
contain no driver source themselves:

- `mt7663s-dkms` builds the one mt76 module Debian does not ship.
- `mt76-reorder-fix-dkms` rebuilds the core module `mt76.ko` with fixes for two receive bugs that
  show on SDIO devices ([below](#mt76-reorder-fix-dkms)).

## mt7663s-dkms

Debian's arm64 kernels (trixie 6.12 and later) set `CONFIG_MT7663U=m` and
`CONFIG_MT7921S=m` but not `CONFIG_MT7663S`. So they ship every module the
MT7663 SDIO WiFi driver needs (`mt76`, `mt76-sdio`, `mt76-connac-lib`,
`mt7615-common`, `mt7663-usb-sdio-common`) but not `mt7663s.ko` itself
(SDIO ID 037a:7603). `mt7663s-dkms` builds that one module with DKMS.

    mt7663s-dkms/          package source (dkms.conf, Makefile, Kbuild, dkms-pre-build.sh, debian/)
    build-deb.sh           -> ../build/debs/mt7663s-dkms_1.0_all.deb (and the other package)
    build-module.sh        -> ../build/modules/<kernel release>/mt7663s.ko{,.xz}

### How it works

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

### Install on the device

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

### Rebuild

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

### Tested (2026-12-09, dkms 3.2.2-1~deb13u1)

| suite | linux-image-arm64 | kernel release | result |
| --- | --- | --- | --- |
| trixie main | 6.12.117-1 | 6.12.117+deb13-arm64 | built at package install |
| trixie-security | 6.12.121-1 | 6.12.121+deb13-arm64 | rebuilt by `apt-get dist-upgrade` (kernel postinst hook) |
| trixie-backports | 7.3.4-1~bpo13+1 | 7.3.4+deb13-arm64 | built from `linux-source-7.3` (headers postinst hook) |

Also tested: reinstalling the package with all three kernels present (6.12.117
came from the saved copy), removing a kernel, purging the package.

### Known limits

- The container tests only build. The 6.12.117 and 6.12.121 modules have run on the hub; the
  7.3 one has never been loaded.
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

## mt76-reorder-fix-dkms

    mt76-reorder-fix-dkms/   package source (dkms.conf, Makefile, Kbuild, dkms-pre-build.sh,
                             apply-reorder-fix.sh, apply-amsdu-fix.sh, check-exports.sh, debian/)
    check-mt76-ko.py         compares a rebuilt mt76.ko with the one of the linux-image package
    test-amsdu-logic.sh      runs the A-MSDU collection of a mac80211.c on scripted frame sequences
    amsdu-harness.c          the sequences and the stubs for that test
    test-reorder-fix.sh      builds and checks the package in a clean container

On the hub, WiFi receive collapsed under load: a download started at 15-30 MB/s and fell to about
0.5 MB/s within seconds, while sending stayed at 7-8 MB/s. Two bugs in `mt76/mac80211.c` caused
it. Both are in 6.12.121 and in mainline (December 2026).

| mt76.ko on the hub (6.12.121, MT7663 on SDIO) | download from Debian's mirror | 60 MB from the LAN |
| --- | --- | --- |
| Debian's | 15-30 MB/s for seconds, then about 0.5 MB/s | 6 MB/s for 3 s, then about 1 MB/s |
| fix 1 only | 2.7 MB/s average over 24 s, falling to 0.5-1 MB/s | 4.3-8 MB/s sustained |
| fix 1 and fix 2 | 22.8 MB/s average over 30 s, every 2 s sample above 20 MB/s | not measured |

### Bug 1: frames bypass the reorder buffer

`mt76_rx_poll_complete()` decides for every received frame whether it goes through the driver's
reorder buffer:

    if (mtk_wed_device_active(&dev->mmio.wed))
            __skb_queue_tail(&frames, skb);
    else
            mt76_rx_aggr_reorder(skb, &frames);

`dev->mmio` is one member of a union with `dev->usb` and `dev->sdio`. On kernels built with
`CONFIG_NET_MEDIATEK_SOC_WED` (Debian's arm64 kernels are) the test is `!!wed->ops`, and on an SDIO
device that word is `dev->sdio.txrx_worker.state`: frames skip the reorder buffer whenever the SDIO
worker is scheduled or running. mt76 tells mac80211 that it reorders itself, so nothing else does.
On the hub 463 of 4283 frames went through `mt76_rx_aggr_reorder()` during a download. On kernels
without that option the test is constant false.

The fix tests the bus first, as the other user of `dev->mmio.wed` in that file already does:

    if ((mt76_is_mmio(dev) && mtk_wed_device_active(&dev->mmio.wed)))

### Bug 2: a beacon between two subframes splits an A-MSDU

The chip splits an A-MSDU into its subframes, and `mt76_rx_release_burst()` puts them together
again (same sequence number, flags for the first and the last one) before the reorder buffer sees
them. It takes any frame that is not a subframe as the end of the A-MSDU. The state is per receive
queue. An SDIO device has one queue for everything the chip passes on (`MT_RXQ_MAIN`), and there
beacons arrive between two subframes: 24 times in 8 s of a download on the hub, on a channel with
about 140 beacons a second. The first part of the A-MSDU is then handed on alone, and the rest
comes as a second frame with the same sequence number, which the reorder buffer frees as old. In
the same 8 s that happened 24 times, each time to the last subframe, and each one is a TCP
segment to retransmit. A few losses a second are enough to hold a connection with 25 ms round trip
near 1 MB/s; a LAN transfer hardly notices, which is why fix 1 alone looked better there.

The fix puts a test in front of the existing one:

    if (phy->rx_amsdu[q].head &&
        mt76_rx_amsdu_bystander(phy->rx_amsdu[q].head, skb)) {
            struct sk_buff *head = phy->rx_amsdu[q].head;
            struct sk_buff **tail = phy->rx_amsdu[q].tail;

            phy->rx_amsdu[q].head = skb;
            mt76_rx_release_amsdu(phy, q);
            phy->rx_amsdu[q].head = head;
            phy->rx_amsdu[q].tail = tail;
            return;
    }

A bystander is a beacon or a probe response (not a subframe, not aggregated, 802.11 header): it is
handed on the way every finished frame is, and the A-MSDU that is being collected stays as it was.
Every other frame ends the A-MSDU as before: a frame of the same flow, a BlockAckReq (it moves the
reorder window), a deauthentication. So does the fifth bystander of one A-MSDU, so that one whose
last subframe got lost is not kept for long; they are counted in `reorder_time` of the first
subframe, which nothing reads before the reorder buffer sets it.

With both fixes loaded, 4 s of a download on the hub had 33231 A-MSDUs, 4 beacons between two
subframes, and no frame freed in the reorder buffer.

Not tested: USB devices, which share the single queue, and MMIO devices, which have a second
receive queue (`MT_RXQ_MCU`) with its own state. Neither bug has been reported upstream.

### How it works

As `mt7663s-dkms`: `dkms-pre-build.sh` takes the top level of `drivers/net/wireless/mediatek/mt76`
from the `linux-source-X.Y` tarball of the same upstream version as the kernel (or from the copy it
saved for that kernel in `/var/lib/mt76-reorder-fix-dkms`), takes the object list of `mt76.ko` from
the kernel's own Makefile, and edits `mac80211.c` with `apply-reorder-fix.sh` (that one expression
in `mt76_rx_poll_complete()`) and `apply-amsdu-fix.sh` (a helper and the test above in
`mt76_rx_release_burst()`). Each script leaves the file alone if its fix is there already, and
fails the build if the function does not look the way it expects; it only ever adds or replaces
the lines named here. `check-exports.sh` then fails the build unless the module exports exactly
the symbols of the kernel's `Module.symvers` with the same CRCs. The result goes to
`updates/dkms/mt76.ko`, which depmod prefers. DKMS moves the module of the linux-image package to
`/var/lib/dkms/mt76-reorder-fix/original_module/<release>/<arch>/` meanwhile and puts it back when
the rebuilt one is uninstalled.

Kernels are skipped, not failed (dkms exit status 77), when they lack
`CONFIG_NET_MEDIATEK_SOC_WED`, when neither a saved copy nor a matching `linux-source` exists for
them (an older kernel that is still installed when the package is added), and when
`/var/lib/mt76-reorder-fix-dkms/disabled-<release>` exists. A build that fails leaves the kernel
with Debian's module, which works, slowly.

### Tests

`test-amsdu-logic.sh MAC80211_C` cuts the three functions of the A-MSDU collection out of the given
file, compiles them with stubs and feeds them 20 frame sequences: plain frames, A-MSDUs of two and
four, one to five beacons or a probe response between subframes, frames that must still end the
A-MSDU (other flow, BlockAckReq, deauthentication, group-addressed data), lost first and last
subframes. The patched 6.12.57 and 6.12.121 files pass; the unmodified one fails the 8 sequences
with a beacon or probe response between subframes.

`check-mt76-ko.py NEW.ko ORIGINAL.ko` fails unless the two have the same vermagic and dependencies,
export and import the same symbols with the same CRCs, and consist of the same functions with the
same sizes except `mt76_rx_poll_complete` and `mt76_rx` (the compiler puts the A-MSDU collection
into `mt76_rx`). A function that differs only in alignment padding is reported and accepted. The
other mt76 modules of the linux-image package are linked against those exports.

`test-reorder-fix.sh [security|backports]` installs kernel, headers and both packages in a clean
arm64 container and runs both checks on what DKMS built, the export check against changed CRCs,
every branch of the trial boot below, the skip for kernels without a source, and the rebuild from
the saved copy. Last run: trixie-security, 6.12.121+deb13-arm64, pass.

### Trial boot

`mt76.ko` is the core of the WiFi driver on a device that is reachable over WiFi only, so the image
makes the first boot with a rebuilt module a trial (`eight-mt76-trial`, in `image/rootfs-full`):
before the drivers are loaded it notes that the trial has begun, and once the boot counts as good
(`eight-boot-health`) with the rebuilt module loaded it marks the module proven for that kernel. If
the next boot still finds the note, it removes the rebuilt module (`dkms unbuild`), disables it for
that kernel, and loads Debian's. The proven mark carries the checksum of the module file: another
build of it (a newer version of this package) is on trial again. `eight-mt76-trial retry` tries
again; `status` shows the state.

### Install on a running system

    apt install --no-install-recommends ./mt76-reorder-fix-dkms_1.1_all.deb

It takes effect when the drivers are next loaded, in practice at the next boot.

### On the hub (2026-12-12)

- 1.0 (fix 1 only) and then 1.1 (both fixes) were installed on the running system and each loaded
  at a reboot; both boots counted as good and marked the module proven. The pod's services and
  both MCUs came up as before (`verify-pod.sh passive`: 47 pass, 0 fail).
- The older kernel that is kept as the second boot entry (6.12.117) was skipped: its
  `linux-source` was gone before the package was first installed. It runs Debian's module.
