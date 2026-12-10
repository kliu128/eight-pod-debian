#!/bin/sh
# Runs on the STOCK hub. Packs the things the RAM system needs from this device (WiFi profiles,
# SSH host keys, Tailscale binaries + state, stock kernel for the return trip) into a gzip'd cpio
# in tmpfs. Nothing leaves the device; nothing is written to flash.
set -eu
W=/tmp/eight
ST=$W/stage/eight-stage
rm -rf "$W/stage"
umask 077
mkdir -p "$ST/nm" "$ST/ssh" "$ST/tailscale/state" "$ST/stock"
cp /persistent/system-connections/*.nmconnection "$ST/nm/"
cp /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub "$ST/ssh/"
cp /opt/tailscale/tailscaled /opt/tailscale/tailscale "$ST/tailscale/"
cp -a /persistent/tailscale-state/. "$ST/tailscale/state/"
cp /etc/default/tailscaled "$ST/tailscale/defaults"
if [ -f "$W/stock/Image" ]; then cp "$W/stock/Image" "$W/stock/stock.dtb" "$ST/stock/"; fi
if [ -f "$W/post.sh" ]; then cp "$W/post.sh" "$ST/post.sh"; fi
cat > "$ST/env" <<ENV
STOCK_MAC=$(cat /sys/class/net/wlan0/address)
DEADMAN_MIN=${DEADMAN_MIN:-20}
HEALTH_MIN=${HEALTH_MIN:-5}
HEALTH_REQUIRE=${HEALTH_REQUIRE:-wifi route reach tailscale}
WIFI_PREFER=${WIFI_PREFER-}
STAGE_EPOCH=$(date +%s)
ENV
# optional file overlay for the Debian root: $W/eight-root/<path> replaces <path>
if [ -d "$W/eight-root" ]; then cp -a "$W/eight-root" "$W/stage/eight-root"; fi
( cd "$W/stage" && find eight-stage $( [ -d eight-root ] && echo eight-root ) | cpio -o -H newc 2>/dev/null | gzip -1 > "$W/stage.cpio.gz" )
rm -rf "$W/stage"
ls -la "$W/stage.cpio.gz"
