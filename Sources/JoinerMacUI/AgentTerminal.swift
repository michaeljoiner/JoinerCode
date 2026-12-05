import SwiftUI
import JoinerProtocol
import JoinerTerminal

/// An agent's terminal. Links and paths in its output open on ⌘-click, relative ones from the
/// agent's own folder; while ⌘ is over one, where it goes shows in the bottom corner. It is the one
/// place to type to the agent. A picture pasted or dropped on it is written to the attachments folder
/// and pastes as its path, and a file pastes as its path; Claude Code attaches an image path it sees
/// in a paste (`TerminalPaste`).
///
/// The surface lives in `TerminalPool`, keyed by the session's run, so leaving and coming back
/// (another agent, another project, a page or the Changes view) shows the same terminal. Takes the few session
/// fields it needs from the parent instead of looking the session up, so a change to another
/// session doesn't redraw it.
struct AgentTerminal: View {
    @Environment(AppModel.self) private var model
    let sessionID: SessionID
    /// `Session.runKey`: changes when the process is restarted, which gives it a fresh surface.
    let runKey: String
    /// Where relative paths resolve on ⌘-click (the worktree, else the session's folder).
    let linkDirectory: String?
    var isVisible: Bool = true
    /// Takes keyboard focus on `TerminalPool.requestFocus()` (the one agent the user is looking at).
    var wantsFocus: Bool = true
    /// Working, or waiting on the person mid-turn: marks turns for harnesses without turn hooks.
    let inTurn: Bool
    @State private var hoverLink: String?

    init(session: Session, isVisible: Bool = true, wantsFocus: Bool = true) {
        sessionID = session.id
        runKey = session.runKey
        linkDirectory = session.worktree?.path ?? session.cwd
        self.isVisible = isVisible
        self.wantsFocus = wantsFocus
        inTurn = session.state == .working || session.state == .needsInput
    }

    var body: some View {
        let pool = TerminalPool.shared
        let key = pool.key(runKey: runKey)
        let store = model.store
        let id = sessionID
        let run = runKey
        TerminalView(sessionID: sessionID, attachCommand: model.attachCommand(for: sessionID), isVisible: isVisible)
            .kept(in: pool.surfaces, key: key)
            .linkDirectory(linkDirectory)
            .focusRequest(wantsFocus && isVisible ? pool.focusRequest : nil)
            .turnStart(store.live(id).turnMarkers.last { $0.kind == .start }.map { $0.promptID ?? "\($0.at.timeIntervalSince1970)" })
            .turnActive(inTurn)
            .onHoverLink { hoverLink = $0 }
            .onExit {
                pool.attachEnded(runKey: run, key: key) {
                    guard let s = store.session(id) else { return false }
                    return s.state != .exited && s.runKey == run
                }
            }
            .equatable()
            .id(key)
            .overlay(alignment: .bottomLeading) {
                if let hoverLink {
                    Text(hoverLink)
                        .font(JC.mono(JC.Size.caption)).foregroundStyle(Color.primary.opacity(0.9))
                        .lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: JC.Radius.chip, style: .continuous).fill(.black.opacity(0.75)))
                        .overlay(RoundedRectangle(cornerRadius: JC.Radius.chip, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isVisible { TerminalDictationOverlay(runKey: run) }
            }
    }
}
