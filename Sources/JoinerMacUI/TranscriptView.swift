import SwiftUI
import JoinerProtocol

/// A conversation read back, plainly: your messages, the agent's replies in Markdown and each tool
/// step as one line. For Past Conversations, a subagent's conversation and a chat mode session (no
/// terminal). Live agents are read in their terminal.
struct TranscriptView: View {
    @Environment(AppModel.self) private var model
    let feed: TranscriptFeed

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if feed.hasEarlier {
                    Button { Task { await feed.showEarlier(store: model.store) } } label: {
                        Text(feed.loadingEarlier ? "Loading earlier messages" : "Show earlier messages")
                            .font(JC.ui(JC.Size.small, weight: .medium))
                    }
                    .buttonStyle(PillButtonStyle(height: 26, horizontal: 12))
                    .disabled(feed.loadingEarlier)
                    .frame(maxWidth: .infinity)
                }
                ForEach(feed.turns) { TranscriptRow(turn: $0) }
            }
            .readingWidth()
            .overlayScrollers()
            .padding(EdgeInsets(top: 12, leading: 16, bottom: 20, trailing: 16))
        }
        .defaultScrollAnchor(.bottom)
        .scrollIndicators(.automatic)
        .overlay { placeholder }
    }

    @ViewBuilder
    private var placeholder: some View {
        if feed.turns.isEmpty {
            Group {
                if let e = feed.loadError { Text("Could not load the conversation: \(e)").foregroundStyle(JC.redText) }
                else if feed.available == false { Text(feed.reason ?? "This conversation can't be read here.") }
                else if feed.available == nil { Text("Loading") }
                else { Text("No messages yet.") }
            }
            .font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary).multilineTextAlignment(.center)
            .padding(24)
        }
    }
}

/// One turn of a `TranscriptView`.
struct TranscriptRow: View {
    let turn: ReadableTurn

    var body: some View {
        switch turn.kind {
        case .owner:
            Text(turn.text)
                .font(JC.ui(JC.Size.large)).textSelection(.enabled)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.selected))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 60)
        case .agent:
            MarkdownView(source: turn.text)
        case .tool:
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(turn.tool ?? "Step").font(JC.mono(JC.Size.small, weight: .semibold))
                        .foregroundStyle(turn.failed ? JC.redText : JC.secondaryStrong)
                    Text(turn.text).font(JC.mono(JC.Size.small)).foregroundStyle(JC.secondary)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                if turn.failed, let d = turn.detail, !d.isEmpty {
                    Text(d).font(JC.mono(JC.Size.caption)).foregroundStyle(JC.redText).lineLimit(4).textSelection(.enabled)
                }
                if let n = turn.images?.count, n > 0 {
                    Label(n == 1 ? "1 image" : "\(n) images", systemImage: "photo")
                        .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                }
            }
        case .event:
            Text(turn.text).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                .lineLimit(3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: turn.event?.style == .peer ? .leading : .center)
        }
    }
}
