import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness

/// Launch-time pieces of the coordination layer for Claude sessions.
enum CoordinatorLaunch {
    /// Extra Claude flags for a coordinator. (The system prompt is appended by the launcher.)
    ///
    /// The coordinator's guard lives in the synchronous PreToolUse hook, which only sees Bash, the
    /// Xcode build tools and the edit tools. Anything else that can run or write would go around it, so:
    /// - `--strict-mcp-config`: only the servers in JoinerCode's `--mcp-config` file load (joiner, and
    ///   Xcode's when present); user, project and plugin MCP servers are ignored.
    /// - `--tools`: the built-in tools are an allowlist (`allowedBuiltinTools`); MCP tools are not affected.
    /// - `--disallowedTools`: the edit tools, the subagent tool and every Xcode MCP tool, kept as a
    ///   second fence in case a built-in is renamed or `--tools` is ignored.
    static func coordinatorArguments(for session: Session) -> [String] {
        guard session.isCoordinator else { return [] }
        return ["--strict-mcp-config",
                "--tools", allowedBuiltinTools.joined(separator: ","),
                "--disallowedTools", deniedTools.joined(separator: ",")]
    }

    /// The only built-in tools a coordinator gets. Bash is gated by the sync hook (the coordination
    /// guard). The rest read files, keep Claude's own to-do list, ask the user, load deferred MCP tools
    /// or schedule a prompt (CronCreate and ScheduleWakeup queue a message to itself, not a command).
    /// Left out on purpose: Agent/Task (a subagent), Skill (a skill can run shell lines when loaded),
    /// Monitor, PowerShell, TaskOutput/TaskStop, NotebookEdit, Edit/Write/MultiEdit, EnterWorktree,
    /// WebFetch, WebSearch and anything Claude adds later.
    static let allowedBuiltinTools = [
        "Bash", "Read", "Grep", "Glob",
        "ToolSearch", "TodoWrite", "TaskCreate", "TaskGet", "TaskList", "TaskUpdate", "AskUserQuestion",
        "CronCreate", "CronDelete", "CronList", "ScheduleWakeup",
    ]

    static let deniedTools = ["Edit", "Write", "NotebookEdit", "Agent", "Task", "mcp__" + XcodeMCP.serverName]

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
