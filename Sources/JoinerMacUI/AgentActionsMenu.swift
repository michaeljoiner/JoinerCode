import SwiftUI
import AppKit
import JoinerProtocol

// The agent "..." menu. One definition, used by the header's
// "..." button and by the sidebar row's context menu. Items that don't apply are hidden, not disabled.
// What it lists is decided by `AgentMenuItem.groups(_:)`, a pure function the tests read.

/// One item of the agent menu.
enum AgentMenuItem: Hashable, Sendable {
    // Control
    case stop, restart, resume, compact, handOff, fork
    // View
    case steps, find, subagents(Int), openInTerminal, backToChat, panels
    // Session
    case modelAndEffort, permissions, checkpoints, usage, rename, nameAutomatically, dailyTokenBudget, restartToUpdate
    // Last, after a separator
    case remove

    /// What the menu needs to know about a session to pick its items. Built from the model with
    /// `init(session:model:)`; tests fill it in directly.
    struct Facts: Equatable, Sendable {
        /// Runs in chat (the Reader), not a terminal.
        var chat = false
        /// A terminal session showing the Reader in place of its terminal.
        var reader = false
        /// The process has ended.
        var ended = false
        var coordinator = false
        /// The harness has a chat driver, so a terminal session can go back to chat.
        var harnessHasDriver = false
        /// The chat session's driver allows "Open in Terminal" (and the daemon supports the handoff).
        var canOpenInTerminal = false
        /// The driver can compact on request (`driverCapabilities.compact`). Ignored for terminal
        /// sessions and against a daemon without `chatFirst`, where Compact shows as it always did.
        var driverCompacts = false
        /// The daemon lists `DaemonFeature.chatFirst`.
        var chatFirst = false
        /// The driver keeps turn checkpoints (`driverCapabilities.checkpoints`).
        var checkpoints = false
        /// The driver offers permission modes and the daemon can switch them.
        var permissionModes = false
        /// The harness lists models or effort levels.
        var models = false
        /// Subagents this session has, running or finished.
        var subagents = 0
        /// A newer harness version is installed.
        var updateWaiting = false
    }

    /// The menu's groups in order: Control, View, Session, then Remove on its own.
    static func groups(_ f: Facts) -> [[AgentMenuItem]] {
        var control: [AgentMenuItem] = []
        if !f.ended { control += [.stop, .restart] } else { control.append(.resume) }
        let compacts = f.chat && f.chatFirst ? f.driverCompacts : true
        if !f.ended, compacts { control.append(.compact) }
        control += [.handOff, .fork]

        var view: [AgentMenuItem] = []
        if f.chat || f.reader { view += [.steps, .find] }
        if f.subagents > 0 { view.append(.subagents(f.subagents)) }
        if !f.ended {
            if f.chat, f.canOpenInTerminal { view.append(.openInTerminal) }
            // Coordinators stay in the terminal until chat is proven for them (A5).
            if !f.chat, f.harnessHasDriver, !f.coordinator { view.append(.backToChat) }
        }
        view.append(.panels)

        var session: [AgentMenuItem] = []
        if f.models { session.append(.modelAndEffort) }
        if f.chat, f.permissionModes, !f.ended { session.append(.permissions) }
        if f.checkpoints, !f.coordinator { session.append(.checkpoints) }
        session.append(.usage)
        // A coordinator is always shown as "Coordinator", so a new name would never appear.
        if !f.coordinator { session.append(.rename) }
        if !f.coordinator { session.append(.nameAutomatically) } else { session.append(.dailyTokenBudget) }
        if f.updateWaiting, !f.ended { session.append(.restartToUpdate) }

        return [control, view, session, [.remove]]
    }

    /// Every item, flattened in menu order.
    static func items(_ f: Facts) -> [AgentMenuItem] { groups(f).flatMap { $0 } }
}

extension AgentMenuItem.Facts {
    @MainActor
    init(session s: Session, model: AppModel) {
        let h = model.store.harness(s.harnessID)
        let caps = s.driverCapabilities
        chat = s.chatMode == true
        reader = model.pane(for: s) == .reader
        ended = s.state == .exited
        coordinator = s.isCoordinator
        chatFirst = model.has(DaemonFeature.chatFirst)
        // A daemon from before chat-first doesn't name drivers: every harness but generic had one.
        harnessHasDriver = chatFirst ? h?.chatDriver != nil
            : model.has(DaemonFeature.chatDriversV2) && s.harnessID != "generic"
        canOpenInTerminal = model.has(DaemonFeature.chatDriversV2) && caps?.canHandoffToTerminal == true
        driverCompacts = caps?.compact == true
        checkpoints = caps?.checkpoints == true
        permissionModes = (caps?.permissionModes?.isEmpty == false) && model.has(DaemonFeature.permissionModes)
        models = (h?.models?.isEmpty == false) || (h?.effortLevels?.isEmpty == false)
        subagents = model.store.live(s.id).subagents.count
        updateWaiting = s.updateWaiting == true
    }
}

/// The agent "..." menu's items. In the header it sits inside a `Menu` behind the "..." button; in the
/// sidebar it is the row's context menu.
struct AgentActionsMenu: View {
    enum Placement { case header, contextMenu }

    @Environment(AppModel.self) private var model
    let session: Session
    let placement: Placement

    init(session: Session, placement: Placement) {
        self.session = session
        self.placement = placement
    }

    var body: some View {
        let s = session
        let groups = AgentMenuItem.groups(AgentMenuItem.Facts(session: s, model: model))
        // Commands to the daemon are greyed out while it's unreachable (the banner says why).
        let offline = !model.isDemo && !model.connection.isConnected
        ForEach(Array(groups.enumerated()), id: \.offset) { i, group in
            if i > 0 { Divider() }
            ForEach(group, id: \.self) { item(item: $0, offline: offline) }
        }
    }

    @ViewBuilder
    private func item(item: AgentMenuItem, offline: Bool) -> some View {
        let s = session
        switch item {
        case .stop:
            Button("Stop agent") { model.send(.stopSession(id: s.id)) }.disabled(offline)
        case .restart:
            Button("Restart") { model.send(.restartSession(id: s.id, whenIdle: false)) }.disabled(offline)
        case .resume:
            Button(s.canResumeConversation == true ? "Resume" : "Start again") { model.resume(s) }.disabled(offline)
        case .compact:
            Button("Compact") { model.send(.sessionAction(sessionID: s.id, action: .compact)) }.disabled(offline)
        case .handOff:
            Button("Hand off") { model.send(.sessionAction(sessionID: s.id, action: .handOff)) }.disabled(offline)
        case .fork:
            Button("Fork") { model.send(.sessionAction(sessionID: s.id, action: .fork)) }.disabled(offline)
        case .steps:
            stepsMenu
        case .find:
            Button("Find") { show(); model.showReaderFind() }
        case .subagents(let n):
            subagentsMenu(count: n)
        case .openInTerminal:
            Button("Open in Terminal") { model.openInTerminal(s) }.disabled(offline)
        case .backToChat:
            Button("Back to chat") { model.backToChat(s) }.disabled(offline)
        case .panels:
            panelsMenu
        case .modelAndEffort:
            Menu("Model and effort") { ModelMenus(session: s) }.disabled(offline)
        case .permissions:
            permissionsMenu.disabled(offline)
        case .checkpoints:
            Button("Checkpoints") {
                show()
                withAnimation(.smooth(duration: 0.2)) { model.sessionPanes[s.id] = .changes }
            }
        case .usage:
            Button("Usage") {
                show()
                if model.panels[s.projectID] != .context { model.togglePanel(.context, in: s.projectID) }
            }
        case .rename:
            Button("Rename…") { model.renamingSession = s.id }
        case .nameAutomatically:
            Toggle("Name automatically", isOn: Binding(
                get: { s.titleSource == .auto },
                set: { model.send(.setSessionAutoTitle(id: s.id, enabled: $0)) }))
                .disabled(offline)
        case .dailyTokenBudget:
            budgetMenu.disabled(offline)
        case .restartToUpdate:
            Button(s.state == .ready || s.state == .done ? "Restart to update" : "Restart to update when idle") {
                model.send(.restartSession(id: s.id, whenIdle: true))
            }
            .disabled(offline)
        case .remove:
            Button("Remove", role: .destructive) { model.send(.removeSession(id: s.id)) }.disabled(offline)
        }
    }

    /// From the sidebar, an item that shows something first brings that agent on screen.
    private func show() {
        if placement == .contextMenu { model.pick(session) }
    }

    private var stepsMenu: some View {
        @Bindable var model = model
        return Picker("Steps", selection: $model.readerVisibility) {
            ForEach(ReaderVisibilityMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.menu)
    }

    private func subagentsMenu(count: Int) -> some View {
        let list = model.store.live(session.id).subagents
        let running = list.filter(\.isRunning).sorted { $0.startedAt < $1.startedAt }
        let finished = list.filter { !$0.isRunning }.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) }
        return Menu("Subagents (\(count))") {
            ForEach(running + finished.prefix(30)) { a in
                Button(a.title + (a.isRunning ? "" : " (finished)")) { model.pick(session, subagent: a.id) }
            }
        }
    }

    private var panelsMenu: some View {
        let project = session.projectID
        let kind = model.store.project(project)?.kind ?? .other
        let tools = HeaderTool.panels(showsStore: HeaderTool.showsStore(kind),
                                      canSplit: model.isAvailable(.sideBySide, in: project))
        return Menu("Panels") {
            ForEach(tools) { t in
                if t == .sideBySide, placement == .contextMenu {
                    // From a row: add this agent to the side by side set, or take it out.
                    if model.splits[project]?.contains(session.id) == true {
                        Button("Remove from side by side") { model.removeFromSplit(session.id, in: project) }
                    } else if session.state != .exited {
                        Button("Show side by side") {
                            model.addToSplit(session.id, in: project, current: model.currentSession(in: project)?.id)
                        }
                    }
                } else {
                    HeaderToolMenuItem(tool: t, project: project)
                }
            }
        }
    }

    @ViewBuilder
    private var permissionsMenu: some View {
        let modes = session.driverCapabilities?.permissionModes ?? []
        Menu("Permissions") {
            ForEach(modes, id: \.self) { m in
                Button { model.send(.setPermissionMode(sessionID: session.id, mode: m)) } label: {
                    if m == session.permissionMode { Label(ReaderComposer.modeName(m), systemImage: "checkmark") }
                    else { Text(ReaderComposer.modeName(m)) }
                }
            }
        }
    }

    /// The coordinator's token allowance per day; past it, digests stop waking it until tomorrow.
    @ViewBuilder private var budgetMenu: some View {
        if let project = model.store.project(session.projectID) {
            let current = project.coordinatorDailyTokens ?? ProjectPRSettings.defaultCoordinatorDailyTokens
            Menu("Daily token budget") {
                ForEach([1_000_000, 2_000_000, ProjectPRSettings.defaultCoordinatorDailyTokens, 8_000_000, 0], id: \.self) { n in
                    Button {
                        var p = project
                        p.coordinatorDailyTokens = n
                        model.send(.upsertProject(p))
                    } label: {
                        let title = n == 0 ? "No limit" : "\(n / 1_000_000)M tokens"
                        if n == current { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            }
        }
    }
}

/// The header's "..." button: the agent menu behind one quiet icon.
struct AgentActionsButton: View {
    let session: Session
    @State private var hover = false

    var body: some View {
        Menu {
            AgentActionsMenu(session: session, placement: .header)
        } label: {
            Image(systemName: "ellipsis").font(JC.ui(JC.Size.large))
                .foregroundStyle(hover ? QI.text : QI.textMuted)
                .frame(width: JC.z(28), height: JC.z(26))
                .background(RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous)
                    .fill(hover ? QI.hover : Color.clear))
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .onHover { hover = $0 }
        .help("More for this agent")
        .accessibilityLabel("More")
    }
}

// MARK: Actions behind the menu

extension AppModel {
    /// "..." > Resume, and the Resume button of an ended session.
    func resume(_ s: Session) {
        Task {
            do { _ = try await store.request(.resumeSession(id: s.id)) }
            catch { showError("Couldn't resume: \(error.localizedDescription)") }
        }
    }

    /// "..." > View > Open in Terminal. Refused while messages are queued, so none is lost.
    func openInTerminal(_ s: Session) {
        if s.queuedMessages?.isEmpty == false {
            showError("Send or cancel the queued messages first.")
            return
        }
        send(.handoffSession(id: s.id, toChatMode: false))
    }

    /// "..." > View > Back to chat. Asks first when a turn is running, since the switch stops it.
    func backToChat(_ s: Session) {
        if Self.backToChatAsks(s.state) {
            let alert = NSAlert()
            alert.messageText = "This stops the current turn."
            alert.informativeText = "The terminal closes first, so nothing is written twice."
            alert.addButton(withTitle: "Stop and switch")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        send(.handoffSession(id: s.id, toChatMode: true))
    }

    nonisolated static func backToChatAsks(_ state: SessionState) -> Bool { state == .working || state == .starting }
}
