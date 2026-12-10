# eight-pod-debian

Debian 13 (trixie) with Debian's own 6.12 kernel packages on the Eight Sleep Pod hub
(MediaTek MT8365, 4 GB RAM, eMMC, MT7663 WiFi/Bluetooth on SDIO), set up so that a kernel upgrade
is `apt upgrade`.

Everything here was developed and tested by booting Debian **from RAM**: the stock OS kexecs into
a Debian image held in memory, and a power cycle or reset returns the hub to stock. Nothing in
this repository writes to the hub's flash.

## Status

One full pass ran on a real hub on 2026-12-10 (UTC), without manual fixes:

1. Debian RAM image boots from the stock OS (6.12.117), WiFi and Tailscale up after about 30 s.
2. `apt upgrade` in RAM installs 6.12.121; DKMS rebuilds the WiFi module; the boot menu is updated.
3. kexec into the upgraded kernel, the way U-Boot would boot the menu's default entry.
4. The stock Eight services (frank, Capybara, free-sleep, NATS) run on Debian from the read-only
   stock partitions; both MCUs come up and the free-sleep API answers.
5. Controlled return to the stock OS. The eight eMMC areas that stock does not write itself hash
   the same as before the test.

Not covered, because they need a write to flash or a person at the device:

- booting Debian from U-Boot (cold boot), and anything persistent;
- Bluetooth (the driver loads; nothing was paired);
- heating and cooling (the pod's state was only read, never changed).

Changed after that pass and not yet run on a hub: the `WIFI_PREFER` staging option,
`eight-wifi-cal` and `ramlog` built into the image instead of coming from an overlay, and the
free-sleep origin read from the stock unit. The image still builds and passes its QEMU tests.

## What the board needs beyond plain Debian

| Problem | Fix | Where |
|---|---|---|
| No mainline device tree for the board | Board DTS for 6.12, written against `mt8365.dtsi`; one static DTB for every kernel version | `dts/` |
| Debian builds every mt76 module the MT7663 SDIO WiFi needs except `mt7663s` itself | DKMS package that builds that one module from `linux-source-6.12` for each kernel | `dkms/` |
| A failed DKMS build leaves the new kernel half-configured, and the newest kernel becomes the default even without a WiFi module | Replacement kernel hook (`dkms-eight`) and `eight-menu-guard`, which keeps the default boot entry on a kernel that has the module and an initrd | `image/rootfs-full/` |
| The 6.12 `mtk-sd` driver turns on "single burst" DMA; on this SDIO host the Bluetooth driver's first write then hangs the card, WiFi included | `eight-sdio-fixup` clears bit 16 of `MSDC_PATCH_BIT1` before the two function drivers are loaded. Mainline handles this itself from 6.16 (commit `920e6bfa6a11`); not tried on the hub | `image/rootfs/usr/local/sbin/eight-sdio-fixup` |
| mt76 reads the chip's nearly empty OTP and transmits at 3 dBm | `eight-wifi-cal` puts the calibration file the stock OS ships into the DTB (`mediatek,eeprom-data`); measured 20 dBm afterwards | `image/rootfs-full/usr/local/sbin/eight-wifi-cal` |
| Opening an MCU UART while the MCU is sending can leave the transmitter held by a stray XOFF (3 of 12 opens in one test), and the Eight services then cannot talk to the MCU | `uart-xon --watch` notices the held transmitter and releases it; the cause in the 8250 driver is suspected, not proven | `image/src/uart-xon.c`, `eight-uart-unhold.service` |
| `8250_mtk` numbers the UARTs in probe order, so `ttyS0` is not always the console | Stable `/dev/ttyEight0..2` names, and no `console=ttyS0` on the installed system's command line | `60-eight-uart.rules`, `image/rootfs-full/etc/default/u-boot` |
| Nothing auto-loads CPU frequency scaling | `mediatek-cpufreq` in `modules-load.d` | `image/rootfs/etc/modules-load.d/` |
| kexec does not reset the MT7663, and the next kernel cannot probe it | `eight-handover` detaches the drivers and pulses the chip's reset line before `kexec -e` | `image/rootfs/usr/local/sbin/eight-handover` |

The hub is reachable over WiFi only, so the image also carries a safety net: `eight-wdt-guard`
is the only feeder of the hardware watchdog and resets the SoC (back to stock) when a dead-man
timer runs out, when the network has been unhealthy for too long, or when the return script
hangs. `eight-net-health` tests real traffic to the gateway, not just link state.

## Layout

- `dts/` - board device tree and `build.sh`. `dts/ksrc/` holds the unmodified kernel files the
  build includes (from Debian's `linux-source-6.12`, version in `ksrc/VERSION`).
- `dkms/` - the `mt7663s-dkms` package; see `dkms/README.md`.
- `image/` - builds the Debian root in Docker and tests it in QEMU. `rootfs/` is in every image;
  `rootfs-full/` adds apt, DKMS and the upgrade scripts; `src/` holds the small C helpers.
- `device/` - scripts for the RAM test on a real hub: `go-debian.sh` stages and starts it,
  `hub.sh` is the ssh wrapper, `watch.sh` follows the hub across boots. The `final-*.sh` scripts
  are the checks of the pass described above.
- `device/overlay-emmc/` - RAM-test extras: forces the eMMC read-only and runs the stock Eight
  services from the stock partitions (`eight-stock-mount`, `eight-stock-fw`, `eight-stock-run`).
- `device/overlay-ramlog/` - RAM-test extra: a log in RAM that survives a SoC reset.

## Building

Needs Docker (arm64), `dtc` and a C preprocessor.

```sh
dts/build.sh                       # build/dtb/*.dtb
dkms/build-deb.sh                  # build/debs/mt7663s-dkms_1.0_all.deb
dkms/build-module.sh               # build/modules/<release>/mt7663s.ko (for the lean image)
image/build.sh kexec               # build/kexec-static
image/build.sh test                # lean image in build/, then the QEMU tests
VARIANT=full image/build.sh        # upgrade-drill image in build-full/
image/drill-test.sh a              # the upgrade drill in a chroot; b2 runs it in QEMU
```

The image build puts this machine's public SSH keys (`~/.ssh/*.pub`) into root's
`authorized_keys`.

## Running on a hub

Read `device/go-debian.sh` and `image/rootfs/usr/local/sbin/eight-wdt-guard` first. The test
resets the hub on purpose whenever something looks wrong, and every reset is a cold boot of the
stock OS.

```sh
cp device/local.env.example device/local.env     # hub name, preferred WiFi network
cd device
BUILD=../build-full OVERLAY="overlay-ramlog overlay-emmc" ./go-debian.sh emmc
./watch.sh <boot id> 12
```

WiFi profiles, SSH host keys and Tailscale state are copied from the stock OS into the RAM image
inside the hub. They are not read on the machine that runs these scripts.

## Known gaps

- `eight-stock-run stop` leaves the stock root's `sys/fs/cgroup` mounted, so
  `eight-stock-mount umount` reports a busy mount.
- With the stock firewall rules mirrored (`eight-stock-fw apply`), apt downloads were blocked in
  testing; upgrade before applying them.
- The first start of Capybara after boot can fail once on a held MCU UART; systemd restarts it
  after the watcher has released the port.
- The first Debian boot of a run still transmits at 3 dBm: the calibration is put into the DTB
  that the *next* kernel boots with.
- The SDIO interrupt rate under the Debian driver is high (about 19 k/s). Not investigated.
- `eight-fw-setenv` is a stub that only logs. The U-Boot trial/fallback logic has never written
  a real environment.

## Licenses

- Everything not listed below is MIT (`LICENSE`).
- `dts/mt8365-eight-pod.dts` and `dts/mt8365-eight-pod-noemmc.dts` are GPL-2.0, because they are
  based on the kernel's `mt8365-evk.dts`.
- `dts/ksrc/linux-source-6.12/` holds unmodified Linux kernel files, each under the license its
  SPDX line names. `dts/ksrc/COPYING` has the GPL-2.0 text.
- `dkms/mt7663s-dkms/` is ISC (`debian/copyright`). It contains no driver source; the driver is
  taken from the kernel source package when the module is built.
