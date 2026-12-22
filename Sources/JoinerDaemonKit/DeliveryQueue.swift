import Foundation
import JoinerProtocol

/// Who a delivered message comes from.
public enum DeliverySource: Sendable, Equatable {
    case user
    case peer(SessionID, title: String)
    case system

    var senderKey: String {
        switch self {
        case .user: return "user"
        case .peer(let id, _): return "peer:" + id
        case .system: return "system"
        }
    }
}

public enum DeliveryOutcome: Sendable, Equatable {
    /// Written into the agent's terminal now.
    case typed
    /// Held until the agent's next hook (returned as additionalContext) or until it goes idle.
    case queued
    /// Sent through the harness's own API (OpenCode prompt_async).
    case sentViaAPI
    case rateLimited
    case duplicate
    case failed(String)
    /// The target's account is at its usage limit: kept and delivered once the limit resets (the
    /// reset time when known, else the next try).
    case heldForLimit(Date?)

    public var isSuccess: Bool {
        switch self {
        case .typed, .queued, .sentViaAPI, .heldForLimit: return true
        case .rateLimited, .duplicate, .failed: return false
        }
    }

    public var message: String? {
        switch self {
        case .rateLimited: return "Too many messages from this sender (limit 10 per minute)."
        case .duplicate: return "Identical message already sent in the last 30 seconds."
        case .failed(let m): return m
        case .heldForLimit(let until):
            return "Held: the agent's account is at its usage limit. It gets the message "
                + (until.map { "when the limit resets, around \($0.formatted(date: .omitted, time: .shortened))." } ?? "once the limit lifts.")
        default: return nil
        }
    }
}

/// Pure rules for message delivery: wrapping, rate limits, duplicate suppression and the queue
/// that feeds `additionalContext`. One value per target session.
public struct DeliveryQueue: Sendable {
    public static let maxPerMinute = 10
    public static let duplicateWindow: TimeInterval = 30
    public static let contextCap = 2000
    public static let maxQueued = 20

    public struct Item: Sendable, Equatable {
        public var text: String
        public var source: DeliverySource
        public var at: Date
    }

    public private(set) var items: [Item] = []
    private var sent: [String: [Date]] = [:]
    private var recent: [String: Date] = [:]

    public init() {}

    /// Messages the last daemon hadn't handed over yet.
    mutating func restore(_ items: [Item]) { self.items = Array(items.suffix(Self.maxQueued)) }

    public var isEmpty: Bool { items.isEmpty }

    /// Text exactly as the agent should see it.
    public static func wrap(_ text: String, from source: DeliverySource) -> String {
        let clean = sanitize(text)
        switch source {
        case .user: return clean
        case .peer(_, let title): return "Message from \(title) (another agent, not the user): \(clean)"
        case .system: return "Message from JoinerCode: \(clean)"
        }
    }

    /// Drops control characters (keeps newline and tab) so pasted text can never carry an escape
    /// sequence, including the bracketed paste end marker.
    public static func sanitize(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value))
        })).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Applies the per-sender limits. The user is exempt: they are typing on purpose.
    public mutating func admit(_ wrapped: String, from source: DeliverySource, now: Date) -> DeliveryOutcome? {
        guard source != .user else { return nil }
        let key = source.senderKey
        let times = (sent[key] ?? []).filter { now.timeIntervalSince($0) < 60 }
        recent = recent.filter { now.timeIntervalSince($0.value) < Self.duplicateWindow }
        let dupKey = key + "\u{0}" + wrapped
        if recent[dupKey] != nil { sent[key] = times; return .duplicate }
        if times.count >= Self.maxPerMinute { sent[key] = times; return .rateLimited }
        sent[key] = times + [now]
        recent[dupKey] = now
        return nil
    }

    /// Queues `wrapped`. Returns false when the queue is full.
    public mutating func enqueue(_ wrapped: String, from source: DeliverySource, now: Date) -> Bool {
        guard items.count < Self.maxQueued else { return false }
        items.append(Item(text: wrapped, source: source, at: now))
        return true
    }

    /// Takes queued messages oldest first up to `cap` characters; the rest stays queued. A single
    /// message longer than the cap is truncated. `keepUser` leaves the person's own messages queued
    /// (for harnesses that take them typed mid-turn, where they show as real messages).
    public mutating func drain(cap: Int = DeliveryQueue.contextCap, keepUser: Bool = false) -> String? {
        let held = keepUser ? items.filter { $0.source == .user } : []
        if keepUser { items.removeAll { $0.source == .user } }
        defer { items = held + items }
        guard !items.isEmpty else { return nil }
        var parts: [String] = []
        var used = 0
        while let first = items.first {
            let sep = parts.isEmpty ? 0 : 2
            if parts.isEmpty, first.text.count > cap {
                parts.append(String(first.text.prefix(cap - 1)) + "\u{2026}")
                items.removeFirst()
                break
            }
            if used + sep + first.text.count > cap { break }
            parts.append(first.text); used += sep + first.text.count
            items.removeFirst()
        }
        return parts.joined(separator: "\n\n")
    }

    /// Takes the person's own messages, oldest first, leaving the rest queued.
    public mutating func takeUser() -> [String] {
        let mine = items.filter { $0.source == .user }.map(\.text)
        items.removeAll { $0.source == .user }
        return mine
    }

    /// Takes everything (for typing into an idle terminal in one paste).
    public mutating func drainAll() -> String? {
        guard !items.isEmpty else { return nil }
        let t = items.map(\.text).joined(separator: "\n\n")
        items.removeAll()
        return t
    }

    /// Bytes that paste `text` into a terminal that enabled bracketed paste. The submit key is sent
    /// separately, slightly later, so the TUI does not fold it into the paste.
    public static func pasteBytes(_ text: String) -> Data {
        Data(("\u{1B}[200~" + sanitize(text) + "\u{1B}[201~").utf8)
    }
}

/// Plain text from the tail of a terminal ring buffer, for hand-off prompts.
public enum TerminalText {
    public static func tail(_ data: Data, lines: Int) -> String {
        var out: [String] = []
        var current = ""
        var returned = false
        var scalars = String(decoding: data, as: UTF8.self).unicodeScalars.makeIterator()
        while let u = scalars.next() {
            switch u.value {
            case 0x1B:
                guard let n = scalars.next() else { break }
                if n == "[" {
                    while let c = scalars.next(), !(0x40...0x7E).contains(c.value) {}
                } else if n == "]" {
                    var prev: Unicode.Scalar = " "
                    while let c = scalars.next() {
                        if c.value == 0x07 || (prev.value == 0x1B && c == "\\") { break }
                        prev = c
                    }
                }
            case 0x0A: out.append(current); current = ""; returned = false
            case 0x0D: returned = true   // a bare CR overwrites the line; CR LF does not
            case 0x09: current.append(" ")
            default:
                if u.value >= 0x20 && u.value != 0x7F {
                    if returned { current = ""; returned = false }
                    current.unicodeScalars.append(u)
                }
            }
        }
        out.append(current)
        let trimmed = out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return trimmed.suffix(lines).joined(separator: "\n")
    }
}

/// Tool calls an agent has started (PreToolUse) and not finished (PostToolUse), by tool_use_id.
/// While any is open the agent is mid-turn, whatever the last status said, so nothing is typed.
/// Cleared when the turn ends (Stop, an OSC idle or done, a new session), because an interrupted
/// tool never reports PostToolUse.
public struct InFlightTools: Sendable, Equatable {
    private var ids: Set<String> = []
    private var anonymous = 0

    public init() {}

    public var count: Int { ids.count + anonymous }

    public mutating func start(_ id: String?) {
        if let id, !id.isEmpty { ids.insert(id) } else { anonymous = min(anonymous + 1, 64) }
    }

    public mutating func finish(_ id: String?) {
        if let id, !id.isEmpty, ids.remove(id) != nil { return }
        if anonymous > 0 { anonymous -= 1 }
    }

    public mutating func reset() { ids.removeAll(); anonymous = 0 }
}

/// When it is safe to type into an agent's terminal. Pure, so the rules are testable.
public enum DeliveryRules {
    /// Never types while a permission prompt, rate limit or error is open (Enter would answer it).
    /// A peer or system message never answers a question either; only the user may. An idle-looking
    /// state with a tool call still open is stale (a hook is in flight), so it waits.
    /// How long a session counts as busy after a message was typed into it, until a hook says the
    /// harness took it. A second message pasted sooner would join the first in the composer.
    public static let typedBusyFor: TimeInterval = 2

    public static func canTypeNow(state: SessionState, ready: Bool, openAttention: [AttentionKind],
                                  source: DeliverySource, toolsInFlight: Int = 0,
                                  typedAgo: TimeInterval = .infinity) -> Bool {
        if typedAgo < typedBusyFor { return false }
        if toolsInFlight > 0, state == .done || state == .ready || state == .starting { return false }
        for kind in openAttention {
            switch kind {
            case .permission, .limit, .error, .resources: return false
            case .question: if source != .user { return false }
            case .idle: break
            }
        }
        switch state {
        case .done, .ready: return true
        case .starting: return ready
        case .needsInput: return !openAttention.isEmpty   // needs a known, non-blocking reason
        default: return false
        }
    }
}
