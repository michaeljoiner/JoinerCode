import Foundation

// Token usage of the agents the daemon launched, read from their transcripts (Claude Code, Codex) or
// reported by their chat drivers (Codex, Antigravity, OpenCode, Pi), and kept by the daemon in hourly
// buckets for 35 days. The Mac app asks for a report with
// `Command.usageReport`; the reply payload is a `UsageReport`. Mac app only (the gateway refuses it).

/// What `Command.usageReport` asks for: every request whose hour starts in `from..<to`.
public struct UsageReportRequest: Codable, Sendable, Hashable {
    public var from: Date
    public var to: Date
    /// Days are cut in this time zone (`TimeZone.identifier`). Nil: the daemon's own.
    public var timeZoneID: String?

    public init(from: Date, to: Date, timeZoneID: String? = nil) {
        self.from = from; self.to = to; self.timeZoneID = timeZoneID
    }
}

/// Token counts of a set of API requests. One request streamed over several transcript lines counts once.
public struct UsageTokens: Codable, Sendable, Hashable {
    public var requests: Int
    /// Input tokens that were neither written to nor read from the cache.
    public var input: Int
    public var cacheWrite5m: Int
    public var cacheWrite1h: Int
    public var cacheRead: Int
    public var output: Int

    public init(requests: Int = 0, input: Int = 0, cacheWrite5m: Int = 0, cacheWrite1h: Int = 0,
                cacheRead: Int = 0, output: Int = 0) {
        self.requests = requests; self.input = input; self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h; self.cacheRead = cacheRead; self.output = output
    }

    public var cacheWrite: Int { cacheWrite5m + cacheWrite1h }
    /// What the model read: fresh input plus cache writes plus cache reads (the context size, summed).
    public var context: Int { input + cacheWrite + cacheRead }
    public var total: Int { context + output }
    /// Share of context tokens served from the cache, 0...1. Nil when there were none.
    public var cacheHitRate: Double? { context > 0 ? Double(cacheRead) / Double(context) : nil }
    public var isEmpty: Bool { requests == 0 && total == 0 }

    public static func + (a: UsageTokens, b: UsageTokens) -> UsageTokens {
        UsageTokens(requests: a.requests + b.requests, input: a.input + b.input, cacheWrite5m: a.cacheWrite5m + b.cacheWrite5m,
                    cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h, cacheRead: a.cacheRead + b.cacheRead, output: a.output + b.output)
    }
    public static func += (a: inout UsageTokens, b: UsageTokens) { a = a + b }
}

/// One line of a breakdown (a model, a role, a project, a total).
public struct UsageRow: Codable, Sendable, Hashable, Identifiable {
    /// Model id, role name or project id.
    public var id: String
    public var label: String
    public var tokens: UsageTokens
    /// List-price weighted units (`UsagePricing`).
    public var units: Double
    /// Some of these tokens were priced with the fallback (a model missing from the price table).
    public var estimated: Bool?
    /// Some of these tokens came from a model with no list price here (another vendor's model): they are
    /// counted in `tokens` but left out of `units`. Nil: every token is priced. Older daemons never set it.
    public var unpriced: Bool?

    public init(id: String, label: String, tokens: UsageTokens, units: Double, estimated: Bool? = nil, unpriced: Bool? = nil) {
        self.id = id; self.label = label; self.tokens = tokens; self.units = units; self.estimated = estimated
        self.unpriced = unpriced
    }
}

/// One calendar day of the range.
public struct UsageDay: Codable, Sendable, Hashable, Identifiable {
    /// `yyyy-MM-dd` in the report's time zone.
    public var id: String
    public var start: Date
    /// Per model, most units first.
    public var models: [UsageRow]
    public var compactions: Int
    /// Times an agent stopped on a usage limit that day.
    public var limitStops: Int
    /// How long agents stayed stopped on a limit, for the stops that began that day.
    public var stalledSeconds: Double

    public init(id: String, start: Date, models: [UsageRow] = [], compactions: Int = 0, limitStops: Int = 0, stalledSeconds: Double = 0) {
        self.id = id; self.start = start; self.models = models; self.compactions = compactions
        self.limitStops = limitStops; self.stalledSeconds = stalledSeconds
    }
}

/// Requests grouped by how much context they carried.
public struct UsageBand: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    /// Context tokens, lower bound inclusive, upper bound exclusive (nil: no upper bound).
    public var lower: Int
    public var upper: Int?
    public var tokens: UsageTokens
    public var units: Double

    public init(id: String, label: String, lower: Int, upper: Int?, tokens: UsageTokens, units: Double) {
        self.id = id; self.label = label; self.lower = lower; self.upper = upper; self.tokens = tokens; self.units = units
    }

    /// The bands every report uses, in order.
    public static let bounds: [(id: String, label: String, lower: Int, upper: Int?)] = [
        ("under150k", "Under 150k", 0, 150_000),
        ("150k-300k", "150k to 300k", 150_000, 300_000),
        ("300k-500k", "300k to 500k", 300_000, 500_000),
        ("over500k", "Over 500k", 500_000, nil),
    ]

    /// Index into `bounds` for a request with this much context.
    public static func index(context: Int) -> Int {
        bounds.lastIndex { context >= $0.lower } ?? 0
    }
}

/// Session roles in usage reports.
public enum UsageRole {
    public static let coordinator = "coordinator"
    public static let worker = "worker"
    /// Requests made inside a subagent (counted in its parent session too).
    public static let subagent = "subagent"
}

/// One of the sessions that used the most.
public struct UsageSessionRow: Codable, Sendable, Hashable, Identifiable {
    public var id: SessionID
    public var name: String
    public var projectID: ProjectID?
    public var projectName: String?
    /// `UsageRole.coordinator` or `.worker`.
    public var role: String
    /// The model that took most of its units (display name).
    public var model: String
    /// Its own requests plus its subagents'.
    public var tokens: UsageTokens
    public var units: Double
    /// Largest context of a single request.
    public var peakContext: Int
    /// The agent that ran it (display name, "Codex"). Nil from older daemons.
    public var agent: String?

    public init(id: SessionID, name: String, projectID: ProjectID?, projectName: String?, role: String, model: String,
                tokens: UsageTokens, units: Double, peakContext: Int, agent: String? = nil) {
        self.id = id; self.name = name; self.projectID = projectID; self.projectName = projectName; self.role = role
        self.model = model; self.tokens = tokens; self.units = units; self.peakContext = peakContext
        self.agent = agent
    }
}

/// An agent that stopped on a usage limit.
public struct UsageLimitStop: Codable, Sendable, Hashable, Identifiable {
    public var id: String { sessionID + "@" + String(Int(at.timeIntervalSince1970)) }
    public var sessionID: SessionID
    public var name: String
    public var at: Date
    /// When it moved on. Nil: still stopped (or the daemon never saw it move on).
    public var endedAt: Date?

    public init(sessionID: SessionID, name: String, at: Date, endedAt: Date?) {
        self.sessionID = sessionID; self.name = name; self.at = at; self.endedAt = endedAt
    }
}

public struct UsageReport: Codable, Sendable, Hashable {
    public var from: Date
    public var to: Date
    public var generatedAt: Date
    public var totals: UsageRow
    /// Every day of the range, oldest first, including empty ones.
    public var days: [UsageDay]
    public var models: [UsageRow]
    /// Per agent (harness id as `id`, display name as `label`), most tokens first. Nil from older daemons.
    public var agents: [UsageRow]?
    public var roles: [UsageRow]
    public var projects: [UsageRow]
    /// Always the four `UsageBand.bounds`, in order.
    public var bands: [UsageBand]
    public var topSessions: [UsageSessionRow]
    public var limitStops: [UsageLimitStop]
    public var compactions: Int
    /// What the numbers cover, for a footnote ("Claude Code agents only").
    public var coverage: String?
    /// Something to say about this report right now ("still reading older transcripts"). Nil: nothing.
    public var note: String?

    public init(from: Date, to: Date, generatedAt: Date, totals: UsageRow, days: [UsageDay], models: [UsageRow],
                roles: [UsageRow], projects: [UsageRow], bands: [UsageBand], topSessions: [UsageSessionRow],
                limitStops: [UsageLimitStop], compactions: Int, coverage: String? = nil, note: String? = nil,
                agents: [UsageRow]? = nil) {
        self.from = from; self.to = to; self.generatedAt = generatedAt; self.totals = totals; self.days = days
        self.models = models; self.roles = roles; self.projects = projects; self.bands = bands
        self.topSessions = topSessions; self.limitStops = limitStops; self.compactions = compactions; self.coverage = coverage
        self.note = note; self.agents = agents
    }

    /// Some tokens in the range have no list price (`UsageRow.unpriced`), so units don't cover them.
    public var hasUnpriced: Bool { totals.unpriced == true }

    /// Share of all units spent on requests above 300k context, 0...1.
    public var unitsAbove300kShare: Double? {
        guard totals.units > 0 else { return nil }
        let above = bands.filter { $0.lower >= 300_000 }.reduce(0) { $0 + $1.units }
        return above / totals.units
    }
}

/// List prices used to weigh tokens of different models against each other. Units are tokens times
/// the list price per million tokens, so they read like dollars at list price. They are not a bill:
/// subscriptions are not billed per token.
///
/// Prices as of 2026-11-11 (USD per million tokens). A 5 minute cache write costs 1.25x input, a
/// 1 hour write 2x input. Claude models not in the table are priced as Opus and marked estimated.
/// Other vendors' models (Codex, Antigravity, OpenCode and Pi run them) have no price here: their tokens
/// are counted but carry no units (`isPriced`).
public enum UsagePricing {
    public struct Price: Sendable, Hashable {
        public var input: Double
        public var output: Double
        public var cacheRead: Double
        public var cacheWrite5m: Double { input * 1.25 }
        public var cacheWrite1h: Double { input * 2 }
        public init(input: Double, output: Double, cacheRead: Double) {
            self.input = input; self.output = output; self.cacheRead = cacheRead
        }
    }

    public static let pricesDate = "2026-12-21"

    /// Matched against the model id, lowercased with dots turned into dashes ("claude-opus-5-5").
    static let table: [(match: String, label: String, price: Price)] = [
        ("fable-5-2", "Fable 5.2", Price(input: 8, output: 40, cacheRead: 0.20)),
        ("opus-5-6", "Opus 5.6", Price(input: 4, output: 20, cacheRead: 0.20)),
        ("opus-5-5", "Opus 5.5", Price(input: 4, output: 20, cacheRead: 0.20)),
        ("sonnet-5-6", "Sonnet 5.6", Price(input: 2, output: 10, cacheRead: 0.10)),
        ("sonnet-5-5", "Sonnet 5.5", Price(input: 2, output: 10, cacheRead: 0.10)),
        ("haiku-5-5", "Haiku 5.5", Price(input: 0.10, output: 0.50, cacheRead: 0.01)),
    ]

    public static let fallback = Price(input: 4, output: 20, cacheRead: 0.20)

    private static func normalized(_ model: String) -> String {
        model.lowercased().replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: " ", with: "-")
    }

    /// The model's price and whether the table knows it.
    public static func price(for model: String) -> (price: Price, known: Bool) {
        let m = normalized(model)
        if let row = table.first(where: { m.contains($0.match) }) { return (row.price, true) }
        return (fallback, false)
    }

    /// Whether tokens of `model`, run by harness `harness`, get units. Claude Code's requests always do (a
    /// Claude model missing from the table is priced as Opus, estimated). Other harnesses' requests do only
    /// when the table knows the model (a Claude model run through OpenCode or Pi): pricing GPT or Gemini
    /// tokens as Opus would be made up.
    public static func isPriced(model: String, harness: String) -> Bool {
        harness == "claude" || price(for: model).known
    }

    public static func units(_ t: UsageTokens, model: String) -> Double {
        let p = price(for: model).price
        let sum = Double(t.input) * p.input + Double(t.cacheWrite5m) * p.cacheWrite5m + Double(t.cacheWrite1h) * p.cacheWrite1h
            + Double(t.cacheRead) * p.cacheRead + Double(t.output) * p.output
        return sum / 1_000_000
    }

    /// Display name of an agent (harness id) in usage reports. Unknown ids show as they are.
    public static func agentName(_ harness: String) -> String {
        switch harness {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "agy": "Antigravity"
        case "opencode": "OpenCode"
        case "opencode2": "OpenCode 2"
        case "pi": "Pi"
        case "gemini": "Gemini CLI"
        case "generic": "Shell"
        case "": "Unknown agent"
        default: harness
        }
    }

    /// "Opus 5.5" for "claude-opus-5-5"; other ids lose their "claude-" prefix.
    public static func displayName(_ model: String) -> String {
        let m = normalized(model)
        if let row = table.first(where: { m.contains($0.match) }) { return row.label }
        if model.isEmpty { return "Unknown model" }
        return model.hasPrefix("claude-") ? String(model.dropFirst("claude-".count)) : model
    }
}
