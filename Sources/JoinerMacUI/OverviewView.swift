import SwiftUI
import JoinerProtocol
import JoinerCore

/// Inbox, like the phones' Inbox tab: "Needs you", one summary line ("2 waiting, 3 working"), then
/// everything waiting on the owner as one column of cards you can answer in place, in the shared
/// `NeedsYouOrder`. The page reads the store and hands plain values to `OverviewBody`, which the
/// snapshot test renders from fixtures. Agents live in the sidebar, usage and builds on their pages.
struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @State private var details: OverviewNeed?

    /// The column stops widening here and centers; its content stays left-aligned.
    @MainActor private static var maxWidth: CGFloat { JC.Width.reading }

    var body: some View {
        let snapshot = model.inboxSnapshot
        ScrollView {
            VStack(alignment: .leading, spacing: JC.z(4)) {
                header
                OverviewBody(snapshot: snapshot, working: model.tally.working, actions: actions, live: live,
                             canSend: model.canSend)
            }
            .frame(maxWidth: Self.maxWidth, alignment: .leading)
            .padding(EdgeInsets(top: 26, leading: 28, bottom: 24, trailing: 28))
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .sheet(item: $details) { need in
            InboxDetail(item: InboxItem(need: need, project: model.store.project(need.projectID), actions: actions, live: live),
                        canSend: model.canSend)
        }
        // Answered on a phone or by the agent itself while its details were open.
        .onChange(of: snapshot.needs.map(\.id)) { _, ids in
            if let d = details, !ids.contains(d.id) { details = nil }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: JC.z(14)) {
            Text("Needs you").pageTitle().layoutPriority(1)
            Spacer(minLength: 8)
            MachineChip()
        }
    }

    /// Per-row live fields. Rows call this in their own body, so an agent's activity redraws its row only.
    private var live: @MainActor (SessionID) -> OverviewLive {
        { [store = model.store] id in OverviewLive(updatedAt: store.live(id).updatedAt) }
    }

    private var actions: OverviewActions {
        let model = model
        return OverviewActions(
            openSession: { model.pick($0) },
            openProject: { model.select(.project($0)) },
            attention: { action, a in model.perform(action, on: a) },
            dismissWaiting: { s, m in model.dismissedWaiting[s.id] = m },
            resolve: { ids, approve in model.send(sequence: ids.map { .resolveProposal(id: $0, approve: approve) }) },
            resolveNow: { ids, approve in
                do {
                    for id in ids { _ = try await model.store.request(.resolveProposal(id: id, approve: approve)) }
                    return nil
                } catch { return error.localizedDescription }
            },
            details: { details = $0 },
            spawnMeta: { r in
                [model.harness(r.harnessID)?.shortName ?? r.harnessID, r.model, r.effort,
                 r.accountID.flatMap { id in model.store.accounts.first { $0.id == id }?.label },
                 r.useWorktree ? "own worktree" : nil].compactMap { $0 }.joined(separator: " \u{00B7} ")
            },
            models: { s in model.harness(s.harnessID)?.models ?? [] })
    }
}

/// What a card reads live from the store.
struct OverviewLive: Equatable {
    var updatedAt: Date
}

struct OverviewActions {
    var openSession: @MainActor (Session) -> Void
    var openProject: @MainActor (ProjectID) -> Void
    /// Runs a card's action for an attention item (`AppModel.perform(_:on:)`).
    var attention: @MainActor (NeedCardAction, Attention) -> Void
    /// Hides a "waiting for your go-ahead" row until the agent says something new.
    var dismissWaiting: @MainActor (Session, String) -> Void = { _, _ in }
    /// Approves (true) or dismisses (false) proposals, in order.
    var resolve: @MainActor ([ProposalID], Bool) -> Void
    /// The same, waiting for the daemon. Returns what went wrong, or nil.
    var resolveNow: @MainActor ([ProposalID], Bool) async -> String? = { _, _ in nil }
    /// Opens a card's details.
    var details: @MainActor (OverviewNeed) -> Void = { _ in }
    /// "Claude · opus · own worktree": how an agent to start would run.
    var spawnMeta: @MainActor (SpawnRequest) -> String = { $0.harnessID }
    /// The models a failed agent's harness offers, for "Change model".
    var models: @MainActor (Session) -> [ModelChoice] = { _ in [] }

    static let none = OverviewActions(openSession: { _ in }, openProject: { _ in },
                                      attention: { _, _ in }, resolve: { _, _ in })
}

// MARK: Body

/// The Inbox from plain values: the summary line and the cards, or the empty state.
struct OverviewBody: View {
    let snapshot: OverviewSnapshot
    /// Agents working or starting, for the summary line.
    var working = 0
    let actions: OverviewActions
    let live: @MainActor (SessionID) -> OverviewLive
    var canSend = true
    @FocusState private var focusedCard: String?

    /// "2 waiting, 3 working", as on the phones.
    var summary: String { "\(snapshot.needs.count) waiting, \(working) working" }

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(QI.Metric.space3)) {
            Text(summary).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            if snapshot.needs.isEmpty {
                VStack(spacing: JC.z(6)) {
                    Image(systemName: "tray").font(JC.ui(28)).foregroundStyle(QI.textMuted)
                    Text("Nothing needs you").font(QI.Typo.rowStrong).foregroundStyle(QI.text)
                    Text("Questions, approvals and failures show up here.").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                }
                .frame(maxWidth: .infinity).padding(.vertical, JC.z(56))
            } else {
                VStack(alignment: .leading, spacing: JC.z(QI.Metric.space3)) {
                    ForEach(snapshot.needs) { need in
                        InboxCard(item: InboxItem(need: need, project: snapshot.projects[need.projectID], actions: actions, live: live),
                                  canSend: canSend,
                                  focus: NeedCardFocus(binding: $focusedCard, id: need.id, next: { focusNext(after: need.id) }))
                    }
                }
            }
        }
        // The first card has the keyboard when the Inbox opens: 1 to 9 answer it, Tab moves on.
        .onAppear { if focusedCard == nil { focusedCard = snapshot.needs.first?.id } }
        .onChange(of: snapshot.needs.map(\.id)) { _, ids in
            if let f = focusedCard, !ids.contains(f) { focusedCard = ids.first }
        }
    }

    private func focusNext(after id: String) {
        let ids = snapshot.needs.map(\.id)
        guard let i = ids.firstIndex(of: id), !ids.isEmpty else { return }
        focusedCard = ids[(i + 1) % ids.count]
    }
}

/// Small header chip: pressure dot, memory and CPU. Click for swap, disk, devices and the build queue.
private struct MachineChip: View {
    @Environment(AppModel.self) private var model
    @State private var open = false

    var body: some View {
        if let s = model.store.system {
            Button { open.toggle() } label: {
                HStack(spacing: JC.z(7)) {
                    Dot(color: pressureColor(s.memoryPressure), size: 7)
                    Text("\(gb(s.memoryUsedBytes)) of \(Int((Double(s.memoryTotalBytes) / 1e9).rounded())) GB · CPU \(Int((s.cpuUsage * 100).rounded()))%")
                        .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong).monospacedDigit()
                }
                .padding(.horizontal, JC.z(12)).frame(height: JC.z(32))
                .glassSurface(.pill, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("This Mac. Click for details.")
            .popover(isPresented: $open, arrowEdge: .bottom) { details(s) }
        }
    }

    private func details(_ s: SystemSnapshot) -> some View {
        let running = s.heavyJobs.filter { $0.phase == .running }
        let queued = s.heavyJobs.count - running.count
        return VStack(alignment: .leading, spacing: JC.z(8)) {
            Text("This Mac").font(JC.ui(JC.Size.body, weight: .semibold))
            row("Memory", "\(gb(s.memoryUsedBytes)) of \(Int((Double(s.memoryTotalBytes) / 1e9).rounded())) GB · \(pressureText(s.memoryPressure))")
            row("CPU", "\(Int((s.cpuUsage * 100).rounded()))%")
            row("Swap", "\(gb(s.swapUsedBytes)) GB")
            row("Disk", "\(Int(Double(s.diskFreeBytes) / 1e9)) GB free")
            row("Thermal", s.thermal.rawValue)
            row("Devices", "\(s.devices.count) of \(s.maxDevices)" + (s.devices.isEmpty ? "" : " · " + s.devices.map(\.name).joined(separator: ", ")))
            row("Build", running.first.map { j in
                j.kind.rawValue + (j.sessionID.flatMap { model.store.session($0)?.title }.map { " · \($0)" } ?? "")
                    + (queued > 0 ? ", \(queued) queued" : "")
            } ?? (queued > 0 ? "\(queued) queued" : "idle"))
        }
        .padding(JC.z(16)).frame(width: JC.z(320), alignment: .leading)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).frame(width: JC.z(64), alignment: .leading)
            Text(v).font(JC.ui(JC.Size.small)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func gb(_ b: UInt64) -> String { String(format: "%.1f", Double(b) / 1e9) }
    private func pressureColor(_ p: MemoryPressure) -> Color {
        switch p { case .normal: QI.textMuted; case .warning: QI.attention; case .critical: QI.error }
    }
    private func pressureText(_ p: MemoryPressure) -> String {
        switch p { case .normal: "pressure normal"; case .warning: "memory tight"; case .critical: "memory critical" }
    }
}
