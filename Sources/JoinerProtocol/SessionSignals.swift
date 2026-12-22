import Foundation

// What the harness's own hooks say about a session, as clients get it: what a permission card is
// about, whether a sent message reached the agent, where turns start and end, and notifications the
// agent raised in its terminal. All additive: older clients skip the events and ignore the fields.

/// What a card raised by the harness's permission hook is about. Present only on those cards; their
/// answer goes back through the hook, not as keys typed into the terminal.
public struct AttentionRequest: Codable, Sendable, Hashable {
    /// The tool as the harness names it ("Bash", "Edit", "mcp__github__create_issue"). Nil for an MCP form.
    public var tool: String?
    /// A shell tool's command line.
    public var command: String?
    /// The file a file tool reads or changes.
    public var path: String?
    /// A preview of an edit: lines that start with "-" or "+", cut to `diffLineCap` lines.
    public var diff: String?
    /// A fetch's address and its host.
    public var url: String?
    public var domain: String?
    /// The subagent that asked. Nil for the main agent.
    public var agentID: String?
    public var agentType: String?
    /// The harness's id for the turn the request belongs to.
    public var promptID: String?
    /// A question whose options toggle; the option with id "done" submits.
    public var multiSelect: Bool?
    /// The MCP server asking for input (an elicitation).
    public var mcpServer: String?
    /// The agent's own short description of the call ("Boot the iPhone 17 Pro simulator"): the card's headline.
    /// Written by the agent, so clients always show the command or path under it.
    public var summary: String?
    /// What the agent said right before asking: why it wants this.
    public var reason: String?
    /// The exact rule "Always allow" saves ("Bash(xcrun simctl boot:*) in this project"). Nil when there is no
    /// such option, or the harness described it in a way the daemon can't put in words.
    public var alwaysRule: String?
    /// The call deletes or overwrites something that can't be brought back. Clients make Deny the main button.
    public var destructive: Bool?

    public static let diffLineCap = 60
    public static let diffCharacterCap = 4000

    public init(tool: String? = nil, command: String? = nil, path: String? = nil, diff: String? = nil,
                url: String? = nil, domain: String? = nil, agentID: String? = nil, agentType: String? = nil,
                promptID: String? = nil, multiSelect: Bool? = nil, mcpServer: String? = nil) {
        self.tool = tool; self.command = command; self.path = path; self.diff = diff
        self.url = url; self.domain = domain; self.agentID = agentID; self.agentType = agentType
        self.promptID = promptID; self.multiSelect = multiSelect; self.mcpServer = mcpServer
    }
}

/// Where a message sent to an agent stands.
public enum MessageDeliveryState: String, Codable, Sendable {
    /// Accepted by the daemon; the agent hasn't taken it yet.
    case sending
    /// The harness reported a prompt with this text.
    case delivered
    /// The agent sat idle and never reported it, or the session ended first.
    case notDelivered

    /// A state this build doesn't know decodes as `.sending`, never as a final one.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MessageDeliveryState(rawValue: raw) ?? .sending
    }
}

/// One message from the Mac or a phone to an agent, followed until the harness confirms it.
public struct MessageDelivery: Codable, Sendable, Hashable, Identifiable {
    /// Also in the `.message` reply payload as `deliveryID`.
    public var id: String
    public var sessionID: SessionID
    public var state: MessageDeliveryState
    /// The message as sent.
    public var text: String
    public var sentAt: Date
    public var updatedAt: Date
    /// The harness's id for the turn the message started (Claude `prompt_id`), once delivered.
    public var promptID: String?
    /// Why it wasn't delivered, in plain words.
    public var reason: String?

    public init(id: String = UUID().uuidString, sessionID: SessionID, state: MessageDeliveryState = .sending,
                text: String, sentAt: Date = .now, updatedAt: Date? = nil, promptID: String? = nil, reason: String? = nil) {
        self.id = id; self.sessionID = sessionID; self.state = state; self.text = text
        self.sentAt = sentAt; self.updatedAt = updatedAt ?? sentAt; self.promptID = promptID; self.reason = reason
    }
}

/// A turn of the main agent starting (the harness took a prompt) or ending (it stopped).
public struct TurnMarker: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case start, end }

    public var sessionID: SessionID
    public var kind: Kind
    public var at: Date
    public var promptID: String?
    /// An end that was a failure (an API error stopped the turn). Nil otherwise.
    public var failed: Bool?

    public init(sessionID: SessionID, kind: Kind, at: Date = .now, promptID: String? = nil, failed: Bool? = nil) {
        self.sessionID = sessionID; self.kind = kind; self.at = at; self.promptID = promptID; self.failed = failed
    }
}

/// A desktop notification the agent asked its terminal to show (OSC 9, OSC 777).
public struct AgentNotification: Codable, Sendable, Hashable {
    public var sessionID: SessionID
    public var title: String?
    public var body: String
    public var at: Date

    public static let textCap = 400

    public init(sessionID: SessionID, title: String? = nil, body: String, at: Date = .now) {
        self.sessionID = sessionID; self.title = title; self.body = body; self.at = at
    }
}
