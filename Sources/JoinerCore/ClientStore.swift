import Foundation
import Observation
import JoinerProtocol

/// Anything that can carry commands to a daemon and stream events back:
/// the local unix socket on the Mac, the encrypted relay on phones and the watch, a mock in previews.
public protocol DaemonTransport: Sendable {
    func send(_ envelope: CommandEnvelope) async throws
    /// Events in arrival order. Finishes when the connection drops.
    func events() -> AsyncStream<ServerEvent>
    /// true on connect, false on drop; emits the current state first. Transports that cannot tell
    /// keep the default, which finishes at once (the store then relies on `welcome` and `snapshot`).
    func connectionStates() -> AsyncStream<Bool>
    /// The transport sends the `.hello` itself on every (re)connect, so the store must not send another:
    /// each hello makes the daemon send the full snapshot.
    var sendsHelloOnConnect: Bool { get }
}

public extension DaemonTransport {
    var sendsHelloOnConnect: Bool { false }
    func connectionStates() -> AsyncStream<Bool> {
        AsyncStream { $0.finish() }
    }
}

/// The fast-changing part of one session (metrics ticks, activity line, memory, last message),
/// observed per session. A view that shows these reads them here, so a tick redraws only views of
/// that session instead of everything that lists sessions. Get one with `ClientStore.live(_:)`.
@MainActor
@Observable
public final class SessionLive {
    public let id: SessionID
    public private(set) var metrics: SessionMetrics? = nil
    public private(set) var activity: String? = nil
    public private(set) var lastMessage: String? = nil
    public private(set) var residentBytes: UInt64? = nil
    public private(set) var updatedAt: Date
    /// Bumps each time this session's readable turns change. A view that refetches on it reads it
    /// here, so another session's turns don't wake it (`ClientStore.turnsRevision` is one dictionary
    /// for every session, and reading it subscribes to all of them).
    public private(set) var turnsRevision = 0
    /// This session's subagents, newest last. Same data as `ClientStore.subagents[id]`, observed per session.
    public private(set) var subagents: [Subagent] = []
    /// Bumps when one subagent's readable turns change, keyed by subagent id.
    public private(set) var subagentTurnsRevision: [String: Int] = [:]
    /// Where this session's turns started and ended since the client connected, newest last (the last
    /// `turnMarkerCap`). The terminal marks them on its scroll bar as they arrive.
    public private(set) var turnMarkers: [TurnMarker] = []

    /// Share of the last turn's input tokens served from the prompt cache, 0...1 (`Session.cacheHitRate`).
    public private(set) var cacheHitRate: Double? = nil
    /// The newest page the daemon pushed with `.readerDelta`, nil until one arrives (and after a
    /// reconnect, since the daemon's counter may restart). Setting it does not touch `turnsRevision`:
    /// a reader that consumes it applies `page` (`ReadableTurnsPage.expanded(holding:)`) with no pull.
    public private(set) var readerDelta: ReaderDelta? = nil

    /// One pushed Reader page and its per-session sequence number.
    public struct ReaderDelta: Sendable, Equatable {
        public let seq: Int
        public let page: ReadableTurnsPage
        public init(seq: Int, page: ReadableTurnsPage) { self.seq = seq; self.page = page }
    }

    static let turnMarkerCap = 200

    init(id: SessionID, session: Session?, subagents: [Subagent] = []) {
        self.id = id
        updatedAt = session?.updatedAt ?? .distantPast
        self.subagents = subagents
        if let session { apply(session) }
    }

    func bumpTurns() { turnsRevision &+= 1 }
    /// Keeps the newest push: a lower or equal `seq` (late, duplicate) is dropped. Returns whether it was kept.
    @discardableResult
    func applyReaderDelta(seq: Int, page: ReadableTurnsPage) -> Bool {
        if let held = readerDelta, seq <= held.seq { return false }
        readerDelta = ReaderDelta(seq: seq, page: page)
        return true
    }
    func resetReaderDelta() { if readerDelta != nil { readerDelta = nil } }
    func bumpSubagentTurns(_ subagentID: String) { subagentTurnsRevision[subagentID, default: 0] += 1 }
    func setSubagents(_ list: [Subagent]) { if subagents != list { subagents = list } }
    func addTurnMarker(_ m: TurnMarker) {
        turnMarkers.append(m)
        if turnMarkers.count > Self.turnMarkerCap { turnMarkers.removeFirst(turnMarkers.count - Self.turnMarkerCap) }
    }

    /// Plain assignments: `@Observable` skips the notification when an Equatable value is unchanged.
    func apply(_ s: Session) {
        metrics = s.metrics
        activity = s.activity
        lastMessage = s.lastMessage
        residentBytes = s.residentBytes
        cacheHitRate = s.cacheHitRate
        updatedAt = s.updatedAt
    }

    /// The session with only the fields that live here cleared: what list views depend on.
    static func shape(_ s: Session) -> Session {
        var c = s
        c.metrics = nil; c.activity = nil; c.lastMessage = nil; c.residentBytes = nil; c.cacheHitRate = nil
        c.updatedAt = .distantPast
        return c
    }
}

/// Client-side mirror of daemon state. The Mac UI and every companion app render from this.
/// It never invents state: it only applies `ServerEvent`s.
@MainActor
@Observable
public final class ClientStore {
    public private(set) var projects: [Project] = []
    public private(set) var accounts: [Account] = []
    /// Every session, always current. With `liveFieldsPerSession`, reading this only subscribes a view
    /// to structural changes (state, title, worktree and so on): a change to just the `SessionLive`
    /// fields updates the array but does not notify, so views showing those fields read `live(_:)`.
    public var sessions: [Session] {
        _ = sessionsRevision
        return sessionStorage
    }
    @ObservationIgnored private var sessionStorage: [Session] = [] { didSet { storageVersion &+= 1 } }
    /// Bumped on every write to `sessionStorage` (live fields included); keys the per-project cache.
    @ObservationIgnored private var storageVersion = 0
    @ObservationIgnored private var projectCache: (version: Int, byProject: [ProjectID: [Session]]) = (-1, [:])
    @ObservationIgnored private var liveByID: [SessionID: SessionLive] = [:]
    /// Bumped on every change readers of `sessions` must see.
    private var sessionsRevision = 0
    /// See `sessions`. Off (every change notifies list readers) unless the client opts in.
    @ObservationIgnored public let liveFieldsPerSession: Bool
    public private(set) var attention: [Attention] = []
    public private(set) var harnesses: [HarnessInfo] = []
    public private(set) var system: SystemSnapshot?
    public private(set) var policy: AdmissionPolicy = .default
    public private(set) var tasks: [BoardTask] = []
    public private(set) var claims: [FileClaim] = []
    public private(set) var proposals: [Proposal] = []
    /// Paired phones and pending pairings (Mac app only; the gateway never sends these to phones).
    public private(set) var devices: [DeviceInfo] = []
    public private(set) var pairingRequests: [PairingRequest] = []
    /// The Mac's tailnet node (Mac app only).
    public private(set) var remoteNetwork: RemoteNetworkStatus?
    /// Set when the daemon reports that macOS blocks its local network access (see `LocalNetworkStatus`).
    public private(set) var localNetwork: LocalNetworkStatus?
    /// What macOS lets the daemon do without asking (see `DaemonAccess`). Mac app only.
    public private(set) var daemonAccess: DaemonAccess?
    public private(set) var connected = false
    /// `DaemonFeature` strings from the daemon's last welcome. Empty from an older daemon and while
    /// disconnected. Gate commands and events on these (`daemonFeatures.contains(DaemonFeature.chatDriversV2)`).
    /// Tournament runs pushed with `.tournamentUpdated`, newest first (the last 20), by `runID`.
    public private(set) var tournaments: [TournamentRunSummary] = []
    public private(set) var daemonFeatures: Set<String> = []
    /// The Showcase as last listed (`loadPages`) and kept up by events, newest first. Nil until listed.
    public private(set) var pages: [SavedPage]?
    /// When a page was last saved. Known without listing them.
    public private(set) var latestPageAt: Date?
    /// Bumps each time a session's readable turns change; views refetch when their session's value moves.
    public private(set) var turnsRevision: [SessionID: Int] = [:]
    /// Each session's subagents, newest last. Reading this subscribes to every session's subagents;
    /// a view about one session reads `live(id).subagents` instead.
    public private(set) var subagents: [SessionID: [Subagent]] = [:]
    /// Unobserved copy of `subagents`, so making a `SessionLive` doesn't subscribe its caller to all of them.
    @ObservationIgnored private var subagentsRaw: [SessionID: [Subagent]] = [:]
    /// Bumps when a subagent's readable turns change, keyed "sessionID/subagentID".
    public private(set) var subagentTurnsRevision: [String: Int] = [:]
    public private(set) var lastError: String?
    /// Messages sent to agents that the daemon follows, by `MessageDelivery.id` (the `deliveryID` in the
    /// `.message` reply): still sending, delivered or not delivered. Settled ones are kept for a while
    /// (the last `settledDeliveryCap`), so a view that asks late still gets its answer.
    public private(set) var deliveries: [String: MessageDelivery] = [:]

    /// The computer the daemon runs on (`FullState.host`). Nil from older daemons, which are Macs.
    public private(set) var host: HostInfo?
    /// Build computers with their last health check (`.buildHosts`).
    public private(set) var buildHosts: [BuildHostState] = []
    /// Recent remote jobs, newest first, at most `remoteJobCap`. Their output is not kept here: watch a
    /// job with `.watchRemoteJob` and read it through `onRemoteJobOutput`, or ask for `.remoteJobLog`.
    public private(set) var remoteJobs: [RemoteJob] = []

    /// Simulators running on the owner's other Macs (the Mac app only); ids are `<host>/<udid>`.
    public private(set) var remoteSims: [DeviceLease] = []

    static let settledDeliveryCap = 200
    static let remoteJobCap = 100

    /// Called for every `.toolRequest` the daemon forwards (browser tools live in the Mac app).
    /// Arguments: requestID, sessionID, tool name, arguments JSON. Answer with `.toolResponse`.
    @ObservationIgnored public var onToolRequest: (@MainActor (String, SessionID?, String, String) -> Void)?
    /// Called for every desktop notification an agent raised in its terminal (OSC 9, OSC 777).
    @ObservationIgnored public var onAgentNotification: (@MainActor (AgentNotification) -> Void)?
    /// Called with each `.remoteJobOutput` chunk (job id, raw bytes) for jobs this connection watches.
    @ObservationIgnored public var onRemoteJobOutput: (@MainActor (String, Data) -> Void)?
    @ObservationIgnored private let transport: DaemonTransport
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private var stateTask: Task<Void, Never>?
    @ObservationIgnored private var pending: [String: CheckedContinuation<String?, any Error>] = [:]

    /// - Parameter liveFieldsPerSession: route metrics, activity, last message, memory and `updatedAt`
    ///   changes only to `live(_:)` observers. Turn on once the client's views read those from there.
    public init(transport: DaemonTransport, liveFieldsPerSession: Bool = false) {
        self.transport = transport
        self.liveFieldsPerSession = liveFieldsPerSession
    }

    public func start(client: ClientKind, version: String) {
        listenTask?.cancel()
        listenTask = Task { [weak self, transport] in
            for await event in transport.events() {
                self?.apply(event)
            }
            self?.connected = false
            self?.daemonFeatures = []
            self?.pagesAreStale = true
            self?.failPending()
        }
        stateTask?.cancel()
        stateTask = Task { [weak self, transport] in
            for await up in transport.connectionStates() {
                self?.connected = up
                if !up { self?.daemonFeatures = []; self?.pagesAreStale = true; self?.failPending() }
            }
        }
        if !transport.sendsHelloOnConnect {
            Task { try? await send(.hello(ClientHello(client: client, clientVersion: version))) }
        }
    }

    public func send(_ command: Command) async throws {
        try await transport.send(CommandEnvelope(command: command))
    }

    public struct RequestError: Error, LocalizedError, Sendable {
        public var message: String
        public var errorDescription: String? { message }
        public init(message: String) { self.message = message }
    }

    /// Sends a command and waits for its reply. Returns the reply's payload JSON (nil when the command
    /// has none) or throws the daemon's error. Fails after `timeout` so the UI never hangs.
    /// Pass an explicit `requestID` only when retrying the same logical send after a lost reply;
    /// deliberate resends must leave `requestID` nil so a fresh id is generated.
    public func request(_ command: Command, requestID: String? = nil, timeout: Duration = .seconds(30)) async throws -> String? {
        let envelope = requestID.map { CommandEnvelope(requestID: $0, command: command) } ?? CommandEnvelope(command: command)
        let id = envelope.requestID
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.pending.removeValue(forKey: id)?.resume(throwing: RequestError(message: "The daemon did not answer in time."))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            Task { [weak self, transport] in
                do { try await transport.send(envelope) } catch {
                    self?.pending.removeValue(forKey: id)?.resume(throwing: error)
                }
            }
        }
    }

    /// The connection dropped: nothing will answer the requests in flight, so they fail now instead of
    /// each waiting out its timeout.
    private func failPending() {
        guard !pending.isEmpty else { return }
        let waiting = pending
        pending = [:]
        for (_, cont) in waiting { cont.resume(throwing: RequestError(message: "Lost the connection to the daemon.")) }
    }

    /// `request` decoding the payload as `T`.
    public func request<T: Decodable>(_ command: Command, as type: T.Type, timeout: Duration = .seconds(30)) async throws -> T {
        guard let json = try await request(command, timeout: timeout) else { throw RequestError(message: "Empty reply.") }
        return try JoinerWire.decoder.decode(T.self, from: Data(json.utf8))
    }

    /// The daemon's features as a relay reports them (a phone's gateway sends them in its own welcome,
    /// since the daemon's welcome doesn't reach phones). Unlike applying `.welcome`, this leaves the
    /// connection state and reader push counters alone.
    public func setDaemonFeatures(_ list: [String]) {
        let next = Set(list)
        if next != daemonFeatures { daemonFeatures = next }
    }

    @ObservationIgnored private var pagesAreStale = false

    /// Lists the Showcase. After the first time, events keep `pages` current, so this only asks again when
    /// `again` is set, the daemon is an older one that sends none, or pages were saved while disconnected.
    @discardableResult
    public func loadPages(again: Bool = false) async throws -> [SavedPage] {
        if let pages, !again, !pagesAreStale, daemonFeatures.contains(DaemonFeature.showcase) { return pages }
        let list = try await request(.listPages, as: [SavedPage].self, timeout: .seconds(20))
        pages = list
        pagesAreStale = false
        return list
    }

    public func apply(_ event: ServerEvent) {
        switch event {
        case .welcome(_, _, let features):
            daemonFeatures = Set(features ?? [])
            // A new connection may be a restarted daemon, whose push counters start over.
            for l in liveByID.values { l.resetReaderDelta() }
            connected = true
        case .snapshot(let s):
            projects = s.projects; accounts = s.accounts; replaceSessions(s.sessions)
            attention = s.attention; harnesses = s.harnesses; system = s.system; policy = s.policy
            tasks = s.tasks ?? []; claims = s.claims ?? []; proposals = s.proposals ?? []
            subagents = s.subagents ?? [:]
            subagentsRaw = s.subagents ?? [:]
            for (id, l) in liveByID { l.setSubagents(subagentsRaw[id] ?? []) }
            deliveries = Dictionary((s.deliveries ?? []).map { ($0.id, $0) }) { _, newer in newer }
            host = s.host
            buildHosts = s.buildHosts ?? []
            remoteJobs = Self.newestJobs(s.remoteJobs ?? [])
            // Something was saved while this client was away: list again when next asked.
            if let at = s.latestPageAt, let pages, at > pages.first?.updatedAt ?? .distantPast { pagesAreStale = true }
            latestPageAt = s.latestPageAt
            connected = true
        case .projectUpserted(let p): upsert(\.projects, p)
        case .projectRemoved(let id): projects.removeAll { $0.id == id }
        case .accountUpserted(let a): upsert(\.accounts, a)
        case .accountRemoved(let id): accounts.removeAll { $0.id == id }
        case .sessionUpserted(let s): upsertSession(s)
        case .sessionRemoved(let id):
            if sessionStorage.contains(where: { $0.id == id }) {
                sessionStorage.removeAll { $0.id == id }
                sessionsRevision &+= 1
            }
            liveByID[id] = nil
            subagents[id] = nil
            subagentsRaw[id] = nil
            attention.removeAll { $0.sessionID == id }
            if deliveries.values.contains(where: { $0.sessionID == id }) { deliveries = deliveries.filter { $0.value.sessionID != id } }
        case .attentionRaised(let a): upsert(\.attention, a)
        case .attentionResolved(let id, _): attention.removeAll { $0.id == id }
        case .harnesses(let h): harnesses = h
        case .system(let s): system = s
        case .policy(let p): policy = p
        case .toolRequest(let requestID, let sessionID, let name, let args):
            onToolRequest?(requestID, sessionID, name, args)
        case .taskUpserted(let t): upsert(\.tasks, t)
        case .taskRemoved(let id): tasks.removeAll { $0.id == id }
        case .claims(let projectID, let list):
            claims.removeAll { $0.projectID == projectID }
            claims.append(contentsOf: list)
        case .proposalUpserted(let p): upsert(\.proposals, p)
        case .proposalRemoved(let id): proposals.removeAll { $0.id == id }
        case .devices(let d): devices = d
        case .pairingRequest(let r): upsert(\.pairingRequests, r)
        case .pairingResolved(let id): pairingRequests.removeAll { $0.id == id }
        case .remoteNetwork(let n): remoteNetwork = n
        case .localNetwork(let n): localNetwork = n
        case .daemonAccess(let a): daemonAccess = a
        case .turnsChanged(let sid):
            turnsRevision[sid, default: 0] += 1
            liveByID[sid]?.bumpTurns()
        case .readerDelta(let sid, let seq, let page):
            // Kept on the session's live object, with no revision bump: applying it needs no pull.
            if sessionStorage.contains(where: { $0.id == sid }) { live(sid).applyReaderDelta(seq: seq, page: page) }
        case .tournamentUpdated(let run):
            if let id = run.runID, let i = tournaments.firstIndex(where: { $0.runID == id }) {
                tournaments[i] = run
            } else {
                tournaments.insert(run, at: 0)
                if tournaments.count > 20 { tournaments.removeLast(tournaments.count - 20) }
            }
        case .pageUpserted(let p):
            latestPageAt = max(latestPageAt ?? .distantPast, p.updatedAt)
            if pages != nil { pages = [p] + (pages ?? []).filter { $0.id != p.id } }
        case .pageRemoved(let id):
            pages?.removeAll { $0.id == id }
        case .subagents(let sid, let list):
            subagents[sid] = list.isEmpty ? nil : list
            subagentsRaw[sid] = list.isEmpty ? nil : list
            liveByID[sid]?.setSubagents(list)
        case .subagentTurnsChanged(let sid, let aid):
            subagentTurnsRevision[sid + "/" + aid, default: 0] += 1
            liveByID[sid]?.bumpSubagentTurns(aid)
        case .messageDelivery(let d): applyDelivery(d)
        case .turnMarker(let m):
            // Kept from the first marker on, whether or not a view has asked for this session yet.
            if sessionStorage.contains(where: { $0.id == m.sessionID }) { live(m.sessionID).addTurnMarker(m) }
        case .agentNotification(let n): onAgentNotification?(n)
        case .buildHosts(let hosts): buildHosts = hosts
        case .remoteSims(let sims): if remoteSims != sims { remoteSims = sims }
        case .remoteJobUpserted(let job): applyRemoteJob(job)
        case .remoteJobOutput(let jobID, let base64):
            if let data = Data(base64Encoded: base64) { onRemoteJobOutput?(jobID, data) }
        case .output, .toolResult: break
        case .reply(let requestID, let ok, let error, let payload):
            if let cont = pending.removeValue(forKey: requestID) {
                if ok { cont.resume(returning: payload) } else { cont.resume(throwing: RequestError(message: error ?? "Failed.")) }
            } else if !ok { lastError = error }
        }
    }

    /// Replaces the job with the same id or adds it, keeping the list newest first and within the cap.
    private func applyRemoteJob(_ job: RemoteJob) {
        var list = remoteJobs
        if let i = list.firstIndex(where: { $0.id == job.id }) {
            guard list[i] != job else { return }
            list[i] = job
        } else {
            list.append(job)
        }
        remoteJobs = Self.newestJobs(list)
    }

    /// Newest queued first, at most `remoteJobCap`.
    static func newestJobs(_ list: [RemoteJob]) -> [RemoteJob] {
        Array(list.sorted { $0.queuedAt != $1.queuedAt ? $0.queuedAt > $1.queuedAt : $0.id > $1.id }.prefix(remoteJobCap))
    }

    /// Keeps the newest state of a delivery, and drops the oldest settled ones past the cap.
    private func applyDelivery(_ d: MessageDelivery) {
        guard deliveries[d.id] != d else { return }
        deliveries[d.id] = d
        let settled = deliveries.values.filter { $0.state != .sending }
        guard settled.count > Self.settledDeliveryCap else { return }
        for old in settled.sorted(by: { $0.updatedAt < $1.updatedAt }).prefix(settled.count - Self.settledDeliveryCap) {
            deliveries[old.id] = nil
        }
    }

    // MARK: Derived views

    /// A project's sessions, oldest first. Several views ask for this in every body pass, so the grouping
    /// and sort run once per change to the session list instead of once per call.
    public func sessions(in projectID: ProjectID) -> [Session] {
        _ = sessionsRevision   // subscribes the caller, like `sessions`
        if projectCache.version != storageVersion {
            projectCache = (storageVersion, Dictionary(grouping: sessionStorage, by: \.projectID)
                .mapValues { $0.sorted { $0.startedAt < $1.startedAt } })
        }
        return projectCache.byProject[projectID] ?? []
    }

    public func attention(in projectID: ProjectID) -> [Attention] {
        let ids = Set(sessions(in: projectID).map(\.id))
        return attention.filter { ids.contains($0.sessionID) }
    }

    public func attention(for sessionID: SessionID) -> Attention? {
        attention.first { $0.sessionID == sessionID }
    }

    /// The open failure card of an ended chat session (`Attention.failure`), if any. The sidebar marks
    /// such a session as failed and keeps it with the live agents.
    public func failureCard(for sessionID: SessionID) -> Attention? {
        attention.first { $0.sessionID == sessionID && $0.failure != nil }
    }

    public func session(_ id: SessionID) -> Session? { sessions.first { $0.id == id } }

    /// The session's fast-changing fields, observed on their own. Stable for the session's life.
    public func live(_ id: SessionID) -> SessionLive {
        if let l = liveByID[id] { return l }
        let l = SessionLive(id: id, session: sessionStorage.first { $0.id == id }, subagents: subagentsRaw[id] ?? [])
        liveByID[id] = l
        return l
    }

    /// `s` with its live fields filled in from `live(_:)`, for views that take a whole `Session`.
    /// Reading it subscribes the caller to that session's ticks.
    public func withLive(_ s: Session) -> Session {
        let l = live(s.id)
        var c = s
        c.metrics = l.metrics; c.activity = l.activity; c.lastMessage = l.lastMessage
        c.residentBytes = l.residentBytes; c.cacheHitRate = l.cacheHitRate; c.updatedAt = l.updatedAt
        return c
    }

    private func upsertSession(_ s: Session) {
        if let i = sessionStorage.firstIndex(where: { $0.id == s.id }) {
            let old = sessionStorage[i]
            guard old != s else { return }
            sessionStorage[i] = s
            liveByID[s.id]?.apply(s)
            if !liveFieldsPerSession || SessionLive.shape(old) != SessionLive.shape(s) { sessionsRevision &+= 1 }
        } else {
            sessionStorage.append(s)
            liveByID[s.id]?.apply(s)
            sessionsRevision &+= 1
        }
    }

    private func replaceSessions(_ list: [Session]) {
        let old = sessionStorage
        sessionStorage = list
        var kept: [SessionID: SessionLive] = [:]
        for s in list {
            guard let l = liveByID[s.id] else { continue }
            l.apply(s)
            kept[s.id] = l
        }
        liveByID = kept
        let changed = liveFieldsPerSession ? old.map(SessionLive.shape) != list.map(SessionLive.shape) : old != list
        if changed { sessionsRevision &+= 1 }
    }
    public func project(_ id: ProjectID) -> Project? { projects.first { $0.id == id } }
    public func account(_ id: AccountID?) -> Account? { id.flatMap { id in accounts.first { $0.id == id } } }
    public func harness(_ id: HarnessID) -> HarnessInfo? { harnesses.first { $0.id == id } }

    /// Reads before writing so an unchanged item doesn't notify observers of the whole list.
    private func upsert<T: Identifiable & Equatable>(_ kp: ReferenceWritableKeyPath<ClientStore, [T]>, _ item: T) {
        let list = self[keyPath: kp]
        if let i = list.firstIndex(where: { $0.id == item.id }) {
            guard list[i] != item else { return }
            self[keyPath: kp][i] = item
        } else {
            self[keyPath: kp].append(item)
        }
    }
}

// MARK: v2 derived views

public extension ClientStore {
    func tasks(in projectID: ProjectID) -> [BoardTask] {
        tasks.filter { $0.projectID == projectID }.sorted { $0.number < $1.number }
    }
    func claims(in projectID: ProjectID) -> [FileClaim] {
        claims.filter { $0.projectID == projectID }
    }
    func openProposals(in projectID: ProjectID? = nil) -> [Proposal] {
        proposals.filter { $0.state == .open && (projectID == nil || $0.projectID == projectID) }
            .sorted { $0.createdAt > $1.createdAt }
    }
    func coordinator(in projectID: ProjectID) -> Session? {
        sessions.first { $0.projectID == projectID && $0.isCoordinator && $0.state != .exited }
    }
}
