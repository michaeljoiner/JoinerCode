import Testing
import JoinerProtocol
@testable import JoinerSystem

@Suite struct AuditClassifierTests {
    @Test(arguments: [
        ("bash -lc 'xcodebuild -scheme App build'", HeavyJobKind.xcodebuild),
        ("zsh -ic \"./gradlew assembleDebug\"", .gradle),
        ("sh -ec 'cd app && swift build'", .swiftBuild),
        ("/usr/bin/xcodebuild -scheme App test", .xcodebuild),
        ("/usr/bin/time -p swift build", .swiftBuild),
        ("time xcodebuild build", .xcodebuild),
        ("swift --package-path Packages/Core build", .swiftBuild),
        ("swift -C Packages/Core test", .swiftBuild),
        ("npm run build", .other),
        ("npm run render", .ffmpeg),
        ("yarn build:prod", .other),
        ("make", .other),
        ("make -j8 all", .other),
        ("cargo build --release", .other),
        ("cargo +nightly test", .other),
        ("cmake --build build", .other),
        ("ninja -C out", .other),
        ("docker build -t app .", .other),
        ("docker compose up --build", .other),
        ("ls *.xcodeproj | xargs -n1 xcodebuild -project", .xcodebuild),
        ("find . -name '*.mp4' -exec ffmpeg -i {} out.mov \\;", .ffmpeg),
        ("bundle exec fastlane beta", .archive),
        ("watch -n 5 swift test", .swiftBuild),
        ("parallel -j2 ffmpeg -i {} {.}.mp3 ::: *.wav", .ffmpeg),
        ("script -q /dev/null xcodebuild build", .xcodebuild),
        ("echo \"$(xcodebuild -scheme App build)\"", .xcodebuild),
        ("echo \"result: `swift build`\"", .swiftBuild),
    ])
    func heavy(_ command: String, _ kind: HeavyJobKind) {
        #expect(HeavyJobClassifier.classify(command) == kind, "\(command)")
    }

    @Test(arguments: [
        "cat > notes.md <<'EOF'\nRun xcodebuild build to check.\n./gradlew assembleDebug\nEOF",
        "cat <<-END > x.txt\n\tswift build\n\tEND",
        "echo '$(xcodebuild build)'",
        "git commit -m \"run (xcodebuild) later\"",
        "npm run lint",
        "npm test",
        "make -n",
        "make clean",
        "cargo fmt",
        "docker ps",
        "bundle install",
        "swift --version",
    ])
    func light(_ command: String) {
        #expect(HeavyJobClassifier.classify(command) == nil, "\(command)")
    }

    @Test func heredocThenRealCommand() {
        let cmd = "cat > a.txt <<EOF\nhello\nEOF\nxcodebuild -scheme App build"
        #expect(HeavyJobClassifier.classify(cmd) == .xcodebuild)
    }

    @Test func deviceBoots() {
        #expect(HeavyJobClassifier.deviceBoot("xcrun simctl boot 'iPhone 16'") == .init(platform: .ios, id: "iPhone 16", name: "iPhone 16"))
        #expect(HeavyJobClassifier.deviceBoot("bash -lc 'emulator -avd Pixel_8 -no-window &'") == .init(platform: .android, id: "avd:Pixel_8", name: "Pixel_8"))
        #expect(HeavyJobClassifier.deviceBoot("emulator -list-avds") == nil)
        #expect(HeavyJobClassifier.deviceBoot("xcrun simctl list") == nil)
        // A boot takes a device lease, not a job slot; the build after it still takes a slot.
        #expect(HeavyJobClassifier.classify("xcrun simctl boot X", ignoringDeviceBoots: true) == nil)
        #expect(HeavyJobClassifier.classify("xcrun simctl boot X && xcodebuild test", ignoringDeviceBoots: true) == .xcodebuild)
    }
}
