# JoinerCode for Android

A Kotlin and Jetpack Compose remote for JoinerCode, the counterpart of `Apps/iOS`. It speaks the same
protocol as the iPhone: Noise IK over TCP to the Mac's gateway on port 7651, reached over Tailscale.

## Build

From this folder, with JDK 17:

    export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
    ../../scripts/with-build-lock.sh ./gradlew testDebugUnitTest assembleDebug

The APK lands in `app/build/outputs/apk/debug/app-debug.apk`.

The application ID defaults to `com.joinercode.android`. To publish your own build, pick your own ID with
`-Pjoinercode.applicationId=com.yourname.joinercode` (or set it in `~/.gradle/gradle.properties`).

Release signing: copy `keystore.properties.example` to `keystore.properties` and fill it in. Git ignores
that file and any `.jks` or `.keystore`. Without it, `assembleRelease` produces an unsigned APK.

## Pair a phone

1. Install the Tailscale app on the phone and sign in to the same tailnet as the Mac's JoinerCode node.
   The iPhone embeds its own tailnet node; this app relies on the Tailscale app instead.
2. On the Mac: JoinerCode Settings, Devices, Add phone.
3. In the app: Scan the code (Google Play services scanner, no camera permission), or Paste pairing code.
4. Check that the six digits match on both screens and confirm on the Mac.

## Debug demo

Debug builds carry two stand-in computers on loopback that run the real handshake and protocol: a Mac and
a Windows PC, so the Agents tab shows two pages, the Inbox groups by computer and Settings lists both:

    adb shell am start -n com.joinercode.android/.MainActivity --ez demo true

(With a custom application ID, use `<your id>/com.joinercode.android.MainActivity`.)

The demo lives in memory: renames and order last until the app closes, and pairing a real computer ends it.

## Notifications

The Mac sends pushes through APNs only. On Android, notifications come from the live link: while the app
runs, or always with Settings, Stay connected (a foreground service, one ping a minute, no wake lock).
`remote/Push.kt` already opens the Mac's sealed push payload for a future FCM path.

## Fixtures

The JVM tests read the shared `Tests/Fixtures/wire.tsv` from the repo root (Gradle adds that folder to the
test resources, nothing is copied). The Swift encoders write it; `Tests/Fixtures/README.md` explains the names
and how to regenerate. `WireFixturesTest` checks that every `command.`, `event.`, `model.`, `remote.`,
`pairing.` and `push.` line round-trips in Kotlin or sits in its skip list with a reason.
