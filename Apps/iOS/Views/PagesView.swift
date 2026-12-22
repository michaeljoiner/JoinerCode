import SwiftUI
import JoinerProtocol
import JoinerCore

/// "View <title>" on a question that comes with a page to look at first. Opens the page over the card;
/// closing it leaves the card there to answer.
struct ShowcaseButton: View {
    @Environment(Computer.self) private var computer: Computer?
    let pageID: String
    let title: String?
    @State private var page: SavedPage?
    @State private var problem: String?
    @State private var busy = false

    private var label: String {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? "View page" : "View \(t)"
    }

    var body: some View {
        Button { Task { await show() } } label: {
            // Not a Label: in a list that sets its icon in a wide column.
            HStack(spacing: QI.Metric.space2) { Image(systemName: "doc.richtext"); Text(label).lineLimit(1) }
                .frame(minHeight: 32).contentShape(Rectangle())
        }
        .font(QI.Typo.secondary.weight(.semibold))
        .foregroundStyle(QI.accent)
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(label)
        .accessibilityHint("Opens the page this question is about")
        .sheet(item: $page) { FilePreviewView(page: $0) }
        .alert(problem ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    private func show() async {
        guard let computer else { return }
        busy = true
        defer { busy = false }
        switch await computer.showcasePage(id: pageID) {
        case .found(let p): page = p
        case .deleted: problem = LinkRoute.deletedPageMessage
        case .failed(let message): problem = message
        }
    }
}
