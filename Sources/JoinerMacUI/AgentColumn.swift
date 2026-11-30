import SwiftUI
import JoinerProtocol
import JoinerTerminal

/// One agent's column: its terminal, which is where you type, with the attention card pinned over
/// the bottom. A coordinator's proposals sit above its terminal. In place of the terminal: a
/// subagent's conversation, the Changes diff, or for a chat mode session (no terminal) its
/// conversation.
struct AgentColumn: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let session: Session
    /// The side panel beside the column, which narrows the terminal's font.
    let panel: SidePanel?
    let showChanges: Bool
    /// Right of the cards over the terminal. None beside a side panel: the panel's handle is the
    /// gap there.
    private var trailing: CGFloat { panel == nil ? 20 : 0 }

    var body: some View {
        let s = session
        if let sub = viewedSubagent {
            SubagentTranscript(session: s, agent: sub)
                .padding(EdgeInsets(top: 18, leading: 26, bottom: 22, trailing: 26))
        } else if showChanges {
            ChangesView(session: s)
        } else {
            // The terminal runs to the column's edges on the style's own color (`TerminalBackdrop`);
            // the style's padding keeps its text off them. What sits around it is inset on its own.
            VStack(spacing: 0) {
                if s.isCoordinator {
                    ProposalStrip(project: project).padding(EdgeInsets(top: 6, leading: 20, bottom: 10, trailing: trailing))
                }
                if s.state == .exited && !model.isDemo {
                    EndedSessionView(session: s, trailing: trailing) { terminal }
                } else if s.chatMode == true {
                    ChatModeTranscript(session: s).padding(EdgeInsets(top: 8, leading: 20, bottom: 0, trailing: trailing))
                } else {
                    terminal
                        .overlay(alignment: .bottom) {
                            AttentionBar(sessionID: s.id).padding(JC.z(14))
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()
        }
    }

    /// The subagent shown in place of the terminal, while it's still listed.
    private var viewedSubagent: Subagent? {
        guard let id = model.viewingSubagent[session.id] else { return nil }
        return model.store.live(session.id).subagents.first { $0.id == id }
    }

    /// Only the agent on screen has a terminal in the view tree. The others wait in `TerminalPool`,
    /// so switching back is instant.
    @ViewBuilder
    private var terminal: some View {
        if model.isDemo {
            DemoTerminal(session: session, fontSize: panel == nil ? 13 : (panel == .devices ? 12.5 : 12))
        } else {
            AgentTerminal(session: session)
        }
    }
}

/// A chat mode session (started headless by an older launcher): it has no terminal, so its
/// conversation shows read only here. The phones can still message it.
struct ChatModeTranscript: View {
    @Environment(AppModel.self) private var model
    let session: Session
    @State private var feed: TranscriptFeed

    init(session: Session) {
        self.session = session
        _feed = State(initialValue: TranscriptFeed(.session(session.id)))
    }

    var body: some View {
        TranscriptView(feed: feed)
            .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
            .overlay(alignment: .bottom) {
                AttentionBar(sessionID: session.id).padding(JC.z(14))
            }
            .task(id: model.store.live(session.id).turnsRevision) { await feed.refresh(store: model.store) }
    }
}
