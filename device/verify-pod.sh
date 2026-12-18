#!/usr/bin/env bash
# verify-pod.sh - check that the Pod hub (free-sleep + frank + capybara) still heats, cools and
# reads its sensors. Runs on the Mac and reaches the hub through ./hub.sh; it behaves the same on
# the stock OS and on Debian (unit names and the data directory are detected on the hub).
#
#   ./verify-pod.sh passive            read-only: HTTP GET, journal, "systemctl show", NATS reads
#   ./verify-pod.sh active --yes       CHANGES POD STATE (temperature, LED), then restores it
#
# Every check prints one line starting with PASS, FAIL, WARN, SKIP or INFO. The exit status is
# 1 when any check FAILed, 2 for a usage error or a refused/aborted run, 0 otherwise.
#
# What the active mode does (endpoints taken from the free-sleep server source, server/src):
#   - records both sides and the device settings from GET /api/deviceStatus
#   - per side: POST /api/execute {"command":"<SIDE>_TEMP_DURATION","arg":"<s>"} switches the side
#     on with a short timer (frank switches the side off by itself when it runs out, so a lost
#     connection cannot leave it running), POST /api/execute {"command":"TEMP_LEVEL_<SIDE>",
#     "arg":"<level>"} sets a target well above the water temperature, later one well below.
#     /api/execute is used instead of POST /api/deviceStatus because the latter drives BOTH sides
#     whenever either side is in away mode (routes/deviceStatus/updateDeviceStatus.ts:29).
#   - LED: POST /api/deviceStatus {"settings":{v,gainLeft,gainRight,ledBrightness}} and back
#   - optional: --vibrate (POST /api/alarm, 10 s) and --prime (POST /api/execute PRIME, ~11 min)
#   - the recorded state is restored at the end and from an EXIT/INT/TERM trap.
#
# Levels: free-sleep shows level L (-100..100) as round(82.5 + 0.275*L) F; frank regulates the
# water to about 27 + 0.12*L C below level 0 and 27 + 0.18*L C above it.

set -u

usage() {
  cat <<'EOF'
Usage:
  verify-pod.sh passive [common options]
  verify-pod.sh active --yes [active options] [common options]

Common options:
  --log-mins N        journal window searched for error lines (default 20)
  --nats MODE         how per-subject sensor messages are read on the hub: auto (default; the
                      first that works of the next three), py (the hub's python3), venv
                      (free-sleep's Python in /home/dac/venv), cli (nats CLI; keeps its
                      config in /tmp/verify-pod-nats on the hub), none
  --keep              keep the temporary directory with the raw dumps

Active options (the run changes the pod and needs --yes):
  --sides LIST        sides to exercise, e.g. left or left,right (default left,right)
  --heat-secs N       length of the heating phase per side (default 240)
  --cool-secs N       length of the cooling phase per side (default 240)
  --poll-secs N       seconds between samples (default 15)
  --delta-levels N    target distance from the current level, 100 levels = full scale (default 60)
  --min-levels N      level change required to pass a phase (default 5)
  --min-degc X        water temperature change in C required to pass a phase (default 0.8)
  --no-thermal        skip the heating/cooling test
  --no-led            skip the LED brightness test
  --led-secs N        how long the changed LED brightness is held (default 5)
  --vibrate           also run the alarm motors on each tested side for 10 s (off by default)
  --vib-intensity N   vibration intensity 1..100 for --vibrate (default 30)
  --prime             also run a priming cycle at the end (about 11 min, cannot be cancelled)
  --prime-timeout N   seconds to wait for the priming cycle (default 900)
  --allow-occupied    run although free-sleep reports somebody on the bed
  --ignore-schedule   run although a scheduled job (power, temperature, alarm, prime, reboot)
                      falls inside the test window
Environment: HUB (path of the hub wrapper, default ./hub.sh), EIGHT_TIMEOUT (ssh connect timeout).
EOF
}

die() { echo "verify-pod: $*" >&2; exit 2; }
need_int() { case ${2:-} in ''|*[!0-9]*) die "$1 needs a whole number" ;; esac; }
need_num() { case ${2:-} in ''|*[!0-9.]*|*.*.*) die "$1 needs a number" ;; esac; }

HERE=$(cd "$(dirname "$0")" && pwd)
HUB=${HUB:-$HERE/hub.sh}
export EIGHT_TIMEOUT=${EIGHT_TIMEOUT:-15}

MODE=
YES=0
LOG_MINS=20
NATS_MODE=${VP_NATS:-auto}
KEEP=0
SIDES=left,right
HEAT_SECS=240
COOL_SECS=240
POLL_SECS=15
DELTA_LEVELS=60
MIN_LEVELS=5
MIN_DEGC=0.8
DO_THERMAL=1
DO_LED=1
LED_SECS=5
DO_VIBRATE=0
VIB_INTENSITY=30
DO_PRIME=0
PRIME_TIMEOUT=900
ALLOW_OCCUPIED=0
IGNORE_SCHEDULE=0
RESTORE_TRIES=${VP_RESTORE_TRIES:-30}
RESTORE_WAIT=${VP_RESTORE_WAIT:-20}

[ $# -ge 1 ] || { usage >&2; exit 2; }
case $1 in
  passive|active) MODE=$1; shift ;;
  -h|--help|help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
while [ $# -gt 0 ]; do
  case $1 in
    --yes) YES=1 ;;
    --keep) KEEP=1 ;;
    --log-mins) need_int "$1" "${2:-}"; LOG_MINS=$2; shift ;;
    --nats) case ${2:-} in auto|py|venv|cli|none) NATS_MODE=$2 ;; *) die "--nats needs auto, py, venv, cli or none" ;; esac; shift ;;
    --sides) SIDES=${2:-}; shift ;;
    --heat-secs) need_int "$1" "${2:-}"; HEAT_SECS=$2; shift ;;
    --cool-secs) need_int "$1" "${2:-}"; COOL_SECS=$2; shift ;;
    --poll-secs) need_int "$1" "${2:-}"; POLL_SECS=$2; shift ;;
    --delta-levels) need_int "$1" "${2:-}"; DELTA_LEVELS=$2; shift ;;
    --min-levels) need_int "$1" "${2:-}"; MIN_LEVELS=$2; shift ;;
    --min-degc) need_num "$1" "${2:-}"; MIN_DEGC=$2; shift ;;
    --no-thermal) DO_THERMAL=0 ;;
    --no-led) DO_LED=0 ;;
    --led-secs) need_int "$1" "${2:-}"; LED_SECS=$2; shift ;;
    --vibrate) DO_VIBRATE=1 ;;
    --vib-intensity) need_int "$1" "${2:-}"; VIB_INTENSITY=$2; shift ;;
    --prime) DO_PRIME=1 ;;
    --prime-timeout) need_int "$1" "${2:-}"; PRIME_TIMEOUT=$2; shift ;;
    --allow-occupied) ALLOW_OCCUPIED=1 ;;
    --ignore-schedule) IGNORE_SCHEDULE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

SIDE_LIST=
for s in $(printf '%s' "$SIDES" | tr ',' ' '); do
  case $s in left|right) case " $SIDE_LIST " in *" $s "*) ;; *) SIDE_LIST="$SIDE_LIST $s" ;; esac ;; *) die "--sides takes left, right or left,right" ;; esac
done
[ -n "$SIDE_LIST" ] || die "--sides takes left, right or left,right"
SIDE_CSV=$(printf '%s' "$SIDE_LIST" | sed 's/^ //; s/ /,/g')
[ "$POLL_SECS" -ge 5 ] || die "--poll-secs must be at least 5"
[ "$LOG_MINS" -ge 1 ] || die "--log-mins must be at least 1"
[ "$DELTA_LEVELS" -ge 20 ] && [ "$DELTA_LEVELS" -le 200 ] || die "--delta-levels must be between 20 and 200"
[ "$VIB_INTENSITY" -ge 1 ] && [ "$VIB_INTENSITY" -le 100 ] || die "--vib-intensity must be between 1 and 100"
if [ "$MODE" = active ]; then
  [ "$HEAT_SECS" -ge 60 ] && [ "$COOL_SECS" -ge 60 ] || die "--heat-secs and --cool-secs must be at least 60"
  [ "$HEAT_SECS" -le 1800 ] && [ "$COOL_SECS" -le 1800 ] || die "--heat-secs and --cool-secs must be at most 1800"
fi

if [ "$MODE" = active ] && [ "$YES" != 1 ]; then
  echo "verify-pod: 'active' switches the bed sides on, heats and cools them and changes the LED" >&2
  echo "brightness before restoring everything. Run it only with the owner's approval, as:" >&2
  echo "  $0 active --yes" >&2
  exit 2
fi

command -v python3 >/dev/null 2>&1 || die "python3 is needed on this machine"
[ -x "$HUB" ] || die "hub wrapper not found or not executable: $HUB"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/verify-pod.XXXXXX") || die "mktemp failed"
RESULTS=$TMP/results.log
: > "$RESULTS"

# ------------------------------------------------------------------------------------------------
# Collector: runs on the hub as "sh -s -- <mode> <log window s> <since epoch> <nats mode>".
# It only reads: HTTP GET on free-sleep and the NATS monitor, systemctl show, journalctl, stat,
# and JetStream "get last message" requests. Raw piezo/capsense/pressure payloads stay on the hub.
# ------------------------------------------------------------------------------------------------
cat > "$TMP/remote.sh" <<'VP_REMOTE_EOF'
main() {
MODE=${1:-full}; WIN=${2:-1200}; SINCE=${3:-0}; NATSMODE=${4:-auto}
PATH=$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
API=http://127.0.0.1:3000
NHTTP=http://127.0.0.1:8222
now=$(date +%s)
case $WIN in ''|*[!0-9]*) WIN=1200 ;; esac
case $SINCE in ''|*[!0-9]*|0) SINCE=$now ;; esac

sec() { printf '\n@@@ %s\n' "$1"; }
jr() { journalctl --no-pager -o short-unix "$@" 2>/dev/null; }
jrb() { journalctl -b --no-pager -o short-unix "$@" 2>/dev/null; }   # current boot only
pick() {  # first loaded unit of the candidates, preferring an active one; aliases resolved to the real name
  found=
  for u in "$@"; do
    [ "$(systemctl show "$u.service" -p LoadState --value 2>/dev/null)" = loaded ] || continue
    id=$(systemctl show "$u.service" -p Id --value 2>/dev/null)
    id=${id%.service}
    [ -n "$id" ] || id=$u
    [ -n "$found" ] || found=$id
    if [ "$(systemctl show "$u.service" -p ActiveState --value 2>/dev/null)" = active ]; then found=$id; break; fi
  done
  printf '%s' "$found"
}
api() {
  sec "api.$1"
  curl -s -m 12 -w '\n@@http=%{http_code} time=%{time_total}\n' "$API$2" 2>/dev/null || echo "@@curl_exit=$?"
}
natsget() {  # subjects...: newest stored message of each subject, one "subject<TAB>json" line each
  m=$NATSMODE
  if [ "$m" = auto ]; then
    if command -v python3 >/dev/null 2>&1 && python3 -B -c 'import socket, re' 2>/dev/null; then m=py
    elif [ -x /home/dac/venv/bin/python ] && LD_LIBRARY_PATH=/opt/eight-compat/lib /home/dac/venv/bin/python -B -c 'import socket, re' 2>/dev/null; then m=venv
    elif [ -n "$NATS_BIN" ]; then m=cli
    else m=none; fi
  fi
  echo "@@natsmode=$m"
  case $m in
  py)   python3 -B -c "$NATS_PY" "$@" ;;
  venv) LD_LIBRARY_PATH=/opt/eight-compat/lib /home/dac/venv/bin/python -B -c "$NATS_PY" "$@" ;;   # free-sleep's own Python
  cli)
    if [ -z "$NATS_BIN" ]; then echo "@@error=nats CLI not found"; return; fi
    T=/tmp/verify-pod-nats
    mkdir -p "$T"
    for s in "$@"; do
      case $s in
        raw.sens.piezo|raw.sens.capsense|raw.sens.lps) strip='s/"data": *"[^"]*"/"data":""/' ;;
        *) strip='' ;;
      esac
      printf '%s\t' "$s"
      HOME=$T XDG_CONFIG_HOME=$T/.config "$NATS_BIN" -s nats://127.0.0.1:4222 request --raw '$JS.API.STREAM.MSG.GET.raw' "{\"last_by_subj\":\"$s\"}" 2>/dev/null | tr -d '\r\n' | sed "$strip"
      echo
    done
    ;;
  esac
}
# JetStream "get last message by subject" over a plain NATS connection; payloads of the raw
# biometric subjects are dropped before anything is printed.
NATS_PY=$(cat <<'VP_NATS_PY_EOF'
import os, re, socket, sys
subs = sys.argv[1:]
private = ('raw.sens.piezo', 'raw.sens.capsense', 'raw.sens.lps')
inbox = '_INBOX.vp%d' % os.getpid()
try:
    s = socket.create_connection(('127.0.0.1', 4222), timeout=4)
    f = s.makefile('rwb')
    f.readline()
    f.write(('CONNECT {"verbose":false,"pedantic":false,"name":"verify-pod"}\r\nSUB %s.* 1\r\n' % inbox).encode())
    for i, subj in enumerate(subs):
        body = ('{"last_by_subj":"%s"}' % subj).encode()
        f.write(('PUB $JS.API.STREAM.MSG.GET.raw %s.%d %d\r\n' % (inbox, i, len(body))).encode() + body + b'\r\n')
    f.flush()
    n = 0
    while n < len(subs):
        line = f.readline()
        if not line:
            break
        if line.startswith(b'MSG '):
            p = line.split()
            size = int(p[-1])
            data = f.read(size + 2)[:size]
            subj = subs[int(p[1].rsplit(b'.', 1)[1])]
            if subj in private:
                data = re.sub(br'"data":"[^"]*"', b'"data":""', data)
            sys.stdout.write(subj + '\t' + data.decode('ascii', 'replace').replace('\n', ' ') + '\n')
            n += 1
        elif line.startswith(b'PING'):
            f.write(b'PONG\r\n')
            f.flush()
        elif line.startswith(b'-ERR'):
            sys.stdout.write('@@error=' + line.decode('ascii', 'replace').strip() + '\n')
            break
except Exception as e:
    sys.stdout.write('@@error=%r\n' % (e,))
VP_NATS_PY_EOF
)

DATA=/persistent
if [ ! -d "$DATA/free-sleep-data" ] && [ -d /stock/root/persistent/free-sleep-data ]; then DATA=/stock/root/persistent; fi
NATS_BIN=
for c in "$(command -v nats 2>/dev/null)" /usr/bin/nats /usr/local/bin/nats /opt/eight/bin/nats /stock/root/usr/bin/nats; do
  if [ -n "$c" ] && [ -x "$c" ]; then NATS_BIN=$c; break; fi
done
U_FRANK=$(pick frank eight-frank stock-frank)
U_CAPY=$(pick capybara eight-capybara stock-capybara)
U_FS=$(pick free-sleep eight-free-sleep stock-free-sleep)
U_STREAM=$(pick free-sleep-stream eight-free-sleep-stream stock-free-sleep-stream)
U_NATS=$(pick nats-server eight-nats stock-nats nats)

sec meta
echo "now=$now"
echo "mode=$MODE"
echo "since=$SINCE"
echo "window=$WIN"
echo "kernel=$(uname -r)"
echo "uptime=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
echo "os=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
echo "data=$DATA"

sec uarts
# hardware address -> kernel name and device number; then what frank's own /dev names are
for d in /sys/class/tty/ttyS*; do
  [ -e "$d/device" ] || continue
  echo "port $(basename "$(readlink -f "$d/device")" | cut -d. -f1) ${d##*/} $(cat "$d/dev" 2>/dev/null)"
done
fp=$(pidof frankenfirmware 2>/dev/null | cut -d' ' -f1)
if [ -n "$fp" ]; then
  for n in 1 2; do echo "frank ttyS$n $(stat -c '%t:%T' "/proc/$fp/root/dev/ttyS$n" 2>/dev/null)"; done
  for fd in /proc/$fp/fd/*; do t=$(readlink "$fd" 2>/dev/null); case $t in /dev/tty*) echo "open $t" ;; esac; done
fi
sec units
for pair in "frank=$U_FRANK" "capybara=$U_CAPY" "free-sleep=$U_FS" "free-sleep-stream=$U_STREAM" "nats=$U_NATS"; do
  role=${pair%%=*}; u=${pair#*=}
  echo "## $role ${u:-NONE}"
  [ -z "$u" ] || systemctl show "$u.service" -p Id,LoadState,ActiveState,SubState,Result,NRestarts,MainPID,ActiveEnterTimestampMonotonic,InvocationID 2>/dev/null
done

api deviceStatus /api/deviceStatus

if [ "$MODE" = full ]; then
  api serverStatus /api/serverStatus
  api settings /api/settings
  api services /api/services
  api schedules /api/schedules
  api presence /api/metrics/presence

  # vitals: only the row count and the newest timestamp leave the hub
  sec vitals
  start=$(date -u -d "@$((now - 86400))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
  [ -z "$start" ] || curl -s -m 20 "$API/api/metrics/vitals?startTime=$start" 2>/dev/null | tr ',{' '\n\n' | awk '/"timestamp"/ {n++; last=$0} END {print "rows24h=" n+0; print "last=" last}'

  sec nats.healthz
  curl -s -m 5 "$NHTTP/healthz" 2>/dev/null; echo
  sec nats.jsz1
  echo "@@t=$(date +%s.%N)"
  curl -s -m 5 "$NHTTP/jsz?streams=true" 2>/dev/null; echo
fi

sec nats.msgs
if [ "$MODE" = full ]; then
  natsget raw.sens.piezo raw.sens.capsense raw.sens.lps raw.sens.bedtemp raw.sens.health raw.frz.temp raw.frz.therm raw.frz.water raw.frz.health raw.frz.cond
else
  natsget raw.frz.temp raw.frz.therm raw.frz.health raw.frz.water
fi

sec frank.events
if [ "$MODE" != full ] && [ -n "$U_FRANK" ]; then
  jrb -u "$U_FRANK" --since "@$SINCE" | grep -E 'dac_loop command|set target temp|set heat state|set_side|tec\[|pump\[|\[priming\]|alarm|\]: (ERR|FTL):' | grep -v 'Device ID' | cut -c1-320 | tail -n 400
fi

if [ "$MODE" = full ]; then
  sec frank.marks
  INV=
  [ -z "$U_FRANK" ] || INV=$(systemctl show "$U_FRANK.service" -p InvocationID --value 2>/dev/null)
  if [ -n "$INV" ]; then
    jr _SYSTEMD_INVOCATION_ID="$INV" | grep -v 'Device ID' | awk '
      /\[frozen\] state: /            { m["state.frozen"] = $0 }
      /\[sensor\] state: /            { m["state.sensor"] = $0 }
      /current frozen FW version/     { m["fw.frozen"] = $0 }
      /current sensor FW version/     { m["fw.sensor"] = $0 }
      /\[frozen\] -> FW: /            { m["last.frozen.fw"] = $0 }
      /\[sensor\] -> FW: /            { m["last.sensor.fw"] = $0 }
      /\[frozen\] -> BL: /            { m["last.frozen.bl"] = $0 }
      /\[sensor\] -> BL: /            { m["last.sensor.bl"] = $0 }
      /-> FW: temps L=/               { m["temps"] = $0 }
      /\[temps\] [0-9]+ reads failed/ { m["tempreads"] = $0 }
      /-> FW: water /                 { m["water"] = $0 }
      /needs priming/                 { m["needsprime"] = $0 }
      /\[capwater\]/                  { m["capwater"] = $0 }
      /\[Bedtemp\]/                   { m["bedtemp"] = $0 }
      /\[ambient\] temp/              { m["ambient"] = $0 }
      /\[sampling\] avg rates/        { m["sampling"] = $0 }
      /\[sysi\] cover: /              { l = $0; gsub(/"[^"]*"/, "(label)", l); m["cover"] = l }
      /SENSOR_UP:/                    { m["sensor_up"] = $0 }
      /FS_WRITE_FAIL:/                { m["fs_write_fail"] = $0 }
      /\[priming\] start \(/          { m["prime.start"] = $0 }
      /\[priming\] done/              { m["prime.done"] = $0 }
      /nats_worker\] successfully connected to jetstream/ { m["nats"] = $0 }
      END { for (k in m) print k "\t" substr(m[k], 1, 400) }'
  fi

  sec frank.levels
  [ -z "$U_FRANK" ] || jrb -u "$U_FRANK" --since "@$((now - WIN))" | sed -n 's/^[^:]*: \([A-Z][A-Z][A-Z]\):[0-9].*/\1/p' | sort | uniq -c
  sec frank.problems
  [ -z "$U_FRANK" ] || jrb -u "$U_FRANK" --since "@$((now - WIN))" | grep -E '\]: [A-Z]{3}:[0-9]' | grep -Ev '\]: (DBG|INF):' | grep -v 'Device ID' | cut -c1-320 | tail -n 80

  sec fs.problems
  [ -z "$U_FS" ] || jrb -u "$U_FS" --since "@$((now - WIN))" | grep -E '\| *(error|warn) *\|' | cut -c1-320 | tail -n 60
  sec fs.polls
  [ -z "$U_FS" ] || jrb -u "$U_FS" --since "@$((now - 30))" | grep -c 'Message sent successfully to sock | message: 14'

  sec stream.marks
  [ -z "$U_STREAM" ] || jrb -u "$U_STREAM" --since "@$((now - WIN))" | awk '
      /Process check - Processing piezo record/ { a = $0 }
      /Updated status successfully/             { b = $0 }
      /No new data, retrying/                   { c = $0; n++ }
      END { print "check\t" a; print "health\t" b; print "nodata\t" c; print "nodata_count\t" n + 0 }'
  sec fs.jobs
  # free-sleep starts Python itself for its daily sleep-analysis and calibration jobs: what it
  # started and what failed, in the current run of the service (they run once a day, so the
  # window of the other log checks misses them)
  if [ -n "$U_FS" ]; then
    inv=$(systemctl show "$U_FS.service" -p InvocationID --value 2>/dev/null)
    [ -z "$inv" ] || journalctl --no-pager -o short-unix "_SYSTEMD_INVOCATION_ID=$inv" 2>/dev/null | grep -E 'Executing: .*python|Execution error: Command failed' | cut -c1-320 | tail -n 40
  fi

  sec stream.problems
  [ -z "$U_STREAM" ] || jrb -u "$U_STREAM" --since "@$((now - WIN))" | grep -E '\| *(ERROR|CRITICAL) *\||Traceback' | cut -c1-320 | tail -n 60

  sec capy.levels
  [ -z "$U_CAPY" ] || jrb -u "$U_CAPY" --since "@$((now - WIN))" | sed -n 's/.*"Level":"\([A-Za-z]*\)".*/\1/p' | sort | uniq -c

  sec nats.problems
  [ -z "$U_NATS" ] || jrb -u "$U_NATS" --since "@$((now - WIN))" | grep -E '\[(ERR|FTL|WRN)\]' | cut -c1-320 | tail -n 40

  sec files
  for f in "$DATA/free-sleep-data/logs/free-sleep-stream.log" "$DATA/free-sleep-data/logs/free-sleep.log" "$DATA/free-sleep-data/free-sleep.db" "$DATA/free-sleep-data/free-sleep.db-wal" "$DATA/SEQNO.RAW"; do
    if [ -e "$f" ]; then stat -c '%n|%s|%Y' "$f"; fi
  done
  ls -1t "$DATA"/*.RAW 2>/dev/null | grep -v '/SEQNO\.RAW$' | head -n 1 | while read -r f; do echo "newest_raw=$(stat -c '%n|%s|%Y' "$f")"; done

  sleep 3
  sec nats.jsz2
  echo "@@t=$(date +%s.%N)"
  curl -s -m 5 "$NHTTP/jsz?streams=true" 2>/dev/null; echo
fi

sec end
echo "end=$(date +%s)"
}
main "$@" </dev/null
VP_REMOTE_EOF

# ------------------------------------------------------------------------------------------------
# Evaluator: parses a collector dump on the Mac and prints the check lines.
# ------------------------------------------------------------------------------------------------
cat > "$TMP/vp.py" <<'VP_PY_EOF'
import base64, calendar, glob, json, math, os, re, struct, sys

def emit(status, name, detail=''):
    sys.stdout.write('%-4s  %s%s\n' % (status, name, (': ' + detail) if detail else ''))

# ---- conversions (free-sleep: loadDeviceStatus.ts calculateTempInF, updateDeviceStatus.ts calculateLevelFromF)
def js_round(x):
    return int(math.floor(x + 0.5))

def level_to_f(level):
    return 83 if level == 0 else js_round(82.5 + level / 100.0 * 27.5)

def f_to_level(f):
    return js_round((f - 82.5) / 27.5 * 100.0)

def level_to_c(level):
    # frank's own mapping, from its "set target temp (L: <level>, <C>C)" log lines
    return 27.0 + (0.12 if level < 0 else 0.18) * level

def dur(s):
    s = int(max(0, s))
    if s < 120:
        return '%ds' % s
    if s < 7200:
        return '%dm%02ds' % (s // 60, s % 60)
    if s < 172800:
        return '%dh%02dm' % (s // 3600, s % 3600 // 60)
    return '%d days' % (s // 86400)

def iso_epoch(s):
    m = re.match(r'(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)(\.\d+)?\s*(Z|[+-]\d\d:?\d\d)?', s or '')
    if not m:
        return None
    t = calendar.timegm(tuple(int(m.group(i)) for i in range(1, 7))) + float(m.group(7) or 0)
    tz = m.group(8)
    if tz and tz != 'Z':
        off = int(tz[1:3]) * 3600 + int(tz[-2:]) * 60
        t -= off if tz[0] == '+' else -off
    return t

def g(obj, *path):
    for p in path:
        if isinstance(obj, dict) and p in obj:
            obj = obj[p]
        else:
            return None
    return obj

def num(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool)

# ---- minimal CBOR decoder (frank publishes its sensor records as CBOR maps)
def cbor(b, i=0):
    ib = b[i]; mt = ib >> 5; ai = ib & 31; i += 1
    if mt == 7:
        if ai == 20: return False, i
        if ai == 21: return True, i
        if ai in (22, 23): return None, i
        if ai == 24: return b[i], i + 1
        if ai == 25: return struct.unpack('>e', b[i:i + 2])[0], i + 2
        if ai == 26: return struct.unpack('>f', b[i:i + 4])[0], i + 4
        if ai == 27: return struct.unpack('>d', b[i:i + 8])[0], i + 8
        if ai == 31: return StopIteration, i
        return ai, i
    if ai < 24: n = ai
    elif ai == 24: n = b[i]; i += 1
    elif ai == 25: n = struct.unpack('>H', b[i:i + 2])[0]; i += 2
    elif ai == 26: n = struct.unpack('>I', b[i:i + 4])[0]; i += 4
    elif ai == 27: n = struct.unpack('>Q', b[i:i + 8])[0]; i += 8
    elif ai == 31: n = None
    else: raise ValueError('bad CBOR')
    if mt == 0: return n, i
    if mt == 1: return -1 - n, i
    if mt in (2, 3):
        if n is None:
            out = b''
            while b[i] != 0xff:
                c, i = cbor(b, i)
                out += c if isinstance(c, bytes) else c.encode()
            i += 1
        else:
            out = bytes(b[i:i + n]); i += n
        return (out if mt == 2 else out.decode('utf-8', 'replace')), i
    if mt == 4:
        out = []
        while n is None or len(out) < n:
            v, i = cbor(b, i)
            if v is StopIteration: break
            out.append(v)
        return out, i
    if mt == 5:
        out = {}
        while n is None or len(out) < n:
            k, i = cbor(b, i)
            if k is StopIteration: break
            v, i = cbor(b, i)
            out[k] = v
        return out, i
    return cbor(b, i)  # tag: return the tagged value

# ---- collector dump
JL = re.compile(r'(\d+(?:\.\d+)?) \S+ ([^:\[\s]+)(?:\[\d+\])?: (.*)$')
FL = re.compile(r'([A-Z]{3}):(\d+) \S+ [^|]*\|(.*)$')

def jparse(line):
    m = JL.match(line)
    return (float(m.group(1)), m.group(2), m.group(3)) if m else None

def frank_text(msg):
    m = FL.match(msg)
    return (m.group(1), m.group(3)) if m else (None, msg)

class Dump(object):
    def __init__(self, path):
        self.sec = {}
        cur = None
        with open(path, 'r', errors='replace') as f:
            for line in f:
                line = line.rstrip('\r\n')
                if line.startswith('@@@ '):
                    cur = line[4:].strip()
                    self.sec[cur] = []
                elif cur is not None:
                    self.sec[cur].append(line)
        self.meta = {}
        for l in self.sec.get('meta', []):
            if '=' in l:
                k, v = l.split('=', 1)
                self.meta[k] = v
        try:
            self.now = float(self.meta.get('now', ''))
        except ValueError:
            self.now = 0.0

    def lines(self, name):
        return [l for l in self.sec.get(name, []) if l.strip()]

    def api(self, name):
        lines = self.sec.get('api.' + name)
        if lines is None:
            return None, None, None
        code = None; secs = None; body = []
        for l in lines:
            m = re.match(r'@@http=(\d+) time=([0-9.]+)', l)
            if m:
                code = int(m.group(1)); secs = float(m.group(2))
            elif not l.startswith('@@'):
                body.append(l)
        text = '\n'.join(body).strip()
        data = None
        if text:
            try:
                data = json.loads(text)
            except ValueError:
                data = None
        return code, data, secs

    def units(self):
        out = {}; role = None
        for l in self.sec.get('units', []):
            if l.startswith('## '):
                p = l.split()
                role = p[1]
                out[role] = {'unit': None if len(p) < 3 or p[2] == 'NONE' else p[2]}
            elif role and '=' in l:
                k, v = l.split('=', 1)
                out[role][k] = v
        return out

    def journal(self, name):
        out = []
        for l in self.sec.get(name, []):
            p = jparse(l)
            if p:
                out.append(p)
        return out

    def marks(self):
        out = {}
        for l in self.sec.get('frank.marks', []):
            if '\t' not in l:
                continue
            k, rest = l.split('\t', 1)
            p = jparse(rest)
            if p:
                out[k] = (p[0], frank_text(p[2])[1])
        return out

    def nats(self):
        mode = None; err = None; msgs = {}
        for l in self.sec.get('nats.msgs', []):
            if l.startswith('@@natsmode='):
                mode = l.split('=', 1)[1]
            elif l.startswith('@@error='):
                err = l.split('=', 1)[1]
            elif '\t' in l:
                subj, js = l.split('\t', 1)
                ent = {'time': None, 'seq': None, 'value': None, 'error': None}
                msgs[subj] = ent
                try:
                    m = json.loads(js)
                except ValueError:
                    ent['error'] = 'no reply'
                    continue
                mm = m.get('message') if isinstance(m, dict) else None
                if not mm:
                    ent['error'] = g(m, 'error', 'description') or 'no message'
                    continue
                ent['time'] = iso_epoch(mm.get('time'))
                ent['seq'] = mm.get('seq')
                if mm.get('data'):
                    try:
                        ent['value'] = cbor(base64.b64decode(mm['data']))[0]
                    except Exception:
                        ent['error'] = 'payload is not CBOR'
        return mode, err, msgs

    def jsz(self, n):
        lines = self.sec.get('nats.jsz%d' % n)
        if not lines:
            return None, None
        t = None; body = []
        for l in lines:
            if l.startswith('@@t='):
                m = re.match(r'[0-9]+(\.[0-9]+)?', l[4:])
                t = float(m.group(0)) if m else None
            else:
                body.append(l)
        try:
            j = json.loads('\n'.join(body))
        except ValueError:
            return t, None
        for acc in j.get('account_details') or []:
            for st in acc.get('stream_detail') or []:
                if st.get('name') == 'raw':
                    return t, st.get('state') or {}
        return t, None

def device_status(d):
    code, ds, secs = d.api('deviceStatus')
    if code == 200 and isinstance(ds, dict) and isinstance(ds.get('left'), dict) and isinstance(ds.get('right'), dict):
        return ds
    return None

def fresh(d, msgs, subj, maxage=90):
    e = msgs.get(subj)
    if e and isinstance(e.get('value'), dict) and e.get('time') and d.now - e['time'] <= maxage:
        return e['value']
    return None

def mcu_checks(d):
    """[(status, name, detail)] for the two MCUs, from frank's journal (current service invocation)."""
    out = []
    # frank opens /dev/ttyS1 (frozen) and /dev/ttyS2 (sensor) by name; on Debian the kernel may give
    # those names to other ports (eight-uart-pin corrects that for frank). Wrong ports make frank
    # write one MCU's firmware onto the other.
    ports = {}; seen = {}; opened = []
    for l in d.lines('uarts'):
        w = l.split()
        if w[0] == 'port' and len(w) == 4 and ':' in w[3]:
            ports[w[1]] = (w[2], '%x:%x' % tuple(int(x) for x in w[3].split(':')))
        elif w[0] == 'frank' and len(w) == 3:
            seen[w[1]] = w[2]
        elif w[0] == 'open' and len(w) == 2:
            opened.append(w[1])
    name = 'frank talks to the right serial ports'
    want = (('ttyS1', '11003000', 'frozen'), ('ttyS2', '11004000', 'sensor'))
    if not seen:
        out.append(('SKIP', name, 'frank is not running'))
    else:
        bad = []; txt = []
        for tty, addr, mcu in want:
            k = ports.get(addr)
            if not k:
                bad.append('no serial port at %s' % addr)
            elif seen.get(tty) != k[1]:
                bad.append("frank's /dev/%s is device %s, the %s MCU port %s is %s (%s)" % (tty, seen.get(tty), mcu, addr, k[1], k[0]))
            else:
                txt.append("%s = %s (%s MCU, kernel name %s)" % (tty, addr, mcu, k[0]))
        for tty, addr, mcu in want:
            if '/dev/' + tty not in opened:
                bad.append('frank has /dev/%s not open' % tty)
        out.append(('FAIL', name, '; '.join(bad)) if bad else ('PASS', name, '; '.join(txt)))
    marks = d.marks()
    u = d.units().get('frank', {})
    try:
        frank_up = float(d.meta.get('uptime', 0)) - int(u.get('ActiveEnterTimestampMonotonic', 0)) / 1e6
    except ValueError:
        frank_up = 0
    # both MCUs log a burst when frank starts and then a status block every 5 min (the frozen
    # MCU every 30 s while a side is on), so a firmware line must be younger than 6 min
    for mcu, limit in (('frozen', 360), ('sensor', 360)):
        name = 'MCU %s in firmware state' % mcu
        st = marks.get('state.' + mcu)
        fw = marks.get('last.%s.fw' % mcu)
        bl = marks.get('last.%s.bl' % mcu)
        ver = marks.get('fw.' + mcu)
        vtxt = ''
        if ver:
            m = re.search(r'FW version: (\S+)', ver[1])
            vtxt = ', firmware %s' % m.group(1) if m else ''
        state = None
        if st:
            m = re.search(r'state: (\S+) -> (\S+)', st[1])
            state = m.group(2) if m else None
        if not marks:
            out.append(('FAIL' if u.get('unit') else 'SKIP', name, 'no frank journal lines for the running service'))
        elif state is not None and state != 'firmware':
            out.append(('FAIL', name, 'frank reports state "%s" since %s ago' % (state, dur(d.now - st[0]))))
        elif fw is None:
            if frank_up < limit:
                out.append(('WARN', name, 'no firmware output yet, frank started %s ago' % dur(frank_up)))
            else:
                out.append(('FAIL', name, 'no "[%s] -> FW:" line since frank started %s ago' % (mcu, dur(frank_up))))
        elif bl and bl[0] > fw[0] and (not st or bl[0] > st[0]):
            out.append(('FAIL', name, 'bootloader output is newer than firmware output'))
        elif d.now - fw[0] > limit:
            out.append(('FAIL', name, 'last "[%s] -> FW:" line is %s old (limit %ds)' % (mcu, dur(d.now - fw[0]), limit)))
        else:
            how = ('state -> firmware %s ago' % dur(d.now - st[0])) if state else 'no state line in the journal'
            out.append(('PASS', name, '%s, last firmware line %s ago%s' % (how, dur(d.now - fw[0]), vtxt)))
    return out

def squash(text):
    return re.sub(r'0x[0-9a-fA-F]+|-?\d+(\.\d+)?', 'N', text)

def top(lines, n=4):
    seen = {}
    for l in lines:
        k = squash(l)
        seen.setdefault(k, [0, l])
        seen[k][0] += 1
    items = sorted(seen.values(), key=lambda x: -x[0])
    return '; '.join('%dx "%s"' % (c, l[:110]) for c, l in items[:n]) + (' ...' if len(items) > n else '')

# ---- passive -------------------------------------------------------------------------------------
def cmd_passive(path, log_mins):
    d = Dump(path)
    now = d.now
    units = d.units()
    marks = d.marks()
    mode, nerr, msgs = d.nats()
    try:
        up = float(d.meta.get('uptime', 0))
    except ValueError:
        up = 0.0

    emit('INFO', 'hub', 'kernel %s, %s, up %s, data in %s' % (d.meta.get('kernel', '?'), d.meta.get('os') or 'unknown OS', dur(up), d.meta.get('data', '?')))
    m = re.match(r'end=(\d+)', ' '.join(d.lines('end')))
    if m:
        skew = abs(os.path.getmtime(path) - int(m.group(1)))
        emit('PASS' if skew < 60 else 'WARN', 'hub clock', 'differs from this machine by about %.0fs' % skew)

    # services
    def unit_up(role):
        try:
            return up - int(units.get(role, {}).get('ActiveEnterTimestampMonotonic', 0)) / 1e6
        except ValueError:
            return 0
    for role in ('frank', 'capybara', 'free-sleep', 'free-sleep-stream', 'nats'):
        u = units.get(role, {})
        name = 'service %s' % role
        if not u.get('unit'):
            emit('FAIL', name, 'no such unit is loaded (stock, eight-* and stock-* names tried)')
            continue
        ok = u.get('ActiveState') == 'active' and u.get('SubState') == 'running'
        emit('PASS' if ok else 'FAIL', '%s (%s.service)' % (name, u['unit']), '%s/%s, up %s, restarts %s, result %s' % (
            u.get('ActiveState'), u.get('SubState'), dur(unit_up(role)), u.get('NRestarts', '?'), u.get('Result', '?')))
        if u.get('NRestarts', '0') not in ('0', ''):
            emit('WARN', '%s restarts' % name, 'systemd restarted it %s time(s) since boot' % u.get('NRestarts'))

    young = ['%s %s' % (r, dur(unit_up(r))) for r in ('frank', 'capybara', 'free-sleep', 'free-sleep-stream', 'nats') if units.get(r, {}).get('unit') and unit_up(r) < 180]
    if young:
        emit('WARN', 'services still settling', 'started less than 3 min ago: %s; periodic values and the biometrics stream need a few minutes, re-run then' % ', '.join(young))

    # MCUs
    for st, name, detail in mcu_checks(d):
        emit(st, name, detail)
    cv = marks.get('cover')
    if cv:
        emit('PASS' if '(connected)' in cv[1] else 'FAIL', 'cover (sensor MCU) connected', 'frank: "%s" %s ago' % (cv[1].replace('[sysi] ', ''), dur(now - cv[0])))
    su = marks.get('sensor_up')
    if su:
        m = re.search(r'SENSOR_UP: (\d+)', su[1])
        if m:
            emit('PASS' if m.group(1) == '1' else 'FAIL', 'frank SENSOR_UP', '%s (%s ago)' % (m.group(1), dur(now - su[0])))

    # API
    code, ds, secs = d.api('deviceStatus')
    ds_ok = device_status(d)
    if ds_ok is None:
        emit('FAIL', 'GET /api/deviceStatus', 'HTTP %s%s' % (code if code else 'no answer', '' if ds is None else ', unexpected body'))
    else:
        emit('PASS', 'GET /api/deviceStatus', 'HTTP 200 in %.0f ms; free-sleep %s (%s), hub "%s", cover "%s", wifi %s%%' % (
            (secs or 0) * 1000, g(ds, 'freeSleep', 'version'), g(ds, 'freeSleep', 'branch'), ds.get('hubVersion'), ds.get('coverVersion'), ds.get('wifiStrength')))
        missing = []
        for side in ('left', 'right'):
            for k in ('currentTemperatureLevel', 'currentTemperatureF', 'targetTemperatureF', 'secondsRemaining', 'isOn', 'isAlarmVibrating'):
                if k not in ds[side]:
                    missing.append('%s.%s' % (side, k))
        for k in ('waterLevel', 'isPriming', 'settings', 'coverVersion', 'hubVersion'):
            if k not in ds:
                missing.append(k)
        for k in ('v', 'gainLeft', 'gainRight', 'ledBrightness'):
            if g(ds, 'settings', k) is None:
                missing.append('settings.' + k)
        emit('FAIL' if missing else 'PASS', 'deviceStatus fields from frank', ('missing: ' + ', '.join(missing)) if missing else
             'all present; settings %s' % json.dumps(ds.get('settings'), separators=(',', ':')))
        cver = ds.get('coverVersion')
        emit('PASS' if cver and cver != 'Version not found' else 'FAIL', 'cover hardware label read by frank', 'coverVersion "%s"' % cver)

    code, ss, secs = d.api('serverStatus')
    if code != 200 or not isinstance(ss, dict):
        emit('FAIL', 'GET /api/serverStatus', 'HTTP %s' % (code if code else 'no answer'))
        ss = {}
    else:
        fm = ss.get('frankenMonitor') or {}
        age = None
        if fm.get('timestamp'):
            t = iso_epoch(fm['timestamp'])
            age = now - t if t else None
        ok = g(ss, 'franken', 'status') == 'healthy' and fm.get('status') == 'healthy' and age is not None and age <= 20
        emit('PASS' if ok else 'FAIL', 'free-sleep <-> frank socket (serverStatus)', 'franken %s, frankenMonitor %s, last DEVICE_STATUS poll %s ago%s' % (
            g(ss, 'franken', 'status'), fm.get('status'), 'unknown' if age is None else '%.0fs' % max(age, 0),
            (' (%s)' % fm.get('message')) if fm.get('message') else ''))
        core = ('express', 'database', 'jobs', 'logger', 'systemDate', 'alarmSchedule', 'powerSchedule', 'primeSchedule', 'rebootSchedule', 'temperatureSchedule')
        bad = ['%s=%s%s' % (k, g(ss, k, 'status'), (' (%s)' % g(ss, k, 'message')) if g(ss, k, 'message') else '') for k in core if g(ss, k, 'status') != 'healthy']
        emit('FAIL' if bad else 'PASS', 'free-sleep server components', ', '.join(bad) if bad else '%d core components healthy' % len(core))
        soft = [k for k in ss if k not in core and k not in ('franken', 'frankenMonitor', 'biometricsStream') and g(ss, k, 'status') == 'failed']
        if soft:
            emit('WARN', 'free-sleep biometrics jobs', 'failed: ' + ', '.join('%s (%s)' % (k, g(ss, k, 'message')) for k in soft))

    # temperatures
    frz = fresh(d, msgs, 'raw.frz.temp')
    bed = fresh(d, msgs, 'raw.sens.bedtemp')
    if ds_ok:
        for side in ('left', 'right'):
            sd = ds[side]
            lv, cf, tf = sd.get('currentTemperatureLevel'), sd.get('currentTemperatureF'), sd.get('targetTemperatureF')
            ok = num(lv) and num(cf) and num(tf) and -100 <= lv <= 100 and 55 <= cf <= 110 and 55 <= tf <= 110
            detail = 'level %s = %s F (about %.1f C), target %s F, %s' % (lv, cf, level_to_c(lv) if num(lv) else float('nan'), tf,
                     ('on, %s left' % dur(sd.get('secondsRemaining') or 0)) if sd.get('isOn') else 'off')
            emit('PASS' if ok else 'FAIL', '%s side temperature (API)' % side, detail)
    if frz:
        for side in ('left', 'right'):
            v = frz.get(side)
            c = v / 100.0 if num(v) else None
            ok = c is not None and 5 <= c <= 48
            detail = '%.2f C' % c if c is not None else 'no value'
            emit('PASS' if ok else 'FAIL', '%s side water temperature (frozen MCU)' % side, detail + ' (plausible range 5..48 C)')
            lv = g(ds_ok or {}, side, 'currentTemperatureLevel')
            if ok and num(lv) and -100 < lv < 100:
                diff = c - level_to_c(lv)
                emit('PASS' if abs(diff) <= 2.0 else 'WARN', '%s side level matches water sensor' % side, 'level %s = %.1f C by frank\'s scale, sensor %.2f C (difference %+.1f C)' % (lv, level_to_c(lv), c, diff))
        amb, hs = frz.get('amb'), frz.get('hs')
        ok = num(amb) and num(hs) and 0 <= amb / 100.0 <= 45 and 0 <= hs / 100.0 <= 80
        emit('PASS' if ok else 'FAIL', 'hub ambient and heatsink temperature (frozen MCU)', 'ambient %s C, heatsink %s C' % (
            '%.2f' % (amb / 100.0) if num(amb) else '?', '%.2f' % (hs / 100.0) if num(hs) else '?'))
    elif 'temps' in marks and now - marks['temps'][0] <= 420:
        m = re.search(r'temps L=([-0-9.]+) R=([-0-9.]+) amb=([-0-9.]+) hs=([-0-9.]+)', marks['temps'][1])
        if m:
            l, r, amb, hs = (float(x) for x in m.groups())
            ok = 5 <= l <= 48 and 5 <= r <= 48 and 0 <= amb <= 45 and 0 <= hs <= 80
            emit('PASS' if ok else 'FAIL', 'water temperatures (frank journal)', 'left %.2f C, right %.2f C, ambient %.2f C, heatsink %.2f C, %s ago' % (l, r, amb, hs, dur(now - marks['temps'][0])))
    else:
        emit('SKIP', 'water temperatures (frozen MCU)', 'no raw.frz.temp message and no recent "temps" journal line')
    tr = marks.get('tempreads')
    if tr:
        m = re.search(r'(\d+) reads failed out of (\d+)', tr[1])
        if m:
            bad, tot = int(m.group(1)), int(m.group(2))
            st = 'PASS' if bad == 0 else ('WARN' if bad * 100 <= tot else 'FAIL')
            emit(st, 'frozen MCU temperature sensor reads', '%d of %d reads failed (%s ago)' % (bad, tot, dur(now - tr[0])))
    if bed:
        for side in ('left', 'right'):
            cells = [(k, g(bed, side, k)) for k in ('side', 'out', 'cen', 'in')]
            ok = all(num(v) and 5 <= v / 100.0 <= 50 for k, v in cells)
            emit('PASS' if ok else 'FAIL', '%s side bed temperature sensors (cover)' % side, ', '.join('%s %s C' % (k, '%.2f' % (v / 100.0) if num(v) else '?') for k, v in cells))
        amb, hu, mcu = bed.get('amb'), bed.get('hu'), bed.get('mcu')
        ok = num(amb) and num(hu) and 0 <= amb / 100.0 <= 45 and 3 <= hu / 100.0 <= 97
        emit('PASS' if ok else 'FAIL', 'cover ambient temperature and humidity', 'ambient %s C, humidity %s %%, sensor MCU %s C' % (
            '%.2f' % (amb / 100.0) if num(amb) else '?', '%.1f' % (hu / 100.0) if num(hu) else '?', '%.1f' % (mcu / 100.0) if num(mcu) else '?'))
    elif 'bedtemp' in marks and now - marks['bedtemp'][0] <= 420:
        m = re.search(r'L\[(\d+)\] (\d+) (\d+) (\d+) R\[(\d+)\] (\d+) (\d+) (\d+) AMB (\d+) (\d+)%', marks['bedtemp'][1])
        if m:
            v = [int(x) for x in m.groups()]
            ok = all(5 <= x / 100.0 <= 50 for x in v[:8]) and 0 <= v[8] / 100.0 <= 45 and 3 <= v[9] <= 97
            emit('PASS' if ok else 'FAIL', 'bed temperature sensors (frank journal)', 'left %s, right %s (0.01 C), ambient %.2f C, humidity %d %%, %s ago' % (v[0:4], v[4:8], v[8] / 100.0, v[9], dur(now - marks['bedtemp'][0])))
    else:
        emit('SKIP', 'bed temperature sensors (cover)', 'no raw.sens.bedtemp message and no recent "[Bedtemp]" journal line')

    # water and priming
    wat = fresh(d, msgs, 'raw.frz.water')
    if ds_ok:
        wl = ds.get('waterLevel')
        emit('PASS' if str(wl).lower() == 'true' else 'FAIL', 'water level (API)', 'waterLevel "%s"' % wl)
    if wat:
        ok = wat.get('hasWater') in (1, True)
        emit('PASS' if ok else 'FAIL', 'water level (frozen MCU)', 'hasWater %s, capacitive level %s (valid %s)' % (wat.get('hasWater'),
             '%.3f' % wat['capLevel'] if num(wat.get('capLevel')) else '?', wat.get('capValid')))
    elif 'water' in marks:
        emit('PASS' if 'water full' in marks['water'][1] else 'WARN', 'water level (frank journal)', '"%s" %s ago' % (marks['water'][1].split('-> FW: ')[-1], dur(now - marks['water'][0])))
    if ds_ok or wat:
        api_p = bool(ds.get('isPriming')) if ds_ok else None
        mcu_p = (wat.get('isPriming') in (1, True)) if wat else None
        needs = wat.get('needsPriming') if wat else None
        last = ''
        if 'prime.done' in marks:
            last = ', last priming cycle finished %s ago' % dur(now - marks['prime.done'][0])
        if api_p or mcu_p:
            emit('WARN', 'priming state', 'a priming cycle is running (API isPriming %s, MCU %s); the TECs are locked for about 11 min, re-run afterwards' % (api_p, mcu_p))
        elif needs not in (None, 0, False):
            emit('WARN', 'priming state', 'not priming, but the frozen MCU reports needsPriming %s%s' % (needs, last))
        else:
            emit('PASS', 'priming state', 'not priming, needsPriming %s%s' % (needs if needs is not None else 'unknown', last))

    # sensor data freshness
    hz = ' '.join(d.lines('nats.healthz'))
    emit('PASS' if '"ok"' in hz else 'FAIL', 'NATS server health', hz[:80] or 'no answer on 127.0.0.1:8222/healthz')
    t1, s1 = d.jsz(1)
    t2, s2 = d.jsz(2)
    if s1 and s2 and t1 and t2 and t2 > t1:
        adv = (s2.get('last_seq') or 0) - (s1.get('last_seq') or 0)
        lt = iso_epoch(s2.get('last_ts'))
        age = t2 - lt if lt else None
        ok = adv > 0 and age is not None and age <= 5
        emit('PASS' if ok else 'FAIL', 'JetStream stream "raw" receiving sensor records', '+%d messages in %.1fs (%.1f/s), newest %s old, %s stored, %s consumers' % (
            adv, t2 - t1, adv / (t2 - t1), '?' if age is None else '%.1fs' % max(age, 0), s2.get('messages'), s2.get('consumer_count')))
    else:
        emit('FAIL', 'JetStream stream "raw" receiving sensor records', 'stream "raw" not found in the NATS monitor output')
    subjects = (
        ('raw.sens.piezo', 10, 'piezo (heart/breathing) 1/s, sensor MCU'),
        ('raw.sens.capsense', 10, 'capacitive presence 2/s, sensor MCU'),
        ('raw.sens.lps', 10, 'pressure 1/s, sensor MCU'),
        ('raw.sens.bedtemp', 45, 'bed temperature 1/10s, sensor MCU'),
        ('raw.sens.health', 180, 'sensor MCU health 1/min'),
        ('raw.frz.temp', 45, 'water/ambient/heatsink temperature 1/10s, frozen MCU'),
        ('raw.frz.therm', 45, 'thermostat state 1/10s, frozen MCU'),
        ('raw.frz.water', 45, 'water level 1/10s, frozen MCU'),
        ('raw.frz.health', 45, 'pumps and fans 1/10s, frozen MCU'),
        ('raw.frz.cond', 180, 'condensation sensor 1/min, frozen MCU'),
    )
    if mode in (None, 'none'):
        emit('SKIP', 'per-subject sensor records', 'no way to read JetStream messages on the hub (no usable python3 and no nats CLI)')
    elif nerr and not msgs:
        emit('FAIL', 'per-subject sensor records', 'reading from NATS on 127.0.0.1:4222 failed (%s mode): %s' % (mode, nerr))
    else:
        for subj, limit, what in subjects:
            e = msgs.get(subj)
            name = 'sensor records %s' % subj
            if not e or e.get('time') is None:
                emit('FAIL', name, '%s: %s' % (what, (e or {}).get('error') or 'no reply'))
            else:
                age = now - e['time']
                emit('PASS' if age <= limit else 'FAIL', name, 'newest %.0fs old (limit %ds), seq %s; %s' % (max(age, 0), limit, e.get('seq'), what))
    th = fresh(d, msgs, 'raw.frz.therm')
    he = fresh(d, msgs, 'raw.frz.health')
    if th and he:
        emit('INFO', 'thermal state (frozen MCU)', '; '.join('%s: target %.2f C, power %+.2f, %s, pump %s rpm' % (
            s, g(th, s, 'target') or 0, g(th, s, 'power') or 0, 'enabled' if g(th, s, 'enabled') else 'disabled', g(he, s, 'pump', 'rpm')) for s in ('left', 'right')) +
            '; fans %s/%s rpm' % (g(he, 'fan', 'top', 'rpm'), g(he, 'fan', 'bottom', 'rpm')))
    sm = marks.get('sampling')
    frank_up = unit_up('frank')
    if sm:
        m = re.search(r'avg rates ([0-9.]+)Hz/([0-9.]+)Hz', sm[1])
        if m:
            a, b = float(m.group(1)), float(m.group(2))
            ok = 450 <= a <= 550 and 450 <= b <= 550 and now - sm[0] <= 900
            emit('PASS' if ok else 'FAIL', 'piezo sampling rate (sensor MCU)', '%.2f Hz / %.2f Hz (expected about 500), reported %s ago' % (a, b, dur(now - sm[0])))
    elif frank_up > 900 and units.get('frank', {}).get('unit'):
        emit('WARN', 'piezo sampling rate (sensor MCU)', 'no "[sampling] avg rates" line since frank started %s ago' % dur(frank_up))

    code, sv, _ = d.api('services')
    bio_enabled = g(sv, 'biometrics', 'enabled') if isinstance(sv, dict) else None
    bs = ss.get('biometricsStream') or {}
    stream_up = unit_up('free-sleep-stream')
    if bio_enabled is False:
        emit('SKIP', 'biometrics stream', 'biometrics is disabled in free-sleep (GET /api/services)')
    else:
        t = iso_epoch(bs.get('timestamp'))
        age = now - t if t else None
        if bs.get('status') == 'healthy' and age is not None and age <= 180:
            emit('PASS', 'biometrics stream health (serverStatus)', 'healthy, heartbeat %.0fs ago (sent every 60 piezo records)' % max(age, 0))
        elif stream_up < 150:
            emit('WARN', 'biometrics stream health (serverStatus)', 'status %s, free-sleep-stream started only %s ago' % (bs.get('status'), dur(stream_up)))
        else:
            emit('FAIL', 'biometrics stream health (serverStatus)', 'status %s, heartbeat %s ago %s' % (bs.get('status'), 'never' if age is None else dur(age), bs.get('message') or ''))
        smarks = {}
        for l in d.sec.get('stream.marks', []):
            if '\t' in l:
                k, v = l.split('\t', 1)
                smarks[k] = v
        chk = jparse(smarks.get('check', ''))
        if chk and chk[0] < now - stream_up - 5:
            chk = None
        if chk:
            m = re.search(r'piezo record @ (\S+)', chk[2])
            rt = iso_epoch(m.group(1)) if m else None
            lag = chk[0] - rt if rt else None
            ok = lag is not None and abs(lag) <= 15 and now - chk[0] <= 420
            emit('PASS' if ok else 'FAIL', 'biometrics stream consuming piezo records', 'last "Process check" %s ago, record lag %s' % (dur(now - chk[0]), '?' if lag is None else '%.0fs' % lag))
        elif stream_up < 420:
            emit('SKIP', 'biometrics stream consuming piezo records', 'no "Process check" line yet (printed every 300 records), service up %s' % dur(stream_up))
        else:
            emit('FAIL', 'biometrics stream consuming piezo records', 'no "Process check" line in the last %d min' % log_mins)
        nod = jparse(smarks.get('nodata', ''))
        if nod and nod[0] < now - stream_up - 5:
            nod = None
        cnt = smarks.get('nodata_count', '0') if nod else '0'
        if nod and now - nod[0] <= 60:
            emit('FAIL', 'biometrics stream starved', '"No new data, retrying..." %s ago (%s times in %d min)' % (dur(now - nod[0]), cnt, log_mins))
        elif cnt not in ('0', ''):
            emit('WARN', 'biometrics stream starved', '"No new data, retrying..." %s times in the last %d min, last %s ago' % (cnt, log_mins, dur(now - nod[0]) if nod else '?'))
    files = {}
    for l in d.lines('files'):
        if l.startswith('newest_raw='):
            p = l[len('newest_raw='):].split('|')
            if len(p) == 3:
                emit('INFO', 'legacy RAW file', '%s, %s bytes, written %s ago (this firmware publishes to NATS instead)' % (os.path.basename(p[0]), p[1], dur(now - float(p[2]))))
        else:
            p = l.split('|')
            if len(p) == 3:
                files[os.path.basename(p[0])] = (int(p[1]), float(p[2]))
    if bio_enabled is not False and 'free-sleep-stream.log' in files:
        age = now - files['free-sleep-stream.log'][1]
        emit('PASS' if age <= 180 else 'FAIL', 'biometrics stream log file growing', 'free-sleep-stream.log written %s ago (%d bytes)' % (dur(age), files['free-sleep-stream.log'][0]))
    vit = dict(l.split('=', 1) for l in d.lines('vitals') if '=' in l)
    if vit:
        m = re.search(r'"timestamp":"([^"]+)"', vit.get('last', ''))
        emit('INFO', 'vitals rows (GET /api/metrics/vitals)', '%s rows in the last 24 h, newest %s (written by the biometrics stream while it detects somebody in bed)' % (vit.get('rows24h', '?'), m.group(1) if m else 'none'))
    code, pr, _ = d.api('presence')
    if isinstance(pr, dict):
        emit('INFO', 'presence (GET /api/metrics/presence)', ', '.join('%s %s' % (s, 'present' if g(pr, s, 'present') else 'empty') for s in ('left', 'right')))
    code, st, _ = d.api('settings')
    if isinstance(st, dict):
        pp = st.get('primePodDaily') or {}
        emit('INFO', 'free-sleep settings', 'time zone %s, daily prime %s at %s, daily reboot %s, away mode left %s right %s' % (
            st.get('timeZone'), 'on' if pp.get('enabled') else 'off', pp.get('time'), 'on' if st.get('rebootDaily') else 'off',
            g(st, 'left', 'awayMode'), g(st, 'right', 'awayMode')))

    # error lines
    lv = {}
    for l in d.lines('frank.levels'):
        p = l.split()
        if len(p) == 2:
            lv[p[1]] = int(p[0])
    errs = []; wrns = []
    for ts, ident, msg in d.journal('frank.problems'):
        level, text = frank_text(msg)
        if level == 'WRN':
            wrns.append(text)
        elif 'parseAlarmPattern' not in msg:
            errs.append('%s %s' % (level, text))
    if not units.get('frank', {}).get('unit'):
        emit('SKIP', 'frank error lines', 'no frank unit')
    elif errs:
        emit('FAIL', 'frank error lines (last %d min)' % log_mins, '%d line(s): %s' % (len(errs), top(errs)))
    else:
        emit('PASS', 'frank error lines (last %d min)' % log_mins, 'none; levels %s' % (', '.join('%s %d' % (k, lv[k]) for k in sorted(lv)) or 'no lines'))
    if wrns:
        emit('INFO', 'frank warnings (last %d min)' % log_mins, top(wrns))

    ferr = []; fben = []; fwarn = []
    for ts, ident, msg in d.journal('fs.problems'):
        if re.search(r'\| *warn *\|', msg):
            (ferr if 'Timed out waiting for Franken' in msg else fwarn).append(msg)
        elif 'Python stderr:' in msg or 'sudo /sbin/reboot' in msg:
            fben.append(msg)
        else:
            ferr.append(msg)
    strip = lambda m: re.sub(r'^\S+ \S+ UTC \| *', '', m)
    if not units.get('free-sleep', {}).get('unit'):
        emit('SKIP', 'free-sleep error lines', 'no free-sleep unit')
    elif ferr:
        emit('FAIL', 'free-sleep error lines (last %d min)' % log_mins, '%d line(s): %s' % (len(ferr), top([strip(m) for m in ferr])))
    else:
        polls = ' '.join(d.lines('fs.polls')) or '?'
        emit('PASS', 'free-sleep error lines (last %d min)' % log_mins, 'none; %s frank status polls logged in the last 30s' % polls)
    if fwarn or fben:
        emit('INFO', 'free-sleep other warn/error lines (last %d min)' % log_mins, top([strip(m) for m in fwarn + fben]))

    jobs = [strip(re.sub(r'\x1b\[[0-9;]*m', '', m)) for ts, ident, m in d.journal('fs.jobs')]
    jstart = [m for m in jobs if 'Executing: ' in m]
    jfail = [m for m in jobs if 'Execution error' in m]
    if not units.get('free-sleep', {}).get('unit'):
        pass
    elif jfail:
        emit('FAIL', 'free-sleep Python jobs (since free-sleep started)', '%d started, %d failed; last: %s' % (len(jstart), len(jfail), jfail[-1][:220]))
    elif jstart:
        emit('PASS', 'free-sleep Python jobs (since free-sleep started)', '%d started (sleep analysis, sensor calibration), none failed' % len(jstart))
    else:
        emit('INFO', 'free-sleep Python jobs', 'none has run since free-sleep started (they run once a day)')

    serr = []; sben = []
    for ts, ident, msg in d.journal('stream.problems'):
        if 'Traceback' in msg:
            continue
        (sben if 'cannot convert float NaN to integer' in msg else serr).append(re.sub(r'^\S+ \S+ UTC \| *', '', msg))
    if not units.get('free-sleep-stream', {}).get('unit'):
        emit('SKIP', 'free-sleep-stream error lines', 'no free-sleep-stream unit')
    elif serr:
        emit('FAIL', 'free-sleep-stream error lines (last %d min)' % log_mins, '%d line(s): %s' % (len(serr), top(serr)))
    elif sben:
        emit('WARN', 'free-sleep-stream error lines (last %d min)' % log_mins, 'only the known NaN glitch: %s' % top(sben))
    else:
        emit('PASS', 'free-sleep-stream error lines (last %d min)' % log_mins, 'none')

    nbad = []; nwrn = []
    for ts, ident, msg in d.journal('nats.problems'):
        (nwrn if '[WRN]' in msg else nbad).append(re.sub(r'^\[\d+\] \S+ \S+ ', '', msg))
    if not units.get('nats', {}).get('unit'):
        emit('SKIP', 'NATS error lines', 'no NATS unit')
    elif nbad:
        emit('FAIL', 'NATS error lines (last %d min)' % log_mins, '%d line(s): %s' % (len(nbad), top(nbad)))
    else:
        emit('PASS', 'NATS error lines (last %d min)' % log_mins, 'none' + ('; %d warning(s): %s' % (len(nwrn), top(nwrn, 2)) if nwrn else ''))
    cl = ['%s %s' % (p[1], p[0]) for p in (l.split() for l in d.lines('capy.levels')) if len(p) == 2]
    if cl:
        emit('INFO', 'capybara log levels (last %d min)' % log_mins, ', '.join(cl) + ' (its cloud/BLE warnings are normal when the pod is kept off the vendor cloud)')

# ---- active helpers ------------------------------------------------------------------------------
def cmd_dget(path, key):
    d = Dump(path)
    if key == 'now':
        if not d.now:
            sys.exit(1)
        print(int(d.now))
        return
    ds = device_status(d)
    if ds is None:
        sys.exit(1)
    if key == 'isPriming':
        print(1 if ds.get('isPriming') else 0)
    elif key == 'settings':
        s = ds.get('settings') or {}
        if any(not num(s.get(k)) for k in ('v', 'gainLeft', 'gainRight', 'ledBrightness')):
            sys.exit(1)
        print(json.dumps(dict((k, s[k]) for k in ('v', 'gainLeft', 'gainRight', 'ledBrightness')), separators=(',', ':')))
    else:
        side, k = key.split('.')
        sd = ds[side]
        if k == 'level':
            print(int(round(sd['currentTemperatureLevel'])))
        elif k == 'isOn':
            print(1 if sd['isOn'] else 0)
        elif k == 'rem':
            print(int(sd['secondsRemaining']))
        elif k == 'targetF':
            print(int(round(sd['targetTemperatureF'])))
        elif k == 'targetLevel':
            print(f_to_level(sd['targetTemperatureF']))
        elif k == 'vib':
            print(1 if sd.get('isAlarmVibrating') else 0)
        else:
            sys.exit(1)

def cmd_target(cur, direction, delta):
    cur = int(cur); delta = int(delta)
    t = cur + delta if direction == 'heat' else cur - delta
    t = max(-100, min(100, t))
    print(t if abs(t - cur) >= 15 else 'SKIP')

def cmd_lvl(level):
    level = int(level)
    print('%d F on the dial, about %.1f C water' % (level_to_f(level), level_to_c(level)))

def sample(d):
    mode, err, msgs = d.nats()
    return {
        't': d.now,
        'api': device_status(d),
        'frz': fresh(d, msgs, 'raw.frz.temp', 60),
        'therm': fresh(d, msgs, 'raw.frz.therm', 60),
        'health': fresh(d, msgs, 'raw.frz.health', 60),
        'water': fresh(d, msgs, 'raw.frz.water', 60),
        'events': [(ts, frank_text(msg)[1]) for ts, ident, msg in d.journal('frank.events')],
    }

def cmd_sample(path, side, t0, basepath):
    s = sample(Dump(path))
    b = sample(Dump(basepath))
    other = 'right' if side == 'left' else 'left'
    out = ['      t+%4ds' % max(0, s['t'] - float(t0))]
    if s['api']:
        a = s['api'][side]
        out.append('%s: level %s (%s F) %s, target %s F' % (side, a.get('currentTemperatureLevel'), a.get('currentTemperatureF'),
                   ('on %ss left' % a.get('secondsRemaining')) if a.get('isOn') else 'off', a.get('targetTemperatureF')))
    else:
        out.append('%s: no API answer' % side)
    if s['frz'] and num(s['frz'].get(side)):
        c = s['frz'][side] / 100.0
        delta = ''
        if b['frz'] and num(b['frz'].get(side)):
            delta = ' (%+.2f)' % (c - b['frz'][side] / 100.0)
        hs = s['frz'].get('hs')
        out.append('water %.2f C%s, heatsink %s C' % (c, delta, '%.1f' % (hs / 100.0) if num(hs) else '?'))
    if s['therm'] and isinstance(s['therm'].get(side), dict):
        t = s['therm'][side]
        out.append('TEC target %.2f C power %+.2f %s' % (t.get('target') or 0, t.get('power') or 0, 'enabled' if t.get('enabled') else 'disabled'))
    if s['health']:
        out.append('pump %s rpm, fans %s/%s' % (g(s['health'], side, 'pump', 'rpm'), g(s['health'], 'fan', 'top', 'rpm'), g(s['health'], 'fan', 'bottom', 'rpm')))
    if s['api']:
        o = s['api'][other]
        out.append('%s: level %s %s' % (other, o.get('currentTemperatureLevel'), 'on' if o.get('isOn') else 'off'))
    print(' | '.join(out))

def cmd_judge(pdir, side, direction, target, failsafe, min_levels, min_degc):
    target = int(target); failsafe = int(failsafe); min_levels = float(min_levels); min_degc = float(min_degc)
    other = 'right' if side == 'left' else 'left'
    sgn = 1 if direction == 'heat' else -1
    name = '%s %s' % (side, direction)
    ss = [sample(Dump(f)) for f in sorted(glob.glob(os.path.join(pdir, 'p*.dump')))]
    if not ss or not ss[0]['api']:
        emit('FAIL', name + ': samples', 'no baseline sample')
        return
    base = ss[0]
    t0 = base['t']
    later = [s for s in ss[1:] if s['api']]
    if not later:
        emit('FAIL', name + ': samples', 'no status sample after the commands were sent')
        return
    span = later[-1]['t'] - t0

    # 1. the commands show up in the status frank reports through free-sleep
    exp_f = level_to_f(target)
    ons = [bool(s['api'][side].get('isOn')) for s in later]
    tfs = [s['api'][side].get('targetTemperatureF') for s in later]
    rems = [s['api'][side].get('secondsRemaining') for s in later]
    ok = all(ons) and all(tf == exp_f for tf in tfs) and num(rems[-1]) and 0 < rems[-1] <= failsafe and (len(rems) < 2 or rems[-1] < rems[0])
    emit('PASS' if ok else 'FAIL', name + ': side on with the new target (API)', 'isOn %s in %d/%d samples, targetTemperatureF %s (level %d should read %d), secondsRemaining %s -> %s of %d' % (
        'true' if all(ons) else 'false', sum(ons), len(ons), tfs[-1], target, exp_f, rems[0], rems[-1], failsafe))

    # 2. frank logged the commands
    ev = []
    for s in reversed(ss):
        if s['events']:
            ev = [e for e in s['events'] if e[0] >= t0 - 1]
            break
    letter = 'L' if side == 'left' else 'R'
    got = None; on_for = None; mcu = None
    for ts, text in ev:
        m = re.search(r'set target temp \(%s: (-?\d+), ([0-9.]+)C\)' % letter, text)
        if m:
            got = (int(m.group(1)), float(m.group(2)))
        m = re.search(r'set heat state \(%s: (\w+) for (\d+)\)' % letter, text)
        if m:
            on_for = (m.group(1), int(m.group(2)))
        m = re.search(r'command set_side %s (\w+) \((\d+)\)' % side, text)
        if m:
            mcu = (m.group(1), int(m.group(2)) / 100.0)
    if not ev:
        emit('SKIP', name + ': commands in frank journal', 'no frank journal lines since the phase started')
    else:
        ok = got is not None and got[0] == target
        emit('PASS' if ok else 'FAIL', name + ': commands in frank journal', 'set target temp %s; heat state %s; frozen MCU set_side %s' % (
            ('level %d = %.2f C' % got) if got else 'not logged', ('%s for %ds' % on_for) if on_for else 'not logged',
            ('%s at %.2f C' % mcu) if mcu else 'not logged'))

    # 3. the TEC is driven in the right direction
    want = 'heat' if sgn > 0 else 'cool'
    powers = [g(s['therm'], side, 'power') for s in later if s['therm']]
    powers = [p for p in powers if num(p)]
    tecs = []
    for ts, text in ev:
        m = re.search(r'tec\[%s\] setting power (heat|cool) ([0-9.]+)W -> target power (heat|cool) ([0-9.]+)W' % side, text)
        if m:
            tecs.append((m.group(3), float(m.group(4))))
    if not powers and not tecs:
        emit('SKIP', name + ': TEC drive direction', 'no raw.frz.therm data and no tec[%s] journal lines' % side)
    else:
        th_ok = any(sgn * p > 0.1 for p in powers)
        tec_ok = any(mo == want and w >= 0.1 for mo, w in tecs)
        parts = []
        if powers:
            peak = max(powers, key=lambda p: sgn * p)
            tt = [g(s['therm'], side, 'target') for s in later if s['therm']]
            en = [bool(g(s['therm'], side, 'enabled')) for s in later if s['therm']]
            parts.append('frzTherm power peak %+.2f (heating is +, cooling is -), target %.2f C, enabled in %d/%d samples' % (peak, tt[-1] or 0, sum(en), len(en)))
        if tecs:
            parts.append('frank log: %d tec[%s] lines, last "%s %.1fW"' % (len(tecs), side, tecs[-1][0], tecs[-1][1]))
        emit('PASS' if (th_ok or tec_ok) else 'FAIL', name + ': TEC driven to %s' % want, '; '.join(parts))

    # 4. the water temperature follows (level reported by frank)
    # A side that was off has no flow: its sensor shows the water standing next to the heat
    # exchanger, which the other side's last phase warms or cools through the shared
    # heatsink (seen on the hub: 25.1 C standing, 21.7 C once the pump ran). Movement is
    # then measured from the first sample taken after the pump has run for SETTLE seconds.
    SETTLE = 35
    was_off = not base['api'][side].get('isOn')
    b_level = base['api'][side].get('currentTemperatureLevel')
    levels = [(s['t'] - t0, s['api'][side].get('currentTemperatureLevel')) for s in later]
    levels = [(t, l) for t, l in levels if num(l)]
    lnote = ''
    if was_off:
        st = [(t, l) for t, l in levels if t >= SETTLE]
        if len(st) >= 2:
            lnote = '; measured from %s after the start (the side was off: standing water read %s until the pump ran)' % (dur(st[0][0]), b_level)
            b_level = st[0][1]
            levels = st[1:]
    if num(b_level) and levels:
        best = max(sgn * (l - b_level) for t, l in levels)
        hit = [t for t, l in levels if sgn * (l - b_level) >= min_levels]
        emit('PASS' if best >= min_levels else 'FAIL', name + ': water temperature level moved', 'currentTemperatureLevel %s -> %s (best %+d, needed %+d) within %s%s%s' % (
            b_level, levels[-1][1], sgn * best, sgn * min_levels, dur(span), (', threshold reached after %s' % dur(hit[0])) if hit else '', lnote))
    else:
        emit('FAIL', name + ': water temperature level moved', 'no currentTemperatureLevel values')

    # 5. the same from the frozen MCU's own sensor
    temps = [(s['t'] - t0, s['frz'][side] / 100.0) for s in later if s['frz'] and num(s['frz'].get(side))]
    if base['frz'] and num(base['frz'].get(side)) and temps:
        b_c = base['frz'][side] / 100.0
        b_t = 0.0
        cnote = ''
        if was_off:
            st = [(t, c) for t, c in temps if t >= SETTLE]
            if len(st) >= 2:
                cnote = '; measured from %s after the start (the side was off: standing water read %.2f C until the pump ran)' % (dur(st[0][0]), b_c)
                b_t, b_c = st[0]
                temps = st[1:]
        best = max(sgn * (c - b_c) for t, c in temps)
        rate = (temps[-1][1] - b_c) / max((temps[-1][0] - b_t) / 60.0, 0.01)
        emit('PASS' if best >= min_degc else 'FAIL', name + ': water temperature moved (frozen MCU sensor)', '%.2f C -> %.2f C (best %+.2f C, needed %+.2f C) within %s, %+.2f C/min%s' % (
            b_c, temps[-1][1], sgn * best, sgn * min_degc, dur(temps[-1][0]), rate, cnote))
        hs0 = base['frz'].get('hs')
        hs1 = [s['frz'].get('hs') for s in later if s['frz'] and num(s['frz'].get('hs'))]
        if num(hs0) and hs1:
            emit('INFO', name + ': heatsink', '%.1f C -> %.1f C (expected to %s while %sing)' % (hs0 / 100.0, hs1[-1] / 100.0, 'fall' if sgn > 0 else 'rise', direction))
    else:
        emit('SKIP', name + ': water temperature moved (frozen MCU sensor)', 'no raw.frz.temp data (JetStream read not available on the hub)')

    # 6. pump
    rpms = [g(s['health'], side, 'pump', 'rpm') for s in later if s['health']]
    rpms = [r for r in rpms if num(r)]
    if rpms:
        fans = [g(s['health'], 'fan', 'top', 'rpm') for s in later if s['health']]
        emit('PASS' if max(rpms) >= 500 else 'FAIL', name + ': pump running', '%d..%d rpm (about 1950 expected), top fan up to %s rpm' % (min(rpms), max(rpms), max([f for f in fans if num(f)] or [0])))
    else:
        emit('SKIP', name + ': pump running', 'no raw.frz.health data')

    # 7. the other side was left alone
    ob = base['api'][other]
    changed = [s for s in later if bool(s['api'][other].get('isOn')) != bool(ob.get('isOn')) or s['api'][other].get('targetTemperatureF') != ob.get('targetTemperatureF')]
    emit('FAIL' if changed else 'PASS', name + ': %s side untouched' % other, 'isOn %s, target %s F %s' % (
        ob.get('isOn'), ob.get('targetTemperatureF'), 'changed during the phase' if changed else 'throughout'))

def cmd_restored(path, side, dur_s, tf):
    ds = device_status(Dump(path))
    dur_s = int(dur_s); tf = int(tf)
    name = 'restore %s side' % side
    if ds is None:
        emit('FAIL', name, 'no API answer')
        sys.exit(1)
    sd = ds[side]
    ok = bool(sd.get('isOn')) == (dur_s > 0) and sd.get('targetTemperatureF') == tf
    if ok and dur_s > 0:
        ok = num(sd.get('secondsRemaining')) and dur_s - 120 <= sd['secondsRemaining'] <= dur_s + 5
    emit('PASS' if ok else 'FAIL', name, 'now %s, target %s F, %ss remaining; recorded state was %s, target %d F' % (
        'on' if sd.get('isOn') else 'off', sd.get('targetTemperatureF'), sd.get('secondsRemaining'), ('on with %ds remaining' % dur_s) if dur_s > 0 else 'off', tf))
    sys.exit(0 if ok else 1)

def cmd_lednew(settings):
    s = json.loads(settings)
    lb = s['ledBrightness']
    print(int(lb - 20 if lb >= 50 else lb + 20))

def cmd_ledbody(settings, new):
    s = json.loads(settings)
    s['ledBrightness'] = int(new)
    print(json.dumps(dict((k, s[k]) for k in ('v', 'gainLeft', 'gainRight', 'ledBrightness')), separators=(',', ':')))

def cmd_ledcheck(path, expected, label):
    d = Dump(path)
    ds = device_status(d)
    exp = json.loads(expected)
    if ds is None:
        emit('FAIL', label, 'no API answer')
        sys.exit(1)
    s = ds.get('settings') or {}
    ok = all(s.get(k) == exp[k] for k in ('gainLeft', 'gainRight', 'ledBrightness'))
    logged = any('dac_loop command: 8 ' in text for ts, text in sample(d)['events'])
    emit('PASS' if ok else 'FAIL', label, 'frank reports settings %s, wanted ledBrightness %s with gains %s/%s%s' % (
        json.dumps(s, separators=(',', ':')), exp['ledBrightness'], exp['gainLeft'], exp['gainRight'], '; SET_SETTINGS seen in frank journal' if logged else ''))
    sys.exit(0 if ok else 1)

def cmd_vibcheck(path, side, t0):
    d = Dump(path)
    ev = [(ts, text) for ts, text in sample(d)['events'] if ts >= float(t0) - 1]
    starts = [text for ts, text in ev if re.search(r'alarm\[%s\] start' % side, text)]
    cmds = [text for ts, text in ev if re.search(r'\[alarm\] vib\. %s' % side, text)]
    offs = [text for ts, text in ev if re.search(r'alarm\[%s\] off' % side, text)]
    name = '%s vibration motor' % side
    if not ev:
        emit('SKIP', name, 'no frank journal lines, cannot observe the alarm')
    elif starts:
        emit('PASS', name, 'sensor MCU: "%s"%s' % (starts[-1].split('-> FW: ')[-1][:90], '; stopped' if offs else '; no "off" line yet'))
    else:
        emit('FAIL', name, 'no "alarm[%s] start" line from the sensor MCU%s' % (side, ('; frank logged "%s"' % cmds[-1][:80]) if cmds else ''))

def cmd_primejudge(path, t0, waited):
    d = Dump(path)
    ev = [(ts, text) for ts, text in sample(d)['events'] if ts >= float(t0) - 1]
    start = [ts for ts, text in ev if '[priming] start' in text]
    done = [ts for ts, text in ev if '[priming] done' in text]
    if start and done:
        emit('PASS', 'priming cycle', 'frozen MCU: started and finished after %s' % dur(done[-1] - start[0]))
    elif not ev:
        emit('WARN', 'priming cycle', 'isPriming went true and back to false within %ss; no frank journal lines to confirm' % waited)
    else:
        emit('FAIL', 'priming cycle', 'frank journal: start %s, done %s' % ('seen' if start else 'missing', 'seen' if done else 'missing'))

def cmd_final(path, l_on, l_tf, r_on, r_tf, settings, tested):
    ds = device_status(Dump(path))
    if ds is None:
        emit('FAIL', 'final state', 'no API answer')
        return
    exp = {'left': (int(l_on), int(l_tf)), 'right': (int(r_on), int(r_tf))}
    for side in ('left', 'right'):
        sd = ds[side]
        on, tf = exp[side]
        same_t = sd.get('targetTemperatureF') == tf
        same_on = bool(sd.get('isOn')) == bool(on)
        note = ''
        if same_t and same_on:
            st = 'PASS'
        elif same_t and on and not sd.get('isOn'):
            st = 'WARN'
            note = ' (its timer ran out during the test)'
        else:
            st = 'FAIL'
        emit(st, 'final state %s side%s' % (side, '' if side in tested.split(',') else ' (not exercised)'), '%s, target %s F; recorded: %s, target %d F%s' % (
            'on' if sd.get('isOn') else 'off', sd.get('targetTemperatureF'), 'on' if on else 'off', tf, note))
    s = ds.get('settings') or {}
    exp_s = json.loads(settings)
    ok = all(s.get(k) == exp_s[k] for k in ('gainLeft', 'gainRight', 'ledBrightness'))
    emit('PASS' if ok else 'FAIL', 'final device settings', '%s; recorded %s' % (json.dumps(s, separators=(',', ':')), settings))
    if ds.get('isPriming'):
        emit('INFO', 'final state', 'a priming cycle is running')

def schedule_events(settings, schedules):
    ev = []
    for side in ('left', 'right'):
        for day, sch in (g(schedules, side) or {}).items():
            if not isinstance(sch, dict):
                continue
            p = sch.get('power') or {}
            if p.get('enabled'):
                ev.append(('%s power on' % side, p.get('on')))
                ev.append(('%s power off' % side, p.get('off')))
            for t in (sch.get('temperatures') or {}):
                ev.append(('%s temperature change' % side, t))
            a = sch.get('alarm') or {}
            if a.get('enabled'):
                ev.append(('%s alarm' % side, a.get('time')))
    pp = g(settings, 'primePodDaily') or {}
    if pp.get('enabled') and re.match(r'\d\d:\d\d$', pp.get('time') or ''):
        h, m = (int(x) for x in pp['time'].split(':'))
        ev.append(('daily prime', pp['time']))
        ev.append(('daily reboot', '%02d:%02d' % ((h - 1) % 24, m)))
    return sorted(set((label, t) for label, t in ev if isinstance(t, str) and re.match(r'\d\d:\d\d$', t)))

def cmd_preflight(path, horizon, allow_occupied, ignore_schedule):
    d = Dump(path)
    horizon = int(horizon)
    blockers = 0
    def check(ok, name, detail, soft=False):
        emit('PASS' if ok else ('WARN' if soft else 'FAIL'), 'preflight: ' + name, detail)
        return 0 if ok or soft else 1
    ds = device_status(d)
    blockers += check(ds is not None, 'free-sleep API answers', 'GET /api/deviceStatus')
    u = d.units().get('frank', {})
    blockers += check(u.get('ActiveState') == 'active', 'frank is running', '%s %s' % (u.get('unit'), u.get('ActiveState')))
    bad = [n for st, n, det in mcu_checks(d) if st == 'FAIL']
    blockers += check(not bad, 'both MCUs in firmware state', ', '.join(bad) if bad else 'frozen and sensor')
    if ds is not None:
        blockers += check(not ds.get('isPriming'), 'not priming', 'isPriming %s (the TECs are locked while priming)' % ds.get('isPriming'))
        blockers += check(str(ds.get('waterLevel')).lower() == 'true', 'water present', 'waterLevel "%s"' % ds.get('waterLevel'))
        vib = [s for s in ('left', 'right') if g(ds, s, 'isAlarmVibrating')]
        blockers += check(not vib, 'no alarm vibrating', ', '.join(vib) if vib else 'none')
    code, pr, _ = d.api('presence')
    present = [s for s in ('left', 'right') if g(pr, s, 'present')] if isinstance(pr, dict) else []
    blockers += check(not present, 'bed is empty', ('free-sleep reports somebody on: ' + ', '.join(present) + (' (allowed by --allow-occupied)' if allow_occupied == '1' else '; pass --allow-occupied to run anyway')) if present else 'no presence reported', soft=(allow_occupied == '1'))
    code, st, _ = d.api('settings')
    code, sc, _ = d.api('schedules')
    hits = None
    try:
        import datetime
        from zoneinfo import ZoneInfo
        tz = ZoneInfo(st['timeZone'])
        start = datetime.datetime.fromtimestamp(d.now - 90, tz)
        end = datetime.datetime.fromtimestamp(d.now + horizon, tz)
        hits = []
        for label, t in schedule_events(st, sc):
            h, m = (int(x) for x in t.split(':'))
            for day in (start.date(), end.date()):
                c = datetime.datetime(day.year, day.month, day.day, h, m, tzinfo=tz)
                if start <= c <= end:
                    hits.append('%s at %s' % (label, t))
        hits = sorted(set(hits))
    except Exception as e:
        hits = None
        why = repr(e)
    if hits is None:
        blockers += check(False, 'no scheduled job in the test window', 'could not evaluate the schedule (%s)' % why, soft=True)
    else:
        blockers += check(not hits, 'no scheduled job in the next %s' % dur(horizon), ('; '.join(hits) + (' (ignored by --ignore-schedule)' if ignore_schedule == '1' else '; wait or pass --ignore-schedule')) if hits else 'time zone %s' % st.get('timeZone'), soft=(ignore_schedule == '1'))
    if ds is not None:
        for s in ('left', 'right'):
            sd = ds[s]
            emit('INFO', 'recorded %s side' % s, '%s, target %s F (level %d), current level %s (%s F), %ss remaining, away mode %s' % (
                'on' if sd.get('isOn') else 'off', sd.get('targetTemperatureF'), f_to_level(sd.get('targetTemperatureF')), sd.get('currentTemperatureLevel'),
                sd.get('currentTemperatureF'), sd.get('secondsRemaining'), g(st, s, 'awayMode') if isinstance(st, dict) else '?'))
        emit('INFO', 'recorded device settings', json.dumps(ds.get('settings'), separators=(',', ':')))
    sys.exit(3 if blockers else 0)

def main(argv):
    cmd = argv[0]; a = argv[1:]
    if cmd == 'passive': cmd_passive(a[0], int(a[1]))
    elif cmd == 'dget': cmd_dget(*a)
    elif cmd == 'target': cmd_target(*a)
    elif cmd == 'lvl': cmd_lvl(*a)
    elif cmd == 'sample': cmd_sample(*a)
    elif cmd == 'judge': cmd_judge(*a)
    elif cmd == 'restored': cmd_restored(*a)
    elif cmd == 'lednew': cmd_lednew(*a)
    elif cmd == 'ledbody': cmd_ledbody(*a)
    elif cmd == 'ledcheck': cmd_ledcheck(*a)
    elif cmd == 'vibcheck': cmd_vibcheck(*a)
    elif cmd == 'primejudge': cmd_primejudge(*a)
    elif cmd == 'final': cmd_final(*a)
    elif cmd == 'preflight': cmd_preflight(*a)
    else: sys.exit('unknown command ' + cmd)

if __name__ == '__main__':
    main(sys.argv[1:])
VP_PY_EOF

# ------------------------------------------------------------------------------------------------
# Driver
# ------------------------------------------------------------------------------------------------
py() { python3 -I "$TMP/vp.py" "$@"; }
say() { printf '%s\n' "$*"; }
record() { tee -a "$RESULTS"; }
emit() { printf '%-4s  %s%s\n' "$1" "$2" "${3:+: $3}" | record; }
upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }
count() { grep -c "^$1 " "$RESULTS" 2>/dev/null || true; }

collect() { # mode outfile [since-epoch]
  "$HUB" "sh -s -- $1 $((LOG_MINS * 60)) ${3:-0} $NATS_MODE" < "$TMP/remote.sh" > "$2" 2> "$TMP/hub.err" || return 1
  grep -q '^@@@ end' "$2"
}

hub_error() { tail -n 2 "$TMP/hub.err" 2>/dev/null | tr '\n' ' ' | cut -c1-200; }

POST_CODE=
POST_BODY=
api_post() { # path json-body; 0 when the hub answered HTTP 2xx
  local out rc
  POST_CODE=; POST_BODY=
  if [ "$MODE" != active ] || [ "$YES" != 1 ]; then
    echo "verify-pod: internal error, POST outside 'active --yes' refused" >&2
    return 1
  fi
  out=$(printf '%s' "$2" | "$HUB" "curl -s -m 25 -X POST -H 'Content-Type: application/json' --data-binary @- -w '\n%{http_code}' 'http://127.0.0.1:3000$1'" 2> "$TMP/hub.err")
  rc=$?
  POST_CODE=$(printf '%s\n' "$out" | tail -n 1)
  POST_BODY=$(printf '%s\n' "$out" | sed '$d' | tr -d '\r\n' | cut -c1-160)
  case $1 in /api/alarm) POST_BODY= ;; esac
  say "      POST $1 $2 -> HTTP ${POST_CODE:-none} $POST_BODY"
  [ $rc -eq 0 ] || return 1
  case $POST_CODE in 2??) return 0 ;; *) return 1 ;; esac
}
api_exec() { # FRANKEN_COMMAND [arg]   (routes/execute/execute.ts; the argument must be a string)
  if [ $# -ge 2 ]; then api_post /api/execute "{\"command\":\"$1\",\"arg\":\"$2\"}"
  else api_post /api/execute "{\"command\":\"$1\"}"; fi
}

summary() {
  say ""
  say "SUMMARY ($MODE): $(count PASS) PASS, $(count FAIL) FAIL, $(count WARN) WARN, $(count SKIP) SKIP"
}

# ---- state that the exit trap restores -----------------------------------------------------------
RESTORE_ARMED=0
DIRTY_LEFT=0
DIRTY_RIGHT=0
DIRTY_LED=0
DIRTY_VIB=0
T_RECORDED=0
ORIG_LEFT_ON=; ORIG_LEFT_REM=; ORIG_LEFT_TF=; ORIG_LEFT_LVL=
ORIG_RIGHT_ON=; ORIG_RIGHT_REM=; ORIG_RIGHT_TF=; ORIG_RIGHT_LVL=
ORIG_SETTINGS=
POLL_FAILS=0

orig() { local v="ORIG_$(upper "$1")_$2"; printf '%s' "${!v}"; }

restore_side() { # side; 0 once the API confirms the recorded state
  local side=$1 U lvl on rem tf try=0 elapsed dur
  U=$(upper "$side"); lvl=$(orig "$side" LVL); on=$(orig "$side" ON); rem=$(orig "$side" REM); tf=$(orig "$side" TF)
  while [ "$try" -lt "$RESTORE_TRIES" ]; do
    try=$((try + 1))
    elapsed=$(( $(date +%s) - T_RECORDED ))
    dur=0
    if [ "$on" = 1 ] && [ $((rem - elapsed)) -gt 0 ]; then dur=$((rem - elapsed)); fi
    # target first (while the side is still on), then the timer: 0 switches the side off
    if api_exec "TEMP_LEVEL_$U" "$lvl" && api_exec "${U}_TEMP_DURATION" "$dur" && sleep 3 \
       && collect poll "$TMP/restore-$side.dump" \
       && py restored "$TMP/restore-$side.dump" "$side" "$dur" "$tf" > "$TMP/restore-$side.out"; then
      record < "$TMP/restore-$side.out"
      printf -v "DIRTY_$U" '%s' 0
      return 0
    fi
    say "      restore of the $side side not confirmed (attempt $try of $RESTORE_TRIES; last POST HTTP ${POST_CODE:-none}) $(hub_error)"
    [ "$try" -lt "$RESTORE_TRIES" ] && sleep "$RESTORE_WAIT"
  done
  emit FAIL "restore $side side" "NOT restored after $RESTORE_TRIES attempts; recorded state: $([ "$on" = 1 ] && echo on || echo off), target $tf F (level $lvl)"
  say "      frank switches the side off by itself when the test timer (at most $((HEAT_SECS + COOL_SECS + 180))s) runs out."
  say "      To restore by hand: POST /api/execute {\"command\":\"TEMP_LEVEL_$U\",\"arg\":\"$lvl\"} and {\"command\":\"${U}_TEMP_DURATION\",\"arg\":\"$dur\"}"
  return 1
}

restore_led() {
  local try=0
  while [ "$try" -lt 6 ]; do
    try=$((try + 1))
    if api_post /api/deviceStatus "{\"settings\":$ORIG_SETTINGS}" && sleep 3 \
       && collect poll "$TMP/led-restore.dump" \
       && py ledcheck "$TMP/led-restore.dump" "$ORIG_SETTINGS" "LED brightness restored" > "$TMP/led-restore.out"; then
      record < "$TMP/led-restore.out"
      DIRTY_LED=0
      return 0
    fi
    say "      LED restore not confirmed (attempt $try of 6; last POST HTTP ${POST_CODE:-none}) $(hub_error)"
    [ "$try" -lt 6 ] && sleep "$RESTORE_WAIT"
  done
  emit FAIL "LED brightness restored" "NOT restored; recorded settings: $ORIG_SETTINGS"
  return 1
}

restore_all() {
  local rc=0 s U v
  if [ "$DIRTY_VIB" = 1 ]; then
    say "stopping the alarm vibration ..."
    api_exec ALARM_CLEAR || rc=1
    DIRTY_VIB=0
  fi
  for s in left right; do
    U=$(upper "$s"); v="DIRTY_$U"
    if [ "${!v}" = 1 ]; then
      say "restoring the $s side ..."
      restore_side "$s" || rc=1
    fi
  done
  if [ "$DIRTY_LED" = 1 ]; then
    say "restoring the LED brightness ..."
    restore_led || rc=1
  fi
  return $rc
}

cleanup() {
  local rc=$?
  trap - EXIT
  trap '' INT TERM HUP
  if [ "$RESTORE_ARMED" = 1 ] && { [ "$DIRTY_LEFT" = 1 ] || [ "$DIRTY_RIGHT" = 1 ] || [ "$DIRTY_LED" = 1 ] || [ "$DIRTY_VIB" = 1 ]; }; then
    say ""
    say "== restoring the recorded state (exit status $rc) =="
    restore_all || rc=1
  fi
  summary
  [ "$(count FAIL)" = 0 ] || { [ "$rc" -ne 0 ] || rc=1; }
  if [ "$KEEP" = 1 ]; then say "raw dumps kept in $TMP"; else rm -rf "$TMP"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'say ""; say "interrupted"; exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ---- passive -------------------------------------------------------------------------------------
run_passive() { # dumpfile
  if ! collect full "$1"; then
    emit FAIL "hub reachable" "the collector did not complete over $HUB: $(hub_error)"
    return 1
  fi
  py passive "$1" "$LOG_MINS" | record
  return 0
}

if [ "$MODE" = passive ]; then
  say "verify-pod passive (read-only), $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  run_passive "$TMP/passive.dump"
  exit 0   # cleanup() turns any FAIL into exit status 1
fi

# ---- active --------------------------------------------------------------------------------------
poll() { # outfile since; aborts the run (and so restores) after 4 failures in a row
  if collect poll "$1" "$2"; then POLL_FAILS=0; return 0; fi
  POLL_FAILS=$((POLL_FAILS + 1))
  say "      (sample failed: $(hub_error))"
  if [ "$POLL_FAILS" -ge 4 ]; then
    emit FAIL "hub reachable during the active test" "4 samples in a row failed; aborting"
    exit 1
  fi
  return 1
}

run_phase() { # side heat|cool seconds failsafe-seconds; 1 = stop exercising this side
  local side=$1 dir=$2 secs=$3 failsafe=$4 U pdir i=0 t0 cur target start elapsed nap f
  U=$(upper "$side"); pdir=$TMP/$side-$dir
  mkdir -p "$pdir"
  say ""
  say "== $side side: $dir for ${secs}s =="
  if ! poll "$pdir/p000.dump" 0 && ! poll "$pdir/p000.dump" 0; then
    emit FAIL "$side $dir: baseline sample" "could not read the pod state"
    return 1
  fi
  if ! t0=$(py dget "$pdir/p000.dump" now) || ! cur=$(py dget "$pdir/p000.dump" "$side.level"); then
    emit FAIL "$side $dir: baseline sample" "GET /api/deviceStatus gave no usable answer"
    return 1
  fi
  if [ "$(py dget "$pdir/p000.dump" isPriming)" = 1 ]; then
    emit FAIL "$side $dir: baseline sample" "a priming cycle started; the TECs are locked"
    return 1
  fi
  target=$(py target "$cur" "$dir" "$DELTA_LEVELS")
  if [ "$target" = SKIP ]; then
    emit SKIP "$side $dir" "current level $cur leaves no room for a ${dir}ing target"
    return 0
  fi
  py sample "$pdir/p000.dump" "$side" "$t0" "$pdir/p000.dump"
  say "      $side side on with a ${failsafe}s timer, target level $target ($(py lvl "$target")), current level $cur"
  printf -v "DIRTY_$U" '%s' 1
  if ! api_exec "${U}_TEMP_DURATION" "$failsafe" || ! api_exec "TEMP_LEVEL_$U" "$target"; then
    emit FAIL "$side $dir: commands accepted by free-sleep" "POST /api/execute answered HTTP ${POST_CODE:-nothing}"
    return 1
  fi
  start=$(date +%s)
  while :; do
    elapsed=$(( $(date +%s) - start ))
    [ "$elapsed" -lt "$secs" ] || break
    nap=$((secs - elapsed))
    [ "$nap" -le "$POLL_SECS" ] || nap=$POLL_SECS
    sleep "$nap"
    i=$((i + 1))
    f=$pdir/p$(printf '%03d' "$i").dump
    if poll "$f" "$t0"; then py sample "$f" "$side" "$t0" "$pdir/p000.dump"; else rm -f "$f"; fi
  done
  py judge "$pdir" "$side" "$dir" "$target" "$failsafe" "$MIN_LEVELS" "$MIN_DEGC" | record
  return 0
}

thermal_side() { # side
  local side=$1
  if run_phase "$side" heat "$HEAT_SECS" $((HEAT_SECS + COOL_SECS + 180)); then
    run_phase "$side" cool "$COOL_SECS" $((COOL_SECS + 180)) || true
  fi
  local v="DIRTY_$(upper "$side")"
  if [ "${!v}" = 1 ]; then
    say ""
    say "== $side side: restore =="
    restore_side "$side"
  fi
}

led_test() {
  local new body t0
  say ""
  say "== LED brightness =="
  if ! collect poll "$TMP/led0.dump" || ! t0=$(py dget "$TMP/led0.dump" now) || ! new=$(py lednew "$ORIG_SETTINGS"); then
    emit FAIL "LED brightness changed" "could not read the pod state"
    return 1
  fi
  body=$(py ledbody "$ORIG_SETTINGS" "$new")
  DIRTY_LED=1
  if ! api_post /api/deviceStatus "{\"settings\":$body}"; then
    emit FAIL "LED brightness changed" "POST /api/deviceStatus answered HTTP ${POST_CODE:-nothing}"
  else
    sleep "$LED_SECS"
    if collect poll "$TMP/led1.dump" "$t0"; then
      py ledcheck "$TMP/led1.dump" "$body" "LED brightness changed" | record
    else
      emit FAIL "LED brightness changed" "could not read the pod state back: $(hub_error)"
    fi
  fi
  restore_led
}

vibrate_side() { # side
  local side=$1 t0
  say ""
  say "== $side side: alarm vibration (10 s, intensity $VIB_INTENSITY) =="
  if ! collect poll "$TMP/vib0.dump" || ! t0=$(py dget "$TMP/vib0.dump" now); then
    emit FAIL "$side vibration motor" "could not read the pod state"
    return 1
  fi
  DIRTY_VIB=1
  if ! api_post /api/alarm "{\"side\":\"$side\",\"vibrationIntensity\":$VIB_INTENSITY,\"vibrationPattern\":\"double\",\"duration\":10,\"force\":true}"; then
    emit FAIL "$side vibration motor" "POST /api/alarm answered HTTP ${POST_CODE:-nothing}"
  else
    sleep 14
    if collect poll "$TMP/vib1.dump" "$t0"; then
      py vibcheck "$TMP/vib1.dump" "$side" "$t0" | record
    else
      emit FAIL "$side vibration motor" "could not read the frank journal: $(hub_error)"
    fi
  fi
  # the app's own way to stop an alarm (updateDeviceStatus.ts: isAlarmVibrating false -> ALARM_CLEAR)
  api_post /api/deviceStatus "{\"$side\":{\"isAlarmVibrating\":false}}" && DIRTY_VIB=0
}

prime_test() {
  local t0 start seen=0 p=0 waited=0
  say ""
  say "== priming cycle (about 11 min, cannot be cancelled) =="
  if ! collect poll "$TMP/prime0.dump" || ! t0=$(py dget "$TMP/prime0.dump" now); then
    emit FAIL "priming cycle" "could not read the pod state"
    return 1
  fi
  if ! api_exec PRIME; then
    emit FAIL "priming cycle" "POST /api/execute PRIME answered HTTP ${POST_CODE:-nothing}"
    return 1
  fi
  start=$(date +%s)
  while [ "$waited" -lt "$PRIME_TIMEOUT" ]; do
    sleep 20
    waited=$(( $(date +%s) - start ))
    collect poll "$TMP/prime1.dump" "$t0" || continue
    p=$(py dget "$TMP/prime1.dump" isPriming) || continue
    say "      t+${waited}s isPriming $p"
    if [ "$p" = 1 ]; then seen=1; elif [ "$seen" = 1 ]; then break; fi
    if [ "$seen" = 0 ] && [ "$waited" -ge 90 ]; then break; fi
  done
  if [ "$seen" = 0 ]; then
    emit FAIL "priming cycle" "isPriming never became true within ${waited}s of the PRIME command"
  elif [ "$p" = 1 ]; then
    emit FAIL "priming cycle" "still priming after ${waited}s (timeout $PRIME_TIMEOUT); it ends by itself"
  else
    py primejudge "$TMP/prime1.dump" "$t0" "$waited" | record
  fi
}

N_SIDES=$(printf '%s\n' $SIDE_LIST | wc -l | tr -d ' ')
HORIZON=120
[ "$DO_THERMAL" = 1 ] && HORIZON=$((HORIZON + N_SIDES * (HEAT_SECS + COOL_SECS + 90)))
[ "$DO_LED" = 1 ] && HORIZON=$((HORIZON + LED_SECS + 30))
[ "$DO_VIBRATE" = 1 ] && HORIZON=$((HORIZON + N_SIDES * 40))
[ "$DO_PRIME" = 1 ] && HORIZON=$((HORIZON + PRIME_TIMEOUT))

say "verify-pod active, $(date -u +%Y-%m-%dT%H:%M:%SZ): sides$SIDE_LIST, heat ${HEAT_SECS}s, cool ${COOL_SECS}s, about $((HORIZON / 60)) min in total"
say ""
say "== passive checks before changing anything =="
T_RECORDED=$(date +%s)   # the state recorded below is read at the start of this collection
run_passive "$TMP/pre.dump" || exit 1

say ""
say "== preflight =="
py preflight "$TMP/pre.dump" "$HORIZON" "$ALLOW_OCCUPIED" "$IGNORE_SCHEDULE" | record
if [ "${PIPESTATUS[0]}" -ne 0 ]; then
  say ""
  say "preflight failed: nothing was changed on the pod."
  exit 2
fi

for s in left right; do
  U=$(upper "$s")
  printf -v "ORIG_${U}_ON" '%s' "$(py dget "$TMP/pre.dump" "$s.isOn")"
  printf -v "ORIG_${U}_REM" '%s' "$(py dget "$TMP/pre.dump" "$s.rem")"
  printf -v "ORIG_${U}_TF" '%s' "$(py dget "$TMP/pre.dump" "$s.targetF")"
  printf -v "ORIG_${U}_LVL" '%s' "$(py dget "$TMP/pre.dump" "$s.targetLevel")"
done
ORIG_SETTINGS=$(py dget "$TMP/pre.dump" settings)
for v in "$ORIG_LEFT_ON" "$ORIG_LEFT_REM" "$ORIG_LEFT_TF" "$ORIG_LEFT_LVL" "$ORIG_RIGHT_ON" "$ORIG_RIGHT_REM" "$ORIG_RIGHT_TF" "$ORIG_RIGHT_LVL"; do
  case $v in ''|*[!0-9-]*) say "could not record the current state: nothing was changed on the pod."; exit 2 ;; esac
done
case $ORIG_SETTINGS in '{"v":'*'}') ;; *) say "could not record the device settings: nothing was changed on the pod."; exit 2 ;; esac
RESTORE_ARMED=1

if [ "$DO_THERMAL" = 1 ]; then
  for s in $SIDE_LIST; do thermal_side "$s"; done
fi
if [ "$DO_LED" = 1 ]; then led_test; fi
if [ "$DO_VIBRATE" = 1 ]; then
  for s in $SIDE_LIST; do vibrate_side "$s"; done
fi

say ""
say "== final state =="
restore_all
if collect poll "$TMP/final.dump"; then
  py final "$TMP/final.dump" "$ORIG_LEFT_ON" "$ORIG_LEFT_TF" "$ORIG_RIGHT_ON" "$ORIG_RIGHT_TF" "$ORIG_SETTINGS" "$SIDE_CSV" | record
else
  emit FAIL "final state" "could not read the pod state: $(hub_error)"
fi

if [ "$DO_PRIME" = 1 ]; then prime_test; fi
exit 0
