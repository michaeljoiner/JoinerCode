import Foundation
import JoinerAppDev
import JoinerDaemonKit
import JoinerProtocol
import JoinerSystem
import Synchronization
import Testing
@testable import JoinerIntegration

/// Another Mac, played by a folder, with one made-up simulator showing "Sign in", then "Settings" once tapped.
/// (`FakeMac` in JoinerAppDevTests covers the scripts themselves.)
private struct SmallFakeMac: BuildHostTransport {
    static let phone = "11111111-2222-3333-4444-555555555555"
    let home = URL(fileURLWithPath: "/private/tmp/jc-smallmac-\(UUID().uuidString.prefix(8))")

    init() throws {
        for d in ["bin", "state", "support"] {
            try FileManager.default.createDirectory(at: home.appending(path: d), withIntermediateDirectories: true)
        }
        func node(_ label: String) -> String { #"[{"type":"Button","AXLabel":"\#(label)","frame":{"x":20,"y":100,"width":100,"height":40},"enabled":true}]"# }
        try tool("sysctl", "echo \(16 * 1_073_741_824)")
        try tool("memory_pressure", "echo 'System-wide memory free percentage: 60%'")
        try tool("simslim", #"[ "$1" = on ] && touch "$S/booted"; exit 0"#)
        try tool("axe", #"""
        echo "axe $*" >> "$S/calls"
        case "$1" in
          tap) touch "$S/tapped";;
          describe-ui) if [ -e "$S/tapped" ]; then echo '\#(node("Settings"))'; else echo '\#(node("Sign in"))'; fi;;
        esac
        """#)
        try tool("xcrun", #"""
        shift
        st=Shutdown; [ -e "$S/booted" ] && st=Booted
        case "$1 $2" in
          "list -j") printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-1":[{"udid":"\#(Self.phone)","name":"iPhone 17","state":"%s","isAvailable":true}]},"runtimes":[],"devicetypes":[],"pairs":{}}' $st;;
          "list devices") if [ "$3" = available ] || [ $st = Booted ]; then echo "    iPhone 17 (\#(Self.phone)) ($st) "; fi;;
          "bootstatus "*) touch "$S/booted";;
          "shutdown "*) rm -f "$S/booted";;
          "io "*) for f; do :; done; printf 'JPEG\377\331' > "$f";;
        esac
        exit 0
        """#)
    }

    private func tool(_ name: String, _ body: String) throws {
        let f = home.appending(path: "bin/" + name)
        try Data("#!/bin/bash\nS='\(home.path)/state'\n\(body)\n".utf8).write(to: f)
        chmod(f.path, 0o755)
    }
    func shellArgv(_ host: BuildHost, commandLine: String) throws -> [String] {
        ["/usr/bin/env", "HOME=" + home.path, "ZDOTDIR=" + home.path, "JOINER_PLAIN_PATH=1",
         "PATH=" + home.path + "/bin:/usr/bin:/bin:/usr/sbin:/sbin", "/bin/sh", "-c", commandLine]
    }
    func rsyncTarget(_ host: BuildHost, absolutePath: String) throws -> (options: [String], spec: String) { ([], absolutePath) }

    func service() throws -> BuildHostService {
        var f = BuildHostsFile()
        f.upsert(BuildHost(name: "mini", hostname: "mini.local"))
        let support = home.appending(path: "support")
        try f.write(to: BuildHostsFile.url(supportRoot: support))
        return BuildHostService(supportRoot: support, transport: self, localXcode: { ("27.1", "27A9275") })
    }
    var calls: String { (try? String(contentsOf: home.appending(path: "state/calls"), encoding: .utf8)) ?? "" }
    var isBooted: Bool { FileManager.default.fileExists(atPath: home.appending(path: "state/booted").path) }
    func remove() { try? FileManager.default.removeItem(at: home) }
}

/// Serialized: `BuildHosts` and `RemoteSimHub` are one per process.
@Suite(.serialized) struct RemoteSimToolsTests {
    private let ref = "mini/" + SmallFakeMac.phone

    private func router(_ messages: @escaping @Sendable (SessionID, String) -> Void = { _, _ in }) -> JoinerToolRouter {
        JoinerToolRouter(admission: AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                                        recheckInterval: .milliseconds(50), deviceCacheSeconds: 0),
                         runner: ToolsFakeRunner { _ in CommandResult(out: "") }, credentials: ToolsFakeCreds(creds: nil), http: ToolsFakeHTTP(),
                         messages: messages)
    }

    @Test func takeOverAndScreenDiffsWorkOnAnotherMac() async throws {
        let mac = try SmallFakeMac()
        BuildHosts.install(try mac.service(), offersBuilds: false)
        defer { BuildHosts.install(nil); mac.remove() }
        let sent = Mutex<[(SessionID, String)]>([])
        let r = router { id, t in sent.withLock { $0.append((id, t)) } }
        func call(_ session: SessionID?, _ name: String, _ args: String) async -> (ok: Bool, text: String) {
            let out = await r.call(sessionID: session, name: name, argumentsJSON: args)
            return (out.ok, text(out))
        }
        let boot = await call("s", "sim_boot", #"{"udid":"\#(ref)"}"#)
        #expect(boot.ok, "\(boot.text)")

        // An agent's tap and typing come back with what changed, by ref, under the full name.
        let tree = await call("s", "ui_tree", #"{"device":"\#(ref)","platform":"ios"}"#)
        #expect(tree.text.contains("Sign in"), "\(tree.text)")
        let tap = await call("s", "ui_tap", #"{"device":"\#(ref)","platform":"ios","label":"Sign in"}"#)
        #expect(tap.ok && tap.text.contains("Settings"), "\(tap.text)")
        let typed = await call("s", "ui_type", #"{"device":"\#(ref)","platform":"ios","text":"hi"}"#)
        #expect(typed.ok && typed.text.contains("Nothing changed on screen."), "\(typed.text)")

        #expect(!(await call("s", "device_hold", #"{"device":"\#(ref)","held":true}"#)).ok, "agents can't take over")
        let hold = await call(nil, "device_hold", #"{"device":"\#(ref)","held":true}"#)
        #expect(hold.ok && hold.text.contains("iPhone 17 on mini"), "\(hold.text)")
        let before = mac.calls.components(separatedBy: "axe t").count
        for (name, args) in [("ui_tap", #"{"device":"\#(ref)","platform":"ios","label":"Settings","force":true}"#), ("sim_type", #"{"udid":"\#(ref)","text":"x"}"#),
                             ("sim_home", #"{"udid":"\#(ref)"}"#), ("sim_shutdown", #"{"udid":"\#(ref)"}"#)] {
            let no = await call("s", name, args)
            #expect(!no.ok && no.text.contains("The owner has taken over iPhone 17 on mini"), "\(name): \(no.text)")
        }
        // Booting it again changes nothing, so it is no way around the hold.
        _ = await call("s", "sim_boot", #"{"udid":"\#(ref)"}"#)
        #expect(!(await call("s", "sim_type", #"{"udid":"\#(ref)","text":"x"}"#)).ok)
        #expect(mac.isBooted && mac.calls.components(separatedBy: "axe t").count == before)
        #expect((await call("s", "ui_tree", #"{"device":"\#(ref)","platform":"ios"}"#)).ok, "looking stays open")
        #expect((await call(nil, "device_hold", "{}")).text.contains(ref))

        // The owner's own input, the way the Devices panel sends it.
        #expect((await call(nil, "ui_tap", #"{"device":"\#(ref)","platform":"ios","x":3,"y":4}"#)).ok)
        #expect((await call(nil, "sim_type", #"{"udid":"\#(ref)","text":"ok"}"#)).ok)
        #expect((await call(nil, "sim_type", #"{"udid":"\#(ref)","keycode":42}"#)).ok)
        #expect((await call(nil, "sim_swipe", #"{"udid":"\#(ref)","fromX":1,"fromY":2,"toX":3,"toY":4,"durationSeconds":0.2}"#)).ok)
        #expect((await call(nil, "device_viewing", #"{"device":"\#(ref)","viewing":true}"#)).ok)
        #expect(mac.calls.contains("axe key 42") && mac.calls.contains("axe swipe") && mac.calls.contains("axe type -- ok"))

        let back = await call(nil, "device_hold", #"{"device":"\#(ref)","held":false}"#)
        #expect(back.ok, "\(back.text)")
        let mail = sent.withLock { $0 }
        #expect(mail.count == 1 && mail.first?.0 == "s" && mail.first?.1.contains("iPhone 17 on mini") == true, "\(mail)")
        #expect((await call("s", "ui_tap", #"{"device":"\#(ref)","platform":"ios","label":"Settings"}"#)).ok)
        #expect((await call("s", "sim_shutdown", #"{"udid":"\#(ref)"}"#)).ok)
        #expect(!mac.isBooted)
    }

    @Test func framesWaitForTheViewerToTakeTheLastOne() async throws {
        let mac = try SmallFakeMac()
        let sims = RemoteSims(service: try mac.service())
        defer { mac.remove() }
        let phone = try #require(RemoteSimRef(ref))
        _ = try await sims.boot(phone, session: nil, label: "app")
        let stream = BuildHosts.records(try await sims.frames(phone, session: nil))
        var it = stream.makeAsyncIterator()
        let first = try #require(await it.next())
        #expect(first.data.starts(with: Data("JPEG".utf8)))
        first.ack()
        // The screen never changes here, so nothing more comes; shutting down ends the view.
        try await sims.shutdown(phone, session: nil)
        #expect(await it.next() == nil)
    }
}
