import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness

/// Launch-time pieces of the coordination layer for Claude sessions.
enum CoordinatorLaunch {
    /// Extra Claude flags for a coordinator, in the terminal and in chat. (The system prompt is appended
    /// by the launcher.) The fence itself, and why each flag is there, is `CoordinatorTools` in
    /// JoinerDaemonKit, where the daemon's tests check it against the chat stream flags (section 4.6).
    /// In chat the launcher adds `ClaudePipeDriver.streamArguments` after these, so the `--tools` and
    /// `--disallowedTools` lists end at `-p`.
    static func coordinatorArguments(for session: Session) -> [String] {
        guard session.isCoordinator else { return [] }
        return CoordinatorTools.arguments(xcodeServer: XcodeMCP.serverName)
    }

    /// The only built-in tools a coordinator gets (`CoordinatorTools.allowedBuiltinTools`).
    static let allowedBuiltinTools = CoordinatorTools.allowedBuiltinTools

    static let deniedTools = CoordinatorTools.deniedTools(xcodeServer: XcodeMCP.serverName)

    static let editTools = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    /// The flag `joiner hook` reads to fail closed when the daemon doesn't answer.
    static let coordinatorHookFlag = "--coordinator"

    /// Rewrites the generated Claude settings so Edit, Write, MultiEdit and NotebookEdit run the
    /// PreToolUse hook synchronously (the daemon can deny an edit to a claimed path), next to Bash and
    /// the other gated tools. The two entries are told apart by their `async` flag, not their matcher text.
    /// For a coordinator the synchronous hook's command also gets `--coordinator`, so `joiner hook`
    /// blocks the call when the daemon is down or silent instead of letting it through. It is put on
    /// the command line rather than only in the environment so it holds whatever Claude passes to hooks.
    static func patchClaimHook(settingsPath: String, coordinator: Bool = false) {
        let url = URL(fileURLWithPath: settingsPath)
        guard let data = try? Data(contentsOf: url),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var hooks = root["hooks"] as? [String: Any],
              var pre = hooks["PreToolUse"] as? [[String: Any]] else { return }
        let m = HarnessRegistry.preToolUseMatchers(gated: HarnessRegistry.gatedToolNames + editTools)
        for i in pre.indices {
            let async = ((pre[i]["hooks"] as? [[String: Any]])?.first?["async"] as? Bool) == true
            pre[i]["matcher"] = async ? m.async : m.sync
            if coordinator, !async, var handlers = pre[i]["hooks"] as? [[String: Any]] {
                for j in handlers.indices {
                    guard let cmd = handlers[j]["command"] as? String, !cmd.hasSuffix(" " + coordinatorHookFlag) else { continue }
                    handlers[j]["command"] = cmd + " " + coordinatorHookFlag
                }
                pre[i]["hooks"] = handlers
            }
        }
        hooks["PreToolUse"] = pre
        root["hooks"] = hooks
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return }
        try? out.write(to: url, options: .atomic)
    }
}
