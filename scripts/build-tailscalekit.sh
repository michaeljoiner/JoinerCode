#!/bin/zsh
# Builds Vendor/CTailscale.xcframework (static libtailscale for the Mac daemon, so joinerd embeds its
# own tailnet node) and TailscaleKit.framework (Tailscale's embeddable userspace node) for the iPhone app from a
# pinned libtailscale commit, with JoinerCode's one-line patch, into Vendor/TailscaleKit.framework.
# Needs Go (brew install go) and Xcode 27.1. Run through the build lock:
#   scripts/with-build-lock.sh scripts/build-tailscalekit.sh
set -euo pipefail
cd "${0:A:h}/.."
COMMIT=d1dc45d
SRC=.vendor/libtailscale
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode-27.1.app/Contents/Developer}
if [[ ! -d $SRC ]]; then git clone -q https://github.com/tailscale/libtailscale.git $SRC; fi
git -C $SRC fetch -q origin
git -C $SRC checkout -q --force $COMMIT

# macOS: static c-archive wrapped as an xcframework with a CTailscale module.
(cd $SRC && rm -f libtailscale.a libtailscale.h && GOOS=darwin GOARCH=arm64 make c-archive)
HDR=$(mktemp -d)
cp $SRC/tailscale.h $HDR/
printf 'module CTailscale {\n    header "tailscale.h"\n    export *\n}\n' > $HDR/module.modulemap
rm -rf Vendor/CTailscale.xcframework
mkdir -p Vendor
xcodebuild -create-xcframework -library $SRC/libtailscale.a -headers $HDR -output Vendor/CTailscale.xcframework >/dev/null
rm -rf $HDR
echo "Built Vendor/CTailscale.xcframework"

git -C $SRC apply ../../scripts/patches/tailscalekit-detach-fd.patch
(cd $SRC/swift && make ios && make ios-sim)
mkdir -p Vendor
rm -rf Vendor/TailscaleKit.framework Vendor/TailscaleKit.xcframework
# Device and simulator in one bundle, so the app also builds for the simulator (UI checks in demo mode).
xcodebuild -create-xcframework \
    -framework $SRC/swift/build/Build/Products/Release-iphoneos/TailscaleKit.framework \
    -framework $SRC/swift/build/Build/Products/Release-iphonesimulator/TailscaleKit.framework \
    -output Vendor/TailscaleKit.xcframework >/dev/null
git -C $SRC checkout -q -- .
echo "Built Vendor/TailscaleKit.xcframework from libtailscale $COMMIT"
