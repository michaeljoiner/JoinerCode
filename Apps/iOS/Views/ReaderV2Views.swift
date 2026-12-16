import SwiftUI
import JoinerProtocol
import JoinerCore

// Reader v2 controls. Each is gated on the daemon's welcome features (`DaemonFeature`), never on a
// guess from other fields, so an older daemon never receives one of the new commands.

extension ClientStore {
    /// True when the daemon listed `feature` in its welcome. A phone on the remote link never sees that
    /// welcome (the gateway hides it), so with no features known at all, `evidence` (a field only a
    /// daemon with the feature fills in) stands in for it. Features without evidence stay off then.
    func supports(_ feature: String, evidence: Bool = false) -> Bool {
        daemonFeatures.isEmpty ? evidence : daemonFeatures.contains(feature)
    }

    /// Some session already carries chat driver fields, so the daemon has chatDriversV2.
    var seesChatDrivers: Bool { sessions.contains { $0.driverCapabilities != nil } }
}

/// A permission mode's name as people say it ("acceptEdits" reads "Accept edits").
func permissionModeLabel(_ mode: String) -> String {
    var out = ""
    for ch in mode where ch != "_" && ch != "-" {
        if ch.isUppercase, !out.isEmpty { out.append(" ") }
        out.append(ch)
    }
    out = out.lowercased()
    return out.prefix(1).uppercased() + out.dropFirst()
}

/// Stop, the Queue or Steer toggle and the messages the daemon holds, above the message field.
struct ReaderV2Bar: View {
    @Environment(Computer.self) private var computer: Computer?
    var session: Session
    @Binding var sendMode: MessageMode
    @State private var editing: QueuedUserMessage?
    @State private var editText = ""

    var body: some View {
        if computer?.store.supports(DaemonFeature.chatDriversV2, evidence: session.driverCapabilities != nil) == true, let caps = session.driverCapabilities {
            let working = session.state == .working
            let queued = session.queuedMessages ?? []
            if working || !queued.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if working { controls(caps) }
                    ForEach(queued) { q in chip(q) }
                }
                .padding(.horizontal, 20)
                .alert("Edit queued message", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
                    TextField("Message", text: $editText)
                    Button("Save") {
                        let text = editText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let q = editing, !text.isEmpty {
                            Task { await computer?.run(.editQueuedMessage(sessionID: session.id, messageID: q.id, text: text)) }
                        }
                        editing = nil
                    }
                    Button("Cancel", role: .cancel) { editing = nil }
                }
            }
        }
    }

    private func controls(_ caps: SessionDriverCapabilities) -> some View {
        HStack(spacing: 10) {
            if caps.interrupt {
                Button {
                    Haptics.tap()
                    Task { await computer?.run(.interruptSession(id: session.id)) }
                } label: { Label("Stop", systemImage: "stop.fill").font(.footnote.weight(.semibold)) }
                    .buttonStyle(.bordered).tint(QI.text)
            }
            if caps.steer {
                Picker("Send as", selection: $sendMode) {
                    Text("Queue").tag(MessageMode.queue)
                    Text("Steer").tag(MessageMode.steer)
                }
                .pickerStyle(.segmented).fixedSize()
            }
            Text(sendMode == .steer && caps.steer ? "Goes into the turn now" : "Sent when the turn ends")
                .font(.caption).foregroundStyle(JC.text2).lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    private var steerable: Bool { session.driverCapabilities?.steer == true }

    private func chip(_ q: QueuedUserMessage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: q.mode == .steer ? "arrow.turn.down.right" : "clock").foregroundStyle(JC.text2)
            Text(q.text).font(.footnote).foregroundStyle(JC.text).lineLimit(2)
            Spacer(minLength: 4)
            // Send now: takes the held message off the queue and steers it into the running turn.
            if q.mode != .steer, steerable {
                Button {
                    Haptics.tap()
                    Task {
                        await computer?.run(.editQueuedMessage(sessionID: session.id, messageID: q.id, text: nil))
                        await computer?.run(.messageWithMode(sessionID: session.id, text: q.text, mode: .steer))
                    }
                } label: { Image(systemName: "arrow.up.circle.fill") }
                    .accessibilityLabel("Send now, into the running turn")
                    .foregroundStyle(JC.accent)
            }
            Button("Edit") { editText = q.text; editing = q }.font(.footnote.weight(.semibold))
            Button {
                Task { await computer?.run(.editQueuedMessage(sessionID: session.id, messageID: q.id, text: nil)) }
            } label: { Image(systemName: "xmark.circle.fill") }
                .accessibilityLabel("Cancel queued message")
                .foregroundStyle(JC.text2)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(JC.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// The plan an `ExitPlanMode` card asks to approve.
struct PlanCardView: View {
    var markdown: String
    var key: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(ReadableMarkdown.blocks(markdown, cacheKey: key).enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .text(let t): Text(t).font(.subheadline).foregroundStyle(JC.text)
                    case .code(let c): Text(c).font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(maxHeight: 320)
        .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A card whose live channel is gone (the computer restarted): the choice goes to the agent as a chat
/// message, or, when the card can't be answered at all, nowhere.
struct StaleCardControls: View {
    @Environment(Computer.self) private var computer: Computer?
    var attention: Attention
    var resumable: Bool
    var onAnswered: () -> Void = {}
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if resumable {
                Text("This request lost its connection to the agent. Your choice is sent as a message.")
                    .font(.footnote).foregroundStyle(JC.text2)
                ForEach(attention.options) { o in
                    Button(o.label.isEmpty ? o.id : o.label) {
                        busy = true
                        Task {
                            let ok = await computer?.run(.message(sessionID: attention.sessionID, text: o.label.isEmpty ? o.id : o.label)) ?? false
                            busy = false
                            if ok { onAnswered() }
                        }
                    }
                    .buttonStyle(GhostButtonStyle()).disabled(busy)
                }
            } else {
                Text("The agent can't take an answer to this any more. Send it a message in the conversation instead.")
                    .font(.footnote).foregroundStyle(JC.text2)
            }
        }
    }
}

/// Per-turn checkpoints of the session's files: the list, a turn's diff, and Restore when the harness can roll back.
struct CheckpointsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(Computer.self) private var computer: Computer?
    var session: Session
    @State private var list: [TurnCheckpointSummary]?
    @State private var problem: String?
    @State private var shown: TurnCheckpointSummary?
    @State private var diff: CheckpointDiffReply?
    @State private var confirming = false
    @State private var result: CheckpointRestoreResult?

    private var canRestore: Bool { session.driverCapabilities?.resume == true }
    private var canFork: Bool { computer?.store.supports(DaemonFeature.checkpointFork) == true && computer?.link.isReadOnly != true }
    @State private var forking = false

    var body: some View {
        NavigationStack {
            Group {
                if let shown { detail(shown) } else { listView }
            }
            .navigationTitle(shown.map { "Turn \($0.turn)" } ?? "Checkpoints")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if shown != nil { Button("Back") { shown = nil; result = nil } }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task { await load() }
        .task(id: shown?.id) { await loadDiff() }
        .confirmationDialog("Restore this turn?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Restore files", role: .destructive) { Task { await restore() } }
        } message: { Text("The files go back to how they were at the end of this turn. Changes made since are lost.") }
    }

    @ViewBuilder private var listView: some View {
        if let problem {
            Text(problem).foregroundStyle(JC.text2).padding()
        } else if let list {
            if list.isEmpty {
                Text("No checkpoints yet. One is saved at the end of each turn.").foregroundStyle(JC.text2).padding()
            } else {
                List(list) { cp in
                    Button { shown = cp } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Turn \(cp.turn)").foregroundStyle(JC.text)
                            Text(summary(cp)).font(.footnote).foregroundStyle(JC.text2)
                        }
                    }
                    .hairlineRow()
                }
                .hairlineList()
            }
        } else {
            ProgressView()
        }
    }

    private func summary(_ cp: TurnCheckpointSummary) -> String {
        [cp.filesChanged.map { "\($0) files" }, cp.additions.map { "+\($0)" }, cp.deletions.map { "-\($0)" },
         relative(cp.createdAt)].compactMap { $0 }.joined(separator: " · ")
    }

    private func detail(_ cp: TurnCheckpointSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let diff {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(diff.diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                            Text(String(line)).font(.system(size: 12, design: .monospaced)).foregroundStyle(Self.color(line))
                        }
                        if diff.truncated == true { Text("The diff was cut to its size limit.").font(.caption).foregroundStyle(JC.text2).padding(.top, 6) }
                    }
                    .padding(10)
                }
                .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            Button("Restore files to this turn") { confirming = true }
                .buttonStyle(NeutralButtonStyle()).disabled(!canRestore)
            if canFork {
                Button(forking ? "Forking" : "Fork a new agent from this turn") { Task { await fork() } }
                    .buttonStyle(NeutralButtonStyle()).disabled(forking)
            }
            if !canRestore {
                Text("This agent can't roll its conversation back, so restoring is turned off here.")
                    .font(.footnote).foregroundStyle(JC.text2)
            }
            if let result {
                Text((result.filesRestored ? "Files restored." : "Nothing was restored.") + (result.note.map { " \($0)" } ?? ""))
                    .font(.footnote).foregroundStyle(JC.text2)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
    }

    private static func color(_ line: Substring) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") { return JC.text2 }
        if line.hasPrefix("+") { return JC.green }
        if line.hasPrefix("-") { return JC.red }
        if line.hasPrefix("@@") { return JC.accent }
        return JC.text
    }

    private func load() async {
        guard let store = computer?.store else { return }
        do {
            let all = try await store.request(.listCheckpoints(sessionID: session.id), as: [TurnCheckpointSummary].self, timeout: .seconds(20))
            list = all.sorted { $0.turn > $1.turn }
        } catch { problem = error.localizedDescription }
    }

    /// This turn's changes: from the checkpoint before it, or from this one to the files as they are now.
    private func loadDiff() async {
        diff = nil
        guard let cp = shown, let store = computer?.store else { return }
        let older = (list ?? []).filter { $0.turn < cp.turn }.max { $0.turn < $1.turn }
        let command: Command = older.map { .checkpointDiff(sessionID: session.id, fromRef: $0.refName, toRef: cp.refName) }
            ?? .checkpointDiff(sessionID: session.id, fromRef: cp.refName, toRef: nil)
        do { diff = try await store.request(command, as: CheckpointDiffReply.self, timeout: .seconds(30)) }
        catch { diff = CheckpointDiffReply(diff: error.localizedDescription) }
    }

    private func fork() async {
        guard let cp = shown, let store = computer?.store else { return }
        forking = true
        defer { forking = false }
        do {
            let r = try await store.request(.forkFromCheckpoint(sessionID: session.id, refName: cp.refName), as: ForkResult.self, timeout: .seconds(60))
            Haptics.success()
            dismiss()
            model.openAgent(r.sessionID, on: computer?.id)
        } catch { result = CheckpointRestoreResult(filesRestored: false, note: error.localizedDescription) }
    }

    private func restore() async {
        guard let cp = shown, let store = computer?.store else { return }
        do { result = try await store.request(.restoreCheckpoint(sessionID: session.id, refName: cp.refName), as: CheckpointRestoreResult.self, timeout: .seconds(60)) }
        catch { result = CheckpointRestoreResult(filesRestored: false, note: error.localizedDescription) }
    }
}
