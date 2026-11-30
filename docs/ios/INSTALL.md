# Installing JoinerCode on your iPhone

One-time setup, then pairing.

## Mac
1. Build the embedded Tailscale once: `scripts/with-build-lock.sh scripts/build-tailscalekit.sh` (needs `brew install go`). It makes `Vendor/CTailscale.xcframework` for the Mac daemon and the iPhone framework. The Tailscale app is not needed on the Mac.
2. Rebuild and open the Mac app (`scripts/build-app.sh`, then `open build/JoinerCode.app`). The daemon embeds its own Tailscale node ("joinercode-mac") and listens on port 7651 on the tailnet and on 127.0.0.1 only, and only after the first pairing offer or once a phone is paired. On Settings > Devices click "Sign in…" once; in the Tailscale admin console, open joinercode-mac and choose "Disable key expiry".
3. Push notifications: at developer.apple.com > Certificates, Identifiers & Profiles > Keys > +, enable Apple Push Notifications service and download the .p8 (one download only). In JoinerCode Settings > Devices > Notifications enter the Key ID and your Team ID, choose the .p8, environment Development.

## iPhone
1. Settings > Privacy & Security > Developer Mode: on (restart when asked).
2. Connect the iPhone to the Mac once with a cable and trust the computer.

No Tailscale app is needed on the phone: JoinerCode embeds Tailscale (TailscaleKit, built by
`scripts/with-build-lock.sh scripts/build-tailscalekit.sh` into `Vendor/`, needs `brew install go`).
On first launch it asks you to sign in to Tailscale once and joins your tailnet as
"joinercode-iphone". In the Tailscale admin console, open that machine and choose
"Disable key expiry" so it doesn't sign out after 180 days.

## Install
1. Copy `Config/Signing.example.xcconfig` to `Config/Signing.local.xcconfig` (git ignores it) and set your team ID and a bundle prefix of your own (`JC_DEVELOPMENT_TEAM`, `JC_BUNDLE_PREFIX`).
2. `xcodegen generate`, then open `JoinerCode.xcodeproj` in Xcode 27.1 (`/Applications/Xcode-27.1.app`; Xcode 26.6 lacks the iOS 26.5 platform).
3. Scheme `JoinerCodeiOS`, destination your iPhone, Run. Automatic signing registers your bundle prefix, its notification and widget extensions and the App Group `group.<your prefix>` under your team on first build. The Mac app uses the same prefix as the push topic, so rebuild it after changing the prefix.
4. Command line alternative: `DEVELOPER_DIR=/Applications/Xcode-27.1.app/Contents/Developer scripts/with-build-lock.sh xcodebuild -project JoinerCode.xcodeproj -scheme JoinerCodeiOS -destination 'platform=iOS,name=<your iPhone>' -allowProvisioningUpdates build`.

## Pair
1. Mac: Settings > Devices > Add iPhone. A QR code appears for two minutes.
2. iPhone: open JoinerCode, scan it. Both screens show the same six digits.
3. Mac: check the digits match, click Pair. The phone then asks for notifications and Face ID.

Revoke a phone any time in Settings > Devices, or "Disconnect all phones" in the menu bar.
