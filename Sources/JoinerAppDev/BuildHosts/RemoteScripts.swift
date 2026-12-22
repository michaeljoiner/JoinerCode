import Foundation

/// The zsh scripts JoinerCode runs on a build Mac, and the command lines that carry them.
///
/// A command line is always `/bin/zsh -c '<script>' joiner-<role> 'arg1' 'arg2' …`: the script is fixed
/// text and everything that varies (paths, labels, the agent's command) travels as a quoted positional
/// argument the script reads as `$1`, `$2`, … So no value is ever pasted into script text, and the remote
/// login shell only has to split single-quoted words (`ShellQuote`).
///
/// Every script turns a remote root of `~/x` into `$HOME/x` itself, so `~` never has to survive quoting.
public enum RemoteScripts {
    /// The line the lock holder prints once it holds the build Mac's lock.
    public static let lockedMarker = "JOINER-LOCKED"
    /// Exit code of a run whose folder is missing on the build Mac.
    public static let missingFolderExit: Int32 = 125

    static let expandRoot = #"root=$1; [[ $root == '~/'* ]] && root=$HOME/${root#'~/'}"# + "\n"

    /// True when pid `$1` is a live lock holder (not a reused pid).
    static let aliveFunction = #"""
    alive() { [[ -n $1 ]] && kill -0 $1 2>/dev/null && [[ "$(/bin/ps -ww -p $1 -o args= 2>/dev/null)" == *joiner-lock* ]] }

    """#

    /// Args: root, label, host name. Waits for `<root>/.joiner-lock` (an atomic mkdir), prints
    /// `lockedMarker`, then holds the lock until its stdin closes: the local side closes it when the job
    /// is done, and sshd closes it when the local side goes away. A lock whose holder died is broken by the
    /// next waiter, one breaker at a time (`.joiner-lock.break`).
    public static let lock = expandRoot + aliveFunction + #"""
    label=$2; host=$3
    lock=$root/.joiner-lock
    /bin/mkdir -p -- "$root" || exit 120
    mtime() { /usr/bin/stat -f %m -- "$1" 2>/dev/null || print 0 }
    breakstale() {
      if /bin/mkdir -- "$lock.break" 2>/dev/null; then
        cur=$(/bin/cat -- "$lock/pid" 2>/dev/null)
        if [[ $cur == "$1" ]] && ! alive "$cur"; then
          if [[ -n $cur ]] || (( $(/bin/date +%s) - $(mtime "$lock") > 30 )); then /bin/rm -rf -- "$lock"; fi
        fi
        /bin/rmdir -- "$lock.break"
      else
        (( $(/bin/date +%s) - $(mtime "$lock.break") > 60 )) && /bin/rmdir -- "$lock.break" 2>/dev/null
        sleep 1
      fi
    }
    release() { [[ "$(/bin/cat -- "$lock/pid" 2>/dev/null)" == "$$" ]] && /bin/rm -rf -- "$lock" }
    said=
    while :; do
      if /bin/mkdir -- "$lock" 2>/dev/null; then
        trap 'release; exit 129' HUP INT TERM
        print -r -- $$ > "$lock/pid"; print -r -- "$label" > "$lock/label"; /bin/date +%s > "$lock/since"
        break
      fi
      holder=$(/bin/cat -- "$lock/pid" 2>/dev/null)
      if [[ -z $holder ]]; then
        if (( $(/bin/date +%s) - $(mtime "$lock") > 30 )); then breakstale ""; else sleep 1; fi
        continue
      fi
      if ! alive $holder; then breakstale $holder; continue; fi
      if [[ $said != $holder ]]; then
        print -u2 -r -- "joiner remote: $host is busy with \"$(/bin/cat -- "$lock/label" 2>/dev/null)\" (one job at a time); waiting for it to finish."
        said=$holder
      fi
      # Wakes when the holder exits (kqueue), not on a timer.
      /usr/bin/caffeinate -i -w $holder 2>/dev/null || sleep 2
    done
    print -r -- \#(lockedMarker)
    # No idle sleep while the job holds the lock.
    if [[ -x /usr/bin/caffeinate ]]; then /usr/bin/caffeinate -i /bin/cat >/dev/null; else /bin/cat >/dev/null; fi
    release
    """#

    /// Args: root, project slug, subfolder ("." for the project root), mode (`shell` or `argv`, with `-cc`
    /// added to use the compilation cache), then the command: one shell line, or the argv to run as is. Runs it in the mirror through `zsh -lc` (so
    /// Homebrew and Xcode paths from the login profile apply) in its own process group, passes its exit
    /// code on, and kills the whole group when stdin closes (the local caller was interrupted or died).
    public static let run = expandRoot + #"""
    dir=$root/$2/$3; mode=$4; shift 4

    """# + CompilationCache.runScriptPart + #"""
    cd -- "$dir" 2>/dev/null || { print -u2 -r -- "joiner remote: no folder $dir on the build Mac"; exit \#(missingFolderExit) }
    killtree() { local c; for c in $(/usr/bin/pgrep -P $1 2>/dev/null); do killtree $c $2; done; kill -$2 $1 2>/dev/null }
    launch=()
    [[ -x /usr/bin/perl ]] && launch=(/usr/bin/perl -e 'setpgrp(0,0); exec @ARGV or exit 127')
    if [[ $mode == shell ]]; then
      $launch /bin/zsh -lc "$1" </dev/null &
    else
      $launch /bin/zsh -lc 'exec "$@"' joiner "$@" </dev/null &
    fi
    job=$!
    { /bin/cat >/dev/null; kill -TERM -$job 2>/dev/null; killtree $job TERM; sleep 3; kill -KILL -$job 2>/dev/null; killtree $job KILL } <&0 &
    watch=$!
    wait $job; rc=$?
    killtree $watch TERM
    exit $rc
    """#

    /// Args: root, slug. Makes the mirror, prints its absolute path, then the previous manifest (one path
    /// per line), so the local side can work out which files to delete.
    public static let prepare = expandRoot + #"""
    mirror=$root/$2
    /bin/mkdir -p -- "$mirror/.joiner-sync" || exit 120
    print -r -- "${mirror:A}"
    /bin/cat -- "$mirror/.joiner-sync/manifest.tsv" 2>/dev/null || /bin/cat -- "$mirror/.joiner-sync/manifest" 2>/dev/null
    exit 0
    """#

    /// Args: root, slug, then paths to delete (relative to the mirror). Stdin: the new manifest. Deletes
    /// only files (never folders) whose resolved parent is inside the mirror, then saves the manifest.
    public static let finishSync = expandRoot + #"""
    mirror=$root/$2; shift 2
    cd -- "$mirror" || exit 120
    real=${PWD:A}
    for p in "$@"; do
      parent=${p:h}
      if [[ $parent == . ]]; then parent=$real; else parent=${${:-$real/$parent}:A}; fi
      [[ $parent == $real || $parent == $real/* ]] || continue
      [[ -d $p && ! -L $p ]] && continue
      /bin/rm -f -- "$p"
    done
    /bin/cat > .joiner-sync/manifest.tsv.new && /bin/mv -f .joiner-sync/manifest.tsv.new .joiner-sync/manifest.tsv
    /usr/bin/cut -f1 .joiner-sync/manifest.tsv > .joiner-sync/manifest
    """#

    /// Args: root, slug. Stdin: a tar stream, unpacked into the mirror (the sync path for hosts without rsync).
    public static let extract = expandRoot + #"""
    mirror=$root/$2
    cd -- "$mirror" 2>/dev/null || exit 125
    exec /usr/bin/tar -xf -
    """#

    /// Args: root, bytes that should be free, slug to keep. Frees space by deleting build products, never
    /// whole mirrors: a job may have left results there that nobody copied back. Oldest synced mirror first,
    /// stopping once enough is free. A product is a DerivedData folder (it holds `Build/Intermediates.noindex`
    /// or `ModuleCache.noindex`), `.build` next to Package.swift, `build` next to a Gradle file, or `target`
    /// next to Cargo.toml, and it must hold no synced file. Run it only while holding the lock. Prints the
    /// bytes freed.
    public static let prune = expandRoot + #"""
    want=$(( $2 / 1024 )); keep=$3
    freekb() { /bin/df -Pk "$root" 2>/dev/null | /usr/bin/awk 'NR==2 {print $4}'; }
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
        /usr/bin/awk -v p="$rel/" 'index($0,p)==1 {f=1; exit} END {exit !f}' "$manifest" && continue
        n=$(/usr/bin/du -sk -- "$d" 2>/dev/null | /usr/bin/cut -f1)
        /bin/rm -rf -- "$d" && total=$(( total + ${n:-0} ))
      done < <(/usr/bin/find "$mirror" -mindepth 1 -maxdepth 4 -type d -not -path '*/.git/*' 2>/dev/null)
    done < <(/usr/bin/stat -f '%m %N' -- "$root"/*/.joiner-sync/manifest(N) 2>/dev/null | /usr/bin/sort -n | /usr/bin/cut -d' ' -f2-)
    # xcodebuild without -derivedDataPath builds a mirror in Xcode's own folder: the same products, elsewhere.
    real=${root:A}
    for plist in "$HOME"/Library/Developer/Xcode/DerivedData/*/info.plist(N); do
      have=$(freekb); [[ ${have:-0} -ge $want ]] && break
      from=$(/usr/bin/plutil -extract WorkspacePath raw -o - "$plist" 2>/dev/null)
      [[ $from == $real/* || $from == $root/* ]] || continue
      [[ -n $keep && $from == */$keep/* ]] && continue
      d=${plist%/info.plist}
      [[ -L $d ]] && continue
      n=$(/usr/bin/du -sk -- "$d" 2>/dev/null | /usr/bin/cut -f1)
      /bin/rm -rf -- "$d" && total=$(( total + ${n:-0} ))
    done
    echo $(( total * 1024 ))
    """#

    /// Args: root. Deletes every mirror (not the lock) and prints the bytes freed.
    public static let clean = expandRoot + #"""
    kb=0
    for d in "$root"/*(N) "$root"/.[^.]*(N); do
      [[ ${d:t} == .joiner-lock || ${d:t} == .joiner-lock.break || ${d:t} == .joiner-sims ]] && continue
      n=$(/usr/bin/du -sk -- "$d" 2>/dev/null | /usr/bin/cut -f1); kb=$(( kb + ${n:-0} ))
      /bin/rm -rf -- "$d"
    done
    print -r -- $(( kb * 1024 ))
    """#

    /// Args: root, slug, then paths relative to the mirror. Writes a tar of them to stdout.
    public static let pull = expandRoot + #"""
    mirror=$root/$2; shift 2
    cd -- "$mirror" || exit 120
    real=${PWD:A}
    missing=0
    for p in "$@"; do
      if [[ ! -e $p && ! -L $p ]]; then print -u2 -r -- "joiner remote: $p was not found in the mirror on the build Mac"; missing=1; continue; fi
      r=${${:-$real/$p}:A}
      [[ $r == $real/* ]] || { print -u2 -r -- "joiner remote: $p leads outside the mirror"; missing=1 }
    done
    (( missing )) && exit 3
    exec /usr/bin/tar -cf - "$@"
    """#

    /// Args: root. Sections for `BuildHostHealthParser`.
    public static let probe = expandRoot + aliveFunction + #"""
    lock=$root/.joiner-lock
    print -r -- "@@home"; print -r -- "$HOME"
    print -r -- "@@lock"
    if [[ -d $lock ]]; then
      pid=$(/bin/cat -- "$lock/pid" 2>/dev/null)
      if alive "$pid"; then
        print -r -- "pid=$pid"
        print -r -- "since=$(/bin/cat -- "$lock/since" 2>/dev/null)"
        print -r -- "label=$(/bin/cat -- "$lock/label" 2>/dev/null)"
      fi
    fi
    print -r -- "@@xcode"; /usr/bin/xcodebuild -version 2>&1 | /usr/bin/head -n 4
    print -r -- "@@batt"; /usr/bin/pmset -g batt 2>&1
    print -r -- "@@therm"; /usr/bin/pmset -g therm 2>&1
    print -r -- "@@mem"; /usr/bin/memory_pressure -Q 2>&1
    print -r -- "@@df"; /bin/df -k "$HOME" 2>&1
    print -r -- "@@os"; print -r -- mac; /usr/bin/sw_vers -productVersion 2>/dev/null
    print -r -- "@@cpu"
    print -r -- "count=$(/usr/sbin/sysctl -n hw.ncpu 2>/dev/null)"
    print -r -- "load1=$(/usr/sbin/sysctl -n vm.loadavg 2>/dev/null | /usr/bin/awk '{gsub(/[{}]/,""); print $1}')"
    print -r -- "@@tools"
    /bin/zsh -lc 'tv() { command -v $1 >/dev/null 2>&1 || return 0; local v; v=$("$@" 2>&1 </dev/null | head -n 1); print -r -- "${1:t}=${v:-found}"; }
      tv swift --version; tv cargo --version; tv node --version; tv go version; tv docker --version; tv dotnet --version
      command -v gradle >/dev/null 2>&1 && print gradle=found
      /usr/libexec/java_home >/dev/null 2>&1 && print java=found
      for d in "$ANDROID_HOME" "$ANDROID_SDK_ROOT"; do [[ -n $d && -d $d/platforms ]] && { print android=found; break; }; done' 2>/dev/null </dev/null
    if [[ ${2:-0} == 1 ]]; then print -r -- "@@mirror"; /usr/bin/du -sk "$root" 2>/dev/null | /usr/bin/cut -f1; fi
    print -r -- "@@end"
    """#

    /// The command line for `script` with these arguments, ready for sshd (or a local `zsh -c`).
    public static func commandLine(_ script: String, role: String, _ args: [String]) -> String {
        ShellQuote.join(["/bin/zsh", "-c", script, "joiner-" + role] + args)
    }
}
