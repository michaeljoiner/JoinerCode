import Testing
import Foundation
import Synchronization
import JoinerProtocol
@testable import JoinerDaemonKit

/// Opt-in (`JOINER_LIVE_CLI_TESTS=1`, run at the gate): one short turn per CLI on its cheapest model, then
/// the numbers the header chip shows must have a source (section 4.4). Uses the owner's own logins through
/// the unmodified CLIs; reads no credentials file. Skipped when a CLI is missing.
private let liveEnabled = ProcessInfo.processInfo.environment["JOINER_LIVE_CLI_TESTS"] == "1"

private func which(_ name: String) -> String? {
    for dir in ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin", "/usr/bin"] {
        let p = dir + "/" + name
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return nil
}

private func scratch(_ name: String) -> String {
    let dir = FileManager.default.temporaryDirectory.appending(path: "joiner-live-metrics-\(name)-\(UUID().uuidString.prefix(6))")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.path
}

/// Runs one turn and returns every event up to its end (or the timeout).
private func oneTurn(_ driver: any ChatDriver, prompt: String, waitForThread: Bool, timeout: TimeInterval = 120) async throws -> [DriverEvent] {
    let seen = Mutex<[DriverEvent]>([])
    let stream = driver.events
    let task = Task { for await e in stream { seen.withLock { $0.append(e) } } }
    defer { task.cancel() }
    try driver.start()
    let deadline = Date().addingTimeInterval(timeout)
    if waitForThread {
        while Date() < deadline, !seen.withLock({ $0.contains { if case .started(let t) = $0 { return t != nil }; return false } }) {
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    try driver.sendUserMessage(prompt)
    while Date() < deadline, !seen.withLock({ $0.contains(.turnCompleted) || $0.contains { if case .exited = $0 { return true }; return false } }) {
        try await Task.sleep(for: .milliseconds(100))
    }
    // A `result` line or a late usage report can follow the turn's end by a moment.
    try await Task.sleep(for: .milliseconds(500))
    driver.stop()
    return seen.withLock { $0 }
}

private func merged(_ events: [DriverEvent]) -> ChatStreamUsage {
    events.reduce(ChatStreamUsage()) { u, e in if case .usage(let next) = e { return u.merged(with: next) }; return u }
}

@Suite(.serialized, .enabled(if: liveEnabled)) struct LiveChatMetricsTests {
    @Test func claudeHaikuTurnReportsWindowAndCost() async throws {
        guard let claude = which("claude") else { return }
        let args = ClaudePipeDriver.launchArguments(model: "haiku", extraArgs: ["--setting-sources", "project,local", "--strict-mcp-config"])
        let driver = ClaudePipeDriver(executable: claude, arguments: args, environment: ProcessInfo.processInfo.environment,
                                      currentDirectory: scratch("claude"))
        let events = try await oneTurn(driver, prompt: "Reply with just: OK", waitForThread: false)
        let u = merged(events)
        #expect(u.model != nil, "no model. events: \(events)")
        #expect(u.contextWindow != nil, "no context window. events: \(events)")
        #expect(u.costUSD != nil, "no cost. events: \(events)")
        var m = SessionMetrics()
        Daemon.applyChatUsage(u, to: &m, costBase: 0, subscription: nil, now: Date())
        #expect(m.contextTokens != nil && m.contextPercent != nil)
        // Whether this CLI reports the account's windows in print mode (section 4.4, question 7.3).
        let limits = events.compactMap { e -> [UsageSnapshot]? in if case .rateLimits(let w) = e { return w }; return nil }
        print("LiveChatMetricsTests: claude rate limit windows: \(limits)")
    }

    @Test func codexLunaTurnReportsItsWindow() async throws {
        guard let codex = which("codex") else { return }
        let driver = CodexStdioDriver(executable: codex, arguments: Daemon.codexServerArguments(["--model", "gpt-6-luna"]),
                                      environment: ProcessInfo.processInfo.environment, currentDirectory: scratch("codex"))
        let events = try await oneTurn(driver, prompt: "Reply with just: OK", waitForThread: true)
        let u = merged(events)
        #expect(u.hasTokens, "no usage. events: \(events)")
        #expect(u.contextWindow != nil, "no context window. events: \(events)")
        // Codex reports no cost; the header shows tokens and the window for it.
        var m = SessionMetrics()
        Daemon.applyChatUsage(u, to: &m, costBase: nil, subscription: nil, now: Date())
        #expect(m.contextTokens != nil && m.contextPercent != nil)
        let limits = events.compactMap { e -> [UsageSnapshot]? in if case .rateLimits(let w) = e { return w }; return nil }
        print("LiveChatMetricsTests: codex rate limit windows: \(limits)")
    }
}
