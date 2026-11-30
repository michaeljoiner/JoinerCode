# Releasing JoinerCode

Today `scripts/build-app.sh` builds a Debug app and signs everything ad hoc (`--sign -`). That is fine on this Mac and nowhere else: Gatekeeper blocks it on other Macs, TCC grants (Screen Recording for the simulator view) reset on every rebuild, and nothing can update it. This page lists the steps to ship a signed, notarized build with Sparkle updates once a Developer ID certificate is available. None of it is wired up yet, and Sparkle is not a dependency yet.

What gets shipped:

```
JoinerCode.app
  Contents/MacOS/JoinerCode          the app (SwiftUI, links the JoinerMacUI package product)
  Contents/Helpers/joinerd           the daemon (SwiftPM release build, launchd agent target)
  Contents/Helpers/joiner            the CLI shim agents run (attach, hook, mcp)
  Contents/Frameworks/...            any embedded frameworks (Sparkle once added)
```

The app is not sandboxed (`App/JoinerCode.entitlements` sets `com.apple.security.app-sandbox` to false) because it spawns arbitrary processes, so it ships outside the Mac App Store.

## 1. One-time setup

1. **Certificate.** In the Apple Developer account (Account Holder role), create a "Developer ID Application" certificate. Create the CSR in Keychain Access (Certificate Assistant, Request a Certificate From a Certificate Authority, saved to disk), upload it, download the `.cer` and double-click it so it lands in the login keychain next to its private key. Back up the certificate and key as a `.p12` somewhere safe.
2. Check it is usable:
   ```
   security find-identity -v -p codesigning
   ```
   Note the full name, for example `Developer ID Application: Your Name (ABCDE12345)`. The part in parentheses is the team ID.
3. **Notary credentials.** Create an app-specific password at account.apple.com (Sign-In and Security, App-Specific Passwords), then store a keychain profile so no password is ever typed into a script:
   ```
   xcrun notarytool store-credentials joinercode-notary \
     --apple-id "<apple id email>" --team-id ABCDE12345 --password "<app-specific password>"
   ```
   An App Store Connect API key works too (`--key AuthKey_XXXX.p8 --key-id XXXX --issuer <uuid>`), which suits CI.
4. Put the identity and team in the environment of the release shell:
   ```
   export JC_IDENTITY="Developer ID Application: Your Name (ABCDE12345)"
   export JC_TEAM=ABCDE12345
   ```
5. In `project.yml`, set `DEVELOPMENT_TEAM: ABCDE12345` and keep `ENABLE_HARDENED_RUNTIME: YES` (already on). Leave `CODE_SIGN_IDENTITY: "-"` for day-to-day builds; release builds are re-signed by hand below, which keeps the local build script unchanged.

## 2. Version numbers

Edit `project.yml` (xcodegen regenerates `App/Info.plist` from it, so editing the plist directly is lost):

- `CFBundleShortVersionString`: the user-facing version, for example `0.2.0`.
- `CFBundleVersion`: a build number that must go up with every release. Sparkle compares this one. It is `"1"` today.

## 3. Build a Release app

`build-app.sh` builds the helpers in release mode but the app in Debug. For a release, build the app in Release:

```
scripts/with-build-lock.sh xcrun swift build -c release --product joinerd
scripts/with-build-lock.sh xcrun swift build -c release --product joiner
xcodegen generate --quiet
scripts/with-build-lock.sh xcodebuild -scheme JoinerCode -configuration Release \
  -derivedDataPath build/DerivedData -destination 'platform=macOS,arch=arm64' build
rm -rf build/release && mkdir -p build/release
cp -R build/DerivedData/Build/Products/Release/JoinerCode.app build/release/
```

Then copy the helpers in exactly as `build-app.sh` does (copy `.build/release/joinerd` and `joiner` into `Contents/Helpers`, keep the dSYMs in `build/dSYMs`, `xcrun strip -x` the shipped copies). Strip before signing: stripping after signing breaks the signature.

Keep `build/dSYMs` and the Release app's dSYM for every shipped version. The `.ips` files users save from the crash sheet are only readable with them (`xcrun atos` or `symbolicatecrash`).

## 4. Sign, inside out

`codesign --deep` is not used for distribution: it signs everything with the same options and entitlements, and Apple recommends against it. Sign each nested item first, the app bundle last.

```
APP=build/release/JoinerCode.app
SIGN=(codesign --force --options runtime --timestamp --sign "$JC_IDENTITY")

# 1. Embedded frameworks and dylibs, if any (Sparkle gets its own order, see section 6).
find "$APP/Contents/Frameworks" -maxdepth 1 \( -name '*.framework' -o -name '*.dylib' \) 2>/dev/null \
  | while read -r f; do "${SIGN[@]}" "$f"; done

# 2. The helpers, each with its own identifier.
"${SIGN[@]}" --identifier com.joinercode.joinerd "$APP/Contents/Helpers/joinerd"
"${SIGN[@]}" --identifier com.joinercode.joiner  "$APP/Contents/Helpers/joiner"

# 3. The app, with its entitlements.
"${SIGN[@]}" --entitlements App/JoinerCode.entitlements "$APP"
```

Flags: `--options runtime` turns on the hardened runtime (notarization requires it on every executable), `--timestamp` adds a secure timestamp (also required), `--force` replaces the ad hoc signatures the build left behind.

Hardened runtime notes:

- Start with no `com.apple.security.cs.*` entitlements. Agents that joinerd spawns (claude, node, opencode) are separate executables with their own signatures, so the daemon's runtime flags do not apply to them.
- joinerd embeds the Tailscale node (Go, via `Vendor/CTailscale.xcframework`), linked statically into the binary. Go binaries run under the hardened runtime without extra entitlements. If a notarized joinerd crashes at launch with a code signing error, check `log show --predicate 'subsystem == "com.apple.securityd"' --last 5m` and add only the specific entitlement it names, in a separate entitlements file passed when signing joinerd.
- Do not add `com.apple.security.cs.disable-library-validation` unless something actually loads a plugin signed by another team.

Verify:

```
codesign --verify --deep --strict --verbose=2 "$APP"
codesign --display --verbose=4 "$APP/Contents/Helpers/joinerd"   # check Authority, TeamIdentifier, flags=0x10000(runtime)
```

## 5. Notarize and staple

The notary service takes a zip, dmg or pkg. For the app itself, zip it with `ditto` (plain `zip` mangles bundle metadata):

```
ditto -c -k --keepParent "$APP" build/release/JoinerCode.zip
xcrun notarytool submit build/release/JoinerCode.zip --keychain-profile joinercode-notary --wait
```

If the result is anything but `Accepted`, read the log, which lists each file and the reason:

```
xcrun notarytool log <submission id> --keychain-profile joinercode-notary
```

Common causes: a nested binary without `--options runtime` or `--timestamp`, an ad hoc signature left on a helper, or a binary built against a too-old SDK.

When accepted, staple the ticket so Gatekeeper can check it offline, then check the result:

```
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=4 "$APP"     # expect: accepted, source=Notarized Developer ID
```

After stapling, make the files you actually ship from the stapled app, never from the zip that was uploaded:

- **Download:** a dmg is friendlier for first installs. Build it, sign it, notarize it and staple it too:
  ```
  hdiutil create -volname JoinerCode -srcfolder "$APP" -ov -format UDZO build/release/JoinerCode-0.2.0.dmg
  codesign --force --timestamp --sign "$JC_IDENTITY" build/release/JoinerCode-0.2.0.dmg
  xcrun notarytool submit build/release/JoinerCode-0.2.0.dmg --keychain-profile joinercode-notary --wait
  xcrun stapler staple build/release/JoinerCode-0.2.0.dmg
  ```
- **Update archive for Sparkle:** `ditto -c -k --sequesterRsrc --keepParent "$APP" build/updates/JoinerCode-0.2.0.zip` (the dmg also works as an update archive).

Check the download on a second Mac or a fresh user account: open it from a browser download (so it is quarantined) and confirm Gatekeeper shows only the normal "downloaded from the internet" prompt.

## 6. Sparkle 2

Sparkle is not added yet. When it is:

### Add it

1. In `project.yml`, add the package and link it to the app target only (the daemon and CLI never update themselves; they ship inside the app):
   ```yaml
   packages:
     Sparkle:
       url: https://github.com/sparkle-project/Sparkle
       from: 2.6.0
   targets:
     JoinerCode:
       dependencies:
         - package: Sparkle
           product: Sparkle
   ```
2. Download the matching Sparkle release archive from GitHub (only for its `bin/` tools: `generate_keys`, `sign_update`, `generate_appcast`). Keep it outside the repo.
3. In the app, create one `SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)` at launch (in `JoinerCodeScenes` or `App/JoinerCodeApp.swift`) and add a "Check for Updates…" menu item that calls `updater.checkForUpdates()`, plus an "Automatically check for updates" toggle in Settings, General bound to `updater.automaticallyChecksForUpdates`.

### Keys

```
./bin/generate_keys
```

This creates an EdDSA (ed25519) key pair, stores the private key in the login keychain and prints the public key. Back up the private key (`./bin/generate_keys -x sparkle-private-key.txt`, then keep that file somewhere safe and off this repo). Losing it means existing installs can never accept another update. `./bin/generate_keys -p` prints the public key again.

### Info.plist keys

Add to `project.yml` under the app target's `info.properties` (not to `App/Info.plist`, which xcodegen overwrites):

```yaml
SUFeedURL: https://<your host>/joinercode/appcast.xml
SUPublicEDKey: <public key printed by generate_keys>
SUEnableAutomaticChecks: true
SUScheduledCheckInterval: 86400
```

`SUFeedURL` must be HTTPS and must never move once a version that points at it has shipped.

### Signing Sparkle inside the app

Sparkle.framework contains its own executables: `Autoupdate`, `Updater.app`, and two XPC services (`Installer.xpc`, `Downloader.xpc`). The XPC services exist for sandboxed apps; JoinerCode is not sandboxed, so it does not need them. Either delete `Sparkle.framework/Versions/B/XPCServices` from the built app before signing, or sign them too. Sign in this order, before the app bundle (step 4 above signs the app last):

```
FW="$APP/Contents/Frameworks/Sparkle.framework"
codesign -f -s "$JC_IDENTITY" -o runtime --timestamp "$FW/Versions/B/XPCServices/Installer.xpc"
codesign -f -s "$JC_IDENTITY" -o runtime --timestamp --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
codesign -f -s "$JC_IDENTITY" -o runtime --timestamp "$FW/Versions/B/Autoupdate"
codesign -f -s "$JC_IDENTITY" -o runtime --timestamp "$FW/Versions/B/Updater.app"
codesign -f -s "$JC_IDENTITY" -o runtime --timestamp "$FW"
```

(Skip the two `.xpc` lines if you deleted them.) Then sign the helpers and the app as in section 4, and notarize as in section 5.

### Each release

1. Build, sign, notarize and staple as above, with a higher `CFBundleVersion`.
2. Put the update archive in a folder that holds every archive you still serve (`build/updates/`), with release notes next to it under the same base name (`JoinerCode-0.2.0.html` or `.md`); `generate_appcast` picks them up.
3. Generate the appcast. It reads each archive's version, signs it with the private key from the keychain and writes `appcast.xml`:
   ```
   ./bin/generate_appcast build/updates \
     --download-url-prefix "https://github.com/<owner>/JoinerCode/releases/download/v0.2.0/"
   ```
   To sign one archive by hand instead (for example to write the appcast item yourself): `./bin/sign_update build/updates/JoinerCode-0.2.0.zip` prints the `sparkle:edSignature` and `length` attributes for its `<enclosure>`.
4. Upload the archive to where the download prefix points, then upload `appcast.xml` to the `SUFeedURL` location. Upload the archive first: an appcast that points at a missing file shows users an error.

### Hosting

Any static HTTPS host works. A simple setup: archives as assets on GitHub Releases (one release per version, the prefix above), and `appcast.xml` on GitHub Pages or a Cloudflare Pages or R2 bucket at a fixed URL. The appcast is small and changes once per release; the archives never change after upload.

### Updates and the daemon

The update replaces the whole app bundle, including `Contents/Helpers/joinerd`. A running daemon keeps executing the old binary (the file it opened stays valid), so agents are not interrupted. The new joinerd takes over the next time the daemon starts (login, crash restart, or an explicit restart when no agent is working). The launchd plist points at the path inside the app, which does not change.

## 7. Once signing is stable

- `LoginItems.swift` writes a plain launchd plist because ad hoc signatures change on every build. With a stable Developer ID signature, `SMAppService.agent(plistName:)` with the plist inside the bundle becomes an option.
- TCC grants (Screen Recording, Accessibility for computer use) stick across updates once every build carries the same team signature.
