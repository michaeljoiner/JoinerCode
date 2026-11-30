import SwiftUI
import JoinerProtocol

/// An agent whose process has ended. Its saved terminal output fills the pane (the daemon replays
/// it on attach, even after a restart) under a slim bar with Resume and Remove. A tab that a daemon
/// restart cut off resumes on its own the first time it is opened.
struct EndedSessionView<Output: View>: View {
    @Environment(AppModel.self) private var model
    let session: Session
    /// Right of the bar (none beside a side panel, whose handle is the gap).
    var trailing: CGFloat = 20
    @ViewBuilder let output: Output
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // A card over the edge to edge terminal, inset like the message box.
            bar.padding(EdgeInsets(top: 8, leading: 20, bottom: 4, trailing: trailing))
            if session.hasSavedOutput == true {
                output
            } else {
                Text("Nothing was saved from this run.")
                    .font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: session.id) {
            // Cut off by a restart: pick up where it left off, once per app run.
            if session.endReason == .interrupted, model.autoResumed.insert(session.id).inserted { await resume() }
        }
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Image(systemName: busy ? "arrow.clockwise" : "stop.circle")
                .font(JC.ui(JC.Size.body)).foregroundStyle(busy ? JC.blue : JC.secondary)
                .symbolEffect(.rotate, isActive: busy)
            VStack(alignment: .leading, spacing: 1) {
                Text(headline).font(JC.ui(JC.Size.bodySmall, weight: .semibold)).lineLimit(1)
                if let error {
                    Text(error).font(JC.ui(JC.Size.label)).foregroundStyle(JC.redText).lineLimit(2)
                } else if let detail {
                    Text(detail).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button { Task { await resume() } } label: {
                Text(busy ? "Resuming…" : resumeLabel).font(JC.ui(JC.Size.small, weight: .semibold))
            }
            .buttonStyle(RectButtonStyle(kind: .primary))
            .disabled(busy)
            .help(resumeHelp)
            .keyboardShortcut(.defaultAction)
            Button("Remove", role: .destructive) { model.send(.removeSession(id: session.id)) }
                .buttonStyle(RectButtonStyle(kind: .outline))
                .help("Close this tab and delete its saved output")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
    }

    private var headline: String {
        if busy { return "Resuming \(model.displayTitle(session))" }
        switch session.endReason {
        case .interrupted: return "Stopped when JoinerCode restarted"
        case .stopped: return "Stopped \(model.store.live(session.id).updatedAt.compactAge) ago"
        default: return "Ended \(model.store.live(session.id).updatedAt.compactAge) ago"
        }
    }

    private var detail: String? {
        if busy { return nil }
        if let m = model.store.live(session.id).lastMessage, !m.isEmpty { return m }
        return session.canResumeConversation == true ? "Resume picks up the same conversation." : nil
    }

    private var resumeLabel: String { session.canResumeConversation == true ? "Resume" : "Start again" }

    private var resumeHelp: String {
        session.canResumeConversation == true
            ? "Reopen this conversation in the same tab"
            : "Start the agent again in the same folder. It won't remember this conversation."
    }

    private func resume() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do { _ = try await model.store.request(.resumeSession(id: session.id)) }
        catch { self.error = "Couldn't resume: \(error.localizedDescription)" }
    }
}
