import SwiftUI
import JoinerProtocol

/// The header's agent controls after the title: the status chip (worktree, changes, PR, remote job,
/// context, in one pill) and the view switch, "Reader | Changes" for a chat session or
/// "Terminal | Changes" for a terminal one. Pieces without data are hidden.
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
            if Self.showsSwitch(session, enabled: showChangesView) { paneSwitch }
        }
    }

    /// The switch shows for every agent but the coordinator, which edits nothing and has no Changes.
    static func showsSwitch(_ s: Session, enabled: Bool) -> Bool { enabled && !s.isCoordinator }

    /// "Reader" for a chat session, "Terminal" otherwise.
    static func primaryTitle(_ s: Session) -> String { s.chatMode == true ? "Reader" : "Terminal" }

    private var paneSwitch: some View {
        let chat = session.chatMode == true
        return JCSegmented(items: [JCSegment(value: SessionPane.terminal, title: Self.primaryTitle(session),
                                             help: chat ? "The conversation" : "The agent's terminal"),
                                   JCSegment(value: SessionPane.changes, title: "Changes", help: "What the agent changed, read only")],
                           selection: model.pane(for: session), onSelect: { p in
            withAnimation(.smooth(duration: 0.2)) { model.sessionPanes[session.id] = p == .terminal ? nil : p }
            if p == .terminal { model.focusAgentInput() }
        }, height: QI.Metric.buttonHeight)
    }
}
