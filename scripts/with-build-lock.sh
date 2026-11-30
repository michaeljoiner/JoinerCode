#!/bin/zsh
# Runs a heavy command (swift build/test, xcodebuild, simulator work) while holding the
# repo-wide build lock, so parallel agents never build at the same time.
# Usage: scripts/with-build-lock.sh swift build --target JoinerSystem
#
# The lock is a directory holding the owner's pid and start time. A lock is broken when its owner
# is gone, when its pid now belongs to a different process (pid reuse), or when it has no owner
# file at all for longer than it takes to write one (a holder killed between mkdir and the write
# left such a lock on Nov 25 and blocked every build for 20 minutes).
LOCK="${TMPDIR:-/tmp}/joinercode-build.lock"
ORPHAN_GRACE=20   # seconds a lock may exist without an owner file before it is broken

started_at() { ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' }

lock_age() {
  local m; m=$(stat -f %m "$LOCK" 2>/dev/null) || { echo 0; return }
  echo $(( $(date +%s) - m ))
}

# Prints why the lock should be broken, or nothing while its owner is alive.
stale_reason() {
  local holder since now_start
  holder=$(cat "$LOCK/pid" 2>/dev/null)
  if [[ -z "$holder" ]]; then
    (( $(lock_age) > ORPHAN_GRACE )) && echo "no owner recorded for $(lock_age) s"
    return
  fi
  if ! kill -0 "$holder" 2>/dev/null; then echo "owner pid $holder is gone"; return; fi
  since=$(cat "$LOCK/started" 2>/dev/null)
  now_start=$(started_at "$holder")
  [[ -n "$since" && -n "$now_start" && "$since" != "$now_start" ]] && echo "pid $holder now belongs to another process"
}

# Already inside a lock this script took (scripts/test.sh calls it again per suite): waiting would
# wait on our own parent forever (a nested call hung 17 minutes on Nov 25).
if [[ -n "$JOINERCODE_BUILD_LOCK_HELD" && "$(cat "$LOCK/pid" 2>/dev/null)" == "$JOINERCODE_BUILD_LOCK_HELD" ]]; then
  exec "$@"
fi

waited=0
until mkdir "$LOCK" 2>/dev/null; do
  why=$(stale_reason)
  if [[ -n "$why" ]]; then
    echo "[build-lock] breaking stale lock: $why ($(cat "$LOCK/cmd" 2>/dev/null))" >&2
    rm -rf "$LOCK"; continue
  fi
  (( waited++ % 15 == 0 )) && echo "[build-lock] waiting for pid $(cat "$LOCK/pid" 2>/dev/null) ($(cat "$LOCK/cmd" 2>/dev/null))" >&2
  sleep 2
done
# Own the lock before anything else can fail or be interrupted.
trap 'rm -rf "$LOCK"' EXIT INT TERM HUP
print -r -- "$(started_at $$)" > "$LOCK/started"
print -r -- "$*" > "$LOCK/cmd"
print -r -- $$ > "$LOCK/pid.tmp" && mv "$LOCK/pid.tmp" "$LOCK/pid"
export JOINERCODE_BUILD_LOCK_HELD=$$
# Memory guard. Pressure level: 1 normal, 2 warn, 4 critical.
# Block at critical, or at warn when free memory is under 30%.
# Swap isn't a signal: macOS adds swap files on demand, so "nearly full" only means the next file
# hasn't been made yet. And the warn level is sticky: it stayed up for hours with 45% free (Nov 4),
# so at warn it's the free memory that decides.
while true; do
  level=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo 1)
  free_pct=$(memory_pressure 2>/dev/null | tail -1 | grep -oE '[0-9]+' | tail -1)
  hold=""
  (( level >= 4 )) && hold="critical memory pressure"
  (( level == 2 && ${free_pct:-100} < 30 )) && hold="memory pressure warning with ${free_pct}% free"
  [[ -z "$hold" ]] && break
  echo "[build-lock] holding: $hold" >&2
  sleep 10
done
"$@"
