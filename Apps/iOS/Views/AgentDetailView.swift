import SwiftUI
import JoinerProtocol
import JoinerCore

struct AgentDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.scenePhase) private var scenePhase
    var sessionID: SessionID
    @State private var chosenMode: Mode?
    @State private var readable = ReadableModel()
    @State private var draft = ""
    @State private var attach = AttachmentComposer()
    @State private var sending = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var showChanges = false
    @State private var showFiles = false
    @State private var finding = false
    @AppStorage(ReadableModel.detailedKey) private var detailed = false

    /// The raw values are stored per harness (`viewMode.<harness>`), so they stay as they were; `title`
    /// is what the picker shows, and matches the Mac's word for the conversation view.
    enum Mode: String, CaseIterable {
        case terminal = "Terminal", readable = "Readable"
        var title: String { self == .terminal ? "Terminal" : "Reader" }
    }

    /// What the owner picked for this harness, else Readable when the session has turns, else Terminal.
    /// Nil while the Reader's availability is still unknown and nothing was picked: the screen shows a
    /// placeholder then, so the terminal isn't attached just to be torn down a moment later.
    private func mode(_ s: Session) -> Mode? {
        if let chosenMode { return chosenMode }
        if let saved = UserDefaults.standard.string(forKey: "viewMode.\(s.harnessID)").flatMap(Mode.init(rawValue:)) { return saved }
        if let available = readable.available { return available ? .readable : .terminal }
        // A failed first fetch shows its error (with a retry) in the Reader rather than a spinner forever.
        return readable.loadError != nil ? .readable : nil
    }

    private func modeBinding(_ s: Session) -> Binding<Mode> {
        Binding(get: { mode(s) ?? .readable }, set: { new in
            chosenMode = new
            UserDefaults.standard.set(new.rawValue, forKey: "viewMode.\(s.harnessID)")
        })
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
        .background(JC.bg)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let s = store?.session(sessionID) {
                let reading = (readable.available == false ? .terminal : mode(s)) == .readable
                if finding && reading {
                    // Find takes the bar's middle and its trailing button while open.
                    ToolbarItem(placement: .principal) { ReadableFindField(readable: readable) }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { withAnimation(.snappy) { finding = false } }.fontWeight(.semibold)
                    }
                } else {
                    // The view switch sits in the bar, so the conversation starts right under the header.
                    if readable.available != false {
                        ToolbarItem(placement: .principal) {
                            Picker("View", selection: modeBinding(s)) {
                                ForEach(Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .fixedSize()
                        }
                    }
                    if reading {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { withAnimation(.snappy) { finding = true } } label: { Image(systemName: "magnifyingglass") }
                                .accessibilityLabel("Find in conversation")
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
        .sheet(isPresented: $showChanges) {
            if let s = store?.session(sessionID) { ChangesSheet(session: s) }
        }
        .sheet(isPresented: $showFiles) { AgentFilesView(sessionID: sessionID) }
    }

    @ViewBuilder
    private func content(_ s: Session, store: ClientStore, link: any MacLink) -> some View {
        let attention = store.attention(for: s.id)
        let current: Mode? = readable.available == false ? .terminal : mode(s)
        VStack(alignment: .leading, spacing: 10) {
            header(s, store: store, attention: attention)
            // The Reader's status line at the bottom already shows model, effort and context.
            if current != .readable { LiveContextLine(store: store, session: s, line: contextLine) }
            if let helpers = store.subagents[s.id], !helpers.isEmpty { SubagentsLink(session: s, list: helpers) }
            RemoteJobStrip(sessionID: s.id)
            if readable.available == false, let why = readable.reason {
                Text(why).font(.footnote).foregroundStyle(JC.text2)
            }
            if current == .terminal, let attention, attention.kind == .permission || attention.kind == .question {
                Button { model.presentApproval(attention.id, on: computer?.id) } label: {
                    HStack {
                        Image(systemName: "exclamationmark.bubble")
                        Text(attention.title).lineLimit(1)
                        Spacer()
                        Text("Answer").fontWeight(.semibold)
                    }
                    .font(.subheadline).foregroundStyle(JC.amber)
                    .padding(.vertical, 10).padding(.horizontal, 14)
                    .background(JC.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            // What this agent (usually a coordinator) proposed and is waiting on: agents to start and the like.
            let proposed = (computer?.pendingProposals ?? []).filter { $0.sessionID == s.id }
            if let first = proposed.first {
                Button { model.openProposal(first.id, on: computer?.id) } label: {
                    HStack {
                        Image(systemName: "checkmark.seal")
                        Text(proposed.count == 1 ? first.title : "\(proposed.count) proposals wait for you").lineLimit(1)
                        Spacer()
                        Text("Review").fontWeight(.semibold)
                    }
                    .font(.subheadline).foregroundStyle(JC.amber)
                    .padding(.vertical, 10).padding(.horizontal, 14)
                    .background(JC.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            switch current {
            case .terminal?:
                TerminalPane(link: link, session: s)
            case .readable?:
                ReadableView(readable: readable,
                             attention: attention.flatMap { $0.kind == .permission || $0.kind == .question ? $0 : nil },
                             session: s)
                    .environment(\.imageGallery, readable.gallery)
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Availability check on open (also keeps the Mac's 10 minute watch lease fresh), and refetch
        // whenever the Mac says this session's turns changed, but only while Readable is on screen.
        .task(id: s.id) {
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
        // and the Mac's turns event then is what brings the Reader (and the switch) back.
        .task(id: current == .readable || readable.available == false ? store.live(s.id).turnsRevision : -1) {
            let rev = store.live(s.id).turnsRevision
            guard current == .readable || readable.available == false, readable.seenRevision != rev else { return }
            readable.seenRevision = rev
            await readable.refresh(store: store, sessionID: s.id)
        }
        .padding(.horizontal, 20)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                if current == .readable { ReadableStatusLine(session: s, metrics: store.live(s.id).metrics) }
                // The Reader shows what became of a message in the conversation; the terminal can't, so say it here.
                if current != .readable, let last = readable.pending.last { TerminalDeliveryLine(message: last) }
                composer(s)
            }
        }
    }

    private func header(_ s: Session, store: ClientStore, attention: Attention?) -> some View {
        let project = store.project(s.projectID)?.name ?? ""
        let harness = store.harness(s.harnessID)?.displayName ?? s.harnessID
        let account = store.account(s.accountID)?.label
        let style = SessionPresentation.style(s, attention: attention)
        return HStack(spacing: 12) {
            HarnessLogo(harnessID: s.harnessID, glyph: store.harness(s.harnessID)?.glyph ?? "terminal")
            VStack(alignment: .leading, spacing: 2) {
                Text(s.title).font(.title3.weight(.semibold)).foregroundStyle(JC.text).lineLimit(1)
                Text([project, harness, account].compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote).foregroundStyle(JC.text2).lineLimit(1)
            }
            Spacer(minLength: 8)
            StateLabel(style: style)
        }
    }

    fileprivate func contextLine(_ s: Session) -> String? {
        var parts: [String] = []
        if let c = s.metrics?.contextPercent { parts.append("Context \(Int(c.rounded()))%") }
        if let h = s.metrics?.cacheHitPercent { parts.append("Cache hit \(Int(h.rounded()))%") }
        if let m = s.metrics?.model { parts.append(m) }
        else if let m = s.model { parts.append(harnessInfo(s)?.models?.first { $0.id == m }?.label ?? m) }
        if let e = s.metrics?.effort ?? s.effort { parts.append(e) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func harnessInfo(_ s: Session) -> HarnessInfo? { computer?.store.harnesses.first { $0.id == s.harnessID } }

    /// Model and effort submenus. A running agent restarts with the choice once it's idle.
    @ViewBuilder
    private func modelMenus(_ s: Session) -> some View {
        let h = harnessInfo(s)
        if let models = h?.models, !models.isEmpty {
            Menu {
                Picker("Model", selection: Binding(get: { s.model }, set: { setModel(s, model: $0, effort: s.effort) })) {
                    Text("Default").tag(String?.none)
                    ForEach(models) { Text($0.label).tag(Optional($0.id)) }
                }
            } label: { Label("Model", systemImage: "cpu") }
        }
        if let levels = h?.effortLevels, !levels.isEmpty {
            Menu {
                Picker("Effort", selection: Binding(get: { s.effort }, set: { setModel(s, model: s.model, effort: $0) })) {
                    Text("Default").tag(String?.none)
                    ForEach(levels, id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                }
            } label: { Label("Effort", systemImage: "gauge.with.dots.needle.50percent") }
        }
    }

    private func setModel(_ s: Session, model m: String?, effort: String?) {
        ModelPreference.save(m, effort: effort, for: s.harnessID, role: s.role)
        Task { await computer?.run(.setSessionModel(id: s.id, model: m, effort: effort)) }
    }

    @ViewBuilder
    private func composer(_ s: Session) -> some View {
        if SessionPresentation.isRunning(s) {
            // Not connected: Send is off, so the field never clears a message that can't go.
            DictationField(text: $draft, prompt: "Message the agent", isBusy: sending || computer?.store == nil, attachments: attach) { text in
                guard let store = computer?.store else { return }
                sending = true
                // The uploaded files' paths go after the text, as the Mac's composer writes them.
                let full = attach.message(text)
                attach.clear()
                Task {
                    // The message shows in the conversation at once, with what became of it.
                    Haptics.tap()
                    await readable.deliver(full, store: store, sessionID: s.id)
                    sending = false
                }
            }
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 28))
            .padding(.horizontal, 16).padding(.bottom, 6)
        } else {
            Button(s.canResumeConversation == true ? "Resume conversation" : "Start again") {
                Task { await computer?.run(.resumeSession(id: s.id)) }
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.horizontal, 20).padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private func menu(_ s: Session) -> some View {
        Menu {
            if SessionPresentation.isRunning(s) {
                Button(role: .destructive) {
                    Task { await computer?.run(.stopSession(id: s.id), secured: "Stop this agent") }
                } label: { Label("Stop", systemImage: "stop.circle") }
                Button {
                    Task { await computer?.run(.restartSession(id: s.id, whenIdle: false), secured: "Restart this agent") }
                } label: { Label("Restart", systemImage: "arrow.clockwise") }
            } else {
                Button { Task { await computer?.run(.resumeSession(id: s.id)) } } label: { Label("Resume", systemImage: "play.circle") }
            }
            Button { newTitle = s.title; renaming = true } label: { Label("Rename", systemImage: "pencil") }
            // A name the owner gave is pinned; this hands naming back to JoinerCode.
            if !s.isCoordinator, s.titleSource == .owner {
                Button { Task { await computer?.run(.setSessionAutoTitle(id: s.id, enabled: true)) } } label: {
                    Label("Auto-name", systemImage: "wand.and.stars") }
            } else if !s.isCoordinator, s.titleSource == .auto {
                Text("Named automatically")
            }
            // The clean view folds the work between messages; details show every step, thought and CLI note.
            Toggle(isOn: $detailed) { Label("Show every step", systemImage: "list.bullet.indent") }
            modelMenus(s)
            Button { showFiles = true } label: { Label("Files", systemImage: "doc.on.doc") }
            Button { showChanges = true } label: { Label("Changes summary", systemImage: "plusminus") }
            if s.harnessID == "claude", SessionPresentation.isRunning(s) {
                Divider()
                Button { Task { await computer?.run(.sessionAction(sessionID: s.id, action: .fork)) } } label: {
                    Label("Fork", systemImage: "arrow.triangle.branch") }
                Button { Task { await computer?.run(.sessionAction(sessionID: s.id, action: .handOff)) } } label: {
                    Label("Hand off", systemImage: "arrowshape.turn.up.right") }
                Button { Task { await computer?.run(.sessionAction(sessionID: s.id, action: .compact)) } } label: {
                    Label("Compact", systemImage: "arrow.down.right.and.arrow.up.left") }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More actions")
    }
}


struct ChangesSheet: View {
    @Environment(\.dismiss) private var dismiss
    var session: Session

    var body: some View {
        NavigationStack {
            List {
                if let c = session.changes {
                    row("Files changed", "\(c.filesChanged)")
                    row("Added", "+\(c.insertions)")
                    row("Removed", "-\(c.deletions)")
                } else {
                    Text("No changes yet.").foregroundStyle(JC.text2).hairlineRow()
                }
                if let w = session.worktree { row("Branch", w.branch); row("Based on", w.baseRef) }
                if let pr = session.pr {
                    row("Pull request", "#\(pr.number) \(pr.state.rawValue)")
                    if pr.checksTotal > 0 { row("Checks", "\(pr.checksPassed) of \(pr.checksTotal) passed") }
                    ForEach(pr.failing, id: \.self) { Text($0).foregroundStyle(JC.red).hairlineRow() }
                }
            }
            .hairlineList()
            .navigationTitle("Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(JC.text2); Spacer(); Text(v).foregroundStyle(JC.text).monospacedDigit() }
            .hairlineRow()
    }
}

/// The context line reads the session's metrics from `store.live`, so a metrics tick redraws this
/// line and not the whole agent screen.
private struct LiveContextLine: View {
    var store: ClientStore
    var session: Session
    var line: (Session) -> String?
    var body: some View {
        if let text = line(store.withLive(session)) { Text(text).font(.footnote).foregroundStyle(JC.text2) }
    }
}

/// Under the message field in Terminal mode: what became of the last message sent from it. A delivered
/// one stops showing after a minute.
private struct TerminalDeliveryLine: View {
    var message: ReadableModel.Pending

    var body: some View {
        TimelineView(.periodic(from: message.at, by: 30)) { ctx in
            if let text = text(now: ctx.date) {
                Label(text, systemImage: icon)
                    .font(.footnote).foregroundStyle(message.delivery == .missing ? JC.red : JC.text2)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
            }
        }
    }

    private func text(now: Date) -> String? {
        switch message.delivery {
        case .sending: "Sending"
        case .checking: "Checking it reached the agent"
        case .queued: "Waits until the agent is ready for it"
        case .missing: "Not delivered" + (message.reason.map { ": \($0)" } ?? "")
        case .sent, .delivered: now.timeIntervalSince(message.at) < 60 ? "Delivered" : nil
        }
    }

    private var icon: String {
        switch message.delivery {
        case .sending, .checking: "arrow.up.circle"
        case .queued: "clock"
        case .missing: "exclamationmark.circle"
        case .sent, .delivered: "checkmark.circle"
        }
    }
}
