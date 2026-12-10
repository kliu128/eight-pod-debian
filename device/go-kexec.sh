#!/bin/sh
# Runs on the STOCK hub. Loads a kernel with kexec and schedules a clean hand-off a few seconds
# later (so the SSH session that started it can return).
# kexec is always run with -c (classic kexec_load): the default kexec_file_load path of this
# kernel ignores --dtb and would hand the new kernel the running (vendor) device tree.
# -i (--no-checks): the classic path otherwise checksums every segment with the CPU caches off
# before starting the new kernel, which for a ~250 MB payload outlasts the 31 s watchdog.
# usage: go-kexec.sh <kernel> <dtb> <initrd|-> "<cmdline>" [armed|off] [wifireset|nowifireset] [max|min]
#   max (default): pin the CPU at its highest frequency (and so its highest core voltage) before
#          the hand-off. The next kernel inherits the operating point; a stock kernel started at a
#          low-voltage point does not survive its own early clock setup. "min" exists only to
#          demonstrate that (it pins the lowest point).
#   armed: keep the hardware watchdog running across the kexec (unbind the driver so the kernel's
#          reboot notifier cannot stop it, then pet it). If the new kernel does not take the
#          watchdog over within ~31 s the SoC resets and cold-boots stock.
#   off:   let the kernel stop the watchdog as it normally does on kexec.
#   wifireset: detach the SDIO host and pulse the MT7663 reset line (GPIO126) so the next kernel
#          finds a freshly reset WiFi/BT chip (kexec does not reset it).
set -eu
W=/tmp/eight
K=$W/kexec
KERNEL=$1; DTB=$2; INITRD=$3; CMDLINE=$4; WDT=${5:-armed}; WIFI=${6:-wifireset}; CPUF=${7:-max}
[ -x "$K" ] || { echo "missing $K"; exit 1; }
[ -f "$W/poke.py" ] || { echo "missing $W/poke.py"; exit 1; }
[ "$(cat /sys/kernel/kexec_loaded)" = 0 ] || "$K" -u
if [ "$INITRD" = "-" ]; then
  "$K" -c -i -l "$KERNEL" --dtb="$DTB" --command-line="$CMDLINE"
else
  "$K" -c -i -l "$KERNEL" --dtb="$DTB" --initrd="$INITRD" --command-line="$CMDLINE"
fi
[ "$(cat /sys/kernel/kexec_loaded)" = 1 ] || { echo "kexec load failed"; exit 1; }
cat > "$W/kexec-exec.sh" <<EXEC
#!/bin/sh
sleep 3
timeout 40 systemctl stop free-sleep free-sleep-stream capybara frank nats-server 2>/dev/null
journalctl --sync 2>/dev/null
timeout 10 systemctl stop systemd-journald.socket systemd-journald-dev-log.socket systemd-journald-audit.socket systemd-journald.service 2>/dev/null
sync
mount -o remount,ro /persistent 2>/dev/null
mount -o remount,ro / 2>/dev/null
echo u > /proc/sysrq-trigger 2>/dev/null
sync
for p in /sys/devices/system/cpu/cpufreq/policy*; do
  if [ "$CPUF" = min ]; then echo userspace > \$p/scaling_governor; cat \$p/scaling_min_freq > \$p/scaling_setspeed; else echo performance > \$p/scaling_governor; fi
done
sleep 1
echo "cpu: \$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor) \$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_cur_freq) kHz"
if [ "$WDT" = armed ]; then
  # from here on a hang resets the SoC within ~31 s
  echo 10007000.watchdog > /sys/bus/platform/drivers/mtk-wdt/unbind
  python3 $W/poke.py wdtpet
  M=\$(python3 $W/poke.py rd 0x10007000)
  echo "WDT_MODE after unbind: \$M"
  # never start another kernel unless the hardware watchdog is verifiably armed
  case "\$M" in *[13579bdf]) ;; *) echo "watchdog is NOT armed: rebooting instead of kexec"; sync; reboot -f; exit 1 ;; esac
fi
if [ "$WIFI" = wifireset ]; then
  timeout 10 sh -c 'echo 11250000.mmc > /sys/bus/platform/drivers/mtk-msdc/unbind'
  python3 $W/poke.py gpio 126 0
  sleep 0.2
  python3 $W/poke.py gpiostat 126
  python3 $W/poke.py gpio 126 1
  sleep 0.1
  S=\$(python3 $W/poke.py gpiostat 126); echo "\$S"
  # the next kernel only finds the WiFi chip if its reset line is really high again
  case "\$S" in *"mode=0 dir=1 dout=1 din=1") ;; *) echo "WiFi reset line is not high: rebooting instead of kexec"; sync; reboot -f; exit 1 ;; esac
fi
[ "$WDT" = armed ] && python3 $W/poke.py wdtpet
$K -e
# only reached if kexec -e failed
[ "$WDT" = armed ] || reboot -f
EXEC
chmod +x "$W/kexec-exec.sh"
setsid nohup sh "$W/kexec-exec.sh" > "$W/kexec-exec.log" 2>&1 < /dev/null &
echo "kexec loaded; hand-off in ~5 s (watchdog: $WDT, wifi: $WIFI, cpu: $CPUF)"
