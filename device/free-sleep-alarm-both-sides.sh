#!/bin/sh
# Mac side: optional change to free-sleep on the hub, for a bed one person sleeps in alone.
#
# free-sleep vibrates only the side whose schedule holds the alarm, and never a side that is
# in away mode. With this change a side in away mode follows the other side's alarm, the way
# it already follows the other side's temperature: one alarm then vibrates both sides.
# With away mode off on both sides nothing changes.
#
# usage: free-sleep-alarm-both-sides.sh status
#        free-sleep-alarm-both-sides.sh apply | revert     edits free-sleep, restarts it once
#        free-sleep-alarm-both-sides.sh test --yes [left|right]
#                                                           10 s alarm through free-sleep's API
#
# apply inserts one block after the line that sends the alarm, in the compiled file free-sleep
# runs (server/dist/jobs/alarmScheduler.js) and in its source (server/src/jobs/alarmScheduler.ts),
# keeps the files as they were next to them (*.eight-orig), and puts everything back if Node
# does not accept the result. A free-sleep update replaces these files: run apply again.
# A double tap dismisses the alarm of the side that was tapped; the other side runs to the
# end of its duration unless it is tapped too or stopped in free-sleep.
cd "$(dirname "$0")" || exit 1
case ${1:-} in
status | apply | revert) MODE=$1 SIDE= ;;
test)
	[ "${2:-}" = --yes ] || { echo "test vibrates the bed for 10 s: say test --yes [left|right]" >&2; exit 2; }
	MODE=test SIDE=${3:-left}
	case $SIDE in left | right) ;; *) echo "side is left or right" >&2; exit 2 ;; esac ;;
*) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
{
	echo "MODE=$MODE SIDE=$SIDE"
	cat <<'HUB'
FS=/home/dac/free-sleep/server
JS=$FS/dist/jobs/alarmScheduler.js
TS=$FS/src/jobs/alarmScheduler.ts
MARK='eight-pod both-sides alarm'
[ -f "$JS" ] || { echo "no $JS: is this the installed Debian system with free-sleep?" >&2; exit 1; }
node_ok() { # does free-sleep's own Node parse $1?
	runuser -u dac -- env HOME=/home/dac VOLTA_HOME=/home/dac/.volta PATH=/home/dac/.volta/bin:/usr/bin:/bin node --check "$1" < /dev/null
}
api() { curl -s -m 8 "$@"; }
state() {
	for f in "$JS" "$TS"; do
		if [ ! -f "$f" ]; then echo "  $f: not there"
		elif grep -q "$MARK" "$f"; then echo "  $f: both-sides change is in"
		else echo "  $f: as free-sleep ships it"; fi
	done
	api http://127.0.0.1:3000/api/settings | python3 -I -c '
import sys, json
try: d = json.load(sys.stdin)
except Exception: print("  free-sleep does not answer"); sys.exit(0)
print("  away mode: left %s, right %s" % (d.get("left", {}).get("awayMode"), d.get("right", {}).get("awayMode")))'
}
edit() { # $1 = apply | revert
	python3 -I - "$1" "$JS" "$TS" <<'PY'
import os, shutil, sys
mode, files = sys.argv[1], sys.argv[2:]
def block(ind, ts):
    # the source is indented by 2, what tsc wrote by 4
    unit = "  " if ts else "    "
    typ = ": Side" if ts else ""
    catch = ind + "} catch (mirrorError: unknown) {\n" if ts else ind + "}\n" + ind + "catch (mirrorError) {\n"
    i2, i3 = ind + unit, ind + unit + unit
    return (ind + "// eight-pod both-sides alarm: a side in away mode follows the other side's alarm\n"
            + ind + "try {\n"
            + i2 + "const otherSide%s = side === 'left' ? 'right' : 'left';\n" % typ
            + i2 + "if (settingsDB.data[otherSide]?.awayMode) {\n"
            + i3 + "logger.debug(`Other side is in away mode, vibrating the ${otherSide} side too...`);\n"
            + i3 + "await executeFunction(otherSide === 'left' ? 'ALARM_LEFT' : 'ALARM_RIGHT', hexPayload);\n"
            + i2 + "}\n"
            + catch
            + i2 + "logger.error(mirrorError);\n"
            + ind + "}\n")
done = []
for f in files:
    if not os.path.isfile(f):
        continue
    ts = f.endswith(".ts")
    ind = "    " if ts else "        "
    anchor = ind + "await executeFunction(command, hexPayload);\n"
    s = open(f).read()
    b = block(ind, ts)
    if mode == "apply":
        if b in s:
            print("  %s: already in" % f); continue
        if s.count(anchor) != 1 or "eight-pod both-sides alarm" in s:
            sys.exit("  %s: the line that sends the alarm is not where this change expects it; nothing written" % f)
        new = s.replace(anchor, anchor + b)
        if not os.path.exists(f + ".eight-orig"):
            shutil.copy2(f, f + ".eight-orig"); st = os.stat(f); os.chown(f + ".eight-orig", st.st_uid, st.st_gid)
    else:
        if b not in s:
            print("  %s: not in" % f); continue
        new = s.replace(b, "")
    st = os.stat(f); tmp = f + ".eight-new"
    with open(tmp, "w") as o: o.write(new)
    os.chown(tmp, st.st_uid, st.st_gid); os.chmod(tmp, st.st_mode & 0o7777)
    shutil.copy2(f, f + ".eight-prev"); os.replace(tmp, f); done.append(f)
    print("  %s: %s" % (f, "changed" if mode == "apply" else "put back"))
open("/run/eight-alarm-edit.list", "w").write("\n".join(done))
PY
}
undo() { # put back what edit just replaced
	while read -r f; do [ -n "$f" ] && [ -f "$f.eight-prev" ] && cp -p "$f.eight-prev" "$f" && echo "  $f: put back as it was"; done < /run/eight-alarm-edit.list
}
restart() {
	echo "restarting free-sleep"
	systemctl restart free-sleep || { echo "free-sleep did not restart" >&2; return 1; }
	i=0
	while [ $i -lt 40 ]; do
		i=$((i + 1)); sleep 2
		if api http://127.0.0.1:3000/api/deviceStatus | grep -q '"left"'; then echo "  free-sleep answers with the pod's status after $((i * 2)) s"; return 0; fi
	done
	echo "  free-sleep does not answer with the pod's status after 80 s" >&2; return 1
}
case $MODE in
status) state ;;
apply | revert)
	edit "$MODE" || exit 1
	if [ ! -s /run/eight-alarm-edit.list ]; then echo "nothing to do"; state; rm -f /run/eight-alarm-edit.list; exit 0; fi
	if ! node_ok "$JS"; then echo "Node does not accept the changed file" >&2; undo; rm -f /run/eight-alarm-edit.list; exit 1; fi
	if ! restart; then
		echo "putting the files back and restarting once more" >&2; undo; restart; rm -f /run/eight-alarm-edit.list; exit 1
	fi
	while read -r f; do rm -f "$f.eight-prev"; done < /run/eight-alarm-edit.list
	rm -f /run/eight-alarm-edit.list; state ;;
test)
	since=$(date -u +"%Y-%m-%d %H:%M:%S UTC")
	code=$(api -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
		-d "{\"side\":\"$SIDE\",\"vibrationIntensity\":40,\"vibrationPattern\":\"double\",\"duration\":10}" http://127.0.0.1:3000/api/alarm)
	echo "asked free-sleep for a 10 s alarm on the $SIDE side: HTTP $code"
	sleep 14
	echo "what the sensor controller reports:"
	journalctl --utc -u eight-frank --since "$since" --no-pager -o cat | grep -oE 'alarm\[(left|right)\] (start: power [0-9]+.*|off)' | sed 's/^/  /'
	journalctl --utc -u free-sleep --since "$since" --no-pager -o cat | grep -E 'Not executing alarm|Other side is in away mode' | sed -E 's/\x1b\[[0-9;]*m//g; s/^/  free-sleep: /' | cut -c1-160 ;;
esac
HUB
} | exec ./hub.sh 'sh -s'
