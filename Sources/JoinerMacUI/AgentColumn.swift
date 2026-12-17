import SwiftUI
import JoinerProtocol
import JoinerTerminal

/// One agent's column. A chat session shows the Reader, the
/// card for what the agent waits on and the composer. A terminal session shows its terminal, which is
/// where you type, with the attention card docked over the bottom, or the same conversation in the Reader
/// when that was picked in the header. In place of either: a subagent's conversation or the Changes diff. A coordinator's proposals sit above its column. Moving between
/// chat and the terminal is in the agent's "..." menu, not on the column.
struct AgentColumn: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let session: Session
    /// The side panel beside the column, which narrows the terminal's font.
    let panel: SidePanel?
    let pane: SessionPane
    /// Right of the cards over the terminal. None beside a side panel: the panel's handle is the
    /// gap there.
    private var trailing: CGFloat { panel == nil ? 20 : 0 }

    var body: some View {
        let s = session
        if let sub = viewedSubagent {
            SubagentTranscript(session: s, agent: sub)
                .id("\(s.id)/\(sub.id)")
                .padding(EdgeInsets(top: 18, leading: 26, bottom: 22, trailing: 26))
        } else if pane == .changes {
            ChangesView(session: s)
        } else {
            // The terminal runs to the column's edges, clear over the window's black; the style's
            // padding keeps its text off them. What sits around it is inset on its own.
            VStack(spacing: 0) {
                if s.isCoordinator {
                    ProposalStrip(project: project).padding(EdgeInsets(top: 6, leading: 20, bottom: 10, trailing: trailing))
                }
                if s.chatMode == true {
                    // Live or ended: an ended chat reads back in the Reader with Resume where the composer was.
                    ChatModeTranscript(session: s)
                        // The feed is @State made in init: without a new identity per session, picking
                        // another agent kept showing the first one's conversation.
                        .id(s.id)
                } else if pane == .reader {
                    ChatModeTranscript(session: s, readOnly: true).id(s.id)
                } else if s.state == .exited && !model.isDemo {
                    EndedSessionView(session: s, trailing: trailing) { terminal }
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

/// A chat session: the native Reader (`TranscriptView` -> `ReaderTableView`), the card for what the
/// agent waits on, and the composer, on the content background. The daemon pushes Reader pages
/// (`SessionLive.readerDelta`), which the feed applies with no request; a daemon that doesn't push is
/// pulled on `turnsChanged` as before. Ended, the Reader stays, read only, with Resume in place of the
/// composer.
///
/// `readOnly` is the Reader beside a terminal agent: the same conversation and cards, and a way back to
/// the terminal in place of the composer, since the terminal is where you type.
struct ChatModeTranscript: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let readOnly: Bool
    @State private var feed: TranscriptFeed

    init(session: Session, readOnly: Bool = false) {
        self.session = session
        self.readOnly = readOnly
        _feed = State(initialValue: TranscriptFeed(.session(session.id)))
    }

    var body: some View {
        let live = model.store.live(session.id)
        VStack(spacing: 0) {
            TranscriptView(feed: feed)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if session.state == .working, ReaderWorkingLine.shows(after: feed.turns) {
                ReaderWorkingLine(activity: ReaderWorkingLine.activity(feed.turns, session: session.activity),
                                  since: feed.turns.last { $0.kind == .owner }?.at)
                    // The rows' geometry (`ReaderTableController.hostedView`, then a step's own 8 points), so
                    // the ring sits in the same column as the rings and checks above it.
                    .padding(.horizontal, JC.z(ReaderTableController.columnPaddingX + ReaderTableController.contentInsetX + 8))
                    .frame(maxWidth: ReaderTableController.maxColumn, alignment: .leading)
                    .padding(.bottom, JC.z(6))
                    .frame(maxWidth: .infinity)
            }
            Group {
                if readOnly { AttentionBar(sessionID: session.id) } else { ReaderAttentionSlot(sessionID: session.id) }
            }
                .frame(maxWidth: JC.z(ReaderTableController.readerColumnWidth))
                .padding(.horizontal, JC.z(22))
                .padding(.bottom, JC.z(8))
                .frame(maxWidth: .infinity)
            if session.backgroundTasks?.isEmpty == false {
                BackgroundTasksChip(session: session)
                    .frame(maxWidth: JC.z(ReaderTableController.readerColumnWidth), alignment: .leading)
                    .padding(.horizontal, JC.z(22)).padding(.bottom, JC.z(6))
                    .frame(maxWidth: .infinity)
            }
            if session.state == .exited {
                EndedResumeBar(session: session)
                    .frame(maxWidth: JC.z(ReaderTableController.readerColumnWidth))
                    .padding(.horizontal, JC.z(22)).padding(.bottom, JC.z(16))
                    .frame(maxWidth: .infinity)
            } else if readOnly {
                Button { model.openTerminal(session.id) } label: {
                    Label("Reply in the terminal", systemImage: "terminal").font(QI.Typo.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                .help("The agent runs in its terminal, which is where you type (⇧⌘R)")
                .padding(.bottom, JC.z(12))
            } else {
                ReaderComposer(session: session)
                    .frame(maxWidth: JC.z(ReaderTableController.readerColumnWidth))
                    .padding(.horizontal, JC.z(22)).padding(.bottom, JC.z(16))
                    .frame(maxWidth: .infinity)
            }
        }
        // Pull on the first open, and on `turnsChanged` while the daemon isn't pushing.
        .task(id: Wake(turns: live.turnsRevision, connected: model.store.connected,
                       state: readOnly ? session.state : nil, activity: readOnly ? session.activity : nil)) {
            if model.has(DaemonFeature.readerDeltaPush), feed.receivesPushes { return }
            await feed.refresh(store: model.store)
        }
        // A pushed page applies directly. One that can't (a gap) is answered with one pull.
        .task(id: live.readerDelta?.seq) {
            if !feed.applyPushed(seq: live.readerDelta?.seq, page: live.readerDelta?.page) { await feed.refresh(store: model.store) }
        }
    }

    /// What makes the feed ask again. The daemon reports new turns for ten minutes after the last ask, so
    /// beside a quiet terminal agent its next change of state or step is what wakes the Reader.
    private struct Wake: Equatable {
        let turns: Int
        let connected: Bool
        let state: SessionState?
        let activity: String?
    }
}

/// Above the message box while the agent works: a turning ring, what it is doing, and for how long
/// since the last message. The ring is a Core Animation layer (`SpinningRing`): no per-frame work here.
struct ReaderWorkingLine: View {
    let activity: String?
    let since: Date?

    /// What the newest turn says it is doing, else what the harness reported, else nil ("Working").
    nonisolated static func activity(_ turns: [ReadableTurn], session: String?) -> String? {
        if let t = turns.last, t.streaming == true {
            if ReaderThinking.isThinking(t) { return "Thinking" }
            if t.kind == .agent { return "Writing" }
            if let tool = t.tool, !tool.isEmpty { return "Running " + toolName(tool) }
        }
        return session
    }

    /// Whether the line shows below `turns`: not while the newest row is itself live (thinking, a
    /// running step or group, a reply being written), which already has its spinner and time. A sent
    /// message's stand-in is live too but shows no progress, so the line stays under it.
    nonisolated static func shows(after turns: [ReadableTurn]) -> Bool {
        guard let t = turns.last, t.streaming == true else { return true }
        return t.kind == .owner
    }

    /// `mcp__claude-in-chrome__computer` reads "claude-in-chrome: computer".
    nonisolated static func toolName(_ tool: String) -> String {
        guard tool.hasPrefix("mcp__") else { return tool }
        let parts = tool.dropFirst(5).components(separatedBy: "__")
        guard parts.count >= 2 else { return String(tool.dropFirst(5)) }
        return parts[0] + ": " + parts.dropFirst().joined(separator: "__")
    }

    nonisolated static func label(_ activity: String?) -> String {
        let a = (activity ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "Working" : a
    }

    var body: some View {
        HStack(spacing: JC.z(8)) {
            SpinningRing(color: QI.accent, size: JC.z(12)).frame(width: JC.z(16))
            Text(Self.label(activity))
                .font(QI.Typo.secondary)
                .foregroundStyle(QI.textMuted)
                .lineLimit(1).truncationMode(.tail)
            if let since { ElapsedClock(since: since, size: QI.Typo.Size.chip, color: QI.textMuted) }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}
