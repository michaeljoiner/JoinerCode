import Foundation
import Testing
@testable import JoinerAppDev
@testable import JoinerIntegration
import JoinerSystem

/// Real phones through mobilecli: its output, the signing profile for the iPhone agent, and who holds a phone.
@Suite struct PhoneToolsTests {
    static let devicesJSON = #"""
    {"status":"ok","data":{"devices":[
      {"id":"00008110-0001234567890ABC","name":"Sam's iPhone 13 Mini","platform":"ios","type":"real","version":"26.1","state":"online","model":"iPhone14,4"},
      {"id":"emulator-5554","name":"Pixel","platform":"android","type":"emulator","version":"16","state":"online","model":""},
      {"id":"R5CT","name":"Galaxy","platform":"android","type":"real","version":"15","state":"online","model":"SM-S921"}]}}
    """#

    @Test func parsesTheEnvelopeAndErrors() throws {
        let ok = try MobileCLI.parse(stdout: Data(#"{"status":"ok","data":{"x":1}}"#.utf8), stderr: "", exitCode: 0, timedOut: false, command: "c")
        #expect((ok as? [String: Any])?["x"] as? Int == 1)
        #expect(throws: AppDevError.self) {
            try MobileCLI.parse(stdout: Data(#"{"status":"error","error":"device not found"}"#.utf8), stderr: "", exitCode: 1, timedOut: false, command: "c")
        }
        let text = try MobileCLI.parse(stdout: Data("Window\n  Button \"Go\" @e1\n".utf8), stderr: "", exitCode: 0, timedOut: false, command: "snapshot")
        #expect((text as? String)?.contains("@e1") == true)
        #expect(MobileCLI.clean("2026/12/03 14:00:00.123456 agent not installed") == "agent not installed")
    }

    @Test func onlyRealPhonesCount() {
        let data = try? MobileCLI.parse(stdout: Data(Self.devicesJSON.utf8), stderr: "", exitCode: 0, timedOut: false, command: "devices")
        let real = MobileCLI.devices(from: data).filter(\.isPhysical).map(\.id)
        #expect(real == ["00008110-0001234567890ABC", "R5CT"])
    }

    @Test func picksADevelopmentProfileThatCoversThePhone() throws {
        func plist(_ app: String, devices: [String], gta: Bool = true, expires: Date = .distantFuture) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: [
                "Name": app, "ExpirationDate": expires, "ProvisionedDevices": devices,
                "Entitlements": ["application-identifier": app, "get-task-allow": gta],
            ] as [String: Any], format: .xml, options: 0)
        }
        let udid = "00008110-0001234567890ABC"
        #expect(MobileCLI.profile(plist: try plist("TEAM.*", devices: [udid]), path: "p", udid: udid, now: .now) != nil)
        #expect(MobileCLI.profile(plist: try plist("TEAM.\(MobileCLI.agentBundleID)", devices: [udid]), path: "p", udid: udid, now: .now) != nil)
        #expect(MobileCLI.profile(plist: try plist("TEAM.com.other.app", devices: [udid]), path: "p", udid: udid, now: .now) == nil)
        #expect(MobileCLI.profile(plist: try plist("TEAM.*", devices: ["other"]), path: "p", udid: udid, now: .now) == nil)
        #expect(MobileCLI.profile(plist: try plist("TEAM.*", devices: [udid], gta: false), path: "p", udid: udid, now: .now) == nil)
        #expect(MobileCLI.profile(plist: try plist("TEAM.*", devices: [udid], expires: .distantPast), path: "p", udid: udid, now: .now) == nil)
    }

    @Test func swipeDirectionsCrossTheMiddle() throws {
        #expect(try JoinerToolRouter.swipePoints(direction: "up", width: 375, height: 812) == "188,650,188,162")
        #expect(try JoinerToolRouter.swipePoints(direction: "left", width: 375, height: 812) == "300,406,75,406")
        #expect(throws: ToolError.self) { try JoinerToolRouter.swipePoints(direction: "sideways", width: 1, height: 1) }
    }

    private func router() async -> (JoinerToolRouter, PhoneFakeRunner) {
        let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector())
        let runner = PhoneFakeRunner { spec in
            if spec.arguments.first == "devices" { return CommandResult(out: Self.devicesJSON) }
            if spec.arguments.first == "snapshot" { return CommandResult(out: "Window\n  Button \"Start\" @e3\n") }
            return CommandResult(out: #"{"status":"ok","data":{"status":"ok"}}"#)
        }
        let r = JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: nil), http: ToolsFakeHTTP())
        await r.phones.use(MobileCLI(executable: "/fake/mobilecli", runner: runner))
        return (r, runner)
    }

    @Test func aPhoneBelongsToOneAgentAtATime() async {
        let (r, runner) = await router()
        let tree = await r.call(sessionID: "s1", name: "phone_tree", argumentsJSON: #"{"device":"13 mini"}"#)
        #expect(tree.ok && tree.contentJSON.contains("@e3"))
        // s1 now holds it, so a call without device goes to it.
        let tap = await r.call(sessionID: "s1", name: "phone_tap", argumentsJSON: #"{"ref":"e3"}"#)
        #expect(tap.ok)
        #expect(runner.calls.contains { $0.arguments == ["io", "tap", "@e3", "--device", "00008110-0001234567890ABC"] })

        let other = await r.call(sessionID: "s2", name: "phone_tap", argumentsJSON: #"{"device":"00008110-0001234567890ABC","x":10,"y":20}"#)
        #expect(!other.ok && other.contentJSON.contains("in use"))
        let forced = await r.call(sessionID: "s2", name: "phone_tap", argumentsJSON: #"{"device":"00008110-0001234567890ABC","x":10,"y":20,"force":true}"#)
        #expect(forced.ok)

        await r.sessionEnded("s2")
        let back = await r.call(sessionID: "s1", name: "phone_button", argumentsJSON: #"{"device":"Galaxy","button":"back"}"#)
        #expect(back.ok)
        #expect(runner.calls.contains { $0.arguments == ["io", "button", "BACK", "--device", "R5CT"] })
    }

    @Test func anIPhoneGetsItsAgentFromXcodeOnceAndLosesItOnRelease() async {
        let (r, runner) = await router()
        _ = await r.call(sessionID: "s1", name: "phone_apps", argumentsJSON: #"{"device":"13 mini"}"#)
        #expect(runner.started.isEmpty)   // listing apps needs no agent
        _ = await r.call(sessionID: "s1", name: "phone_tree", argumentsJSON: "{}")
        _ = await r.call(sessionID: "s1", name: "phone_tap", argumentsJSON: #"{"ref":"@e1"}"#)
        #expect(runner.started.count == 1)
        #expect(runner.started.first?.executable == "xcodebuild")
        #expect(runner.started.first?.arguments.contains("id=00008110-0001234567890ABC") == true)
        _ = await r.call(sessionID: "s1", name: "phone_release", argumentsJSON: "{}")
        #expect(runner.terminated == 1)
        // Android phones never start one.
        _ = await r.call(sessionID: "s1", name: "phone_tree", argumentsJSON: #"{"device":"Galaxy"}"#)
        #expect(runner.started.count == 1)
    }

    @Test func emulatorsAreNotPhones() async {
        let (r, _) = await router()
        let out = await r.call(sessionID: "s1", name: "phone_tree", argumentsJSON: #"{"device":"emulator-5554"}"#)
        #expect(!out.ok && out.contentJSON.contains("emu_"))
        let list = await r.call(sessionID: "s1", name: "phone_list", argumentsJSON: "{}")
        #expect(list.ok && list.contentJSON.contains("Galaxy") && !list.contentJSON.contains("emulator-5554"))
    }
}


/// Runs commands through a handler, and starts long-running ones that print the agent's start line.
final class PhoneFakeRunner: CommandRunner, @unchecked Sendable {
    typealias Handler = @Sendable (CommandSpec) async -> CommandResult
    private let lock = NSLock()
    private var _calls: [CommandSpec] = [], _started: [CommandSpec] = [], _terminated = 0
    let handler: Handler
    init(_ handler: @escaping Handler) { self.handler = handler }

    var calls: [CommandSpec] { lock.withLock { _calls } }
    var started: [CommandSpec] { lock.withLock { _started } }
    var terminated: Int { lock.withLock { _terminated } }
    func noteTerminated() { lock.withLock { _terminated += 1 } }

    func run(_ spec: CommandSpec) async throws -> CommandResult {
        lock.withLock { _calls.append(spec) }
        return await handler(spec)
    }
    func start(_ spec: CommandSpec) async throws -> any RunningCommand {
        lock.withLock { _started.append(spec) }
        return Running(owner: self)
    }
    func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }

    final class Running: RunningCommand, @unchecked Sendable {
        let owner: PhoneFakeRunner
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<CommandResult, Never>] = []
        private var done = false
        init(owner: PhoneFakeRunner) { self.owner = owner }
        var pid: Int32 { 4242 }
        func interrupt() { terminate() }
        func terminate() {
            let (first, w): (Bool, [CheckedContinuation<CommandResult, Never>]) = lock.withLock {
                guard !done else { return (false, []) }
                done = true
                defer { waiters = [] }
                return (true, waiters)
            }
            if first { owner.noteTerminated() }
            for c in w { c.resume(returning: CommandResult(exitCode: 15)) }
        }
        func waitForOutput(containing needle: String, timeout: TimeInterval) async -> Bool { true }
        func wait() async -> CommandResult {
            await withCheckedContinuation { c in
                let finished = lock.withLock { () -> Bool in
                    if done { return true }
                    waiters.append(c)
                    return false
                }
                if finished { c.resume(returning: CommandResult(exitCode: 15)) }
            }
        }
    }
}
