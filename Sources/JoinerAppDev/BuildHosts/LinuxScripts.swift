import Foundation

/// The bash scripts JoinerCode runs on a Linux build computer. Same roles, arguments, lock format and
/// output as the zsh scripts for Macs (`RemoteScripts`), without the macOS-only tools (caffeinate, pmset,
/// memory_pressure, `stat -f`). They avoid GNU-only options where a portable spelling exists, so the
/// loopback tests can run them on a Mac.
///
/// A command line is `/bin/bash -c '<script>' joiner-<role> 'arg1' …`, quoted by `ShellQuote`.
public enum LinuxScripts {
    static let expandRoot = #"root=$1; [[ $root == '~/'* ]] && root=$HOME/${root#'~/'}"# + "\n"

    static let helpers = #"""
    alive() { [[ -n $1 ]] && kill -0 "$1" 2>/dev/null && [[ "$(ps -ww -p "$1" -o args= 2>/dev/null)" == *joiner-lock* ]]; }
    mtime() { stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1" 2>/dev/null || echo 0; }
    real() { ( cd -P -- "$1" 2>/dev/null && pwd -P ); }

    """#

    public static let lock = expandRoot + helpers + #"""
    label=$2; host=$3
    lock=$root/.joiner-lock
    mkdir -p -- "$root" || exit 120
    breakstale() {
      if mkdir -- "$lock.break" 2>/dev/null; then
        cur=$(cat -- "$lock/pid" 2>/dev/null)
        if [[ $cur == "$1" ]] && ! alive "$cur"; then
          if [[ -n $cur ]] || (( $(date +%s) - $(mtime "$lock") > 30 )); then rm -rf -- "$lock"; fi
        fi
        rmdir -- "$lock.break"
      else
        (( $(date +%s) - $(mtime "$lock.break") > 60 )) && rmdir -- "$lock.break" 2>/dev/null
        sleep 1
      fi
    }
    release() { [[ "$(cat -- "$lock/pid" 2>/dev/null)" == "$$" ]] && rm -rf -- "$lock"; }
    said=
    while :; do
      if mkdir -- "$lock" 2>/dev/null; then
        trap 'release; exit 129' HUP INT TERM
        printf '%s\n' "$$" > "$lock/pid"; printf '%s\n' "$label" > "$lock/label"; date +%s > "$lock/since"
        break
      fi
      holder=$(cat -- "$lock/pid" 2>/dev/null)
      if [[ -z $holder ]]; then
        if (( $(date +%s) - $(mtime "$lock") > 30 )); then breakstale ""; else sleep 1; fi
        continue
      fi
      if ! alive "$holder"; then breakstale "$holder"; continue; fi
      if [[ $said != "$holder" ]]; then
        printf 'joiner remote: %s is busy with "%s" (one job at a time); waiting for it to finish.\n' "$host" "$(cat -- "$lock/label" 2>/dev/null)" >&2
        said=$holder
      fi
      sleep 1
    done
    printf '%s\n' \#(RemoteScripts.lockedMarker)
    cat >/dev/null
    release
    """#

    public static let run = expandRoot + #"""
    dir=$root/$2/$3; mode=$4; shift 4
    cd -- "$dir" 2>/dev/null || { printf 'joiner remote: no folder %s on the build computer\n' "$dir" >&2; exit \#(RemoteScripts.missingFolderExit); }
    killtree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do killtree "$c" "$2"; done; kill -"$2" "$1" 2>/dev/null; }
    launch=()
    if command -v setsid >/dev/null 2>&1; then launch=(setsid)
    elif command -v perl >/dev/null 2>&1; then launch=(perl -e 'setpgrp(0,0); exec @ARGV or exit 127'); fi
    if [[ $mode == shell ]]; then
      "${launch[@]}" bash -lc "$1" </dev/null &
    else
      "${launch[@]}" bash -lc 'exec "$@"' joiner "$@" </dev/null &
    fi
    job=$!
    { cat >/dev/null; kill -TERM -"$job" 2>/dev/null; killtree "$job" TERM; sleep 3; kill -KILL -"$job" 2>/dev/null; killtree "$job" KILL; } <&0 &
    watch=$!
    wait "$job"; rc=$?
    killtree "$watch" TERM
    exit $rc
    """#

    public static let prepare = expandRoot + helpers + #"""
    mirror=$root/$2
    mkdir -p -- "$mirror/.joiner-sync" || exit 120
    printf '%s\n' "$(real "$mirror")"
    cat -- "$mirror/.joiner-sync/manifest.tsv" 2>/dev/null || cat -- "$mirror/.joiner-sync/manifest" 2>/dev/null
    exit 0
    """#

    /// Deletes only files whose resolved parent is inside the mirror, then saves the manifest. Stdin is the
    /// new manifest, `path<TAB>size<TAB>mtime` lines or plain paths; both `manifest.tsv` and the paths-only
    /// `manifest` are written.
    public static let finishSync = expandRoot + helpers + #"""
    mirror=$root/$2; shift 2
    cd -- "$mirror" || exit 120
    base=$(pwd -P)
    for p in "$@"; do
      parent=$(dirname -- "$p")
      if [[ $parent == . ]]; then parent=$base; else parent=$(real "$base/$parent"); fi
      [[ -n $parent && ( $parent == "$base" || $parent == "$base"/* ) ]] || continue
      [[ -d $p && ! -L $p ]] && continue
      rm -f -- "$p"
    done
    cat > .joiner-sync/manifest.tsv.new && mv -f .joiner-sync/manifest.tsv.new .joiner-sync/manifest.tsv
    cut -f1 .joiner-sync/manifest.tsv > .joiner-sync/manifest
    """#

    /// Reads a tar stream from stdin into the mirror.
    public static let extract = expandRoot + #"""
    mirror=$root/$2
    cd -- "$mirror" 2>/dev/null || exit 125
    exec tar -xf -
    """#

    public static let pull = expandRoot + helpers + #"""
    mirror=$root/$2; shift 2
    cd -- "$mirror" || exit 120
    base=$(pwd -P)
    missing=0
    for p in "$@"; do
      if [[ ! -e $p && ! -L $p ]]; then printf 'joiner remote: %s was not found in the mirror on the build computer\n' "$p" >&2; missing=1; continue; fi
      parent=$(dirname -- "$p")
      r=$(real "$base/$parent")/$(basename -- "$p")
      [[ $r == "$base"/* ]] || { printf 'joiner remote: %s leads outside the mirror\n' "$p" >&2; missing=1; }
    done
    (( missing )) && exit 3
    exec tar -cf - "$@"
    """#

    /// Args: root, bytes that should be free, slug to keep. Frees space by deleting build products, never
    /// whole mirrors: a job may have left results there that nobody copied back. Oldest synced mirror first,
    /// stopping once enough is free. A product is a DerivedData folder (it holds `Build/Intermediates.noindex`
    /// or `ModuleCache.noindex`), `.build` next to Package.swift, `build` next to a Gradle file, or `target`
    /// next to Cargo.toml, and it must hold no synced file. Run it only while holding the lock. Prints the
    /// bytes freed.
    public static let prune = expandRoot + #"""
    want=$(( $2 / 1024 )); keep=$3
    freekb() { df -Pk "$root" 2>/dev/null | awk 'NR==2 {print $4}'; }
    product() {
      local d=$1 up=${1%/*}
      [[ -d $d/Build/Intermediates.noindex || -d $d/ModuleCache.noindex ]] && return 0
      case ${d##*/} in
        .build) [[ -f $up/Package.swift ]] && return 0;;
        build) [[ -f $up/build.gradle || -f $up/build.gradle.kts ]] && return 0;;
        target) [[ -f $up/Cargo.toml ]] && return 0;;
      esac
      return 1
    }
    total=0
    [[ -d $root ]] || { echo 0; exit 0; }
    while IFS= read -r manifest; do
      [[ -n $manifest ]] || continue
      have=$(freekb); [[ ${have:-0} -ge $want ]] && break
      mirror=${manifest%/.joiner-sync/manifest}
      [[ ${mirror##*/} == "$keep" || -L $mirror ]] && continue
      while IFS= read -r d; do
        [[ -d $d && ! -L $d ]] || continue
        product "$d" || continue
        rel=${d#"$mirror"/}
        awk -v p="$rel/" 'index($0,p)==1 {f=1; exit} END {exit !f}' "$manifest" && continue
        n=$(du -sk -- "$d" 2>/dev/null | cut -f1)
        rm -rf -- "$d" && total=$(( total + ${n:-0} ))
      done < <(find "$mirror" -mindepth 1 -maxdepth 4 -type d -not -path '*/.git/*' 2>/dev/null)
    done < <(stat -c '%Y %n' -- "$root"/*/.joiner-sync/manifest 2>/dev/null | sort -n | cut -d' ' -f2-)
    echo $(( total * 1024 ))
    """#

    /// Deletes everything in the mirror folder except the lock; prints the bytes freed.
    public static let clean = expandRoot + #"""
    kb=0
    if [[ -d $root ]]; then
      for d in "$root"/* "$root"/.[!.]*; do
        [[ -e $d || -L $d ]] || continue
        case $d in */.joiner-lock|*/.joiner-lock.break) continue;; esac
        n=$(du -sk -- "$d" 2>/dev/null | cut -f1); kb=$((kb + ${n:-0}))
        rm -rf -- "$d"
      done
    fi
    echo $((kb * 1024))
    """#

    /// Args: root, withMirror ("1" to measure the mirrors). Sections for `BuildHostHealthParser`.
    public static let probe = expandRoot + helpers + #"""
    lock=$root/.joiner-lock
    echo "@@home"; echo "$HOME"
    echo "@@lock"
    if [[ -d $lock ]]; then
      pid=$(cat -- "$lock/pid" 2>/dev/null)
      if alive "$pid"; then
        echo "pid=$pid"; echo "since=$(cat -- "$lock/since" 2>/dev/null)"; echo "label=$(cat -- "$lock/label" 2>/dev/null)"
      fi
    fi
    echo "@@os"; echo linux
    if [[ -r /etc/os-release ]]; then (. /etc/os-release; echo "${VERSION_ID:-}"; echo "${PRETTY_NAME:-}"); else uname -r; fi
    echo "@@cpu"
    n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null); echo "count=${n:-1}"
    if [[ -r /proc/loadavg ]]; then echo "load1=$(cut -d' ' -f1 /proc/loadavg)"; fi
    echo "@@mem"; grep -E '^(MemTotal|MemAvailable):' /proc/meminfo 2>/dev/null
    echo "@@df"; df -k "$HOME" 2>&1
    echo "@@batt"
    for b in /sys/class/power_supply/BAT*; do
      [[ -r $b/status ]] || continue
      [[ $(cat "$b/status") == Discharging ]] && echo "ac=0" || echo "ac=1"
      echo "pct=$(cat "$b/capacity" 2>/dev/null)"
      break
    done
    echo "@@tools"
    bash -lc 'tv() { command -v "$1" >/dev/null 2>&1 || return 0; local v; v=$("$@" 2>&1 </dev/null | head -n 1); echo "${1##*/}=${v:-found}"; }
      tv cargo --version; tv node --version; tv go version; tv docker --version; tv dotnet --version; tv swift --version
      command -v gradle >/dev/null 2>&1 && echo gradle=found
      command -v java >/dev/null 2>&1 && echo java=found
      for d in "$ANDROID_HOME" "$ANDROID_SDK_ROOT"; do [[ -n $d && -d $d/platforms ]] && { echo android=found; break; }; done' 2>/dev/null
    if [[ ${2:-0} == 1 ]]; then echo "@@mirror"; du -sk "$root" 2>/dev/null | cut -f1; fi
    echo "@@end"
    """#

    public static func commandLine(_ script: String, role: String, _ args: [String]) -> String {
        ShellQuote.join(["/bin/bash", "-c", script, "joiner-" + role] + args)
    }
}
