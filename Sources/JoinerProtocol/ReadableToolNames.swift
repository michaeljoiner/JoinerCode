import Foundation

/// Tool names as the Reader knows them. Claude Code's names are the reference (`Bash`, `Edit`, `Read`,
/// `TodoWrite`); other harnesses name the same tools in their own way (OpenCode `bash`, `todowrite`;
/// Codex `exec_command`, `apply_patch`, `update_plan`). Parsers map names once with `canonical`, and
/// readers group with `kind`, which also accepts the raw names older daemons send.
public enum ReadableToolName {
    /// Thinking arrives as a tool turn with this name.
    public static let thinking = "Thinking"
    public static let question = "AskUserQuestion"
    public static let planProposal = "ExitPlanMode"
    public static let plan = "TodoWrite"

    /// Claude Code's name for a tool another harness names differently; unknown names come back as they are.
    public static func canonical(_ name: String) -> String {
        switch name {
        case "bash", "shell", "shell_command", "exec_command", "container.exec", "local_shell": "Bash"
        case "read", "view_image": "Read"
        case "write": "Write"
        case "edit", "patch", "apply_patch": "Edit"
        case "multiedit": "MultiEdit"
        case "grep": "Grep"
        case "glob", "list", "codesearch": "Glob"
        case "webfetch": "WebFetch"
        case "websearch", "web_search": "WebSearch"
        case "task": "Task"
        case "todowrite", "todoread", "update_plan": plan
        default: name
        }
    }

    public enum Kind: Sendable, Hashable {
        case edit, command, read, search, web, agent, plan, thinking, question, planProposal, mcp, other
    }

    public static func kind(_ name: String?) -> Kind {
        guard let name else { return .other }
        switch canonical(name) {
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return .edit
        case "Bash": return .command
        case "Read": return .read
        case "Grep", "Glob": return .search
        case "WebFetch", "WebSearch": return .web
        case "Task", "Agent": return .agent
        case plan: return .plan
        case thinking: return .thinking
        case question: return .question
        case planProposal: return .planProposal
        case let n where n.hasPrefix("mcp__"): return .mcp
        default: return .other
        }
    }

    /// "mcp__joiner__ui_tap" as "joiner"; nil for a tool that isn't an MCP server's.
    public static func mcpServer(_ name: String?) -> String? {
        guard let name, name.hasPrefix("mcp__") else { return nil }
        let rest = name.dropFirst(5)
        let server = rest.range(of: "__").map { rest[..<$0.lowerBound] } ?? rest
        return server.isEmpty ? nil : String(server)
    }
}

/// A question the agent asked with `AskUserQuestion`: the choices it offered and, once answered,
/// what the owner picked (option labels, or their own words).
public struct ReadableQuestion: Codable, Sendable, Hashable {
    public struct Option: Codable, Sendable, Hashable {
        public var label: String
        public var description: String?
        public init(label: String, description: String? = nil) { self.label = label; self.description = description }
    }

    public var question: String
    /// A short tag the agent gave the question ("Free disk").
    public var header: String?
    public var options: [Option]
    public var multiSelect: Bool?
    public var answer: String?

    public init(question: String, header: String? = nil, options: [Option] = [], multiSelect: Bool? = nil, answer: String? = nil) {
        self.question = question; self.header = header; self.options = options; self.multiSelect = multiSelect; self.answer = answer
    }

    /// Whether an option was among the answers (a multiple choice answer lists labels with ", ").
    public func picked(_ option: Option) -> Bool {
        guard let answer else { return false }
        if answer == option.label { return true }
        return multiSelect == true && answer.components(separatedBy: ", ").contains(option.label)
    }
}
