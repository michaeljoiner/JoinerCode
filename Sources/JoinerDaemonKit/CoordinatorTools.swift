import Foundation

/// The tool fence a Claude coordinator launches with, in the terminal and in chat. The launcher
/// (`CoordinatorLaunch` in JoinerIntegration) adds `arguments` to a coordinator's Claude command line;
/// it lives here so the daemon's tests can check it against `ClaudePipeDriver.streamArguments`.
///
/// The coordinator's guard lives in the synchronous PreToolUse hook, which only sees Bash, the Xcode
/// build tools and the edit tools. Anything else that can run or write would go around it, so:
/// - `--strict-mcp-config`: only the servers in JoinerCode's `--mcp-config` file load (joiner, and
///   Xcode's when present); user, project and plugin MCP servers are ignored.
/// - `--tools`: the built-in tools are an allowlist (`allowedBuiltinTools`); MCP tools are not affected.
/// - `--disallowedTools`: the edit tools, the subagent tool and every Xcode MCP tool, kept as a
///   second fence in case a built-in is renamed or `--tools` is ignored.
///
/// In chat (section 4.6) the same flags go before the stream flags, which start with `-p`. `--tools` and
/// `--disallowedTools` take a list, so what follows each list must be another flag; `-p` is one.
public enum CoordinatorTools {
    /// The only built-in tools a coordinator gets. Bash is gated by the sync hook (the coordination
    /// guard). The rest read files, keep Claude's own to-do list, ask the user, load deferred MCP tools
    /// or schedule a prompt (CronCreate and ScheduleWakeup queue a message to itself, not a command).
    /// Left out on purpose: Agent/Task (a subagent), Skill (a skill can run shell lines when loaded),
    /// Monitor, PowerShell, TaskOutput/TaskStop, NotebookEdit, Edit/Write/MultiEdit, EnterWorktree,
    /// WebFetch, WebSearch and anything Claude adds later.
    public static let allowedBuiltinTools = [
        "Bash", "Read", "Grep", "Glob",
        "ToolSearch", "TodoWrite", "TaskCreate", "TaskGet", "TaskList", "TaskUpdate", "AskUserQuestion",
        "CronCreate", "CronDelete", "CronList", "ScheduleWakeup",
    ]

    /// What a coordinator in chat must still have: questions to the owner, and the scheduled wakeups.
    public static let chatEssentials = ["AskUserQuestion", "CronCreate", "CronDelete", "CronList", "ScheduleWakeup"]

    /// Denied outright; `xcodeServer` is the name Xcode's MCP server is registered under.
    public static func deniedTools(xcodeServer: String = "xcode") -> [String] {
        ["Edit", "Write", "NotebookEdit", "Agent", "Task", "mcp__" + xcodeServer]
    }

    /// The flags a coordinator's Claude launch adds.
    public static func arguments(xcodeServer: String = "xcode") -> [String] {
        ["--strict-mcp-config",
         "--tools", allowedBuiltinTools.joined(separator: ","),
         "--disallowedTools", deniedTools(xcodeServer: xcodeServer).joined(separator: ",")]
    }

    /// Flags that take a list: everything up to the next flag is read as part of the list.
    static let listFlags: Set<String> = ["--tools", "--disallowedTools", "--allowedTools", "--mcp-config", "--add-dir"]

    /// What is wrong with a coordinator's chat command line, empty when nothing is: a list flag whose
    /// list runs into a word that isn't a flag (it would swallow it), a flag given twice, a missing stream
    /// flag, or a tool the coordinator needs in chat that `--tools` leaves out or `--disallowedTools` takes away.
    public static func chatArgumentProblems(_ args: [String]) -> [String] {
        var problems: [String] = []
        var seen: Set<String> = []
        for (i, a) in args.enumerated() where a.hasPrefix("-") {
            if !seen.insert(a).inserted, a != "--mcp-config", a != "--add-dir", a != "--plugin-dir" {
                problems.append("\(a) is given twice")
            }
            if listFlags.contains(a), i + 2 < args.count, !args[i + 2].hasPrefix("-") {
                problems.append("\(a) would read \(args[i + 2]) as part of its list")
            }
        }
        for flag in ClaudePipeDriver.streamArguments where flag.hasPrefix("-") && !args.contains(flag) {
            problems.append("\(flag) is missing")
        }
        func list(_ flag: String) -> [String] {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return [] }
            return args[i + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let allowed = list("--tools"), denied = list("--disallowedTools")
        for t in chatEssentials {
            if !allowed.isEmpty, !allowed.contains(t) { problems.append("--tools leaves out \(t)") }
            if denied.contains(t) { problems.append("--disallowedTools takes away \(t)") }
        }
        return problems
    }
}
