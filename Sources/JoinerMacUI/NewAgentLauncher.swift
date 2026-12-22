import SwiftUI
import JoinerProtocol

/// ⌘N launcher. Glass card over a dimmed window; Return starts, Escape cancels.
/// The top choice is what you start: an agent or the project's coordinator. Then project, harness,
/// account and the first message. Model, effort, worktree, tools and chat mode sit under "Options".
struct NewAgentLauncher: View {
    @Environment(AppModel.self) private var model
    @State private var projectID: ProjectID?
    @State private var coordinatorMode = false
    @State private var harnessID: HarnessID = "claude"
    @State private var accountID: AccountID?
    @State private var prompt = ""
    @State private var chosenModel: String?
    @State private var chosenEffort: String?
    @State private var worktreeOverride: Bool?
    /// The Options toggle that flips where this agent starts ("Start in the terminal" or "Start in chat").
    /// Off sends no `chatMode`, so the daemon's policy decides.
    @State private var flipStart = false
    /// Project, harness and account open as rows instead of the one summary line.
    @State private var showPicks = false

    private var chatChoice: LauncherChatChoice {
        LauncherChatChoice(harness: model.harness(harnessID), harnessID: harnessID,
                           chatFirst: model.has(DaemonFeature.chatFirst),
                           chatDriversV2: model.has(DaemonFeature.chatDriversV2),
                           coordinator: coordinatorMode, tournament: tournamentMode)
    }
    private static let maxTournamentSlots = 6
    @State private var tournamentMode = false
    @State private var tournamentHarnesses: Set<HarnessID> = []
    @State private var showOptions = false
    @FocusState private var focus: Bool

    private var project: Project? { projectID.flatMap { model.store.project($0) } }
    private var harnesses: [HarnessInfo] { model.store.harnesses }
    private var existingCoordinator: Session? {
        projectID.flatMap { id in model.store.sessions(in: id).first { $0.isCoordinator && $0.state != .exited } }
    }
    /// The installed agents that can coordinate, default first (Claude Code when it's there).
    private var coordinators: [HarnessInfo] { CoordinatorHarness.choices(harnesses) }
    /// Another agent already works in the project, so this one gets its own checkout by default.
    /// Its own worktree whenever another agent is live in the project, the coordinator included: a
    /// coordinator merges its workers' branches into the main folder, and an agent editing there blocks that.
    private var autoWorktree: Bool {
        projectID.map { id in model.store.sessions(in: id).contains { $0.state != .exited } } ?? false
    }
    private var accounts: [Account] { model.store.accounts.filter { $0.harnessID == harnessID } }
    private var selectedAccount: Account? { accountID.flatMap { id in accounts.first { $0.id == id } } }
    private var accountProblem: String? { selectedAccount?.refusal(for: harnessID) }
    private var coordinatorBlocked: Bool { existingCoordinator != nil || coordinators.isEmpty }
    /// The one-off choice: no code project. The daemon makes the General project on first use.
    private var isGeneral: Bool { projectID == Project.generalID }
    private var canStart: Bool {
        if let task = model.launcherTask {
            guard task.projectID == projectID, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  model.store.tasks.contains(task) else { return false }
        }
        return (project != nil || isGeneral) && accountProblem == nil && !(coordinatorMode && (coordinatorBlocked || isGeneral))
    }
    private var startTitle: String {
        if coordinatorMode { return "Start coordinator" }
        if tournamentMode && tournamentHarnesses.count >= 2 { return "Start tournament (\(tournamentHarnesses.count))" }
        return "Start agent"
    }

    var body: some View {
        ZStack(alignment: .top) {
            QI.scrim.opacity(0.35).ignoresSafeArea()
                .onTapGesture { model.closeLauncher() }
            VStack(alignment: .leading, spacing: 14) {
                if let task = model.launcherTask {
                    Text("Assign #\(task.number) · \(task.title)").font(QI.Typo.title).lineLimit(2)
                    if !model.store.tasks.contains(task) {
                        Text("This task changed. Reopen it on the board.").foregroundStyle(QI.attentionText)
                    }
                } else {
                    kindChoice
                }
                if showPicks || needsPicks {
                    if model.launcherTask == nil { projectRow }
                    harnessRow
                    accountRow
                } else {
                    picksSummary
                }
                promptField
                optionsSection
                buttons
            }
            .padding(18)
            .frame(width: 560)
            .glassSurface(.overlay, cornerRadius: JC.Radius.overlay)
            .shadow(color: QI.scrim.opacity(0.5), radius: 35, y: 24)
            .padding(.top, 90)
        }
        .onAppear(perform: setup)
        .onExitCommand { model.closeLauncher() }
    }

    // MARK: Setup

    private func setup() {
        projectID = model.launcherProject
        coordinatorMode = model.launcherCoordinator && !(existingCoordinator != nil)
        if let p = model.launcherPrompt { prompt = p; model.launcherPrompt = nil }
        if let p = project, let h = p.defaultAccounts.keys.first { harnessID = h }
        if !(harnesses.first { $0.id == harnessID }?.installed ?? false), let first = harnesses.first(where: \.installed) {
            harnessID = first.id
        }
        if coordinatorMode { harnessID = Self.coordinatorHarness(harnessID, in: harnesses) }
        accountID = defaultAccount(for: harnessID)
        loadModelChoice()
        focus = true
    }

    private func loadModelChoice() {
        (chosenModel, chosenEffort) = model.preferredModel(for: harnessID, role: coordinatorMode ? .coordinator : nil)
    }

    /// The project's usual account for this harness, unless it is over 85% of its usage window; then
    /// the account with the most room left (see `AccountPicker`).
    private func accountPick(for harness: HarnessID) -> AccountPicker.Pick {
        AccountPicker.pick(model.store.accounts, harnessID: harness, harnessName: model.harness(harness)?.displayName,
                           preferred: project?.defaultAccounts[harness])
    }

    private func defaultAccount(for harness: HarnessID) -> AccountID? { accountPick(for: harness).account?.id }

    private func setHarness(_ id: HarnessID) {
        harnessID = id; accountID = defaultAccount(for: id); flipStart = false; loadModelChoice()
    }

    private func setCoordinatorMode(_ on: Bool) {
        guard on != coordinatorMode else { return }
        if on && coordinatorBlocked { return }
        withAnimation(.smooth(duration: 0.2)) { coordinatorMode = on }
        let next = on ? Self.coordinatorHarness(harnessID, in: harnesses) : harnessID
        if next != harnessID { setHarness(next) } else { loadModelChoice() }
    }

    /// The agent a coordinator starts on when the launcher switches to one: Claude Code when it's installed,
    /// else the first installed one that can coordinate.
    static func coordinatorHarness(_ current: HarnessID, in harnesses: [HarnessInfo]) -> HarnessID {
        CoordinatorHarness.choices(harnesses).first?.id ?? current
    }

    private func pick(_ id: ProjectID?) {
        projectID = id
        accountID = defaultAccount(for: harnessID)
        if existingCoordinator != nil || id == Project.generalID { coordinatorMode = false }
    }

    // MARK: Rows

    /// The rows stay open while something in them needs a choice: no project yet, an account that
    /// can't be used here, or a coordinator already running.
    private var needsPicks: Bool { (project == nil && !isGeneral) || accountProblem != nil || existingCoordinator != nil }

    /// "tennis · Claude Code · Seat 4": project, harness and account on one line; a click opens the rows.
    private var picksSummary: some View {
        let parts = [isGeneral ? "General" : project?.name,
                     model.harness(harnessID)?.displayName,
                     accounts.isEmpty ? nil : (selectedAccount ?? accounts.first)?.label]
        return Button {
            withAnimation(.smooth(duration: 0.2)) { showPicks = true }
        } label: {
            HStack(spacing: 5) {
                DisclosureChevron(open: false)
                Text(parts.compactMap { $0 }.joined(separator: " · ")).font(JC.ui(JC.Size.body))
                    .lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(JC.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Change the project, harness or account")
    }

    private var kindChoice: some View {
        HStack(alignment: .top, spacing: 10) {
            kindCard("Agent", "Works on a task in this project", icon: "terminal", tint: nil, on: !coordinatorMode) {
                setCoordinatorMode(false)
            }
            kindCard("Coordinator", "Plans the work and runs other agents. Doesn't edit code",
                     icon: "safari", tint: JC.coordinatorTint, on: coordinatorMode,
                     disabledReason: projectID == nil ? nil : (isGeneral ? "Only for a project"
                                                              : existingCoordinator != nil ? "This project already has a coordinator"
                                                              : (coordinators.isEmpty ? "Needs Claude Code, Codex, OpenCode 2 or Pi" : nil))) {
                setCoordinatorMode(true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func kindCard(_ title: String, _ detail: String, icon: String, tint: Color?, on: Bool,
                          disabledReason: String? = nil, action: @escaping () -> Void) -> some View {
        let off = disabledReason != nil
        return Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: icon).font(JC.ui(JC.Size.body, weight: .semibold)).foregroundStyle(tint ?? Color.primary)
                    Text(title).font(JC.ui(JC.Size.large, weight: .semibold))
                }
                Text(disabledReason ?? detail).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
            .padding(12)
            .opacity(off ? 0.5 : 1)
            .background { if on { RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill((tint ?? QI.text).opacity(0.13)) } }
            .glassSurface(.pill, cornerRadius: JC.Radius.card)
            .overlay {
                RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous)
                    .strokeBorder(on ? (tint ?? QI.text).opacity(0.55) : .clear, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(off)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func labeled<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).frame(width: 64, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
        .font(JC.ui(JC.Size.body))
    }

    private var projectRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            labeled("Project") {
                Picker("Project", selection: Binding<ProjectID?>(get: { projectID }, set: { pick($0) })) {
                    if projectID == nil { Text("Choose a project").tag(ProjectID?.none) }
                    Text("General (no project)").tag(Optional(Project.generalID))
                    Divider()
                    ForEach(model.recentProjects.filter { !$0.isGeneral }) { p in Text(p.name).tag(Optional(p.id)) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                Button("Add folder…") { if let p = model.addProjectFromFolder() { pick(p.id) } }
                    .buttonStyle(.plain).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            }
            if isGeneral {
                Text("For one-off jobs like tidying a drive. Starts in ~/JoinerCode General and can work anywhere on this Mac.")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    .padding(.leading, 76)
            }
            if let c = existingCoordinator {
                HStack(spacing: 6) {
                    Text("This project already has a coordinator.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.coordinatorText.opacity(0.85))
                    Button("Go to it") { model.openProject(c.projectID, session: c.id); model.closeLauncher() }
                        .buttonStyle(.plain).font(JC.ui(JC.Size.label, weight: .semibold)).foregroundStyle(JC.coordinatorText)
                }
                .padding(.leading, 76)
            }
        }
    }

    private var harnessRow: some View {
        labeled("Harness") {
            Picker("Harness", selection: Binding<HarnessID>(get: { harnessID }, set: setHarness)) {
                ForEach(coordinatorMode ? coordinators : harnesses) { h in
                    Text(h.installed ? h.displayName : "\(h.displayName) (not installed)").tag(h.id)
                        .selectionDisabled(!h.installed)
                }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize()
            .help(coordinatorMode ? "Which agent plans the work. Only the ones JoinerCode can keep read-only are listed"
                                  : "Which agent program to run")
        }
    }

    private var accountRow: some View {
        let pick = accountPick(for: harnessID)
        return VStack(alignment: .leading, spacing: 6) {
            if !accounts.isEmpty {
                labeled("Account") {
                    Picker("Account", selection: Binding<AccountID>(get: { accountID ?? accounts[0].id }, set: { accountID = $0 })) {
                        let groups = Dictionary(grouping: accounts, by: \.effectiveProvider)
                        ForEach(AccountProvider.allCases.filter { groups[$0] != nil }, id: \.self) { p in
                            Section(groups[p]!.count == accounts.count && groups.count == 1 ? "" : p.displayName) {
                                ForEach(groups[p] ?? []) { a in
                                    let why = a.refusal(for: harnessID)
                                    Text(a.label + (a.effectiveAuth == .apiKey ? " · API key" : "")
                                         + (a.usage?.fraction.map { " · \(Int(($0 * 100).rounded()))% used" } ?? "")
                                         + (why.map { " · not allowed: \($0)" } ?? ""))
                                        .tag(a.id)
                                        .selectionDisabled(why != nil)
                                }
                            }
                        }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    .help("Which account it uses")
                }
                if let why = accountProblem {
                    note(why, color: JC.amberText)
                } else if let n = pick.note, accountID == pick.account?.id {
                    note(n)
                }
            }
        }
    }

    private func note(_ text: String, color: Color = JC.secondary) -> some View {
        Text(text).font(JC.ui(JC.Size.label)).foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true).padding(.leading, 76)
    }

    private var promptField: some View {
        LauncherPromptBox(text: $prompt, focus: $focus,
                          placeholder: coordinatorMode ? "What should it plan? (optional)" : "What should it work on? (optional)",
                          onReturn: start)
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.smooth(duration: 0.2)) { showOptions.toggle() }
            } label: {
                HStack(spacing: 5) {
                    DisclosureChevron(open: showOptions)
                    Text("Options").font(JC.ui(JC.Size.small))
                    if !showOptions { Text(optionsSummary).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary.opacity(0.8)) }
                }
                .foregroundStyle(JC.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showOptions {
                VStack(alignment: .leading, spacing: 10) {
                    if !(model.harness(harnessID)?.models ?? []).isEmpty || !(model.harness(harnessID)?.effortLevels ?? []).isEmpty {
                        HStack(spacing: 16) {
                            ModelEffortPickers(harness: model.harness(harnessID), model: $chosenModel, effort: $chosenEffort)
                            Spacer(minLength: 0)
                        }
                    }
                    if !coordinatorMode && !isGeneral {
                        Toggle("Own worktree", isOn: Binding(get: { worktreeOverride ?? autoWorktree }, set: { worktreeOverride = $0 }))
                            .toggleStyle(.checkbox)
                            .help("Works in a separate checkout so it doesn't collide with other agents. On by default when another agent is already running here.")
                    }
                    if let title = chatChoice.toggleTitle {
                        Toggle(title, isOn: $flipStart)
                            .toggleStyle(.checkbox)
                            .help(chatChoice.startsInChat
                                  ? "Runs this agent in a terminal instead of the Reader. Settings > Agents sets it for every agent."
                                  : "Runs this agent in the Reader instead of a terminal.")
                    }
                    if !coordinatorMode && !isGeneral {
                        let available = harnesses.filter { $0.installed && $0.id != "generic" }
                        if available.count >= 2 && model.launcherTask == nil {
                            Toggle("Compare agents (Best of N)", isOn: $tournamentMode)
                                .toggleStyle(.checkbox)
                                .help("Runs the task on several harnesses at once, each in its own worktree, and ranks the results on the Board.")
                                .onChange(of: tournamentMode) { _, on in
                                    if on && tournamentHarnesses.isEmpty {
                                        tournamentHarnesses = Set(available.prefix(2).map(\.id))
                                    }
                                }
                            if tournamentMode {
                                HStack(spacing: 8) {
                                    ForEach(available, id: \.id) { h in
                                        let picked = tournamentHarnesses.contains(h.id)
                                        Button {
                                            if picked { tournamentHarnesses.remove(h.id) } else if tournamentHarnesses.count < Self.maxTournamentSlots { tournamentHarnesses.insert(h.id) }
                                        } label: {
                                            Text(h.displayName)
                                                .font(JC.ui(JC.Size.small, weight: picked ? .semibold : .regular))
                                        }
                                        .buttonStyle(PillButtonStyle(height: 24, horizontal: 10))
                                        .opacity(picked ? 1 : 0.55)
                                    }
                                }
                                .padding(.leading, 18)
                            }
                        }
                    }
                }
                .font(JC.ui(JC.Size.body))
                .padding(.leading, 15)
                .transition(.opacity)
            }
        }
    }

    private var optionsSummary: String {
        if coordinatorMode { return "model and effort" }
        return "model, worktree, compare" + (chatChoice.toggleTitle == nil ? "" : chatChoice.startsInChat ? ", terminal" : ", chat")
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Spacer()
            Button("Cancel") { model.closeLauncher() }
                .buttonStyle(RectButtonStyle(kind: .plain, height: 36, radius: JC.Radius.card))
                .keyboardShortcut(.cancelAction)
            Button("\(startTitle)  ↩", action: start)
                .buttonStyle(RectButtonStyle(kind: .primary, height: 36, radius: JC.Radius.card))
                .keyboardShortcut(.defaultAction)
                .disabled(!canStart || model.launching)
        }
    }

    private func start() {
        // A second Return (key repeat, a double press during the close animation) must not start another.
        guard canStart, !model.launching, let pid = project?.id ?? (isGeneral ? Project.generalID : nil) else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !coordinatorMode && !isGeneral && tournamentMode && tournamentHarnesses.count >= 2 {
            let ordered = harnesses.filter { tournamentHarnesses.contains($0.id) }
            if model.has(DaemonFeature.chatDriversV2), !text.isEmpty {
                // The daemon runs it: one worktree per contender, tests, a judge, and a ranked result on the Board.
                let slots = ordered.prefix(Self.maxTournamentSlots).map { h in
                    TournamentSlot(harnessID: h.id, model: h.id == harnessID ? chosenModel : nil,
                                   effort: h.id == harnessID ? chosenEffort : nil)
                }
                if model.startTournament(TournamentRequest(projectID: pid, prompt: text, slots: Array(slots))) {
                    prompt = ""
                    model.closeLauncher()
                    model.select(.project(pid))
                    model.panels[pid] = .board
                }
                return
            }
            var launched = false
            for h in ordered {
                let req = NewSessionRequest(
                    projectID: pid, harnessID: h.id, accountID: defaultAccount(for: h.id),
                    title: "Tournament · \(h.displayName)",
                    initialPrompt: text.isEmpty ? nil : text,
                    tools: ToolKind.allCases,
                    useWorktree: true
                )
                if model.launch(req) { launched = true }
            }
            if launched { prompt = "" }
            return
        }
        let harness = harnessID
        model.rememberModel(chosenModel, effort: chosenEffort, for: harness, role: coordinatorMode ? .coordinator : nil)
        let request = coordinatorMode
            ? NewSessionRequest(
                projectID: pid, harnessID: harness, accountID: accountID, title: "Coordinator",
                initialPrompt: text.isEmpty ? nil : text, useWorktree: false, role: .coordinator)
            : NewSessionRequest(
                projectID: pid, harnessID: harness, accountID: accountID,
                title: model.launcherTask?.title, initialPrompt: text.isEmpty ? nil : text,
                tools: ToolKind.allCases,
                useWorktree: isGeneral ? false : (worktreeOverride ?? autoWorktree),
                role: model.launcherTask == nil ? nil : .worker, taskID: model.launcherTask?.id,
                chatMode: chatChoice.chatMode(toggleOn: flipStart))
        // Not sent (daemon down): the launcher stays open with the text, and the banner says why.
        if model.launch(request) { prompt = "" }
    }
}

/// Where a new agent starts, as the launcher offers and sends it (design 5.3.8 and 3.2). Against a
/// daemon with `chatFirst` the harness says whether it has a chat driver and where it starts; the toggle
/// flips that for one agent. Against an older daemon the launcher keeps its old rule (Claude, or any
/// harness but generic once the daemon has drivers v2) and the toggle asks for chat.
struct LauncherChatChoice: Equatable {
    /// The Options toggle's title, or nil when the launcher shows none.
    let toggleTitle: String?
    /// Where the agent starts with the toggle off.
    let startsInChat: Bool

    init(harness: HarnessInfo?, harnessID: HarnessID, chatFirst: Bool, chatDriversV2: Bool,
         coordinator: Bool, tournament: Bool) {
        let hasDriver: Bool
        if chatFirst {
            hasDriver = harness?.chatDriver != nil
            startsInChat = hasDriver && (harness?.startsInChat ?? true)
        } else {
            hasDriver = harnessID == "claude" || (harnessID != "generic" && chatDriversV2)
            startsInChat = false
        }
        // Coordinators follow the daemon's own rule, and tournament entrants are not sessions.
        toggleTitle = !hasDriver || coordinator || tournament ? nil
            : startsInChat ? "Start in the terminal" : "Start in chat"
    }

    /// `NewSessionRequest.chatMode`: nil (the daemon's policy) unless the toggle is on.
    func chatMode(toggleOn: Bool) -> Bool? {
        guard toggleTitle != nil, toggleOn else { return nil }
        return !startsInChat
    }
}

/// The launcher's message box. Grows with the message up to `maxHeight`, then scrolls inside its own
/// rounded box. Return calls `onReturn`; Shift-Return or Option-Return adds a line.
///
/// The text is measured by a hidden copy in the background, so the measurement never sizes the box.
/// (It used to sit in the same ZStack as the editor with a fixed vertical size: a long message made
/// the ZStack taller than its frame, the editor filled that, and the text drew below the box.)
struct LauncherPromptBox: View {
    static let maxHeight: CGFloat = 260
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    var placeholder: String
    var onReturn: () -> Void
    /// Height of the typed message as laid out, which the box follows up to its cap.
    @State private var measured: CGFloat = 18

    private var height: CGFloat { min(max(measured, 18), Self.maxHeight) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                    .padding(.horizontal, 5).allowsHitTesting(false)
            }
            TextEditor(text: $text)
                .font(JC.ui(JC.Size.body))
                .scrollContentBackground(.hidden)
                // A scroll bar only once the message is taller than the box.
                .scrollIndicators(measured > Self.maxHeight ? .automatic : .never)
                .focused(focus)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                    onReturn()
                    return .handled
                }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: height, alignment: .topLeading)
        .background(alignment: .topLeading) {
            // Invisible copy of the text, laid out at the editor's width (5 pt is the text view's
            // line padding). A background never changes the size of the view it sits behind.
            Text(text.isEmpty ? " " : text + " ")
                .font(JC.ui(JC.Size.body)).padding(.horizontal, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured = $0 }
        }
        .clipped()
        .padding(.horizontal, 7).padding(.vertical, 11)
        .frame(minHeight: 44, alignment: .topLeading)
        .glassSurface(.pill, cornerRadius: JC.Radius.card)
    }
}
