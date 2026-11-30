#!/bin/zsh
# Builds build/JoinerCode.app (Debug configuration compiled with -O, release helpers). Run through the lock:
#   scripts/with-build-lock.sh scripts/build-app.sh
# The app bundles joinerd (the daemon) and joiner (the CLI shim) in Contents/Helpers.
set -euo pipefail
cd "$(dirname "$0")/.."

# The terminal engines are gitignored binaries. A fresh checkout builds them once; later builds skip this.
# BUILD_APP_DRY_RUN=1 prints what would run and stops before any build.
GHOSTTYKIT="Vendor/libghostty-spm/GhosttyKit.xcframework"
GHOSTTYVT="Vendor/GhosttyVt/ghostty-vt.xcframework"
if [[ ! -d $GHOSTTYKIT ]]; then
  echo "build-app: $GHOSTTYKIT missing, running scripts/build-ghosttykit.sh (needs Zig, a few GB of disk and time)"
  [[ -n ${BUILD_APP_DRY_RUN:-} ]] || scripts/build-ghosttykit.sh
fi
if [[ ! -d $GHOSTTYVT ]]; then
  echo "build-app: $GHOSTTYVT missing, running scripts/fetch-ghostty-vt.sh"
  [[ -n ${BUILD_APP_DRY_RUN:-} ]] || scripts/fetch-ghostty-vt.sh
fi
[[ -z ${BUILD_APP_DRY_RUN:-} ]] || { echo "build-app: dry run, stopping before the build"; exit 0; }

# Xcode's swift (xcrun), so the compiler always matches the selected SDK; a swiftly toolchain on PATH may not.
# Helpers first, so the Xcode run script phase (project.yml) and the copy below find them.
xcrun swift build -c release --product joinerd
xcrun swift build -c release --product joiner

xcodegen generate --quiet
# Debug configuration (keeps DEBUG code paths and fast incremental builds) but compiled with -O, and
# without the debug dylib split. Unoptimized SwiftUI view code (the Reader, the sidebar) ran several times
# slower than release; the command-line settings also apply to the Swift package targets (JoinerMacUI and
# friends), which Xcode otherwise builds with -Onone.
xcodebuild -scheme JoinerCode -configuration Debug -derivedDataPath build/DerivedData \
  -destination 'platform=macOS,arch=arm64' \
  SWIFT_OPTIMIZATION_LEVEL=-O ENABLE_DEBUG_DYLIB=NO build | tail -n 25

APP="build/DerivedData/Build/Products/Debug/JoinerCode.app"
[[ -d "$APP" ]] || { echo "build-app: $APP missing" >&2; exit 1; }
rm -rf build/JoinerCode.app
cp -R "$APP" build/JoinerCode.app

# Sign with a real certificate, not ad hoc. macOS remembers permissions (Local Network, Files and Folders,
# keychain "Always Allow") by the code's designated requirement; an ad hoc signature's is its hash, so every
# build was a new app: the questions came back after each rebuild and System Settings gained one more
# joinerd row each time. A certificate's requirement (identifier + certificate name) stays the same.
# JOINER_SIGN_IDENTITY picks one; otherwise the first unexpired Apple Development identity; else ad hoc.
SIGN="${JOINER_SIGN_IDENTITY:-}"
if [[ -z $SIGN ]]; then
  while read -r hash name; do
    if security find-certificate -Z -a -c "${name//\"/}" -p 2>/dev/null | openssl x509 -noout -checkend 86400 >/dev/null 2>&1; then
      SIGN=$hash; break
    fi
  done < <(security find-identity -v -p codesigning | awk '/"Apple Development: /{h=$2; $1=$2=""; sub(/^ +/,""); print h, $0}')
fi
if [[ -z $SIGN ]]; then
  echo "build-app: no Apple Development identity found; signing ad hoc (macOS will ask for permissions again after each build)" >&2
  SIGN=-
fi
sign() {
  local out
  out=$(codesign --force --sign "$SIGN" --timestamp=none "$@" 2>&1) || { print -r -- "$out" >&2; return 1; }
}

HELPERS="build/JoinerCode.app/Contents/Helpers"
mkdir -p "$HELPERS" build/dSYMs
for bin in joinerd joiner; do
  src=".build/release/$bin"
  [[ -x "$src" ]] || { echo "build-app: $src missing" >&2; exit 1; }
  # Keep symbols for crash reports: SwiftPM writes a dSYM next to release binaries; make one if it didn't.
  rm -rf "build/dSYMs/$bin.dSYM"
  if [[ -d "$src.dSYM" ]]; then
    cp -R "$src.dSYM" "build/dSYMs/$bin.dSYM"
  else
    xcrun dsymutil "$src" -o "build/dSYMs/$bin.dSYM"
  fi
  # Build the copy beside the old one and swap it in with a rename: the daemon may be running from the
  # old file, and copying over it in place once failed halfway and left a truncated joinerd.
  # Prepared outside the bundle: copying straight into Helpers sometimes failed with an I/O error
  # partway through, while the same copy elsewhere on the disk worked.
  mkdir -p build/helpers-staging
  tmp="build/helpers-staging/$bin"
  rm -f "$tmp" "$HELPERS/.$bin.new"
  cp "$src" "$tmp"
  # Drop local symbols from the shipped copy (joinerd 36.5 to 27.1 MB). Strip before signing.
  xcrun strip -x "$tmp"
  # A fixed identifier: the linker's ad hoc one ("joinerd-<uuid>") changed with every build.
  sign --identifier "com.joinercode.$bin" "$tmp"
  mv -f "$tmp" "$HELPERS/$bin"
done

# Inside out: the helpers above, then the bundle (no --deep, which would re-sign them).
sign --entitlements App/JoinerCode.entitlements build/JoinerCode.app
codesign --verify --strict build/JoinerCode.app
for bin in joinerd joiner; do
  [[ -x "$HELPERS/$bin" ]] || { echo "build-app: $HELPERS/$bin missing" >&2; exit 1; }
done
# xcodebuild registers its DerivedData copy with Launch Services, and macOS then sometimes opened that
# copy (for a notification or a link) beside build/JoinerCode.app. Only build/ should be known.
LSREG=/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister
"$LSREG" -u "$APP" >/dev/null 2>&1 || true
"$LSREG" -f build/JoinerCode.app >/dev/null 2>&1 || true
echo "Built build/JoinerCode.app (helpers: joinerd, joiner)"
