import Foundation
import JoinerProtocol

/// What a status source (hook, SSE event, screen heuristic) tells the daemon about a session.
public struct HookOutcome: Sendable, Equatable {
    /// New session state, nil to leave it unchanged.
    public var newState: SessionState?
    /// Attention to raise (permission prompt, question, idle).
    public var attention: Attention?
    /// True when any open attention for the session is now stale (the agent moved on).
    public var resolvesAttention: Bool
    public var lastMessage: String?
    /// PreToolUse Bash command, so the daemon can classify it and gate heavy jobs.
    public var heavyCommand: String?
    /// Account usage windows found in the payload (Claude status line).
    public var usage: [UsageSnapshot]
    /// The harness's own id for the conversation (OpenCode `ses_…`), used to resume it later.
    public var conversationID: String?
    /// Subagent news from an event stream (OpenCode child sessions).
    public var subagents: [SubagentSignal] = []
    /// The main conversation's messages changed (OpenCode `message.*` events). Not part of `==`.
    public var transcriptChanged = false

    public init(newState: SessionState? = nil, attention: Attention? = nil, resolvesAttention: Bool = false,
                lastMessage: String? = nil, heavyCommand: String? = nil, usage: [UsageSnapshot] = [],
                conversationID: String? = nil, subagents: [SubagentSignal] = []) {
        self.subagents = subagents
        self.newState = newState; self.attention = attention; self.resolvesAttention = resolvesAttention
        self.lastMessage = lastMessage; self.heavyCommand = heavyCommand; self.usage = usage
        self.conversationID = conversationID
    }

    public static let none = HookOutcome()

    public var isEmpty: Bool { self == .none }

    // Attention ids are random, so compare ignoring them (tests and de-duplication).
    public static func == (a: HookOutcome, b: HookOutcome) -> Bool {
        a.newState == b.newState && a.resolvesAttention == b.resolvesAttention
            && a.lastMessage == b.lastMessage && a.heavyCommand == b.heavyCommand && a.usage == b.usage
            && a.conversationID == b.conversationID && a.subagents == b.subagents
            && a.attention?.kind == b.attention?.kind && a.attention?.title == b.attention?.title
            && a.attention?.options == b.attention?.options
    }
}

/// Maps a shell command to the heavy-job kind the admission controller cares about.
public enum HeavyCommandClassifier {
    /// A command word starts the text or follows a separator, a space or a path (`/usr/bin/xcodebuild`).
    private static let lead = #"(^|[\s;&|(/"'])"#
    // Compiled once; this runs on every gated PreToolUse.
    private static let archive = try? NSRegularExpression(pattern: #"\b(xcodebuild\b.*\sarchive|bundletool|exportArchive)\b"#)
    private static let rules: [(HeavyJobKind, NSRegularExpression?)] = ([
        (HeavyJobKind.xcodebuild, #"xcodebuild(\s|$)"#),
        (.gradle, #"(gradlew?|gradle)(\s|$)"#),
        (.ffmpeg, #"ffmpeg(\s|$)"#),
        (.swiftBuild, #"swift\s+(build|test)(\s|$)"#),
        (.mlInference, #"(whisper|mlx_[a-z_]+|ollama\s+run|comfy[a-z]*)(\s|$)"#),
    ] as [(HeavyJobKind, String)]).map { ($0.0, try? NSRegularExpression(pattern: lead + $0.1)) }

    public static func kind(of command: String) -> HeavyJobKind? {
        let range = NSRange(command.startIndex..., in: command)
        if archive?.firstMatch(in: command, range: range) != nil { return .archive }
        for (kind, re) in rules where re?.firstMatch(in: command, range: range) != nil { return kind }
        return nil
    }
}
