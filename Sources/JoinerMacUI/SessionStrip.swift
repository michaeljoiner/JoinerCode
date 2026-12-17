import SwiftUI
import JoinerProtocol

/// The header's agent controls after the title: the status chip (worktree, changes, PR, remote job,
/// context, in one pill) and the view switch, "Terminal | Reader | Changes" (a chat session is the
/// Reader already, so it has "Reader | Changes"). Pieces without data are hidden.
struct SessionStrip: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let session: Session
    /// False in a narrow header: the status chip gives way, the switch stays.
    var chip = true
    /// Settings > Advanced > "Show the Changes view": on unless the user turned it off.
    @AppStorage("showChangesView") private var showChangesView = true

    var body: some View {
        HStack(spacing: JC.z(10)) {
            if chip { StatusChip(project: project, session: session) }
            let panes = Self.panes(session, changes: showChangesView)
            if panes.count > 1 { paneSwitch(panes) }
        }
    }

    /// The views the switch offers. A coordinator edits nothing, so it has no Changes.
    static func panes(_ s: Session, changes: Bool) -> [SessionPane] {
        [.terminal] + (AppModel.hasReader(s) ? [.reader] : []) + (changes && !s.isCoordinator ? [.changes] : [])
    }

    /// "Reader" for a chat session, "Terminal" otherwise.
    static func primaryTitle(_ s: Session) -> String { s.chatMode == true ? "Reader" : "Terminal" }

    private func paneSwitch(_ panes: [SessionPane]) -> some View {
        JCSegmented(items: panes.map(segment), selection: model.pane(for: session), onSelect: { p in
            withAnimation(.smooth(duration: 0.2)) { model.sessionPanes[session.id] = p == .terminal ? nil : p }
            if p == .terminal { model.focusAgentInput() }
        }, height: QI.Metric.buttonHeight)
    }

    private func segment(_ p: SessionPane) -> JCSegment<SessionPane> {
        switch p {
        case .terminal: JCSegment(value: p, title: Self.primaryTitle(session),
                                  help: session.chatMode == true ? "The conversation" : "The agent's terminal")
        case .reader: JCSegment(value: p, title: "Reader", help: "The conversation, easy to read (⇧⌘R). The agent stays in its terminal")
        case .changes: JCSegment(value: p, title: "Changes", help: "What the agent changed, read only")
        }
    }
}
