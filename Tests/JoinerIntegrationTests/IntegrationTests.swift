import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
import JoinerDaemonKit
import JoinerHarness
import JoinerSystem
@testable import JoinerIntegration

// MARK: Fakes and helpers

struct FakeSampler: SystemSampling {
    func snapshot() async -> SystemSnapshot {
        let gib: UInt64 = 1_073_741_824
        return SystemSnapshot(memoryTotalBytes: 24 * gib, memoryUsedBytes: 6 * gib, memoryPressure: .normal,
                              swapUsedBytes: 0, cpuUsage: 0.05, loadAverage1m: 0.5, thermal: .nominal,
                              diskFreeBytes: 500_000_000_000, devices: [], maxDevices: 2, heavyJobs: [],
                              verdict: AdmissionVerdict(level: .go))
    }
}

struct QuietInspector: ProcessInspecting {
    func runningHeavyProcesses() -> [HeavyProcess] { [] }
    func bootedDevices() async -> [DeviceLease] { [] }
    func isAlive(pid: Int32) -> Bool { true }
}

struct SleepLauncher: SessionLauncher {
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> JoinerDaemonKit.LaunchSpec {
        JoinerDaemonKit.LaunchSpec(executable: "/bin/sleep", arguments: ["60"], cwd: project.rootPath)
    }
}

func tempDir(_ tag: String = "ji") throws -> URL {
    let d = URL(fileURLWithPath: "/tmp").appending(path: "\(tag)\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

/// Blocking client for the daemon socket.
final class Peer {
    let fd: Int32
    var framer = LineFramer()
    init(path: String) throws { fd = try UnixSocket.connect(path: path) }
    deinit { close(fd) }

    func send(_ c: Command, id: String = UUID().uuidString) {
        UnixSocket.writeAll(fd, try! JoinerWire.line(CommandEnvelope(requestID: id, command: c)))
    }

    /// Next decoded line matching `match`, or nil on timeout.
    func next<T>(timeout: TimeInterval, _ match: (Data) -> T?) -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            while let l = framer.nextLine() { if let v = match(l) { return v } }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, Int32(max(0, deadline.timeIntervalSinceNow * 1000))) <= 0 { return nil }
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return nil }
            framer.append(Data(buf[0..<n]))
        }
    }

    func event(timeout: TimeInterval = 5, _ match: (ServerEvent) -> Bool) -> ServerEvent? {
        next(timeout: timeout) { l in
            guard let e = try? JoinerWire.decoder.decode(ServerEvent.self, from: l), match(e) else { return nil }
            return e
        }
    }

    /// Hook conversation: header + payload + write-half shutdown (what `joiner hook` does).
    static func hook(path: String, event: String, session: String, payload: String) throws -> Peer {
        let p = try Peer(path: path)
        UnixSocket.writeAll(p.fd, Data("{\"hook\":\"\(event)\",\"session\":\"\(session)\"}\n\(payload)".utf8))
        shutdown(p.fd, SHUT_WR)
        return p
    }

    func answer(timeout: TimeInterval) -> String? {
        next(timeout: timeout) { l in
            ((try? JSONSerialization.jsonObject(with: l)) as? [String: Any])?["decision"] as? String
        }
    }
}

struct Rig {
    let daemon: Daemon
    let socket: String
    let governor: SystemGovernor
    let projectID: ProjectID
}

func makeRig(accounts: [Account] = []) throws -> Rig {
    let dir = try tempDir()
    let sock = dir.appending(path: "s.sock")
    let admission = AdmissionController(monitor: FakeSampler(), inspector: QuietInspector(), recheckInterval: .milliseconds(100))
    let governor = SystemGovernor(admission: admission)
    let daemon = Daemon(launcher: SleepLauncher(), hooks: HarnessHookInterpreter(), governor: governor,
                        configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                             loginPATH: "/usr/bin:/bin", stopGrace: 1))
    try daemon.start()
    let project = Project(name: "T", kind: .other, rootPath: "/tmp")
    let c = try Peer(path: sock.path)
    c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
    _ = c.event { if case .snapshot = $0 { return true }; return false }
    c.send(.upsertProject(project), id: "p")
    for a in accounts { c.send(.upsertAccount(a)) }
    _ = c.event { if case .reply("p", _, _, _) = $0 { return true }; return false }
    return Rig(daemon: daemon, socket: sock.path, governor: governor, projectID: project.id)
}

func startClaudeSession(_ rig: Rig, accountID: AccountID? = nil) throws -> (SessionID, Peer) {
    let c = try Peer(path: rig.socket)
    c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
    _ = c.event { if case .snapshot = $0 { return true }; return false }
    c.send(.newSession(NewSessionRequest(projectID: rig.projectID, harnessID: "claude", accountID: accountID)), id: "new")
    var payload: String?
    _ = c.event { e in
        if case .reply("new", _, _, let p) = e { payload = p; return true }
        return false
    }
    let id = try #require(payload.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["sessionID"] as? String)
    return (id, c)
}

let preToolUseBash = #"{"tool_name":"Bash","tool_input":{"command":"xcodebuild -scheme App build"}}"#

// MARK: Tests

@Suite(.serialized)
struct IntegrationTests {
    @Test func claudeLaunchSpec() throws {
        let root = try tempDir("jl")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appending(path: "bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appending(path: "claude")
        try "#!/bin/sh\nexit 0\n".write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o755)

        let paths = HarnessPaths(supportRoot: root.appending(path: "support"))
        let registry = HarnessRegistry(paths: paths, searchDirs: [bin.path], loadUserManifests: false)
        let launcher = HarnessSessionLauncher(registry: registry, daemon: DaemonHandle(),
                                              joinerCLIPath: "/opt/joiner/joiner", userStatusLine: { "echo mine" })
        let project = Project(name: "P", kind: .other, rootPath: root.path)
        let accountDir = AccountProvisioner(paths: paths).accountDirectory(
            accountID: "acct", harness: try #require(registry.manifest("claude"))).path
        let account = Account(id: "acct", harnessID: "claude", label: "A", configDir: accountDir)
        let session = Session(id: "sess-1", projectID: project.id, harnessID: "claude", accountID: "acct",
                              title: "t", cwd: root.path, tools: [.iosSimulator, .browser])

        let spec = try launcher.launchSpec(session: session, project: project, account: account, initialPrompt: "fix it")

        #expect(spec.executable == fake.path)
        #expect(spec.cwd == root.path)
        #expect(spec.arguments.first == "fix it")
        let a = spec.arguments
        #expect(a.firstIndex(of: "--append-system-prompt").map { a[$0 + 1].hasPrefix(HarnessSessionLauncher.systemPromptHint) } == true)
        let settingsPath = try #require(a.firstIndex(of: "--settings").map { a[$0 + 1] })
        let mcpPath = try #require(a.firstIndex(of: "--mcp-config").map { a[$0 + 1] })
        // A worker gets every tool kind, whatever the session saved (here iosSimulator and browser).
        let allKinds = ToolKind.allCases.map(\.rawValue).joined(separator: ",")
        #expect(spec.environment["JOINER_TOOLS"] == allKinds)
        #expect(spec.environment["JOINER_USER_STATUSLINE"] == "echo mine")
        #expect(spec.environment["CLAUDE_CONFIG_DIR"] == accountDir)
        #expect(spec.environment["JOINER_SESSION_ID"] == "sess-1")
        #expect(FileManager.default.fileExists(atPath: accountDir))   // account provisioned

        let settings = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: settingsPath))) as? [String: Any])
        let pre = try #require((settings["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        // Bash plus the edit tools gated by file claims share the synchronous hook.
        let bashHook = try #require(pre.first { ($0["matcher"] as? String)?.split(separator: "|").contains("Bash") == true })
        let handler = try #require((bashHook["hooks"] as? [[String: Any]])?.first)
        #expect(handler["command"] as? String == "[ -x '/opt/joiner/joiner' ] || { echo \"JoinerCode hook program is missing, so this tool is blocked. Ask the owner to restart JoinerCode.\" >&2; exit 2; }; exec '/opt/joiner/joiner' hook PreToolUse --session 'sess-1'")
        #expect(handler["timeout"] as? Int == 600)
        let mcp = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: mcpPath))) as? [String: Any])
        let server = try #require((mcp["mcpServers"] as? [String: Any])?["joiner"] as? [String: Any])
        #expect(server["command"] as? String == "/opt/joiner/joiner")
        #expect(server["args"] as? [String] == ["mcp", "--session", "sess-1", "--tools", allKinds,
                                                "--role", "worker", "--profile", "full"])
        // The skill pack rides along as a per-session Claude plugin.
        let pluginDir = try #require(a.firstIndex(of: "--plugin-dir").map { a[$0 + 1] })
        #expect(FileManager.default.fileExists(atPath: pluginDir + "/.claude-plugin/plugin.json"))
        #expect(FileManager.default.fileExists(atPath: pluginDir + "/skills/joiner-basics/SKILL.md"))
    }

    @Test func versionComparisonIsNumeric() {
        func info(_ a: String, _ b: String) -> Bool {
            HarnessInfo(id: "x", displayName: "x", glyph: "x", colorHex: "#000", installedVersion: a, latestVersion: b,
                        statusStrategy: .hooks, supportsAccounts: false).updateAvailable
        }
        #expect(info("1.9.2", "1.10.0"))
        #expect(!info("1.10.0", "1.9.2"))
        #expect(!info("2.1.303", "2.1.303"))
        #expect(!info("v2.0", "2.0.0"))
    }

    @Test func secondHeavyCommandWaitsForFirst() throws {
        let rig = try makeRig()
        defer { rig.daemon.stop() }
        let (a, _) = try startClaudeSession(rig)
        let (b, ctl) = try startClaudeSession(rig)
        // Strict mode: one heavy job at a time (the shared pool would run both; BuildPoolTests cover it).
        var strict = AdmissionPolicy.recommended
        strict.heavyJobMode = .strict
        ctl.send(.setAdmissionPolicy(strict), id: "strict")
        _ = ctl.event { e in if case .reply("strict", _, _, _) = e { return true }; return false }
        Thread.sleep(forTimeInterval: 0.1)

        let first = try Peer.hook(path: rig.socket, event: "PreToolUse", session: a, payload: preToolUseBash)
        #expect(first.answer(timeout: 5) == "allow")

        let second = try Peer.hook(path: rig.socket, event: "PreToolUse", session: b, payload: preToolUseBash)
        #expect(second.answer(timeout: 0.8) == nil)   // held
        let waiting = ctl.event(timeout: 3) { e in
            if case .sessionUpserted(let s) = e, s.id == b, s.state == .waitingForResources { return true }
            return false
        }
        guard case .sessionUpserted(let held)? = waiting else { Issue.record("session never showed waiting"); return }
        #expect(held.lastMessage?.hasPrefix("Waiting on build lock") == true)

        // First command finishes: PostToolUse releases its ticket and the second is let through.
        let post = try Peer.hook(path: rig.socket, event: "PostToolUse", session: a, payload: "{}")
        _ = post
        #expect(second.answer(timeout: 5) == "allow")
        let resumed = ctl.event(timeout: 3) { e in
            if case .sessionUpserted(let s) = e, s.id == b, s.state == .working { return true }
            return false
        }
        #expect(resumed != nil)
    }

    @Test func lightCommandsAndOtherToolsPassImmediately() throws {
        let rig = try makeRig()
        defer { rig.daemon.stop() }
        let (a, _) = try startClaudeSession(rig)
        let light = try Peer.hook(path: rig.socket, event: "PreToolUse", session: a,
                                  payload: #"{"tool_name":"Bash","tool_input":{"command":"ls -la"}}"#)
        #expect(light.answer(timeout: 3) == "allow")
        let read = try Peer.hook(path: rig.socket, event: "PreToolUse", session: a,
                                 payload: #"{"tool_name":"Read","tool_input":{"file_path":"/tmp/x"}}"#)
        #expect(read.answer(timeout: 3) == "allow")
    }

    @Test func statusLineUpdatesAccountUsage() throws {
        let acct = Account(id: "acct-1", harnessID: "claude", label: "Max")
        let rig = try makeRig(accounts: [acct])
        defer { rig.daemon.stop() }
        let (s, ctl) = try startClaudeSession(rig, accountID: "acct-1")
        let payload = #"{"model":{"display_name":"Opus"},"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":1900000000},"seven_day":{"used_percentage":7.5,"resets_at":1900500000}}}"#
        _ = try Peer.hook(path: rig.socket, event: "StatusLine", session: s, payload: payload)
        let e = ctl.event(timeout: 5) { e in
            if case .accountUpserted(let a) = e, a.usage != nil { return true }
            return false
        }
        guard case .accountUpserted(let updated)? = e else { Issue.record("no accountUpserted"); return }
        #expect(updated.id == "acct-1")
        #expect(updated.usage?.windowLabel == "5h")
        #expect(abs((updated.usage?.fraction ?? 0) - 0.42) < 0.001)
        #expect(updated.usage?.resetsAt == Date(timeIntervalSince1970: 1_900_000_000))
        #expect(abs((updated.weeklyUsage?.fraction ?? 0) - 0.075) < 0.001)
    }

    @Test func systemSnapshotsOnlyWhileSubscribed() async throws {
        let rig = try makeRig()
        defer { rig.daemon.stop() }
        let c = try Peer(path: rig.socket)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        let e = c.event(timeout: 5) { if case .system = $0 { return true }; return false }
        #expect(e != nil)
    }
}

struct XcodeMCPGateTests {
    /// The command a gated Xcode tool reports is one the heavy-job classifier counts, so it waits for the slot.
    @Test func xcodeToolsClassifyAsHeavy() {
        for tool in XcodeMCP.buildTools {
            let cmd = XcodeMCP.heavyCommand(forTool: XcodeMCP.toolPrefix + tool)
            #expect(cmd.flatMap(HeavyJobClassifier.classify) != nil, "\(tool)")
        }
    }

    /// The claim patch keeps Xcode's tools in the synchronous hook and adds the edit tools.
    @Test func claimPatchKeepsXcodeToolsGated() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "xcgate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "claude-settings.json")
        let settings = HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "s")
        try JSONSerialization.data(withJSONObject: settings).write(to: url)
        CoordinatorLaunch.patchClaimHook(settingsPath: url.path)
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let pre = try #require((root["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        let sync = try #require(pre.first?["matcher"] as? String).split(separator: "|").map(String.init)
        #expect(sync.contains("Bash") && sync.contains("Edit") && sync.contains("mcp__xcode__BuildProject"))
        #expect((pre.last?["matcher"] as? String)?.contains("mcp__xcode__BuildProject") == true)
    }
}

