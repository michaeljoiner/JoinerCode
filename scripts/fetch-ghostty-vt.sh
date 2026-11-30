#!/bin/zsh
# Installs upstream Ghostty's prebuilt libghostty-vt (parser, terminal state, formatter; no renderer,
# no PTY) as Vendor/GhosttyVt/ghostty-vt.xcframework, the binary target behind the daemon's
# ScreenModel (Sources/JoinerDaemonKit/GhosttyVTScreen.swift).
#
#   scripts/fetch-ghostty-vt.sh            install the pinned build (Vendor/GhosttyVt/PIN)
#   scripts/fetch-ghostty-vt.sh --update   take the current `tip` build and rewrite PIN
#
# Upstream only publishes this on the moving `tip` release, so the pin is the zip's SHA-256 plus
# the commit `tip` pointed at. Every download is checked against Ghostty's minisign key (the one
# in their PACKAGING.md) before anything else; the zip is not codesigned. Verified zips are kept in
# ~/Library/Caches/JoinerCode/ghostty-vt, so the pinned build can be reinstalled after `tip` moves.
# Only the macOS slice is installed (about 26 MB). The C API is not 1.0 yet: an --update can break
# the build, and GhosttyVTScreen.swift is the only file that has to follow it.
set -euo pipefail
cd "${0:A:h}/.."
DIR=Vendor/GhosttyVt
PIN=$DIR/PIN
OUT=$DIR/ghostty-vt.xcframework
CACHE=${GHOSTTY_VT_CACHE:-$HOME/Library/Caches/JoinerCode/ghostty-vt}
BASE=https://github.com/ghostty-org/ghostty/releases/download/tip
PUBKEY=RWQlAjJC23149WL2sEpT/l0QKy7hMIFhYdQOFy0Z7z7PbneUgvlsnYcV

log() { print -r -- "[ghostty-vt] $*" >&2 }
die() { log "$*"; exit 1 }
pin() { sed -nE "s/^$1=(.*)$/\\1/p" "$PIN" 2>/dev/null | head -1 }

update=0
case ${1:-} in
  --update) update=1 ;;
  "") ;;
  -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
  *) die "unknown option $1" ;;
esac

want_sha=$(pin ZIP_SHA256 || true)
if (( ! update )) && [[ -n $want_sha && -f $OUT/.zip-sha256 && $(cat $OUT/.zip-sha256) == "$want_sha" ]]; then
  log "already installed ($want_sha)"; exit 0
fi

# minisign signature check (Ed25519 over BLAKE2b-512, "ED" prehashed form) with Python's
# `cryptography`, or the minisign tool when it is installed.
verify() {  # verify <file> <file.minisig>
  if command -v minisign >/dev/null; then minisign -Vm "$1" -x "$2" -P "$PUBKEY" >/dev/null; return; fi
  python3 -I - "$PUBKEY" "$1" "$2" <<'PY'
import base64, hashlib, sys
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
pk = base64.b64decode(sys.argv[1]); assert pk[:2] == b"Ed"
lines = open(sys.argv[3]).read().splitlines()
sig = base64.b64decode(lines[1])
assert sig[2:10] == pk[2:10], "signed with a different key"
data = open(sys.argv[2], "rb").read()
key = Ed25519PublicKey.from_public_bytes(pk[10:42])
key.verify(sig[10:74], hashlib.blake2b(data).digest() if sig[:2] == b"ED" else data)
trusted = lines[2].split(":", 1)[1].strip()
key.verify(base64.b64decode(lines[3]), sig[10:74] + trusted.encode())
PY
}

mkdir -p "$CACHE"
zip=""
if (( ! update )) && [[ -n $want_sha && -f $CACHE/$want_sha.zip ]]; then
  zip=$CACHE/$want_sha.zip
  verify "$zip" "$zip.minisig" || die "cached $zip fails its signature check"
else
  tmp=$(mktemp -d "$CACHE/dl.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  log "downloading the tip build"
  curl -fsSL -o "$tmp/vt.zip" "$BASE/ghostty-vt.xcframework.zip"
  curl -fsSL -o "$tmp/vt.zip.minisig" "$BASE/ghostty-vt.xcframework.zip.minisig"
  verify "$tmp/vt.zip" "$tmp/vt.zip.minisig" || die "signature check failed; not installing"
  got=$(shasum -a 256 "$tmp/vt.zip" | awk '{print $1}')
  if (( ! update )) && [[ -n $want_sha && $got != "$want_sha" ]]; then
    die "tip moved (now $got, pinned $want_sha) and the pinned zip is not cached. Run with --update to take the new build after reading upstream's changes."
  fi
  mv "$tmp/vt.zip" "$CACHE/$got.zip"; mv "$tmp/vt.zip.minisig" "$CACHE/$got.zip.minisig"
  zip=$CACHE/$got.zip
  if (( update )); then
    commit=$(git ls-remote https://github.com/ghostty-org/ghostty.git 'refs/tags/tip^{}' | awk '{print $1}')
    signed=$(sed -nE 's/.*timestamp:([0-9]+).*/\1/p' "$zip.minisig")
    mkdir -p "$DIR"
    cat > "$PIN" <<EOF
# Written by scripts/fetch-ghostty-vt.sh --update. Upstream's tip build of libghostty-vt.
COMMIT=$commit
ZIP_SHA256=$got
SIGNED=$(date -u -r "${signed:-0}" +%Y-%m-%dT%H:%MZ)
MINISIGN_KEY=$PUBKEY
EOF
    log "pinned $got (ghostty $commit)"
  fi
fi

sha=$(shasum -a 256 "$zip" | awk '{print $1}')
x=$(mktemp -d "$CACHE/x.XXXXXX")
ditto -x -k "$zip" "$x"
slice=$(print -r -- "$x"/ghostty-vt.xcframework/macos-*(N[1]))
[[ -n $slice && -f $slice/libghostty-vt.a ]] || { rm -rf "$x"; die "no macOS slice in the zip"; }
rm -rf "$OUT"; mkdir -p "$DIR"
# SwiftPM merges every binary target's headers into one include directory, and CTailscale already
# owns include/module.modulemap. Clang also finds a module by looking for a directory named after
# it, so the module map moves into GhosttyVt/ and points back at the ghostty/ headers beside it.
hdrs="$x/headers"; mkdir -p "$hdrs/GhosttyVt"; cp -R "$slice/Headers/ghostty" "$hdrs/ghostty"
sed 's|"ghostty/vt.h"|"../ghostty/vt.h"|' "$slice/Headers/module.modulemap" > "$hdrs/GhosttyVt/module.modulemap"
grep -q 'umbrella header "../ghostty/vt.h"' "$hdrs/GhosttyVt/module.modulemap" || { rm -rf "$x"; die "unexpected module map"; }
xcodebuild -create-xcframework -library "$slice/libghostty-vt.a" -headers "$hdrs" -output "$OUT" >/dev/null
print -r -- "$sha" > "$OUT/.zip-sha256"
rm -rf "$x"
log "installed $OUT ($(du -sh "$OUT" | cut -f1))"
