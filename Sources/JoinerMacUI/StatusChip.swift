import SwiftUI
import AppKit
import JoinerProtocol
import JoinerTerminal

// The header's status chip: one muted pill with the
// segments that apply, "wt-2 · +88 -6 · PR 12 · 52%". Clicking it opens a popover with a row for each
// detail. It replaces the separate worktree, changes, PR, remote job and context chips.

/// One segment of the chip.
struct StatusChipSegment: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case worktree, branch, changes, pr, remote, context }
    /// Muted by default; a failing PR is `error`, a context from 90% is `attention`.
    enum Tone: Equatable, Sendable { case muted, error, attention }
    var kind: Kind
    var text: String
    var tone: Tone = .muted
}

enum StatusChipModel {
    /// Context at or above this percent is shown in `attentionText`.
    static let contextWarning: Double = 90

    /// The chip's segments, in order. Empty when there is nothing to show (the chip is then hidden).
    static func segments(worktree: WorktreeInfo?, branch: String, changes: ChangeSummary?, pr: PRStatus?,
                         remoteHost: String?, contextPercent: Double?) -> [StatusChipSegment] {
        var out: [StatusChipSegment] = []
        if let w = worktree {
            let name = URL(fileURLWithPath: w.path).lastPathComponent
            out.append(.init(kind: .worktree, text: name.isEmpty ? w.branch : name))
        } else if !branch.isEmpty {
            out.append(.init(kind: .branch, text: branch))
        }
        if let c = changes, c.filesChanged > 0 || c.insertions > 0 || c.deletions > 0 {
            out.append(.init(kind: .changes, text: "+\(c.insertions) -\(c.deletions)"))
        }
        if let pr {
            let failing = !pr.failing.isEmpty && pr.state != .merged && pr.state != .closed
            out.append(.init(kind: .pr, text: "PR \(pr.number)", tone: failing ? .error : .muted))
        }
        if let remoteHost, !remoteHost.isEmpty { out.append(.init(kind: .remote, text: remoteHost)) }
        if let p = contextPercent {
            out.append(.init(kind: .context, text: "\(Int(p.rounded()))%", tone: p >= contextWarning ? .attention : .muted))
        }
        return out
    }

    /// The whole chip as one string, segments separated by " · ".
    static func text(_ segments: [StatusChipSegment]) -> String { segments.map(\.text).joined(separator: " · ") }
}

/// The chip itself, with its popover.
struct StatusChip: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let session: Session
    @State private var open = false
    @State private var hover = false

    var body: some View {
        let live = model.store.live(session.id)
        let job = model.liveRemoteJob(for: session.id)
        // A coordinator works on the project's checkout; a worker without a worktree shows the branch.
        let segments = StatusChipModel.segments(
            worktree: session.worktree, branch: model.branch(for: project),
            changes: session.isCoordinator ? nil : session.changes, pr: session.pr,
            remoteHost: job?.host, contextPercent: live.metrics?.contextPercent)
        if !segments.isEmpty {
            Button { open.toggle() } label: {
                segmentsText(segments)
                    .font(QI.Typo.chip)
                    .lineLimit(1)
                    .padding(.horizontal, JC.z(9)).frame(height: JC.z(22))
                    .background(Capsule().fill(open || hover ? QI.hover : Color.clear))
                    .overlay(Capsule().strokeBorder(QI.separator, lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .popover(isPresented: $open, arrowEdge: .bottom) {
                StatusChipPopover(project: project, session: session) { open = false }
            }
            .help("Worktree, changes, pull request and context. Click for details.")
            .accessibilityLabel(StatusChipModel.text(segments))
        }
    }

    /// One Text, so the separators sit on the same baseline and only the tinted segments are colored.
    private func segmentsText(_ segments: [StatusChipSegment]) -> Text {
        var t = Text(verbatim: "")
        for (i, s) in segments.enumerated() {
            let color: Color = switch s.tone {
            case .muted: QI.textMuted
            case .error: QI.errorText
            case .attention: QI.attentionText
            }
            let piece = Text(verbatim: s.text).foregroundStyle(color)
            t = i == 0 ? piece : Text("\(t)\(Text(verbatim: " · ").foregroundStyle(QI.textMuted))\(piece)")
        }
        return t
    }
}

/// The chip's details: one row each for the worktree, branch, changes, pull request, context, cost,
/// model and effort, and the remote job. Rows without data are left out.
private struct StatusChipPopover: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let session: Session
    let dismiss: () -> Void

    var body: some View {
        let s = session
        let m = model.store.live(s.id).metrics
        let branch = s.worktree?.branch ?? model.branch(for: project)
        VStack(alignment: .leading, spacing: JC.z(2)) {
            if let w = s.worktree {
                row("Worktree", abbreviatedPath(w.path), symbol: "folder") {
                    Button("Copy") { copy(w.path) }.buttonStyle(.link)
                    Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: w.path)]) }.buttonStyle(.link)
                }
            }
            if !branch.isEmpty { row("Branch", branch, symbol: "arrow.triangle.branch") { EmptyView() } }
            if !s.isCoordinator, let c = s.changes, c.filesChanged > 0 || c.insertions > 0 || c.deletions > 0 {
                row("Changes", "+\(c.insertions) -\(c.deletions) in \(c.filesChanged) file\(c.filesChanged == 1 ? "" : "s")",
                    symbol: "plus.forwardslash.minus") {
                    Button("Open") {
                        dismiss()
                        withAnimation(.smooth(duration: 0.2)) { model.sessionPanes[s.id] = .changes }
                    }.buttonStyle(.link)
                }
            }
            if let pr = s.pr { prRow(pr) }
            if let p = m?.contextPercent {
                row("Context", contextText(p, m), symbol: nil, ring: p) {
                    Button("Details") {
                        dismiss()
                        if model.panels[project.id] != .context { model.togglePanel(.context, in: project.id) }
                    }.buttonStyle(.link)
                }
            }
            if let cost = m?.costUSD { row("Cost", String(format: "$%.2f", cost), symbol: "dollarsign.circle") { EmptyView() } }
            if let me = model.modelSummary(s) ?? [m?.model, m?.effort].compactMap({ $0 }).joined(separator: " · ").nilIfEmpty {
                row("Model and effort", me, symbol: "cpu") { EmptyView() }
            }
            if let job = model.liveRemoteJob(for: s.id) {
                row("Remote job", "\(job.label) on \(job.host)", symbol: "hammer") {
                    Button("Log") { dismiss(); model.openRemoteJob(job.id) }.buttonStyle(.link)
                }
            }
        }
        .padding(JC.z(12))
        .frame(width: JC.z(340), alignment: .leading)
    }

    private func contextText(_ p: Double, _ m: SessionMetrics?) -> String {
        var parts = ["\(Int(p.rounded()))% used"]
        if let t = m?.contextTokens {
            parts.append(m?.contextWindow.map { "\(t / 1000)k of \($0 / 1000)k" } ?? "\(t / 1000)k tokens")
        }
        if let c = m?.cacheHitPercent { parts.append("\(Int(c.rounded()))% cached") }
        return parts.joined(separator: " · ")
    }

    private func prRow(_ pr: PRStatus) -> some View {
        var detail = "#\(pr.number)"
        switch pr.state {
        case .merged: detail += " · merged"
        case .closed: detail += " · closed"
        case .draft: detail += " · draft"
        case .open: break
        }
        if pr.state != .merged, pr.state != .closed, pr.checksTotal > 0 {
            detail += " · \(pr.checksPassed) of \(pr.checksTotal) checks"
            if !pr.failing.isEmpty { detail += " · \(pr.failing.count) failing" }
        }
        let failing = !pr.failing.isEmpty && pr.state != .merged && pr.state != .closed
        return row("Pull request", detail, symbol: "arrow.triangle.pull", tint: failing ? QI.errorText : nil) {
            Button("Open") {
                // Only a web page: the URL comes from the agent's side, so nothing else is handed to the system.
                if let u = URL(string: pr.url), u.scheme?.lowercased() == "https" { NSWorkspace.shared.open(u) } else { TerminalSound.beep() }
            }.buttonStyle(.link)
        }
    }

    private func row<Actions: View>(_ title: String, _ value: String, symbol: String?, ring: Double? = nil, tint: Color? = nil,
                                    @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: JC.z(8)) {
            Group {
                if let ring { ContextRing(percent: ring, size: JC.z(12)) }
                else if let symbol { Image(systemName: symbol).font(QI.Typo.secondary).foregroundStyle(QI.textMuted) }
            }
            .frame(width: JC.z(16))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                Text(value).font(QI.Typo.row).foregroundStyle(tint ?? QI.text).lineLimit(2).textSelection(.enabled)
            }
            Spacer(minLength: JC.z(8))
            actions().font(QI.Typo.secondary)
        }
        .padding(.vertical, JC.z(5))
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
