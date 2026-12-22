import Foundation
import Testing
import JoinerAppDev
import JoinerMCP
import JoinerProtocol
import JoinerSystem
import Synchronization
@testable import JoinerIntegration

/// A simulator with two screens: tapping "Sign in" opens Home.
private final class FakePhone: Sendable {
    let home = Mutex(false)
    func handle(_ s: CommandSpec) -> CommandResult {
        if s.arguments.contains("list"), s.arguments.contains("simctl") { return CommandResult(out: s.arguments.contains("launchctl") ? "" : simListJSON) }
        if s.executable == "axe" {
            if s.arguments.first == "tap" { home.withLock { $0 = true } }
            if s.arguments.first == "describe-ui" { return CommandResult(out: home.withLock { $0 } ? Self.homeJSON : Self.loginJSON) }
        }
        if s.arguments.contains("screenshot") {
            let png = makePNG(width: 120, height: 260)
            if let path = s.arguments.last, path.hasPrefix("/") { try? png.write(to: URL(fileURLWithPath: path)) }
            return CommandResult(stdout: png)
        }
        return CommandResult(out: "")
    }
    static func node(_ type: String, _ label: String, _ id: String, _ y: Int) -> String {
        "{\"type\":\"\(type)\",\"AXLabel\":\"\(label)\",\"AXUniqueId\":\"\(id)\",\"frame\":{\"x\":20,\"y\":\(y),\"width\":100,\"height\":40},\"enabled\":true,\"children\":[]}"
    }
    static let loginJSON = "[" + [node("Button", "Sign in", "sign_in", 200), node("SecureTextField", "Password", "pw", 100)].joined(separator: ",") + "]"
    static let homeJSON = "[" + [node("Button", "Settings", "", 50), node("Button", "Profile", "", 100), node("StaticText", "Welcome", "", 150)].joined(separator: ",") + "]"
}

@Suite struct UIActionToolsTests {
    private func router(_ phone: FakePhone, messages: @escaping @Sendable (SessionID, String) -> Void = { _, _ in }) -> (JoinerToolRouter, ToolsFakeRunner) {
        let runner = ToolsFakeRunner { phone.handle($0) }
        let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                            recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
        return (JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: nil), http: ToolsFakeHTTP(),
                                 deviceWaitTimeout: .milliseconds(300), heavyWaitTimeout: .seconds(5), messages: messages), runner)
    }

    @Test func aTapReturnsTheNewScreenWithRefsThatWork() async {
        let (r, runner) = router(FakePhone())
        let t = await r.call(sessionID: "s", name: "ui_tap", argumentsJSON: #"{"platform":"ios","device":"AAAA","label":"Sign in"}"#)
        #expect(t.ok && text(t).contains("New screen:") && text(t).contains("- Button \"Settings\" [ref=e3]"), "\(text(t))")
        let next = await r.call(sessionID: "s", name: "ui_tap", argumentsJSON: #"{"platform":"ios","device":"AAAA","ref":"e4"}"#)
        #expect(next.ok && text(next).contains("Tapped - Button \"Profile\"") && text(next).contains("Nothing changed on screen."), "\(text(next))")
        // The login button's ref no longer means anything.
        #expect(!(await r.call(sessionID: "s", name: "ui_tap", argumentsJSON: #"{"platform":"ios","device":"AAAA","ref":"e1"}"#)).ok)
        // The Mac app's own taps don't read the screen.
        let before = runner.calls.count
        _ = await r.call(sessionID: nil, name: "ui_tap", argumentsJSON: #"{"platform":"ios","device":"AAAA","x":1,"y":2}"#)
        #expect(runner.calls.count == before + 1)
        let fast = await r.call(sessionID: "s", name: "sim_swipe", argumentsJSON: #"{"udid":"AAAA","fromX":1,"fromY":1,"toX":2,"toY":2,"settle":false}"#)
        #expect(text(fast).hasPrefix("Swiped. The screen may have changed"))
    }

    @Test func takeOverRefusesAgentsAndHandsBackWhatChanged() async {
        let sent = Mutex<[(SessionID, String)]>([])
        let phone = FakePhone()
        let (r, runner) = router(phone, messages: { id, t in sent.withLock { $0.append((id, t)) } })
        #expect(!(await r.call(sessionID: "s", name: "device_hold", argumentsJSON: #"{"device":"AAAA","held":true}"#)).ok)
        let hold = await r.call(sessionID: nil, name: "device_hold", argumentsJSON: #"{"device":"03F39CBC-4108-45C3-BB21-AD907C0B1AFD","held":true}"#)
        #expect(hold.ok, "\(text(hold))")
        let id = "03F39CBC-4108-45C3-BB21-AD907C0B1AFD"
        for (name, args) in [("ui_tap", #"{"device":"\#(id)","label":"Sign in","force":true}"#), ("sim_type", #"{"udid":"\#(id)","text":"x"}"#),
                             ("sim_shutdown", #"{"udid":"\#(id)"}"#)] {
            let no = await r.call(sessionID: "s", name: name, argumentsJSON: args)
            #expect(!no.ok && text(no).contains("The owner has taken over"), "\(name): \(text(no))")
        }
        #expect(!runner.calls.contains { $0.arguments.first == "tap" || $0.arguments.contains("shutdown") })
        #expect((await r.call(sessionID: "s", name: "ui_tree", argumentsJSON: #"{"device":"\#(id)"}"#)).ok)
        #expect(text(await r.call(sessionID: nil, name: "device_hold", argumentsJSON: "{}")).contains(id))
        // The owner signs in, then gives it back.
        #expect((await r.call(sessionID: nil, name: "ui_tap", argumentsJSON: #"{"device":"\#(id)","platform":"ios","x":30,"y":210}"#)).ok)
        let back = await r.call(sessionID: nil, name: "device_hold", argumentsJSON: #"{"device":"\#(id)","held":false}"#)
        #expect(back.ok && text(back).contains("\"Settings\""), "\(text(back))")
        let mail = sent.withLock { $0 }
        #expect(mail.count == 1 && mail.first?.0 == "s" && mail.first?.1.contains("Settings") == true)
        // The refused agent was told; another one hears it with its next call, once.
        let told = await r.call(sessionID: "s", name: "ui_tap", argumentsJSON: #"{"device":"\#(id)","label":"Profile"}"#)
        #expect(told.ok && !text(told).contains("gave it back"), "\(text(told))")
        let other = await r.call(sessionID: "t", name: "ui_tap", argumentsJSON: #"{"device":"\#(id)","label":"Profile"}"#)
        #expect(text(other).contains("gave it back"))
        #expect(!text(await r.call(sessionID: "t", name: "ui_tap", argumentsJSON: #"{"device":"\#(id)","label":"Profile"}"#)).contains("gave it back"))
    }

    @Test func recordsAFlowFromTheAgentsOwnSteps() async throws {
        let root = NSTemporaryDirectory() + "rec-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (r, _) = router(FakePhone())
        func call(_ n: String, _ a: String, as s: SessionID? = "s") async -> (ok: Bool, contentJSON: String) { await r.call(sessionID: s, name: n, argumentsJSON: a) }
        #expect((await call("flow_record", #"{"action":"start","platform":"ios","device":"AAAA"}"#)).ok)
        #expect(!(await call("flow_record", #"{"action":"start","platform":"ios","device":"AAAA"}"#, as: "other")).ok)
        #expect((await call("sim_launch", #"{"udid":"AAAA","bundleId":"com.x.app"}"#)).ok)
        #expect((await call("ui_type", #"{"platform":"ios","device":"AAAA","ref":"e2","text":"hunter2"}"#)).ok == false)   // no tree yet: not recorded
        _ = await call("ui_tree", #"{"platform":"ios","device":"AAAA"}"#)
        _ = await call("sim_type", #"{"udid":"AAAA","text":"hunter2"}"#)
        _ = await call("ui_tap", #"{"platform":"ios","device":"AAAA","x":30,"y":210}"#, as: nil)   // the owner's, not the agent's
        _ = await call("ui_tap", #"{"platform":"ios","device":"AAAA","label":"Profile"}"#)
        _ = await call("ui_assert", #"{"platform":"ios","device":"AAAA","label":"Welcome"}"#)
        let done = await call("flow_record", #"{"action":"stop","platform":"ios","device":"AAAA","name":"login","project":"\#(root)"}"#)
        #expect(done.ok && !text(done).contains("hunter2"), "\(text(done))")
        let yaml = try String(contentsOfFile: root + "/.maestro/login.yaml", encoding: .utf8)
        #expect(yaml == "appId: com.x.app\n---\n- launchApp\n- inputText: ${PASSWORD}\n- tapOn:\n    text: 'Profile'\n- assertVisible:\n    text: 'Welcome'\n", "\(yaml)")
        #expect(!(await call("flow_record", #"{"action":"stop","platform":"ios","device":"AAAA","name":"login"}"#)).ok)
    }

    @Test func proofSheetReturnsOnePictureAndListsFailures() async throws {
        let root = NSTemporaryDirectory() + "proof-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (r, runner) = router(FakePhone())
        let saved = Mutex<[(path: String, caption: String)]>([])
        ProofPages.install { _, _, _, pictures in saved.withLock { $0 = pictures }; return (true, "LINK") }
        defer { ProofPages.install { _, _, _, _ in nil } }
        let screens = #"[{\"name\":\"Home\",\"settle\":0},{\"name\":\"Pay\",\"flow\":\".maestro/none.yaml\",\"settle\":0}]"#
        let out = await r.call(sessionID: "s", name: "proof_sheet", argumentsJSON:
            #"{"project":"\#(root)","ios_app":"com.x.app","devices":["iPhone A","Nope"],"appearances":["light","dark"],"text_sizes":["largest"],"screens_json":"\#(screens)"}"#)
        let t = text(out)
        #expect(!out.ok && t.contains("2 of 4 screenshots on 1 device."), "\(t)")
        #expect(t.contains("Nope: no simulator") && t.contains("Pay on iPhone A, dark, largest text: No flow file") && t.contains("LINK"), "\(t)")
        #expect(blocks(out).filter { $0["type"] as? String == "image" }.count == 1)
        #expect(saved.withLock { $0.map(\.caption) } == ["All screens", "Home, iPhone A, light, largest text", "Home, iPhone A, dark, largest text"])
        #expect(runner.calls.contains { $0.arguments.contains("accessibility-extra-extra-extra-large") })
        // It was running already, so it stays up.
        #expect(!runner.calls.contains { $0.arguments.contains("shutdown") || $0.arguments.contains("boot") })
    }

    @Test func proofSheetBootsWithinTheLimitAndShutsDownAgain() async throws {
        let (r, runner) = router(FakePhone())
        let out = await r.call(sessionID: "s", name: "proof_sheet", argumentsJSON:
            #"{"project":"/nonexistent","ios_app":"com.x.app","devices":["iPhone B"],"screens_json":"[{\"name\":\"Home\",\"settle\":0}]"}"#)
        #expect(out.ok, "\(text(out))")
        #expect(runner.calls.contains { $0.arguments == ["simctl", "shutdown", "BBBB"] })
        #expect(await r.admission.leases.isEmpty)
        // Two devices held by others: no third.
        #expect(await r.admission.acquireDevice(platform: .ios, id: "X1", name: "X1", sessionID: "o", timeout: .seconds(1)) != nil)
        #expect(await r.admission.acquireDevice(platform: .ios, id: "X2", name: "X2", sessionID: "o", timeout: .seconds(1)) != nil)
        let boots = runner.calls.filter { $0.arguments.contains("bootstatus") }.count
        let full = await r.call(sessionID: "s", name: "proof_sheet", argumentsJSON:
            #"{"project":"/nonexistent","ios_app":"com.x.app","devices":["iPhone C"],"screens_json":"[{\"name\":\"Home\",\"settle\":0}]"}"#)
        #expect(!full.ok && text(full).contains("No device lease"), "\(text(full))")
        #expect(runner.calls.filter { $0.arguments.contains("bootstatus") }.count == boots)
        let none = await r.call(sessionID: "s", name: "proof_sheet", argumentsJSON: #"{"project":"/nonexistent"}"#)
        #expect(!none.ok && text(none).contains("ios_app"))
    }
}
