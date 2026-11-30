import SwiftUI
import AppKit
import JoinerProtocol

/// ProjectPage.history: past conversations of the project across harnesses. Search by title and text on
/// the left; the selected one reads on the right (`TranscriptView`), with Resume, Fork and Rewind.
struct TranscriptBrowserView: View {
    @Environment(AppModel.self) private var model
    let project: Project

    @State private var query = ""
    @State private var list: [TranscriptSummary] = []
    @State private var loaded = false
    @State private var failure: String?
    @State private var selected: String?

    private struct LoadKey: Hashable { var project: ProjectID; var query: String }

    var body: some View {
        HStack(spacing: 12) {
            sidebar.resizablePane("historyList", ideal: 340, range: 240...620, trailing: false)
            detail
        }
        .padding(EdgeInsets(top: 8, leading: 26, bottom: 22, trailing: 26))
        .task(id: LoadKey(project: project.id, query: query)) { await load() }
    }

    // MARK: List

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                TextField("Search titles and messages", text: $query).textFieldStyle(.plain).font(JC.ui(JC.Size.body))
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(JC.secondary) }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12).frame(height: 34)
            .background(Capsule().fill(JC.Fill.control))
            if let failure {
                Text(failure).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText).padding(.horizontal, 4)
            }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(list) { t in row(t) }
                }
            }
            .scrollIndicators(.never)
            .overlay {
                if loaded, list.isEmpty, failure == nil {
                    Text(query.isEmpty ? "No past conversations in this project yet." : "Nothing matches \u{201C}\(query)\u{201D}.")
                        .font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary).multilineTextAlignment(.center).padding(24)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
    }

    private func row(_ t: TranscriptSummary) -> some View {
        let on = t.id == selected
        return Button { selected = t.id } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    HarnessLogo(harnessID: t.harnessID, size: 13)
                    Text(t.title).font(JC.ui(JC.Size.bodySmall, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 4)
                    if t.sessionID != nil { Circle().fill(JC.green).frame(width: 6, height: 6).help("Open in a tab") }
                }
                HStack(spacing: 6) {
                    Text(Self.when(t.updatedAt))
                    if let n = t.messageCount { Text("\u{00B7} \(n) messages") }
                }
                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                if let s = t.snippet, !query.isEmpty {
                    Text(s).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondaryStrong).lineLimit(2)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(on ? JC.Fill.selected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated; return f
    }()
    static func when(_ d: Date) -> String { relative.localizedString(for: d, relativeTo: .now) }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let t = list.first(where: { $0.id == selected }) {
            TranscriptDetail(project: project, summary: t)
                .id(t.id)
        } else {
            Text(loaded ? "Pick a conversation to read it." : "Loading")
                .font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Loading

    private func load() async {
        // Typing waits a moment so each keystroke doesn't search every file.
        if !query.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
        if Task.isCancelled { return }
        let q = query.trimmingCharacters(in: .whitespaces)
        do {
            let r = try await model.store.request(.listTranscripts(projectID: project.id, query: q.isEmpty ? nil : q),
                                                  as: [TranscriptSummary].self, timeout: .seconds(60))
            if Task.isCancelled { return }
            list = r; failure = nil
            if selected == nil || !r.contains(where: { $0.id == selected }) { selected = r.first?.id }
        } catch {
            if Task.isCancelled { return }
            list = []; failure = "Could not load conversations: \(error.localizedDescription)"
        }
        loaded = true
    }
}

/// One past conversation: actions on top, the transcript below.
private struct TranscriptDetail: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let summary: TranscriptSummary
    @State private var feed: TranscriptFeed
    @State private var busy = false
    @State private var failure: String?
    @State private var rewinding = false
    @State private var points: [TranscriptCheckpoint] = []
    @State private var pointsLoaded = false
    @State private var confirmFiles: TranscriptCheckpoint?

    private struct Started: Decodable { var sessionID: SessionID }

    init(project: Project, summary: TranscriptSummary) {
        self.project = project; self.summary = summary
        _feed = State(initialValue: TranscriptFeed(.transcript(project.id, summary.id)))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            TranscriptView(feed: feed)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await feed.refresh(store: model.store) }
        .popover(isPresented: $rewinding, arrowEdge: .bottom) { rewindPopover }
        .alert("Put the files back?", isPresented: Binding(get: { confirmFiles != nil }, set: { if !$0 { confirmFiles = nil } }),
               presenting: confirmFiles) { p in
            Button("Rewind conversation and files", role: .destructive) { rewind(p, files: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Files the agent changed after that prompt go back to how they were. Changes you made yourself to those files are lost.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HarnessLogo(harnessID: summary.harnessID, size: 15)
                Text(summary.title).font(JC.ui(JC.Size.large, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                if let sid = summary.sessionID {
                    action("Open tab", "arrow.right.circle") { show(sid) }
                }
                if summary.canResume {
                    if summary.sessionID == nil { action("Resume", "play.fill") { await start(fork: false) } }
                    action("Fork", "arrow.triangle.branch") { await start(fork: true) }
                }
                if summary.harnessID == "claude" {
                    action("Rewind", "backward.end.alt") { rewinding = true; await loadPoints() }
                }
            }
            Text(detailLine).font(JC.mono(JC.Size.caption)).foregroundStyle(JC.secondary).lineLimit(1).truncationMode(.middle)
            if let failure { Text(failure).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText) }
            if !summary.canResume {
                Text("This agent can't reopen past conversations from here. You can read this one.")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 10, trailing: 16))
    }

    private var detailLine: String {
        [summary.cwd.map(abbreviatedPath), summary.startedAt.map { "started " + TranscriptBrowserView.when($0) }]
            .compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    private func action(_ title: String, _ symbol: String, _ run: @escaping () async -> Void) -> some View {
        Button { Task { await run() } } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(JC.ui(JC.Size.footnote, weight: .semibold))
                Text(title).font(JC.ui(JC.Size.small))
            }
        }
        .buttonStyle(PillButtonStyle(height: 28, horizontal: 11))
        .disabled(busy)
    }

    // MARK: Start

    private func show(_ sid: SessionID) {
        model.selectedSession[project.id] = sid
        withAnimation(.smooth(duration: 0.2)) { model.pages[project.id] = nil }
    }

    private func start(fork: Bool) async {
        await run(.openTranscript(projectID: project.id, transcriptID: summary.id, fork: fork))
    }

    private func run(_ command: Command) async {
        busy = true; failure = nil
        defer { busy = false }
        do {
            let r = try await model.store.request(command, as: Started.self, timeout: .seconds(120))
            show(r.sessionID)
        } catch {
            failure = error.localizedDescription
        }
    }

    // MARK: Rewind

    private func loadPoints() async {
        do {
            points = try await model.store.request(.transcriptCheckpoints(projectID: project.id, transcriptID: summary.id),
                                                   as: [TranscriptCheckpoint].self)
        } catch { points = []; failure = "Could not load checkpoints: \(error.localizedDescription)" }
        pointsLoaded = true
    }

    private var rewindPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Rewind to before a prompt").font(JC.ui(JC.Size.body, weight: .semibold))
            Text("Starts a new conversation that ends just before the prompt you pick. This one stays as it is.")
                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
            if !pointsLoaded {
                Text("Loading").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            } else if points.isEmpty {
                Text("No prompts to rewind to.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(points.reversed()) { p in checkpointRow(p) }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .padding(14).frame(width: 420)
    }

    private func checkpointRow(_ p: TranscriptCheckpoint) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(p.text).font(JC.ui(JC.Size.small)).lineLimit(2)
            HStack(spacing: 6) {
                Text(TranscriptBrowserView.when(p.at)).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                Spacer(minLength: 4)
                Button("Conversation only") { rewind(p, files: false) }
                    .buttonStyle(PillButtonStyle(height: 24, horizontal: 9))
                if p.hasFileSnapshot {
                    Button("Conversation and files") { rewinding = false; confirmFiles = p }
                        .buttonStyle(PillButtonStyle(height: 24, horizontal: 9))
                        .help("Also puts the files back as they were at that prompt")
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(Color.white.opacity(0.05)))
    }

    private func rewind(_ p: TranscriptCheckpoint, files: Bool) {
        rewinding = false
        Task { await run(.rewindTranscript(projectID: project.id, transcriptID: summary.id, checkpointID: p.id, restoreFiles: files)) }
    }
}
