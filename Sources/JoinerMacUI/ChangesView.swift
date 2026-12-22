import SwiftUI
import AppKit
import JoinerProtocol

/// One rendered line of a unified diff.
struct DiffLine: Identifiable, Equatable {
    enum Kind { case add, del, context, hunk, note }
    let id: Int
    let kind: Kind
    let number: String
    let text: String

    /// Parses a unified diff. File headers before the first hunk are dropped. Capped so a huge diff stays cheap.
    static func parse(_ diff: String, limit: Int = 4000) -> [DiffLine] {
        var out: [DiffLine] = []
        var oldN = 0, newN = 0
        var inHunk = false
        for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if out.count >= limit {
                out.append(DiffLine(id: out.count, kind: .note, number: "", text: "Diff truncated at \(limit) lines"))
                break
            }
            let line = String(raw)
            if line.hasPrefix("@@") {
                inHunk = true
                // @@ -a,b +c,d @@
                let parts = line.split(separator: " ")
                if parts.count >= 3 {
                    oldN = Int(parts[1].dropFirst().split(separator: ",").first ?? "") ?? 0
                    newN = Int(parts[2].dropFirst().split(separator: ",").first ?? "") ?? 0
                }
                out.append(DiffLine(id: out.count, kind: .hunk, number: "", text: line))
                continue
            }
            guard inHunk else {
                if line.hasPrefix("Binary files") { out.append(DiffLine(id: out.count, kind: .note, number: "", text: line)) }
                continue
            }
            if line.hasPrefix("+") {
                out.append(DiffLine(id: out.count, kind: .add, number: String(newN), text: line)); newN += 1
            } else if line.hasPrefix("-") {
                out.append(DiffLine(id: out.count, kind: .del, number: String(oldN), text: line)); oldN += 1
            } else if line.hasPrefix("\\") {
                out.append(DiffLine(id: out.count, kind: .note, number: "", text: line))
            } else if line.hasPrefix(" ") || !line.isEmpty {
                out.append(DiffLine(id: out.count, kind: .context, number: String(newN), text: line)); oldN += 1; newN += 1
            }
        }
        return out
    }
}

/// Minimal read-only review: changed files on the left, a plain diff on the right. No comments.
struct ChangesView: View {
    @Environment(AppModel.self) private var model
    let session: Session

    @State private var files: [FileChange] = []
    @State private var selected: String?
    @State private var lines: [DiffLine] = []
    @State private var loaded = false
    @State private var failure: String?
    @State private var source: ChangesSource = .vsBase
    @State private var checkpoints: [TurnCheckpointSummary] = []
    @State private var pickedCheckpoint: String?
    @State private var sectionText: [String: String] = [:]
    @State private var diffNote: String?
    @State private var visibleLimit = ChangesView.pageSize
    @State private var comments: [ReviewComment] = []
    @State private var composing: Int?
    @State private var draftText = ""
    @State private var confirmRewind: TurnCheckpointSummary?
    @State private var rewindStatus: String?

    /// Lines drawn at first and per "Show more", so a 5,000 line diff never builds thousands of rows at once.
    static let pageSize = 400

    private struct ListKey: Hashable {
        var id: SessionID; var changes: ChangeSummary?; var source: ChangesSource; var checkpoint: String?
    }
    private struct DiffKey: Hashable { var list: ListKey; var path: String? }
    private struct DiffReply: Decodable { var diff: String }

    private var listKey: ListKey { ListKey(id: session.id, changes: session.changes, source: source, checkpoint: pickedCheckpoint) }

    var body: some View {
        HStack(spacing: 0) {
            fileList.resizablePane("changesFiles", ideal: 250, range: 180...520, trailing: false)
            diffPane
        }
        .task(id: listKey) { await loadFiles() }
        .task(id: DiffKey(list: listKey, path: selected)) { await loadDiff() }
    }

    // MARK: Files

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 2) {
            sourcePicker
            if source == .checkpoints { timeline }
            SectionLabel(files.isEmpty ? "No changes" : "\(files.count) file\(files.count == 1 ? "" : "s") changed")
                .padding(EdgeInsets(top: 4, leading: 10, bottom: 8, trailing: 10))
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(files) { f in fileRow(f) }
                }
            }
            .scrollIndicators(.never)
            prCard
        }
        .padding(EdgeInsets(top: 12, leading: 10, bottom: 12, trailing: 10))
    }

    private func fileRow(_ f: FileChange) -> some View {
        let on = f.path == selected
        let (letter, color) = Self.badge(f.kind)
        return Button { selected = f.path } label: {
            HStack(spacing: 8) {
                Text(letter).font(JC.ui(JC.Size.bodySmall, weight: .bold)).foregroundStyle(color).frame(width: 12)
                Text((f.path as NSString).lastPathComponent).font(JC.ui(JC.Size.bodySmall)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(Self.counts(f)).font(JC.mono(JC.Size.caption)).foregroundStyle(QI.textMuted)
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(on ? JC.Fill.selected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(f.path)
    }

    static func badge(_ k: FileChangeKind) -> (String, Color) {
        switch k {
        case .modified: ("M", JC.amberText)
        case .added: ("A", JC.greenText)
        case .deleted: ("D", JC.redText)
        case .renamed: ("R", JC.blueText)
        }
    }

    static func counts(_ f: FileChange) -> String {
        if f.binary { return "binary" }
        var parts: [String] = []
        if f.insertions > 0 || f.deletions == 0 { parts.append("+\(f.insertions)") }
        if f.deletions > 0 { parts.append("\u{2212}\(f.deletions)") }
        return parts.joined(separator: " ")
    }

    // MARK: Pull request

    private var settings: ProjectPRSettings {
        model.store.projects.first { $0.id == session.projectID }?.prSettings ?? ProjectPRSettings()
    }

    private func setSettings(_ change: (inout ProjectPRSettings) -> Void) {
        guard var p = model.store.projects.first(where: { $0.id == session.projectID }) else { return }
        var s = p.prSettings ?? ProjectPRSettings()
        change(&s)
        p.prSettings = s
        model.send(.upsertProject(p))
    }

    private func pr(_ action: PRAction) { model.send(.prAction(sessionID: session.id, action: action)) }

    private func cardButton(_ title: String, prominent: Bool = false, tint: Color = JC.blue, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(JC.ui(JC.Size.label, weight: prominent ? .semibold : .regular))
                .foregroundStyle(prominent ? QI.onAccent : QI.text)
                .padding(.horizontal, 10).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(prominent ? tint : JC.Fill.control))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var prCard: some View {
        if let pr = session.pr {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("PR #\(pr.number)").font(JC.ui(JC.Size.small, weight: .semibold))
                    Text(Self.stateLine(pr)).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
                if !pr.failing.isEmpty {
                    Text(pr.failing.joined(separator: "\n")).font(JC.mono(JC.Size.caption)).foregroundStyle(JC.secondaryStrong)
                        .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                }
                prButtons(pr)
                if pr.state != .merged && pr.state != .closed { automation }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill((pr.failing.isEmpty ? QI.text : JC.red).opacity(pr.failing.isEmpty ? 0.05 : 0.08)))
            .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous)
                .strokeBorder(pr.failing.isEmpty ? JC.Fill.hairline : JC.red.opacity(0.25), lineWidth: 1))
        } else if session.worktree != nil, !files.isEmpty || session.changes != nil {
            VStack(alignment: .leading, spacing: 8) {
                Text("No pull request yet").font(JC.ui(JC.Size.small, weight: .semibold))
                Text("Pushes the branch and opens a PR with GitHub's gh tool.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    cardButton("Create PR", prominent: true) { pr(.create) }
                    cardButton("Check for one") { pr(.refresh) }
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
        }
    }

    static func stateLine(_ pr: PRStatus) -> String {
        switch pr.state {
        case .merged: return "Merged"
        case .closed: return "Closed"
        default: break
        }
        var parts: [String] = []
        if pr.state == .draft { parts.append("Draft") }
        if pr.checksTotal > 0 {
            parts.append(pr.failing.isEmpty ? "\(pr.checksPassed) of \(pr.checksTotal) checks passed" : "\(pr.failing.count) failing")
        }
        switch pr.reviewDecision {
        case "APPROVED": parts.append("approved")
        case "CHANGES_REQUESTED": parts.append("changes requested")
        default: break
        }
        if pr.mergeable == "CONFLICTING" { parts.append("conflicts") }
        return parts.isEmpty ? "Open" : parts.joined(separator: ", ")
    }

    @ViewBuilder
    private func prButtons(_ p: PRStatus) -> some View {
        let canMerge = p.state == .open && p.mergeable != "CONFLICTING"
        ChipFlowLayout {
            if p.state == .merged {
                cardButton("Archive session", prominent: true) { pr(.archive) }
            } else if p.state == .open {
                if !p.failing.isEmpty { cardButton("Fix with agent", prominent: true, tint: QI.error) { pr(.fixChecks) } }
                if canMerge { cardButton("Merge", prominent: p.failing.isEmpty && p.isGreen) { pr(.merge) } }
                if (p.reviewCount ?? 0) > 0 || p.reviewDecision == "CHANGES_REQUESTED" {
                    cardButton("Send review comments") { pr(.sendReviewComments) }
                }
                if !p.autoMerge { cardButton("Merge when green") { pr(.enableAutoMerge) } }
            }
            cardButton("Refresh") { pr(.refresh) }
            // Only a web link: a PR URL comes from outside and must not open a local file or another app.
            cardButton("Open PR") { if let u = URL(string: p.url), u.scheme?.lowercased() == "https" { NSWorkspace.shared.open(u) } }
        }
    }

    /// Per-project switches for what JoinerCode does without asking.
    private var automation: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Send failing checks to the agent", isOn: Binding(
                    get: { settings.autoFixChecks == true }, set: { v in setSettings { $0.autoFixChecks = v } }))
                Toggle("Merge when every check passes", isOn: Binding(
                    get: { settings.autoMergeWhenGreen == true }, set: { v in setSettings { $0.autoMergeWhenGreen = v } }))
                Toggle("Close the agent after the PR merges", isOn: Binding(
                    get: { settings.archiveAfterMerge != false }, set: { v in setSettings { $0.archiveAfterMerge = v } }))
            }
            .toggleStyle(.checkbox).font(JC.ui(JC.Size.label)).padding(.top, 6)
        } label: {
            Text("Automation for this project").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
        }
    }

    // MARK: Diff

    private var diffPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(selected ?? "").font(JC.mono(JC.Size.bodySmall)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if let selected { openButton(selected) }
            }
            .padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 44)
            if let failure {
                placeholder(failure)
            } else if selected == nil {
                placeholder(loaded ? "Nothing to review yet." : "Loading changes")
            } else if lines.isEmpty {
                placeholder("No textual changes in this file.")
            } else {
                // A two-axis scroll view centers content smaller than itself; pin it top-leading
                // and at least as large as the viewport.
                GeometryReader { geo in
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(lines.prefix(visibleLimit)) { l in
                                row(l)
                                if composing == l.id { commentEditor(for: l) }
                            }
                            if lines.count > visibleLimit {
                                Button("Show \(min(Self.pageSize, lines.count - visibleLimit)) more of \(lines.count - visibleLimit) lines") {
                                    visibleLimit += Self.pageSize
                                }
                                .buttonStyle(.plain).font(JC.ui(JC.Size.label)).foregroundStyle(JC.blueText)
                                .padding(.horizontal, 54).padding(.vertical, 8)
                            }
                            if let diffNote {
                                Text(diffNote).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                                    .padding(.horizontal, 54).padding(.vertical, 8)
                            }
                        }
                        .padding(.vertical, 8)
                        .frame(minWidth: max(600, geo.size.width), minHeight: geo.size.height, alignment: .topLeading)
                    }
                }
            }
            if !comments.isEmpty { reviewBar }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ l: DiffLine) -> some View {
        HStack(alignment: .top, spacing: 0) {
            gutter(l)
            Text(l.number).foregroundStyle(QI.textMuted)
                .frame(width: 44, alignment: .trailing).padding(.trailing, 10)
            Text(l.text.isEmpty ? " " : l.text).fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(Self.color(l.kind))
            Spacer(minLength: 0)
        }
        .font(JC.mono(JC.Size.small))
        .frame(height: 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.tint(l.kind))
    }

    private static func color(_ k: DiffLine.Kind) -> Color {
        switch k {
        case .add: QI.text
        case .del: QI.text
        case .hunk: JC.blueText.opacity(0.8)
        case .note: JC.secondary
        case .context: JC.termText
        }
    }

    private static func tint(_ k: DiffLine.Kind) -> Color {
        switch k {
        case .add: QI.diffAddBg
        case .del: QI.diffRemoveBg
        case .hunk: JC.blue.opacity(0.06)
        default: .clear
        }
    }

    // MARK: Open

    private var root: String { session.worktree?.path ?? session.cwd }

    private static let xcodeTypes: Set<String> = ["swift", "m", "mm", "h", "xcstrings", "plist", "storyboard", "xib", "entitlements"]
    /// Xcode's location, looked up once rather than on every redraw.
    @MainActor private static let xcodeURL: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode")

    private func openButton(_ path: String) -> some View {
        let url = URL(fileURLWithPath: root).appending(path: path)
        let xcode = Self.xcodeURL
        let useXcode = xcode != nil && Self.xcodeTypes.contains(url.pathExtension.lowercased())
            && files.first(where: { $0.path == path })?.kind != .deleted
        return Button {
            // The disk is checked on click, not while drawing.
            if useXcode, let xcode, FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.open([url], withApplicationAt: xcode, configuration: NSWorkspace.OpenConfiguration())
            } else if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                NSWorkspace.shared.open(URL(fileURLWithPath: root))
            }
        } label: { InfoChip(height: 24) { Text(useXcode ? "Open in Xcode" : "Open in Finder") } }
        .buttonStyle(.plain)
    }

    // MARK: Loading

    private func loadFiles() async {
        do {
            switch source {
            case .vsBase:
                let list = try await model.store.request(.listChanges(sessionID: session.id), as: [FileChange].self)
                // A newer load (another session, a finished turn) replaced this one while it waited.
                if Task.isCancelled { return }
                files = list; sectionText = [:]; diffNote = nil
            case .thisTurn, .uncommitted, .checkpoints:
                try await loadSections()
                if Task.isCancelled { return }
            }
            failure = nil
            if selected == nil || !files.contains(where: { $0.path == selected }) { selected = files.first?.path }
        } catch {
            if Task.isCancelled { return }
            files = []; selected = nil; failure = "Could not load changes: \(error.localizedDescription)"
        }
        loaded = true
    }

    /// One diff request for the whole source, split into files off the main thread.
    private func loadSections() async throws {
        let list = try await model.store.request(.listCheckpoints(sessionID: session.id), as: [TurnCheckpointSummary].self)
        if Task.isCancelled { return }
        checkpoints = list
        let from: String, to: String?
        switch source {
        case .uncommitted:
            (from, to) = ("HEAD", nil)
        case .thisTurn:
            guard let last = list.last else { files = []; sectionText = [:]; diffNote = "No agent turn has finished yet."; return }
            (from, to) = (list.dropLast().last?.refName ?? "HEAD", last.refName)
        default:
            guard let cp = list.first(where: { $0.refName == pickedCheckpoint }) ?? list.last else {
                files = []; sectionText = [:]; diffNote = "No checkpoints yet. One is saved each time the agent finishes a turn."; return
            }
            if pickedCheckpoint != cp.refName { pickedCheckpoint = cp.refName }
            let idx = list.firstIndex(of: cp) ?? 0
            (from, to) = (idx > 0 ? list[idx - 1].refName : "HEAD", cp.refName)
        }
        let r = try await model.store.request(.checkpointDiff(sessionID: session.id, fromRef: from, toRef: to), as: CheckpointDiffReply.self)
        if Task.isCancelled { return }
        let text = r.diff
        let sections = await Task.detached(priority: .userInitiated) { DiffSplitter.split(text) }.value
        if Task.isCancelled { return }
        files = sections.map(\.change)
        sectionText = Dictionary(sections.map { ($0.change.path, $0.text) }, uniquingKeysWith: { a, _ in a })
        diffNote = r.truncated == true ? "This diff is very large and was cut. Open the files to see the rest." : nil
    }

    private func loadDiff() async {
        guard let path = selected else { lines = []; return }
        visibleLimit = Self.pageSize; composing = nil
        do {
            let text: String
            if source == .vsBase {
                text = try await model.store.request(.fileDiff(sessionID: session.id, path: path), as: DiffReply.self).diff
            } else {
                text = sectionText[path] ?? ""
            }
            if Task.isCancelled { return }
            lines = await Task.detached(priority: .userInitiated) { DiffLine.parse(text) }.value
            failure = nil
        } catch {
            if !Task.isCancelled { lines = []; failure = "Could not load the diff: \(error.localizedDescription)" }
        }
    }

    // MARK: Sources and rewind

    private var sourcePicker: some View {
        let picker = Picker("Source", selection: $source) {
            ForEach(ChangesSource.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        // The four segments need about 360 points and won't shrink; in a narrower pane they pushed the whole
        // list out past both its edges, so it becomes a menu there.
        return ViewThatFits(in: .horizontal) {
            picker.pickerStyle(.segmented)
            picker.pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(EdgeInsets(top: 0, leading: 0, bottom: 8, trailing: 0))
        .onChange(of: source) { _, _ in selected = nil; lines = []; rewindStatus = nil }
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(checkpoints.reversed()) { cp in checkpointRow(cp) }
                }
            }
            .frame(maxHeight: 170).scrollIndicators(.never)
            if let cp = checkpoints.first(where: { $0.refName == pickedCheckpoint }) { rewindControls(cp) }
        }
        .padding(.bottom, 8)
    }

    private func checkpointRow(_ cp: TurnCheckpointSummary) -> some View {
        let on = cp.refName == pickedCheckpoint
        return Button { pickedCheckpoint = cp.refName; selected = nil } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text("Turn \(cp.turn)").font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                    Spacer(minLength: 4)
                    Text(cp.createdAt, style: .time).font(JC.mono(JC.Size.caption)).foregroundStyle(JC.secondary)
                }
                if !cp.statLine.isEmpty {
                    Text(cp.statLine).font(JC.mono(JC.Size.caption)).foregroundStyle(JC.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(on ? JC.Fill.selected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func rewindControls(_ cp: TurnCheckpointSummary) -> some View {
        let reason = rewindDisabledReason(for: session)
        VStack(alignment: .leading, spacing: 4) {
            Button { confirmRewind = cp } label: {
                Text("Rewind to turn \(cp.turn)").font(JC.ui(JC.Size.label, weight: .semibold))
                    .padding(.horizontal, 10).frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
            }
            .buttonStyle(.plain).disabled(reason != nil).opacity(reason == nil ? 1 : 0.45)
            if model.has(DaemonFeature.checkpointFork) {
                Button { fork(from: cp) } label: {
                    Text("Fork from this turn").font(JC.ui(JC.Size.label, weight: .semibold))
                        .padding(.horizontal, 10).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
                }
                .buttonStyle(.plain)
                .help("Starts a new agent whose files begin at this turn. This agent keeps going unchanged.")
            }
            if let reason {
                Text(reason).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let rewindStatus {
                Text(rewindStatus).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .confirmationDialog("Rewind files to turn \(confirmRewind?.turn ?? cp.turn)?", isPresented: Binding(
            get: { confirmRewind != nil }, set: { if !$0 { confirmRewind = nil } })) {
            Button("Rewind files", role: .destructive) { if let c = confirmRewind { rewind(to: c) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Edits after this turn are removed, and files the agent created since then are deleted. The agent is told. What is replaced is saved, so it can be recovered with git.")
        }
    }

    private func fork(from cp: TurnCheckpointSummary) {
        rewindStatus = "Forking from turn \(cp.turn)"
        Task {
            do {
                let r = try await model.store.request(.forkFromCheckpoint(sessionID: session.id, refName: cp.refName),
                                                      as: ForkResult.self, timeout: .seconds(60))
                rewindStatus = "Forked into a new agent."
                model.selectedSession[session.projectID] = r.sessionID
                model.select(.project(session.projectID))
            } catch {
                rewindStatus = "No fork was made. \(error.localizedDescription)"
            }
        }
    }

    private func rewind(to cp: TurnCheckpointSummary) {
        confirmRewind = nil
        rewindStatus = "Rewinding"
        Task {
            do {
                let r = try await model.store.request(.restoreCheckpoint(sessionID: session.id, refName: cp.refName),
                                                      as: CheckpointRestoreResult.self)
                rewindStatus = r.note ?? "Files are back at turn \(cp.turn)."
                await loadFiles()
            } catch {
                rewindStatus = "Nothing was changed. \(error.localizedDescription)"
            }
        }
    }

    // MARK: Line comments

    @ViewBuilder
    private func gutter(_ l: DiffLine) -> some View {
        let commentable = (l.kind == .add || l.kind == .del || l.kind == .context) && Int(l.number) != nil
        let has = comments.contains { $0.path == selected && $0.line == Int(l.number) && $0.onOldSide == (l.kind == .del) }
        if commentable {
            Button { composing = composing == l.id ? nil : l.id; draftText = "" } label: {
                Image(systemName: has ? "text.bubble.fill" : "plus.circle.fill")
                    .font(.system(size: 11)).foregroundStyle(has ? JC.blueText : JC.blueText.opacity(0.55))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).help("Comment on this line")
        } else {
            Color.clear.frame(width: 22, height: 22)
        }
    }

    private func commentEditor(for l: DiffLine) -> some View {
        HStack(spacing: 8) {
            TextField("Comment for the agent", text: $draftText, axis: .vertical)
                .textFieldStyle(.plain).font(JC.ui(JC.Size.bodySmall)).lineLimit(1...5)
                .padding(8).frame(maxWidth: 520)
                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
                .onSubmit { addComment(on: l) }
            cardButton("Add", prominent: true) { addComment(on: l) }
            cardButton("Cancel") { composing = nil }
        }
        .padding(.leading, 76).padding(.vertical, 6)
    }

    private func addComment(on l: DiffLine) {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let path = selected, let n = Int(l.number) else { return }
        comments.append(ReviewComment(path: path, line: n, onOldSide: l.kind == .del, text: text))
        composing = nil; draftText = ""
    }

    private var reviewBar: some View {
        HStack(alignment: .top, spacing: 8) {
            ChipFlowLayout {
                ForEach(comments) { c in
                    Button { comments.removeAll { $0.id == c.id } } label: {
                        InfoChip(height: 24) { Text("\(ReviewDraft.chipLabel(c))  \u{2715}") }
                    }
                    .buttonStyle(.plain).help("\(c.text)\n\nClick to remove")
                }
            }
            Spacer(minLength: 0)
            cardButton("Send \(comments.count) review comment\(comments.count == 1 ? "" : "s")", prominent: true) {
                model.send(.sendReview(sessionID: session.id, comments: comments, note: nil))
                comments = []
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(JC.Fill.card)
    }
}

/// Demo-mode replies for `listChanges` and `fileDiff` (the Changes artboard's content).
enum ChangesDemo {
    static func files(for session: SessionID) -> [FileChange] {
        guard session == "workout-timer" else { return [] }
        return [
            FileChange(path: "Fitness/Timer/RestTimerView.swift", kind: .modified, insertions: 58, deletions: 21),
            FileChange(path: "Fitness/Timer/RestFormatter.swift", kind: .added, insertions: 41, deletions: 0),
            FileChange(path: "Fitness/Model/WorkoutModel.swift", kind: .modified, insertions: 12, deletions: 9),
            FileChange(path: "FitnessTests/RestTimerTests.swift", kind: .added, insertions: 27, deletions: 0),
            FileChange(path: "Fitness/Localizable.xcstrings", kind: .modified, insertions: 4, deletions: 8),
            FileChange(path: "Fitness/Timer/LegacyTimer.swift", kind: .deleted, insertions: 0, deletions: 0),
        ]
    }

    static func diff(for path: String) -> String {
        """
        diff --git a/\(path) b/\(path)
        index 3f2a1c4..9b7e0d2 100644
        --- a/\(path)
        +++ b/\(path)
        @@ -41,11 +41,13 @@ struct RestTimerView: View {
             var body: some View {
                 VStack(spacing: 18) {
        -            Text("\\(remaining)")
        +            Text(RestFormatter.string(remaining))
        +                .font(.system(size: 64, weight: .bold, design: .rounded))
        +                .contentTransition(.numericText(countsDown: true))
                     RestRing(progress: progress)
        -                .frame(width: 200)
        +                .frame(width: 220, height: 220)
                     Button("Skip rest", action: model.skipRest)
        +                .accessibilityIdentifier("rest.skip")
                         .buttonStyle(.borderedProminent)
                 }
        """
    }
}

