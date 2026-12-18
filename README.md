# eight-pod-debian

Debian 13 (trixie) with Debian's own 6.12 kernel packages on the Eight Sleep Pod hub
(MediaTek MT8365, 4 GB RAM, eMMC, MT7663 WiFi/Bluetooth on SDIO), set up so that a kernel upgrade
is `apt upgrade`.

It installs next to the stock OS, not over it: the hub's eMMC has two boot slots, stock stays in
slot a and Debian goes into slot b. The vendor U-Boot counts every boot of slot b and returns to
slot a by itself after three boots that Debian did not mark healthy.

## Status

Installed and running on one real hub since 2026-12-12 (UTC):

1. Slot b's old contents, the U-Boot environment and the areas nothing here writes were imaged to
   the hub's own data partition and read back (`device/backup-stock.sh`).
2. `eight-install`, run from the Debian RAM image, wrote slot b: Debian 13 with kernel 6.12.117
   on `rootfs_b`, one FIT image and the boot menu on `boot_b`. Slot a, recovery, the boot
   loaders and the firmware partition hash the same as before.
3. The Eight software (frank, Capybara, NATS) and free-sleep are copied onto the Debian root and
   run there on Debian's libraries. Nothing is mounted from the stock root.
4. Debian boots from U-Boot: reachable about 30 s after the kernel starts, marked healthy after
   about 150 s.
5. `device/verify-pod.sh` on Debian booted that way: every sensor stream fresh, both MCUs in
   firmware state (49 checks, 0 failed); heating, cooling, pump and LED respond on both sides
   like they do on stock (92 checks, 0 failed; the pod's state is restored afterwards).
   The alarm motors start and stop on both sides (`--vibrate`; the sensor MCU reports each run).
6. Reboots: a normal reboot, a hard reset without shutdown and a hardware-watchdog reset all
   came back on Debian. `to-stock.sh` and `to-debian.sh` switch between the two systems. A
   test kernel in slot b that never marked itself healthy ended on stock by itself.
   free-sleep's own daily reboot job has since restarted the hub with nobody watching; it came
   back healthy.
7. `apt upgrade` on the installed hub: kernel 6.12.117 to 6.12.121 with 26 other packages.
   DKMS rebuilt the WiFi module, `eight-boot-sync` wrote the new FIT image and the menu (new
   kernel, old kernel, stock), and the hub rebooted into the new kernel through U-Boot and
   was marked healthy. Both sides were heating at the time and carried on across the reboot.
   A second one (6.12.121 to 6.12.122) was the first with `mt76-reorder-fix-dkms` installed:
   the kernel hook built both modules, `eight-boot-sync` dropped the oldest FIT image to make
   room, and the hub came back on the new kernel with the rebuilt `mt76.ko` (a 154 MB
   download at 20 MB/s).
8. WiFi receive: a download to the hub used to fall from 15-30 MB/s to about 0.5 MB/s within
   seconds. Two bugs in the kernel's `mt76` driver caused it; with a DKMS package that rebuilds
   `mt76.ko` with both fixed, the same download holds 22.8 MB/s over 30 s. See the table below
   and `dkms/README.md`.
9. Automatic updates: `unattended-upgrades` installs Debian's security and stable updates once
   a day. The kernel, the firmware and the tools that build the initrd and the boot image are
   held back for an `apt upgrade` by hand; nothing reboots the hub, and only kernels that can
   no longer be booted are removed.
   On the hub both timer-started services have run through systemd, with nothing waiting to
   upgrade. `image/auto-upgrades-test.sh` shows in a container that waiting updates go in
   while a waiting kernel update is left alone. See "Updates" below.
10. Alarms: a scheduled free-sleep alarm ran on the installed hub, and the bed's own piezo
    sensor shows it: pulses around 120 Hz at the times the sensor MCU logs, growing with the
    drive level and gone when the alarm ends. (The hub keeps the last 24 hours of raw sensor
    data in its NATS JetStream stream `raw`.) An alarm on the other side, where nobody lay,
    shows the same pulses more weakly.

The fifth boot of the installed system numbered the serial ports differently, and frank, which
opens them by name, wrote the sensor MCU's firmware image to the "frozen" MCU (pumps and TECs).
That MCU refused the image and stayed in its boot loader until the next correctly numbered boot
flashed it again. frank is now started through `eight-uart-pin`, which gives it the ports by
hardware address; see the table below. Two later boots numbered the ports differently again
(another order), and frank reached both MCUs on the right ports.

On its first day on Debian free-sleep's daily sleep-analysis and sensor-calibration jobs failed:
free-sleep starts the venv's Python itself, and its unit did not carry the library path that
interpreter needs (the stream's unit did). `free-sleep.service` sets it now,
`eight-stack-copy --check` starts the interpreter with nothing but that unit's environment, and
`verify-pod.sh passive` reports a job that failed since free-sleep started. Run on the hub the
way free-sleep starts it, the analysis then read the night's data from JetStream and wrote the
sleep record and its movement rows.

Not covered:

- a power cycle (every restart so far was a reset; nobody was at the device);
- Bluetooth (the driver loads; nothing was paired);
- priming under Debian (the test has an option for it; not run);
- `restore-stock.sh --yes` (writing the backup images back) - its plan and verify modes ran.

## What the board needs beyond plain Debian

| Problem | Fix | Where |
|---|---|---|
| No mainline device tree for the board | Board DTS for 6.12, written against `mt8365.dtsi`; one static DTB for every kernel version | `dts/` |
| Debian builds every mt76 module the MT7663 SDIO WiFi needs except `mt7663s` itself | DKMS package that builds that one module from `linux-source-6.12` for each kernel | `dkms/` |
| A failed DKMS build leaves the new kernel half-configured, and the newest kernel becomes the default even without a WiFi module | Replacement kernel hook (`dkms-eight`) and `eight-menu-guard`, which keeps the default boot entry on a kernel that has the module and an initrd | `image/rootfs-full/` |
| The 6.12 `mtk-sd` driver turns on "single burst" DMA; on this SDIO host the Bluetooth driver's first write then hangs the card, WiFi included | `eight-sdio-fixup` clears bit 16 of `MSDC_PATCH_BIT1` before the two function drivers are loaded. Mainline handles this itself from 6.16 (commit `920e6bfa6a11`); not tried on the hub | `image/rootfs/usr/local/sbin/eight-sdio-fixup` |
| On an SDIO chip `mt76` lets most received frames bypass its reorder buffer (a test meant for MMIO devices reads the SDIO worker's state), and a beacon that arrives between two subframes of an A-MSDU makes it throw the rest of the A-MSDU away; downloads fall to about 0.5 MB/s | DKMS package `mt76-reorder-fix-dkms` rebuilds `mt76.ko` with both fixed, and `eight-mt76-trial` makes the first boot with a rebuilt module a trial that falls back to Debian's module | `dkms/`, `image/rootfs-full/usr/local/sbin/eight-mt76-trial` |
| mt76 reads the chip's nearly empty OTP and transmits at 3 dBm | `eight-wifi-cal` puts the calibration file the stock OS ships into the DTB (`mediatek,eeprom-data`); measured 20 dBm afterwards | `image/rootfs-full/usr/local/sbin/eight-wifi-cal` |
| Opening an MCU UART while the MCU is sending can leave the transmitter held by a stray XOFF (3 of 12 opens in one test), and the Eight services then cannot talk to the MCU | `uart-xon --watch` notices the held transmitter and releases it; the cause in the 8250 driver is suspected, not proven | `image/src/uart-xon.c`, `eight-uart-unhold.service` |
| `8250_mtk` numbers the UARTs in probe order, so `ttyS0` is not always the console | Stable `/dev/ttyEight0..2` names, and no `console=ttyS0` on the installed system's command line | `60-eight-uart.rules`, `image/rootfs-full/etc/default/u-boot` |
| frank opens the MCU links as `/dev/ttyS1` and `/dev/ttyS2`; with the numbering above not stable it can end up on the wrong MCU and overwrite its firmware | `eight-uart-pin` starts frank in a mount namespace where those names are the ports at 11003000 and 11004000, checks that, and does not start frank otherwise. The boot-health rule requires frank to be running | `install/stack/eight-uart-pin`, `image/container/test-uart-pin.sh` |
| Nothing auto-loads CPU frequency scaling | `mediatek-cpufreq` in `modules-load.d` | `image/rootfs/etc/modules-load.d/` |
| kexec does not reset the MT7663, and the next kernel cannot probe it | `eight-handover` detaches the drivers and pulses the chip's reset line before `kexec -e` | `image/rootfs/usr/local/sbin/eight-handover` |
| The vendor U-Boot keeps at most eight memory reservations while it starts a kernel; a device tree with many `/reserved-memory` nodes makes it reset in `bootm` | The board tree reserves one RAM-log region (three nodes with the two firmware ones); `eight-boot-sync` refuses a tree with more | `dts/`, `eight-boot-sync` |
| U-Boot reads only FAT, boots a FIT image, limits the kernel arguments to 255 characters and drops the initrd when a menu entry names a device tree | `eight-boot-sync` builds one FIT (kernel, initrd, board DTB, sha256) per kernel on `boot_b` and writes a menu of `kernel` + `append` lines only, from the kernel and initramfs hooks | `image/rootfs-full/usr/local/sbin/eight-boot-sync` |
| A menu whose default entry cannot be loaded would leave U-Boot at its prompt | The menu's last entry is a copy of the stock kernel with the stock root: U-Boot goes on to it | `install/eight-install`, `eight-boot-sync` |
| The Eight binaries are built for the vendor's Yocto root | `eight-stack-copy` copies them with the few libraries Debian lacks (ICU 70, libnats, Python 3.10 for free-sleep's venv) and installs units, the stock packet filter and the vendor-cloud host block | `install/stack/` |

The hub is reachable over WiFi only, so the system carries a safety net. `eight-wdt-guard` is
the only feeder of the hardware watchdog. `eight-net-health` tests real traffic to the gateway,
not just link state.

- RAM image: a dead-man timer, an unhealthy network or a hung return script resets the SoC, and
  a reset boots stock.
- Installed system: a reset boots Debian again, so the rules differ (`eight-boot-health`,
  `/etc/default/eight-boot`). A boot counts as good once the network has held for 120 s and the
  pod software is up; only then is U-Boot's retry counter put back to 3. A boot that never gets
  a network reboots after 10 minutes. A later outage restarts the WiFi services, re-probes the
  card, and reboots after 30 minutes, at most once in 6 hours.
- U-Boot leaves its own 16 s watchdog running when it starts a kernel, so a kernel that hangs
  early is reset and counted.

## Layout

- `dts/` - board device tree and `build.sh`. `dts/ksrc/` holds the unmodified kernel files the
  build includes (from Debian's `linux-source-6.12`, version in `ksrc/VERSION`).
- `dkms/` - the `mt7663s-dkms` and `mt76-reorder-fix-dkms` packages and their tests; see
  `dkms/README.md`.
- `image/` - builds the Debian root in Docker and tests it in QEMU. `rootfs/` is in every image;
  `rootfs-full/` adds apt, DKMS and the upgrade scripts; `src/` holds the small C helpers.
- `install/` - `eight-install` (runs in the RAM image, writes slot b), `fit-extract.py`, and
  `stack/`: the copy of the Eight and free-sleep software onto the Debian root.
- `device/` - scripts run from another machine against the hub. `hub.sh` is the ssh wrapper.
  - RAM boot: `go-debian.sh`, `watch.sh`, `ramfetch.sh` (reads the RAM log after a reset).
  - Install: `backup-stock.sh`, `rehearse-installed.sh`, `slot-status.sh`, `to-debian.sh`,
    `to-stock.sh`, `restore-stock.sh`.
  - `update-status.sh`: the last automatic update runs, what is waiting, the next run.
  - `free-sleep-alarm-both-sides.sh`: optional change to free-sleep for a bed one person
    sleeps in: a side in away mode follows the other side's alarm (`status`, `apply`,
    `revert`, `test --yes`).
  - `verify-pod.sh`: checks services, MCUs and sensor streams (`passive`), and drives heating,
    cooling and the LED on each side and restores the state (`active --yes`). Works on both
    systems.
  - `proof/`: a minimal FIT image that only logs to RAM, used to find out what the vendor
    U-Boot accepts before anything real was installed.
- `device/overlay-emmc/` - RAM-test extras from before the installer existed: runs the stock
  Eight services from the read-only stock partitions.
- `device/overlay-ramlog/` - RAM-test extra: a log in RAM that survives a SoC reset.

## Building

Needs Docker (arm64), `dtc` and a C preprocessor.

```sh
dts/build.sh                       # build/dtb/*.dtb
dkms/build-deb.sh                  # build/debs/mt7663s-dkms_1.0_all.deb, mt76-reorder-fix-dkms_1.1_all.deb
dkms/test-reorder-fix.sh security  # the mt76 package in a clean container (builds, compares, trial boot)
dkms/build-module.sh               # build/modules/<release>/mt7663s.ko (for the lean image)
image/build.sh kexec               # build/kexec-static
image/build.sh test                # lean image in build/, then the QEMU tests
VARIANT=full image/build.sh        # full image in build-full/: apt, DKMS, the installer
image/drill-test.sh a              # the upgrade drill in a chroot; b2 runs it in QEMU
image/install-test.sh all          # install on a disk image with the hub's partition table,
                                   # boot it under U-Boot 2022.04 in QEMU, upgrade the kernel
image/build.sh test installed      # the installed-system health rules in QEMU
image/auto-upgrades-test.sh        # the automatic-update settings in a plain Debian container
docker run --rm --privileged -v "$PWD":/src:ro debian:trixie \
    sh /src/image/container/test-uart-pin.sh /src/install/stack/eight-uart-pin
```

The image build puts this machine's public SSH keys (`~/.ssh/*.pub`) into root's
`authorized_keys`.

## Running on a hub

Read `device/go-debian.sh`, `install/eight-install` and
`image/rootfs/usr/local/sbin/eight-wdt-guard` first. The hub is reset on purpose whenever
something looks wrong.

```sh
cp device/local.env.example device/local.env     # hub name, preferred WiFi network
cd device
```

From RAM only (nothing is written; a reset returns to stock):

```sh
BUILD=../build-full ./go-debian.sh emmc
```

Install into slot b, in the order it was done on the hub:

```sh
./hub.sh 'bash -s' < backup-stock.sh             # on stock: images to /persistent/eight-backup
BUILD=../build-full DEADMAN_MIN=45 ./go-debian.sh emmc    # Debian from RAM
./hub.sh 'eight-install --dry-run'
./hub.sh 'eight-install --yes'                   # writes boot_b and rootfs_b only
./hub.sh 'eight-return.sh ok'                    # back to stock; U-Boot still boots slot a
./rehearse-installed.sh                          # kexec the installed system; a reset lands in stock
./verify-pod.sh passive                          # then: active --yes
./hub.sh 'systemctl reboot'                      # back to stock
./to-debian.sh --yes --reboot                    # from now on U-Boot boots slot b
```

`to-debian.sh --once` allows a single boot attempt instead of three (tested in the emulator
only).

Afterwards:

```sh
./slot-status.sh                  # what runs, what boots next, the backups
./to-stock.sh --yes --reboot      # boot stock (slot a); Debian stays installed
./to-debian.sh --yes --reboot     # boot Debian again
./restore-stock.sh --yes          # from stock: write the saved slot b images back
```

WiFi profiles, SSH host keys and Tailscale state are copied from the stock OS inside the hub.
They are not read on the machine that runs these scripts. The two systems share the data
partition (`/persistent`) and the same Tailscale identity.

### Updates

The installed system updates itself (`image/rootfs-full/etc/apt/apt.conf.d/52eight-unattended-upgrades`):

- Once a day `apt-daily.timer` refreshes the package lists (17:00) and
  `apt-daily-upgrade.timer` runs `unattended-upgrades` (18:00), each up to 15 minutes late.
  The times are in the hub's timezone, UTC unless somebody set one; change them in the two
  `10-eight.conf` drop-ins under `/etc/systemd/system/`. (On the hub this ran on, a
  `timedatectl` that nothing here issues set the owner's zone a day after the install, and
  both runs moved with it.) An upgrade of NetworkManager or
  wpa_supplicant drops WiFi for a few seconds. free-sleep's "reboot daily" restarts the hub at
  an hour of its own timezone setting: keep the upgrade well before it.
- It takes the release, its `-updates` suite and its security suite.
- Held back: `linux-image-*`, `linux-headers-*`, `linux-kbuild-*`, `linux-source-*`,
  `firmware-*`, `initramfs-tools*`, `u-boot-*`, `libubootenv*`. A new kernel does nothing
  until a reboot, and its first boot is a trial, so it is installed by hand together with a
  reboot somebody watches. With free-sleep's daily reboot on, an unattended kernel would boot
  within a day.
- It never reboots the hub. The only packages that are removed are old kernels: after the
  upgrade run `eight-kernel-prune` takes what `apt autoremove` would, narrowed to the image,
  headers and kbuild packages of a version that is neither running nor has a FIT image on
  `boot_b` any more. (unattended-upgrades' own option for this does not match Debian's kernel
  package names.) On the hub it removed 6.12.117 once 6.12.122 was running.
- It runs only on an installed system (`/etc/eight-installed`), and only in a boot that
  already counts as good (`/run/eight-boot-healthy`). A run that was missed is skipped.

```sh
./update-status.sh                # last runs, what is waiting, next run
./hub.sh 'apt-get update && apt-get -y --with-new-pkgs upgrade'   # by hand: the held-back packages too
./hub.sh 'systemctl reboot'       # then ./slot-status.sh and ./verify-pod.sh passive
```

## Known gaps

- `boot_b` is 166 MiB: two kernels (about 50 MB each) and the stock fallback kernel fit, a
  third does not; `eight-boot-sync` drops the oldest FIT first. One upgrade has run on the hub.
- The Eight binaries and free-sleep's Node and Python are copies from the stock OS and are not
  updated by apt.
- Nothing reports a failed automatic update or a kernel update that is waiting;
  `device/update-status.sh` shows both when asked.
- An automatic update of a package that is part of the initrd (udev or kmod, for example)
  rebuilds the initrd, and `eight-boot-sync` then writes a new FIT image for the newest kernel.
  The next boot uses it untried; three unhealthy boots in a row end in the stock OS.
- The automatic-update settings were tested in a container and applied to the hub by hand; the
  full image has not been rebuilt with them.
- With `free-sleep-alarm-both-sides.sh` applied, a double tap is expected to stop only the
  alarm of the side that was tapped (not tried). A free-sleep update removes the change until
  `apply` is run again.
- A vendor update that rewrites slot b would overwrite Debian. The vendor's updater is masked on
  the hub this ran on.
- Both systems use one Tailscale node key, each from its own copy of the state.
- Do not unbind the `mt6577-uart` driver on a running system: re-binding a port oopsed in
  `serial8250_console_setup` (6.12.117), and the ports keep their numbers anyway.
- Very short ssh sessions leave failed `session-*.scope` units, so `systemctl
  is-system-running` says "degraded". The health rules do not use it.
- The two `mt76` receive bugs are fixed here by rebuilding `mt76.ko`; they are still in mainline and
  have not been reported upstream. A kernel whose `mac80211.c` no longer looks the way the fix
  scripts expect gets no rebuilt module (the build fails or is skipped) and runs Debian's, slowly.
  The old kernel kept as the second boot entry (6.12.117) runs Debian's module too.
- The SDIO worker is busy even when idle: `mt7615_phy_update_channel()` reads its survey registers
  every 100 ms, and each read is a firmware command over SDIO (about 250 commands and 7-10 k host
  interrupts a second). With Debian's `mt76.ko` this is what makes the reorder bypass bite almost
  all the time.
- Do not read `/sys/kernel/debug/ieee80211/phy0/mt76/napi_threaded` on this chip: it dereferences a
  NULL pointer on SDIO and kills the reading process with a kernel oops.
- RAM image only: `eight-stock-run stop` leaves the stock root's `sys/fs/cgroup` mounted.

## Licenses

- Everything not listed below is MIT (`LICENSE`).
- `dts/mt8365-eight-pod.dts` and `dts/mt8365-eight-pod-noemmc.dts` are GPL-2.0, because they are
  based on the kernel's `mt8365-evk.dts`.
- `dts/ksrc/linux-source-6.12/` holds unmodified Linux kernel files, each under the license its
  SPDX line names. `dts/ksrc/COPYING` has the GPL-2.0 text.
- `dkms/mt7663s-dkms/` is ISC (`debian/copyright`). It contains no driver source; the driver is
  taken from the kernel source package when the module is built.
