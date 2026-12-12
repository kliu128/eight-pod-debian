#!/bin/sh
# test-amsdu-logic.sh MAC80211_C
#
# Compiles the A-MSDU collection code of the given mt76 mac80211.c into amsdu-harness.c and runs
# it. Exit status 0 if every sequence of frames comes out as expected, which needs the fix of
# mt76-reorder-fix-dkms/apply-amsdu-fix.sh; an unmodified file fails the sequences with a beacon between subframes.
set -eu
src=${1:?usage: test-amsdu-logic.sh MAC80211_C}
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for fn in mt76_rx_amsdu_bystander mt76_rx_release_amsdu mt76_rx_release_burst; do
	awk -v s="^(static (void|bool) )?$fn\\\\(" '
		!on && /^static (void|bool)$/ { held = $0; next }
		$0 ~ s && !on { if (held != "") print held; on = 1 }
		{ held = "" }
		on { print }
		on && /^}/ { exit }' "$src"
	echo
done > "$tmp/amsdu-extracted.inc"
grep -q 'mt76_rx_release_burst' "$tmp/amsdu-extracted.inc" || { echo "no mt76_rx_release_burst() in $src" >&2; exit 2; }
cp "$here/amsdu-harness.c" "$tmp/"
${CC:-cc} -Wall -Wno-unused-function -O1 -o "$tmp/harness" "$tmp/amsdu-harness.c" || exit 2
"$tmp/harness"
