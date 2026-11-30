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
    @State private var disabledTools: Set<ToolKind> = []
    @State private var showOptions = false
    @FocusState private var focus: Bool

    private var project: Project? { projectID.flatMap { model.store.project($0) } }
    private var harnesses: [HarnessInfo] { model.store.harnesses }
    private var existingCoordinator: Session? {
        projectID.flatMap { id in model.store.sessions(in: id).first { $0.isCoordinator && $0.state != .exited } }
    }
    private var claudeInstalled: Bool { harnesses.first { $0.id == "claude" }?.installed ?? false }
    /// Another agent already works in the project, so this one gets its own checkout by default.
    private var autoWorktree: Bool {
        projectID.map { id in model.store.sessions(in: id).contains { !$0.isCoordinator && $0.state != .exited } } ?? false
    }
    private var accounts: [Account] { model.store.accounts.filter { $0.harnessID == harnessID } }
    private var selectedAccount: Account? { accountID.flatMap { id in accounts.first { $0.id == id } } }
    private var accountProblem: String? { selectedAccount?.refusal(for: harnessID) }
    private var coordinatorBlocked: Bool { existingCoordinator != nil || !claudeInstalled }
    private var canStart: Bool {
        project != nil && accountProblem == nil && !(coordinatorMode && coordinatorBlocked)
    }
    private var startTitle: String { coordinatorMode ? "Start coordinator" : "Start agent" }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.35).ignoresSafeArea()
                .onTapGesture { model.closeLauncher() }
            VStack(alignment: .leading, spacing: 14) {
                kindChoice
                projectRow
                if !coordinatorMode { harnessRow } else { coordinatorHarnessNote }
                accountRow
                promptField
                optionsSection
                buttons
            }
            .padding(18)
            .frame(width: 560)
            .glassSurface(.overlay, cornerRadius: JC.Radius.overlay)
            .shadow(color: .black.opacity(0.5), radius: 35, y: 24)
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
        if coordinatorMode { harnessID = "claude" }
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
        harnessID = id; accountID = defaultAccount(for: id); loadModelChoice()
    }

    private func setCoordinatorMode(_ on: Bool) {
        guard on != coordinatorMode else { return }
        if on && coordinatorBlocked { return }
        withAnimation(.smooth(duration: 0.2)) { coordinatorMode = on }
        if on && harnessID != "claude" { setHarness("claude") } else { loadModelChoice() }
    }

    private func pick(_ id: ProjectID?) {
        projectID = id
        accountID = defaultAccount(for: harnessID)
        if existingCoordinator != nil { coordinatorMode = false }
    }

    // MARK: Rows

    private var kindChoice: some View {
        HStack(alignment: .top, spacing: 10) {
            kindCard("Agent", "Works on a task in this project", icon: "terminal", tint: nil, on: !coordinatorMode) {
                setCoordinatorMode(false)
            }
            kindCard("Coordinator", "Plans the work and runs other agents. Doesn't edit code",
                     icon: "safari", tint: JC.coordinatorTint, on: coordinatorMode,
                     disabledReason: projectID == nil ? nil : (existingCoordinator != nil ? "This project already has a coordinator"
                                                              : (!claudeInstalled ? "Needs Claude Code installed" : nil))) {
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
            .background { if on { RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill((tint ?? .white).opacity(0.13)) } }
            .glassSurface(.pill, cornerRadius: JC.Radius.card)
            .overlay {
                RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous)
                    .strokeBorder(on ? (tint ?? .white).opacity(0.55) : .clear, lineWidth: 1)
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
                    ForEach(model.recentProjects) { p in Text(p.name).tag(Optional(p.id)) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                Button("Add folder…") { if let p = model.addProjectFromFolder() { pick(p.id) } }
                    .buttonStyle(.plain).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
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
                ForEach(harnesses) { h in
                    Text(h.installed ? h.displayName : "\(h.displayName) (not installed)").tag(h.id)
                        .selectionDisabled(!h.installed)
                }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize()
            .help("Which agent program to run")
        }
    }

    private var coordinatorHarnessNote: some View {
        labeled("Harness") {
            Text("Claude Code").font(JC.ui(JC.Size.body))
            Text("The coordinator runs on Claude Code only.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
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
                    note(why, color: .orange)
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
                    if !coordinatorMode {
                        Toggle("Own worktree", isOn: Binding(get: { worktreeOverride ?? autoWorktree }, set: { worktreeOverride = $0 }))
                            .toggleStyle(.checkbox)
                            .help("Works in a separate checkout so it doesn't collide with other agents. On by default when another agent is already running here.")
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Tools").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                            WrapLayout(spacing: 14) {
                                ForEach(ToolKind.allCases.filter { $0 != .gitWorktree }, id: \.self) { t in
                                    Toggle(toolName(t), isOn: Binding(get: { !disabledTools.contains(t) },
                                                                      set: { if $0 { disabledTools.remove(t) } else { disabledTools.insert(t) } }))
                                        .toggleStyle(.checkbox)
                                }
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
        return "model, worktree, tools" + (harnessID == "claude" ? ", chat mode" : "")
    }

    private func toolName(_ t: ToolKind) -> String {
        switch t {
        case .browser: "Browser"
        case .iosSimulator: "iOS Simulator"
        case .androidEmulator: "Android Emulator"
        case .appStoreConnect: "App Store Connect"
        case .computerUse: "Computer use"
        case .gitWorktree: "Worktree"
        }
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
        guard canStart, !model.launching, let p = project else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let harness: HarnessID = coordinatorMode ? "claude" : harnessID
        model.rememberModel(chosenModel, effort: chosenEffort, for: harness, role: coordinatorMode ? .coordinator : nil)
        let request = coordinatorMode
            ? NewSessionRequest(
                projectID: p.id, harnessID: "claude", accountID: accountID, title: "Coordinator",
                initialPrompt: text.isEmpty ? nil : text, useWorktree: false, role: .coordinator)
            : NewSessionRequest(
                projectID: p.id, harnessID: harness, accountID: accountID,
                title: nil, initialPrompt: text.isEmpty ? nil : text,
                tools: ToolKind.allCases.filter { $0 != .gitWorktree && !disabledTools.contains($0) },
                useWorktree: worktreeOverride ?? autoWorktree)
        // Not sent (daemon down): the launcher stays open with the text, and the banner says why.
        if model.launch(request) { prompt = "" }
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

/// Left-to-right flow layout that wraps to new rows.
struct WrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? 500, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let r = arrange(width: bounds.width, subviews: subviews)
        for (i, f) in r.frames.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: ProposedViewSize(f.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        var frames: [CGRect] = []
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0, x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowH), frames)
    }
}
