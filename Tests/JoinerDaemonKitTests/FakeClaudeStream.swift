import Testing
import Foundation
import Synchronization
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Claude Code's stream-json lines as captured on Dec 9, 2026 (Claude Code 2.1.341). The failure lines are
/// verbatim, trimmed of fields nothing reads, from `claude -p --input-format stream-json --output-format
/// stream-json --verbose --model haiku` run with an empty `CLAUDE_CONFIG_DIR` (no login, no model call).
/// A logged-in turn was not captured (it needs a model call on the owner's login): those lines follow the
/// same capture's `result` shape, and `LiveChatMetricsTests` checks them against the real CLI at the gate.
enum ClaudeCapture {
    static let initLine = #"{"type":"system","subtype":"init","cwd":"/tmp/w","session_id":"cid-1","tools":["Bash","Read"],"mcp_servers":[],"model":"claude-haiku-5-5","permissionMode":"default","apiKeySource":"none","claude_code_version":"2.1.341","uuid":"133abee4-2249-4ca9-9586-6f241872b2ad"}"#
    static let status = #"{"type":"system","subtype":"status","status":"requesting","session_id":"cid-1","uuid":"d3fdb4dd-d679-4a39-85e5-714df4604eba"}"#
    static let authAssistant = #"{"type":"assistant","message":{"id":"1c1771ac-bd4b-4209-8632-a9cba7d849f4","model":"<synthetic>","role":"assistant","stop_reason":"stop_sequence","type":"message","usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0},"content":[{"type":"text","text":"Not logged in · Please run /login"}]},"parent_tool_use_id":null,"session_id":"cid-1","error":"authentication_failed","is_api_error_message":true,"api_error":"no_credential"}"#
    static let authResult = #"{"duration_api_ms":0,"stop_reason":"stop_sequence","session_id":"cid-1","total_cost_usd":0,"usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":0},"modelUsage":{},"permission_denials":[],"terminal_reason":"api_error","is_error":true,"num_turns":1,"subtype":"success","api_error_status":null,"api_error":"no_credential","result":"Not logged in · Please run /login","type":"result","duration_ms":71}"#

    // A turn on haiku: one message, then the result with the process's cost and the model's window.
    static let messageStart = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_01","model":"claude-haiku-5-5","usage":{"input_tokens":12,"cache_creation_input_tokens":500,"cache_read_input_tokens":3000,"output_tokens":1}}},"parent_tool_use_id":null,"session_id":"cid-1"}"#
    static let blockStart = #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"parent_tool_use_id":null,"session_id":"cid-1"}"#
    static func delta(_ t: String) -> String {
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(t)"}},"parent_tool_use_id":null,"session_id":"cid-1"}"#
    }
    static let messageDelta = #"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"input_tokens":12,"cache_creation_input_tokens":500,"cache_read_input_tokens":3000,"output_tokens":9}},"parent_tool_use_id":null,"session_id":"cid-1"}"#
    static let messageStop = #"{"type":"stream_event","event":{"type":"message_stop"},"parent_tool_use_id":null,"session_id":"cid-1"}"#
    static let result = #"{"type":"result","subtype":"success","is_error":false,"duration_ms":900,"num_turns":1,"result":"OK","session_id":"cid-1","total_cost_usd":0.0125,"usage":{"input_tokens":12,"cache_creation_input_tokens":500,"cache_read_input_tokens":3000,"output_tokens":9},"modelUsage":{"claude-haiku-5-5":{"inputTokens":12,"outputTokens":9,"cacheReadInputTokens":3000,"cacheCreationInputTokens":500,"webSearchRequests":0,"costUSD":0.0125,"contextWindow":200000,"maxOutputTokens":64000}},"permission_denials":[],"terminal_reason":"completed","stop_reason":"end_turn"}"#
    static let interruptResult = #"{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"cid-1","total_cost_usd":0.0125}"#
    static let request = #"{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}"#

    static let turn = [messageStart, blockStart, delta("O"), delta("K"), messageDelta, messageStop, result]
}

/// A `/bin/sh` stand-in for `claude` in stream-json mode. It logs its arguments and every line it reads,
/// prints the captured lines, and behaves as the mode file says when a message arrives:
///   (empty)  answer: "finish" and JoinerCode's own notes end a turn, "ask" stops at a permission card,
///            "CRASHNOW" starts a turn and dies with a message on stderr;
///   auth     print the captured not-logged-in lines and exit 1, as Claude does without a login;
///   dead     at launch: a message on stderr and exit 1, before any output.
struct FakeClaudeStream {
    let log: String
    let modeFile: String

    init(directory: URL) {
        log = directory.appending(path: "claude-log").path
        modeFile = directory.appending(path: "claude-mode").path
    }

    func setMode(_ mode: String) { try? Data(mode.utf8).write(to: URL(fileURLWithPath: modeFile)) }

    var written: String { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" }

    var script: String {
        func echo(_ lines: [String]) -> String { lines.map { "echo '\($0)'" }.joined(separator: "; ") }
        return """
        LOG='\(log)'
        MODE='\(modeFile)'
        echo "ARGS $*" >> "$LOG"
        if [ "$(cat "$MODE" 2>/dev/null)" = "dead" ]; then echo 'error: unknown option --bogus-flag' >&2; exit 1; fi
        echo '\(ClaudeCapture.initLine)'
        while IFS= read -r line; do
          echo "$line" >> "$LOG"
          if [ "$(cat "$MODE" 2>/dev/null)" = "auth" ]; then
            \(echo([ClaudeCapture.status, ClaudeCapture.authAssistant, ClaudeCapture.authResult])); exit 1
          fi
          case "$line" in
            *CRASHNOW*) \(echo([ClaudeCapture.messageStart, ClaudeCapture.blockStart, ClaudeCapture.delta("Work")])); echo 'fatal: the API connection was lost' >&2; exit 3 ;;
            *'"subtype":"interrupt"'*) echo '\(ClaudeCapture.interruptResult)' ;;
            *control_response*) \(echo(ClaudeCapture.turn)) ;;
            *finish*|*JoinerCode*) \(echo(ClaudeCapture.turn)) ;;
            *ask*) \(echo([ClaudeCapture.messageStart, ClaudeCapture.blockStart, ClaudeCapture.delta("Hm"), ClaudeCapture.messageStop, ClaudeCapture.request])) ;;
          esac
        done
        """
    }

    /// Kills the fake processes (their command line carries the log path), as a crash would.
    func kill() {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", log]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        guard (try? pgrep.run()) != nil else { return }
        pgrep.waitUntilExit()
        let pids = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").compactMap { pid_t($0) }
        for pid in pids { Darwin.kill(pid, SIGKILL) }
    }
}

/// Chat sessions run the fake; the resume id goes on its command line as `--resume <id>` (logged as ARGS).
/// Terminal sessions run `sleep`.
struct FakeClaudeLauncher: OptionLaunching {
    let script: String
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        try launchSpec(session: session, project: project, account: account, initialPrompt: initialPrompt, options: LaunchOptions())
    }
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?,
                    options: LaunchOptions) throws -> LaunchSpec {
        if session.chatMode == true {
            let resume = options.resumeSessionID.map { ["--resume", $0] } ?? []
            return LaunchSpec(executable: "/bin/sh", arguments: ["-c", script, "claude"] + resume, cwd: project.rootPath,
                              chatDriver: .claudePipe)
        }
        return LaunchSpec(executable: "/bin/sh", arguments: ["-c", "sleep 30", "sh"], cwd: project.rootPath)
    }
}

/// A daemon with one project and one Claude account whose transcript for `cid-1` is on disk, so a
/// session that stopped can be resumed by id.
struct FakeClaudeRig {
    let d: Daemon
    let sock: String
    let fake: FakeClaudeStream
    let project: Project
    let account: Account
    let dir: URL

    /// `coordinatorChat`: the daemon lets coordinators run in chat (JOINER_COORDINATOR_CHAT=1).
    init(coordinatorChat: Bool = false, terminalFirst: Bool = false) throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "jcf\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fake = FakeClaudeStream(directory: dir)
        let sockURL = dir.appending(path: "s.sock")
        sock = sockURL.path
        var config = Daemon.Configuration(socketURL: sockURL, stateURL: dir.appending(path: "state.json"),
                                          loginPATH: "/usr/bin:/bin", stopGrace: 1)
        config.coordinatorChat = coordinatorChat
        config.terminalFirst = terminalFirst
        d = Daemon(launcher: FakeClaudeLauncher(script: fake.script), configuration: config)
        try d.start()
        let root = dir.appending(path: "repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        project = Project(name: "T", kind: .other, rootPath: root.path)
        account = Account(harnessID: "claude", label: "Seat 4", configDir: dir.appending(path: "claude-config").path)
        if let path = Daemon.claudeTranscriptPath(configDir: account.configDir, cwd: root.path, conversationID: "cid-1") {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data("{}\n".utf8).write(to: URL(fileURLWithPath: path))
        }
        let (p, a, d) = (project, account, d)
        d.queue.sync { d.projects[p.id] = p; d.accounts[a.id] = a }
    }

    func stop() {
        let ids = d.queue.sync { Array(d.chat.sessions.keys) }
        for id in ids { d.queue.sync { d.chatStop(id) } }
        fake.kill()
        d.stop()
    }

    func client() throws -> TestClient {
        let c = try TestClient(path: sock)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        return c
    }

    /// A chat session on the rig's account, started and holding its conversation id.
    func start(title: String = "chat", role: SessionRole? = nil) async -> SessionID? {
        let req = NewSessionRequest(projectID: project.id, harnessID: "claude", accountID: account.id, title: title, role: role)
        let result = await withCheckedContinuation { (cont: CheckedContinuation<Result<SessionID, Daemon.StartFailure>, Never>) in
            let p = d.queue.sync { d.projects[project.id] } ?? project
            d.startNewSession(req, p) { cont.resume(returning: $0) }
        }
        guard case .success(let id) = result else { Issue.record("start failed: \(result)"); return nil }
        return id
    }

    func session(_ id: SessionID) -> Session? { d.queue.sync { d.sessions[id] } }

    func failureCards() -> [Attention] { d.queue.sync { d.attention.values.filter { $0.failure != nil } } }

    func waitFor(_ timeout: TimeInterval = 8, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            usleep(30_000)
        }
        return cond()
    }

    func reply(_ c: TestClient, _ id: String, timeout: TimeInterval = 8) -> (ok: Bool, error: String?)? {
        var out: (Bool, String?)?
        _ = c.waitEvent(timeout: timeout) { e in
            if case .reply(let rid, let ok, let err, _) = e, rid == id { out = (ok, err); return true }
            return false
        }
        return out
    }

    func send(_ c: TestClient, _ id: SessionID, _ text: String) {
        c.send(.message(sessionID: id, text: text), id: "m-\(UUID().uuidString)")
    }

    func answer(_ c: TestClient, _ card: Attention, _ option: String) -> (ok: Bool, error: String?)? {
        let current = d.queue.sync { d.attention[card.id] } ?? card
        let rid = "a-\(UUID().uuidString)"
        c.send(.answer(attentionID: current.id, version: current.version, optionID: option, text: nil), id: rid)
        return reply(c, rid)
    }
}
