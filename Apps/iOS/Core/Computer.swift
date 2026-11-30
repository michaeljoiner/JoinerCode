import SwiftUI
import Observation
import UserNotifications
import os
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// One paired computer on the phone: its link, its mirror of the daemon's state, the saved copy and
/// the history its status page draws. Views take the computer they belong to from the environment
/// (`@Environment(Computer.self) private var computer: Computer?`), set by the page that shows them.
@MainActor
@Observable
final class Computer: Identifiable {
    let id: String
    private(set) var record: PairedComputer
    let link: any MacLink
    private(set) var history: [SystemSnapshot] = []
    private(set) var lastSeen: Date?

    var store: ClientStore { link.store }
    var isReachable: Bool { link.isReachable }
    /// The name the owner gave it, else the pairing record's, else what the computer calls itself.
    var name: String {
        let n = record.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty, let host = store.host?.name, !host.isEmpty { return host }
        return n
    }
    var kind: ComputerPlatform { record.kind }
    var notificationsOn: Bool { record.notifications }

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private let cache: StateCache
    @ObservationIgnored private let cacheWriter: StateCacheWriter
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var systemTask: Task<Void, Never>?
    @ObservationIgnored private var hostTask: Task<Void, Never>?
    @ObservationIgnored private var jobsTask: Task<Void, Never>?
    /// Remote jobs at the last look, so a job that just failed or finished a long run says so once.
    /// Nil until the first look.
    @ObservationIgnored private var lastJobs: [RemoteJob]?
    @ObservationIgnored private var cacheTask: Task<Void, Never>?
    /// Bumped on forget so a save already on its way can't write the old state back.
    @ObservationIgnored private var cacheEpoch = 0
    @ObservationIgnored private var lastHistoryAt = Date.distantPast
    @ObservationIgnored private var wasReachable = false
    /// The saved state has been loaded (or there was none), so widgets may be written from the store.
    @ObservationIgnored private(set) var storeReady = false
    @ObservationIgnored private var reachableWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// The requests open at the last store change, so one answered elsewhere also leaves Notification Center.
    @ObservationIgnored private var openAttention: Set<AttentionID> = []

    init(record: PairedComputer, link: any MacLink, app: AppModel, demo: Bool) {
        id = record.id
        self.record = record
        self.link = link
        self.app = app
        isDemo = demo
        let cache = StateCache(computerID: record.id)
        self.cache = cache
        cacheWriter = StateCacheWriter(cache: cache)
    }

    /// Loads the saved copy and starts following the store. Called once, right after init.
    func start() {
        if isDemo {
            history = DemoData.history(pc: id == DemoBackend.pcID)
            storeReady = true
        } else {
            loadCache()
        }
        watch()
    }

    func update(record new: PairedComputer) {
        if new != record { record = new }
    }

    /// True once the store holds something worth showing on the widgets.
    var glanceReady: Bool { storeReady || link.hasLiveSnapshot }

    // MARK: Lifecycle

    /// The saved state, decoded off the main actor after launch. Skipped if the computer's own
    /// snapshot got there first.
    private func loadCache() {
        storeReady = false
        let cache = cache, link = link
        Task { [weak self] in
            let entry = await Task.detached { cache.load() }.value
            guard let self else { return }
            if let entry, !link.hasLiveSnapshot, !link.isReachable {
                link.store.apply(.snapshot(entry.state))
                if self.lastSeen == nil { self.lastSeen = entry.savedAt }
            }
            self.storeReady = true
            self.storeChanged()
        }
    }

    /// Two observations: what the screens list (and the cache keeps), and the system snapshot, which
    /// ticks every few seconds and only feeds the status page's history.
    private func watch() {
        let store = link.store, link = link
        watchTask = Task { [weak self] in
            let changes = Observations { () -> Bool in
                _ = store.projects; _ = store.sessions; _ = store.attention; _ = store.proposals
                _ = store.accounts; _ = store.harnesses; _ = link.hasLiveSnapshot
                return link.isReachable
            }
            for await _ in changes { self?.storeChanged() }
        }
        systemTask = Task { [weak self] in
            let ticks = Observations { () -> SystemSnapshot? in store.system }
            for await system in ticks { self?.systemChanged(system) }
        }
        // What the computer says it runs (`FullState.host`): keeps the glyph right for a computer
        // paired from an older code.
        hostTask = Task { [weak self] in
            let hosts = Observations { () -> String? in store.host?.os }
            for await os in hosts { if let os { self?.app?.computerReportedPlatform(self, os) } }
        }
        jobsTask = Task { [weak self] in
            let jobs = Observations { () -> [RemoteJob] in store.remoteJobs }
            for await list in jobs { self?.remoteJobsChanged(list) }
        }
    }

    /// Posts a notification for each job that failed or finished a long run since the last look, unless
    /// this computer's notifications are off. A computer that also pushes them should use the collapse id
    /// `RemoteJobNotices.notificationID`, so the two replace each other instead of showing twice.
    private func remoteJobsChanged(_ jobs: [RemoteJob]) {
        let notices = RemoteJobNotices.notices(previous: lastJobs, current: jobs, now: .now,
                                               project: { [store] id in store.projects.first { $0.id == id }?.name },
                                               agent: { [store] id in store.session(id)?.title })
        lastJobs = jobs
        guard !isDemo, notificationsOn, !notices.isEmpty else { return }
        let computerID = id, computerName = name
        Task {
            for n in notices { await RemoteJobNotices.post(n, computerID: computerID, computerName: computerName) }
        }
    }

    private func storeChanged() {
        clearAnsweredNotifications()
        let reachable = link.isReachable
        if reachable != wasReachable {
            wasReachable = reachable
            if reachable { app?.computerBecameReachable(self) } else { lastSeen = .now }
        }
        if reachable {
            let waiters = reachableWaiters
            reachableWaiters = [:]
            for (_, c) in waiters { c.resume(returning: true) }
            lastSeen = .now
            if link.hasLiveSnapshot { scheduleCacheSave() }
        }
        app?.computerChanged(self)
    }

    /// A request answered on the computer, in the terminal or on another phone takes its notification
    /// with it. The computer also sends a background push for this; this covers a push that never came.
    private func clearAnsweredNotifications() {
        let open = Set(store.attention.map(\.id))
        let answered = openAttention.subtracting(open)
        openAttention = open
        guard !answered.isEmpty, !isDemo else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(answered))
    }

    private func systemChanged(_ system: SystemSnapshot?) {
        guard link.isReachable, let system else { return }
        if system.timestamp.timeIntervalSince(lastHistoryAt) >= 5 {
            lastHistoryAt = system.timestamp
            history.append(system)
            let cutoff = system.timestamp.addingTimeInterval(-15 * 60)
            history.removeAll { $0.timestamp < cutoff }
        }
        app?.computerSystemTicked(self)
    }

    private func scheduleCacheSave() {
        guard !isDemo, cacheTask == nil else { return }
        cacheTask = Task { [weak self] in
            try? await Task.sleep(for: AppModel.cacheSaveDelay)
            guard !Task.isCancelled, let self else { return }
            self.cacheTask = nil
            await self.saveCache()
        }
    }

    /// Hands a copy of the state to the writer, which encodes and writes it off the main actor.
    /// Only state that came from the computer in this run is saved.
    func saveCache() async {
        cacheTask?.cancel(); cacheTask = nil
        guard !isDemo, link.hasLiveSnapshot else { return }
        let store = link.store
        let state = FullState(projects: store.projects, accounts: store.accounts, sessions: store.sessions,
                              attention: store.attention, harnesses: store.harnesses, system: store.system, policy: store.policy,
                              host: store.host)
        let at = link.isReachable ? Date.now : (lastSeen ?? .now)
        await cacheWriter.save(state, at: at, epoch: cacheEpoch)
    }

    /// Forgetting this computer: stop everything, drop the saved copy, ask the computer to forget
    /// this phone over the link that is still up, then close it for good.
    func tearDown(revoke: Bool) {
        watchTask?.cancel(); watchTask = nil
        systemTask?.cancel(); systemTask = nil
        hostTask?.cancel(); hostTask = nil
        jobsTask?.cancel(); jobsTask = nil
        cacheTask?.cancel(); cacheTask = nil
        cacheEpoch += 1
        let writer = cacheWriter, epoch = cacheEpoch
        Task { await writer.clear(epoch: epoch) }
        for (_, c) in reachableWaiters { c.resume(returning: false) }
        reachableWaiters = [:]
        let old = link
        Task {
            if revoke { await old.revokeSelf() }
            old.disconnect()
            old.shutdown()
        }
    }

    // MARK: Derived

    struct NeedsYou: Identifiable {
        var attention: Attention
        var session: Session
        var id: String { attention.id }
    }

    /// Permission and question items, oldest first.
    var needsYou: [NeedsYou] {
        store.attention
            .filter { $0.kind == .permission || $0.kind == .question }
            .compactMap { a in store.session(a.sessionID).map { NeedsYou(attention: a, session: $0) } }
            .sorted { $0.attention.createdAt < $1.attention.createdAt }
    }

    /// Open proposals waiting on the owner's decision (agent spawns, new work, shipping, instruction
    /// edits), oldest first. Notices only report something and stay in the Inbox.
    var pendingProposals: [Proposal] {
        store.proposals.filter { $0.state == .open && $0.kind != .notice }.sorted { $0.createdAt < $1.createdAt }
    }

    /// Every open proposal, notices included, newest first (the Inbox).
    var openProposals: [Proposal] {
        store.proposals.filter { $0.state == .open }.sorted { $0.createdAt > $1.createdAt }
    }

    /// What the Inbox badge counts for this computer.
    var inboxCount: Int { store.attention.count + openProposals.count }

    /// "your Mac", "your PC": for sentences about this computer when its name would read oddly.
    var kindWord: String {
        switch kind {
        case .mac: "Mac"
        case .windows: "PC"
        case .linux: "computer"
        }
    }

    // MARK: Build computers

    /// Build computers from the last `buildHosts` reply, for a daemon that answers it but has not put
    /// them in its snapshot. The store's list wins when it has any.
    private(set) var repliedBuildHosts: [BuildHostState] = []
    /// Why build computers can't be shown, from the last ask. Nil: fine, or not asked yet.
    private(set) var buildsNote: String?

    var buildHosts: [BuildHostState] { store.buildHosts.isEmpty ? repliedBuildHosts : store.buildHosts }

    /// Asks for the build computers, so a computer that can't send builds anywhere says so.
    func refreshBuilds() async {
        guard link.isReachable else { return }
        do {
            let hosts = try await store.request(.buildHosts(refresh: nil), as: [BuildHostState].self, timeout: .seconds(10))
            repliedBuildHosts = hosts
            buildsNote = nil
        } catch let error as ClientStore.RequestError {
            buildsNote = Self.buildsNote(error.message)
        } catch {
            buildsNote = nil
        }
    }

    /// The daemon's own words when it has them ("Remote builds are not available yet."); a daemon
    /// too old to know the command times out or calls it malformed.
    nonisolated static func buildsNote(_ message: String) -> String {
        let m = message.lowercased()
        if m.contains("did not answer") || m.contains("malformed") || m.contains("unknown command") {
            return "Remote builds are not available on this computer yet."
        }
        return message
    }

    /// Cancels a remote job. A watch-only iPhone is refused by the computer; that reads as a hint.
    @discardableResult
    func cancelRemoteJob(_ job: RemoteJob) async -> Bool {
        guard await Biometrics.authenticate(reason: "Cancel \(job.label) on \(job.host)") else { return false }
        do {
            _ = try await store.request(.cancelRemoteJob(jobID: job.id), timeout: .seconds(15))
            Haptics.tap()
            return true
        } catch let error as ClientStore.RequestError where error.message.lowercased().contains("read-only") {
            Haptics.error()
            show("This iPhone can only watch \(name). To cancel builds from it, allow it to act in JoinerCode on the computer, under Devices.")
            return false
        } catch {
            Haptics.error()
            show(error.localizedDescription)
            return false
        }
    }

    // MARK: Actions

    private func show(_ message: String) { app?.show(message) }

    /// Sends an answer. Anything that isn't the deny option, on a permission that is not low risk,
    /// asks for Face ID first ("Yes, don't ask again" included).
    @discardableResult
    func answer(_ a: Attention, option: AttentionOption?, text: String? = nil) async -> Bool {
        let allowing = option.map { a.isAllowing($0) } ?? false
        let isDeny = option.map { $0.id == a.denyOption?.id } ?? false
        if a.kind == .permission, allowing, a.risk != .low {
            guard await Biometrics.authenticate(reason: "Allow this command on \(name)") else { return false }
        }
        do {
            _ = try await store.request(.answer(attentionID: a.id, version: a.version, optionID: option?.id, text: text),
                                        timeout: .seconds(15))
            if isDeny { Haptics.warning() } else { Haptics.success() }
            return true
        } catch let error as ClientStore.RequestError where AppModel.answeredElsewhere(error.message) {
            // First answer wins: the computer, the terminal or another phone got there first.
            Haptics.tap()
            show("Already answered on \(name) or another device.")
            return true
        } catch {
            Haptics.error()
            show(error.localizedDescription)
            return false
        }
    }

    /// Approves or dismisses a proposal. Starting its agents can take a while, so a slow answer after
    /// an approval is reported as still starting rather than as a failure.
    @discardableResult
    func resolve(_ p: Proposal, approve: Bool) async -> Bool {
        if approve, !AppModel.approvesWithOneTap(p) {
            let reason = p.kind == .ship ? "Ship this work from \(name)" : "Approve this change on \(name)"
            guard await Biometrics.authenticate(reason: reason) else { return false }
        }
        do {
            _ = try await store.request(.resolveProposal(id: p.id, approve: approve), timeout: .seconds(45))
            if approve { Haptics.success() } else { Haptics.tap() }
            return true
        } catch let error as ClientStore.RequestError where approve && error.message == "The daemon did not answer in time." {
            show("Approved. \(name) is still starting it.")
            return true
        } catch {
            Haptics.error()
            show(error.localizedDescription)
            return false
        }
    }

    func sendMessage(_ text: String, to sessionID: SessionID) async -> Bool {
        do {
            _ = try await store.request(.message(sessionID: sessionID, text: text), timeout: .seconds(15))
            Haptics.tap()
            return true
        } catch {
            show(error.localizedDescription)
            return false
        }
    }

    /// Sends a command and shows its error, if any. `secured` asks for Face ID first.
    @discardableResult
    func run(_ command: Command, secured: String? = nil) async -> Bool {
        if let secured, !(await Biometrics.authenticate(reason: secured)) { return false }
        do {
            _ = try await store.request(command, timeout: .seconds(20))
            return true
        } catch {
            show(error.localizedDescription)
            return false
        }
    }

    func startSession(_ request: NewSessionRequest) async -> SessionID? {
        struct Created: Decodable { var sessionID: String }
        do {
            let created = try await store.request(.newSession(request), as: Created.self, timeout: .seconds(30))
            return created.sessionID
        } catch {
            show(error.localizedDescription)
            return nil
        }
    }

    /// Pull to refresh: drop the connection and open it again.
    func reconnect() async {
        link.disconnect()
        link.connect()
        _ = await waitUntilReachable(timeout: .seconds(6))
    }

    func waitUntilReachable(timeout: Duration) async -> Bool {
        if link.isReachable { return true }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.reachableWaiters.removeValue(forKey: id)?.resume(returning: false)
        }
        let result = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            reachableWaiters[id] = c
        }
        timer.cancel()
        return result
    }
}

extension ComputerPlatform {
    /// The glyph beside a computer's name.
    var symbol: String {
        switch self {
        case .mac: "macmini"
        case .windows: "pc"
        case .linux: "server.rack"
        }
    }
}

// MARK: Remote job notices

/// A notification a remote job raises when it fails or a long one finishes. Same rules as the Mac's
/// Builds page (`JoinerMacUI/BuildsModel.swift`), worded for a phone that may have several computers.
struct RemoteJobNotice: Equatable, Sendable {
    var jobID: String
    var sessionID: SessionID?
    var failed: Bool
    var title: String
    var body: String
}

enum RemoteJobNotices {
    /// A job that runs at least this long says when it finishes.
    static let longSeconds: TimeInterval = 300
    /// A job that ended longer ago than this says nothing when the phone first hears of it (an old list
    /// arriving after a long time away).
    static let staleSeconds: TimeInterval = 3600

    /// Notices for jobs that finished between `previous` and `current`. Nil `previous` is the first look:
    /// jobs that ended before it say nothing. Cancelled jobs say nothing either: someone chose that.
    static func notices(previous: [RemoteJob]?, current: [RemoteJob], now: Date,
                        project: (ProjectID) -> String?, agent: (SessionID) -> String?) -> [RemoteJobNotice] {
        guard let previous else { return [] }
        let before = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [RemoteJobNotice] = []
        for j in current where j.phase.isFinished {
            if let old = before[j.id], old.phase.isFinished { continue }
            if let ended = j.endedAt, now.timeIntervalSince(ended) > staleSeconds { continue }
            let place = [j.projectID.flatMap(project), j.sessionID.flatMap(agent) ?? j.sessionTitle]
                .compactMap { $0 }.joined(separator: " · ")
            let lead = place.isEmpty ? "" : place + ": "
            switch j.phase {
            case .failed, .timedOut:
                let head = j.phase == .timedOut ? "\(j.label) timed out"
                    : "\(j.label) failed" + (j.exitCode.map { " (exit \($0))" } ?? "")
                let last = j.error ?? lastLine(j.tail)
                out.append(RemoteJobNotice(jobID: j.id, sessionID: j.sessionID, failed: true,
                                           title: "Build failed on \(j.host)",
                                           body: lead + [head, last].compactMap { $0 }.joined(separator: ": ")))
            case .succeeded:
                guard let ended = j.endedAt else { continue }
                let took = ended.timeIntervalSince(j.startedAt ?? j.queuedAt)
                guard took >= longSeconds else { continue }
                out.append(RemoteJobNotice(jobID: j.id, sessionID: j.sessionID, failed: false,
                                           title: "Build finished on \(j.host)",
                                           body: lead + "\(j.label) succeeded after \(duration(took))"))
            default: continue
            }
        }
        return out
    }

    /// "45s", "2m 14s", "1h 4m".
    static func duration(_ seconds: TimeInterval) -> String {
        let n = max(0, Int(seconds.rounded()))
        if n < 60 { return "\(n)s" }
        if n < 3600 { return n % 60 == 0 ? "\(n / 60)m" : "\(n / 60)m \(n % 60)s" }
        return "\(n / 3600)h \(n % 3600 / 60)m"
    }

    static func lastLine(_ tail: String?) -> String? {
        tail?.split(whereSeparator: \.isNewline).last.map { String($0.trimmingCharacters(in: .whitespaces).prefix(160)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    /// "Building on mini", "Copying to mini": the agent screen's words for a job in flight.
    static func stripText(_ j: RemoteJob) -> String {
        switch j.phase {
        case .queued: "Waiting for \(j.host)"
        case .syncing: "Copying to \(j.host)"
        case .pulling: "Bringing back from \(j.host)"
        default: "Building on \(j.host)"
        }
    }

    /// The newest unfinished job an agent started, if any (`jobs` is newest first).
    static func live(for session: SessionID, in jobs: [RemoteJob]) -> RemoteJob? {
        jobs.first { $0.sessionID == session && !$0.phase.isFinished }
    }

    /// The identifier a job's notification uses: one per job, so a repeat replaces it.
    static func notificationID(_ jobID: String) -> String { "remote-job-\(jobID)" }

    /// Posts one notice. With several computers paired, the computer's name leads the body. Tapping it
    /// opens the agent that ran the job (`AppDelegate` reads `remoteJob`, `session` and `computer`).
    static func post(_ n: RemoteJobNotice, computerID: String, computerName: String) async {
        let content = UNMutableNotificationContent()
        content.title = n.title
        content.body = n.body
        content.threadIdentifier = "remote-jobs-\(computerID)"
        content.categoryIdentifier = n.failed ? NotificationIDs.error : NotificationIDs.done
        content.sound = n.failed ? .default : nil
        content.interruptionLevel = n.failed ? .active : .passive
        var info: [String: String] = ["remoteJob": n.jobID, "computer": computerID]
        if let s = n.sessionID { info["session"] = s }
        content.userInfo = info
        if !computerName.isEmpty { content.subtitle = computerName }
        let request = UNNotificationRequest(identifier: notificationID(n.jobID), content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            AppLog.push.error("Posting a remote job notification failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
