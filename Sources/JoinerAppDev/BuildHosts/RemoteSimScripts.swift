import Foundation

/// The zsh scripts that run a simulator on another Mac. Tools are found on PATH with Homebrew's folders
/// added last. A simulator started here has a folder `<root>/.joiner-sims/<udid>` with the holder's pid and
/// label; every other role needs that folder and a live holder, so nothing acts on a simulator the person at
/// that Mac booted.
enum RemoteSimScripts {
    /// The holder prints this, a tab, `slim` or `stock`, a tab and the device name once it is booted.
    static let readyMarker = "JOINER-SIM-READY"
    /// An argument the `simtool` role replaces with a temporary file, whose content becomes its output.
    static let outFile = "@@OUT@@"
    /// Exit code when the simulator isn't held (any more).
    static let notHeldExit: Int32 = 123

    static let common = RemoteScripts.expandRoot + #"""
    # Set by tests, so a made-up Mac never reaches the real tools.
    [[ -z $JOINER_PLAIN_PATH ]] && path+=(/opt/homebrew/bin /usr/local/bin)
    sims=$root/.joiner-sims
    simalive() { [[ -n $1 ]] && kill -0 $1 2>/dev/null && [[ "$(/bin/ps -ww -p $1 -o args= 2>/dev/null)" == *joiner-simhold* ]] }
    memgb() { print -r -- $(( $(sysctl -n hw.memsize 2>/dev/null || print 0) / 1073741824 )) }
    say() { print -u2 -r -- "joiner remote: $1" }

    """#

    /// For roles that act on a held simulator: `$udid`, `$lease`, and a check that its holder lives.
    static let held = common + #"""
    udid=${2:?}; lease=$sims/$udid
    if ! simalive "$(/bin/cat -- "$lease/pid" 2>/dev/null)"; then say "simulator $udid is not running for JoinerCode"; exit \#(notHeldExit); fi
    # Runs a simctl screenshot into $1 and returns once the picture is whole. simctl writes it at once, then
    # can block for a long time tagging the file for Spotlight.
    shot() {
      local f=$1 end=$2 job; shift 2
      /bin/rm -f -- "$f"
      "$@" >/dev/null 2>"$f.err" & job=$!
      while kill -0 $job 2>/dev/null; do
        if [[ -s $f && "$(/usr/bin/tail -c 2 -- "$f" | /usr/bin/xxd -p)" == $end ]]; then kill $job 2>/dev/null; wait $job 2>/dev/null; return 0; fi
        sleep 0.03
      done
      wait $job; local rc=$?
      [[ -s $f ]] && return 0
      /bin/cat -- "$f.err" >&2
      return $(( rc ? rc : 1 ))
    }

    """#

    /// Args: root. First line: `mem=<GB> slim=<0|1> axe=<0|1>`. Then `simctl list -j`.
    static let list = common + #"""
    s=0; a=0
    command -v simslim >/dev/null && s=1
    command -v axe >/dev/null && a=1
    print -r -- "mem=$(memgb) slim=$s axe=$a"
    exec xcrun simctl list -j
    """#

    /// Args: root, udid, label, mode (`slim` or `stock`), categories to keep (comma separated or empty), host
    /// name. Boots the simulator if this Mac has room, then holds it until stdin closes and shuts it down:
    /// the same life cycle as `lock`, so a lost connection never leaves one running.
    ///
    /// Room: at most one booted simulator under 12 GB of memory and it has to be slim, two under 20 GB, else
    /// three (one fewer when not slim). At least 15 percent of memory free. Under 12 GB, not during a build.
    static let hold = common + RemoteScripts.aliveFunction + #"""
    udid=${2:?}; label=$3; mode=$4; keep=$5; host=$6
    lease=$sims/$udid
    /bin/mkdir -p -- "$sims" || exit 120
    booting=; mine=
    cleanup() {
      trap '' HUP INT TERM
      if [[ -n $mine && "$(/bin/cat -- "$lease/pid" 2>/dev/null)" == "$$" ]]; then
        xcrun simctl shutdown "$udid" >/dev/null 2>&1
        /bin/rm -rf -- "${sims:?}/${udid:?}"
      fi
      [[ -n $booting ]] && /bin/rmdir -- "$sims/.boot" 2>/dev/null
    }
    refuse() { say "$1"; cleanup; exit 4 }
    trap 'cleanup; exit 129' HUP INT TERM
    tries=0
    until /bin/mkdir -- "$sims/.boot" 2>/dev/null; do
      since=$(/usr/bin/stat -f %m -- "$sims/.boot" 2>/dev/null || print 0)
      if (( since > 0 && $(/bin/date +%s) - since > 300 )); then /bin/rmdir -- "$sims/.boot" 2>/dev/null; continue; fi
      (( ++tries > 90 )) && refuse "another simulator has been starting on $host for a while; try again later"
      sleep 1
    done
    booting=1
    line=$(xcrun simctl list devices available 2>/dev/null | /usr/bin/grep -F -- "($udid)" | /usr/bin/head -n 1)
    [[ -n $line ]] || refuse "$host has no available simulator $udid"
    name=$(print -r -- "${line%% \($udid\)*}" | /usr/bin/sed 's/^ *//')
    count=$(xcrun simctl list devices booted 2>/dev/null | /usr/bin/grep -cE '\((Booted|Booting)\)')
    reclaimed=
    if [[ $line == *"(Booted)"* ]]; then
      if [[ ! -d $lease ]]; then refuse "$name is already booted on $host by someone at that Mac; pick another simulator"; fi
      if simalive "$(/bin/cat -- "$lease/pid" 2>/dev/null)"; then refuse "$name on $host is in use by $(/bin/cat -- "$lease/label" 2>/dev/null)"; fi
      reclaimed=1; count=$(( count - 1 ))
    fi
    gb=$(memgb); slim=
    [[ $mode != stock ]] && command -v simslim >/dev/null && slim=1
    if (( gb < 12 )); then
      cap=1
      [[ -n $slim ]] || refuse "$host has $gb GB of memory, so only a slim simulator fits there. Leave mode stock out, and install simslim on it (brew install mobai-app/tap/simslim)"
      if alive "$(/bin/cat -- "$root/.joiner-lock/pid" 2>/dev/null)"; then refuse "$host is running $(/bin/cat -- "$root/.joiner-lock/label" 2>/dev/null) and has no room for a simulator until it finishes"; fi
    elif (( gb < 20 )); then cap=2
    else cap=3; fi
    [[ -z $slim ]] && (( cap > 1 )) && cap=$(( cap - 1 ))
    (( count >= cap )) && refuse "$host already has $count simulator(s) booted, the most its $gb GB of memory takes"
    free=$(memory_pressure -Q 2>/dev/null | /usr/bin/sed -n 's/.*free percentage: *\([0-9]*\)%.*/\1/p')
    [[ -z $reclaimed && -n $free ]] && (( free < 15 )) && refuse "$host has only $free percent of its memory free"

    /bin/mkdir -p -- "$lease" && print -r -- $$ > "$lease/pid" && print -r -- "$label" > "$lease/label" || exit 120
    mine=1; was=stock
    if [[ -n $reclaimed ]]; then
      was=$(/bin/cat -- "$lease/mode" 2>/dev/null || print stock)
    elif [[ -n $slim ]]; then
      args=(on "$udid"); [[ -n $keep ]] && args+=(--except "$keep")
      if simslim $args >/dev/null 2>"$lease/err"; then was=slim
      elif (( gb < 12 )); then refuse "simslim could not start $name slim on $host: $(/usr/bin/tail -n 2 "$lease/err")"; fi
    else
      command -v simslim >/dev/null && simslim off "$udid" --preserve-boot-state >/dev/null 2>&1
    fi
    print -r -- $was > "$lease/mode"
    # Boots it when nothing above did, and waits until it is usable.
    xcrun simctl bootstatus "$udid" -b >/dev/null 2>"$lease/err" || refuse "$name did not boot on $host: $(/usr/bin/tail -n 2 "$lease/err")"
    /bin/rmdir -- "$sims/.boot" 2>/dev/null; booting=
    print -r -- "\#(readyMarker)"$'\t'"$was"$'\t'"$name"
    if [[ -x /usr/bin/caffeinate ]]; then /usr/bin/caffeinate -i /bin/cat >/dev/null; else /bin/cat >/dev/null; fi
    cleanup
    """#

    /// Args: root, udid, then a program (`xcrun` or `axe`) and its arguments, `KEY=value` words first for its
    /// environment. An argument `@@OUT@@` becomes a temporary file that is printed afterwards.
    static let tool = held + #"""
    shift 2
    while [[ $1 == SIMCTL_CHILD_*=* ]]; do export -- "$1"; shift; done
    case $1 in xcrun|axe) ;; *) say "$1 is not a simulator tool"; exit 2;; esac
    command -v $1 >/dev/null || { say "$1 is not installed there"; exit 127 }
    out=
    words=()
    for w in "$@"; do
      if [[ $w == '\#(outFile)' ]]; then out=$lease/shot.$$.png; w=$out; fi
      words+=("$w")
    done
    [[ -z $out ]] && exec "${words[@]}"
    # A PNG ends with the bytes 60 82.
    shot "$out" 6082 "${words[@]}"; rc=$?
    (( rc == 0 )) && /bin/cat -- "$out"
    /bin/rm -f -- "$out" "$out.err"
    exit $rc
    """#

    /// Args: root, udid. Stdin: a tar holding one `.app`. Installs it.
    static let install = held + #"""
    d=${lease:?}/app; /bin/rm -rf -- "${lease:?}/app"; /bin/mkdir -p -- "$d" || exit 120
    /usr/bin/tar -xf - -C "$d" || exit 121
    apps=("$d"/*.app(N))
    (( $#apps == 1 )) || { say "expected one .app in the upload"; exit 122 }
    xcrun simctl install "$udid" "$apps[1]"; rc=$?
    /bin/rm -rf -- "${lease:?}/app"
    exit $rc
    """#

    /// Args: root, udid. A live view paced by the viewer: each line on stdin is one credit, worth one frame
    /// (`F <bytes>` on a line, then a JPEG). A frame is captured when its credit is spent, never before, so
    /// none queue up on a slow link and the next one is always the newest screen. While the screen stands
    /// still the credit is kept and the screen looked at less and less often, up to once a second.
    static let frames = held + #"""
    zmodload zsh/datetime
    f=$lease/frame.$$.jpg; last=; credits=0
    trap '/bin/rm -f -- "$f" "$f.err"' EXIT
    while :; do
      if (( credits == 0 )); then IFS= read -r c || exit 0; credits=1; fi
      wait=0.1
      while :; do
        shot "$f" ffd9 xcrun simctl io "$udid" screenshot --type=jpeg "$f" || exit 1
        sum=$(/sbin/md5 -q "$f")
        [[ $sum != $last ]] && break
        simalive "$(/bin/cat -- "$lease/pid" 2>/dev/null)" || exit \#(notHeldExit)
        # Sleeps on stdin: a failed read that didn't take the whole wait means the viewer closed it.
        t=$EPOCHREALTIME
        if IFS= read -r -t $wait c; then (( credits++ )); elif (( EPOCHREALTIME - t < wait * 0.5 )); then exit 0; fi
        (( wait = wait < 0.7 ? wait * 1.5 : 1.0 ))
      done
      last=$sum; (( credits-- ))
      print -r -- "F $(/usr/bin/stat -f %z -- "$f")" && /bin/cat -- "$f" || exit 0
    done
    """#
}
