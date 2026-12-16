import SwiftUI
import JoinerProtocol
import JoinerCore

/// New agent or new coordinator, chosen at the top, like the Mac's launcher. A coordinator runs on
/// Claude Code only, has no worktree, tools or other harness, and a project has at most one.
struct NewAgentView: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    @State private var projectID: ProjectID?
    @State private var coordinator = false
    @State private var harnessID: HarnessID?
    @State private var accountID: AccountID?
    /// Nil follows the project: its own worktree when another agent is live there (as on the Mac).
    @State private var worktreeChoice: Bool?
    @State private var prompt = ""
    @State private var starting = false
    @State private var dictation = Dictation()
    /// Model and effort per harness and role, starting from the last choice made on this phone.
    @State private var choices: [String: (model: String?, effort: String?)] = [:]
    @State private var addingProject = false
    @State private var tournamentFor: Project?
    /// Where, harness and account fold into one summary row until tapped.
    @State private var showSetup = false
    /// Model, effort, worktree and Compare agents start closed.
    @State private var showOptions = false

    private var role: SessionRole? { coordinator ? .coordinator : nil }
    private func choice(_ h: HarnessID) -> (model: String?, effort: String?) {
        choices[ModelPreference.key(h, role)] ?? ModelPreference.load(h, role: role)
    }
    private func setChoice(_ h: HarnessID, model: String?, effort: String?) { choices[ModelPreference.key(h, role)] = (model, effort) }

    var body: some View {
        NavigationStack {
            if let store = computer?.store {
                form(store)
            }
        }
        .presentationBackground(JC.bg)
        .onDisappear { dictation.stop() }
        .onAppear {
            if let p = model.newAgentProject { projectID = p; model.newAgentProject = nil }
            if model.newAgentCoordinator { coordinator = true; model.newAgentCoordinator = false }
        }
        .sheet(item: $tournamentFor) { p in TournamentStartView(projectID: p.id, prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines)).environment(computer) }
        .sheet(isPresented: $addingProject) {
            AddProjectView { p in projectID = p.id; accountID = nil }
        }
    }

    /// Another agent is live in the chosen project, the coordinator included (it merges into the main folder).
    private func autoWorktree(_ store: ClientStore) -> Bool {
        projectID.map { id in store.sessions(in: id).contains { $0.state != .exited } } ?? false
    }

    private func form(_ store: ClientStore) -> some View {
        let harnesses = store.harnesses.filter(\.installed)
        // The Mac sidebar's order, without the internal login project.
        let projects = Project.sidebarOrder(store.projects.filter { $0.id != "joinercode-scratch" && !$0.isGeneral })
        // One-off agents: the Mac makes the General project on first use, so it may not exist yet.
        let general = store.project(Project.generalID)
            ?? Project(id: Project.generalID, name: Project.generalName, kind: .other, rootPath: "")
        let project = projectID == Project.generalID ? general : (store.project(projectID ?? "") ?? projects.first)
        let isGeneral = project?.isGeneral == true
        let claude = harnesses.first { $0.id == "claude" }
        let harness = coordinator ? claude : (harnesses.first { $0.id == harnessID } ?? harnesses.first)
        let accounts = store.accounts.filter { $0.harnessID == harness?.id }
        let existing = coordinator ? project.flatMap { store.coordinator(in: $0.id) } : nil
        return List {
            Section {
                Picker("Start", selection: $coordinator.animation(.smooth(duration: 0.2))) {
                    Text("Agent").tag(false)
                    Text("Coordinator").tag(true)
                }
                .pickerStyle(.segmented)
                .hairlineRow()
                Text(coordinator ? (isGeneral ? "A coordinator needs a project. Pick one under Where."
                                              : "Plans the work and runs other agents. Doesn't edit code.")
                                 : (isGeneral ? "Works on a one-off job, like tidying a drive." : "Works on a task in this project."))
                    .font(.footnote).foregroundStyle(JC.text2)
                    .hairlineRow()
            } header: { SectionLabel("Start") }

            Section {
                Button { withAnimation(.snappy(duration: 0.2)) { showSetup.toggle() } } label: {
                    HStack(spacing: QI.Metric.space3) {
                        HarnessLogo(harnessID: harness?.id ?? "claude", glyph: harness?.glyph ?? "terminal", size: QI.Metric.glyph)
                        Text(setupSummary(project: project, isGeneral: isGeneral, harness: harness, store: store))
                            .font(QI.Typo.row).foregroundStyle(QI.text).lineLimit(1)
                        Spacer(minLength: QI.Metric.space2)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold)).foregroundStyle(QI.textMuted)
                            .rotationEffect(.degrees(showSetup ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hairlineRow()
                .accessibilityHint(showSetup ? "Hides the project, harness and account." : "Changes the project, harness and account.")
                if let existing {
                    HStack {
                        Text("This project already has a coordinator.").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                        Spacer()
                        Button("Go to it") { open(existing.id) }.font(QI.Typo.secondary.weight(.semibold)).tint(QI.accent)
                    }
                    .hairlineRow()
                }
            } header: { SectionLabel("Where") }

            if showSetup {
            Section {
                Picker("Project", selection: Binding(get: { project?.id ?? "" }, set: { projectID = $0; accountID = nil })) {
                    Text("General (no project)").tag(Project.generalID)
                    ForEach(projects) { Text($0.name).tag($0.id) }
                }
                .hairlineRow()
                if isGeneral {
                    Text("For one-off jobs. Starts in ~/\(Project.generalFolderName) on the computer and can work anywhere on it.")
                        .font(.footnote).foregroundStyle(JC.text2)
                        .hairlineRow()
                }
                Button { addingProject = true } label: {
                    Label("Add project…", systemImage: "folder.badge.plus").font(QI.Typo.secondary)
                }
                .hairlineRow()
            } header: { SectionLabel("Project") }

            Section {
                if coordinator {
                    HStack(spacing: 12) {
                        HarnessLogo(harnessID: "claude", glyph: claude?.glyph ?? "terminal", size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(claude?.displayName ?? "Claude Code").foregroundStyle(JC.text)
                            Text(claude == nil ? "Needs Claude Code installed on the computer."
                                               : "The coordinator runs on Claude Code only.")
                                .font(.footnote).foregroundStyle(claude == nil ? QI.errorText : QI.textMuted)
                        }
                    }
                    .hairlineRow()
                } else {
                    HStack(spacing: 8) {
                        ForEach(harnesses) { h in
                            Button { harnessID = h.id; accountID = nil } label: {
                                VStack(spacing: 6) {
                                    HarnessLogo(harnessID: h.id, glyph: h.glyph, size: 28)
                                    Text(h.displayName).font(.caption).lineLimit(1).foregroundStyle(JC.text)
                                }
                                .frame(maxWidth: .infinity, minHeight: 64)
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(h.id == harness?.id ? JC.accent : JC.line, lineWidth: h.id == harness?.id ? 2 : 1))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(h.displayName)
                            .accessibilityAddTraits(h.id == harness?.id ? .isSelected : [])
                        }
                    }
                    .hairlineRow()
                }
                if harness?.supportsAccounts == true, !accounts.isEmpty {
                    ForEach(accounts) { a in
                        let why = a.refusal(for: harness?.id ?? "")
                        let selected = (accountID ?? project?.defaultAccounts[harness?.id ?? ""] ?? "") == a.id
                        Button { accountID = a.id } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(a.label).foregroundStyle(why == nil ? JC.text : JC.text2)
                                    Text("\(a.effectiveProvider.displayName) · \(a.effectiveAuth.displayName)")
                                        .font(.footnote).foregroundStyle(JC.text2)
                                    if let why {
                                        Text(why).font(.footnote).foregroundStyle(JC.text2)
                                    } else {
                                        Text(usageText(a)).font(.footnote)
                                            .foregroundStyle(QI.textMuted)
                                    }
                                }
                                Spacer()
                                if selected { Image(systemName: "checkmark").foregroundStyle(JC.accent) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(why != nil)
                        .hairlineRow()
                    }
                }
            } header: { SectionLabel("Harness and account") }
            }

            Section {
                VStack(alignment: .trailing, spacing: 4) {
                    TextEditor(text: $prompt)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 110)
                        .overlay(alignment: .topLeading) {
                            if prompt.isEmpty { Text(coordinator ? "What should it plan? (optional)" : "What should it do?").foregroundStyle(JC.text2).padding(.top, 8).padding(.leading, 5).allowsHitTesting(false) }
                        }
                    Button {
                        Task { await dictation.toggle(text: { prompt = $0 }, current: prompt) }
                    } label: {
                        Label(dictation.isListening ? "Stop" : "Dictate", systemImage: dictation.isListening ? "mic.fill" : "mic")
                            .font(.subheadline).foregroundStyle(QI.accent)
                    }
                    if let note = dictation.status ?? dictation.problem {
                        Text(note).font(.footnote).foregroundStyle(dictation.problem != nil ? QI.errorText : QI.textMuted)
                            .multilineTextAlignment(.trailing)
                    }
                }
                .padding(12)
                .background(JC.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
            } header: { SectionLabel("Prompt") }

            Section {
                Button { withAnimation(.snappy(duration: 0.2)) { showOptions.toggle() } } label: {
                    HStack {
                        Text("Options").font(QI.Typo.row).foregroundStyle(QI.text)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold)).foregroundStyle(QI.textMuted)
                            .rotationEffect(.degrees(showOptions ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hairlineRow()
                if showOptions {
                if let h = harness, let models = h.models, !models.isEmpty {
                    Picker("Model", selection: Binding(get: { choice(h.id).model }, set: { setChoice(h.id, model: $0, effort: choice(h.id).effort) })) {
                        Text("Default").tag(String?.none)
                        ForEach(models) { Text($0.label).tag(Optional($0.id)) }
                    }
                    .pickerStyle(.menu).tint(JC.text2).hairlineRow()
                }
                if let h = harness, let levels = h.effortLevels, !levels.isEmpty {
                    Picker("Effort", selection: Binding(get: { choice(h.id).effort }, set: { setChoice(h.id, model: choice(h.id).model, effort: $0) })) {
                        Text("Default").tag(String?.none)
                        ForEach(levels, id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                    }
                    .pickerStyle(.menu).tint(JC.text2).hairlineRow()
                }
                if !coordinator {
                    if !isGeneral {
                        Toggle("Git worktree", isOn: Binding(get: { worktreeChoice ?? autoWorktree(store) }, set: { worktreeChoice = $0 }))
                            .tint(QI.accent).hairlineRow()
                    }
                }
                if !coordinator, !isGeneral, let project, store.supports(DaemonFeature.chatDriversV2, evidence: store.seesChatDrivers),
                   computer?.link.isReadOnly != true, harnesses.count > 1 {
                    Button("Compare agents (Best of N)…") { tournamentFor = project }
                        .font(QI.Typo.row).tint(QI.accent)
                        .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .hairlineRow()
                }
                }
            }


            Section {
                Button(starting ? "Starting" : (coordinator ? "Start coordinator" : "Start agent")) {
                    start(store, project: project, harness: harness)
                }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(starting || project == nil || harness == nil || existing != nil || (coordinator && isGeneral))
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                if let s = store.system {
                    Text("Simulators: \(s.devices.count) of \(s.maxDevices) in use")
                        .font(.footnote).foregroundStyle(JC.text2).frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
        }
        .hairlineList()
        // An account picked for another harness can't carry over to the coordinator's Claude Code.
        .onChange(of: coordinator) { accountID = nil }
        .navigationTitle(coordinator ? "New coordinator" : "New agent")
        // With several computers, say which one the agent starts on (the page it was opened from).
        .navigationSubtitle(model.computers.count > 1 ? (computer?.name ?? "") : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }

    /// "tennis · Claude Code · Seat 4": the folded Where row.
    private func setupSummary(project: Project?, isGeneral: Bool, harness: HarnessInfo?, store: ClientStore) -> String {
        let place = isGeneral ? "General" : (project?.name ?? "No project")
        let account = harness?.supportsAccounts == true
            ? store.account(accountID ?? project?.defaultAccounts[harness?.id ?? ""])?.label : nil
        return [place, harness?.displayName, account].compactMap { $0 }.joined(separator: " · ")
    }

    private func isLimited(_ a: Account) -> Bool { (a.usage?.fraction ?? 0) >= 1 }

    private func usageText(_ a: Account) -> String {
        guard let u = a.usage, let f = u.fraction else { return "Usage unknown" }
        if f >= 1 { return "Limit reached" + (u.resetsAt.map { ", resets \($0.timeText)" } ?? "") }
        return "\(Int((f * 100).rounded()))% of \(u.windowLabel) used"
    }

    /// Closes the sheet and opens the session on the Agents tab (the Reader starts at the latest message).
    private func open(_ id: SessionID) {
        dismiss()
        model.openAgent(id, on: computer?.id)
    }

    private func start(_ store: ClientStore, project: Project?, harness: HarnessInfo?) {
        guard let project, let harness else { return }
        if coordinator, let c = store.coordinator(in: project.id) { open(c.id); return }
        starting = true
        dictation.stop()
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = accountID ?? project.defaultAccounts[harness.id]
        let picked = choice(harness.id)
        ModelPreference.save(picked.model, effort: picked.effort, for: harness.id, role: role)
        let chosenModel = harness.models?.isEmpty == false ? picked.model : nil
        let chosenEffort = harness.effortLevels?.isEmpty == false ? picked.effort : nil
        let request = coordinator
            ? NewSessionRequest.phoneCoordinator(project: project.id, account: account, prompt: text,
                                                 model: chosenModel, effort: chosenEffort)
            : NewSessionRequest(projectID: project.id, harnessID: harness.id, accountID: account,
                                initialPrompt: text.isEmpty ? nil : text, tools: project.defaultTools,
                                useWorktree: project.isGeneral ? false : (worktreeChoice ?? autoWorktree(store)),
                                model: chosenModel, effort: chosenEffort)
        Task {
            let id = await computer?.startSession(request)
            starting = false
            if let id {
                Haptics.success()
                open(id)
            }
        }
    }
}

extension NewSessionRequest {
    /// What the Mac's launcher sends for a coordinator: Claude Code, titled "Coordinator", no worktree,
    /// no tools, role `.coordinator`. Nil model or effort lets the daemon use the coordinator defaults.
    static func phoneCoordinator(project: ProjectID, account: AccountID?, prompt: String,
                                 model: String?, effort: String?) -> NewSessionRequest {
        NewSessionRequest(projectID: project, harnessID: "claude", accountID: account, title: "Coordinator",
                          initialPrompt: prompt.isEmpty ? nil : prompt, tools: [], useWorktree: false,
                          role: .coordinator, model: model, effort: effort)
    }
}

/// The last model and effort picked on this phone, per harness and role (a coordinator keeps its
/// own, as on the Mac). Worker keys stay `model.<harness>` so earlier choices carry over.
enum ModelPreference {
    static func key(_ h: HarnessID, _ role: SessionRole?) -> String { role == .coordinator ? "\(h).coordinator" : h }

    static func load(_ h: HarnessID, role: SessionRole? = nil) -> (model: String?, effort: String?) {
        let d = UserDefaults.standard
        return (d.string(forKey: "model.\(key(h, role))"), d.string(forKey: "effort.\(key(h, role))"))
    }

    static func save(_ model: String?, effort: String?, for h: HarnessID, role: SessionRole? = nil) {
        let d = UserDefaults.standard
        d.set(model, forKey: "model.\(key(h, role))")
        d.set(effort, forKey: "effort.\(key(h, role))")
    }
}
