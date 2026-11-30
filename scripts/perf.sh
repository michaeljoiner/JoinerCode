#!/bin/zsh
# Measures the budgets in docs/architecture.md against a TEST daemon on a temp socket (never the live one),
# then prints a table: measured value, budget, PASS / FAIL / n/a.
#
#   scripts/with-build-lock.sh scripts/perf.sh [--bin DIR] [--agents N] [--idle SECONDS]
#                                              [--surfaces "0 1 5 10"] [--gui] [--keep]
#
#   --bin DIR       where joinerd, joiner and JoinerTerminalProbe live (default .build/out/Products/Debug;
#                   use a release build for numbers that mean something, debug builds are slower)
#   --agents N      live agents for the idle measurements (default 10, the documented figure)
#   --idle SECONDS  length of the idle sampling window (default 20)
#   --surfaces ...  surface counts for JoinerTerminalProbe (default "0 1 5 10"); "" skips it
#   --gui           also run build/JoinerCode.app against the test daemon (JOINER_SOCKET, so it never touches the
#                   real daemon and may run beside the real app): launch to first window, agent switch time
#                   and idle CPU and memory with the test agents. OFF by default: it opens a window on your
#                   desktop and switches agents in it for about 15 s. Needs an app built with PerfProbe.swift.
#   --keep          keep the temp dir and daemon log
#
# Needs: python3, ps, top, footprint (ships with macOS). Run it through the build lock: it is a heavy job
# (it starts a daemon, spawns agents and, with the probe, opens Ghostty windows).
#
# What each number is:
#   daemon idle CPU / wakeups / memory   joinerd with N live agents (an idle login shell), after settling
#   attach latency                       connect to the daemon socket, send the attach line, time to the
#                                        first byte of replay; 30 samples, p50 and p95
#   memory per terminal surface          JoinerTerminalProbe: footprint growth from 0 to the largest count
#   app idle CPU / memory                only with --gui (the app attached to the test daemon and its agents)
#   launch to first frame                only with --gui; polls the window list every 20 ms, so +-20 ms
#   agent switch                         only with --gui; main-thread time from the click handler to the end of
#                                        the run loop turn that commits the new layout (signpost "tabSwitch"),
#                                        20 switches between two agents, p50 and p95

set -u
cd "${0:A:h}/.." || exit 1
BIN=.build/out/Products/Debug; AGENTS=10; IDLE=20; SURFACES="0 1 5 10"; GUI=0; KEEP=0
while (( $# )); do
  case $1 in
    --bin) BIN=$2; shift 2;;
    --agents) AGENTS=$2; shift 2;;
    --idle) IDLE=$2; shift 2;;
    --surfaces) SURFACES=$2; shift 2;;
    --gui) GUI=1; shift;;
    --keep) KEEP=1; shift;;
    -h|--help) sed -n 2,32p "$0"; exit 0;;
    *) echo "perf.sh: unknown option $1" >&2; exit 2;;
  esac
done
[[ -x $BIN/joinerd ]] || { echo "perf.sh: $BIN/joinerd not found; build first (scripts/with-build-lock.sh xcrun swift build --product joinerd)" >&2; exit 1; }
command -v python3 >/dev/null || { echo "perf.sh: python3 not found" >&2; exit 1; }

# Short path: unix socket paths are limited to 104 bytes.
T=$(mktemp -d "${TMPDIR:-/tmp}/jperf.XXXXXX") || exit 1
SOCK=$T/s.sock
DPID=""; APID=""
cleanup() {
  [[ -n $APID ]] && kill "$APID" 2>/dev/null
  [[ -n $DPID ]] && kill "$DPID" 2>/dev/null && sleep 0.3 && kill -9 "$DPID" 2>/dev/null
  pkill -f "$T" 2>/dev/null   # agents and anything else started under the temp dir
  (( KEEP )) || rm -rf "$T"
}
trap cleanup EXIT INT TERM

typeset -A R   # results: key -> "value|unit|budget text|verdict"
add() { R[$1]="$2|$3|$4|$5"; ORDER+=("$1"); }
ORDER=()

mb_of_pid() { footprint -p "$1" 2>/dev/null | awk '/phys_footprint:/ {v=$2; u=$3; if (u ~ /^KB/) v/=1024; else if (u ~ /^GB/) v*=1024; printf "%.1f", v; exit}'; }
cpu_seconds() { ps -o cputime= -p "$1" 2>/dev/null | awk -F'[:.]' '{ if (NF==3) print $1*60+$2+$3/100; else if (NF==4) print $1*3600+$2*60+$3+$4/100 }'; }
verdict() { awk -v v="$1" -v b="$2" 'BEGIN { print (v+0 <= b+0) ? "PASS" : "FAIL" }'; }

# --- Test daemon -------------------------------------------------------------------------------
"$BIN/joinerd" --foreground --socket "$SOCK" >"$T/joinerd.out" 2>&1 &
DPID=$!
for _ in {1..100}; do [[ -S $SOCK ]] && break; sleep 0.1; done
[[ -S $SOCK ]] || { echo "perf.sh: test daemon did not open $SOCK"; cat "$T/joinerd.out"; exit 1; }

cat >"$T/drive.py" <<'PY'
import json, os, socket, sys, time, uuid, statistics

sock_path, mode = sys.argv[1], sys.argv[2]

def connect():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    return s

def send(s, command, rid=None):
    env = {"requestID": rid or str(uuid.uuid4()), "command": command}
    s.sendall((json.dumps(env) + "\n").encode())
    return env["requestID"]

def read_lines(s, until, timeout=30):
    buf = b""; end = time.time() + timeout
    s.settimeout(1)
    while time.time() < end:
        try:
            chunk = s.recv(1 << 20)
        except socket.timeout:
            continue
        if not chunk:
            break
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            r = until(ev)
            if r is not None:
                return r
    return None

if mode == "spawn":
    n = int(sys.argv[3]); root = sys.argv[4]
    s = connect()
    send(s, {"hello": {"_0": {"wireVersion": 1, "client": "cli", "clientVersion": "perf", "live": False}}})
    pid = str(uuid.uuid4())
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    project = {"id": pid, "name": "perf", "kind": "other", "rootPath": root, "colorHex": "#2F6BFF",
               "defaultAccounts": {}, "defaultTools": [], "createdAt": now, "lastActiveAt": now}
    send(s, {"upsertProject": {"_0": project}})
    ids = []
    for i in range(n):
        rid = send(s, {"newSession": {"_0": {"projectID": pid, "harnessID": "generic", "title": f"perf {i}",
                                              "tools": [], "useWorktree": False}}})
        def done(ev, rid=rid):
            r = ev.get("reply")
            if isinstance(r, dict) and r.get("requestID") == rid:
                return r
            return None
        r = read_lines(s, done, 60)
        if not r or not r.get("ok"):
            print(json.dumps({"error": (r or {}).get("error", "no reply"), "started": ids}))
            sys.exit(3)
        ids.append(json.loads(r["payloadJSON"])["sessionID"])
    print(json.dumps({"ids": ids}))
elif mode == "attach":
    ids = sys.argv[3].split(","); samples = []
    for i in range(30):
        sid = ids[i % len(ids)]
        s = connect()
        t0 = time.perf_counter()
        s.sendall((json.dumps({"attach": sid, "cols": 100, "rows": 30}) + "\n").encode())
        s.settimeout(5)
        try:
            s.recv(65536)
            samples.append((time.perf_counter() - t0) * 1000)
        except socket.timeout:
            pass
        s.close()
    samples.sort()
    if not samples:
        print(json.dumps({"error": "no replay bytes"})); sys.exit(3)
    print(json.dumps({"p50": statistics.median(samples), "p95": samples[min(len(samples) - 1, int(len(samples) * 0.95))],
                      "n": len(samples)}))
PY

DJSON=$(python3 "$T/drive.py" "$SOCK" spawn "$AGENTS" "$T")
if [[ $DJSON != *'"ids"'* ]]; then echo "perf.sh: could not start agents: $DJSON"; tail -20 "$T/joinerd.out"; exit 1; fi
IDS=$(print -r -- "$DJSON" | python3 -c 'import json,sys; print(",".join(json.load(sys.stdin)["ids"]))')
sleep 5   # let them settle (first prompt, status, resource ticks)

# --- Daemon idle -------------------------------------------------------------------------------
c0=$(cpu_seconds "$DPID"); sleep "$IDLE"; c1=$(cpu_seconds "$DPID")
cpu=$(awk -v a="$c0" -v b="$c1" -v w="$IDLE" 'BEGIN { printf "%.2f", (b-a)/w*100 }')
mem=$(mb_of_pid "$DPID")
# top's idle-wakeups column is per sampling interval; the second sample is the steady one.
wake=$(top -l 2 -s 10 -pid "$DPID" -stats pid,idlew 2>/dev/null | awk -v p="$DPID" '$1==p {w=$2} END {gsub(/[^0-9.]/, "", w); print w}')
add daemon_cpu "$cpu" "%" "0.0 (idle, $AGENTS agents)" "$(verdict "$cpu" 0.5)"
add daemon_wake "${wake:-n/a}" "/s" "no polling" "$( [[ -n ${wake:-} ]] && verdict "$wake" 10 || echo n/a )"
add daemon_mem "${mem:-n/a}" "MB" "40" "$( [[ -n ${mem:-} ]] && verdict "$mem" 40 || echo n/a )"

# --- Attach latency ----------------------------------------------------------------------------
AJ=$(python3 "$T/drive.py" "$SOCK" attach "$IDS")
if [[ $AJ == *p50* ]]; then
  p50=$(print -r -- "$AJ" | python3 -c 'import json,sys; print("%.2f" % json.load(sys.stdin)["p50"])')
  p95=$(print -r -- "$AJ" | python3 -c 'import json,sys; print("%.2f" % json.load(sys.stdin)["p95"])')
  add attach_p50 "$p50" "ms" "no documented budget; < 16 target" "$(verdict "$p50" 16)"
  add attach_p95 "$p95" "ms" "< 50 target" "$(verdict "$p95" 50)"
else
  add attach_p50 "n/a" "ms" "$AJ" "n/a"
fi

# --- Terminal surfaces -------------------------------------------------------------------------
if [[ -n $SURFACES && -x $BIN/JoinerTerminalProbe ]]; then
  PROBE=$("$BIN/JoinerTerminalProbe" ${=SURFACES} 2>&1)
  base=$(print -r -- "$PROBE" | awk '/^surfaces=0 /{print $3; exit}')
  top_n=$(print -r -- "$PROBE" | awk '/^surfaces=/{split($1,a,"="); if (a[2]+0>m) {m=a[2]+0; f=$3}} END {print m, f}')
  maxn=${top_n% *}; maxf=${top_n#* }
  if [[ -n $base && -n $maxf && ${maxn:-0} -gt 0 ]]; then
    per=$(awk -v a="$base" -v b="$maxf" -v n="$maxn" 'BEGIN { printf "%.1f", (b-a)/n }')
    add surface_mem "$per" "MB" "no documented budget; GUI < 150 MB at 10" "$(verdict "$(awk -v p="$per" -v b="$base" 'BEGIN{print b+p*10}')" 150)"
  else
    add surface_mem "n/a" "MB" "probe printed no footprints" "n/a"
  fi
else
  add surface_mem "n/a" "MB" "JoinerTerminalProbe not built or skipped" "n/a"
fi

# --- GUI (opt in) ------------------------------------------------------------------------------
# The app talks to the test daemon above (JOINER_SOCKET), so it shows the agents started here and never
# touches the real daemon. HOME is a temp dir so its own state stays out of your real one. In this mode the
# app switches between two agents SWITCHES times and writes one line per switch to JOINER_PERF_OUT
# (PerfProbe.swift; the same interval is a `tabSwitch` signpost for Instruments).
SWITCHES=20
if (( GUI )); then
  APP=build/JoinerCode.app/Contents/MacOS/JoinerCode
  if [[ -x $APP ]]; then
    mkdir -p "$T/home"
    t0=$(python3 -c 'import time; print(time.time())')
    HOME="$T/home" JOINER_SOCKET="$SOCK" JOINER_PERF_SWITCH=$SWITCHES JOINER_PERF_OUT="$T/switch.jsonl" "$APP" >/dev/null 2>&1 &
    APID=$!
    first=""
    for _ in {1..400}; do
      if osascript -l JavaScript -e "ObjC.import('CoreGraphics'); var w=ObjC.deepUnwrap(\$.CGWindowListCopyWindowInfo(\$.kCGWindowListOptionOnScreenOnly,0)); w.some(function(x){return x.kCGWindowOwnerPID==$APID && x.kCGWindowLayer==0 && x.kCGWindowBounds.Width>200})" 2>/dev/null | grep -q true; then
        first=$(python3 -c "import time; print('%.0f' % ((time.time()-$t0)*1000))"); break
      fi
    done
    if [[ -n $first ]]; then
      add launch "$first" "ms" "250 (cold)" "$(verdict "$first" 250)"
      # Wait for the switching to finish (it starts a few seconds after the agents arrive), then measure idle.
      for _ in {1..60}; do
        [[ -f $T/switch.jsonl && $(wc -l <"$T/switch.jsonl") -ge $SWITCHES ]] && break
        sleep 1
      done
      sw=$(python3 -I - "$T/switch.jsonl" <<'PY' 2>/dev/null
import json, sys
v = sorted(json.loads(l)["ms"] for l in open(sys.argv[1]) if l.strip())
if len(v) >= 3:
    print("%.1f %.1f" % (v[len(v) // 2], v[min(len(v) - 1, int(len(v) * 0.95))]))
PY
)
      if [[ -n $sw ]]; then
        add tab_switch "${sw% *}" "ms" "8 (p50; main thread to first commit)" "$(verdict "${sw% *}" 8)"
        add tab_switch_p95 "${sw#* }" "ms" "no budget" "n/a"
      else
        add tab_switch "n/a" "ms" "no switches recorded (needs 2 agents and a build with PerfProbe)" "n/a"
      fi
      sleep 5
      c0=$(cpu_seconds "$APID"); sleep "$IDLE"; c1=$(cpu_seconds "$APID")
      add app_cpu "$(awk -v a="$c0" -v b="$c1" -v w="$IDLE" 'BEGIN { printf "%.2f", (b-a)/w*100 }')" "%" "0.0 (idle, $AGENTS agents)" "$(verdict "$(awk -v a="$c0" -v b="$c1" -v w="$IDLE" 'BEGIN { printf "%.2f", (b-a)/w*100 }')" 0.5)"
      am=$(mb_of_pid "$APID"); add app_mem "${am:-n/a}" "MB" "150" "$( [[ -n $am ]] && verdict "$am" 150 || echo n/a )"
    else
      add launch "n/a" "ms" "no window appeared in 8 s" "n/a"
    fi
  else
    add launch "n/a" "ms" "build/JoinerCode.app not built" "n/a"
  fi
else
  add launch "n/a" "ms" "250 (run with --gui)" "n/a"
  add app_cpu "n/a" "%" "0.0 (run with --gui)" "n/a"
  add app_mem "n/a" "MB" "150 (run with --gui)" "n/a"
fi
[[ -n ${R[tab_switch]:-} ]] || add tab_switch "n/a" "ms" "8 (run with --gui)" "n/a"

# --- Table -------------------------------------------------------------------------------------
typeset -A NAMES=(
  daemon_cpu "Daemon idle CPU" daemon_wake "Daemon idle wakeups" daemon_mem "Daemon memory (footprint)"
  attach_p50 "Daemon attach latency p50" attach_p95 "Daemon attach latency p95"
  surface_mem "Memory per terminal surface" launch "App launch to first frame" app_cpu "App idle CPU"
  app_mem "App memory" tab_switch "Agent switch p50" tab_switch_p95 "Agent switch p95")
echo
printf "%-30s %12s   %-44s %s\n" "Metric" "Measured" "Budget" "Result"
printf "%-30s %12s   %-44s %s\n" "------------------------------" "------------" "--------------------------------------------" "------"
for k in "${ORDER[@]}"; do
  IFS='|' read -r val unit budget res <<<"${R[$k]}"
  printf "%-30s %12s   %-44s %s\n" "${NAMES[$k]}" "$val $unit" "$budget" "$res"
done
echo
echo "binaries: $BIN   agents: $AGENTS   idle window: ${IDLE}s   $(uname -m)   $(sw_vers -productVersion)"
(( KEEP )) && echo "kept: $T"
exit 0
