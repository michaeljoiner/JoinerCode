import Foundation
import JoinerProtocol

// The usage ledger: every API request of the agents the daemon launched, added to hourly buckets keyed
// by session, role, project, harness and model, plus a few events (compactions, usage-limit stops).
// Pure value types, so the rules are testable; `UsageService` owns one on its own queue and persists it
// in `usage.json` beside state.json. Kept for 35 days.

/// Where a request came from.
struct UsageBucketKey: Hashable, Sendable {
    /// Hours since 1970 (UTC), so a bucket covers `hour * 3600 ..< (hour + 1) * 3600`.
    var hour: Int
    var session: SessionID
    /// `UsageRole` value.
    var role: String
    var project: ProjectID
    var harness: HarnessID
    var model: String
}

struct UsageBucket: Sendable, Equatable {
    var tokens = UsageTokens()
    /// Per context band (`UsageBand.bounds` index).
    var bands: [UsageTokens] = Array(repeating: UsageTokens(), count: UsageBand.bounds.count)
    /// Largest context of one request in this bucket.
    var peakContext = 0
}

/// One usage-related event that isn't a request.
struct UsageEvent: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case compaction, limitStop }
    var kind: Kind
    var session: SessionID
    var at: Date
    /// Limit stops: when the agent moved on. Nil while it is still stopped.
    var endedAt: Date?
}

/// What the ledger remembers about a session, so reports can name it after the session is gone.
struct UsageSessionInfo: Codable, Sendable, Equatable {
    var title: String
    var project: ProjectID
    /// `UsageRole.coordinator` or `.worker`.
    var role: String
    var harness: HarnessID
    /// Main transcript files of this session (a `/clear` starts a new one). Subagent files are found
    /// next to each.
    var files: [String] = []
    var updatedAt: Date
}

/// A request already counted from one file, kept so a request streamed over lines that a read split
/// apart still counts once (the later lines add only what grew).
struct UsageRecentRequest: Codable, Sendable, Equatable {
    var key: String
    var tokens: UsageTokens
    var band: Int
    var hour: Int
    var model: String
}

/// How far one transcript file has been read.
struct UsageFileCursor: Codable, Sendable, Equatable {
    var session: SessionID
    var subagent: Bool
    /// Bytes read so far (always the end of a complete line).
    var offset: UInt64 = 0
    /// Inode when last read: a different one means the file was replaced, so it is read again from the start.
    var inode: UInt64 = 0
    /// Newest request time counted from this file.
    var newest: Date?
    /// After the file was truncated or replaced: requests at or before this time were counted already.
    var replayBefore: Date?
    var recent: [UsageRecentRequest] = []
    /// Last time the file had something new (pruned after 35 days without).
    var touched: Date

    static let recentLimit = 48
}

/// One request read from a transcript.
struct UsageRequestLine: Sendable, Equatable {
    var key: String
    var model: String
    var at: Date?
    var tokens: UsageTokens
}

struct UsageLedger: Sendable, Equatable {
    static let retentionDays = 35
    static let retention: TimeInterval = Double(retentionDays) * 86_400

    var buckets: [UsageBucketKey: UsageBucket] = [:]
    var events: [UsageEvent] = []
    var sessions: [SessionID: UsageSessionInfo] = [:]
    var cursors: [String: UsageFileCursor] = [:]

    // MARK: Adding

    /// Adds one request read from `path` (whose cursor must exist). Returns false when it was skipped
    /// (too old, counted already before a truncation, or a synthetic error line).
    @discardableResult
    mutating func add(_ r: UsageRequestLine, path: String, now: Date) -> Bool {
        guard var cur = cursors[path], let info = sessions[cur.session] else { return false }
        defer { cursors[path] = cur }
        let at = r.at ?? now
        if let i = cur.recent.firstIndex(where: { $0.key == r.key }) {
            // A later line of a request already counted: add only what grew (normally the output).
            var seen = cur.recent[i]
            let grown = UsageTokens(requests: 0,
                                    input: max(r.tokens.input - seen.tokens.input, 0),
                                    cacheWrite5m: max(r.tokens.cacheWrite5m - seen.tokens.cacheWrite5m, 0),
                                    cacheWrite1h: max(r.tokens.cacheWrite1h - seen.tokens.cacheWrite1h, 0),
                                    cacheRead: max(r.tokens.cacheRead - seen.tokens.cacheRead, 0),
                                    output: max(r.tokens.output - seen.tokens.output, 0))
            guard !grown.isEmpty else { return true }
            seen.tokens = UsageTokens(requests: 1, input: max(r.tokens.input, seen.tokens.input),
                                      cacheWrite5m: max(r.tokens.cacheWrite5m, seen.tokens.cacheWrite5m),
                                      cacheWrite1h: max(r.tokens.cacheWrite1h, seen.tokens.cacheWrite1h),
                                      cacheRead: max(r.tokens.cacheRead, seen.tokens.cacheRead),
                                      output: max(r.tokens.output, seen.tokens.output))
            cur.recent[i] = seen
            let key = bucketKey(hour: seen.hour, cursor: cur, info: info, model: seen.model)
            var b = buckets[key] ?? UsageBucket()
            b.tokens += grown
            b.bands[seen.band] += grown
            b.peakContext = max(b.peakContext, seen.tokens.context)
            buckets[key] = b
            return true
        }
        if at < now.addingTimeInterval(-Self.retention) { return false }
        if let before = cur.replayBefore, let t = r.at, t <= before { return false }
        var t = r.tokens
        t.requests = 1
        let hour = Self.hour(at)
        let band = UsageBand.index(context: t.context)
        let key = bucketKey(hour: hour, cursor: cur, info: info, model: r.model)
        var b = buckets[key] ?? UsageBucket()
        b.tokens += t
        b.bands[band] += t
        b.peakContext = max(b.peakContext, t.context)
        buckets[key] = b
        cur.recent.append(UsageRecentRequest(key: r.key, tokens: t, band: band, hour: hour, model: r.model))
        if cur.recent.count > UsageFileCursor.recentLimit { cur.recent.removeFirst(cur.recent.count - UsageFileCursor.recentLimit) }
        if let a = r.at { cur.newest = max(cur.newest ?? a, a) }
        cur.touched = now
        return true
    }

    /// A compaction seen in a main transcript.
    mutating func addCompaction(at: Date, path: String, now: Date) {
        guard let cur = cursors[path], !cur.subagent else { return }
        if let before = cur.replayBefore, at <= before { return }
        if at < now.addingTimeInterval(-Self.retention) { return }
        events.append(UsageEvent(kind: .compaction, session: cur.session, at: at))
    }

    /// The session's state moved into or out of "rate limited".
    /// Returns whether anything changed.
    @discardableResult
    mutating func limitChanged(session: SessionID, limited: Bool, now: Date) -> Bool {
        if let i = events.lastIndex(where: { $0.kind == .limitStop && $0.session == session && $0.endedAt == nil }) {
            guard !limited else { return false }
            events[i].endedAt = now
            return true
        }
        guard limited else { return false }
        events.append(UsageEvent(kind: .limitStop, session: session, at: now))
        return true
    }

    private func bucketKey(hour: Int, cursor: UsageFileCursor, info: UsageSessionInfo, model: String) -> UsageBucketKey {
        UsageBucketKey(hour: hour, session: cursor.session, role: cursor.subagent ? UsageRole.subagent : info.role,
                       project: info.project, harness: info.harness, model: model)
    }

    static func hour(_ d: Date) -> Int { Int((d.timeIntervalSince1970 / 3600).rounded(.down)) }

    // MARK: Pruning

    /// Drops buckets, events and cursors older than the retention, and sessions nothing points at any more.
    mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        let cutoffHour = Self.hour(cutoff)
        buckets = buckets.filter { $0.key.hour >= cutoffHour }
        events.removeAll { $0.at < cutoff }
        let stale = Set(cursors.filter { $0.value.touched < cutoff }.keys)
        cursors = cursors.filter { !stale.contains($0.key) }
        var used = Set(buckets.keys.map(\.session))
        used.formUnion(events.map(\.session))
        used.formUnion(cursors.values.map(\.session))
        sessions = sessions.filter { used.contains($0.key) || $0.value.updatedAt >= cutoff }
        // Only files whose cursor just expired go. A file with no cursor yet hasn't been read (it is
        // waiting for the catch-up or the next hook) and must stay.
        guard !stale.isEmpty else { return }
        for (id, var info) in sessions where info.files.contains(where: stale.contains) {
            info.files.removeAll(where: stale.contains)
            sessions[id] = info
        }
    }

    // MARK: Report

    static let topSessionLimit = 12
    static let coverage = "Claude Code agents launched by JoinerCode. Other harnesses are not counted yet."

    func report(_ req: UsageReportRequest, projectNames: [ProjectID: String], sessionTitles: [SessionID: String],
                now: Date) -> UsageReport {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = req.timeZoneID.flatMap(TimeZone.init(identifier:)) ?? .current
        let dayFormat = DateFormatter()
        dayFormat.calendar = cal; dayFormat.timeZone = cal.timeZone
        dayFormat.locale = Locale(identifier: "en_US_POSIX"); dayFormat.dateFormat = "yyyy-MM-dd"

        func name(_ sid: SessionID) -> String { sessionTitles[sid] ?? sessions[sid]?.title ?? "Removed agent" }

        // Every day of the range, so the chart shows empty days too.
        var days: [String: UsageDay] = [:]
        var dayOrder: [String] = []
        var d = cal.startOfDay(for: req.from)
        while d < req.to, dayOrder.count < 400 {
            let id = dayFormat.string(from: d)
            days[id] = UsageDay(id: id, start: d)
            dayOrder.append(id)
            guard let next = cal.date(byAdding: .day, value: 1, to: d) else { break }
            d = next
        }
        func dayID(_ date: Date) -> String { dayFormat.string(from: date) }

        struct Acc { var tokens = UsageTokens(); var units = 0.0; var estimated = false }
        var total = Acc()
        var byModel: [String: Acc] = [:], byRole: [String: Acc] = [:], byProject: [String: Acc] = [:]
        var byDayModel: [String: [String: Acc]] = [:]
        var bands = Array(repeating: Acc(), count: UsageBand.bounds.count)
        struct SessionAcc { var tokens = UsageTokens(); var units = 0.0; var peak = 0; var unitsByModel: [String: Double] = [:]; var project: ProjectID = "" }
        var bySession: [SessionID: SessionAcc] = [:]

        let fromHour = Self.hour(req.from), toHour = Int((req.to.timeIntervalSince1970 / 3600).rounded(.up))
        for (k, b) in buckets where k.hour >= fromHour && k.hour < toHour {
            let start = Date(timeIntervalSince1970: Double(k.hour) * 3600)
            let units = UsagePricing.units(b.tokens, model: k.model)
            let estimated = !UsagePricing.price(for: k.model).known
            func add(_ a: inout Acc) { a.tokens += b.tokens; a.units += units; a.estimated = a.estimated || estimated }
            add(&total)
            add(&byModel[k.model, default: Acc()])
            add(&byRole[k.role, default: Acc()])
            add(&byProject[k.project, default: Acc()])
            add(&byDayModel[dayID(start), default: [:]][k.model, default: Acc()])
            for (i, t) in b.bands.enumerated() where !t.isEmpty {
                bands[i].tokens += t
                bands[i].units += UsagePricing.units(t, model: k.model)
            }
            var s = bySession[k.session] ?? SessionAcc(project: k.project)
            s.tokens += b.tokens; s.units += units; s.peak = max(s.peak, b.peakContext)
            s.unitsByModel[k.model, default: 0] += units
            bySession[k.session] = s
        }

        func rows(_ m: [String: Acc], label: (String) -> String) -> [UsageRow] {
            m.map { UsageRow(id: $0.key, label: label($0.key), tokens: $0.value.tokens, units: $0.value.units,
                             estimated: $0.value.estimated ? true : nil) }
                .sorted { $0.units != $1.units ? $0.units > $1.units : $0.id < $1.id }
        }
        for (id, models) in byDayModel where days[id] != nil {
            days[id]?.models = rows(models, label: UsagePricing.displayName)
        }

        var compactions = 0
        var stops: [UsageLimitStop] = []
        for e in events where e.at >= req.from && e.at < req.to {
            let id = dayID(e.at)
            switch e.kind {
            case .compaction:
                compactions += 1
                days[id]?.compactions += 1
            case .limitStop:
                days[id]?.limitStops += 1
                days[id]?.stalledSeconds += max((e.endedAt ?? now).timeIntervalSince(e.at), 0)
                stops.append(UsageLimitStop(sessionID: e.session, name: name(e.session), at: e.at, endedAt: e.endedAt))
            }
        }

        let top = bySession.sorted { $0.value.units != $1.value.units ? $0.value.units > $1.value.units : $0.key < $1.key }
            .prefix(Self.topSessionLimit)
            .map { sid, s -> UsageSessionRow in
                let model = s.unitsByModel.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key ?? ""
                let project = sessions[sid]?.project ?? s.project
                return UsageSessionRow(id: sid, name: name(sid), projectID: project, projectName: projectNames[project],
                                       role: sessions[sid]?.role ?? UsageRole.worker, model: UsagePricing.displayName(model),
                                       tokens: s.tokens, units: s.units, peakContext: s.peak)
            }

        let roleLabels = [UsageRole.coordinator: "Coordinators", UsageRole.worker: "Workers", UsageRole.subagent: "Subagents"]
        return UsageReport(
            from: req.from, to: req.to, generatedAt: now,
            totals: UsageRow(id: "total", label: "Total", tokens: total.tokens, units: total.units, estimated: total.estimated ? true : nil),
            days: dayOrder.compactMap { days[$0] },
            models: rows(byModel, label: UsagePricing.displayName),
            roles: rows(byRole) { roleLabels[$0] ?? $0 },
            projects: rows(byProject) { projectNames[$0] ?? "Removed project" },
            bands: UsageBand.bounds.enumerated().map { i, b in
                UsageBand(id: b.id, label: b.label, lower: b.lower, upper: b.upper, tokens: bands[i].tokens, units: bands[i].units)
            },
            topSessions: Array(top),
            limitStops: stops.sorted { $0.at > $1.at },
            compactions: compactions,
            coverage: Self.coverage)
    }
}

// MARK: Persistence

/// `usage.json`: the ledger in a compact form (token counts as arrays).
struct UsageLedgerFile: Codable {
    static let currentVersion = 1

    struct Bucket: Codable {
        var h: Int
        var s: SessionID
        var r: String
        var p: ProjectID
        var x: HarnessID
        var m: String
        /// requests, input, cacheWrite5m, cacheWrite1h, cacheRead, output
        var t: [Int]
        /// Per band, empty bands as [].
        var b: [[Int]]
        var k: Int
    }

    var version: Int
    var buckets: [Bucket]
    var events: [UsageEvent]
    var sessions: [SessionID: UsageSessionInfo]
    var cursors: [String: UsageFileCursor]

    static func pack(_ t: UsageTokens) -> [Int] { [t.requests, t.input, t.cacheWrite5m, t.cacheWrite1h, t.cacheRead, t.output] }
    static func unpack(_ a: [Int]) -> UsageTokens {
        guard a.count >= 6 else { return UsageTokens() }
        return UsageTokens(requests: a[0], input: a[1], cacheWrite5m: a[2], cacheWrite1h: a[3], cacheRead: a[4], output: a[5])
    }

    init(_ l: UsageLedger) {
        version = Self.currentVersion
        buckets = l.buckets.sorted { ($0.key.hour, $0.key.session, $0.key.model, $0.key.role) < ($1.key.hour, $1.key.session, $1.key.model, $1.key.role) }
            .map { k, b in
                Bucket(h: k.hour, s: k.session, r: k.role, p: k.project, x: k.harness, m: k.model, t: Self.pack(b.tokens),
                       b: b.bands.map { $0.isEmpty ? [] : Self.pack($0) }, k: b.peakContext)
            }
        events = l.events; sessions = l.sessions; cursors = l.cursors
    }

    var ledger: UsageLedger {
        var l = UsageLedger()
        for b in buckets {
            let key = UsageBucketKey(hour: b.h, session: b.s, role: b.r, project: b.p, harness: b.x, model: b.m)
            var bucket = UsageBucket(tokens: Self.unpack(b.t), peakContext: b.k)
            for (i, band) in b.b.prefix(UsageBand.bounds.count).enumerated() where !band.isEmpty { bucket.bands[i] = Self.unpack(band) }
            l.buckets[key, default: UsageBucket()] = bucket
        }
        l.events = events; l.sessions = sessions; l.cursors = cursors
        return l
    }
}
