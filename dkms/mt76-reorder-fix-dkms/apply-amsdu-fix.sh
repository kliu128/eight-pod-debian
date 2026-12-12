#!/bin/bash
# SPDX-License-Identifier: ISC
#
# apply-amsdu-fix.sh MAC80211_C
#
# Edits mt76_rx_release_burst() in the given copy of mt76/mac80211.c so that a
# beacon between two subframes of an A-MSDU no longer ends the A-MSDU, and
# prints one line that says what was done ("applied: ..." or "not needed:
# ...").  Exit status 1 with a message on stderr if the function does not look
# as expected; the file is then unchanged.
#
# mt76_rx_release_burst() collects the subframes of an A-MSDU that the chip
# has split up (status->amsdu, ->first_amsdu, ->last_amsdu, same sequence
# number) and hands them on together.  It takes any frame that is not a
# subframe as the end of the A-MSDU.  On an MMIO device that is right: frames
# the chip's processor passes on (beacons, for one) come in on another receive
# queue with its own state.  An SDIO or USB device has one stream, and there a
# beacon can sit between two subframes.  The first part of the A-MSDU was then
# handed on alone, and the rest came as a second frame with the same sequence
# number, which the reorder buffer throws away as old: lost data, a few times
# a second under load on a channel with many access points.
#
# Added in front of the existing test:
#
#	if (phy->rx_amsdu[q].head &&
#	    mt76_rx_amsdu_bystander(phy->rx_amsdu[q].head, skb)) {
#		struct sk_buff *head = phy->rx_amsdu[q].head;
#		struct sk_buff **tail = phy->rx_amsdu[q].tail;
#
#		phy->rx_amsdu[q].head = skb;
#		mt76_rx_release_amsdu(phy, q);
#		phy->rx_amsdu[q].head = head;
#		phy->rx_amsdu[q].tail = tail;
#		return;
#	}
#
# A bystander is a beacon or a probe response: nothing in it concerns the
# station or the reorder window of the A-MSDU.  It is handed on the way every
# finished frame is (by mt76_rx_release_amsdu), and the A-MSDU that is being
# collected stays as it was.  Every other frame ends the A-MSDU as before, and
# so does the fifth bystander, so that an A-MSDU whose last subframe got lost
# is not kept for long.
set -euo pipefail

f=${1:?usage: apply-amsdu-fix.sh MAC80211_C}
fail() { printf 'apply-amsdu-fix: %s\n' "$*" >&2; exit 1; }

start='^(static void )?mt76_rx_release_burst\('
body() { awk -v s="$start" '$0 ~ s { on = 1 } on { print } on && /^}/ { exit }' "$1"; }
flat() { tr -s ' \t\n' ' '; }

[[ -n $(body "$f") ]] || fail "no mt76_rx_release_burst() in $f"
[[ $(body "$f" | tail -n 1) == "}" ]] || fail "cannot find the end of mt76_rx_release_burst()"

if grep -q 'mt76_rx_amsdu_bystander' "$f"; then
    echo "not needed: mt76_rx_release_burst() already hands a beacon on without ending the A-MSDU"
    exit 0
fi

# the function has to be the one this edit was written for
b=$(body "$f" | flat)
want_args='struct mt76_phy *phy, enum mt76_rxq_id q, struct sk_buff *skb)'
want_status='struct mt76_rx_status *status = (struct mt76_rx_status *)skb->cb;'
want_test='if (phy->rx_amsdu[q].head && (!status->amsdu || status->first_amsdu || status->seqno != phy->rx_amsdu[q].seqno)) mt76_rx_release_amsdu(phy, q);'
[[ $b == *"$want_args"* ]] || fail "mt76_rx_release_burst() has other arguments than (phy, q, skb)"
[[ $b == *"$want_status $want_test"* ]] || fail "mt76_rx_release_burst() does not start with the test this script knows"
# finished frames are handed on by mt76_rx_release_amsdu(phy, q), which forgets the A-MSDU first
tr -s ' \t\n' ' ' <"$f" | grep -qF 'mt76_rx_release_amsdu(struct mt76_phy *phy, enum mt76_rxq_id q) { struct sk_buff *skb = phy->rx_amsdu[q].head;' ||
    fail "mt76_rx_release_amsdu(phy, q) does not look as expected"
[[ $(grep -c 'rx_amsdu\[q\]\.head &&$' <(body "$f")) == 1 ]] || fail "cannot find the line of the test in mt76_rx_release_burst()"
# the only readers of status->reorder_time are in the reorder buffer (agg-rx.c)
! grep -q 'reorder_time' "$f" || fail "mac80211.c uses status->reorder_time, which the fix counts in"

new=$(mktemp "$f.XXXXXX")
trap 'rm -f "$new"' EXIT
awk -v s="$start" '
    function helper() {
        print "/*"
        print " * mt76-reorder-fix: is skb a frame that may sit between two subframes of the"
        print " * A-MSDU whose first subframe is head without ending it?  Beacons and probe"
        print " * responses are: the chip passes them on out of line (SDIO, USB), and nothing"
        print " * in them concerns the station or the reorder window.  At most four per"
        print " * A-MSDU, so that one whose last subframe got lost is not kept for long;"
        print " * they are counted in reorder_time of the first subframe, which nothing"
        print " * reads before the reorder buffer has set it."
        print " */"
        print "static bool mt76_rx_amsdu_bystander(struct sk_buff *head, struct sk_buff *skb)"
        print "{"
        print "\tstruct mt76_rx_status *hs = (struct mt76_rx_status *)head->cb;"
        print "\tstruct mt76_rx_status *s = (struct mt76_rx_status *)skb->cb;"
        print "\tstruct ieee80211_hdr *hdr;"
        print ""
        print "\tif (s->amsdu || s->aggr || (s->flag & RX_FLAG_8023) ||"
        print "\t    skb->len < sizeof(hdr->frame_control))"
        print "\t\treturn false;"
        print ""
        print "\thdr = mt76_skb_get_hdr(skb);"
        print "\tif (!ieee80211_is_beacon(hdr->frame_control) &&"
        print "\t    !ieee80211_is_probe_resp(hdr->frame_control))"
        print "\t\treturn false;"
        print ""
        print "\treturn hs->reorder_time++ < 4;"
        print "}"
        print ""
    }
    # a definition whose "static void" is on a line of its own: the helper goes in front of that line
    !on && /^static void$/ { held = $0; next }
    $0 ~ s && !on { helper(); if (held != "") { print held; held = "" } on = 1; print; next }
    held != "" { print held; held = "" }
    on && /rx_amsdu\[q\]\.head &&$/ && !done {
        print "\t/*"
        print "\t * mt76-reorder-fix: a beacon between two subframes does not end the"
        print "\t * A-MSDU: hand it on and keep collecting."
        print "\t */"
        print "\tif (phy->rx_amsdu[q].head &&"
        print "\t    mt76_rx_amsdu_bystander(phy->rx_amsdu[q].head, skb)) {"
        print "\t\tstruct sk_buff *head = phy->rx_amsdu[q].head;"
        print "\t\tstruct sk_buff **tail = phy->rx_amsdu[q].tail;"
        print ""
        print "\t\tphy->rx_amsdu[q].head = skb;"
        print "\t\tmt76_rx_release_amsdu(phy, q);"
        print "\t\tphy->rx_amsdu[q].head = head;"
        print "\t\tphy->rx_amsdu[q].tail = tail;"
        print "\t\treturn;"
        print "\t}"
        print ""
        done = 1
    }
    { print }
    on && /^}/ { on = 0 }
    END { if (held != "") print held }
' "$f" >"$new"

# the edit only added lines: 27 for the helper, 16 in the function
[[ $(diff "$f" "$new" | grep -c '^<' || true) == 0 ]] || fail "the edit changed or removed lines"
[[ $(diff "$f" "$new" | grep -c '^>' || true) == 43 ]] || fail "the edit did not add the 43 lines it should"
[[ $(body "$new" | flat) == *"$want_status /* "*"return; } $want_test"* ]] || fail "the new test is not where it belongs"
[[ $(grep -c 'mt76_rx_amsdu_bystander(' "$new") == 2 ]] || fail "the helper is not defined and used exactly once"

cat "$new" >"$f"
echo "applied: mt76_rx_release_burst() no longer ends an A-MSDU at a beacon that arrives between its subframes"
