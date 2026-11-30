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
}
