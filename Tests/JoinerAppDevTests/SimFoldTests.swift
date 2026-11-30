import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Testing
import JoinerProtocol
@testable import JoinerAppDev

// MARK: Capability, by device type

@Test func onlyDuoDeviceTypesFold() {
    #expect(SimFoldSupport.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"))
    #expect(SimFoldSupport.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.V68"))
    #expect(SimFoldSupport.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo-Max"))
    #expect(!SimFoldSupport.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max"))
    #expect(!SimFoldSupport.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB"))
    #expect(!SimFoldSupport.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-Duotone"))
    #expect(!SimFoldSupport.isFoldable(deviceTypeIdentifier: nil))
}

/// A renamed Duo still folds; an ordinary phone named "Duo" does not.
private let devicesJSON = """
{"devices": {
  "com.apple.CoreSimulator.SimRuntime.iOS-27-1": [
    {"udid": "BA8DE6DB-674D-4779-A4B5-ACB17FE5C680", "name": "Relay Duo", "state": "Booted", "isAvailable": true,
     "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"},
    {"udid": "2EF5ABD4-9E66-4A2F-AABF-1DC7302AA988", "name": "iPhone Duo", "state": "Booted", "isAvailable": true,
     "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max"}
  ]
}}
"""

private let renamedDuo = "BA8DE6DB-674D-4779-A4B5-ACB17FE5C680"
private let phoneCalledDuo = "2EF5ABD4-9E66-4A2F-AABF-1DC7302AA988"

@Test func foldabilityFollowsDeviceTypeNotName() async throws {
    let runner = FakeRunner { _ in CommandResult(out: devicesJSON) }
    let sim = Simctl(runner: runner, gate: RecordingGate())
    #expect(try await sim.isFoldable(renamedDuo))
    #expect(try await sim.isFoldable(phoneCalledDuo) == false)
    #expect(try await sim.isFoldable("NOT-A-DEVICE") == false)
    #expect(runner.lastArgs == ["simctl", "list", "devices", "-j"])
}

@Test func foldingAPhoneThatDoesNotFoldFailsWithoutTouchingIt() async throws {
    let runner = FakeRunner { _ in CommandResult(out: devicesJSON) }
    let sim = Simctl(runner: runner, gate: RecordingGate())
    await #expect(throws: AppDevError.self) { try await sim.setFold(phoneCalledDuo, .toggle) }
    await #expect(throws: AppDevError.self) { try await sim.setFold(phoneCalledDuo, .hinge(45)) }
    #expect(runner.calls.allSatisfy { $0.arguments.starts(with: ["simctl", "list"]) })
}

// MARK: Requests and states

@Test func posesParseWithTheirOlderNames() throws {
    #expect(try FoldRequest.parse(pose: "closed", hingeDegrees: nil) == .pose(.closed))
    #expect(try FoldRequest.parse(pose: "folded", hingeDegrees: nil) == .pose(.closed))
    #expect(try FoldRequest.parse(pose: "half_open", hingeDegrees: nil) == .pose(.partiallyOpen))
    #expect(try FoldRequest.parse(pose: "half-open", hingeDegrees: nil) == .pose(.partiallyOpen))
    #expect(try FoldRequest.parse(pose: "partiallyOpen", hingeDegrees: nil) == .pose(.partiallyOpen))
    #expect(try FoldRequest.parse(pose: "Open", hingeDegrees: nil) == .pose(.open))
    #expect(try FoldRequest.parse(pose: "unfolded", hingeDegrees: nil) == .pose(.open))
    #expect(try FoldRequest.parse(pose: "toggle", hingeDegrees: nil) == .toggle)
    #expect(try FoldRequest.parse(pose: nil, hingeDegrees: nil) == nil)   // a status read
    #expect(FoldPose.allCases.map(\.name) == ["closed", "half_open", "open"])
    for p in FoldPose.allCases { #expect(FoldPose(name: p.name) == p) }
}

@Test func hingeAnglesStayBetweenOneAnd179() throws {
    #expect(try FoldRequest.parse(pose: nil, hingeDegrees: 1) == .hinge(1))
    #expect(try FoldRequest.parse(pose: "half_open", hingeDegrees: 120) == .hinge(120))
    #expect(throws: AppDevError.self) { try FoldRequest.parse(pose: nil, hingeDegrees: 0) }
    #expect(throws: AppDevError.self) { try FoldRequest.parse(pose: nil, hingeDegrees: 180) }
    #expect(throws: AppDevError.self) { try FoldRequest.parse(pose: "open", hingeDegrees: 90) }
    #expect(throws: AppDevError.self) { try FoldRequest.parse(pose: "ajar", hingeDegrees: nil) }
}

@Test func foldRequestsPickTheHingeAngle() {
    #expect(FoldRequest.pose(.closed).hingeDegrees(from: .unfolded) == 0)
    #expect(FoldRequest.pose(.partiallyOpen).hingeDegrees(from: .folded) == 90)
    #expect(FoldRequest.pose(.open).hingeDegrees(from: .unfolded) == 180)
    #expect(FoldRequest.hinge(135).hingeDegrees(from: .folded) == 135)
    #expect(FoldRequest.toggle.hingeDegrees(from: .folded) == 180)
    #expect(FoldRequest.toggle.hingeDegrees(from: .unfolded) == 0)
    #expect(FoldRequest.toggle.needsCurrentState && !FoldRequest.pose(.open).needsCurrentState)
}

@Test func foldOutcomesSayWhichScreenIsOn() {
    #expect(FoldOutcome(hingeDegrees: 180, seen: .unfolded).summary == "Open, hinge at 180°: the inner screen is on.")
    #expect(FoldOutcome(hingeDegrees: 90, seen: nil).summary == "Half open, hinge at 90°: the inner screen is on.")
    #expect(FoldOutcome(hingeDegrees: 0, seen: .folded).summary == "Closed, hinge at 0°: the outer screen is on.")
    let stuck = FoldOutcome(hingeDegrees: 180, seen: .folded).summary
    #expect(stuck.contains("outer screen is on") && stuck.contains("did not follow"))
}

@Test func theBootNoteNamesTheToolAndTheCommand() {
    let note = SimFoldSupport.bootNote(udid: "U1")
    #expect(note.contains("sim_fold pose open") && note.contains("joiner sim fold U1 open") && note.contains("headless"))
}

@Test func foldStatesMapToHingeAngles() {
    #expect(FoldState.folded.hingeDegrees == 0 && FoldState.unfolded.hingeDegrees == 180)
    #expect(FoldState(hingeDegrees: 0) == .folded)
    #expect(FoldState(hingeDegrees: 90) == .unfolded)   // partly open: the inner screen is on
    #expect(FoldState(hingeDegrees: 180) == .unfolded)
    for s in FoldState.allCases { #expect(FoldState(hingeDegrees: s.hingeDegrees) == s && s.toggled.toggled == s) }
}

// MARK: Command building

@Test func foldCommandsRunTheHelperInsideTheSimulator() {
    #expect(SimFoldSupport.hingeArgument(0) == "0" && SimFoldSupport.hingeArgument(180) == "180")
    #expect(SimFoldSupport.hingeArgument(90.5) == "90.5")
    #expect(SimFoldSupport.hingeArgument(-10) == "0" && SimFoldSupport.hingeArgument(400) == "180")
    #expect(SimFoldSupport.spawnArguments(udid: renamedDuo, helper: "/h/joiner-duo-1", ["hinge", "0"])
            == ["spawn", renamedDuo, "/h/joiner-duo-1", "hinge", "0"])
}

// MARK: Reading the state from the screens

private let enumerate = """
Port:
    UUID: 755C2995-DA0A-42D0-9D86-96B1ED055ABA
    Class: Display
    Default width: 2007
    Default height: 2853
        Pixel size casting = Yes
Port:
    UUID: 610F13DB-475F-4E21-8C50-1883D2EEBCBB
    Class: Display
    Default width: 1398
    Default height: 2034
        Pixel size casting = Yes
"""
private let innerID = "755C2995-DA0A-42D0-9D86-96B1ED055ABA"

@Test func theInnerPanelIsTheBiggestWhateverTheOrder() {
    let panels = SimDisplay.parse(Data(enumerate.utf8))
    #expect(SimFoldSupport.innerPanel(panels)?.id == innerID)
    #expect(SimFoldSupport.innerPanel(Array(panels.reversed()))?.id == innerID)
    #expect(SimFoldSupport.innerPanel(Array(panels.prefix(1))) == nil)
    #expect(SimFoldSupport.outerPanel(panels)?.id == "610F13DB-475F-4E21-8C50-1883D2EEBCBB")
    #expect(SimFoldSupport.outerPanel(Array(panels.prefix(1))) == nil)
}

private func solidPNG(gray: CGFloat) -> Data {
    let ctx = CGContext(data: nil, width: 30, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: gray, green: gray, blue: gray, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 30, height: 40))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

/// A fake simctl for a Duo whose inner screen is dark or lit: screenshots land at the path asked for.
private func duoRunner(innerDark: Bool) -> FakeRunner {
    let dark = solidPNG(gray: 0), lit = solidPNG(gray: 0.8)
    return FakeRunner { spec in
        let a = spec.arguments
        if a.starts(with: ["simctl", "list"]) { return CommandResult(out: devicesJSON) }
        if a.last == "enumerate" { return CommandResult(out: enumerate) }
        if a.contains("screenshot"), let path = a.last {
            let inner = a.contains("--display=\(innerID)")
            try? (inner && innerDark ? dark : lit).write(to: URL(fileURLWithPath: path))
        }
        return CommandResult()
    }
}

@Test func foldStateIsReadFromTheInnerScreen() async throws {
    let closed = Simctl(runner: duoRunner(innerDark: true), gate: RecordingGate())
    #expect(try await closed.foldState(renamedDuo) == .folded)
    let open = Simctl(runner: duoRunner(innerDark: false), gate: RecordingGate())
    #expect(try await open.foldState(renamedDuo) == .unfolded)
    #expect(SimFoldSupport.state(innerDark: true) == .folded && SimFoldSupport.state(innerDark: false) == .unfolded)
}

@Test func screenshotsTakeTheScreenThatIsOn() async throws {
    let closed = Simctl(runner: duoRunner(innerDark: true), gate: RecordingGate())
    #expect(ImageLuma.isDark(try await closed.litScreenshot(renamedDuo)) == false)          // the outer one
    #expect(ImageLuma.isDark(try await closed.litScreenshot(renamedDuo, screen: .inner)))
    let open = Simctl(runner: duoRunner(innerDark: false), gate: RecordingGate())
    #expect(ImageLuma.isDark(try await open.litScreenshot(renamedDuo)) == false)
}

// MARK: Screenshots that don't wait for Spotlight

/// A screenshot process that writes its PNG at once, then hangs (as simctl does on a slow metadata
/// server) until it is terminated.
private final class HangingShot: RunningCommand, @unchecked Sendable {
    let pid: Int32 = 1
    private let lock = NSLock()
    private var stop: CheckedContinuation<Void, Never>?
    private var stopped = false
    var terminated: Bool { lock.withLock { stopped } }
    func interrupt() { terminate() }
    func terminate() {
        let c: CheckedContinuation<Void, Never>? = lock.withLock { stopped = true; defer { stop = nil }; return stop }
        c?.resume()
    }
    func waitForOutput(containing needle: String, timeout: TimeInterval) async -> Bool { false }
    func wait() async -> CommandResult {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let done: Bool = lock.withLock { if stopped { return true }; stop = c; return false }
            if done { c.resume() }
        }
        return CommandResult(exitCode: 15)
    }
}

private final class HangingRunner: CommandRunner, @unchecked Sendable {
    let shot = HangingShot()
    let png: Data
    init(png: Data) { self.png = png }
    func run(_ spec: CommandSpec) async throws -> CommandResult { CommandResult() }
    func start(_ spec: CommandSpec) async throws -> any RunningCommand {
        if let path = spec.arguments.last { try png.write(to: URL(fileURLWithPath: path)) }
        return shot
    }
    func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
}

@Test func aScreenshotReturnsOnceThePNGIsWhole() async throws {
    let png = solidPNG(gray: 0.5)
    #expect(PNGFile.isWhole(png) && !PNGFile.isWhole(png.dropLast(4)) && !PNGFile.isWhole(Data("nope".utf8)))
    let runner = HangingRunner(png: png)
    let sim = Simctl(runner: runner, gate: RecordingGate())
    let started = ContinuousClock.now
    #expect(try await sim.screenshot(renamedDuo, display: innerID) == png)
    #expect(runner.shot.terminated)                           // simctl was not left hanging
    #expect(ContinuousClock.now - started < .seconds(5))
}
