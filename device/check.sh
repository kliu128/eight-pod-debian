#!/bin/sh
# Runs on the Debian RAM system: one-screen hardware/health report.
h() { echo; echo "== $*"; }
h system
echo "kernel $(uname -r)  model: $(tr -d '\0' < /proc/device-tree/model)"
echo "cmdline: $(cat /proc/cmdline)"
echo "uptime $(cut -d' ' -f1 /proc/uptime)s  mem: $(free -m | awk 'NR==2{print $3"/"$2" MB used"}')  root: $(findmnt -no FSTYPE,OPTIONS / | cut -c1-60)"
echo "systemd: $(systemctl is-system-running)  failed: $(systemctl --failed --no-legend | awk '{print $2}' | tr '\n' ' ')"
h "block devices (expect none on the noemmc variant)"
lsblk -dn -o NAME,SIZE,RO,TYPE 2>/dev/null | grep -v loop || true
ls /dev/mmcblk* 2>/dev/null | tr '\n' ' '; echo
h wifi
for i in $(iw dev | awk '$1=="Interface"{print $2}'); do echo "$i: $(cat /sys/class/net/$i/address) driver=$(basename "$(readlink /sys/class/net/$i/device/driver)")"; iw dev "$i" link | grep -E 'SSID|signal|bitrate' | tr '\n' ' '; echo; done
ip -4 -br addr show scope global | tr -s ' '
h tailscale
/opt/tailscale/tailscale status 2>&1 | head -3
h bluetooth
for d in /sys/class/bluetooth/hci*; do [ -e "$d" ] && echo "$(basename $d) driver=$(basename "$(readlink $d/device/driver)")"; done
(command -v btmgmt >/dev/null && timeout 5 btmgmt info 2>&1 | head -6) || true
h "serial ports"
for t in /dev/ttyS0 /dev/ttyS1 /dev/ttyS2; do [ -c $t ] && echo "$t: $(stty -F $t speed 2>&1 | head -1) baud, $(grep -E "^$(echo ${t#/dev/ttyS}):" /proc/tty/driver/serial 2>/dev/null | cut -c1-70)" || echo "$t: MISSING"; done
h i2c
for b in /dev/i2c-*; do [ -c "$b" ] && echo "$b ($(cat /sys/class/i2c-dev/$(basename $b)/name))"; done
command -v i2cdetect >/dev/null && { echo "bus 1 scan:"; i2cdetect -y -r 1 2>&1 | tail -n +2 | grep -vE '^[0-7]0: (-- )+--?\s*$' | head -8; }
h gpio
gpiodetect 2>&1 | head -3
gpioinfo 2>/dev/null | grep -E 'line +(74|87|126):' | tr -s ' ' | head -5
h thermal
for z in /sys/class/thermal/thermal_zone*; do [ -e "$z" ] && echo "$(cat $z/type): $(cat $z/temp 2>&1)"; done
h cpufreq
echo "driver=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_driver 2>&1) governor=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>&1) cur=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_cur_freq 2>&1)"
echo "available: $(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_available_frequencies 2>&1)  cpus online: $(cat /sys/devices/system/cpu/online)"
h watchdog
for w in /sys/class/watchdog/watchdog*; do [ -e "$w" ] && echo "$(basename $w): $(cat $w/identity) timeout=$(cat $w/timeout) state=$(cat $w/state)"; done
echo "guard: $(systemctl is-active eight-wdt-guard) $(journalctl -b -u eight-wdt-guard --no-pager -o cat 2>/dev/null | tail -1 | cut -c1-110)"
h rtc
for r in /sys/class/rtc/rtc*; do [ -e "$r" ] && echo "$(basename $r): $(cat $r/name) $(cat $r/date) $(cat $r/time)"; done
h "deferred probes"
mountpoint -q /sys/kernel/debug || mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null
cat /sys/kernel/debug/devices_deferred 2>/dev/null | head -20
h "kernel errors/warnings"
dmesg -l emerg,alert,crit,err,warn | grep -vE 'audit|systemd-journald|Unknown kernel command line|will be passed to user space' | cut -c1-170 | tail -40
h "dead-man"
eight-hold 2>&1
