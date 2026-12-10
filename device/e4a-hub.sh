#!/bin/sh
# Runs on the STOCK hub, detached, for e4a-rebind-test.sh. No kexec, nothing written to flash by this
# script. It tells the running stock kernel to stop feeding the hardware watchdog N seconds from now
# (watchdog.open_timeout, applied by re-binding the watchdog driver) and waits for the SoC reset.
# usage: e4a-hub.sh <N seconds>
N=$1; W=/tmp/eight
log() { echo "up=$(cut -d' ' -f1 /proc/uptime) $*"; }
# Backstop that does not depend on the watchdog or on SSH: this boot ends by N+180 s whatever happens.
( sleep $((N + 180)); log "BACKSTOP: the watchdog did not end this boot; rebooting"; systemctl reboot; sleep 45; sync; echo b > /proc/sysrq-trigger ) &
log "stopping the pod services"
timeout 40 systemctl stop free-sleep free-sleep-stream capybara frank nats-server 2>/dev/null
journalctl --sync 2>/dev/null; sync
log "before: open_timeout=$(cat /sys/module/watchdog/parameters/open_timeout) WDT_MODE=$(python3 $W/poke.py rd 0x10007000)"
echo "$N" > /sys/module/watchdog/parameters/open_timeout
echo 10007000.watchdog > /sys/bus/platform/drivers/mtk-wdt/unbind
echo 10007000.watchdog > /sys/bus/platform/drivers/mtk-wdt/bind
cut -d. -f1 /proc/uptime > $W/e4a.t0
log "re-bound: open_timeout=$(cat /sys/module/watchdog/parameters/open_timeout) dev=$(ls /dev/watchdog0 2>&1) WDT_MODE=$(python3 $W/poke.py rd 0x10007000) | $(dmesg | grep -i 'mtk-wdt' | tail -1)"
sleep $((N - 25))
log "final sync, then file systems read-only"
journalctl --sync 2>/dev/null; sync; echo s > /proc/sysrq-trigger; sleep 2; echo u > /proc/sysrq-trigger
log "waiting for the reset (WDT_MODE=$(python3 $W/poke.py rd 0x10007000))"
wait
