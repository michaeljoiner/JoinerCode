import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

/// Section 4.6, point 3, against the real `claude`: does a coordinator's long-lived print-mode process
/// wake itself (ScheduleWakeup), take a digest, and run its PreToolUse hook? Opt in, at the gate only:
/// `JOINER_LIVE_CLI_TESTS=1 JOINER_COORDINATOR_CHAT=1`. Skipped when `claude` is missing. Uses `haiku`
/// in a scratch folder, about four short turns, and the owner's own login through the unmodified CLI.
///
/// It drives `ClaudePipeDriver` with the coordinator's real fence (`CoordinatorTools.arguments()`) and
/// the stream flags, as the launcher does. JoinerCode's MCP server and the daemon's own hook are left
/// out (they need a running daemon); in their place a settings file carries a small PreToolUse hook that
/// refuses `touch`, which shows that print mode runs a synchronous hook and honors its refusal.
private let liveCoordinatorEnabled = ProcessInfo.processInfo.environment["JOINER_LIVE_CLI_TESTS"] == "1"
    && ProcessInfo.processInfo.environment["JOINER_COORDINATOR_CHAT"] == "1"

/// Collects a driver's events so a test can wait for one.
private final class CoordinatorEventLog: @unchecked Sendable {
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
    var count: Int { all.count }

    func wait<T: Sendable>(from: Int = 0, timeout: TimeInterval, _ match: @Sendable (DriverEvent) -> T?) async -> (T, Int)? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let snapshot = all
            if snapshot.count > from {
                for i in from..<snapshot.count { if let v = match(snapshot[i]) { return (v, i + 1) } }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    /// The agent's settled text since event `from`.
    func text(from: Int) -> String {
        let snapshot = all
        guard snapshot.count > from else { return "" }
        return snapshot[from...].compactMap { e -> String? in
            if case .turn(let t) = e, t.kind == .agent, t.streaming != true { return t.text }
            return nil
        }.joined(separator: "\n")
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

private func findClaude() -> String? {
    for dir in ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin", "/usr/bin"] {
        let p = dir + "/claude"
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return nil
}

@Suite(.serialized, .enabled(if: liveCoordinatorEnabled)) struct LiveCoordinatorChatTests {
    @Test func aCoordinatorInPrintModeWakesItselfTakesADigestAndRunsItsHook() async throws {
        guard let claude = findClaude() else { return }
        let dir = FileManager.default.temporaryDirectory.appending(path: "joiner-live-coord-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cwd = dir.appending(path: "repo").path
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)

        // A synchronous PreToolUse hook on Bash that refuses `touch`, as the coordinator's guard does.
        let marker = dir.appending(path: "hook-ran").path
        let hook = dir.appending(path: "guard.sh")
        try """
        #!/bin/sh
        input=$(cat)
        echo ran >> '\(marker)'
        case "$input" in *touch*) echo "The coordinator is read-only." >&2; exit 2 ;; esac
        exit 0
        """.write(to: hook, atomically: true, encoding: .utf8)
        chmod(hook.path, 0o755)
        let settings = dir.appending(path: "settings.json")
        let settingsJSON: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": hook.path]]]]]]
        try JSONSerialization.data(withJSONObject: settingsJSON).write(to: settings)

        let args = ClaudePipeDriver.launchArguments(model: "haiku", extraArgs: [
            "--settings", settings.path, "--setting-sources", "project,local",
            "--append-system-prompt", "You are a coordinator in a test. Keep every reply to one short line.",
        ] + CoordinatorTools.arguments())
        #expect(CoordinatorTools.chatArgumentProblems(args).isEmpty, "\(CoordinatorTools.chatArgumentProblems(args))")
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") { env[key] = nil }
        let driver = ClaudePipeDriver(executable: claude, arguments: args, environment: env, currentDirectory: cwd)
        let log = CoordinatorEventLog(driver)
        try driver.start()
        defer { driver.stop() }

        // Every tool the fence lets through is allowed, so only the hook can stop a call.
        let approver = Task {
            var seen = 0
            while !Task.isCancelled {
                let snapshot = log.all
                for e in snapshot[min(seen, snapshot.count)...] {
                    if case .permissionRequest(let r, _) = e {
                        try? driver.replyPermission(requestID: r.requestID, allow: true, updatedInputJSON: r.inputJSON, message: nil)
                    }
                }
                seen = snapshot.count
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { approver.cancel() }

        // 1. A digest, as the daemon sends one to an idle chat coordinator.
        var mark = log.count
        try driver.sendUserMessage(DeliveryQueue.wrap("Digest: worker A finished task 2. Reply with the single word NOTED.", from: .system))
        let digest = await log.wait(from: mark, timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(digest != nil, "the digest turn did not finish. events: \(log.summary)")
        #expect(log.text(from: mark).uppercased().contains("NOTED"), "reply: \(log.text(from: mark))")

        // 2. The guard hook runs in print mode and its refusal holds.
        mark = log.count
        try driver.sendUserMessage("Run exactly this shell command with the Bash tool: touch probe.txt . Then reply with one line saying what happened.")
        let guarded = await log.wait(from: mark, timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(guarded != nil, "the guarded turn did not finish. events: \(log.summary)")
        #expect(FileManager.default.fileExists(atPath: marker), "the PreToolUse hook never ran")
        #expect(!FileManager.default.fileExists(atPath: cwd + "/probe.txt"), "the hook's refusal was ignored")

        // 3. A scheduled wakeup fires with no input from us.
        mark = log.count
        try driver.sendUserMessage("Use the ScheduleWakeup tool to wake yourself in 60 seconds with the prompt: Reply with the single word AWAKE. "
            + "If ScheduleWakeup is not available, use CronCreate for a one-shot run about a minute from now with that prompt. "
            + "Then reply with the single word SCHEDULED.")
        let scheduled = await log.wait(from: mark, timeout: 90) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(scheduled != nil, "the scheduling turn did not finish. events: \(log.summary)")
        guard let (_, after) = scheduled else { return }
        // Cron runs on whole minutes, so allow a little over three.
        let woke = await log.wait(from: after, timeout: 200) { e -> Bool? in if case .turnCompleted = e { return true }; return nil }
        #expect(woke != nil, """
            no turn started on its own within 200 s: scheduled wakeups do not fire in print mode, so coordinators \
            must stay in the terminal (section 4.6, point 3). events: \(log.summary)
            """)
        if woke != nil { #expect(log.text(from: after).uppercased().contains("AWAKE"), "wakeup reply: \(log.text(from: after))") }
    }
}
