import Testing
import Foundation
import Synchronization
import JoinerProtocol
@testable import JoinerDaemonKit

/// Opt-in runs of the chat drivers against the installed CLIs. Off unless `JOINER_LIVE_CLI_TESTS=1`
/// (they spend a few tokens). Each uses a scratch folder under the temp dir and the cheapest model.
private let liveEnabled = ProcessInfo.processInfo.environment["JOINER_LIVE_CLI_TESTS"] == "1"

/// Collects a driver's events so a test can wait for one.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var store: [DriverEvent] = []
    private var task: Task<Void, Never>?

    init(_ driver: any ChatDriver) {
        let stream = driver.events
        task = Task { [weak self] in for await e in stream { self?.add(e) } }
    }
    private func add(_ e: DriverEvent) { lock.lock(); store.append(e); lock.unlock() }
    deinit { task?.cancel() }

    var all: [DriverEvent] { lock.lock(); defer { lock.unlock() }; return store }

    /// The first event after `from` that `match` returns a value for, within `timeout` seconds.
    func wait<T: Sendable>(from: Int = 0, timeout: TimeInterval, _ match: @Sendable (DriverEvent) -> T?) async -> (T, Int)? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let snapshot = all
            if snapshot.count > from {
                for i in from..<snapshot.count { if let v = match(snapshot[i]) { return (v, i + 1) } }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    var summary: String {
        all.map { e -> String in
            switch e {
            case .textDelta(_, _, let d): return "text(\(d.count))"
            case .thinkingDelta: return "think"
            case .turn(let t): return "turn(\(t.kind),\(t.streaming == true ? "s" : "f"))"
            default: return "\(e)".prefix(80).description
            }
        }.joined(separator: " ")
    }
}

private func scratch(_ name: String) -> String {
    let dir = FileManager.default.temporaryDirectory.appending(path: "joiner-live-\(name)-\(UUID().uuidString.prefix(6))")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.path
}

private func which(_ name: String) -> String? {
    for dir in ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin", "/usr/bin"] {
        let p = dir + "/" + name
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return nil
}

@Suite(.serialized, .enabled(if: liveEnabled)) struct LiveChatDriverTests {
    @Test func claudeApprovesStreamsInterruptsAndResumes() async throws {
        guard let claude = which("claude") else { return }
        let cwd = scratch("claude")
        let env = ProcessInfo.processInfo.environment
        let args = ClaudePipeDriver.launchArguments(model: "haiku", extraArgs: ["--permission-mode", "default", "--setting-sources", "project,local", "--strict-mcp-config"])
        let driver = ClaudePipeDriver(executable: claude, arguments: args, environment: env, currentDirectory: cwd)
        let log = EventLog(driver)
        try driver.start()
        try driver.sendUserMessage("Use the Write tool to create hello.txt containing the word hi, then reply with just: done")

        let req = await log.wait(timeout: 90) { e -> ChatControlRequest? in if case .permissionRequest(let r, _) = e { return r }; return nil }
        #expect(req != nil, "no permission request. events: \(log.summary)")
        guard let (request, idx) = req else { driver.stop(); return }
        #expect(request.toolName == "Write")
        let input = request.inputJSON
        try driver.replyPermission(requestID: request.requestID, allow: true, updatedInputJSON: input, message: nil)
        let done = await log.wait(from: idx, timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(done != nil, "turn did not finish after approval. events: \(log.summary)")
        #expect(FileManager.default.fileExists(atPath: cwd + "/hello.txt"))
        let sawText = log.all.contains { if case .textDelta = $0 { return true }; if case .turn(let t) = $0, t.kind == .agent { return true }; return false }
        #expect(sawText, "no text events: \(log.summary)")
        let convID = log.all.compactMap { e -> String? in if case .started(let t) = e { return t }; return nil }.first
        #expect(convID != nil)

        // Permission mode round trip, then compaction.
        try driver.setPermissionMode("plan")
        try driver.setPermissionMode("default")
        #expect(throws: ChatDriverError.self) { try driver.setPermissionMode("nonsense") }
        let beforeCompact = log.all.count
        try driver.compact()
        let compacted = await log.wait(from: beforeCompact, timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(compacted != nil, "compact did not finish. events: \(log.summary)")

        // Interrupt a long answer.
        let mark = log.all.count
        try driver.sendUserMessage("Write the numbers 1 to 300 as words, one per line, nothing else.")
        let first = await log.wait(from: mark, timeout: 60) { e -> Bool? in if case .textDelta = e { return true }; if case .turn(let t) = e, t.kind == .agent { _ = t; return true }; return nil }
        #expect(first != nil, "no streaming text. events: \(log.summary)")
        try driver.interrupt()
        let ended = await log.wait(from: mark, timeout: 30) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(ended != nil, "interrupt did not end the turn. events: \(log.summary)")
        await driver.stopAndWait(grace: 3)

        // Resume.
        guard let convID else { return }
        let args2 = ClaudePipeDriver.launchArguments(resumeID: convID, model: "haiku", extraArgs: ["--permission-mode", "default", "--setting-sources", "project,local", "--strict-mcp-config"])
        let again = ClaudePipeDriver(executable: claude, arguments: args2, environment: env, currentDirectory: cwd)
        let log2 = EventLog(again)
        try again.start()
        try again.sendUserMessage("What file did you create earlier? Answer with just the file name.")
        let end2 = await log2.wait(timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(end2 != nil, "resumed turn did not finish. events: \(log2.summary)")
        let text = log2.all.compactMap { e -> String? in if case .turn(let t) = e, t.kind == .agent { return t.text }; return nil }.joined()
        #expect(text.contains("hello"), "resume lost context: \(text)")
        await again.stopAndWait(grace: 3)
    }

    @Test func codexApprovesInterruptsAndSteers() async throws {
        guard let codex = which("codex") else { return }
        let cwd = scratch("codex")
        let env = ProcessInfo.processInfo.environment
        // gpt-6-luna is what `model/list` offers a ChatGPT-plan login (the user's default model is refused there).
        let args = Daemon.codexServerArguments(["--model", "gpt-6-luna"])
        let driver = CodexStdioDriver(executable: codex, arguments: args, environment: env, currentDirectory: cwd,
                                      approvalPolicy: "untrusted")
        let log = EventLog(driver)
        try driver.start()
        let started = await log.wait(timeout: 30) { e -> String? in if case .started(let t) = e { return t }; return nil }
        #expect(started != nil, "no thread started. events: \(log.summary)")
        try driver.sendUserMessage("Run the shell command: touch hello.txt . Then reply done.")
        let req = await log.wait(timeout: 90) { e -> ChatControlRequest? in if case .permissionRequest(let r, _) = e { return r }; return nil }
        #expect(req != nil, "no approval request. events: \(log.summary)")
        if let (r, idx) = req {
            try driver.replyPermission(requestID: r.requestID, allow: true, updatedInputJSON: nil, message: nil)
            let done = await log.wait(from: idx, timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
            #expect(done != nil, "turn did not finish. events: \(log.summary)")
            #expect(FileManager.default.fileExists(atPath: cwd + "/hello.txt"))
        }
        // Steer then interrupt.
        let mark = log.all.count
        try driver.sendUserMessage("Count from 1 to 200 in words, one per line.")
        let first = await log.wait(from: mark, timeout: 60) { e -> Bool? in if case .textDelta = e { return true }; return nil }
        #expect(first != nil, "no text deltas. events: \(log.summary)")
        try driver.steer("Actually stop at 20.")
        try await Task.sleep(for: .seconds(1))
        try driver.interrupt()
        let ended = await log.wait(from: mark, timeout: 30) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(ended != nil, "interrupt did not end the turn. events: \(log.summary)")
        await driver.stopAndWait(grace: 3)
    }
}

@Suite(.serialized, .enabled(if: liveEnabled)) struct LiveACPDriverTests {
    @Test func opencodeStreamsAndResumesBySessionID() async throws {
        guard let opencode = which("opencode") ?? NSHomeDirectory().appending("/.opencode/bin/opencode").nilIfMissing else { return }
        let cwd = scratch("acp")
        // The JoinerCode server reaches `opencode acp` through the config document, as the launcher sets it,
        // and nothing goes in ACP's `mcpServers` (`HarnessSessionLauncher.acpOptions`). A stand-in server notes
        // each start in a marker file, so the check below sees it started exactly once.
        let marker = cwd + "/mcp-starts.txt"
        let server = cwd + "/joiner-mcp.sh"
        try Data("#!/bin/sh\necho started >> '\(marker)'\nexit 1\n".utf8).write(to: URL(fileURLWithPath: server))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server)
        var env = ProcessInfo.processInfo.environment
        env["OPENCODE_CONFIG_CONTENT"] = #"{"mcp":{"joiner":{"type":"local","command":[""# + server + #""],"enabled":true}}}"#
        let driver = ACPDriver(executable: opencode, arguments: ["acp"], environment: env, cwd: cwd,
                               resumeSessionID: nil, options: ACPLaunchOptions())
        let log = EventLog(driver)
        try driver.start()
        let sid = await log.wait(timeout: 30) { e -> String? in if case .started(let t) = e { return t }; return nil }
        #expect(sid != nil, "no session. events: \(log.summary)")
        guard let (session, idx) = sid else { driver.stop(); return }
        try driver.sendUserMessage("Reply with exactly the word: pineapple")
        let done = await log.wait(from: idx, timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(done != nil, "turn did not finish. events: \(log.summary)")
        let streamed = log.all.contains { if case .textDelta = $0 { return true }; return false }
        #expect(streamed, "no text deltas: \(log.summary)")
        await driver.stopAndWait(grace: 3)

        // A new process reopens the same session; replayed history must not come back as new events.
        let again = ACPDriver(executable: opencode, arguments: ["acp"], environment: env, cwd: cwd, resumeSessionID: session)
        let log2 = EventLog(again)
        try again.start()
        let started = await log2.wait(timeout: 30) { e -> String? in if case .started(let t) = e { return t }; return nil }
        #expect(started?.0 == session, "resume gave a different session. events: \(log2.summary)")
        let replayed = log2.all.contains { if case .textDelta = $0 { return true }; return false }
        #expect(!replayed, "history was replayed into the new run: \(log2.summary)")
        try again.sendUserMessage("What single word did I ask you to reply with?")
        let end2 = await log2.wait(from: 0, timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(end2 != nil, "resumed turn did not finish. events: \(log2.summary)")
        await again.stopAndWait(grace: 3)
        // One start per process, never a second copy of the server from ACP's `mcpServers`.
        let starts = ((try? String(contentsOfFile: marker, encoding: .utf8)) ?? "").split(separator: "\n").count
        #expect(starts == 2, "the MCP server should start once per run, started \(starts) times")
    }

    /// The whole Antigravity path over `agy acp`: open a session on a cheap model in the `default` mode, ask
    /// for a file, allow the edit when agy asks, then reopen the session by id in a new process and ask
    /// about it. Skipped when agy is missing or not logged in. The model is `JOINER_LIVE_AGY_MODEL`, else
    /// `gemini-4-hydrogen-low` (confirm it is the cheapest listed before the first run).
    @Test func agyStreamsApprovesAndResumes() async throws {
        guard let agy = which("agy") else { return }
        let cwd = scratch("agy")
        let env = ProcessInfo.processInfo.environment
        let model = env["JOINER_LIVE_AGY_MODEL"] ?? "gemini-4-hydrogen-low"
        let args = ["acp", "--log-file", cwd + "/agy.log"]
        let driver = ACPDriver(executable: agy, arguments: args, environment: env, cwd: cwd,
                               resumeSessionID: nil, options: ACPLaunchOptions(model: model, mode: "default"))
        let log = EventLog(driver)
        try driver.start()
        let opened = await log.wait(timeout: 60) { e -> String? in
            if case .started(let t) = e { return t }
            if case .failed(.auth, _) = e { return "" }
            return nil
        }
        #expect(opened != nil, "no session. events: \(log.summary)")
        guard let (session, idx) = opened, !session.isEmpty else { await driver.stopAndWait(grace: 3); return }   // not logged in
        #expect(driver.capabilities.liveModel && driver.capabilities.resume)
        #expect(driver.permissionModes.contains("default"))

        try driver.sendUserMessage("Create a file named probe.txt containing OK")
        let first = await log.wait(from: idx, timeout: 120) { e -> ChatControlRequest? in
            if case .permissionRequest(let r, _) = e { return r }; return nil
        }
        #expect(first != nil, "no permission request. events: \(log.summary)")
        guard var (request, at) = first else { await driver.stopAndWait(grace: 3); return }
        // agy may ask again (a command after the edit); allow each until the turn ends.
        var finished = false
        for _ in 0..<5 {
            try driver.replyPermission(requestID: request.requestID, allow: true, updatedInputJSON: nil, message: nil)
            enum Next: Sendable { case done, ask(ChatControlRequest) }
            guard let (next, i) = await log.wait(from: at, timeout: 120, { e -> Next? in
                if case .turnCompleted = e { return .done }
                if case .permissionRequest(let r, _) = e { return .ask(r) }
                return nil
            }) else { break }
            at = i
            if case .ask(let r) = next { request = r; continue }
            finished = true
            break
        }
        #expect(finished, "turn did not finish after approval. events: \(log.summary)")
        let written = (try? String(contentsOfFile: cwd + "/probe.txt", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(written == "OK", "probe.txt holds \(written ?? "nothing")")
        let streamed = log.all.contains { if case .textDelta = $0 { return true }; return false }
        #expect(streamed, "no text deltas: \(log.summary)")
        let noModel = log.all.contains { if case .error(let m, _) = $0 { return m.contains("no model called") }; return false }
        #expect(!noModel, "agy does not list \(model)")
        await driver.stopAndWait(grace: 5)

        // A new process reopens the conversation by its id (session/close saved it).
        let again = ACPDriver(executable: agy, arguments: args, environment: env, cwd: cwd,
                              resumeSessionID: session, options: ACPLaunchOptions(model: model))
        let log2 = EventLog(again)
        try again.start()
        let reopened = await log2.wait(timeout: 60) { e -> String? in if case .started(let t) = e { return t }; return nil }
        #expect(reopened?.0 == session, "reopen gave a different session. events: \(log2.summary)")
        try again.sendUserMessage("Which file did you create earlier? Answer with just the file name.")
        let end2 = await log2.wait(timeout: 120) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(end2 != nil, "resumed turn did not finish. events: \(log2.summary)")
        let text = log2.all.compactMap { e -> String? in if case .textDelta(_, _, let d) = e { return d }; return nil }.joined()
        #expect(text.contains("probe"), "resume lost context: \(text)")
        await again.stopAndWait(grace: 5)
    }
}

private extension String {
    var nilIfMissing: String? { FileManager.default.isExecutableFile(atPath: self) ? self : nil }
}
