import Foundation
import JoinerProtocol
import JoinerProcess

/// Side questions: a forked copy of a Claude session answers a one-off question while the real
/// agent keeps working. It is a model call, not local compute, so it does not take the build turn.
extension Daemon {
    func handleSideQuestion(_ c: Connection, _ rid: String, sessionID sid: SessionID, text: String) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        guard s.harnessID == "claude" else {
            reply(c, rid, false, "Side questions work with Claude sessions for now."); return
        }
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { reply(c, rid, false, "empty question"); return }
        guard let claudeID = status.conversationIDs[sid] else {
            reply(c, rid, false, "JoinerCode has not seen this session's Claude id yet. Send the agent a message first."); return
        }
        let configDir = s.accountID.flatMap { accounts[$0]?.configDir }
        let cwd = s.cwd
        // Each one is a full claude process: two at a time, and only when the governor lets an agent start.
        guard Self.sideQuestionSlots.take() else {
            reply(c, rid, false, "Two side questions are already running. Ask again when one has answered."); return
        }
        let governor = self.governor
        Task { [self] in
            let result: Result<String, SideQuestionError>
            let verdict = await governor.admitAgentStart()
            if verdict.level == .hold {
                result = .failure(SideQuestionError(message: "Held by resource governor: " + verdict.reasons.joined(separator: "; ")))
            } else {
                result = await Self.runSideQuestion(claudeID: claudeID, question: question, cwd: cwd, configDir: configDir)
            }
            Self.sideQuestionSlots.release()
            queue.async {
                switch result {
                case .success(let answer):
                    let json = (try? JSONSerialization.data(withJSONObject: ["answer": answer]))
                        .map { String(decoding: $0, as: UTF8.self) }
                    self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json)
                case .failure(let e):
                    self.reply(c, rid, false, e.message)
                }
            }
        }
    }

    struct SideQuestionError: Error { var message: String }

    static let sideQuestionSlots = SideQuestionSlots(limit: 2)
    static let sideQuestionTimeout = 120

    /// Read-only for real: only the built-in read tools exist (`--tools`), no MCP server is loaded
    /// (`--strict-mcp-config` with no config), and the fork is never written to disk.
    static func sideQuestionArguments(claudeID: String, question: String) -> [String] {
        ["-p", "--resume", claudeID, "--fork-session", "--no-session-persistence",
         "--tools", "Read,Grep,Glob", "--strict-mcp-config", "--output-format", "json",
         "--disallowedTools", "Edit", "Write", "NotebookEdit", "Bash", "--", question]
    }

    /// Pulls the `result` field from `claude -p --output-format json` output.
    static func parseSideAnswer(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let r = obj["result"] as? String else { return nil }
        return r
    }

    private static func runSideQuestion(claudeID: String, question: String, cwd: String,
                                        configDir: String?) async -> Result<String, SideQuestionError> {
        // A miss re-resolves the login PATH (blocking), so it runs on a GCD thread, not the task pool.
        let exe = await withCheckedContinuation { (k: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { k.resume(returning: LoginEnvironment.locate("claude")) }
        }
        guard let exe else { return .failure(SideQuestionError(message: "Could not find claude on the login PATH.")) }
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") { env[key] = nil }
        env["PATH"] = LoginEnvironment.cachedPATH
        if let configDir, !configDir.isEmpty { env["CLAUDE_CONFIG_DIR"] = configDir }
        // Its own process group: the timeout kills claude and everything it started.
        let r = await ChildProcess.run(ChildProcessSpec(
            executable: exe, arguments: sideQuestionArguments(claudeID: claudeID, question: question),
            environment: env, currentDirectory: FileManager.default.fileExists(atPath: cwd) ? cwd : nil,
            timeout: .seconds(sideQuestionTimeout), outputLimit: 2 << 20))
        if let e = r.launchError { return .failure(SideQuestionError(message: e)) }
        if r.timedOut { return .failure(SideQuestionError(message: "The side question timed out after \(sideQuestionTimeout) seconds.")) }
        if let answer = parseSideAnswer(r.stdout) { return .success(answer) }
        let stderr = r.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        let msg = stderr.isEmpty ? "claude returned no answer." : String(stderr.suffix(200))
        return .failure(SideQuestionError(message: msg))
    }
}

/// A fixed number of side question slots. Taking one never waits: a full house is refused.
final class SideQuestionSlots: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var used = 0

    init(limit: Int) { self.limit = limit }

    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard used < limit else { return false }
        used += 1
        return true
    }

    func release() {
        lock.lock(); used = max(0, used - 1); lock.unlock()
    }
}
