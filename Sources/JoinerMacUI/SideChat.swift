import SwiftUI
import JoinerProtocol

/// Cmd+;: a floating card where a forked copy of the agent answers one-off questions.
struct SideChat: View {
    let sessionID: SessionID
    @Environment(AppModel.self) private var model

    struct Message: Identifiable {
        enum Role { case user, answer, failure }
        let id = UUID()
        let role: Role
        let text: String
    }
    private struct Answer: Decodable { var answer: String }

    @State private var messages: [Message] = []
    @State private var draft = ""
    @State private var asking = false
    @State private var task: Task<Void, Never>?
    @State private var sentNote: String?
    @FocusState private var focused: Bool

    var body: some View {
        let session = model.store.session(sessionID)
        VStack(alignment: .leading, spacing: JC.z(10)) {
            HStack(spacing: JC.z(8)) {
                Text("Side chat · \(session?.title ?? "agent")").font(JC.ui(JC.Size.body, weight: .semibold)).lineLimit(1)
                Spacer()
                Text("\u{2318};").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                    .padding(.horizontal, JC.z(6)).padding(.vertical, JC.z(2))
                    .background(RoundedRectangle(cornerRadius: JC.Radius.chip).fill(JC.Fill.control))
                Button { close() } label: { Image(systemName: "xmark").font(JC.ui(JC.Size.tiny, weight: .bold)) }
                    .buttonStyle(.plain).help("Close side chat").accessibilityLabel("Close side chat")
            }
            Text("A forked copy answers this. The agent keeps working.")
                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            if !messages.isEmpty || asking {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: JC.z(8)) {
                            ForEach(messages) { m in bubble(m).id(m.id) }
                            if asking {
                                JCSpinner(size: 14).padding(.leading, JC.z(4)).id("asking")
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .frame(maxHeight: JC.z(300))
                    .onChange(of: messages.count) { _, _ in
                        if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            if let sentNote { Text(sentNote).font(JC.ui(JC.Size.label)).foregroundStyle(JC.greenText) }
            HStack(spacing: JC.z(8)) {
                TextField("Ask another question\u{2026}", text: $draft)
                    .textFieldStyle(.plain).font(JC.ui(JC.Size.body))
                    .focused($focused)
                    .padding(.horizontal, JC.z(12)).frame(height: JC.z(34))
                    .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.control))
                    .onSubmit(ask)
                Button("Send to agent", action: sendToAgent)
                    .buttonStyle(RectButtonStyle(kind: .plain, height: 34, radius: JC.Radius.card))
                    .disabled(trimmed.isEmpty)
                    .help("Type this text into the real agent")
            }
        }
        .padding(JC.z(14))
        .frame(width: JC.z(380))
        .glassSurface(.overlay, cornerRadius: JC.Radius.composer)
        .shadow(color: .black.opacity(0.45), radius: 30, y: 14)
        .onAppear { focused = true }
        .onDisappear { task?.cancel() }
        // Escape while waiting stops waiting (and says so); a second Escape closes.
        .onExitCommand { if asking { abandon() } else { close() } }
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder
    private func bubble(_ m: Message) -> some View {
        switch m.role {
        case .user:
            Text(m.text).font(JC.ui(JC.Size.body)).textSelection(.enabled)
                .padding(.horizontal, JC.z(12)).padding(.vertical, JC.z(8))
                .background(UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 14, bottomTrailingRadius: 4, topTrailingRadius: 14)
                    .fill(JC.blue.opacity(0.22)))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .answer, .failure:
            Text(m.text).font(JC.ui(JC.Size.body)).lineSpacing(2).textSelection(.enabled)
                .foregroundStyle(m.role == .failure ? JC.redText : Color.primary)
                .padding(.horizontal, JC.z(12)).padding(.vertical, JC.z(8))
                .background(UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 4, bottomTrailingRadius: 14, topTrailingRadius: 14)
                    .fill(Color.white.opacity(0.08)))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func ask() {
        let q = trimmed
        guard !q.isEmpty, !asking else { return }
        draft = ""; sentNote = nil
        messages.append(Message(role: .user, text: q))
        asking = true
        task = Task {
            do {
                let a = try await model.store.request(.sideQuestion(sessionID: sessionID, text: q), as: Answer.self,
                                                      timeout: .seconds(120))
                // Abandoned while the fork was answering: its answer is dropped.
                if Task.isCancelled { return }
                messages.append(Message(role: .answer, text: a.answer))
            } catch is CancellationError {
            } catch {
                if Task.isCancelled { return }
                messages.append(Message(role: .failure, text: error.localizedDescription))
            }
            asking = false
        }
    }

    /// Stops waiting for the current answer. The daemon can't be told to stop the fork yet, so it may
    /// still run for a while; whatever it says is dropped.
    private func abandon() {
        guard asking else { return }
        task?.cancel(); task = nil
        asking = false
        messages.append(Message(role: .failure, text: "Stopped waiting. That answer was abandoned."))
    }

    private func sendToAgent() {
        let t = trimmed
        guard !t.isEmpty else { return }
        model.send(.message(sessionID: sessionID, text: t))
        draft = ""
        sentNote = "Sent to the agent."
    }

    private func close() { withAnimation(.smooth(duration: 0.2)) { model.sideChatSession = nil } }
}
