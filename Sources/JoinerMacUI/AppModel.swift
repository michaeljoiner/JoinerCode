import SwiftUI
import AppKit
import Observation
import UniformTypeIdentifiers
import JoinerProtocol
import JoinerCore
import JoinerTerminal

public enum SidePanel: String, Sendable { case devices, browser, board, context, images, showcase }
/// What fills a project's main area. Agents is the default (tabs plus terminal).
public enum ProjectPage: String, Sendable { case agents, instructions, store, history }
/// What a session's area shows: its terminal, or (with Settings > Show changes) a read-only diff.
public enum SessionPane: String, Sendable { case terminal, reader, changes }
public enum Selection: Hashable, Sendable { case overview, usage, builds, project(ProjectID) }

/// Everything the window needs besides the store: selection, open panels, the launcher,
/// the browser and the notification bridge. The UI reads daemon state only from `store`.
@MainActor
@Observable
public final class AppModel {
    public static let shared = AppModel()

    public let store: ClientStore
    public let isDemo: Bool
    public let browser = BrowserController()
    public var previewSource: any DevicePreviewSource = PlaceholderDevicePreviewSource()
    /// Runs daemon tools and awaits their results (Devices, Store and Instructions screens).
    @ObservationIgnored let tools: TeeTransport
    /// Which Devices tab each project shows. ProjectView widens the panel for tabs other than Live.
    var deviceTabs: [ProjectID: DevicesTab] = [:]
    /// Devices whose screen is currently wider than tall (landscape, or a Duo open wide); the
    /// Devices panel gives them a wide tile.
    var wideDevices: Set<String> = []
    /// The screen box each device gets at 100%, once its picture has arrived (`DeviceFrame.screenSize`), so
    /// Fit leaves room for the real shape.
    var deviceScreens: [String: CGSize] = [:]
    /// Devices shown in their own window (DeviceWindow); the panel shows a placeholder for them.
    var poppedDevices: Set<String> = [] {
        didSet { AppActivity.shared.setPopouts(!poppedDevices.isEmpty) }
    }
    /// How many live views (panel tile, pop-out window) show each device. The daemon hears about 0 to 1
    /// and 1 to 0 only, so its idle auto-shutdown leaves a device someone is watching alone.
    @ObservationIgnored private var deviceViewCounts: [String: Int] = [:]
    func deviceView(_ id: String, visible: Bool) {
        let n = max(0, deviceViewCounts[id, default: 0] + (visible ? 1 : -1))
        deviceViewCounts[id] = n == 0 ? nil : n
        guard (visible && n == 1) || (!visible && n == 0) else { return }
        let tools = tools
        Task { _ = await tools.call("device_viewing", ["device": id, "viewing": visible], timeout: .seconds(15)) }
    }
    /// Device ids seen in the last system snapshot; nil until the first one arrives.
    @ObservationIgnored private var knownDeviceIDs: Set<String>?
    /// Booted devices and the device limit from the latest system snapshot. The daemon sends a
    /// snapshot every few seconds (CPU and memory always move), so views that only care about
    /// devices read these: they change only when the list or the limit does.
    private(set) var bootedDevices: [DeviceLease] = []
    private(set) var deviceLimit: Int?
    /// Whether the latest snapshot lists heavy jobs (Builds shows them).
    private(set) var hasHeavyJobs = false

    public var selection: Selection = .overview
    var selectedSession: [ProjectID: SessionID] = [:]
    var expandedDevices = false
    @ObservationIgnored private var studios: [ProjectID: DeviceStudioState] = [:]

    func studio(for project: ProjectID) -> DeviceStudioState {
        if let cached = studios[project] { return cached }
        let studio = DeviceStudioState()
        studios[project] = studio
        return studio
    }
    var panels: [ProjectID: SidePanel] = [:]
    /// The page each project's Browser panel shows because the owner opened it from a link.
    var linkedPages: [ProjectID: URL] = [:]
    /// The saved page open in each project's Showcase panel; none means its list.
    var showcasePage: [ProjectID: String] = [:]
    /// When each project's Showcase was last looked at (ShowcasePanel.swift).
    var showcaseSeen = UserDefaults.standard.dictionary(forKey: "showcaseSeen") as? [ProjectID: Date] ?? [:]
    @ObservationIgnored let showcaseSince = AppModel.loadShowcaseSince()
    var pages: [ProjectID: ProjectPage] = [:]
    var sessionPanes: [SessionID: SessionPane] = [:]
    /// The subagent shown in place of a tab's terminal, if any.
    var viewingSubagent: [SessionID: String] = [:]
    /// Sessions shown side by side in a project (2 to 4); empty means a single terminal.
    var splits: [ProjectID: [SessionID]] = [:]
    static let maxSplit = 4

    func addToSplit(_ id: SessionID, in project: ProjectID, current: SessionID?) {
        var list = splits[project] ?? []
        if list.isEmpty, let c = current, c != id { list = [c] }
        guard !list.contains(id) else { return }
        list.append(id)
        splits[project] = Array(list.suffix(Self.maxSplit))
    }

    func removeFromSplit(_ id: SessionID, in project: ProjectID) {
        var list = splits[project] ?? []
        list.removeAll { $0 == id }
        splits[project] = list.count >= 2 ? list : nil
    }
    /// Cmd+K overlay.
    /// Agent tab order per project, set by dragging. Kept in UserDefaults; ids no longer present
    /// are dropped on save, and tabs it doesn't list sort after it by start time.
    var tabOrder: [ProjectID: [SessionID]] = AppModel.loadTabOrder() {
        didSet { if tabOrder != oldValue { rebuildRows() } }
    }

    func orderedTabs(_ sessions: [Session], in project: ProjectID) -> [Session] {
        guard let order = tabOrder[project], !order.isEmpty else { return sessions }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }) { a, _ in a }
        return sessions.enumerated().sorted { a, b in
            let ra = rank[a.element.id] ?? order.count + a.offset, rb = rank[b.element.id] ?? order.count + b.offset
            return ra < rb
        }.map(\.element)
    }

    func saveTabOrder() {
        let existing = Set(store.sessions.map(\.id))
        var cleaned: [ProjectID: [SessionID]] = [:]
        for (p, ids) in tabOrder {
            let kept = ids.filter(existing.contains)
            if !kept.isEmpty { cleaned[p] = kept }
        }
        tabOrder = cleaned
        if !isDemo, let data = try? JSONEncoder().encode(cleaned) { UserDefaults.standard.set(data, forKey: "tabOrder") }
    }

    private static func loadTabOrder() -> [ProjectID: [SessionID]] {
        guard let data = UserDefaults.standard.data(forKey: "tabOrder"),
              let v = try? JSONDecoder().decode([ProjectID: [SessionID]].self, from: data) else { return [:] }
        return v
    }

    /// The agent a project shows: the one picked, else the worker waiting on the user, else the newest
    /// live worker, else the coordinator.
    func currentSession(in project: ProjectID) -> Session? {
        let sessions = store.sessions(in: project)
        if let id = selectedSession[project], let s = sessions.first(where: { $0.id == id }) { return s }
        let live = sessions.filter { $0.state != .exited }
        let workers = live.filter { !$0.isCoordinator }
        return workers.first { $0.state == .needsInput } ?? workers.last ?? live.last ?? sessions.last
    }

    /// Opens an agent from the sidebar: its project, its terminal (leaving a side-by-side set it isn't
    /// in), the agents page.
    func pick(_ s: Session, subagent: String? = nil) {
        PerfProbe.tabSwitchBegin()
        revealAgent(in: s.projectID)
        if let split = splits[s.projectID], !split.contains(s.id) { splits[s.projectID] = nil }
        selectedSession[s.projectID] = s.id
        pages[s.projectID] = nil
        viewingSubagent[s.id] = subagent
        if selection != .project(s.projectID) { select(.project(s.projectID)) }
    }

    /// The agent whose name is being edited in place (sidebar row or the bar above its terminal).
    var renamingSession: SessionID?

    /// Projects folded in the sidebar. Kept across launches.
    var collapsedProjects: Set<ProjectID> = Set((UserDefaults.standard.array(forKey: "collapsedProjects") as? [String]) ?? [])

    func setCollapsed(_ id: ProjectID, _ collapsed: Bool) {
        if collapsed { collapsedProjects.insert(id) } else { collapsedProjects.remove(id) }
        if !isDemo { UserDefaults.standard.set(Array(collapsedProjects), forKey: "collapsedProjects") }
    }

    /// Sidebar project order, set by dragging. Projects it doesn't list (new ones) go last, oldest first.
    var projectOrder: [ProjectID] = (UserDefaults.standard.array(forKey: "projectOrder") as? [String]) ?? []

    func saveProjectOrder() {
        let existing = Set(store.projects.map(\.id))
        projectOrder = projectOrder.filter(existing.contains)
        if !isDemo { UserDefaults.standard.set(projectOrder, forKey: "projectOrder") }
        syncProjectOrder()
    }

    /// The `sortIndex` last sent per project on this connection. A daemon that predates the field
    /// echoes the project back without it; this keeps that from turning into a resend loop.
    @ObservationIgnored private var sortIndexSent: [ProjectID: Int?] = [:]

    /// Copies the sidebar order into the projects (`Project.sortIndex`), so phones list them the same way.
    /// Without a dragged order the sidebar is oldest first, which is also the phone's default.
    func syncProjectOrder() {
        guard !isDemo, store.connected else { return }
        let placed = !projectOrder.isEmpty
        for (i, p) in visibleProjects.enumerated() {
            let want: Int? = placed ? i : nil
            guard p.sortIndex != want, sortIndexSent[p.id] != .some(want) else { continue }
            sortIndexSent[p.id] = .some(want)
            var updated = p
            updated.sortIndex = want
            send(.upsertProject(updated), quiet: true)
        }
    }

    /// A new connection may be a new daemon: send the order again.
    func connectionChanged(_ up: Bool) {
        sortIndexSent = [:]
        if up { syncProjectOrder() }
    }

    /// Projects saved as "other" before detection looked in subfolders get one more look per run, so
    /// an iOS app one folder down gains its Store button. Checked ids are the cache: one look per run.
    @ObservationIgnored private var kindChecked: Set<ProjectID> = []

    /// The folder walk runs off the main actor (it lists every subfolder), so it never holds up a frame.
    func redetectProjectKinds() {
        guard !isDemo else { return }
        let todo = store.projects.filter { p in
            p.kind == .other && p.id != Self.scratchProjectID && kindChecked.insert(p.id).inserted
        }
        guard !todo.isEmpty else { return }
        let paths = todo.map { ($0.id, $0.rootPath) }
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                paths.compactMap { id, path -> (ProjectID, ProjectKind)? in
                    let kind = ProjectKindDetector.detect(URL(fileURLWithPath: path))
                    return kind == .other ? nil : (id, kind)
                }
            }.value
            guard let self else { return }
            for (id, kind) in found {
                // Re-read the project: it may have changed while the walk ran.
                guard var updated = self.store.project(id), updated.kind == .other else { continue }
                updated.kind = kind
                self.send(.upsertProject(updated), quiet: true)
            }
        }
    }

    /// Settings › Agents: restart agents on an outdated harness the next time they're idle.
    @ObservationIgnored private var autoRestartRequested: Set<String> = []

    func autoRestartForUpdatesIfNeeded() {
        guard !isDemo, UserDefaults.standard.bool(forKey: "autoRestartForUpdates") else { return }
        for s in store.sessions where s.updateWaiting == true && s.restartPending != true && s.state != .exited {
            // Once per process run, so a declined or failed restart isn't retried in a loop.
            guard autoRestartRequested.insert(s.runKey).inserted else { continue }
            send(.restartSession(id: s.id, whenIdle: true), quiet: true)
        }
    }

    /// Tabs cut off by a daemon restart that already resumed themselves this run.
    var autoResumed: Set<SessionID> = []
    var showPalette = false
    /// Text the palette opens with (demo screens only).
    var paletteInitialQuery = ""
    /// Cmd+; side chat target.
    var sideChatSession: SessionID?
    var showLauncher = false
    var launcherProject: ProjectID?
    /// Open the launcher with "Coordinator" preselected.
    var launcherCoordinator = false
    /// Open the launcher with this message already written (a task another screen hands off).
    var launcherPrompt: String?
    var launcherTask: BoardTask?
    var boardSearchTask: BoardTask?
    /// `--open-project=<name>`: select that project once the daemon reports it (used for scripted checks).
    private var openProjectName: String?
    /// `--open-devices`: with `--open-project`, also show its Devices panel. `--pop-device=<udid>`:
    /// open that device in its own window once it's listed (RootView does the opening).
    private var openDevicesPanel = false
    var popDeviceArg: String?
    /// After a launch, select the new session as soon as the daemon reports it: the id from the
    /// daemon's reply once it arrives, else the first session in the project that wasn't there before.
    /// Cleared when the launch fails or times out, so a later session can't steal the selection.
    @ObservationIgnored var awaitingNewSession: (project: ProjectID, known: Set<SessionID>, id: SessionID?)?
    /// A launch is on its way to the daemon. The launcher can't start a second one meanwhile.
    var launching = false
    /// Tournament runs fetched with `.listTournaments`; live ones arrive in `store.tournaments` and win by `runID`.
    var listedTournaments: [TournamentRunSummary] = []
    /// What the last merge or tournament start said, shown on the Board.
    var tournamentNote: String?
    /// A merge is in flight for this run.
    var mergingRunID: String?
    @ObservationIgnored var fetchedTournaments = false

    // MARK: Connection (see AppModel+Connection.swift)

    /// What the daemon connection looks like to the UI. `ConnectionBanner` shows it.
    var connection: ConnectionStatus = .reconnecting(since: .now)
    /// True once the connection has been down for a moment (brief drops show nothing).
    var showDisconnected = false
    /// The last thing that went wrong with a command (the daemon's error text, or why it wasn't sent).
    /// Cleared after a few seconds.
    var transientError: String?
    @ObservationIgnored var transientErrorClear: Task<Void, Never>?
    @ObservationIgnored var supervisor: Task<Void, Never>?
    @ObservationIgnored var everConnected = false

    // MARK: Main window (see AppScenes.swift)

    /// The main window, once it has been shown. Weak: SwiftUI releases it when it closes.
    @ObservationIgnored weak var mainWindow: NSWindow?
    /// Opens the main window scene. Set by the menu bar label, which lives as long as the app.
    @ObservationIgnored var openMainWindowScene: (() -> Void)?

    // MARK: Rows (see AppModel+Rows.swift)

    @ObservationIgnored var rowBoxes: [ProjectID: ProjectAgentsBox] = [:]
    /// Counts across all sessions and attention, rebuilt once per change.
    var tally = SessionTally()
    @ObservationIgnored var rowInputs: RowInputs?
    /// Attention items the user dismissed, with the session's state at the time. The dismissal holds
    /// until that state changes (see AppModel+Attention.swift).
    var dismissedAttention: [AttentionID: SessionState] = [:]
    /// Cards folded down to a pill so the terminal under them shows. Still open, still counted.
    var collapsedAttention: Set<AttentionID> = []
    /// "Waiting for your go-ahead" rows the user dismissed or opened, by the message they showed. A new
    /// last message brings the row back.
    var dismissedWaiting: [SessionID: String] = [:]

    @ObservationIgnored let notifications = NotificationManager()
    /// The Builds page: build computers, remote jobs and their logs (AppModel+Builds.swift).
    @ObservationIgnored let builds: BuildsModel
    /// Each project's checked-out branch ("" when none). Read off the main actor; see `branch(for:)`.
    private(set) var branches: [ProjectID: String] = [:]
    @ObservationIgnored private var branchReads: Set<ProjectID> = []
    @ObservationIgnored private var lastStates: [SessionID: SessionState] = [:]
    @ObservationIgnored private var knownAttention: Set<AttentionID> = []
    @ObservationIgnored private var announcedAttention: Set<AttentionID> = []
    @ObservationIgnored private var lastAttention: [Attention]?
    @ObservationIgnored private var lastSessions: [Session]?
    @ObservationIgnored private var primed = false
    @ObservationIgnored private var defaultsObserver: DefaultsKeysObserver?
    /// The daemon connection (nil in demo mode), told when the app is hidden or covered.
    @ObservationIgnored private var socket: UnixSocketTransport?

    // MARK: Setup

    /// Project the daemon keeps for account logins (a scratch directory, hidden from the sidebar).
    static let scratchProjectID = "joinercode-scratch"

    /// A test daemon's socket (perf.sh sets it). The app then talks to that daemon only: it doesn't
    /// start or restart the real one, and leaves the login item alone.
    /// Another computer's daemon, forwarded over SSH (RemoteComputers.swift), is the same: nothing local
    /// is started for it.
    static let socketOverride: URL? = DaemonSocket.override

    /// The other computer this copy of the app shows, or nil for this Mac.
    static let remote: RemoteComputer? = RemoteComputers.current
    var remote: RemoteComputer? { Self.remote }
    var isRemote: Bool { Self.remote != nil }
    /// The SSH link to `remote`, running while the app does.
    @ObservationIgnored private(set) var remoteLink: RemoteLink?

    static func makeSocketTransport() -> UnixSocketTransport {
        if let url = socketOverride {
            return UnixSocketTransport(socketURL: url, client: .mac,
                                       clientVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1",
                                       remoteViewer: remote != nil)
        }
        // Start the bundled joinerd if nothing answers; the transport retries until it listens.
        // Off the main thread: when the daemon is down this runs launchctl and waits on it, which
        // would hold up the first frame.
        Task.detached(priority: .userInitiated) { DaemonLauncher.ensureRunning() }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1"
        return UnixSocketTransport(client: .mac, clientVersion: version)
    }

    /// For tests that host real views: no daemon, no socket, no observers, nothing started.
    init(offline: Void) {
        isDemo = true
        socket = nil
        let tee = TeeTransport(PreviewTransport())
        tools = tee
        store = ClientStore(transport: tee, liveFieldsPerSession: true)
        builds = Self.makeBuilds(store: store, tools: tee)
        // Previews and snapshot tests show the devices and build line their system snapshot lists.
        observeDevices()
    }

    private init() {
        let args = CommandLine.arguments
        let demo = args.contains("--demo")
        isDemo = demo
        RemoteLink.log.notice("computer shown: \(Self.remote?.id ?? "this Mac", privacy: .public), saved: \(RemoteComputers.load().count), socket: \(DaemonSocket.url.path, privacy: .public)")
        if !demo, let r = Self.remote {
            let link = RemoteLink(computer: r)
            link.start()
            remoteLink = link
        }
        let socket = demo ? nil : Self.makeSocketTransport()
        self.socket = socket
        let tee = TeeTransport(socket.map { $0 as any DaemonTransport } ?? PreviewTransport())
        tools = tee
        // Metric and activity ticks go to per-session `SessionLive` objects, so they don't redraw every
        // view that lists sessions. Views showing those fields read `store.live(id)`.
        store = ClientStore(transport: tee, liveFieldsPerSession: true)
        builds = Self.makeBuilds(store: store, tools: tee)
        // Live device previews read this Mac's simulators and phones; another computer's aren't shown yet.
        if !demo, Self.remote == nil { previewSource = LiveDevicePreviewSource() }
        store.onToolRequest = { [weak self] requestID, sessionID, name, argumentsJSON in
            self?.handleToolRequest(requestID: requestID, sessionID: sessionID, name: name, argumentsJSON: argumentsJSON)
        }
        store.start(client: .mac, version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1")
        applyDemoScreen(args)
        openProjectName = args.first { $0.hasPrefix("--open-project=") }.map { String($0.dropFirst("--open-project=".count)) }
        openDevicesPanel = args.contains("--open-devices")
        popDeviceArg = args.first { $0.hasPrefix("--pop-device=") }.map { String($0.dropFirst("--pop-device=".count)) }
        notifications.onResponse = { [weak self] r in self?.handleNotification(r) }
        // Notifications an agent raised in its terminal (OSC 9, OSC 777): a banner unless its terminal is on screen.
        store.onAgentNotification = { n in
            TerminalActivity.shared.notify(TerminalNotification(sessionID: n.sessionID, title: n.title ?? "", body: n.body))
        }
        notifications.requestAuthorization(ask: UserDefaults.standard.bool(forKey: Onboarding.doneKey))
        observeStore()
        observeDevices()
        observeConnection()
        startBuildsHooks()
        if !demo { observeGlass(); observeVisibility(); ClaudeLookSync.shared.start() }
        // Start at login (on by default): installs or refreshes the daemon's launchd agent and the login item.
        if !demo, Self.socketOverride == nil { Task.detached(priority: .utility) { LoginItems.apply() } }
        if !demo { LegacyDefaults.migrate() }
        installZoomKeys()
        installAttentionKeys()
        installDictationKeys()
        installKeyboardHome()
        TerminalPaste.useAttachmentFolder()
        _ = SoundMute.shared  // restores the mute switch, and its tap, from last time
        #if DEBUG
        ShotProbe.startIfRequested(model: self)
        #endif
    }

    // MARK: Visibility

    /// Hidden, minimized or fully covered: tell the daemon, which stops its 5 s memory and 3 s system
    /// ticks while no visible client needs them. Every other event still arrives. Opening the menu bar
    /// window counts as visible.
    private func observeVisibility() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.socket?.setLive(NSApp.occlusionState.contains(.visible)) }
        }
        // Coming to the front checks harness versions, unless the daemon did so in the last 2 hours.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.store.connected else { return }
                let last = self.store.harnesses.compactMap(\.lastCheckedAt).max()
                if last.map({ Date.now.timeIntervalSince($0) > 2 * 3600 }) ?? true { self.send(.checkHarnessUpdates, quiet: true) }
            }
        }
    }

    // MARK: Terminal glass

    /// The terminal background follows the glass slider: applied after launch and on every change.
    /// Applying builds the Ghostty engine (and reads the user's Ghostty config), so it waits until the
    /// first frame is up. A terminal made before then builds the engine itself and gets the theme
    /// a moment later (`TerminalTheme.apply` updates live surfaces).
    private func observeGlass() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.applyTerminalTheme()
        }
        // Only the two keys the theme depends on: every other defaults write (sidebar width while
        // dragging, drafts, tab order) used to re-apply it.
        defaultsObserver = DefaultsKeysObserver(keys: [GlassSettings.key, UIScale.key]) { [weak self] in
            self?.applyTerminalTheme()
        }
    }

    private func applyTerminalTheme() {
        let intensity = UserDefaults.standard.object(forKey: GlassSettings.key) as? Double ?? GlassSettings.defaultValue
        let scale = UIScale.shared.factor
        TerminalTheme.apply(TerminalTheme(backgroundAlpha: GlassSettings.terminalAlpha(for: intensity),
                                          fontSize: scale == 1 ? nil : (TerminalTheme.baseFontSize * Float(scale)).rounded()))
    }

    // MARK: Zoom

    /// ⌘+ (also ⌘= and ⌘⇧=), ⌘− and ⌘0 zoom the whole app, terminals included. A local monitor
    /// catches them before a focused terminal does (Ghostty would otherwise zoom only that one
    /// surface). Panels with a zoom of their own (the image lightbox) keep their keys.
    private func installZoomKeys() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let step = Self.zoomStep(for: event), !(event.window is NSPanel) else { return event }
            MainActor.assumeIsolated { self?.zoom(step) }
            return nil
        }
    }

    typealias ZoomStep = UIScale.Step

    /// The zoom step a key press asks for, if any.
    nonisolated static func zoomStep(for event: NSEvent) -> ZoomStep? {
        zoomStep(key: event.charactersIgnoringModifiers, modifiers: event.modifierFlags)
    }

    nonisolated static func zoomStep(key: String?, modifiers: NSEvent.ModifierFlags) -> ZoomStep? {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.shift, .numericPad, .function, .capsLock])
        guard mods == .command, let key else { return nil }
        return switch key {
        case "=", "+": .in
        case "-", "_", "\u{2212}": .out
        case "0": .reset
        default: nil
        }
    }

    func zoom(_ step: ZoomStep) {
        // At a limit the key does nothing, like a greyed-out menu item: a beep, and the HUD says where it is.
        if !UIScale.shared.apply(step), step != .reset { TerminalSound.beep() }
        applyTerminalTheme()
    }

    private func applyDemoScreen(_ args: [String]) {
        // One argument (`--demo-screen=name`): a bare second argument would be treated as a file to open.
        guard let arg = args.first(where: { $0.hasPrefix("--demo-screen=") }) else { return }
        switch String(arg.dropFirst("--demo-screen=".count)) {
        case "project": selection = .project("ledger")
        case "devices": selection = .project("fitness"); panels["fitness"] = .devices; selectedSession["fitness"] = "workout-timer"
        case "devices-flows":
            selection = .project("fitness"); panels["fitness"] = .devices; deviceTabs["fitness"] = .flows
            selectedSession["fitness"] = "workout-timer"
        case "store": selection = .project("fitness"); pages["fitness"] = .store
        case "instructions": selection = .project("fitness"); pages["fitness"] = .instructions
        case "browser":
            selection = .project("studio"); panels["studio"] = .browser; selectedSession["studio"] = "contact-form"
            browser.agentDriving = true; browser.viewport = .phone
            // The Browser artboard: a static demo frame, console and network rows (see BrowserStreamModel.loadDemo).
        case "context":
            selection = .project("fitness"); panels["fitness"] = .context; selectedSession["fitness"] = "workout-timer"
        case "palette":
            selection = .project("fitness"); selectedSession["fitness"] = "workout-timer"
            paletteInitialQuery = "timer"; showPalette = true; sideChatSession = "workout-timer"
        case "coordinator":
            selection = .project("fitness"); panels["fitness"] = .board; selectedSession["fitness"] = "coord-fitness"
        case "split":
            selection = .project("fitness"); selectedSession["fitness"] = "workout-timer"
            splits["fitness"] = ["workout-timer", "android-parity", "paywall-copy"]
        case "changes":
            selection = .project("fitness"); selectedSession["fitness"] = "workout-timer"; sessionPanes["workout-timer"] = .changes
        case "settings", "add-account": selection = .overview // DemoSettingsOpener (AppScenes) opens the window
        case "launcher": selection = .project("studio"); launcherProject = "studio"; showLauncher = true
        case "launcher-overview": selection = .overview; showLauncher = true
        case "launcher-coordinator": selection = .project("studio"); launcherProject = "studio"; launcherCoordinator = true; showLauncher = true
        case "terminal": selection = .project("ledger"); selectedSession["ledger"] = "sync-fix"
        default: selection = .overview
        }
    }

    // MARK: Derived

    /// Items that block an agent. `.idle` notes (an agent's heads-up) show as notifications, not "need you".
    var attentionCount: Int { tally.needYou }
    var activeAgentCount: Int { tally.active }

    /// Projects the user sees (the login scratch project is internal).
    var visibleProjects: [Project] {
        let list = store.projects.filter { $0.id != Self.scratchProjectID }
        guard !projectOrder.isEmpty else { return list }
        let rank = Dictionary(projectOrder.enumerated().map { ($1, $0) }) { a, _ in a }
        return list.enumerated().sorted { a, b in
            (rank[a.element.id] ?? projectOrder.count + a.offset) < (rank[b.element.id] ?? projectOrder.count + b.offset)
        }.map(\.element)
    }
    var recentProjects: [Project] { visibleProjects.sorted { $0.lastActiveAt > $1.lastActiveAt } }

    /// "Claude · Default" when several harnesses have accounts, so two "Default"s stay distinct.
    func accountName(_ a: Account) -> String {
        let harnesses = Set(store.accounts.map(\.harnessID))
        guard harnesses.count > 1, let h = store.harness(a.harnessID),
              a.label != h.shortName, a.label != h.displayName else { return a.label }
        return "\(h.shortName) · \(a.label)"
    }

    /// Tab name. Older sessions were named "Claude Code 2"; the tab shows the logo now, so drop the harness.
    func displayTitle(_ s: Session) -> String {
        if let h = store.harness(s.harnessID) {
            for name in [h.displayName, h.shortName] where s.title.hasPrefix(name + " ") {
                let rest = s.title.dropFirst(name.count + 1)
                if !rest.isEmpty, rest.allSatisfy(\.isNumber) { return "Agent \(rest)" }
            }
        }
        return s.title
    }

    func accountText(for s: Session) -> String {
        let h = store.harness(s.harnessID)
        var parts = [h?.shortName ?? s.harnessID]
        if let a = store.account(s.accountID), a.label != h?.displayName { parts.append(a.label) }
        return parts.joined(separator: " · ")
    }

    /// The project's branch, "" until it has been read. Safe to call from a view body: the first call
    /// starts a read off the main actor and the view updates when `branches` gets the answer.
    /// Selecting the project reads it again (`refreshBranch`), so a checkout shows up.
    func branch(for project: Project) -> String {
        if isDemo { return Self.demoBranches[project.id] ?? "" }
        if let b = branches[project.id] { return b }
        refreshBranch(project.id, rootPath: project.rootPath)
        return ""
    }

    func refreshBranch(_ id: ProjectID, rootPath: String? = nil) {
        guard !isDemo, let root = rootPath ?? store.project(id)?.rootPath, branchReads.insert(id).inserted else { return }
        Task { [weak self] in
            let b = await Task.detached(priority: .utility) { GitHead.branch(at: root) }.value
            guard let self else { return }
            self.branchReads.remove(id)
            if self.branches[id] != b { self.branches[id] = b }
        }
    }

    private static let demoBranches = ["ledger": "main", "fitness": "feature/timer", "joinercode": "main",
                                       "studio": "main · dev server :3000", "portal": "main"]

    /// Absolute path of the bundled `joiner` CLI, for terminal attach commands. Found once (every
    /// terminal view asked on each body update, which was five stat calls each time).
    var joinerCLIPath: String {
        if let found = Self.foundCLIPath { return found }
        let path = Self.findCLIPath()
        if path != "joiner" { Self.foundCLIPath = path }
        return path
    }

    private static var foundCLIPath: String?

    private static func findCLIPath() -> String {
        let fm = FileManager.default
        let bundle = Bundle.main.bundleURL
        let exeDir = Bundle.main.executableURL?.deletingLastPathComponent()
        let candidates: [String] = [
            bundle.appending(path: "Contents/Helpers/joiner").path,
            exeDir.map { $0.appending(path: "joiner").path } ?? "",
            fm.currentDirectoryPath + "/.build/debug/joiner",
            fm.currentDirectoryPath + "/.build/release/joiner",
            "/usr/local/bin/joiner",
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) } ?? "joiner"
    }

    /// A daemon other than this Mac's own (a test daemon, or another computer's over SSH) is named to the
    /// CLI in its environment.
    func attachCommand(for id: SessionID) -> [String] {
        guard let sock = Self.socketOverride else { return [joinerCLIPath, "attach", id] }
        return ["/usr/bin/env", "JOINER_SOCKET=" + sock.path, joinerCLIPath, "attach", id]
    }

    // MARK: Actions

    /// Not animated: a cross-fade keeps the old and new project's views (a whole conversation each)
    /// alive and drawing together for its length, which made switching feel slow.
    func select(_ s: Selection) {
        selection = s
        if case .project(let id) = s { refreshBranch(id) }
    }

    /// Selects a project (and agent) and brings the main window back, opening it if it was closed.
    func openProject(_ id: ProjectID, session: SessionID? = nil) {
        if session != nil { revealAgent(in: id) }
        select(.project(id))
        if let session { selectedSession[id] = session }
        showMainWindow()
    }

    /// Brings the existing main window to the front, or opens exactly one when it was closed.
    func showMainWindow() {
        NSApp.activate()
        if let w = mainWindow, w.isVisible || w.isMiniaturized {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else if let open = openMainWindowScene {
            open()
        } else if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            w.makeKeyAndOrderFront(nil)
        }
    }

    private func revealAgent(in id: ProjectID) {
        pages[id] = nil
        if panels[id] == .board { panels[id] = nil }
        if panels[id] == .devices { expandedDevices = false }
    }

    func togglePanel(_ panel: SidePanel, in id: ProjectID) {
        withAnimation(.smooth(duration: 0.25)) { panels[id] = panels[id] == panel ? nil : panel }
    }

    func openLauncher(project: ProjectID? = nil, coordinator: Bool = false, prompt: String? = nil, task: BoardTask? = nil) {
        if let project { launcherProject = project }
        else if case .project(let id) = selection { launcherProject = id } else { launcherProject = nil }
        launcherCoordinator = coordinator
        launcherTask = task
        launcherPrompt = prompt
        withAnimation(.smooth(duration: 0.2)) { showLauncher = true }
    }

    func closeLauncher() { withAnimation(.smooth(duration: 0.2)) { showLauncher = false } }

    /// What the session shows: its terminal unless the Reader or Changes was picked for it.
    func pane(for s: Session) -> SessionPane {
        let p = sessionPanes[s.id] ?? .terminal
        return p == .reader && !Self.hasReader(s) ? .terminal : p
    }

    /// Whether a terminal agent's conversation can be read back beside its terminal. A chat session is
    /// the Reader already, and a plain shell has no conversation.
    nonisolated static func hasReader(_ s: Session) -> Bool { s.chatMode != true && s.harnessID != "generic" }

    /// Switches the session between its terminal and the Reader. The agent keeps running in its
    /// terminal either way.
    func toggleReader(_ s: Session) {
        if pane(for: s) == .reader { openTerminal(s.id); return }
        guard Self.hasReader(s) else { return }
        withAnimation(.smooth(duration: 0.2)) {
            sessionPanes[s.id] = .reader
            viewingSubagent[s.id] = nil
        }
    }

    // MARK: Reader and keyboard (handshake H3)

    /// Which steps the Reader shows. One value for the window, saved under the defaults key "readerSteps".
    var readerVisibility: ReaderVisibilityMode = AppModel.loadReaderVisibility() {
        didSet {
            guard readerVisibility != oldValue, !isDemo else { return }
            UserDefaults.standard.set(readerVisibility.rawValue, forKey: Self.readerStepsKey)
        }
    }
    static let readerStepsKey = "readerSteps"
    private static func loadReaderVisibility() -> ReaderVisibilityMode {
        UserDefaults.standard.string(forKey: readerStepsKey).flatMap(ReaderVisibilityMode.init(rawValue:)) ?? .collapsed
    }
    /// Changes when the Reader's composer should take the keyboard.
    private(set) var composerFocusTick = 0
    /// Changes when the Reader should open its find field.
    private(set) var readerFindTick = 0

    /// Whether the keyboard should go to the composer (a chat session) or the terminal. Pure, for tests.
    nonisolated static func focusesComposer(_ s: Session?) -> Bool { s?.chatMode == true }

    /// The session on screen in the selected project, if any.
    var selectedProjectSession: Session? {
        guard case .project(let id) = selection else { return nil }
        return currentSession(in: id)
    }

    /// Keyboard to the agent on screen: the composer for a chat session, the terminal otherwise.
    func focusAgentInput() {
        if Self.focusesComposer(selectedProjectSession) { composerFocusTick &+= 1 }
        else { TerminalPool.shared.requestFocus() }
    }

    func showReaderFind() { readerFindTick &+= 1 }

    /// Shows the session's terminal (in place of the Reader, Changes or a subagent) and gives it the keyboard.
    func openTerminal(_ id: SessionID) {
        withAnimation(.smooth(duration: 0.2)) {
            sessionPanes[id] = nil
            viewingSubagent[id] = nil
        }
        TerminalPool.shared.requestFocus()
    }

    /// Sends a command and shows the daemon's error, if any, in `transientError`. While disconnected
    /// it isn't sent and says so. `quiet` is for sends the user didn't ask for (order sync, kind
    /// detection): those report nothing.
    func send(_ command: Command, quiet: Bool = false) {
        Task { await perform(command, quiet: quiet) }
    }

    /// Sends commands one after another on a single task, so the daemon sees them in this order.
    /// Stops at the first one that fails.
    func send(sequence commands: [Command]) {
        Task {
            for c in commands {
                guard await perform(c) != nil else { return }
            }
        }
    }

    func answer(_ a: Attention, option: AttentionOption? = nil, text: String? = nil) {
        Task {
            // The notification goes only once the daemon took the answer; on failure it stays to retry.
            guard await perform(.answer(attentionID: a.id, version: a.version, optionID: option?.id, text: text)) != nil else { return }
            notifications.clear(a.id)
        }
    }

    /// Starts a session. Returns false when it wasn't sent (one is already starting, or the daemon is
    /// down); the launcher then stays open with its text.
    @discardableResult
    func launch(_ request: NewSessionRequest) -> Bool {
        guard !launching else { return false }
        guard canSend else { showError(Self.notConnectedText); return false }
        launching = true
        revealAgent(in: request.projectID)
        awaitingNewSession = (request.projectID, Set(store.sessions.map(\.id)), nil)
        select(.project(request.projectID))
        closeLauncher()
        Task {
            let reply = await perform(.newSession(withPreferredModel(request)), timeout: .seconds(90))
            launching = false
            awaitNewSession(reply: reply, project: request.projectID)
        }
        return true
    }

    /// The daemon answered a launch: select the session it names, or stop waiting for one.
    private func awaitNewSession(reply: CommandReply?, project: ProjectID) {
        guard let w = awaitingNewSession, w.project == project else { return }
        // Failed or timed out: nothing is coming, so a later session (say from a phone) mustn't be picked.
        guard let reply else { awaitingNewSession = nil; return }
        guard let id = reply.payload.flatMap(Self.sessionID(fromReply:)) else {
            // An older daemon that names nothing: keep the "first new session" rule for a short while.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                if let self, self.awaitingNewSession?.known == w.known { self.awaitingNewSession = nil }
            }
            return
        }
        if store.session(id) != nil {
            selectedSession[project] = id
            awaitingNewSession = nil
        } else {
            awaitingNewSession = (w.project, w.known, id)
        }
    }

    /// `{"sessionID":"…"}`, the payload of a successful `.newSession` reply.
    nonisolated static func sessionID(fromReply json: String) -> SessionID? {
        struct Reply: Decodable { var sessionID: String }
        return (try? JSONDecoder().decode(Reply.self, from: Data(json.utf8)))?.sessionID
    }

    /// NSOpenPanel flow shared by the sidebar "Add project" row and the launcher.
    @discardableResult
    func addProjectFromFolder() -> Project? {
        if let r = remote { return addRemoteProject(on: r) }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Add project"
        panel.message = "Choose the project folder"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        if let existing = store.projects.first(where: { $0.rootPath == url.path }) { return existing }
        let name = url.lastPathComponent
        let project = Project(name: name, kind: Self.detectKind(url), rootPath: url.path, colorHex: ProjectKindDetector.color(for: name))
        send(.upsertProject(project))
        return project
    }

    static func detectKind(_ url: URL) -> ProjectKind { ProjectKindDetector.detect(url) }

    /// Another computer's folders aren't on this Mac's disk, so its path is typed in.
    private func addRemoteProject(on r: RemoteComputer) -> Project? {
        let alert = NSAlert()
        alert.messageText = "Add a project on \(r.name)"
        alert.informativeText = "The project folder's full path on \(r.name), like /Users/you/Code/App."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "/Users/\(r.user ?? NSUserName())/"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add project")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        var path = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix("/") else { return nil }
        if let existing = store.projects.first(where: { $0.rootPath == path }) { return existing }
        let name = (path as NSString).lastPathComponent
        let project = Project(name: name, kind: .other, rootPath: path, colorHex: ProjectKindDetector.color(for: name))
        send(.upsertProject(project))
        return project
    }

    // MARK: Accounts and harnesses

    /// Where the daemon's account provisioner keeps an account's config (matches `HarnessPaths.accountDir`).
    static func accountDirectory(accountID: AccountID, harnessID: HarnessID) -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/JoinerCode/accounts/\(accountID)/\(harnessID)").path
    }

    func addAccount(harness: HarnessInfo, label: String, provider: AccountProvider? = nil, auth: AccountAuth? = nil) {
        let id = UUID().uuidString
        let account = Account(id: id, harnessID: harness.id, label: label,
                              configDir: Self.accountDirectory(accountID: id, harnessID: harness.id),
                              colorHex: harness.colorHex, provider: provider, auth: auth)
        send(.upsertAccount(account))
    }

    /// A Claude config folder on this Mac that is already signed in (`~/.claude-1` and the like, which
    /// seat launchers point CLAUDE_CONFIG_DIR at) but isn't an account here yet.
    struct FoundLogin: Identifiable, Hashable {
        var id: String { path }
        let path: String
        let label: String
        let organization: String?
    }

    /// Synchronous, for callers that can't wait. Prefer `loadClaudeLogins()`, which runs off the main actor.
    func discoverClaudeLogins() -> [FoundLogin] {
        Self.findClaudeLogins(usedConfigDirs: store.accounts.compactMap(\.configDir))
    }

    /// The same scan off the main actor: each `.claude.json` can be several megabytes.
    func loadClaudeLogins() async -> [FoundLogin] {
        let used = store.accounts.compactMap(\.configDir)
        return await Task.detached(priority: .userInitiated) { Self.findClaudeLogins(usedConfigDirs: used) }.value
    }

    nonisolated static func findClaudeLogins(usedConfigDirs: [String]) -> [FoundLogin] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let used = Set(usedConfigDirs.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        guard let names = try? fm.contentsOfDirectory(atPath: home.path) else { return [] }
        return names.filter { $0.hasPrefix(".claude-") && $0 != ".claude-worktrees" }.sorted().compactMap { name in
            let dir = home.appending(path: name)
            guard !used.contains(dir.resolvingSymlinksInPath().path),
                  let data = try? Data(contentsOf: dir.appending(path: ".claude.json"), options: .mappedIfSafe),
                  let oauth = ClaudeConfigScan.oauthAccount(in: data) else { return nil }
            let suffix = String(name.dropFirst(".claude-".count))
            let label = suffix.allSatisfy(\.isNumber) ? "Seat \(suffix)" : suffix.capitalized
            return FoundLogin(path: dir.path, label: label, organization: oauth["organizationName"] as? String)
        }
    }

    /// Adds found logins as Claude accounts that use those folders as they are, so no new sign-in.
    func importClaudeLogins(_ found: [FoundLogin]) {
        let colors = ["#64D2FF", "#30D158", "#BF5AF2", "#FFB340", "#FF6482", "#5E5CE6"]
        send(sequence: found.enumerated().map { i, f in
            .upsertAccount(Account(harnessID: "claude", label: f.label, configDir: f.path, colorHex: colors[i % colors.count]))
        })
    }

    /// Opens the harness in the account's environment in a scratch directory; the user logs in there
    /// (for Claude, type /login).
    func login(account: Account) {
        let scratch = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/JoinerCode/scratch")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let project = Project(id: Self.scratchProjectID, name: "Account logins", kind: .other,
                              rootPath: scratch.path, colorHex: "#8e8e93")
        guard canSend else { showError(Self.notConnectedText); return }
        awaitingNewSession = (project.id, Set(store.sessions.map(\.id)), nil)
        select(.project(project.id))
        // Logging in happens in the harness's own terminal UI, so this always starts in the terminal
        // (a daemon that defaults to chat would otherwise start a print-mode session with no /login).
        let request = NewSessionRequest(projectID: project.id, harnessID: account.harnessID, accountID: account.id,
                                        title: "Log in: \(account.label)", chatMode: false)
        Task {
            var reply: CommandReply?
            if await perform(.upsertProject(project)) != nil {
                reply = await perform(.newSession(request), timeout: .seconds(90))
            }
            awaitNewSession(reply: reply, project: project.id)
        }
    }

    // MARK: Listing preview (the listing_preview tool and the Store screen)

    /// Set by `listing_preview`; the Store screen presents it as a sheet.
    var listingPreviewRequest: ListingPreviewRequest?

    private func openListingPreview(projectID: ProjectID?, argumentsJSON: String) -> (ok: Bool, contentJSON: String) {
        guard let projectID else {
            return (false, BrowserController.text("listing_preview needs a session in a project, so the app knows which store folder to show."))
        }
        let obj = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        listingPreviewRequest = ListingPreviewRequest(
            projectID: projectID, locale: obj["locale"] as? String, name: obj["name"] as? String, subtitle: obj["subtitle"] as? String,
            description: obj["description"] as? String, screenshotPaths: obj["screenshotPaths"] as? [String] ?? [])
        selection = .project(projectID)
        pages[projectID] = .store
        return (true, BrowserController.text("Opened the App Store preview in JoinerCode (Store screen) for the user to review. It shows the local draft and screenshots from .joiner/store; nothing was sent to App Store Connect."))
    }

    // MARK: Tool requests from the daemon (browser tools run in this app)

    private func handleToolRequest(requestID: String, sessionID: SessionID?, name: String, argumentsJSON: String) {
        let projectID = sessionID.flatMap { store.session($0)?.projectID }
        Task { @MainActor in
            let result: (ok: Bool, contentJSON: String)
            if name == "listing_preview" {
                result = openListingPreview(projectID: projectID, argumentsJSON: argumentsJSON)
            } else {
                if let projectID {
                    withAnimation(.smooth(duration: 0.25)) { panels[projectID] = .browser }
                    if let sessionID { selectedSession[projectID] = selectedSession[projectID] ?? sessionID }
                }
                browser.agentDriving = true
                result = await browser.handleTool(name: name, argumentsJSON: argumentsJSON)
            }
            try? await store.send(.toolResponse(requestID: requestID, ok: result.ok, contentJSON: result.contentJSON))
        }
    }

    func loadDemoPage() { browser.loadHTML(DemoPage.html, baseURL: DemoPage.baseURL) }

    // MARK: Store observation (events, not polling)

    /// Opens a project's Devices panel when one of its agents boots a simulator or emulator, so
    /// what the agent is doing shows up without hunting for it. Devices already running when the
    /// app starts don't pop it.
    private func observeDevices() {
        withObservationTracking {
            _ = store.system?.devices
            _ = store.remoteSims
        } onChange: { [weak self] in
            Task { @MainActor in self?.devicesChanged(); self?.observeDevices() }
        }
    }

    private func devicesChanged() {
        // Equal values don't notify observers, so this only redraws on a real change.
        bootedDevices = (store.system?.devices ?? []) + store.remoteSims
        deviceLimit = store.system?.maxDevices
        hasHeavyJobs = store.system?.heavyJobs.isEmpty == false
        guard store.system?.devices != nil else { return }
        let devices = bootedDevices
        let ids = Set(devices.map(\.id))
        defer { knownDeviceIDs = ids }
        guard let known = knownDeviceIDs, ids != known else { return }
        wideDevices.formIntersection(ids)
        deviceScreens = deviceScreens.filter { ids.contains($0.key) }
        for gone in known.subtracting(ids) { SimFramebufferHub.shared.forget(gone) }
        for d in devices where !known.contains(d.id) {
            guard let sid = d.holderSessionID, let p = store.session(sid)?.projectID, panels[p] != .devices else { continue }
            withAnimation(.smooth(duration: 0.25)) {
                panels[p] = .devices
                deviceTabs[p] = .live
            }
        }
    }

    private func observeStore() {
        withObservationTracking {
            _ = store.attention; _ = store.sessions; _ = store.projects
        } onChange: { [weak self] in
            Task { @MainActor in self?.storeChanged(); self?.observeStore() }
        }
    }

    private func storeChanged() {
        PerfProbe.driveIfRequested(model: self)
        if let name = openProjectName, let p = store.projects.first(where: { $0.name == name }) {
            openProjectName = nil
            select(.project(p.id))
            if openDevicesPanel { panels[p.id] = .devices }
        }
        let sessions = store.sessions, attention = store.attention
        let sessionsChanged = lastSessions != sessions, attentionChanged = lastAttention != attention
        if sessionsChanged || attentionChanged {
            let appInactive = !NSApp.isActive
            let currentIDs = attentionChanged ? Set(attention.map(\.id)) : knownAttention
            if primed {
                if attentionChanged {
                    // A usage limit is not a demand: no banner (older daemons still raise one).
                    // Once per request: a reconnect lists the same ones again.
                    for a in attention where !knownAttention.contains(a.id) && !announcedAttention.contains(a.id) && appInactive && a.kind != .limit {
                        announcedAttention.insert(a.id)
                        let session = store.session(a.sessionID)
                        notifications.postAttention(a, session: session, project: session.flatMap { store.project($0.projectID) },
                                                    dismissable: Self.attentionDismissable(a, session: session))
                    }
                    for gone in knownAttention.subtracting(currentIDs) { notifications.clear(gone) }
                }
                if sessionsChanged {
                    for s in sessions where s.state == .done && lastStates[s.id].map({ $0 != .done }) == true && appInactive {
                        notifications.postDone(session: s, project: store.project(s.projectID))
                    }
                }
            }
            if !sessions.isEmpty || !attention.isEmpty { primed = true }
            knownAttention = currentIDs
            if sessionsChanged {
                // A daemon bug that sends one id twice must not crash the app: the first one wins.
                lastStates = Dictionary(sessions.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
            }
            lastSessions = sessions
            lastAttention = attention
            pruneDismissals()
        }
        let rebuilt = rebuildRows()
        notifications.setBadge(attentionCount)
        if let w = awaitingNewSession,
           let new = store.sessions(in: w.project).last(where: { s in w.id.map { s.id == $0 } ?? !w.known.contains(s.id) }) {
            selectedSession[w.project] = new.id
            awaitingNewSession = nil
        }
        if rebuilt { pruneGone() }
    }

    /// Per-session and per-project UI state for sessions and projects the daemon no longer has.
    /// Only while connected: before the snapshot arrives the lists are empty, not gone.
    private func pruneGone() {
        guard store.connected, !isDemo else { return }
        let sessionIDs = Set(store.sessions.map(\.id)), projectIDs = Set(store.projects.map(\.id))
        // Assigned only when something is gone: an inout pass through an observed property would
        // notify every reader even when nothing changed.
        func pruned<V>(_ d: [SessionID: V]) -> [SessionID: V]? {
            d.keys.contains(where: { !sessionIDs.contains($0) }) ? d.filter { sessionIDs.contains($0.key) } : nil
        }
        func prunedProjects<V>(_ d: [ProjectID: V]) -> [ProjectID: V]? {
            d.keys.contains(where: { !projectIDs.contains($0) }) ? d.filter { projectIDs.contains($0.key) } : nil
        }
        if let d = pruned(sessionPanes) { sessionPanes = d }
        if let d = pruned(viewingSubagent) { viewingSubagent = d }
        if let d = prunedProjects(deviceTabs) { deviceTabs = d }
        if let d = prunedProjects(splits) { splits = d }
        if selectedSession.contains(where: { !projectIDs.contains($0.key) || !sessionIDs.contains($0.value) }) {
            selectedSession = selectedSession.filter { projectIDs.contains($0.key) && sessionIDs.contains($0.value) }
        }
        if splits.values.contains(where: { $0.contains { !sessionIDs.contains($0) } }) {
            splits = splits.compactMapValues { list in
                let kept = list.filter(sessionIDs.contains)
                return kept.count >= 2 ? kept : nil
            }
        }
    }

    // MARK: Notification responses

    /// What a notification action does with an attention item. Pure, so the mapping can be tested.
    enum NotificationChoice: Equatable {
        case answer(AttentionOption)
        case reply(String)
        /// Nothing is clearly the option asked for (or the action is Open): show the session instead.
        case open
        /// An option index that no longer exists.
        case ignore
        /// Hide it until the session's state changes (limit and error items only).
        case dismiss
    }

    nonisolated static func notificationChoice(_ action: NotificationResponse.Action, for a: Attention) -> NotificationChoice {
        switch action {
        // Allow and Deny only ever by role (Attention.allowOption / denyOption). Never by position:
        // the first non-primary option is usually "Yes, don't ask again".
        case .allow: a.allowOption.map(NotificationChoice.answer) ?? .open
        case .deny: a.denyOption.map(NotificationChoice.answer) ?? .open
        case .option(let i): a.options.indices.contains(i) ? .answer(a.options[i]) : .ignore
        case .reply(let text): .reply(text)
        case .open: .open
        case .dismiss: .dismiss
        }
    }

    private func handleNotification(_ r: NotificationResponse) {
        if let job = r.remoteJobID { openRemoteJob(job); return }
        guard let a = store.attention.first(where: { $0.id == r.attentionID }) else {
            if let sid = r.sessionID, let s = store.session(sid) { openProject(s.projectID, session: sid) }
            return
        }
        switch Self.notificationChoice(r.action, for: a) {
        case .answer(let option): answer(a, option: option)
        case .reply(let text): answer(a, text: text)
        case .ignore: break
        case .dismiss: dismiss(a)
        case .open:
            if let s = store.session(a.sessionID) { openProject(s.projectID, session: s.id) }
        }
    }
}
