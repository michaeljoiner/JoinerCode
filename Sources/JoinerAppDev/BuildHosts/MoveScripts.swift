import Foundation

/// The host side of moving an agent, in a shell subset both zsh (Mac) and bash (Linux) run the same way.
/// Everything lands in `~/JoinerMoved/<name>`, outside the build folder, so cleaning mirrors never touches it.
/// Every removal names its target with `${var:?}`: an empty value stops the script instead of widening it.
enum MoveScripts {
    static let common = #"""
    say() { printf 'joiner remote: %s\n' "$1" >&2; }
    name=${2:?}
    mkdir -p -- "${HOME:?}/JoinerMoved" || exit 120
    base=$(cd -P -- "$HOME/JoinerMoved" && pwd -P) || exit 120
    dest=${base:?}/$name
    login=/bin/zsh; [ -x "$login" ] || login=/bin/bash
    PATH=$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin; export PATH
    config=$("$login" -lc 'printf "%s" "$CLAUDE_CONFIG_DIR"' 2>/dev/null </dev/null)
    [ -n "$config" ] || config=$HOME/.claude

    """#

    /// Args: root, name. Prints `key=value` lines: dest, exists, config, claude (its version, empty when
    /// missing), git, free (KB).
    static let prep = common + #"""
    printf 'dest=%s\n' "$dest"
    if [ -e "$dest" ]; then echo exists=1; else echo exists=0; fi
    printf 'config=%s\n' "$config"
    printf 'claude=%s\n' "$(claude --version 2>/dev/null </dev/null | head -n 1)"
    printf 'git=%s\n' "$(git --version 2>/dev/null)"
    printf 'free=%s\n' "$(df -Pk "$base" 2>/dev/null | awk 'NR==2 {print $4}')"
    """#

    /// Args: root, name, move id, head commit (`-` when history was left out), branch, snapshot commit, origin
    /// URL or empty, conversation id, Claude's folder name for the working directory. Stdin: a tar holding
    /// `work.bundle` and `session/`. Builds the project with its uncommitted work uncommitted again, then puts
    /// the conversation where Claude Code looks for it. Nothing that exists is overwritten.
    static let bringIn = common + #"""
    move=${3:?}; head=${4:?}; branch=${5:?}; snap=${6:?}; origin=$7; conv=${8:?}; folder=${9:?}
    if [ -e "$dest" ]; then say "$dest already exists"; exit 4; fi
    talk=$config/projects/$folder
    if [ -e "$talk/$conv.jsonl" ]; then say "that conversation is already there ($talk/$conv.jsonl)"; exit 4; fi
    tmp=$(mktemp -d "$base/.in.XXXXXX") || exit 120
    drop() { rm -rf -- "${base:?}/${tmp##*/}"; }
    fail() { say "$1"; cd /; drop; exit 5; }
    trap 'cd /; drop; exit 129' HUP INT TERM
    tar -xf - -C "$tmp" || fail "the upload was cut off"
    [ -f "$tmp/session/$conv.jsonl" ] || fail "the upload has no conversation"
    git init -q "$tmp/work" && cd -- "$tmp/work" || fail "git init failed"
    git fetch -q "$tmp/work.bundle" refs/joiner/move:refs/joiner/move || fail "the bundle could not be read"
    [ "$(git rev-parse refs/joiner/move)" = "$snap" ] || fail "the bundle holds another commit"
    [ "$head" = - ] && head=$snap
    git update-ref "refs/heads/$branch" "$head" && git symbolic-ref HEAD "refs/heads/$branch" || fail "could not set the branch"
    git read-tree --reset -u refs/joiner/move && git read-tree "$head" || fail "the files could not be written"
    git update-index -q --refresh >/dev/null 2>&1
    git update-ref -d refs/joiner/move
    [ -n "$origin" ] && git remote add origin "$origin"
    bytes=$(wc -c < "$tmp/session/$conv.jsonl" | tr -d ' ')
    printf '%s\n%s\n%s\n' "$move" "$head" "$bytes" > .git/joiner-move
    cd / || exit 120
    mkdir -p -- "$talk" || fail "could not write to $talk"
    mv -- "$tmp/work" "$dest" || fail "could not move the project into place"
    if [ -d "$tmp/session/$conv" ]; then mv -- "$tmp/session/$conv" "$talk/$conv"; fi
    mv -- "$tmp/session/$conv.jsonl" "$talk/$conv.jsonl" || fail "could not write the conversation"
    drop
    echo JOINER-MOVED
    """#

    /// Args: root, name, move id, conversation id, Claude's folder name. Deletes what `movein` made, but only
    /// while nobody has worked there: same commit, no file changed since, conversation not grown.
    static let undo = common + #"""
    move=${3:?}; conv=${4:?}; folder=${5:?}; talk=${config:?}/projects/$folder
    [ -d "$dest" ] || { echo JOINER-GONE; exit 0; }
    mark=$dest/.git/joiner-move
    [ "$(sed -n 1p "$mark" 2>/dev/null)" = "$move" ] || { say "$dest was not made by this move; left alone"; exit 4; }
    now=$(wc -c < "$talk/$conv.jsonl" 2>/dev/null | tr -d ' ')
    if [ "$(git -C "$dest" rev-parse HEAD 2>/dev/null)" != "$(sed -n 2p "$mark")" ] \
       || [ "${now:-0}" != "$(sed -n 3p "$mark")" ] \
       || [ -n "$(find "$dest" -path "$dest/.git" -prune -o -type f -newer "$mark" -print 2>/dev/null | head -n 1)" ]; then
      say "the agent has already worked in $dest; left alone"; exit 4
    fi
    rm -rf -- "${base:?}/${name:?}"
    rm -rf -- "${talk:?}/${conv:?}"
    rm -f -- "${talk:?}/${conv:?}.jsonl"
    rmdir -- "$talk" 2>/dev/null
    echo JOINER-GONE
    """#
}
