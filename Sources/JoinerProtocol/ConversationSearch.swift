import Foundation

// Search inside one conversation, over everything the harness kept, not only the turns a reader
// holds. The daemon streams the transcript and stops at a hit limit or a byte budget. Mac app only
// for now (the gateway refuses it from phones).

/// What `Command.searchConversation` searches: a live session's conversation (`sessionID`) or a past
/// one from the transcript browser (`projectID` and `transcriptID`).
public struct ConversationSearchRequest: Codable, Sendable, Hashable {
    public var sessionID: SessionID?
    public var projectID: ProjectID?
    public var transcriptID: String?
    /// Matched case insensitive. At least two characters.
    public var query: String
    /// Most hits to return (newest first are kept). Nil means `defaultLimit`; capped at `maxLimit`.
    public var limit: Int?

    public static let defaultLimit = 100
    public static let maxLimit = 500

    public init(sessionID: SessionID, query: String, limit: Int? = nil) {
        self.sessionID = sessionID; self.query = query; self.limit = limit
    }

    public init(projectID: ProjectID, transcriptID: String, query: String, limit: Int? = nil) {
        self.projectID = projectID; self.transcriptID = transcriptID; self.query = query; self.limit = limit
    }
}

/// One turn that matches, with a short excerpt around the match.
public struct ConversationSearchHit: Codable, Sendable, Hashable, Identifiable {
    /// The turn's id, as `.readableTurns` and `.transcriptTurns` send it.
    public var turnID: String
    public var snippet: String
    public var at: Date?
    public var kind: ReadableTurn.Kind?
    public var id: String { turnID }

    public init(turnID: String, snippet: String, at: Date? = nil, kind: ReadableTurn.Kind? = nil) {
        self.turnID = turnID; self.snippet = snippet; self.at = at; self.kind = kind
    }
}

/// Reply payload of `Command.searchConversation`. Hits are oldest first.
public struct ConversationSearchResult: Codable, Sendable, Hashable {
    public var hits: [ConversationSearchHit]
    /// More turns matched than the limit; the oldest were left out.
    public var truncated: Bool?
    /// The search stopped at its byte or row budget before reaching the conversation's start.
    public var partial: Bool?

    public init(hits: [ConversationSearchHit], truncated: Bool? = nil, partial: Bool? = nil) {
        self.hits = hits; self.truncated = truncated; self.partial = partial
    }
}

/// Opening a search hit that is older than anything a reader holds: pass `cursor(to:before:)` as
/// `after` to `.readableTurns` or `.transcriptTurns`. The page holds every turn from a little before
/// the hit up to (not including) `before`, oldest first, so it joins the reader's feed without a gap,
/// with `hasEarlier` as for `ReadableCursor.before`. At most `maxTurns` turns come back; when the hit
/// is further back than that, the page holds the newest `maxTurns` of the gap and not the hit.
///
/// Only daemons that answer `.searchConversation` know this cursor (an older one treats it as an
/// unknown id), so a client sends it only for a hit such a daemon returned.
public enum ConversationJump {
    static let prefix = "through:"
    public static let maxTurns = 2000
    /// Turns before the hit that come along, so it doesn't open at the very top.
    public static let context = 20

    public static func cursor(to hit: String, before oldest: String) -> String { prefix + hit + "\n" + oldest }

    /// The hit and the oldest turn held, from an `after` value; nil for any other cursor.
    public static func parse(_ after: String?) -> (hit: String, before: String)? {
        guard let after, after.hasPrefix(prefix) else { return nil }
        let rest = after.dropFirst(prefix.count)
        guard let nl = rest.firstIndex(of: "\n") else { return nil }
        let hit = String(rest[..<nl]), before = String(rest[rest.index(after: nl)...])
        return hit.isEmpty || before.isEmpty ? nil : (hit, before)
    }
}
