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

    private struct ListKey: Hashable { var id: SessionID; var changes: ChangeSummary? }
    private struct DiffKey: Hashable { var list: ListKey; var path: String? }
    private struct DiffReply: Decodable { var diff: String }

    private var listKey: ListKey { ListKey(id: session.id, changes: session.changes) }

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
                Text(Self.counts(f)).font(JC.mono(JC.Size.caption)).foregroundStyle(Color.white.opacity(0.55))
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
                .foregroundStyle(prominent ? Color(hex: "#06222c") : Color.primary.opacity(0.9))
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
            .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill((pr.failing.isEmpty ? Color.white : JC.red).opacity(pr.failing.isEmpty ? 0.05 : 0.08)))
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
                if !p.failing.isEmpty { cardButton("Fix with agent", prominent: true, tint: Color(hex: "#FF6B61")) { pr(.fixChecks) } }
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
                            ForEach(lines) { l in row(l) }
                        }
                        .padding(.vertical, 8)
                        .frame(minWidth: max(600, geo.size.width), minHeight: geo.size.height, alignment: .topLeading)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ l: DiffLine) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text(l.number).foregroundStyle(Color.white.opacity(0.38))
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
        case .add: Color(hex: "#B8F0C6")
        case .del: Color(hex: "#FFB3AD")
        case .hunk: JC.blueText.opacity(0.8)
        case .note: JC.secondary
        case .context: JC.termText
        }
    }

    private static func tint(_ k: DiffLine.Kind) -> Color {
        switch k {
        case .add: JC.green.opacity(0.12)
        case .del: JC.red.opacity(0.12)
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
            let list = try await model.store.request(.listChanges(sessionID: session.id), as: [FileChange].self)
            // A newer load (another session, a finished turn) replaced this one while it waited.
            if Task.isCancelled { return }
            files = list
            failure = nil
            if selected == nil || !list.contains(where: { $0.path == selected }) { selected = list.first?.path }
        } catch {
            if Task.isCancelled { return }
            files = []; selected = nil; failure = "Could not load changes: \(error.localizedDescription)"
        }
        loaded = true
    }

    private func loadDiff() async {
        guard let path = selected else { lines = []; return }
        do {
            let r = try await model.store.request(.fileDiff(sessionID: session.id, path: path), as: DiffReply.self)
            if Task.isCancelled { return }
            lines = DiffLine.parse(r.diff)
            failure = nil
        } catch {
            if !Task.isCancelled { lines = []; failure = "Could not load the diff: \(error.localizedDescription)" }
        }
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

