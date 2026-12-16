import SwiftUI
import JoinerProtocol

/// The result of a Best-of-N run: contenders side by side, best first. Each shows its harness and model,
/// whether the tests passed, the blind judge's score and notes, diff size, cost and time. The winner gets a
/// Merge button; the caller decides what merging does.
struct TournamentCard: View {
    let run: TournamentRunSummary
    var onMerge: (TournamentCandidateSummary) -> Void = { _ in }
    /// A merge for this run is in flight.
    var merging = false
    private var running: Bool { run.status == "running" }
    private var failed: Bool { run.status == "failed" }

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            HStack(spacing: JC.z(8)) {
                Text(running ? "Best of N, running" : "Best of \(run.ranked.count)").font(JC.ui(JC.Size.heading, weight: .semibold))
                if running { JCSpinner(size: 12) }
                Spacer()
                if !running { InfoChip { Text(run.judgeInvokedCount == 0 ? "No judge needed" : "Judged") } }
            }
            Text(run.prompt).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).lineLimit(2)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: JC.z(8)) {
                    ForEach(run.ranked) { c in candidate(c, winner: c.id == run.winnerID) }
                }
            }
            .scrollIndicators(.never)
            if running && run.ranked.isEmpty {
                Text("Contenders are working in their own worktrees.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            } else if failed {
                Text("The run failed before it could rank anyone.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText)
            } else if !running && run.winnerID == nil {
                Text("No contender passed its checks.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText)
            }
        }
    }

    private func candidate(_ c: TournamentCandidateSummary, winner: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(c.slot.harnessID).font(JC.ui(JC.Size.body, weight: .semibold))
                if let m = c.slot.model { Text(m).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary) }
            }
            InfoChip(tint: c.testPassed ? JC.green : JC.red) { Text(c.testPassed ? "Tests pass" : "Tests fail") }
            if let s = c.judgeScore {
                Text("Judge \(Int(s.rounded()))/100").font(JC.ui(JC.Size.small, weight: .medium))
                if let n = c.judgeNotes, !n.isEmpty {
                    Text(n).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).lineLimit(3)
                }
            }
            if let why = c.failureReason {
                Text(why).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.redText).lineLimit(3)
            }
            Text("\(Self.size(c.diffBytes)) diff, \(Self.cost(c.estimatedCostUSD)), \(Self.time(c.elapsedSeconds))")
                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).monospacedDigit()
            if winner && !running && run.runID != nil {
                Button("Merge winner") { onMerge(c) }.buttonStyle(.borderedProminent).controlSize(.small).disabled(merging)
            }
        }
        .padding(JC.z(8))
        .frame(width: 190, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(JC.Fill.card))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(winner ? JC.green : .clear, lineWidth: 1))
    }

    static func size(_ bytes: Int) -> String { bytes < 1024 ? "\(bytes) B" : String(format: "%.1f KB", Double(bytes) / 1024) }
    static func cost(_ usd: Double) -> String { usd == 0 ? "no cost reported" : String(format: "$%.2f", usd) }
    static func time(_ s: Double) -> String { s < 60 ? "\(Int(s)) s" : "\(Int(s) / 60) min" }
}
