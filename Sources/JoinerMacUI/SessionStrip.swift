import SwiftUI
import JoinerTerminal
import AppKit
import JoinerProtocol

/// Bar under the tabs for the selected session: branch, change totals, PR, context and cache,
/// and the Terminal | Changes switch. Pieces without data are hidden.
struct SessionStrip: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let session: Session
    /// Inside the tab row: no padding, divider or leading spacer.
    var inline = false
    /// Settings > General > "Show changes": off by default, the user rarely reviews diffs.
    @AppStorage("showChangesView") private var showChangesView = false

    var body: some View {
        let coordinator = session.isCoordinator
        let m = model.store.live(session.id).metrics
        let hasContext = m?.contextPercent != nil
        let hasCache = m?.cacheHitPercent != nil
        if !coordinator || hasContext || hasCache {
            HStack(spacing: JC.z(8)) {
                if !coordinator {
                    if !inline, let w = session.worktree {
                        InfoChip(height: JC.z(24)) {
                            Image(systemName: "arrow.triangle.branch").font(JC.ui(JC.Size.tiny, weight: .semibold))
                            Text(w.branch).font(JC.mono(JC.Size.caption))
                        }
                        .help("Worktree: \(abbreviatedPath(w.path))")
                    }
                    if showChangesView, let c = session.changes, c.filesChanged > 0 || c.insertions > 0 || c.deletions > 0 {
                        InfoChip(height: JC.z(24), plain: inline) {
                            Text("+\(c.insertions)").foregroundStyle(JC.greenText)
                            Text("\u{2212}\(c.deletions)").foregroundStyle(JC.redText)
                            Text("\(c.filesChanged) file\(c.filesChanged == 1 ? "" : "s")")
                        }
                    }
                    if let pr = session.pr { prChip(pr) }
                    RemoteJobStripChip(session: session.id)
                }
                if !inline { Spacer(minLength: 8) }
                // One chip for context and cache: both open the same panel.
                if hasContext || hasCache {
                    let p = m?.contextPercent
                    let c = m?.cacheHitPercent
                    Button { openContext() } label: {
                        InfoChip(height: JC.z(24), plain: inline) {
                            if let p {
                                ContextRing(percent: p)
                                Text("\(Int(p.rounded()))%" + (inline ? "" : (m?.contextTokens.map { " · \($0 / 1000)k" } ?? "")))
                            }
                            if let c {
                                Text("\(Int(c.rounded()))% cached").foregroundStyle(JC.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain).help("Context and cache. Click for details.")
                    .accessibilityLabel([p.map { "Context \(Int($0.rounded())) percent used" },
                                         c.map { "\(Int($0.rounded())) percent cached" }].compactMap { $0 }.joined(separator: ", "))
                }
                if showChangesView && !coordinator { paneSwitch }
            }
            .padding(.horizontal, inline ? 0 : 24).padding(.vertical, inline ? 0 : 8)
        }
    }

    private func openContext() {
        // Toggles: a second click closes the panel.
        withAnimation(.smooth(duration: 0.25)) {
            model.panels[project.id] = model.panels[project.id] == .context ? nil : .context
        }
    }

    @ViewBuilder
    private func prChip(_ pr: PRStatus) -> some View {
        let label: String = inline ? {
            // Short form for the tab row.
            var s = "PR #\(pr.number)"
            if pr.state == .merged { s += " merged" } else if !pr.failing.isEmpty { s += " · \(pr.failing.count) failing" }
            else if pr.checksTotal > 0 { s += " · checks pass" }
            return s
        }() : {
            var s = "PR #\(pr.number)"
            switch pr.state {
            case .merged: s += " · merged"
            case .closed: s += " · closed"
            case .draft: s += " · draft"
            case .open: break
            }
            if pr.state != .merged, pr.state != .closed, pr.checksTotal > 0 {
                s += " · \(pr.checksPassed) of \(pr.checksTotal) checks"
                if !pr.failing.isEmpty { s += " · \(pr.failing.count) failing" }
            }
            return s
        }()
        let tint: Color? = pr.state == .merged ? JC.coordinatorText : (pr.failing.isEmpty ? nil : JC.redText)
        Button {
            // Only a web page: the URL comes from the agent's side, so nothing else is handed to the system.
            if let u = URL(string: pr.url), u.scheme?.lowercased() == "https" { NSWorkspace.shared.open(u) } else { TerminalSound.beep() }
        } label: { InfoChip(tint: tint, height: JC.z(24), plain: inline) { Text(label) } }
        .buttonStyle(.plain).help("Open the pull request")
    }

    /// Terminal | Changes, with Settings > Show changes on. The coordinator doesn't edit files, so it
    /// has no changes to show.
    private var paneSwitch: some View {
        JCSegmented(items: [JCSegment(value: SessionPane.terminal, title: session.chatMode == true ? "Conversation" : "Terminal",
                                      help: "The agent's terminal"),
                            JCSegment(value: SessionPane.changes, title: "Changes", help: "What the agent changed, read only")],
                    selection: model.pane(for: session)) { p in
            withAnimation(.smooth(duration: 0.2)) { model.sessionPanes[session.id] = p == .terminal ? nil : p }
        }
        .padding(.leading, JC.z(6))
    }
}
