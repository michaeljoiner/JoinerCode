import Foundation
import Synchronization
import Testing
@testable import JoinerAppDev

@Suite struct ListingTests {
    func rules(_ r: LintReport) -> Set<String> { Set(r.issues.map(\.rule)) }
    func draft(_ l: LocaleListing, extra: [String: LocaleListing] = [:]) -> ListingDraft {
        ListingDraft(primaryLocale: "en-US", locales: ["en-US": l].merging(extra) { a, _ in a })
    }

    @Test func limits() {
        let l = LocaleListing(name: String(repeating: "n", count: 31), subtitle: String(repeating: "s", count: 31),
                              keywords: String(repeating: "k", count: 101), promotionalText: String(repeating: "p", count: 171),
                              description: String(repeating: "d", count: 4001), whatsNew: String(repeating: "w", count: 4001))
        let r = ListingLinter().lint(draft(l))
        #expect(r.issues.filter { $0.rule == "too-long" }.count == 6)
        #expect(!r.isPublishable)
        #expect(r.budgets["en-US"]?.bytesUsed == 101 && r.budgets["en-US"]?.bytesLeft == 0)
    }

    @Test func keywordBytesNotCharacters() {
        let l = LocaleListing(name: "N", subtitle: "S", keywords: String(repeating: "é", count: 51))
        let r = ListingLinter().lint(draft(l))
        #expect(r.budgets["en-US"]?.bytesUsed == 102)
        #expect(rules(r).contains("too-long"))
    }

    @Test func wastedKeywords() {
        let l = LocaleListing(name: "Photo Editor", subtitle: "Filters for friends", keywords: "photos, editor,filters,free,collage,collages,sunset", description: "x")
        let r = ListingLinter().lint(draft(l))
        let ru = rules(r)
        #expect(ru.contains("spaces-after-comma") && ru.contains("repeated-in-title") && ru.contains("filler") && ru.contains("plural-duplicate"))
        let b = try! #require(r.budgets["en-US"])
        #expect(b.wastedTerms.contains("photos") && b.wastedTerms.contains("free") && b.wastedTerms.contains("collages"))
        #expect(!b.wastedTerms.contains("sunset"))
        #expect(ListingLinter().optimizedKeywords(l) == "collage,sunset")
    }

    @Test func titleRepeatAndTrademark() {
        let l = LocaleListing(name: "Sketch Pad", subtitle: "Sketch fast", keywords: "instagram,draw")
        let r = ListingLinter().lint(draft(l))
        #expect(rules(r).contains("repeated-in-name") && rules(r).contains("trademark"))
        #expect(r.issues.allSatisfy { !$0.message.isEmpty })
    }

    @Test func stuffingDetected() {
        let filler = (0..<60).map { "word\($0)" }.joined(separator: " ")
        let l = LocaleListing(name: "N", subtitle: "S", keywords: "a", description: filler + String(repeating: " sketch", count: 12))
        #expect(rules(ListingLinter().lint(draft(l))).contains("keyword-stuffing"))
    }

    @Test func missingLocales() {
        let primary = LocaleListing(name: "N", subtitle: "Sub", keywords: "k", description: "d")
        let r = ListingLinter(expectedLocales: ["de-DE", "fr-FR"]).lint(draft(primary, extra: ["fr-FR": LocaleListing(name: "N")]))
        let missing = r.issues.filter { $0.rule == "missing-locale" }
        #expect(missing.map(\.locale) == ["de-DE"])
        #expect(r.issues.contains { $0.rule == "missing-field" && $0.locale == "fr-FR" && $0.field == "subtitle" })
    }

    @Test func cleanListingHasNoErrors() {
        let l = LocaleListing(name: "Sketchbook", subtitle: "Draw anywhere", keywords: "pencil,canvas,brush,paint,doodle,art,ink", description: "Draw with a pencil on a canvas.")
        #expect(ListingLinter().lint(draft(l)).isPublishable)
    }

    // Screenshot plan

    @Test func specSizes() {
        #expect(ScreenshotSpec.iPhone69.accepted.contains(PixelSize(1320, 2868)))
        #expect(ScreenshotSpec.iPad13.accepted.contains(PixelSize(2064, 2752)))
        #expect(ScreenshotSpec.classes(accepting: PixelSize(2868, 1320)).map(\.id).contains("iphone-6.9"))
        #expect(ScreenshotSpec.classes(accepting: PixelSize(100, 100)).isEmpty)
    }

    @Test func pngValidation() {
        var d = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52])
        d += Data([0, 0, 5, 0x28, 0, 0, 0x0B, 0x34, 8, 6])   // 1320x2868, RGBA
        let v = ScreenshotSpec.validate(png: d)
        #expect(v.matchingClasses == ["iphone-6.9"])
        #expect(v.problems.count == 1 && v.problems[0].contains("alpha"))
    }

    @Test func capturePlanExpandsAndMapsDevices() throws {
        let list = try SimctlList.parse(Data(listJSON.utf8))
        let plan = ScreenshotSpec.capturePlan(
            bundleID: "com.x", screens: [CaptureScreen(name: "home"), CaptureScreen(name: "detail", deepLink: "x://d")],
            devices: [ScreenshotSpec.iPhone63, ScreenshotSpec.iPad13], appearances: [.light, .dark], locales: ["en-US", "de-DE"],
            contentSizes: [.large, .accessibilityLarge], available: list)
        #expect(plan.shots.count == 16)  // iPad has no local simulator in the fixture, so it is skipped
        #expect(plan.warnings.contains { $0.contains("iPad") })
    }

    @Test func capturePlanSteps() throws {
        let list = try SimctlList.parse(Data(listJSON.utf8))
        let plan = ScreenshotSpec.capturePlan(bundleID: "com.x", screens: [CaptureScreen(name: "detail", deepLink: "x://d")],
                                              devices: [ScreenshotSpec.iPhone63], available: list)
        let s = try #require(plan.shots.first)
        #expect(s.deviceTypeName == "iPhone 18 Pro" && s.expectedSize == PixelSize(1206, 2622))
        #expect(s.steps.contains(CaptureStep.statusBarOverride) && s.steps.contains(CaptureStep.openURL("x://d")))
        #expect(s.fileName == "detail_iphone-6.3_en-US_light.png")
    }

    @Test func playRules() {
        #expect(PlayScreenshotSpec.validate(PixelSize(1080, 1920), against: PlayScreenshotSpec.phone).isEmpty)
        #expect(!PlayScreenshotSpec.validate(PixelSize(300, 1000), against: PlayScreenshotSpec.phone).isEmpty)
    }

    // Preview

    @Test func descriptionFold() {
        let long = String(repeating: "lorem ipsum dolor sit amet ", count: 20)
        let p = ListingPreview.make(locale: "en-US", listing: LocaleListing(name: "N", description: long))
        #expect(p.descriptionIsTruncated)
        #expect(p.descriptionFolded.split(separator: "\n").count == 3)
        let short = ListingPreview.make(locale: "en-US", listing: LocaleListing(name: "N", description: "Short."))
        #expect(!short.descriptionIsTruncated && short.descriptionFolded == "Short.")
    }

    @Test func previewFromASC() {
        let v = ASCVersionLocalization(ASCResource(id: "1", type: "x", attributes: ["locale": .string("en-US"), "description": .string("Hello"), "whatsNew": .string("Fixes")]))
        let p = ListingPreview.make(versionLocalization: v, info: nil)
        #expect(p.source == .appStoreConnect && p.whatsNew == "Fixes")
    }
}

@Suite struct AndroidTests {
    let xml = """
    <?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
    <hierarchy rotation="0">
      <node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.x" content-desc="" clickable="false" enabled="true" bounds="[0,0][1080,2400]">
        <node index="0" text="Sign in" resource-id="com.x:id/btn" class="android.widget.Button" package="com.x" content-desc="Sign in button" clickable="true" enabled="true" bounds="[100,200][500,300]" />
      </node>
    </hierarchy>
    UI hierarchy dumped to: /dev/tty
    """

    @Test func parsesUIAutomator() throws {
        let nodes = try UIAutomatorParser.parse(xml)
        #expect(nodes.count == 1 && nodes[0].children.count == 1)
        let b = nodes[0].children[0]
        #expect(b.text == "Sign in" && b.clickable && b.resourceID == "com.x:id/btn")
        #expect(b.bounds == UIFrame(x: 100, y: 200, width: 400, height: 100))
        #expect(b.bounds?.center.x == 300 && b.bounds?.center.y == 250)
    }

    @Test func parsesDevices() {
        let d = Adb.parseDevices("List of devices attached\nemulator-5554 device product:sdk model:Pixel_8 transport_id:1\nR5 unauthorized\n\n")
        #expect(d.count == 2 && d[0].isEmulator && d[0].model == "Pixel_8" && d[1].state == "unauthorized")
    }

    @Test func parsesAVDs() {
        #expect(AndroidEmulator.parseAVDList("INFO    | x\nPixel_8_API_35\nTablet\n") == ["Pixel_8_API_35", "Tablet"])
    }

    @Test func inputTextEscapesAndQuotes() async throws {
        let r = FakeRunner()
        try await Adb(runner: r).text("s", "hello world")
        #expect(r.lastArgs == ["-s", "s", "shell", "input", "text", "'hello%sworld'"])
        try await Adb(runner: r).openDeepLink("s", url: "app://x?a=1&b=2")
        #expect(r.lastArgs.contains("'app://x?a=1&b=2'"))
    }

    @Test func emulatorStartIsGated() async throws {
        let gate = RecordingGate(allow: false)
        let runner = FakeRunner()
        let emu = AndroidEmulator(runner: runner, gate: gate, sdkPath: "/sdk")
        await #expect(throws: (any Error).self) { _ = try await emu.start(avd: "P8") }
        #expect(runner.calls.isEmpty)
    }

    @Test func emulatorStartArgsAndKill() async throws {
        let gate = RecordingGate()
        // The first devices call picks a port (nothing running); later ones see the new emulator online.
        let listed = Mutex(0)
        let runner = FakeRunner { s in
            guard s.arguments.contains("devices") else { return CommandResult() }
            let n = listed.withLock { $0 += 1; return $0 }
            return CommandResult(out: "List of devices attached\n" + (n > 1 ? "emulator-5554\tdevice\n" : ""))
        }
        let emu = AndroidEmulator(runner: runner, gate: gate, sdkPath: "/sdk")
        let r = try await emu.start(avd: "P8", options: AVDStart(noSnapshotSave: true))
        #expect(r.serial == "emulator-5554")
        let launch = try #require(runner.calls.first { $0.executable == "/sdk/emulator/emulator" })
        #expect(launch.arguments.contains("-no-snapshot-save") && launch.arguments.contains("-no-boot-anim"))
        try await emu.kill(avd: "P8")
        #expect(await gate.released == ["avd:P8"] && runner.running.terminated)
    }
}

@Suite struct AndroidLaunchTests {
    @Test func launchesTheResolvedLauncherActivity() async throws {
        let runner = FakeRunner { s in
            s.arguments.contains("resolve-activity")
                ? CommandResult(out: "priority=0 preferredOrder=0 match=0x108000\ncom.x.app/com.x.app.MainActivity\n") : CommandResult()
        }
        try await Adb(runner: runner).launch("e", package: "com.x.app")
        #expect(runner.lastArgs == ["-s", "e", "shell", "am", "start", "-n", "com.x.app/com.x.app.MainActivity"])
    }

    @Test func fallsBackToMonkeyWhenNothingResolves() async throws {
        let runner = FakeRunner { s in s.arguments.contains("resolve-activity") ? CommandResult(out: "No activity found\n") : CommandResult() }
        try await Adb(runner: runner).launch("e", package: "com.x.app")
        #expect(runner.lastArgs.contains("monkey"))
    }
}
