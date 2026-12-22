import Foundation

// Glance surfaces: Home and Lock Screen widgets, and later a watch face. These types are shared by
// every Apple client, so they live here (portable, no UI). They don't travel on the daemon socket;
// the phone writes them to an App Group file.

// MARK: Widgets

/// What widgets (and later a watch complication) show: written by the phone app to its App Group
/// whenever it sees a change, and patched by the notification extension when a push arrives.
public struct GlanceSnapshot: Codable, Sendable, Hashable {
    public var savedAt: Date
    public var paired: Bool
    public var macName: String?
    /// The app was connected to the Mac when it saved this.
    public var live: Bool
    /// Waiting on the owner, oldest first. At most `listLimit`; `needsYouCount` has the total.
    public var needsYou: [GlanceAgent]
    public var needsYouCount: Int
    /// Working agents, most recently active first. At most `listLimit`; `runningCount` has the total.
    public var running: [GlanceAgent]
    public var runningCount: Int
    public var mac: GlanceMac?

    public static let listLimit = 6
    public static let maxLine = 120

    /// One trimmed line, nil when empty.
    public static func line(_ text: String?) -> String? {
        guard let t = text?.split(whereSeparator: \.isNewline).first.map({ $0.trimmingCharacters(in: .whitespaces) }),
              !t.isEmpty else { return nil }
        return t.count > maxLine ? String(t.prefix(maxLine - 1)) + "…" : t
    }

    public init(savedAt: Date = .now, paired: Bool, macName: String? = nil, live: Bool = false,
                needsYou: [GlanceAgent] = [], needsYouCount: Int? = nil, running: [GlanceAgent] = [],
                runningCount: Int? = nil, mac: GlanceMac? = nil) {
        self.savedAt = savedAt; self.paired = paired; self.macName = macName; self.live = live
        self.needsYou = needsYou; self.needsYouCount = needsYouCount ?? needsYou.count
        self.running = running; self.runningCount = runningCount ?? running.count; self.mac = mac
    }

    public static let unpaired = GlanceSnapshot(savedAt: .distantPast, paired: false)
}

public struct GlanceAgent: Codable, Sendable, Hashable, Identifiable {
    public var id: SessionID
    public var attentionID: AttentionID?
    public var project: String
    public var title: String
    public var harnessID: HarnessID
    public var state: SessionState
    /// The question or permission for needs-you items, else what the agent is doing.
    public var line: String?
    public var since: Date

    public init(id: SessionID, attentionID: AttentionID? = nil, project: String, title: String, harnessID: HarnessID,
                state: SessionState, line: String? = nil, since: Date) {
        self.id = id; self.attentionID = attentionID; self.project = project; self.title = title
        self.harnessID = harnessID; self.state = state; self.line = line; self.since = since
    }
}

public struct GlanceMac: Codable, Sendable, Hashable {
    public var at: Date
    public var level: AdmissionVerdict.Level
    public var reasons: [String]
    public var memoryFraction: Double
    public var cpuFraction: Double
    public var diskFreeBytes: UInt64
    public var diskTotalBytes: UInt64?
    public var bootedAt: Date?

    public init(_ s: SystemSnapshot) {
        at = s.timestamp; level = s.verdict.level; reasons = s.verdict.reasons
        memoryFraction = Double(s.memoryUsedBytes) / Double(max(s.memoryTotalBytes, 1))
        cpuFraction = s.cpuUsage; diskFreeBytes = s.diskFreeBytes; diskTotalBytes = s.diskTotalBytes; bootedAt = s.bootedAt
    }

    /// Coarse values (whole 5 percent steps, whole GB): a widget only reloads when one of these moves.
    var coarse: [Int] {
        [Int((memoryFraction * 20).rounded()), Int((cpuFraction * 20).rounded()), Int(diskFreeBytes / 1_000_000_000),
         ["go", "caution", "hold"].firstIndex(of: level.rawValue) ?? 0]
    }
}

public extension GlanceSnapshot {
    /// Builds the snapshot from the client's mirror of daemon state. `activity` returns a session's
    /// current activity line (clients that split live fields pass their per-session reader).
    static func make(sessions: [Session], attention: [Attention], projects: [Project], system: SystemSnapshot?,
                     macName: String?, live: Bool, now: Date = .now,
                     activity: (Session) -> String? = { $0.activity ?? $0.lastMessage }) -> GlanceSnapshot {
        let names = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let waiting = attention.filter { $0.kind == .permission || $0.kind == .question }
            .sorted { $0.createdAt < $1.createdAt }
            .compactMap { a -> GlanceAgent? in
                guard let s = byID[a.sessionID] else { return nil }
                return GlanceAgent(id: s.id, attentionID: a.id, project: names[s.projectID] ?? "", title: s.displayTitle,
                                   harnessID: s.harnessID, state: s.state, line: Self.line(a.request?.summary ?? a.title), since: a.createdAt)
            }
        let waitingIDs = Set(waiting.map(\.id))
        let running = sessions
            .filter { ($0.state == .working || $0.state == .starting || $0.state == .waitingForResources) && !waitingIDs.contains($0.id) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { s in
                GlanceAgent(id: s.id, project: names[s.projectID] ?? "", title: s.displayTitle, harnessID: s.harnessID,
                            state: s.state, line: Self.line(activity(s)), since: s.startedAt)
            }
        return GlanceSnapshot(savedAt: now, paired: true, macName: macName, live: live,
                              needsYou: Array(waiting.prefix(listLimit)), needsYouCount: waiting.count,
                              running: Array(running.prefix(listLimit)), runningCount: running.count,
                              mac: system.map(GlanceMac.init))
    }

    /// True when a widget would look the same: ignores the save time and small Mac stat moves.
    func sameContent(as other: GlanceSnapshot) -> Bool {
        var a = self, b = other
        a.savedAt = .distantPast; b.savedAt = .distantPast
        let ma = a.mac?.coarse, mb = b.mac?.coarse
        a.mac = nil; b.mac = nil
        return a == b && ma == mb
    }

    /// A needs-you push arrived while the app wasn't running: count it until the app catches up.
    mutating func noteNeedsYou(attentionID: AttentionID, sessionID: SessionID?, title: String, line: String?, at: Date = .now) {
        guard !needsYou.contains(where: { $0.attentionID == attentionID }) else { return }
        let sid = sessionID ?? attentionID
        let previous = running.first { $0.id == sid }
        if previous != nil { running.removeAll { $0.id == sid }; runningCount = max(0, runningCount - 1) }
        let item = GlanceAgent(id: sid, attentionID: attentionID, project: previous?.project ?? "", title: previous?.title ?? title,
                               harnessID: previous?.harnessID ?? "", state: .needsInput, line: Self.line(line), since: at)
        needsYou.append(item)
        if needsYou.count > Self.listLimit { needsYou.removeFirst(needsYou.count - Self.listLimit) }
        needsYouCount += 1
        savedAt = at
    }

    /// The Mac said a request was answered (or the agent moved on).
    mutating func resolve(attentionID: AttentionID, at: Date = .now) {
        let before = needsYou.count
        needsYou.removeAll { $0.attentionID == attentionID }
        if needsYou.count < before { needsYouCount = max(0, needsYouCount - (before - needsYou.count)); savedAt = at }
    }

    /// A done or error push: the agent is no longer running.
    mutating func noteFinished(sessionID: SessionID, at: Date = .now) {
        let before = running.count
        running.removeAll { $0.id == sessionID }
        if running.count < before { runningCount = max(0, runningCount - 1); savedAt = at }
    }
}
