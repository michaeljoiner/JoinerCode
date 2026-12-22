import SwiftUI
import JoinerProtocol
import JoinerCore

/// Live terminal agents open immediately, with an optional Activity view when history is available.
/// Legacy chat sessions stay readable during migration.
struct AgentDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.scenePhase) private var scenePhase
    var sessionID: SessionID
    @State private var chosenMode: Mode?
    @State private var readable = ReadableModel()
    private var draftKey: String? { computer.map { "composer.\($0.id).\(sessionID)" } }
    @State private var draft = ""
    @State private var attach = AttachmentComposer()
    @State private var sending = false
    @State private var directKeys = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var showStatus = false
    @State private var showFiles = false
    @State private var showSession = false
    @State private var showSubagents = false
    @State private var finding = false
    @State private var sendMode = MessageMode.queue
    @State private var showCheckpoints = false
    @State private var showTelemetry = false
    @State private var confirmBackToChat = false
    @State private var confirmRemove = false
    @State private var width: CGFloat = 0
    @AppStorage(ReadableVisibility.key) private var visibility = ReadableVisibility.stored

    /// The raw values are stored per harness (`viewMode.<harness>`), so they stay as they were.
    enum Mode: String, CaseIterable {
        case terminal = "Terminal", readable = "Readable"
    }

    /// Honor the saved view. Only ended sessions wait for the initial history lookup.
    private func mode(_ s: Session) -> Mode? {
        if s.chatMode == true { return .readable }
        if readable.available == false { return .terminal }
        if let chosenMode { return chosenMode }
        if let saved = UserDefaults.standard.string(forKey: "viewMode.\(s.harnessID)").flatMap(Mode.init(rawValue:)) { return saved }
        if s.state != .exited { return .terminal }
        if let available = readable.available { return available ? .readable : .terminal }
        // A failed first fetch shows its error (with a retry) in the Reader rather than a spinner forever.
        return readable.loadError != nil ? .readable : nil
    }

    private func setMode(_ s: Session, _ new: Mode) {
        chosenMode = new
        UserDefaults.standard.set(new.rawValue, forKey: "viewMode.\(s.harnessID)")
    }

    var body: some View {
        let store = computer?.store
        Group {
            if let session = store?.session(sessionID), let store, let link = computer?.link {
                content(session, store: store, link: link)
                    // The conversation and the message field get the full height here.
                    .toolbar(.hidden, for: .tabBar)
            } else {
                ContentUnavailableView("Agent not found", systemImage: "questionmark.circle")
            }
        }
        .background(QI.bg)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let s = store?.session(sessionID) {
                if finding && mode(s) == .readable {
                    // Find takes the bar's middle and its trailing button while open.
                    ToolbarItem(placement: .principal) { ReadableFindField(readable: readable) }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { withAnimation(.snappy) { finding = false } }.fontWeight(.semibold)
                    }
                } else {
                    // The agent's name sits beside the back arrow instead of taking its own row.
                    if let store {
                        ToolbarItem(placement: .topBarLeading) { header(s, store: store) }
                            .sharedBackgroundVisibility(.hidden)
                    }
                    if store?.supports(DaemonFeature.telemetryReport) == true {
                        // Usage one tap away: context, cost and limits, instead of /status or /usage.
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { showTelemetry = true } label: { Image(systemName: "gauge.with.dots.needle.50percent") }
                                .accessibilityLabel("Usage")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) { menu(s) }
                }
            }
        }
        .alert("Rename agent", isPresented: $renaming) {
            TextField("Name", text: $newTitle)
            Button("Rename") {
                let t = newTitle.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { Task { await computer?.run(.renameSession(id: sessionID, title: t)) } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("This stops the current turn.", isPresented: $confirmBackToChat, titleVisibility: .visible) {
            Button("Stop and switch") { if let s = store?.session(sessionID) { handoff(s, toChat: true) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove this agent?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                Task {
                    if await computer?.run(.removeSession(id: sessionID), secured: "Remove this agent") == true {
                        model.homePath.removeAll { $0.sessionID == sessionID }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It stops if it's running and leaves the list. Its conversation stays on the computer.")
        }
        .sheet(isPresented: $showStatus) {
            if let s = store?.session(sessionID), let store { StatusSheet(session: store.withLive(s), store: store) }
        }
        .sheet(isPresented: $showFiles) { AgentFilesView(sessionID: sessionID) }
        .sheet(isPresented: $showSession) { SessionSheet(sessionID: sessionID) }
        .sheet(isPresented: $showTelemetry) {
            if let s = store?.session(sessionID) { TelemetrySheet(session: s) }
        }
        .sheet(isPresented: $showCheckpoints) {
            if let s = store?.session(sessionID) { CheckpointsSheet(session: s) }
        }
        .navigationDestination(isPresented: $showSubagents) { SubagentListView(sessionID: sessionID) }
    }

    /// The card to show on this screen: a question, a permission request or a failure.
    private func card(_ s: Session, store: ClientStore) -> Attention? {
        if let failure = store.failureCard(for: s.id) { return failure }
        return store.attention.first { $0.sessionID == s.id && ($0.kind == .permission || $0.kind == .question) }
    }

    @ViewBuilder
    private func content(_ s: Session, store: ClientStore, link: any MacLink) -> some View {
        let card = card(s, store: store)
        let current = mode(s)
        VStack(alignment: .leading, spacing: QI.Metric.space2) {
            statusRow(s, store: store)
            if s.chatMode != true, readable.available == true {
                Picker("Agent view", selection: Binding(get: { current ?? .terminal }, set: { setMode(s, $0) })) {
                    Text("Terminal").tag(Mode.terminal)
                    Text("Activity").tag(Mode.readable)
                }.pickerStyle(.segmented)
            }
            if let task = store.tasks.first(where: { $0.id == s.taskID }) {
                TaskOutcome(task: task)
            }
            if let helpers = store.subagents[s.id], !helpers.isEmpty { SubagentsLink(session: s, list: helpers) }
            RemoteJobStrip(sessionID: s.id)
            if readable.available == false, let why = readable.reason {
                Text(why).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            }
            if current == .terminal, let card {
                Button { model.presentApproval(card.id, on: computer?.id) } label: {
                    noticeBar(card.title, action: card.failure != nil ? "Open" : "Answer", failed: card.failure != nil)
                }
                .buttonStyle(.plain)
            }
            // What this agent (usually a coordinator) proposed and is waiting on: agents to start and the like.
            let proposed = (computer?.pendingProposals ?? []).filter { $0.sessionID == s.id }
            if let first = proposed.first {
                Button { model.openProposal(first.id, on: computer?.id) } label: {
                    noticeBar(proposed.count == 1 ? first.title : "\(proposed.count) proposals wait for you", action: "Review", failed: false)
                }
                .buttonStyle(.plain)
            }
            switch current {
            case .terminal?:
                TerminalPane(link: link, session: s, typing: $directKeys, draft: $draft,
                             canSuggest: card == nil && draft.isEmpty && attach.isEmpty && !sending)
                    .opensLinks(sessionID: s.id)
                    .id(s.runKey)
                    .onDisappear { directKeys = false }
            case .readable?:
                ReadableView(readable: readable, attention: card, session: s)
                    .environment(\.imageGallery, readable.gallery)
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: draftKey, initial: true) { _, key in
            guard let key else { return }
            draft = UserDefaults.standard.string(forKey: key) ?? ""
        }
        .onChange(of: draft) { _, text in
            guard let key = draftKey else { return }
            if text.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set(text, forKey: key) }
        }
        // Availability check on open (also keeps the Mac's 10 minute watch lease fresh), and refetch
        // whenever the Mac says this session's turns changed, but only while Readable is on screen.
        .task(id: s.id) {
            chosenMode = nil
            readable.resetPending()
            readable.seenRevision = store.live(s.id).turnsRevision
            await readable.refresh(store: store, sessionID: s.id)
        }
        .task(id: current == .readable) {
            // Keepalive for the Mac's 10 minute watch lease; not a content poll.
            while current == .readable, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(480))
                if current == .readable, !Task.isCancelled { await readable.refresh(store: store, sessionID: s.id) }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await readable.refresh(store: store, sessionID: s.id) } }
        }
        // A fetch made while the link was down (opening from a notification, coming back from the
        // background) failed, and turns that changed meanwhile sent no event: fetch again once it's up.
        .onChange(of: store.connected) { was, up in
            if up, !was { Task { await readable.refresh(store: store, sessionID: s.id, restart: true) } }
        }
        // What the Mac reports about messages sent from here: sending, delivered, not delivered.
        .onChange(of: readable.followedStates(in: store.deliveries)) { _, _ in
            readable.track(store.deliveries, store: store)
        }
        // Only for a change after the open fetch: the open fetch above already covers the revision it saw,
        // so switching to Readable doesn't issue a second one.
        // Also while the Reader is unavailable: Antigravity names its conversation only at the first message,
        // and the Mac's turns event then is what brings the Reader back.
        .task(id: current == .readable || readable.available == false ? store.live(s.id).turnsRevision : -1) {
            let rev = store.live(s.id).turnsRevision
            guard current == .readable || readable.available == false, readable.seenRevision != rev else { return }
            let bumps = rev - (readable.seenRevision ?? rev)
            readable.seenRevision = rev
            // A page the daemon pushed already brought the Reader up to date: no pull for this change.
            if bumps > 0, readable.spendPush(bumps: bumps) { return }
            await readable.refresh(store: store, sessionID: s.id)
        }
        // Pages the daemon pushes (`readerDelta`) are applied as they come; one that doesn't fit what is
        // held falls back to the pull.
        .onChange(of: store.live(s.id).readerDelta) { _, push in
            guard let push, current == .readable else { return }
            if !readable.applyPush(push, sessionID: s.id) { Task { await readable.refresh(store: store, sessionID: s.id) } }
        }
        .padding(.horizontal, QI.Metric.readerSidePadding)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                if current == .readable, s.backgroundTasks?.isEmpty == false { BackgroundTasksChip(session: s) }
                ReaderV2Bar(session: s, sendMode: $sendMode)
                if current == .readable { ReadableStatusLine(session: s, metrics: store.live(s.id).metrics) }
                // The Reader shows what became of a message in the conversation; the terminal can't, so say it here.
                if current != .readable, let last = readable.pending.last {
                    TerminalDeliveryLine(message: last) {
                        HStack(spacing: 10) {
                            if !directKeys, !link.isReadOnly, store.connected,
                               last.delivery == .checking, last.canRetrySameRequest {
                                Button("Check status") {
                                    let id = last.id
                                    Task { await readable.retrySameRequest(id, store: store) }
                                }.font(QI.Typo.secondary)
                            }
                            if !directKeys, !link.isReadOnly, draft.isEmpty, attach.isEmpty,
                               last.delivery == .missing || last.delivery == .checking {
                                Button("Edit draft") { draft = last.text }.font(QI.Typo.secondary)
                            }
                        }
                    }
                }
                if link.isReadOnly {
                    if current != .terminal { Text("This phone is watch only.").font(QI.Typo.secondary) }
                } else if !directKeys || current != .terminal {
                    if !store.connected { Label("Offline · Drafts stay on this phone", systemImage: "wifi.slash").font(QI.Typo.secondary) }
                    composer(s)
                }
            }
        }
    }

    /// A one-line bar above the terminal for a card or a proposal, which open on their sheet.
    private func noticeBar(_ title: String, action: String, failed: Bool) -> some View {
        HStack(spacing: QI.Metric.space2) {
            Circle().fill(failed ? QI.error : QI.attention).frame(width: QI.Metric.markDot, height: QI.Metric.markDot)
            Text(title).foregroundStyle(QI.text).lineLimit(1)
            Spacer()
            Text(action).fontWeight(.semibold).foregroundStyle(QI.accent)
        }
        .font(QI.Typo.secondary)
        .padding(.vertical, 10).padding(.horizontal, QI.Metric.cardPaddingHorizontal)
        .background(QI.panel, in: RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous))
    }

    /// The agent's name in the bar, on up to two lines. It has the bar to itself: sharing it with the
    /// state and the status line left room for a dozen letters. Tapping it opens the status sheet,
    /// which has the whole name when two lines aren't enough.
    private func header(_ s: Session, store: ClientStore) -> some View {
        Button { showStatus = true } label: {
            HStack(alignment: .center, spacing: QI.Metric.space2) {
                HarnessLogo(harnessID: s.harnessID, glyph: store.harness(s.harnessID)?.glyph ?? "terminal")
                Text(s.displayTitle)
                    .font(QI.Typo.rowStrong).foregroundStyle(QI.text)
                    .lineLimit(2).minimumScaleFactor(0.8).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // A bar item is sized to its text on one line and then cut, so it gets its width here: the
            // screen less the back button and the two buttons on the right.
            .frame(width: max(140, width - Self.barButtons), height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The bar is 44 points high whatever the text size.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityLabel(s.displayTitle)
        .accessibilityHint("Shows the agent's status.")
    }

    /// Back button, usage and menu buttons with the bar's margins and gaps.
    private static let barButtons: CGFloat = 200

    /// The agent's state and status line, under the bar.
    private func statusRow(_ s: Session, store: ClientStore) -> some View {
        HStack(spacing: QI.Metric.space2) {
            if let chip = SessionPresentation.chip(s, failed: store.failureCard(for: s.id) != nil) {
                Text(chip.text)
                    .font(QI.Typo.chip).foregroundStyle(chip.color).fixedSize()
                    .padding(.horizontal, QI.Metric.space2).padding(.vertical, 3)
                    .overlay(Capsule().strokeBorder(chip.color.opacity(0.4), lineWidth: 1))
            }
            StatusChipLine(store: store, session: s) { showStatus = true }
            Spacer(minLength: 0)
        }
    }

    /// One-writer handoff between the chat driver and the terminal; the view follows the answer.
    private func handoff(_ s: Session, toChat: Bool) {
        Task {
            let ok = await computer?.run(.handoffSession(id: s.id, toChatMode: toChat)) ?? false
            guard ok else { return }
            setMode(s, toChat ? .readable : .terminal)
        }
    }

    private func harnessInfo(_ s: Session) -> HarnessInfo? { computer?.store.harnesses.first { $0.id == s.harnessID } }

    @ViewBuilder
    private func composer(_ s: Session) -> some View {
        if SessionPresentation.isRunning(s) {
            let working = s.state == .working
            // Not connected: Send is off, so the field never clears a message that can't go.
            DictationField(text: $draft, prompt: "Message the agent", isBusy: sending || computer?.store.connected != true, attachments: attach,
                           sendLabel: working ? (sendMode == .steer ? "Steer" : "Queue") : "Send") { text in
                guard let store = computer?.store, store.connected, computer?.link.isReadOnly == false else {
                    draft = text
                    return
                }
                sending = true
                // The uploaded files' paths go after the text, as the Mac's composer writes them.
                let full = attach.message(text)
                attach.clear()
                Task {
                    // The message shows in the conversation at once, with what became of it.
                    Haptics.tap()
                    // While the agent works, a v2 daemon takes the message as a queue or steer one.
                    let mode: MessageMode? = computer?.store.supports(DaemonFeature.chatDriversV2, evidence: s.driverCapabilities != nil) == true && s.driverCapabilities != nil && s.state == .working ? sendMode : nil
                    await readable.deliver(full, store: store, sessionID: s.id, mode: mode)
                    sending = false
                }
            }
            // Not `.interactive()`: interactive glass handles touches itself, and taps on the message
            // field inside it often never reached the field, so the keyboard didn't come up.
            .glassEffect(.regular, in: .rect(cornerRadius: QI.Metric.radiusComposer))
            .padding(.horizontal, QI.Metric.readerSidePadding).padding(.bottom, 6)
        } else {
            Button(s.canResumeConversation == true ? "Resume" : "Start again") {
                Task { await computer?.run(.resumeSession(id: s.id)) }
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.horizontal, QI.Metric.readerSidePadding).padding(.bottom, 6)
        }
    }

    /// The agent "..." menu, in the groups every client uses: Control, View, Session, then Remove.
    /// Items that don't apply are left out.
    @ViewBuilder
    private func menu(_ s: Session) -> some View {
        let store = computer?.store
        let running = SessionPresentation.isRunning(s)
        let v2 = store?.supports(DaemonFeature.chatDriversV2, evidence: s.driverCapabilities != nil) == true
        let caps = v2 ? s.driverCapabilities : nil
        let chatFirst = store?.supports(DaemonFeature.chatFirst, evidence: false) == true
        let reading = mode(s) == .readable
        let helpers = store?.subagents[s.id] ?? []
        let h = harnessInfo(s)
        let hasModelChoices = !(h?.models ?? []).isEmpty || !(h?.effortLevels ?? []).isEmpty
        let permissionModes = store.flatMap { SessionSheet.permissionModes(s, store: $0) }
        Menu {
            Section {
                if running {
                    Button(role: .destructive) {
                        Task { await computer?.run(.stopSession(id: s.id), secured: "Stop this agent") }
                    } label: { Label("Stop agent", systemImage: "stop.fill") }
                    Button {
                        Task { await computer?.run(.restartSession(id: s.id, whenIdle: false), secured: "Restart this agent") }
                    } label: { Label("Restart", systemImage: "arrow.clockwise") }
                } else {
                    Button { Task { await computer?.run(.resumeSession(id: s.id)) } } label: { Label("Resume", systemImage: "play") }
                }
                // Compact: when the driver says it can; against a daemon from before chat-first, as before.
                if running, chatFirst ? caps?.compact == true : s.harnessID == "claude" {
                    Button { Task { await computer?.run(.sessionAction(sessionID: s.id, action: .compact)) } } label: {
                        Label("Compact", systemImage: "arrow.down.right.and.arrow.up.left") }
                }
                if s.harnessID == "claude", running {
                    Button { Task { await computer?.run(.sessionAction(sessionID: s.id, action: .handOff)) } } label: {
                        Label("Hand off", systemImage: "arrowshape.turn.up.right") }
                    Button { Task { await computer?.run(.sessionAction(sessionID: s.id, action: .fork)) } } label: {
                        Label("Fork", systemImage: "arrow.triangle.branch") }
                }
            }
            Section {
                if reading {
                    // Show all lists every step, thought and CLI note; Hide successful folds the work between
                    // messages; Zen keeps only the conversation and what needs you.
                    Picker(selection: $visibility) {
                        ForEach(ReadableVisibility.allCases) { v in Label(v.label, systemImage: v.icon).tag(v) }
                    } label: {
                        Label("Steps", systemImage: visibility.icon)
                    }
                    .pickerStyle(.menu)
                    Button { withAnimation(.snappy) { finding = true } } label: { Label("Find", systemImage: "magnifyingglass") }
                }
                if !helpers.isEmpty {
                    Button { showSubagents = true } label: { Label("Subagents (\(helpers.count))", systemImage: "arrow.triangle.branch") }
                }
                if let caps, running, s.chatMode == true, caps.canHandoffToTerminal {
                    Button { handoff(s, toChat: false) } label: {
                        Label { Text("Open in Terminal"); Text("Opens on the computer") } icon: { Image(systemName: "terminal") }
                    }
                } else if caps != nil, running, s.chatMode != true {
                    Button {
                        if s.state == .working { confirmBackToChat = true } else { handoff(s, toChat: true) }
                    } label: { Label("Back to chat", systemImage: "bubble.left.and.text.bubble.right") }
                }
                // A session that isn't a chat can show its Reader or its terminal.
                if s.chatMode != true, readable.available == true {
                    if reading {
                        Button { setMode(s, .terminal) } label: { Label("Show terminal", systemImage: "terminal") }
                    } else {
                        Button { setMode(s, .readable) } label: { Label("Show Reader", systemImage: "text.bubble") }
                    }
                }
            }
            Section {
                if hasModelChoices {
                    Button { showSession = true } label: { Label("Model and effort", systemImage: "cpu") }
                }
                if permissionModes != nil, computer?.link.isReadOnly != true {
                    Button { showSession = true } label: {
                        Label { Text("Permissions"); Text(s.permissionMode.map(permissionModeLabel) ?? "Default") } icon: { Image(systemName: "lock.shield") }
                    }
                }
                if caps?.checkpoints == true {
                    Button { showCheckpoints = true } label: { Label("Checkpoints", systemImage: "clock.arrow.circlepath") }
                }
                Button { showFiles = true } label: { Label("Files", systemImage: "doc.on.doc") }
                if store?.supports(DaemonFeature.telemetryReport) == true {
                    Button { showTelemetry = true } label: { Label("Usage", systemImage: "chart.bar") }
                }
                // A coordinator is always shown as "Coordinator", so a new name would never appear.
                if !s.isCoordinator {
                    Button { newTitle = s.title; renaming = true } label: { Label("Rename…", systemImage: "pencil") }
                }
                // A name the owner gave is pinned; turning this on hands naming back to JoinerCode.
                if !s.isCoordinator, s.titleSource != nil {
                    Toggle(isOn: Binding(get: { s.titleSource == .auto }, set: { on in
                        if on { Task { await computer?.run(.setSessionAutoTitle(id: s.id, enabled: true)) } }
                    })) { Label("Name automatically", systemImage: "wand.and.stars") }
                    .disabled(s.titleSource == .auto)
                }
            }
            Section {
                Button(role: .destructive) { confirmRemove = true } label: { Label("Remove", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More actions")
    }
}

/// The status line under the agent's title: worktree (or branch), changes, pull request, the remote
/// build host and context, read from `store.live` so a metrics tick redraws only this line. Tapping it
/// opens every row. With nothing to say it names the project and harness.
private struct StatusChipLine: View {
    var store: ClientStore
    var session: Session
    var open: () -> Void

    var body: some View {
        let s = store.withLive(session)
        let failing = (s.pr?.failing.isEmpty == false)
        Button(action: open) {
            HStack(spacing: 0) {
                Text(segments(s).joined(separator: " · ")).foregroundStyle(QI.textMuted)
                if let pr = s.pr {
                    Text(" · PR \(pr.number)").foregroundStyle(failing ? QI.errorText : QI.textMuted)
                }
                if let c = s.metrics?.contextPercent {
                    Text(" · \(Int(c.rounded()))%").foregroundStyle(c >= 90 ? QI.attentionText : QI.textMuted)
                }
            }
            .font(QI.Typo.chip)
            .lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows the worktree, changes, pull request and context.")
    }

    private func segments(_ s: Session) -> [String] {
        var parts: [String] = []
        if let w = s.worktree {
            let name = (w.path as NSString).lastPathComponent
            parts.append(name.isEmpty ? w.branch : name)
        }
        if let c = s.changes, c.insertions + c.deletions > 0 { parts.append("+\(c.insertions) -\(c.deletions)") }
        if let job = RemoteJobNotices.live(for: s.id, in: store.remoteJobs) { parts.append(job.host) }
        if parts.isEmpty {
            parts = [store.project(s.projectID)?.name, store.harness(s.harnessID)?.displayName ?? s.harnessID]
                .compactMap { $0 }.filter { !$0.isEmpty }
        }
        return parts
    }
}

/// Every row behind the status line: worktree, branch, changes, pull request, context, cost, model and
/// effort, and the remote build job.
struct StatusSheet: View {
    @Environment(\.dismiss) private var dismiss
    var session: Session
    var store: ClientStore

    var body: some View {
        let s = session
        NavigationStack {
            List {
                // The bar cuts a very long name; this is where it can be read whole.
                Section { Text(s.displayTitle).font(QI.Typo.rowStrong).foregroundStyle(QI.text).textSelection(.enabled).hairlineRow() }
                if let w = s.worktree {
                    Section {
                        row("Worktree", (w.path as NSString).lastPathComponent)
                        row("Branch", w.branch)
                        row("Based on", w.baseRef)
                    } header: { SectionLabel("Worktree") }
                }
                Section {
                    if let c = s.changes {
                        row("Files changed", "\(c.filesChanged)")
                        row("Added", "+\(c.insertions)")
                        row("Removed", "-\(c.deletions)")
                    } else {
                        Text("No changes yet.").foregroundStyle(QI.textMuted).hairlineRow()
                    }
                } header: { SectionLabel("Changes") }
                if let pr = s.pr {
                    Section {
                        row("Pull request", "#\(pr.number) \(pr.state.rawValue)")
                        if pr.checksTotal > 0 { row("Checks", "\(pr.checksPassed) of \(pr.checksTotal) passed") }
                        ForEach(pr.failing, id: \.self) { Text($0).foregroundStyle(QI.errorText).hairlineRow() }
                    } header: { SectionLabel("Pull request") }
                }
                if let m = s.metrics {
                    Section {
                        if let c = m.contextPercent { row("Context", "\(Int(c.rounded()))%") }
                        if let t = m.contextTokens, let w = m.contextWindow { row("Tokens", "\(t.formatted()) of \(w.formatted())") }
                        if let h = m.cacheHitPercent ?? s.cacheHitRate.map({ $0 * 100 }) { row("Cache hit", "\(Int(h.rounded()))%") }
                        if let cost = m.costUSD { row("Cost", cost.formatted(.currency(code: "USD"))) }
                    } header: { SectionLabel("Context") }
                }
                Section {
                    row("Model", s.metrics?.model ?? s.model.map { m in
                        store.harnesses.first { $0.id == s.harnessID }?.models?.first { $0.id == m }?.label ?? m } ?? "Default")
                    row("Effort", (s.metrics?.effort ?? s.effort)?.capitalized ?? "Default")
                    row("Harness", store.harness(s.harnessID)?.displayName ?? s.harnessID)
                    if let a = store.account(s.accountID)?.label { row("Account", a) }
                } header: { SectionLabel("Model and effort") }
                if let job = RemoteJobNotices.live(for: s.id, in: store.remoteJobs) {
                    Section {
                        row("Host", job.host)
                        row("Job", RemoteJobNotices.stripText(job))
                    } header: { SectionLabel("Remote job") }
                }
            }
            .hairlineList()
            .navigationTitle("Status")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(QI.bg)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(QI.textMuted); Spacer(); Text(v).foregroundStyle(QI.text).monospacedDigit().lineLimit(1) }
            .accessibilityElement(children: .combine)
            .hairlineRow()
    }
}

/// Keep the worker's report alongside the separate verifier verdict.
private struct TaskOutcome: View {
    let task: BoardTask
    var body: some View {
        DisclosureGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(task.title).fontWeight(.semibold)
                    if let note = task.note, !note.isEmpty { Text(note) }
                    if let check = task.verification {
                        if let note = check.note { Text(note).foregroundStyle(QI.textMuted) }
                        ForEach(check.problems.indices, id: \.self) { index in
                            Text(check.problems[index]).foregroundStyle(QI.errorText)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(maxHeight: 144)
        } label: {
            let state = task.verification.map { "Checks \($0.state.rawValue)" } ?? "Task update"
            Text("#\(task.number) · \(state)").lineLimit(1)
        }.font(QI.Typo.secondary)
    }
}

private struct TerminalDeliveryLine<Actions: View>: View {
    var message: ReadableModel.Pending
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        TimelineView(.periodic(from: message.at, by: 30)) { ctx in
            if let text = text(now: ctx.date) {
                HStack {
                    Label(text, systemImage: icon)
                        .font(QI.Typo.secondary).foregroundStyle(message.delivery == .missing ? QI.errorText : QI.textMuted)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    actions()
                }.padding(.horizontal, 20)
            }
        }
    }

    private func text(now: Date) -> String? {
        switch message.delivery {
        case .sending: "Sending"
        case .checking: message.reason ?? "Delivery unconfirmed. Check before resending."
        case .queued: "Waits until the agent is ready for it"
        case .missing: "Not delivered" + (message.reason.map { ": \($0)" } ?? "")
        case .sent: now.timeIntervalSince(message.at) < 60 ? "Sent to computer" : nil
        case .delivered: now.timeIntervalSince(message.at) < 60 ? "Delivered" : nil
        }
    }

    private var icon: String {
        switch message.delivery {
        case .sending, .checking: "arrow.up.circle"
        case .queued: "clock"
        case .missing: "exclamationmark.circle"
        case .sent: "arrow.up.circle"
        case .delivered: "checkmark.circle"
        }
    }
}
