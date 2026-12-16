import SwiftUI
import JoinerProtocol
import JoinerCore

// Best-of-N tournaments (daemon feature tournamentsV2) and the per-session usage sheet
// (telemetryReport). The list comes from `ClientStore.tournaments` (pushed) plus one
// `.listTournaments` on connect for runs that started before this phone connected.

/// Recent tournament runs on the Agents tab.
struct TournamentsSection: View {
    @Environment(Computer.self) private var computer: Computer?
    @State private var listed: [TournamentRunSummary] = []

    private var runs: [TournamentRunSummary] {
        guard let store = computer?.store, store.supports(DaemonFeature.tournamentsV2, evidence: !store.tournaments.isEmpty) else { return [] }
        let pushed = store.tournaments
        let ids = Set(pushed.compactMap(\.runID))
        return Array((pushed + listed.filter { $0.runID.map { !ids.contains($0) } ?? true }).prefix(3))
    }

    var body: some View {
        Group {
            if !runs.isEmpty {
                Section {
                    ForEach(runs.indices, id: \.self) { i in TournamentCard(run: runs[i]).hairlineRow() }
                } header: { SectionLabel("Tournaments") }
            }
        }
        .task(id: computer?.store.connected == true && computer?.store.supports(DaemonFeature.tournamentsV2) == true) {
            guard let store = computer?.store, store.connected, store.supports(DaemonFeature.tournamentsV2) else { return }
            if let all = try? await store.request(.listTournaments, as: [TournamentRunSummary].self, timeout: .seconds(20)) {
                listed = all
            }
        }
    }
}

/// One run: its ranking and Merge winner.
struct TournamentCard: View {
    @Environment(Computer.self) private var computer: Computer?
    var run: TournamentRunSummary
    @State private var confirming = false
    @State private var merging = false
    @State private var outcome: String?

    private var running: Bool { run.status == "running" }
    private var winner: TournamentCandidateSummary? { run.ranked.first { $0.id == run.winnerID } }
    private var canMerge: Bool {
        run.runID != nil && winner != nil && !running && run.status != "failed" && computer?.link.isReadOnly != true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(run.prompt).font(.subheadline.weight(.semibold)).foregroundStyle(JC.text).lineLimit(2)
                Spacer(minLength: 8)
                if running { ProgressView().controlSize(.small) }
                else if run.status == "failed" { Text("Failed").font(.caption.weight(.semibold)).foregroundStyle(JC.red) }
            }
            if run.ranked.isEmpty {
                Text(running ? "Agents are working." : "No results.").font(.footnote).foregroundStyle(JC.text2)
            }
            ForEach(Array(run.ranked.enumerated()), id: \.element.id) { i, c in row(i + 1, c) }
            if let outcome { Text(outcome).font(.footnote).foregroundStyle(JC.text2) }
            if canMerge, let winner {
                Button(merging ? "Merging" : "Merge winner") { confirming = true }
                    .buttonStyle(NeutralButtonStyle()).disabled(merging)
                    .confirmationDialog("Merge \(Self.name(winner))?", isPresented: $confirming, titleVisibility: .visible) {
                        Button("Merge into the project") { Task { await merge(winner) } }
                    } message: { Text("Its branch \(winner.branch) is merged into the project.") }
            }
        }
        .padding(12)
        .background(JC.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    static func name(_ c: TournamentCandidateSummary) -> String {
        [c.slot.harnessID, c.slot.model.map(ModelName.display)].compactMap { $0 }.joined(separator: " · ")
    }

    private func row(_ rank: Int, _ c: TournamentCandidateSummary) -> some View {
        let isWinner = c.id == run.winnerID
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("\(rank)").font(.footnote.weight(.bold)).foregroundStyle(isWinner ? JC.accent : JC.text2)
                Text(Self.name(c)).font(.footnote.weight(.semibold)).foregroundStyle(JC.text).lineLimit(1)
                Spacer(minLength: 4)
                Label(c.testPassed ? "Tests pass" : "Tests fail", systemImage: c.testPassed ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.caption).foregroundStyle(c.testPassed ? QI.textMuted : QI.errorText)
            }
            HStack(spacing: 10) {
                if let j = c.judgeScore { Text("Judge \(String(format: "%.1f", j))") }
                Text(Self.size(c.diffBytes))
                Text(String(format: "$%.2f", c.estimatedCostUSD))
                Text(Self.time(c.elapsedSeconds))
            }
            .font(.caption).foregroundStyle(JC.text2).monospacedDigit()
            if let why = c.failureReason { Text(why).font(.caption).foregroundStyle(JC.text2).lineLimit(2) }
        }
    }

    static func size(_ bytes: Int) -> String { "\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) diff" }
    static func time(_ s: Double) -> String {
        s >= 60 ? "\(Int(s) / 60)m \(Int(s) % 60)s" : "\(Int(s))s"
    }

    private func merge(_ c: TournamentCandidateSummary) async {
        guard let id = run.runID, let store = computer?.store else { return }
        merging = true
        defer { merging = false }
        do {
            let r = try await store.request(.mergeTournamentWinner(runID: id, candidateID: c.id), as: TournamentMergeResult.self, timeout: .seconds(60))
            outcome = (r.merged ? "Merged" : "Not merged") + (r.note.map { ": \($0)" } ?? ".")
            if r.merged { Haptics.success() }
        } catch { outcome = error.localizedDescription }
    }
}

/// Start the same task on 2 to 6 harness and model slots. Opens from the new-agent screen.
struct TournamentStartView: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    var projectID: ProjectID
    var prompt: String
    @State private var slots: [Slot] = []

    struct Slot: Identifiable { var id = UUID(); var harness: HarnessID; var model: String? }

    var body: some View {
        NavigationStack {
            if let store = computer?.store {
                let harnesses = store.harnesses.filter(\.installed)
                List {
                    Section {
                        Text(prompt.isEmpty ? "Write the task in the prompt box first." : prompt)
                            .font(.footnote).foregroundStyle(JC.text2).lineLimit(4).hairlineRow()
                    } header: { SectionLabel("Task") }
                    Section {
                        ForEach($slots) { $slot in
                            let models = harnesses.first { $0.id == slot.harness }?.models ?? []
                            VStack(alignment: .leading) {
                                Picker("Harness", selection: $slot.harness) {
                                    ForEach(harnesses) { Text($0.displayName).tag($0.id) }
                                }
                                .onChange(of: slot.harness) { slot.model = nil }
                                if !models.isEmpty {
                                    Picker("Model", selection: $slot.model) {
                                        Text("Default").tag(String?.none)
                                        ForEach(models) { Text($0.label).tag(Optional($0.id)) }
                                    }
                                }
                            }
                            .hairlineRow()
                        }
                        .onDelete { if slots.count - $0.count >= 2 { slots.remove(atOffsets: $0) } }
                        if slots.count < 6, let first = harnesses.first {
                            Button { slots.append(Slot(harness: slots.last?.harness ?? first.id)) } label: {
                                Label("Add a contender", systemImage: "plus")
                            }
                            .hairlineRow()
                        }
                    } header: { SectionLabel("Contenders (\(slots.count) of 6)") }
                    Section {
                        Button("Start tournament") { start(store) }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(prompt.isEmpty || slots.count < 2)
                            .listRowBackground(Color.clear).listRowSeparator(.hidden)
                    }
                }
                .hairlineList()
                .navigationTitle("Best of N")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
                .onAppear {
                    if slots.isEmpty, let h = harnesses.first {
                        slots = [Slot(harness: h.id), Slot(harness: (harnesses.dropFirst().first ?? h).id)]
                    }
                }
            }
        }
        .presentationBackground(JC.bg)
    }

    private func start(_ store: ClientStore) {
        let request = TournamentRequest(projectID: projectID, prompt: prompt,
                                        slots: slots.map { TournamentSlot(harnessID: $0.harness, model: $0.model) })
        let computer = computer
        // The reply comes when the run ends; progress arrives as tournamentUpdated, so the sheet can close.
        Task {
            do { _ = try await store.request(.startTournament(request), timeout: .seconds(7200)) }
            catch { computer?.show(error.localizedDescription) }
        }
        Haptics.success()
        dismiss()
    }
}

/// Token, cache and cost figures for one session, from `.telemetryReport`.
struct TelemetrySheet: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    var session: Session
    @State private var row: TelemetryReportRow?
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            List {
                // What /status and /usage print: context, model, and the account's limits.
                if let store = computer?.store {
                    let m = store.live(session.id).metrics
                    line("Context", m?.contextPercent.map { p in
                        "\(Int(p.rounded()))%" + (m?.contextTokens.map { t in " · \(Self.tokens(t))" + (m?.contextWindow.map { " of \(Self.tokens($0))" } ?? "") } ?? "")
                    })
                    line("Model", Optional([m?.model ?? session.model, m?.effort ?? session.effort].compactMap { $0 }.joined(separator: " · "))
                        .flatMap { $0.isEmpty ? nil : $0 })
                    if let a = session.accountID.flatMap({ store.account($0) }) {
                        line("\(a.label): 5 hours", a.usage.flatMap { Self.window($0) })
                        line("\(a.label): week", a.weeklyUsage.flatMap { Self.window($0) })
                    }
                }
                if let row {
                    line("Cache hit", row.cacheHitPercent.map { "\(Int($0.rounded()))%" })
                    line("Harness overhead", row.harnessTaxPercent.map { "\(Int($0.rounded()))%" })
                    line("Cost", row.costUSD.map { String(format: "$%.2f", $0) })
                    line("Model calls", row.turns.map(String.init))
                    line("Input tokens", row.inputTokens.map(String.init))
                    line("Output tokens", row.outputTokens.map(String.init))
                    line("Cache read tokens", row.cacheReadTokens.map(String.init))
                    line("Average turn time", row.meanTurnLatencyMs.map { String(format: "%.1fs", $0 / 1000) })
                } else {
                    Text(loaded ? "No usage recorded for this agent yet." : "Loading").foregroundStyle(JC.text2).hairlineRow()
                }
            }
            .hairlineList()
            .navigationTitle("Usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium])
        .task {
            guard let store = computer?.store else { return }
            let report = try? await store.request(.telemetryReport(sessionID: session.id), as: TelemetryReport.self, timeout: .seconds(20))
            row = report?.rows.first { $0.kind == "session" && $0.key == session.id }
            loaded = true
        }
    }

    /// "42% used, resets 6:40 PM".
    static func window(_ u: UsageSnapshot) -> String? {
        guard let f = u.fraction else { return nil }
        let used = "\(Int((f * 100).rounded()))% used"
        guard let r = u.resetsAt else { return used }
        return used + ", resets " + r.formatted(date: Calendar.current.isDateInToday(r) ? .omitted : .abbreviated, time: .shortened)
    }

    /// "182K", "1M".
    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: n % 1_000_000 == 0 ? "%.0fM" : "%.1fM", Double(n) / 1_000_000) : "\(n / 1000)K"
    }

    @ViewBuilder private func line(_ name: String, _ value: String?) -> some View {
        if let value {
            HStack { Text(name).foregroundStyle(JC.text); Spacer(); Text(value).foregroundStyle(JC.text2).monospacedDigit() }.hairlineRow()
        }
    }
}
