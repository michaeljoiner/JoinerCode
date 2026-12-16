import Foundation
@testable import JoinerDaemonKit

/// A stand-in ACP agent: a `/bin/sh` script in a temporary folder that reads JSON-RPC lines on stdin,
/// matches the method with `case`, and prints canned answers shaped like agy 1.5.27's (captured
/// 2026-12-09 with `initialize` and `session/new` only). Every line it receives is appended to `log`
/// with `\/` unescaped, so a test can read what the driver sent.
struct FakeACPAgent {
    struct Scenario {
        /// A prompt first asks permission (request id 900) and finishes once it is answered.
        var permission = false
        /// `session/new` answers `-32000 Authentication required`.
        var authRequired = false
        /// `initialize` is never answered.
        var silentInitialize = false
        /// Right after `session/new` the agent asks the client to read a file (request id 901).
        var fileRequest = false
        /// Extra message chunks per prompt, to keep the reader busy.
        var flood = 0
    }

    let dir: URL
    let script: String
    let logPath: String

    init(_ scenario: Scenario = Scenario()) throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "fake-acp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        script = dir.appending(path: "agent.sh").path
        logPath = dir.appending(path: "received.log").path
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let text = Self.template
            .replacingOccurrences(of: "__LOG__", with: logPath)
            .replacingOccurrences(of: "__PERM__", with: scenario.permission ? "1" : "0")
            .replacingOccurrences(of: "__AUTH__", with: scenario.authRequired ? "1" : "0")
            .replacingOccurrences(of: "__SILENT__", with: scenario.silentInitialize ? "1" : "0")
            .replacingOccurrences(of: "__FSREQ__", with: scenario.fileRequest ? "1" : "0")
            .replacingOccurrences(of: "__FLOOD__", with: String(scenario.flood))
        try Data(text.utf8).write(to: URL(fileURLWithPath: script))
    }

    /// The environment the script needs (`sed`), plus `extra`.
    static func environment(_ extra: [String: String] = [:]) -> [String: String] {
        ["PATH": "/usr/bin:/bin"].merging(extra) { _, new in new }
    }

    /// A driver running this agent.
    func driver(options: ACPLaunchOptions = ACPLaunchOptions(), environment: [String: String] = FakeACPAgent.environment(),
                resumeSessionID: String? = nil, deadlines: ACPReplyDeadlines = .standard) -> ACPDriver {
        ACPDriver(executable: "/bin/sh", arguments: [script], environment: environment, cwd: dir.path,
                  resumeSessionID: resumeSessionID, options: options, deadlines: deadlines)
    }

    /// Lines received so far.
    var received: [String] {
        ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Lines received for `method`.
    func sent(_ method: String) -> [String] { received.filter { $0.contains("\"method\":\"\(method)\"") } }

    /// Waits until a received line satisfies `match`.
    func waitForLine(timeout: TimeInterval = 5, _ match: (String) -> Bool) async -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let l = received.first(where: match) { return l }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }

    private static let template = #"""
    #!/bin/sh
    LOG="__LOG__"
    PERM=__PERM__
    AUTH=__AUTH__
    SILENT=__SILENT__
    FSREQ=__FSREQ__
    FLOOD=__FLOOD__
    pending_prompt=""
    say() { printf '%s\n' "$1"; }
    update() { say '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fake-1","update":'"$1"'}}'; }
    emit_turn() {
      pid=$1; st=${2:-completed}
      i=0
      while [ "$i" -lt "$FLOOD" ]; do update '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"x"}}'; i=$((i+1)); done
      update '{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Thinking"}}'
      update '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello"}}'
      update '{"sessionUpdate":"tool_call","toolCallId":"call-1","title":"Edit a.txt","kind":"edit","status":"pending","locations":[{"path":"/tmp/fake/a.txt"}]}'
      update '{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"in_progress","content":[{"type":"diff","path":"/tmp/fake/a.txt","oldText":"one\ntwo\n","newText":"one\nthree\n"}]}'
      update '{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"'"$st"'"}'
      update '{"sessionUpdate":"usage_update","used":1200,"size":1048576}'
      say '{"jsonrpc":"2.0","id":'"$pid"',"result":{"stopReason":"end_turn","usage":{"inputTokens":40,"outputTokens":5,"cachedReadTokens":0}}}'
    }
    while IFS= read -r raw; do
      line=$(printf '%s' "$raw" | sed 's#\\/#/#g')
      printf '%s\n' "$line" >> "$LOG"
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"method":"initialize"'*)
          [ "$SILENT" = 1 ] && continue
          say '{"jsonrpc":"2.0","id":'"$id"',"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"audio":true,"embeddedContext":true},"sessionCapabilities":{"resume":{},"close":{},"load":{},"list":{}},"mcpCapabilities":{"http":true}},"agentInfo":{"name":"Fake ACP","version":"0"},"authMethods":[{"id":"oauth-personal","name":"Log in with Google"}]}}' ;;
        *'"method":"session/new"'*)
          if [ "$AUTH" = 1 ]; then say '{"jsonrpc":"2.0","error":{"code":-32000,"message":"Authentication required"},"id":'"$id"'}'; continue; fi
          say '{"jsonrpc":"2.0","id":'"$id"',"result":{"sessionId":"fake-1","models":{"availableModels":[{"modelId":"gemini-4-neon-high","name":"Neon High"},{"modelId":"gemini-4-neon-medium","name":"Neon Medium"},{"modelId":"gemini-4-hydrogen-low","name":"Hydrogen Low"},{"modelId":"claude-sonnet-5-5-low","name":"Sonnet Low"}],"currentModelId":"gemini-4-neon-high"},"modes":{"currentModeId":"default","availableModes":[{"id":"default","name":"Default"},{"id":"accept-edits","name":"Accept edits"},{"id":"auto","name":"Auto"},{"id":"plan","name":"Plan"}]},"configOptions":[{"id":"model","type":"select","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon"},{"value":"gemini-4-hydrogen"}]},{"id":"thought_level","type":"select","currentValue":"high","options":[{"value":"low"},{"value":"medium"},{"value":"high"},{"value":"xhigh"}]}]}}'
          update '{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"goal"},{"name":"compact"},{"name":"plan"}]}'
          update '{"sessionUpdate":"usage_update","used":0,"size":1048576}'
          [ "$FSREQ" = 1 ] && say '{"jsonrpc":"2.0","id":901,"method":"fs/read_text_file","params":{"sessionId":"fake-1","path":"/etc/hosts"}}'
          ;;
        *'"method":"session/resume"'*|*'"method":"session/load"'*)
          say '{"jsonrpc":"2.0","id":'"$id"',"result":{}}' ;;
        *'"method":"session/prompt"'*)
          if [ "$PERM" = 1 ]; then
            pending_prompt=$id
            say '{"jsonrpc":"2.0","id":900,"method":"session/request_permission","params":{"sessionId":"fake-1","toolCall":{"toolCallId":"call-1","title":"Write probe.txt","kind":"edit"},"options":[{"optionId":"allow-once","name":"Allow","kind":"allow_once"},{"optionId":"allow-always","name":"Always allow","kind":"allow_always"},{"optionId":"reject-once","name":"Reject","kind":"reject_once"}]}}'
            continue
          fi
          emit_turn "$id" ;;
        *'"method":"session/cancel"'*) ;;
        *'"method":"session/'*)
          [ -n "$id" ] && say '{"jsonrpc":"2.0","id":'"$id"',"result":{}}' ;;
        *'"method":'*) ;;
        *)
          if [ -n "$pending_prompt" ] && [ "$id" = 900 ]; then
            case "$line" in *'"reject-once"'*|*'"cancelled"'*) st=failed ;; *) st=completed ;; esac
            emit_turn "$pending_prompt" "$st"
            pending_prompt=""
          fi ;;
      esac
    done
    """#
}
