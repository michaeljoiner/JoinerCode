import SwiftUI
import JoinerRemoteKit
import JoinerProtocol
import JoinerCore

/// The Pages row at the top of a computer's agents.
struct PagesRow: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: QI.Metric.space2) {
                Image(systemName: "doc.richtext").frame(width: QI.Metric.tile)
                Text("Pages").font(QI.Typo.rowStrong)
                Spacer()
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(QI.textMuted)
            }
            .foregroundStyle(QI.text)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Pages and reports your agents made for you")
    }
}

/// Pages and reports agents saved for the owner, newest first. The computer keeps them after the agent
/// or the file is gone; the ones opened here also open while the computer is out of reach.
struct PagesView: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    @State private var pages: [SavedPage]?
    @State private var problem: String?
    @State private var open: SavedPage?
    @State private var deleteProblem: String?

    var body: some View {
        NavigationStack {
            Group {
                if let pages, !pages.isEmpty {
                    List {
                        if let problem { Text(problem).font(.footnote).foregroundStyle(JC.text2).hairlineRow() }
                        ForEach(pages) { p in
                            Button { open = p } label: { row(p) }
                                .buttonStyle(.plain)
                                .hairlineRow()
                                .swipeActions {
                                    Button("Delete", role: .destructive) { Task { await delete(p) } }
                                }
                        }
                    }
                    .hairlineList()
                    .refreshable { await load() }
                } else if let problem {
                    ContentUnavailableView {
                        Label("Can't list pages", systemImage: "exclamationmark.triangle")
                    } description: { Text(problem) } actions: {
                        Button("Try again") { Task { await load() } }
                    }
                } else if pages != nil {
                    ContentUnavailableView("No pages yet", systemImage: "doc.richtext",
                                           description: Text("Ask an agent for a page or a report. It stays here after the agent is gone."))
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(JC.bg)
            .navigationTitle("Pages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationBackground(JC.bg)
        .sheet(item: $open) { FilePreviewView(page: $0) }
        .alert("Couldn't delete the page", isPresented: Binding(get: { deleteProblem != nil }, set: { if !$0 { deleteProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(deleteProblem ?? "") }
        // Again when the computer comes back in reach.
        .task(id: computer?.isReachable) {
            if let cache = computer?.pageCache {
                let kept = await Task.detached { cache.list() }.value
                if pages == nil, !kept.isEmpty { pages = kept }
            }
            await load()
        }
    }

    private func row(_ p: SavedPage) -> some View {
        HStack(spacing: 12) {
            Image(systemName: FileChips.icon(p.path))
                .font(.body).foregroundStyle(JC.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.title).font(.body).foregroundStyle(JC.text).lineLimit(2)
                Text([p.projectName, p.agentTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.footnote).foregroundStyle(JC.text2).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(p.updatedAt, format: .relative(presentation: .named)).font(.footnote).foregroundStyle(JC.text2)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        guard let computer else { problem = "Not connected to your computer."; return }
        guard computer.isReachable else {
            problem = "\(computer.name) is out of reach. Pages you've opened before still open."
            return
        }
        do {
            let list = try await computer.store.request(.listPages, as: [SavedPage].self, timeout: .seconds(20))
            pages = list
            problem = nil
            guard !computer.isDemo else { return }
            let cache = computer.pageCache
            await Task.detached { cache.save(list) }.value
        } catch { problem = error.localizedDescription }
    }

    private func delete(_ p: SavedPage) async {
        guard let computer else { return }
        do {
            _ = try await computer.store.request(.removePage(id: p.id), timeout: .seconds(20))
            withAnimation { pages?.removeAll { $0.id == p.id } }
            guard !computer.isDemo else { return }
            let cache = computer.pageCache, left = pages ?? []
            await Task.detached { cache.save(left) }.value
        } catch { deleteProblem = error.localizedDescription }
    }
}
