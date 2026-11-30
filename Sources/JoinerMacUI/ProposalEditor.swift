import SwiftUI
import JoinerProtocol

/// Edits an open proposal before it is approved: title and reason, the tasks and agents an idea would
/// create, or the diff of an instruction edit. Saving sends `.editProposal`; "Save and approve" then
/// resolves it. The daemon keeps what identifies the proposal (kind, path, origin).
struct ProposalEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let original: Proposal

    @State private var draft: Proposal
    @State private var saving = false
    @State private var error: String?

    init(proposal: Proposal) {
        original = proposal
        _draft = State(initialValue: proposal)
    }

    private var harnesses: [HarnessInfo] { model.store.harnesses.filter { $0.installed } }
    private var changed: Bool { draft != original }
    /// The proposal was approved or dismissed (here or on another device) while the sheet was open.
    private var gone: Bool { model.store.openProposals(in: original.projectID).first { $0.id == original.id } == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit proposal").font(JC.ui(JC.Size.sheetTitle, weight: .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    field("Title") {
                        TextField("Title", text: $draft.title).textFieldStyle(.plain).font(JC.ui(JC.Size.body))
                            .padding(8).background(box)
                    }
                    field(original.kind == .instructionEdit ? "Why" : "Details") {
                        TextEditor(text: $draft.body).font(JC.ui(JC.Size.body)).scrollContentBackground(.hidden)
                            .frame(minHeight: 70, maxHeight: 140).padding(4).background(box)
                    }
                    if original.kind == .idea {
                        tasks
                        agents
                    }
                    if original.kind == .instructionEdit {
                        field("Diff" + (original.path.map { " for \($0)" } ?? "")) {
                            CodeEditor(text: Binding(get: { draft.diff ?? "" }, set: { draft.diff = $0 }))
                                .frame(minHeight: 200).background(box)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                if let error {
                    Text(error).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText).lineLimit(2)
                } else if gone {
                    Text("This proposal is no longer open.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(RectButtonStyle(kind: .plain))
                Button("Save") { Task { await save(approve: false) } }
                    .buttonStyle(RectButtonStyle(kind: .outline))
                    .disabled(!changed || saving || gone)
                Button("Save and \(original.kind.approveLabel.lowercased())") { Task { await save(approve: true) } }
                    .buttonStyle(RectButtonStyle(kind: .filled(original.kind.accent, original.kind.approveInk)))
                    .disabled(saving || gone)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20).frame(width: 600, height: original.kind == .idea || original.kind == .instructionEdit ? 560 : 340)
    }

    private var box: some View {
        RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control)
    }

    private func field<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(label)
            content()
        }
    }

    // MARK: Idea parts

    private var tasks: some View {
        field("Tasks to create") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(draft.tasks.indices, id: \.self) { i in
                    HStack(spacing: 6) {
                        TextField("Task title", text: Binding(get: { i < draft.tasks.count ? draft.tasks[i] : "" },
                                                              set: { if i < draft.tasks.count { draft.tasks[i] = $0 } }))
                            .textFieldStyle(.plain).font(JC.ui(JC.Size.body)).padding(7).background(box)
                        removeButton { draft.tasks.remove(at: i) }
                    }
                }
                Button { draft.tasks.append("") } label: { Label("Add task", systemImage: "plus") }
                    .buttonStyle(.plain).font(JC.ui(JC.Size.small)).foregroundStyle(JC.blueText)
            }
        }
    }

    private var agents: some View {
        field("Agents to start") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(draft.spawn.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("Agent title", text: spawnBinding(i, \.title))
                                .textFieldStyle(.plain).font(JC.ui(JC.Size.body, weight: .medium)).padding(7).background(box)
                            Picker("Harness", selection: spawnBinding(i, \.harnessID)) {
                                ForEach(harnessChoices(current: i < draft.spawn.count ? draft.spawn[i].harnessID : nil), id: \.self) { id in
                                    Text(model.store.harness(id)?.shortName ?? id).tag(id)
                                }
                            }
                            .labelsHidden().pickerStyle(.menu).frame(width: 130)
                            let accounts = accountChoices(i)
                            if !accounts.isEmpty {
                                Picker("Account", selection: spawnBinding(i, \.accountID)) {
                                    Text("Default account").tag(AccountID?.none)
                                    ForEach(accounts) { a in Text(a.label).tag(AccountID?.some(a.id)) }
                                }
                                .labelsHidden().pickerStyle(.menu).frame(width: 130)
                                .help("Which account the agent runs under")
                            }
                            Toggle("Worktree", isOn: spawnBinding(i, \.useWorktree)).toggleStyle(.checkbox).font(JC.ui(JC.Size.small))
                            removeButton { draft.spawn.remove(at: i) }
                        }
                        TextEditor(text: spawnBinding(i, \.prompt)).font(JC.ui(JC.Size.bodySmall)).scrollContentBackground(.hidden)
                            .frame(minHeight: 54, maxHeight: 110).padding(4).background(box)
                    }
                }
                if draft.spawn.isEmpty {
                    Text("No agents start on approval.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                }
            }
        }
    }

    /// Accounts of the harness the row starts, for its account menu.
    private func accountChoices(_ i: Int) -> [Account] {
        guard i < draft.spawn.count else { return [] }
        let h = HarnessRetirement.current(draft.spawn[i].harnessID)
        return model.store.accounts.filter { HarnessRetirement.current($0.harnessID) == h }.sorted { $0.label < $1.label }
    }

    private func spawnBinding<V>(_ i: Int, _ key: WritableKeyPath<SpawnRequest, V>) -> Binding<V> {
        // A removed row's binding can still be read during the removal; it gets a blank request.
        Binding(get: { (i >= 0 && i < draft.spawn.count ? draft.spawn[i] : Self.blankSpawn)[keyPath: key] },
                set: { if i >= 0 && i < draft.spawn.count { draft.spawn[i][keyPath: key] = $0 } })
    }

    private static let blankSpawn = SpawnRequest(harnessID: "", title: "", prompt: "")

    /// Installed harnesses, plus the one the proposal named even when it is not installed.
    private func harnessChoices(current: HarnessID?) -> [HarnessID] {
        var ids = harnesses.map(\.id).filter { $0 != "generic" }
        if let current, !ids.contains(current) { ids.insert(current, at: 0) }
        return ids
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "minus.circle").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary) }
            .buttonStyle(.plain).help("Remove").accessibilityLabel("Remove")
    }

    // MARK: Save

    private func save(approve: Bool) async {
        saving = true; error = nil
        defer { saving = false }
        do {
            if changed {
                if model.isDemo { model.store.apply(.proposalUpserted(draft)) }
                else { _ = try await model.store.request(.editProposal(draft)) }
            }
            if approve {
                if model.isDemo { model.send(.resolveProposal(id: original.id, approve: true)) }
                else { _ = try await model.store.request(.resolveProposal(id: original.id, approve: true)) }
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
