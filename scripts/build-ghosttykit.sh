#!/bin/zsh
# Builds the Ghostty engine JoinerCode links (GhosttyKit.xcframework, macOS arm64) from a tagged
# upstream Ghostty release with libghostty-spm's patch stack, and drops it into the local package
# Vendor/libghostty-spm, which carries libghostty-spm's Swift wrapper (GhosttyTerminal) unchanged.
#
#   scripts/build-ghosttykit.sh                 rebuild what Vendor/libghostty-spm/ENGINE names
#   scripts/build-ghosttykit.sh --ref v1.4.1    build another upstream tag or commit
#   scripts/build-ghosttykit.sh --spm-ref 2.2.2026110201   take the patch stack and Swift wrapper
#                                               from another libghostty-spm release
#   --archs "aarch64-macos x86_64-macos"        add the Intel slice (default: arm64 only)
#   --no-lock                                   the caller already holds scripts/with-build-lock.sh
#
# How it works: libghostty-spm (pinned by SPM_REF) is checked out in the work directory, the
# patches in Vendor/libghostty-spm/Patches replace its same-named ones (our rebases onto newer
# upstream tags), and its own Script/build-ghostty.sh compiles each target. Nothing in this repo
# is touched until the xcframework is complete. ENGINE records what was built.
#
# Needs: Zig matching the tag's build.zig.zon `minimum_zig_version` (taken from ~/.local/zig first,
# then PATH; install from ziglang.org into ~/.local/zig), an Xcode whose `xcrun metal` works
# (any installed Xcode is tried), git, about 4 GB free in the work directory, 5 to 15 minutes.
# The work directory (GHOSTTYKIT_WORK, default ~/Library/Caches/JoinerCode/ghosttykit) keeps the
# clones and Zig caches so a rebuild of the same inputs is fast; delete it to reclaim the space.
set -euo pipefail
cd "${0:A:h}/.."
ROOT=$PWD
PKG="$ROOT/Vendor/libghostty-spm"
ENGINE_FILE="$PKG/ENGINE"
WORK=${GHOSTTYKIT_WORK:-$HOME/Library/Caches/JoinerCode/ghosttykit}
SPM_URL="https://github.com/Lakr233/libghostty-spm.git"
UPSTREAM_URL="https://github.com/ghostty-org/ghostty.git"

log() { print -r -- "[ghosttykit] $*" >&2 }
die() { log "$*"; exit 1 }

engine_value() { [[ -f $ENGINE_FILE ]] && sed -nE "s/^$1=(.*)$/\\1/p" "$ENGINE_FILE" | head -1 || true }

ref=$(engine_value GHOSTTY_REF) spm_ref=$(engine_value SPM_REF) archs="aarch64-macos" use_lock=1
while (( $# )); do
  case $1 in
    --ref) ref=${2:?--ref needs a tag or commit}; shift ;;
    --spm-ref) spm_ref=${2:?--spm-ref needs a libghostty-spm tag}; shift ;;
    --archs) archs=${2:?--archs needs a list}; shift ;;
    --no-lock) use_lock=0 ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    *) die "unknown option $1" ;;
  esac
  shift
done
[[ -n $ref ]] || die "no Ghostty ref: pass --ref or restore $ENGINE_FILE"
[[ -n $spm_ref ]] || die "no libghostty-spm ref: pass --spm-ref or restore $ENGINE_FILE"

mkdir -p "$WORK"
free_gb=$(df -g "$WORK" | awk 'NR==2{print $4}')
(( free_gb >= 6 )) || die "only ${free_gb} GB free in $WORK; need about 6"

# MARK: Sources

if [[ ! -d $WORK/ghostty/.git ]]; then
  log "cloning Ghostty"
  git clone -q --filter=blob:none "$UPSTREAM_URL" "$WORK/ghostty"
fi
git -C "$WORK/ghostty" fetch -q --tags --force origin
commit=$(git -C "$WORK/ghostty" rev-parse --verify "$ref^{commit}") || die "no Ghostty ref $ref"
# A dedicated worktree, reset to the pristine ref on every run: the patch stack edits it in place.
src="$WORK/ghostty-src"
if [[ ! -d $src ]]; then git -C "$WORK/ghostty" worktree add -q --detach "$src" "$commit"; fi
git -C "$src" checkout -q --detach --force "$commit"
git -C "$src" reset -q --hard "$commit"
git -C "$src" clean -fdxq -e zig-out -e .zig-cache

if [[ ! -d $WORK/spm/.git ]]; then
  log "cloning libghostty-spm"
  git clone -q "$SPM_URL" "$WORK/spm"
fi
git -C "$WORK/spm" fetch -q --tags --force origin
spm_commit=$(git -C "$WORK/spm" rev-parse --verify "$spm_ref^{commit}") || die "no libghostty-spm ref $spm_ref"
git -C "$WORK/spm" checkout -q --detach --force "$spm_commit"
git -C "$WORK/spm" clean -fdq -e build
for p in "$PKG"/Patches/*(N); do
  [[ ${p:t} == README.md ]] && continue
  cp "$p" "$WORK/spm/Patches/ghostty/${p:t}"
  log "using JoinerCode's ${p:t}"
done
print -r -- "$commit" > "$WORK/spm/Ghostty.ref"

# MARK: Toolchains

want_zig=$(sed -nE 's/.*minimum_zig_version = "([^"]+)".*/\1/p' "$src/build.zig.zon")
zig_bin=""
for z in "$HOME/.local/zig/zig" "$HOME/.local/zig-$want_zig/zig" ${commands[zig]:-}; do
  [[ -x $z ]] || continue
  [[ $("$z" version) == "$want_zig" ]] && { zig_bin=$z; break }
done
[[ -n $zig_bin ]] || die "need Zig $want_zig (https://ziglang.org/download/ into ~/.local/zig)"
export PATH="${zig_bin:h}:$PATH"

# Ghostty compiles its Metal shaders with `xcrun metal`; not every Xcode has the toolchain.
dev_dir=""
for d in "${DEVELOPER_DIR:-$(xcode-select -p)}" /Applications/Xcode*.app/Contents/Developer(N); do
  DEVELOPER_DIR=$d xcrun metal --version >/dev/null 2>&1 && { dev_dir=$d; break }
done
[[ -n $dev_dir ]] || die "no Xcode with a Metal toolchain (xcodebuild -downloadComponent MetalToolchain)"
export DEVELOPER_DIR=$dev_dir
# Zig 0.17 renamed the optimize modes (ReleaseFast is now `fast`).
optimize=fast
[[ $want_zig == 0.1[0-6].* ]] && optimize=ReleaseFast
log "Ghostty $ref ($commit), libghostty-spm $spm_ref, zig $want_zig, $dev_dir"

# MARK: Build

stage="$WORK/stage"
rm -rf "$stage"; mkdir -p "$stage/macosx/lib"
build_cmd=(env ZIG_OPTIMIZE=$optimize BUILD_CACHE_ROOT="$WORK/cache" zsh -c '
  set -e; spm=$1; src=$2; stage=$3; shift 3
  for target in "$@"; do "$spm/Script/build-ghostty.sh" "$src" "$target" "$stage/.intermediates/$target"; done
' _ "$WORK/spm" "$src" "$stage" ${=archs})
if (( use_lock )); then "$ROOT/scripts/with-build-lock.sh" "${build_cmd[@]}"; else "${build_cmd[@]}"; fi

targets=(${=archs})
libs=()
for target in $targets; do libs+=("$stage/.intermediates/$target/lib/libghostty.a"); done
cp -R "$stage/.intermediates/$targets[1]/include" "$stage/macosx/include"
if (( ${#libs} == 1 )); then cp "$libs[1]" "$stage/macosx/lib/libghostty.a"
else lipo -create "${libs[@]}" -output "$stage/macosx/lib/libghostty.a"; fi
# libghostty-spm's merge script also demands a universal macOS slice; arm64-only is our default.
xcodebuild -create-xcframework -library "$stage/macosx/lib/libghostty.a" -headers "$stage/macosx/include" \
  -output "$stage/GhosttyKit.xcframework" >/dev/null

# MARK: Install

# The Swift wrapper moves with the patch stack: refresh it when the libghostty-spm ref changed.
if [[ $(engine_value SPM_COMMIT) != "$spm_commit" || ! -d $PKG/Sources/GhosttyTerminal ]]; then
  log "copying libghostty-spm $spm_ref's Swift wrapper into Vendor/libghostty-spm/Sources"
  rm -rf "$PKG/Sources/GhosttyKit" "$PKG/Sources/GhosttyTerminal"
  mkdir -p "$PKG/Sources"
  cp -R "$WORK/spm/Sources/GhosttyKit" "$WORK/spm/Sources/GhosttyTerminal" "$PKG/Sources/"
  cp "$WORK/spm/LICENSE" "$PKG/LICENSE"
fi
rm -rf "$PKG/GhosttyKit.xcframework"
cp -R "$stage/GhosttyKit.xcframework" "$PKG/GhosttyKit.xcframework"
sha=$(shasum -a 256 "$PKG/GhosttyKit.xcframework/macos-"*/libghostty.a | awk '{print $1}')
cat > "$ENGINE_FILE" <<EOF
# Written by scripts/build-ghosttykit.sh: what Vendor/libghostty-spm/GhosttyKit.xcframework was built
# from. The xcframework itself is not in git; run the script to recreate it.
GHOSTTY_REF=$ref
GHOSTTY_COMMIT=$commit
SPM_REF=$spm_ref
SPM_COMMIT=$spm_commit
ZIG_VERSION=$want_zig
ARCHS=$archs
LIBGHOSTTY_SHA256=$sha
BUILT=$(date -u +%Y-%m-%dT%H:%MZ)
EOF
rm -rf "$stage"
log "installed $PKG/GhosttyKit.xcframework ($(du -sh "$PKG/GhosttyKit.xcframework" | cut -f1))"
log "work directory $WORK uses $(du -sh "$WORK" | cut -f1); delete it to reclaim the space"
