import Testing
import JoinerProtocol
@testable import JoinerSystem

@Suite struct ClassifierTests {
    @Test(arguments: [
        ("xcodebuild -scheme App build", HeavyJobKind.xcodebuild),
        ("xcodebuild -scheme App archive -archivePath x", .archive),
        ("xcrun xcodebuild test -scheme App", .xcodebuild),
        ("/usr/bin/xcodebuild build", .xcodebuild),
        ("swift build", .swiftBuild),
        ("swift test --filter Foo", .swiftBuild),
        ("swift build -c release 2>&1 | tail -20", .swiftBuild),
        ("./gradlew assembleDebug", .gradle),
        ("cd android && ./gradlew assembleDebug", .gradle),
        ("gradle build", .gradle),
        ("ANDROID_HOME=/x ./gradlew test", .gradle),
        ("bash ./gradlew build", .gradle),
        ("ffmpeg -i in.mov out.mp4", .ffmpeg),
        ("cat list | ffmpeg -i - out.mp4", .ffmpeg),
        ("env FOO=1 BAR=2 ffmpeg -i a b", .ffmpeg),
        ("env -i FOO=1 xcodebuild build", .xcodebuild),
        ("time swift build", .swiftBuild),
        ("sudo nice -n 10 xcodebuild build", .xcodebuild),
        ("xcrun simctl boot ABCD", .other),
        ("emulator -avd Pixel_8", .other),
        ("~/Library/Android/sdk/emulator/emulator @Pixel", .other),
        ("npx remotion render src/index.ts Main out.mp4", .ffmpeg),
        ("cd video && npx remotion render Main out/main.mp4", .ffmpeg),
        ("pnpm dlx remotion render Main", .ffmpeg),
        ("fastlane ios beta", .archive),
        ("fastlane android deploy", .gradle),
        ("cd x && (swift build)", .swiftBuild),
        ("if true; then xcodebuild build; fi", .xcodebuild),
        ("bash -c 'cd app && ./gradlew assemble'", .gradle),
        ("echo hi; xcodebuild build", .xcodebuild),
        ("timeout 600 ffmpeg -i a b", .ffmpeg),
        ("python3 -m mlx_lm generate --model x", .mlInference),
    ])
    func heavy(command: String, kind: HeavyJobKind) {
        #expect(HeavyJobClassifier.classify(command) == kind, "\(command)")
    }

    @Test(arguments: [
        "echo xcodebuild", "grep gradle file", "grep -r xcodebuild .", "cat build.gradle",
        "ls", "git status", "git commit -m 'run xcodebuild later'", "echo 'swift build' | cat",
        "xcodebuild -version", "xcodebuild -showsdks", "swift --version", "swift package resolve",
        "./gradlew --version", "gradle --stop", "ffmpeg -version", "ffprobe in.mov",
        "xcrun simctl list devices", "xcrun simctl shutdown all", "emulator -list-avds",
        "npx remotion studio", "fastlane --version", "man ffmpeg", "which gradle",
        "swift-format lint x", "", "   ", "FOO=1", "cd gradle", "vim xcodebuild.log",
    ])
    func notHeavy(command: String) {
        #expect(HeavyJobClassifier.classify(command) == nil, "\(command)")
    }

    @Test(arguments: [
        ("S=/private/tmp/claude-501/s/328203124221/scratchpad; df -h / | tail -1; ./gradlew -q :app:assembleDebug > $S/b.log 2>&1; echo $?",
         "./gradlew -q :app:assembleDebug"),
        ("cd /Users/me/Websites/tennis/.joiner/worktrees/r4 && xcodebuild -scheme App build", "xcodebuild -scheme App build"),
        ("scripts/heavy.sh /Users/sam/Websites/app/scripts/sim-shot.sh build/shots/a.png", "sim-shot.sh build/shots/a.png"),
        ("Gradle rebuild, tests and recapture (#26)", "Gradle rebuild, tests and recapture (#26)"),
    ])
    func labelsNameTheHeavyPart(_ command: String, _ label: String) {
        #expect(HeavyJobClassifier.label(command) == label)
    }

    @Test(arguments: [
        ("./gradlew :app:assembleDebug && adb install -r app.apk && adb exec-out screencap -p > a.png", "adb screencap"),
        ("xcodebuild -scheme App build; sleep 60; xcrun simctl io booted screenshot s.png", "sleep 60"),
        ("xcodebuild -scheme App build && xcrun simctl io booted screenshot s.png", "simctl io screenshot"),
        ("./gradlew assembleDebug && adb shell uiautomator dump", "adb uiautomator"),
    ])
    func findsDeviceWorkBundledWithABuild(_ command: String, _ step: String) {
        #expect(HeavyJobClassifier.bundledDeviceWork(command) == step)
    }

    @Test(arguments: [
        "./gradlew :app:assembleDebug && adb install -r app.apk",
        "adb exec-out screencap -p > a.png; sleep 30",
        "xcodebuild -scheme App build; sleep 5",
    ])
    func leavesPlainBuildsAndPlainCapturesAlone(_ command: String) {
        #expect(HeavyJobClassifier.bundledDeviceWork(command) == nil)
    }

    @Test func longLabelsAreCut() {
        let l = HeavyJobClassifier.label("xcodebuild " + String(repeating: "-x ", count: 40), limit: 30)
        #expect(l.count == 30 && l.hasSuffix("…"))
    }
}
