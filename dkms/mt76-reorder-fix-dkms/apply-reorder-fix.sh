#!/bin/bash
# SPDX-License-Identifier: ISC
#
# apply-reorder-fix.sh MAC80211_C
#
# Edits mt76_rx_poll_complete() in the given copy of mt76/mac80211.c so that the
# members of dev->mmio are only looked at on an MMIO device, and prints one
# line that says what was done ("applied: ..." or "not needed: ...").
# Exit status 1 with a message on stderr if the function does not look as
# expected; the file is then unchanged.
#
#   -	if (mtk_wed_device_active(&dev->mmio.wed))
#   +	if ((mt76_is_mmio(dev) && mtk_wed_device_active(&dev->mmio.wed)))
#
# Newer kernels test a second offload device in the same place,
# mt76_npu_device_active(dev), which reads dev->mmio as well; it gets the same
# guard. A test that already follows "mt76_is_mmio(dev) && " is left alone.
set -euo pipefail

f=${1:?usage: apply-reorder-fix.sh MAC80211_C}
guard='mt76_is_mmio(dev) && '
tokens=('mtk_wed_device_active(&dev->mmio.wed)' 'mt76_npu_device_active(dev)')

body() { awk '/^void mt76_rx_poll_complete\(/ { on = 1 } on { print } on && /^}/ { exit }' "$1"; }
# number of times the fixed string $2 occurs in the function body of file $1
count() { body "$1" | awk -v s="$2" 'BEGIN { n = 0 } { t = $0; while ((i = index(t, s)) > 0) { n++; t = substr(t, i + length(s)) } } END { print n }'; }
fail() { printf 'apply-reorder-fix: %s\n' "$*" >&2; exit 1; }

[[ -n $(body "$f") ]] || fail "no mt76_rx_poll_complete() in $f"
[[ $(body "$f" | tail -n 1) == "}" ]] || fail "cannot find the end of mt76_rx_poll_complete()"

new=$(mktemp "$f.XXXXXX")
trap 'rm -f "$new"' EXIT
cp "$f" "$new"
todo=0
seen=0
for t in "${tokens[@]}"; do
    all=$(count "$f" "$t")
    done_=$(count "$f" "$guard$t")
    seen=$((seen + all))
    todo=$((todo + all - done_))
    [[ $all != "$done_" ]] || continue
    # sed pattern and replacement for the fixed string
    pat=$(printf '%s' "$t" | sed 's/[][\.*^$/&]/\\&/g')
    g=$(printf '%s' "$guard" | sed 's/[][\.*^$/&]/\\&/g')
    # hide the tests that are guarded already, guard the others, bring the hidden ones back
    sed -i -e '/^void mt76_rx_poll_complete(/,/^}/ {' \
        -e "s/$g$pat/@@GUARDED@@/g" \
        -e "s/$pat/($g$pat)/g" \
        -e "s/@@GUARDED@@/$g$pat/g" \
        -e '}' "$new"
done

# every test is guarded now, and nothing else in the function looks at dev->mmio
for t in "${tokens[@]}"; do
    [[ $(count "$new" "$t") == "$(count "$new" "$guard$t")" ]] || fail "could not guard every use of $t"
done
rest=$(body "$new" | sed -e "s/$(printf '%s' "${tokens[0]}" | sed 's/[][\.*^$/&]/\\&/g')//g" | grep -c 'mmio\.' || true)
[[ $rest == 0 ]] || fail "mt76_rx_poll_complete() looks at dev->mmio in a way this script does not know"
# outside the function nothing changed
diff <(sed '/^void mt76_rx_poll_complete(/,/^}/d' "$f") <(sed '/^void mt76_rx_poll_complete(/,/^}/d' "$new") >/dev/null ||
    fail "the edit touched lines outside mt76_rx_poll_complete()"

if [[ $seen == 0 ]]; then
    echo "not needed: mt76_rx_poll_complete() does not test an offload device of dev->mmio; mt76.ko is built unmodified"
elif [[ $todo == 0 ]]; then
    echo "not needed: mt76_rx_poll_complete() already tests mt76_is_mmio() first; mt76.ko is built unmodified"
else
    cat "$new" >"$f"
    echo "applied: mt76_rx_poll_complete() tests mt76_is_mmio() before $todo offload device test(s)"
fi
