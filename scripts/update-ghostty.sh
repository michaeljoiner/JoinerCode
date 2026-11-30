#!/bin/zsh
# Keeps the Ghostty engine JoinerCode ships current. Two ways to ship it, and this script moves
# between them (only after the terminal builds and its tests pass; otherwise everything is put back):
#
#   local     Package.swift depends on Vendor/libghostty-spm: libghostty-spm's Swift wrapper plus an
#             engine we build ourselves from a tagged Ghostty release (scripts/build-ghosttykit.sh).
#   upstream  Package.swift depends on Lakr233/libghostty-spm at an exact release, which ships a
#             prebuilt engine.
#
#   scripts/update-ghostty.sh --check        report only; exit 0 when nothing to do, 3 when there is
#   scripts/update-ghostty.sh                do the sensible thing:
#                                              local + libghostty-spm caught up  -> switch to upstream
#                                              local + newer Ghostty release     -> rebuild ours from it
#                                              upstream + newer libghostty-spm   -> move the pin
#   scripts/update-ghostty.sh --rebuild [TAG]  rebuild the local engine from TAG (default: newest release)
#   scripts/update-ghostty.sh --to-upstream [RELEASE]  switch to libghostty-spm RELEASE (default: newest)
#   --allow-major                            also take a libghostty-spm major (the wrapper's Swift API broke)
#   --report FILE                            where the markdown report goes (default build/ghostty-update.md)
#
# "Caught up" means the newest libghostty-spm release's engine contains our engine's Ghostty release
# tag and its Swift wrapper is still API compatible (same major).
# Builds and tests run through scripts/with-build-lock.sh. Needs git and curl; uses gh when it is
# installed and signed in (falls back to anonymous GitHub API calls). Never files anything upstream.
set -euo pipefail
cd "${0:A:h}/.."
ROOT=$PWD

PKG_URL="https://github.com/Lakr233/libghostty-spm.git"
PKG_SLUG="Lakr233/libghostty-spm"
RAW="https://raw.githubusercontent.com/$PKG_SLUG"
UPSTREAM_SLUG="ghostty-org/ghostty"
PIN_FILE="Sources/JoinerTerminal/GhosttyPin.swift"
ENGINE_FILE="Vendor/libghostty-spm/ENGINE"
MAX_DOWNLOAD_MB=500
MIN_FREE_GB=8

mode=apply action="" target="" allow_major=0 report="build/ghostty-update.md"
while (( $# )); do
  case $1 in
    --check) mode=check ;;
    --rebuild) action=rebuild; [[ ${2:-} == -* || -z ${2:-} ]] || { target=$2; shift } ;;
    --to-upstream) action=upstream; [[ ${2:-} == -* || -z ${2:-} ]] || { target=$2; shift } ;;
    --allow-major) allow_major=1 ;;
    --report) report=${2:?--report needs a path}; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "update-ghostty: unknown option $1" >&2; exit 64 ;;
  esac
  shift
done
mkdir -p "${report:h}"

log() { print -r -- "[ghostty] $*" >&2 }
die() { log "$*"; exit 1 }

gh_api() {  # gh_api <path> : JSON from the GitHub API
  if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then gh api "$1"
  else curl -fsSL -H "Accept: application/vnd.github+json" "https://api.github.com/$1"; fi
}

json_field() {  # json_field <python expression on `d`> : reads JSON on stdin
  /usr/bin/python3 -I -c "import json,sys
d=json.load(sys.stdin)
try:
    v=$1
except Exception:
    v=''
print(v if v is not None else '')"
}

engine_value() { [[ -f $ENGINE_FILE ]] && sed -nE "s/^$1=(.*)$/\\1/p" "$ENGINE_FILE" | head -1 || true }

resolved_version() {
  /usr/bin/python3 -I -c "import json
d=json.load(open('Package.resolved'))
print(next((p['state'].get('version','') for p in d['pins'] if p['identity']=='libghostty-spm'),''))"
}

manifest_asset() {  # manifest_asset <tag> : prints "<url> <checksum>" of the libghostty binary target
  curl -fsSL "$RAW/$1/Package.swift" | /usr/bin/python3 -I -c "import re,sys
s=sys.stdin.read()
u=re.search(r'url:\s*\"([^\"]+GhosttyKit\.xcframework\.zip)\"',s)
c=re.search(r'checksum:\s*\"([0-9a-f]{64})\"',s)
print((u.group(1) if u else ''), (c.group(1) if c else ''))"
}

asset_commit() { [[ $1 =~ 'upstream\.([0-9a-f]{12})' ]] && print -r -- $match[1] || print -r -- "" }

# MARK: What we have

grep -q 'libghostty-spm' Package.swift || die "Package.swift has no libghostty-spm dependency"
if grep -q 'package(path: "Vendor/libghostty-spm")' Package.swift; then ship=local; else ship=upstream; fi

have_ref="" have_commit="" have_spm=""
if [[ $ship == local ]]; then
  have_ref=$(engine_value GHOSTTY_REF); have_commit=$(engine_value GHOSTTY_COMMIT); have_spm=$(engine_value SPM_REF)
  [[ -n $have_commit && -n $have_spm ]] || die "$ENGINE_FILE is missing: run scripts/build-ghosttykit.sh --ref <tag> --spm-ref <release>"
else
  have_spm=$(resolved_version)
  [[ -n $have_spm ]] || die "no libghostty-spm pin in Package.resolved"
  read have_url _ <<< "$(manifest_asset "$have_spm")"
  have_commit=$(asset_commit "$have_url")
fi

# MARK: What exists

tags=$(git ls-remote --tags --refs "$PKG_URL" | awk -F/ '{print $3}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V)
[[ -n $tags ]] || die "could not list libghostty-spm tags"
spm_newest=$(print -r -- "$tags" | tail -1)
major=${have_spm%%.*}
spm_same_major=$(print -r -- "$tags" | grep -E "^${major}\." | tail -1)
spm_candidate=$spm_same_major; (( allow_major )) && spm_candidate=$spm_newest
read spm_url spm_sum <<< "$(manifest_asset "$spm_candidate")"
spm_engine=$(asset_commit "$spm_url")

up_release=$(git ls-remote --tags --refs "https://github.com/$UPSTREAM_SLUG.git" 'v*' | awk -F/ '{print $3}' \
  | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)

# Does libghostty-spm's newest engine contain our engine's tag (or commit)?
caught_up=0 caught_note=""
if [[ -n $spm_engine && -n $have_commit ]]; then
  base=${have_ref:-$have_commit}
  rel=$(gh_api "repos/$UPSTREAM_SLUG/compare/$base...$spm_engine" | json_field "d['status']+' ahead '+str(d['ahead_by'])+' behind '+str(d['behind_by'])" || true)
  case $rel in
    identical*|ahead*) caught_up=1; caught_note="its engine ($spm_engine) contains ours ($base)" ;;
    *) caught_note="its engine ($spm_engine) does not contain ours ($base): $rel" ;;
  esac
fi
rebuild_to=""
if [[ $ship == local && -n $up_release && $up_release != "$have_ref" ]]; then
  [[ $(print -r -- "$have_ref"$'\n'"$up_release" | sort -V | tail -1) == "$up_release" ]] && rebuild_to=$up_release
fi

{
  print -r -- "# Ghostty engine update check ($(date -u +%Y-%m-%dT%H:%MZ))"
  print
  print -r -- "- Shipping: **$ship**. Engine \`${have_ref:+$have_ref }${have_commit:-?}\`, libghostty-spm \`$have_spm\`."
  print -r -- "- Newest libghostty-spm release (same major): \`$spm_candidate\`${spm_engine:+, engine \`$spm_engine\`}; ${caught_note:-engine unknown}."
  [[ $spm_newest != "$spm_same_major" ]] && print -r -- "- A new libghostty-spm major exists: \`$spm_newest\`. Take it with \`--allow-major\` after reading its notes."
  [[ -n $up_release ]] && print -r -- "- Newest upstream Ghostty release: \`$up_release\`."
  [[ -n $rebuild_to ]] && print -r -- "- Upstream has \`$rebuild_to\`, newer than our \`$have_ref\`: \`--rebuild\` builds it with our patch stack."
  if [[ $ship == local ]] && (( caught_up )); then
    print -r -- "- libghostty-spm has caught up: \`--to-upstream\` drops our local build and depends on it again."
  fi
  [[ $ship == upstream && $spm_candidate != "$have_spm" ]] && print -r -- "- Wrapper changes: https://github.com/$PKG_SLUG/compare/$have_spm...$spm_candidate"
} > "$report"

# Decide.
if [[ -z $action ]]; then
  if [[ $ship == local ]]; then
    if (( caught_up )); then action=upstream; target=$spm_candidate
    elif [[ -n $rebuild_to ]]; then action=rebuild; target=$rebuild_to
    else action=none; fi
  else
    if [[ $spm_candidate != "$have_spm" && $(print -r -- "$have_spm"$'\n'"$spm_candidate" | sort -V | tail -1) == "$spm_candidate" ]]; then action=upstream; target=$spm_candidate
    else action=none; fi
  fi
fi
if [[ $action == none ]]; then log "nothing to do"; cat "$report"; exit 0; fi
[[ $action == upstream && -z $target ]] && target=$spm_candidate
[[ $action == rebuild && -z $target ]] && target=${rebuild_to:-$up_release}
[[ $action == rebuild && $ship == upstream ]] && die "--rebuild needs the local setup; Vendor/libghostty-spm and its ENGINE file are the starting point"
log "plan: $action ${target}"
if [[ $mode == check ]]; then cat "$report"; exit 3; fi

# MARK: Guards

free_gb=$(df -g / | awk 'NR==2{print $4}')
if [[ $action == upstream ]]; then
  print -r -- "$tags" | grep -qx -- "$target" || die "no libghostty-spm tag $target"
  read new_url new_sum <<< "$(manifest_asset "$target")"
  size_bytes=$(curl -sIL "$new_url" | awk 'tolower($1)=="content-length:"{n=$2} END{gsub("\r","",n); print n+0}')
  size_mb=$(( size_bytes / 1048576 ))
  (( size_mb <= MAX_DOWNLOAD_MB )) || die "engine download is ${size_mb} MB (limit ${MAX_DOWNLOAD_MB} MB); not applying"
  (( free_gb - (size_mb * 3 / 1024) - 1 >= MIN_FREE_GB )) || die "only ${free_gb} GB free; need ${MIN_FREE_GB} GB left after the update"
else
  (( free_gb >= MIN_FREE_GB + 6 )) || die "only ${free_gb} GB free; a rebuild needs about 6 plus ${MIN_FREE_GB}"
fi

# MARK: Apply, verify, or put everything back

backup=$(mktemp -d "${TMPDIR:-/tmp}/ghostty-update.XXXXXX")
cp Package.swift "$PIN_FILE" "$backup/"
[[ -f Package.resolved ]] && cp Package.resolved "$backup/"
[[ -f $ENGINE_FILE ]] && cp "$ENGINE_FILE" "$backup/ENGINE"
[[ -d Vendor/libghostty-spm/GhosttyKit.xcframework ]] && mv Vendor/libghostty-spm/GhosttyKit.xcframework "$backup/GhosttyKit.xcframework"
[[ -d Vendor/libghostty-spm/Sources ]] && cp -R Vendor/libghostty-spm/Sources "$backup/Sources"
restore() {
  log "restoring the previous engine and pins"
  cp "$backup/Package.swift" Package.swift
  [[ -f $backup/Package.resolved ]] && cp "$backup/Package.resolved" Package.resolved
  cp "$backup/${PIN_FILE:t}" "$PIN_FILE"
  [[ -f $backup/ENGINE ]] && cp "$backup/ENGINE" "$ENGINE_FILE"
  if [[ -d $backup/GhosttyKit.xcframework ]]; then
    rm -rf Vendor/libghostty-spm/GhosttyKit.xcframework; mv "$backup/GhosttyKit.xcframework" Vendor/libghostty-spm/
  fi
  if [[ -d $backup/Sources ]]; then rm -rf Vendor/libghostty-spm/Sources; cp -R "$backup/Sources" Vendor/libghostty-spm/Sources; fi
  scripts/with-build-lock.sh xcrun swift package resolve >/dev/null 2>&1 || true
}
fail() {
  restore
  { print; print -r -- "**Not applied:** $1" } >> "$report"
  cat "$report"; exit 1
}

new_package_version=$have_spm
if [[ $action == rebuild ]]; then
  log "rebuilding the engine from $target (Zig build, several minutes)"
  scripts/build-ghosttykit.sh --ref "$target" > "$backup/build-engine.log" 2>&1 \
    || { tail -30 "$backup/build-engine.log" >&2; fail "the engine build from $target failed (the patch stack probably needs a rebase; see Vendor/libghostty-spm/Patches)"; }
  new_package_version=$(engine_value SPM_REF)
else
  # Exact pin: a date-stamped release can swap the engine binary, so nothing moves without this script.
  if [[ $ship == local ]]; then
    sed -E -i '' "s|\\.package\\(path: \"Vendor/libghostty-spm\"\\)|.package(url: \"$PKG_URL\", exact: \"$target\")|" Package.swift
  else
    sed -E -i '' "/libghostty-spm\\.git/s/(from|exact): *\"[^\"]*\"/exact: \"$target\"/" Package.swift
  fi
  grep -q "exact: \"$target\"" Package.swift || fail "could not rewrite the dependency in Package.swift"
  new_package_version=$target
  log "resolving $target"
  scripts/with-build-lock.sh xcrun swift package update libghostty-spm || fail "swift package update failed"
  [[ $(resolved_version) == "$target" ]] || fail "Package.resolved did not move to $target"
fi
sed -E -i '' "s/(packageVersion = )\"[^\"]*\"/\\1\"$new_package_version\"/" "$PIN_FILE"
if [[ $action == rebuild ]]; then
  sed -E -i '' "s/(engineRef = )\"[^\"]*\"/\\1\"$(engine_value GHOSTTY_REF)\"/; s/(engineCommit = )\"[^\"]*\"/\\1\"$(engine_value GHOSTTY_COMMIT)\"/" "$PIN_FILE"
else
  sed -E -i '' "s/(engineRef = )\"[^\"]*\"/\\1\"\"/; s/(engineCommit = )\"[^\"]*\"/\\1\"$(asset_commit "$new_url")\"/" "$PIN_FILE"
fi

log "building JoinerTerminal"
build_log="$backup/build.log"
scripts/with-build-lock.sh xcrun swift build --target JoinerTerminal > "$build_log" 2>&1 \
  || { tail -40 "$build_log" >&2; fail "JoinerTerminal no longer builds (see output above)"; }
log "running JoinerTerminalTests (live surfaces required unless JOINER_GHOSTTY_REQUIRE_LIVE=0)"
test_log="$backup/test.log"
JOINER_GHOSTTY_REQUIRE_LIVE=${JOINER_GHOSTTY_REQUIRE_LIVE:-1} scripts/with-build-lock.sh xcrun swift test --filter JoinerTerminalTests \
  > "$test_log" 2>&1 || { tail -40 "$test_log" >&2; fail "JoinerTerminalTests failed (see output above)"; }

{
  print
  print -r -- "**Applied ($action $target).** \`JoinerTerminal\` builds and \`JoinerTerminalTests\` (live surfaces) pass."
  print
  print '```'
  grep -E "passed|failed|known issue" "$test_log" | tail -5
  print '```'
  print
  print -r -- "Before shipping: build the app (\`scripts/with-build-lock.sh scripts/build-app.sh\`), open a few agents, cmd-click a plain path, and close one with Ctrl-D."
} >> "$report"
rm -rf "$backup"
log "done: $action $target"
cat "$report"
