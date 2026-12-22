#!/bin/zsh
# Builds build/JoinerCode.app (Debug configuration compiled with -O, release helpers). Run through the lock:
#   scripts/with-build-lock.sh scripts/build-app.sh
# The app bundles joinerd (the daemon, in its own helper app "JoinerCode Agents.app") and joiner (the CLI shim) in
# Contents/Helpers. BUILD_APP_OUT picks another output (build/JoinerCode-next.app beside a running copy).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${BUILD_APP_OUT:-build/JoinerCode.app}"
[[ $OUT == build/*.app ]] || { echo "build-app: BUILD_APP_OUT must be build/<name>.app" >&2; exit 1; }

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
rm -rf "$OUT"
cp -R "$APP" "$OUT"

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

HELPERS="$OUT/Contents/Helpers"
mkdir -p "$HELPERS" build/dSYMs build/helpers-staging
# Keep symbols for crash reports: SwiftPM writes a dSYM next to release binaries; make one if it didn't.
for bin in joinerd joiner; do
  src=".build/release/$bin"
  [[ -x "$src" ]] || { echo "build-app: $src missing" >&2; exit 1; }
  rm -rf "build/dSYMs/$bin.dSYM"
  if [[ -d "$src.dSYM" ]]; then
    cp -R "$src.dSYM" "build/dSYMs/$bin.dSYM"
  else
    xcrun dsymutil "$src" -o "build/dSYMs/$bin.dSYM"
  fi
done
# Prepared outside the bundle and moved in with a rename: copying straight into Helpers sometimes failed
# with an I/O error partway through, while the same copy elsewhere on the disk worked. Strip local
# symbols from the shipped copies (joinerd 36.5 to 27.1 MB) before signing.

# joinerd lives in its own helper app (App/Helper/joinerd-Info.plist). As a bare binary, macOS filed its
# permissions under its path: a row from an older build stayed "on" in System Settings but no longer
# matched, and tccutil couldn't reset it. As com.joinercode.joinerd it gets one named row per permission.
# No Helpers/joinerd link beside it: one dragged into a privacy list made a second, path-based row. A
# launchd job still naming that path is reloaded by the app (LoginItems.restartDaemon).
# Folder name = the name System Settings shows for the row (it ignores the Info.plist names).
HELPER_APP="JoinerCode Agents.app"
stage="build/helpers-staging/$HELPER_APP"
rm -rf "$stage"
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources"
cp App/Helper/joinerd-Info.plist "$stage/Contents/Info.plist"
[[ -f "$OUT/Contents/Resources/AppIcon.icns" ]] && cp "$OUT/Contents/Resources/AppIcon.icns" "$stage/Contents/Resources/"
cp .build/release/joinerd "$stage/Contents/MacOS/joinerd"
xcrun strip -x "$stage/Contents/MacOS/joinerd"
sign "$stage"
rm -rf "$HELPERS/joinerd" "$HELPERS/joinerd.app" "$HELPERS/$HELPER_APP"
mv "$stage" "$HELPERS/$HELPER_APP"

tmp="build/helpers-staging/joiner"
rm -f "$tmp"
cp .build/release/joiner "$tmp"
xcrun strip -x "$tmp"
# A fixed identifier: the linker's ad hoc one ("joiner-<uuid>") changed with every build.
sign --identifier com.joinercode.joiner "$tmp"
mv -f "$tmp" "$HELPERS/joiner"

# Inside out: the helpers above, then the bundle (no --deep, which would re-sign them).
sign --entitlements App/JoinerCode.entitlements "$OUT"
codesign --verify --strict "$OUT"
codesign --verify --strict "$HELPERS/$HELPER_APP"
for bin in "$HELPER_APP/Contents/MacOS/joinerd" joiner; do
  [[ -x "$HELPERS/$bin" ]] || { echo "build-app: $HELPERS/$bin missing" >&2; exit 1; }
done

# xcodebuild registers its DerivedData copy with Launch Services, and macOS then sometimes opened that
# copy (for a notification or a link) beside build/JoinerCode.app. Only build/ should be known.
LSREG=/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister
for b in "$APP/Contents/Helpers/$HELPER_APP" "$APP"; do "$LSREG" -u "$b" >/dev/null 2>&1 || true; done
# The helper app too, so tccutil (Settings > Repair) finds com.joinercode.joinerd by its bundle id.
for b in "$OUT" "$OUT/Contents/Helpers/$HELPER_APP"; do "$LSREG" -f "$b" >/dev/null 2>&1 || true; done
echo "Built $OUT (helpers: $HELPER_APP with joinerd, joiner)"
