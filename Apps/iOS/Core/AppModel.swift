import SwiftUI
import Observation
import UserNotifications
import os
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// The phone's three tabs, in order: Inbox, Agents, Settings. The computer's page lives under
/// Settings > Computers. The raw value is what `lastTab` stores.
enum AppTab: String, Hashable { case inbox, agents, showcase, settings }

struct SheetItem: Identifiable, Hashable { let id: String }

/// An agent screen on the Agents stack: which computer it runs on and which session.
struct AgentRoute: Hashable {
    var computerID: String
    var sessionID: SessionID
}

/// A page of the Agents tab: one per computer, then "Add computer".
enum ComputerPage: Hashable {
    case computer(String)
    case add
}

/// The one sheet the root shows. A single value, so a notification tap replaces whatever is open
/// instead of colliding with it. Sheets about a computer carry its id.
enum ActiveSheet: Identifiable, Hashable {
    case approval(computer: String, AttentionID)
    /// An owner approval the coordinator or an agent proposed (starting agents, shipping, an edit).
    case proposal(computer: String, ProposalID)
    case newAgent(computer: String)
    case addProject(computer: String)
    /// Pairing another computer.
    case addComputer
    /// Tailscale sign-in. Derived from `Tailnet`, never stored in `activeSheet`.
    case signIn(URL)

    var id: String {
        switch self {
        case .approval(let c, let id): "approval-\(c)-\(id)"
        case .proposal(let c, let id): "proposal-\(c)-\(id)"
        case .newAgent(let c): "new-agent-\(c)"
        case .addProject(let c): "add-project-\(c)"
        case .addComputer: "add-computer"
        case .signIn(let url): "sign-in-\(url.absoluteString)"
        }
    }

    var computerID: String? {
        switch self {
        case .approval(let c, _), .proposal(let c, _), .newAgent(let c), .addProject(let c): c
        case .addComputer, .signIn: nil
        }
    }
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    // MARK: State
    /// Every paired computer, in the owner's order. All are connected while the app is in front.
    private(set) var computers: [Computer] = []
    /// The tab on screen. Remembered, so the app comes back on the last tab used unless something
    /// waits in the Inbox.
    var selectedTab: AppTab = .agents {
        didSet { if selectedTab != oldValue { UserDefaults.standard.set(selectedTab.rawValue, forKey: Self.lastTabKey) } }
    }
    static let lastTabKey = "lastTab"
    var homePath: [AgentRoute] = []
    /// The computer whose page the Agents and computer tabs show (and New Agent starts on).
    private(set) var currentID: String?
    /// The Agents tab is on its last page, "Add computer".
    private(set) var onAddPage = false
    /// Demo only: `-demoSubagent list|<subagent id>` opens the subagent list (and that subagent) for screenshots.
    var demoSubagent: String?
    /// The New Agent, Add Project, Add computer or approval sheet on screen.
    private(set) var activeSheet: ActiveSheet?
    /// Set while locked (a notification tap); opens once Face ID passes.
    @ObservationIgnored private var pendingSheet: ActiveSheet?
    /// The sign-in page closed with Not now. It comes back on the next launch.
    private(set) var dismissedSignIn: URL?
    /// The project New Agent opens on (set by Add Project).
    var newAgentProject: ProjectID?
    /// New Agent opens with Coordinator chosen (the + menu's New Coordinator). Read once on appear.
    var newAgentCoordinator = false

    /// What the root's sheet shows: the active sheet, else the Tailscale sign-in when it's needed.
    var presentedSheet: ActiveSheet? {
        if let activeSheet { return activeSheet }
        if !isDemo, let signIn = Tailnet.shared.signInURL, signIn.url != dismissedSignIn { return .signIn(signIn.url) }
        return nil
    }

    /// Shows a sheet now, or after unlocking: nothing opens over the lock.
    func present(_ sheet: ActiveSheet) {
        if isLocked { pendingSheet = sheet } else { activeSheet = sheet }
    }

    /// Closes the sheet if it is still the one on screen.
    func dismiss(_ sheet: ActiveSheet) {
        if activeSheet == sheet { activeSheet = nil }
    }

    /// The root's sheet went away (swiped down or dismissed by the sheet itself).
    func sheetClosed() {
        if activeSheet != nil { activeSheet = nil }
        else if case .signIn(let url)? = presentedSheet { dismissedSignIn = url }
    }

    func dismissSignIn() {
        if case .signIn(let url)? = presentedSheet { dismissedSignIn = url }
    }

    /// Opens the request sheet for one attention on one computer.
    func presentApproval(_ attentionID: AttentionID, on computerID: String?) {
        guard let c = computer(computerID) else { return }
        present(.approval(computer: c.id, attentionID))
    }

    /// Opens New Agent on a computer (its page's computer when nil).
    func newAgent(on computerID: String? = nil, coordinator: Bool = false) {
        guard let c = computer(computerID) else { return }
        if coordinator { newAgentCoordinator = true }
        present(.newAgent(computer: c.id))
    }

    func addProject(on computerID: String? = nil) {
        guard let c = computer(computerID) else { return }
        present(.addProject(computer: c.id))
    }

    func addComputer() { present(.addComputer) }

    /// Opens New Agent on a project, e.g. the one just added.
    func startAgent(in project: ProjectID, on computerID: String?) {
        newAgentProject = project
        let id = computer(computerID)?.id
        Task { @MainActor in
            // After the Add Project sheet has gone.
            try? await Task.sleep(for: .milliseconds(450))
            newAgent(on: id)
        }
    }

    /// Shows an agent's screen on the Agents tab, on its computer's page.
    func openAgent(_ sessionID: SessionID, on computerID: String?) {
        guard let c = computer(computerID) else { return }
        selectedTab = .agents
        select(c.id)
        homePath = [AgentRoute(computerID: c.id, sessionID: sessionID)]
    }

    var banner: String?
    private(set) var isLocked = false
    private(set) var notificationsAllowed = false
    /// False when the iPhone has no passcode, so Face ID can't be asked for.
    private(set) var canAuthenticate = true

    @ObservationIgnored let isDemo: Bool
    @ObservationIgnored private let backend: AppBackend
    @ObservationIgnored private let glance = GlanceWriter()
    @ObservationIgnored private let runningActivity = RunningActivityController()
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    /// The APNs token to keep registered with each computer. Sent on every reconnect and on change.
    @ObservationIgnored private var pushToken: Data?
    @ObservationIgnored private var lastGlanceSystemAt = Date.distantPast
    @ObservationIgnored private(set) var background = false
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var unlocking = false
    @ObservationIgnored private var promptedSinceBackground = false
    /// The owner's list as last saved. Settings edits go through it.
    @ObservationIgnored private var list = PairedComputerList()

    /// Quick trips away (copying a command, answering a text) don't ask for Face ID again.
    static let relockAfter: TimeInterval = 30
    /// The saved copy only has to survive a relaunch; it is also written when the app leaves.
    static let cacheSaveDelay: Duration = .seconds(20)

    var faceIDOnOpen: Bool {
        get { UserDefaults.standard.object(forKey: "faceIDOnOpen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "faceIDOnOpen") }
    }

    /// Face ID on open is on and the iPhone can ask for it. Without a passcode nothing could unlock.
    var lockEnabled: Bool { faceIDOnOpen && canAuthenticate }

    var isPaired: Bool { !computers.isEmpty }

    /// The computer on the current page; the first one when none was picked.
    var current: Computer? {
        computers.first { $0.id == currentID } ?? computers.first
    }

    /// That computer, or the current one for nil. Nil when the id is not (or no longer) paired.
    func computer(_ id: String?) -> Computer? {
        guard let id else { return current }
        return computers.first { $0.id == id }
    }

    /// The Agents tab's page, as a binding for its pager.
    var agentsPage: ComputerPage {
        get { onAddPage ? .add : .computer(current?.id ?? "") }
        set {
            switch newValue {
            case .add: if !onAddPage { onAddPage = true }
            case .computer(let id): select(id)
            }
        }
    }

    func select(_ id: String) {
        if onAddPage { onAddPage = false }
        if currentID != id, computers.contains(where: { $0.id == id }) { currentID = id }
    }

    /// Everything waiting across every computer: the Inbox badge.
    var inboxTotal: Int { computers.reduce(0) { $0 + $1.inboxCount } }

    init(demo: Bool = ProcessInfo.processInfo.arguments.contains("-demo")) {
        isDemo = demo
        backend = demo ? DemoBackend() : LiveBackend()
        let canAuth = demo || Biometrics.canAuthenticate
        canAuthenticate = canAuth
        // A notification action can launch the app straight into the background.
        background = !demo && UIApplication.shared.applicationState == .background
        isLocked = !demo && canAuth && (UserDefaults.standard.object(forKey: "faceIDOnOpen") as? Bool ?? true)
        list = backend.loadComputers()
        if backend.migratedFromSingleRecord, let only = list.computers.first {
            StateCache.adoptLegacyFile(for: only.id)
        }
        currentID = UserDefaults.standard.string(forKey: "currentComputer")
        reconcile(connectNew: false)
        // Opens on the Inbox when something waits (from the saved state), else on the last tab used.
        let saved = UserDefaults.standard.string(forKey: Self.lastTabKey).flatMap(AppTab.init(rawValue:)) ?? .agents
        selectedTab = inboxTotal > 0 ? .inbox : saved
        if demo { applyDemoLaunchOptions() }
    }

    /// Demo only, for screenshots: `-demoTab inbox|agents|showcase|settings` (`mac` opens Settings), `-demoComputer pc|add` and `-demoOpen <sessionID>`.
    private func applyDemoLaunchOptions() {
        let d = UserDefaults.standard
        switch d.string(forKey: "demoTab") {
        case "inbox": selectedTab = .inbox
        case "agents": selectedTab = .agents
        case "showcase": selectedTab = .showcase
        case "mac", "settings": selectedTab = .settings
        default: break
        }
        switch d.string(forKey: "demoComputer") {
        case "pc": select(DemoBackend.pcID)
        case "add": onAddPage = true
        case let id?: select(id)
        case nil: select(DemoBackend.macID)
        }
        if let id = d.string(forKey: "demoOpen") { openAgent(id, on: current?.id) }
        demoSubagent = d.string(forKey: "demoSubagent")
    }

    // MARK: Showcase

    /// When each computer's Showcase was last on screen, for the tab's badge.
    private(set) var showcaseSeen: [String: Date] = [:]

    var hasNewShowcase: Bool {
        computers.contains { ShowcaseLogic.hasNew(latest: $0.store.latestPageAt, seen: showcaseSeen[$0.id]) }
    }

    /// The Showcase is on screen: everything saved so far is seen.
    func markShowcaseSeen() {
        for c in computers {
            guard let date = ShowcaseLogic.seenDate(latest: c.store.latestPageAt, seen: showcaseSeen[c.id]), date != showcaseSeen[c.id] else { continue }
            setShowcaseSeen(c.id, date)
        }
    }

    /// The first time a computer's state is known here, what it already keeps isn't news.
    func startShowcaseSeen() {
        for c in computers where showcaseSeen[c.id] == nil {
            if let stored = ShowcaseSeen.date(c.id) { showcaseSeen[c.id] = stored }
            else if c.link.hasLiveSnapshot {
                // No save time: nothing saved yet, or a computer too old to say, whose pages aren't news either.
                let none = c.store.daemonFeatures.contains(DaemonFeature.showcase) ? Date(timeIntervalSince1970: 1) : .now
                setShowcaseSeen(c.id, c.store.latestPageAt ?? none)
            }
        }
    }

    private func setShowcaseSeen(_ id: String, _ date: Date) {
        showcaseSeen[id] = date
        ShowcaseSeen.set(id, to: date)
    }

    // MARK: Computers

    /// Makes `computers` match `list`: keeps a computer whose pairing is unchanged, makes a new link for
    /// one that is new or was paired again, and closes the links of computers no longer listed.
    private func reconcile(connectNew: Bool) {
        var next: [Computer] = []
        for record in list.computers {
            if let existing = computers.first(where: { $0.id == record.id }),
               existing.record.mac == record.mac, existing.record.keyAccount == record.keyAccount {
                existing.update(record: record)
                next.append(existing)
                continue
            }
            // Paired again: the computer keeps the old device until it is told to forget it.
            computers.first { $0.id == record.id }?.tearDown(revoke: true)
            let c = Computer(record: record, link: backend.makeLink(for: record), app: self, demo: isDemo)
            next.append(c)
            c.start()
            if connectNew { c.link.connect() }
        }
        let kept = Set(list.ids)
        for old in computers where !kept.contains(old.id) { old.tearDown(revoke: false) }
        computers = next
        if let currentID, !kept.contains(currentID) { self.currentID = nil }
        if computers.isEmpty { homePath = [] }
        publishGlance()
    }

    private func saveList() {
        backend.saveComputers(list)
    }

    var pairing: PairingFlow { backend.pairing }

    /// Pairing succeeded (the record is saved): show that computer's page.
    func pairingFinished(computerID: String?) {
        list = backend.loadComputers()
        reconcile(connectNew: !background)
        if let computerID {
            select(computerID)
            UserDefaults.standard.set(computerID, forKey: "currentComputer")
        }
        dismiss(.addComputer)
        selectedTab = .agents
    }

    /// Forgets one computer: its record, its device key and its saved state. Other computers are
    /// untouched. The computer is asked to forget this phone if it can be reached.
    func forget(_ computerID: String) {
        guard let record = list.remove(computerID) else { return }
        saveList()
        backend.forgetKey(of: record)
        if let c = computers.first(where: { $0.id == computerID }) {
            c.tearDown(revoke: true)
            computers.removeAll { $0.id == computerID }
        }
        homePath.removeAll { $0.computerID == computerID }
        if activeSheet?.computerID == computerID { activeSheet = nil }
        if pendingSheet?.computerID == computerID { pendingSheet = nil }
        if currentID == computerID { currentID = nil }
        if computers.isEmpty {
            homePath = []; activeSheet = nil; pendingSheet = nil; onAddPage = false
            glance.clear()
        } else {
            publishGlance()
        }
    }

    func rename(_ computerID: String, to name: String?) {
        let before = list
        list.rename(computerID, to: name)
        guard list != before else { return }
        saveList()
        syncRecords()
        publishGlance()
    }

    func moveComputers(fromOffsets source: IndexSet, toOffset destination: Int) {
        list.move(fromOffsets: source, toOffset: destination)
        saveList()
        let order = list.ids
        computers.sort { (order.firstIndex(of: $0.id) ?? .max) < (order.firstIndex(of: $1.id) ?? .max) }
        publishGlance()
    }

    /// Notifications on or off for one computer. Off sends an empty push token, which tells the
    /// computer to forget this phone's token; pushes from an older computer still come, and the
    /// notification extension delivers them quietly.
    func setNotifications(_ computerID: String, _ on: Bool) {
        list.setNotifications(computerID, on)
        saveList()
        syncRecords()
        guard let c = computer(computerID), c.isReachable else { return }
        if on {
            if let token = pushToken { sendPushToken(token, over: c) }
        } else {
            sendPushToken(Data(), over: c)
        }
    }

    /// The computer said what it runs. Saved only when that changes what the phone knew.
    func computerReportedPlatform(_ c: Computer?, _ os: String) {
        guard let c, !isDemo, list.setPlatform(c.id, os) else { return }
        saveList()
        syncRecords()
    }

    private func syncRecords() {
        for c in computers { if let r = list[id: c.id] { c.update(record: r) } }
    }

    // MARK: Called by computers

    func computerBecameReachable(_ c: Computer) {
        if c.notificationsOn {
            if let token = pushToken { sendPushToken(token, over: c) }
        } else {
            // Off: ask the computer to forget this phone's token (an empty token). A computer too old
            // to understand that keeps pushing, and the notification extension delivers them quietly.
            sendPushToken(Data(), over: c)
        }
    }

    func computerChanged(_ c: Computer) {
        publishGlance()
    }

    /// The widgets' computer stats are coarse; once a minute is plenty.
    func computerSystemTicked(_ c: Computer) {
        guard !isDemo, c.storeReady, Date().timeIntervalSince(lastGlanceSystemAt) >= 60 else { return }
        lastGlanceSystemAt = .now
        publishGlance()
    }

    /// Widgets follow what the app sees; while backgrounded the computers' pushes do.
    private func publishGlance(live: Bool? = nil) {
        guard !isDemo else { return }
        let parts = computers.filter(\.glanceReady).map { c in
            GlanceWriter.part(link: c.link, name: c.name, live: live ?? (c.isReachable && !background))
        }
        glance.update(parts)
        // The Live Activity follows the app too; the app can't refresh it once it is suspended, so it goes stale on its own.
        if !parts.isEmpty { runningActivity.update(GlanceWriter.merge(parts)) }
    }

    private func sendPushToken(_ token: Data, over c: Computer) {
        let link = c.link
        Task {
            do {
                try await link.registerPush(token: token)
            } catch {
                AppLog.push.error("Sending the push token failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func pushTokenReceived(_ token: Data) {
        let changed = token != pushToken
        pushToken = token
        // Not reachable yet: it goes out when the link comes up.
        guard changed else { return }
        for c in computers where c.isReachable && c.notificationsOn { sendPushToken(token, over: c) }
    }

    // MARK: Scene

    func sceneBecameActive() {
        background = false
        canAuthenticate = isDemo || Biometrics.canAuthenticate
        if !lockEnabled {
            setUnlocked()
        } else if isLocked, let away = backgroundedAt, Date().timeIntervalSince(away) < Self.relockAfter {
            // Locked on the way out; a quick trip back doesn't ask again.
            setUnlocked()
        }
        backgroundedAt = nil
        if !isDemo, isPaired, faceIDOnOpen, !canAuthenticate, !UserDefaults.standard.bool(forKey: "noPasscodeNoticeShown") {
            UserDefaults.standard.set(true, forKey: "noPasscodeNoticeShown")
            show("This iPhone has no passcode, so JoinerCode opens without Face ID.")
        }
        for c in computers { c.link.connect() }
        // Tokens wait for each link: `computerBecameReachable` sends them once it's up.
        Task {
            let status = await Notifications.authorizationStatus()
            notificationsAllowed = status == .authorized || status == .provisional
            if notificationsAllowed { UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    func sceneEnteredBackground() {
        background = true
        // Lock now rather than on return, so the content never shows for a frame before the cover
        // comes back. A return within `relockAfter` unlocks without Face ID.
        if !isLocked { backgroundedAt = .now }
        promptedSinceBackground = false
        if isPaired, lockEnabled { isLocked = true }
        if let id = current?.id { UserDefaults.standard.set(id, forKey: "currentComputer") }
        if !isDemo, !computers.isEmpty {
            // Nothing updates the widgets from the stores after this, so they stop claiming live.
            publishGlance(live: false)
            glance.flush()
            let assertion = BackgroundAssertion("Save state")
            let all = computers
            Task {
                for c in all { await c.saveCache() }
                assertion.end()
            }
        }
        for c in computers { c.link.disconnect() }
    }

    func unlock() async {
        guard isLocked, !unlocking else { return }
        unlocking = true
        defer { unlocking = false }
        if lockEnabled {
            guard await Biometrics.authenticate(reason: "Unlock JoinerCode") else { return }
        }
        setUnlocked()
    }

    /// Face ID once per return from the background. The prompt itself makes the scene inactive and
    /// active again, so asking on every activation would loop after a cancel.
    func unlockOnOpen() async {
        guard isLocked, !promptedSinceBackground else { return }
        promptedSinceBackground = true
        await unlock()
    }

    private func setUnlocked() {
        isLocked = false
        if let pending = pendingSheet {
            pendingSheet = nil
            activeSheet = pending
        }
    }

    func refreshNotificationStatus() async {
        let status = await Notifications.authorizationStatus()
        notificationsAllowed = status == .authorized || status == .provisional
    }

    func enableNotifications() async {
        notificationsAllowed = await Notifications.requestAndRegister()
    }

    /// Starting agents and creating tasks are approved with one tap, from the app or the lock screen.
    /// Shipping a PR or editing an instruction file asks for Face ID and opens the app first.
    static func approvesWithOneTap(_ p: Proposal) -> Bool { p.kind == .idea || p.kind == .notice }

    // MARK: Actions

    func show(_ message: String) {
        banner = message
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.banner = nil }
        }
    }

    // MARK: Notification actions

    private enum AnswerOutcome {
        case sent
        case unreachable
        /// The computer had already resolved it, or it changed since the notification.
        case alreadyHandled
        case refused(String)
    }

    /// ClientStore's own failures, which mean the answer never got a reply from the computer.
    private static let transportFailures: Set<String> = ["The daemon did not answer in time.", "Lost the connection to the daemon."]

    /// The computer a notification came from: the id the extension stored, else the only one, else
    /// the current one (a push from before this version).
    private func computer(forNotification id: String?) -> Computer? {
        if let id { return computers.first { $0.id == id } }
        return computers.count == 1 ? computers.first : current
    }

    /// Handles a tap or an action button. Awaited by the notification callback, and covered by a
    /// background task, so iOS keeps the app running until the answer is sent and the result posted.
    func handleNotification(action: String, payload: NotificationPayload?, text: String?) async {
        guard let payload, let computer = computer(forNotification: payload.computerID) else { return }
        if UIApplication.shared.applicationState == .background { background = true }
        let isAllow = action == NotificationIDs.allow
        let isDeny = action == NotificationIDs.deny
        if action == UNNotificationDefaultActionIdentifier || action == NotificationIDs.open {
            openRequest(payload, on: computer)
            return
        }
        // High risk Allow needs the app and Face ID.
        if isAllow, payload.risk != .low {
            openRequest(payload, on: computer)
            await Notifications.post(title: "Open JoinerCode to approve", body: "\(payload.summary) needs Face ID.",
                                     id: "needs-open-\(payload.attentionID)")
            return
        }
        let optionID = isAllow ? payload.allowOptionID : (isDeny ? payload.denyOptionID : nil)
        if isAllow || isDeny, optionID == nil {
            // The computer didn't mark which option that is: open the request instead of guessing.
            openRequest(payload, on: computer)
            await Notifications.post(title: "Open JoinerCode to answer", body: payload.summary,
                                     id: "needs-open-\(payload.attentionID)")
            return
        }
        guard optionID != nil || text != nil else { return }

        let assertion = BackgroundAssertion("Answer an agent")
        defer { assertion.end() }
        switch await sendAnswer(over: computer, payload: payload, optionID: optionID, text: text) {
        case .sent:
            await Notifications.post(title: isDeny ? "Denied" : (text != nil ? "Sent" : "Allowed"), body: payload.summary)
        case .unreachable:
            await Notifications.post(title: "Couldn't reach \(computer.name)",
                                     body: "Check that it's on, then open JoinerCode to try again.")
        case .alreadyHandled:
            await Notifications.post(title: "Already answered",
                                     body: "\(payload.summary) was answered on \(computer.name) or another device.")
        case .refused(let reason):
            await Notifications.post(title: "Not sent", body: "\(payload.summary): \(reason)")
        }
        if UIApplication.shared.applicationState == .background { computer.link.disconnect() }
    }

    /// Approve or Dismiss on a proposal notification. Approve from the lock screen only for proposals
    /// marked one tap (starting agents, tasks); anything else, or a tap on the notification, opens it.
    func handleProposalNotification(action: String, payload: ProposalPayload) async {
        guard let computer = computer(forNotification: payload.computerID) else { return }
        if UIApplication.shared.applicationState == .background { background = true }
        let approve = action == NotificationIDs.approve
        let dismiss = action == NotificationIDs.dismiss
        guard (approve && payload.oneTap) || dismiss else {
            openProposal(payload.proposalID, on: computer.id)
            return
        }
        let assertion = BackgroundAssertion("Answer a proposal")
        defer { assertion.end() }
        computer.link.connect()
        if await computer.waitUntilReachable(timeout: .seconds(10)) {
            do {
                _ = try await computer.store.request(.resolveProposal(id: payload.proposalID, approve: approve), timeout: .seconds(25))
                await Notifications.post(title: approve ? "Approved" : "Dismissed", body: payload.summary)
            } catch let error as ClientStore.RequestError where !Self.transportFailures.contains(error.message) {
                if error.message.contains("not open") || error.message.contains("already being applied") {
                    await Notifications.post(title: "Already answered",
                                             body: "\(payload.summary) was answered on \(computer.name) or another device.")
                } else {
                    await Notifications.post(title: "Not done", body: "\(payload.summary): \(error.message)")
                }
            } catch {
                // Sent, but the computer took longer than iOS allows here (starting agents can).
                await Notifications.post(title: approve ? "Sent to \(computer.name)" : "Couldn't confirm",
                                         body: "Open JoinerCode to check \(payload.summary).")
            }
        } else {
            await Notifications.post(title: "Couldn't reach \(computer.name)",
                                     body: "Check that it's on, then open JoinerCode to try again.")
        }
        if UIApplication.shared.applicationState == .background { computer.link.disconnect() }
    }

    /// Shows a proposal on its own sheet, over the Agents list (after Face ID when locked).
    func openProposal(_ id: ProposalID, on computerID: String?) {
        guard let c = computer(computerID) else { return }
        selectedTab = .agents
        select(c.id)
        homePath = []
        present(.proposal(computer: c.id, id))
    }

    /// Opens the agent the notification is about, with its request on top (after Face ID when locked).
    private func openRequest(_ payload: NotificationPayload, on computer: Computer) {
        selectedTab = .agents
        select(computer.id)
        homePath = payload.sessionID.map { [AgentRoute(computerID: computer.id, sessionID: $0)] } ?? []
        present(.approval(computer: computer.id, payload.attentionID))
    }

    private func sendAnswer(over computer: Computer, payload: NotificationPayload, optionID: String?,
                            text: String?) async -> AnswerOutcome {
        computer.link.connect()
        guard await computer.waitUntilReachable(timeout: .seconds(10)) else { return .unreachable }
        do {
            _ = try await computer.store.request(
                .answer(attentionID: payload.attentionID, version: payload.version, optionID: optionID, text: text),
                timeout: .seconds(15))
            return .sent
        } catch let error as ClientStore.RequestError where !Self.transportFailures.contains(error.message) {
            return Self.answeredElsewhere(error.message) ? .alreadyHandled : .refused(error.message)
        } catch {
            return .unreachable
        }
    }

    /// The daemon says "already resolved", "stale answer" or "no longer open/on the agent's screen" when someone answered first.
    static func answeredElsewhere(_ message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("already resolved") || m.contains("stale")
            || m.contains("no longer open") || m.contains("no longer on")
    }
}
