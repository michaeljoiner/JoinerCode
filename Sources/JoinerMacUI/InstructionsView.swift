import SwiftUI
import AppKit
import JoinerProtocol

/// ProjectPage.instructions: what each harness loads (left) and the selected file as a readable
/// document that switches to an editor on demand (right). Lint findings and agent edit proposals
/// show as banners only when there are any.
struct InstructionsView: View {
    @Environment(AppModel.self) private var model
    let project: Project

    @State private var harnessID: HarnessID?
    @State private var accountID: AccountID?
    @State private var stack: InstructionStack?
    @State private var sources: [InstructionSource] = []
    @State private var findings: [LintFinding] = []
    @State private var selected: String?
    @State private var text = ""
    @State private var saved = ""
    @State private var editing = false
    @State private var fileMissing = false
    @State private var notEditable = false
    @State private var error: String?
    @State private var saving = false
    @State private var showNotLoaded = false
    @State private var showAllFindings = false
    @State private var showHistory = false
    @State private var editingProposal: Proposal?
    /// Bumped by each `open`, so a slow read can't land after another file was picked.
    @State private var openGeneration = 0
    /// A switch away from unsaved edits, waiting for the user to confirm.
    @State private var pendingNavigation: Navigation?

    enum Navigation: Equatable {
        case open(String)
        case harness(HarnessID)
        case new(String)
    }

    /// Used when the harness does not report its context window.
    private static let assumedContext = 200_000
    /// Harnesses that read instruction files. Generic shells are never listed.
    private static let supported: Set<HarnessID> = ["claude", "opencode", "opencode2", "agy", "pi"]

    private var harnesses: [HarnessInfo] { model.store.harnesses.filter { $0.installed && Self.supported.contains($0.id) } }
    private var harness: HarnessInfo? { harnesses.first { $0.id == harnessID } ?? harnesses.first }
    private var accounts: [Account] { model.store.accounts.filter { $0.harnessID == harness?.id } }
    private var dirty: Bool { text != saved }
    private var proposals: [Proposal] { model.store.openProposals(in: project.id).filter { $0.kind == .instructionEdit } }
    private var selectedSource: InstructionSource? { sources.first { $0.path == selected } }
    private var lineCount: Int { text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count }
    private var tokenEstimate: Int { Int((Double(text.utf8.count) / 3.6).rounded(.up)) }

    var body: some View {
        if let r = model.remote {
            // The instruction files live on the other computer's disk, which this view reads directly.
            VStack {
                JCNotice(icon: "network", tint: JC.blue, title: Text("Instructions for \(r.name)'s projects are edited on \(r.name) for now."),
                         detail: "Agents there still read them as usual.") { EmptyView() }
                    .frame(maxWidth: JC.Width.reading)
                Spacer()
            }
            .padding(JC.Space.l)
        } else {
            local
        }
    }

    private var local: some View {
        HStack(spacing: 0) {
            sidebar.resizablePane("instructionsList", ideal: 280, range: 200...520, trailing: false)
            document.frame(maxWidth: .infinity)
        }
        .task(id: "\(harness?.id ?? "")|\(accountID ?? "")") { await reloadStack() }
        .task(id: project.id) { await reloadLint() }
        .sheet(isPresented: $showHistory) {
            if let path = selected {
                InstructionHistorySheet(project: project, path: path, current: saved) {
                    Task { await open(path: path); await reloadStack(keepSelection: true) }
                }
            }
        }
        .sheet(item: $editingProposal) { ProposalEditor(proposal: $0) }
        .confirmationDialog("Discard unsaved changes?", isPresented: Binding(get: { pendingNavigation != nil },
                                                                             set: { if !$0 { pendingNavigation = nil } })) {
            Button("Discard changes", role: .destructive) {
                if let nav = pendingNavigation { pendingNavigation = nil; perform(nav) }
            }
            Button("Keep editing", role: .cancel) { pendingNavigation = nil }
        } message: {
            Text("Your edits to \((selected.map { ($0 as NSString).lastPathComponent }) ?? "this file") are not saved.")
        }
    }

    /// Leaves the open file, asking first when it has unsaved edits.
    private func navigate(_ nav: Navigation) {
        if dirty { pendingNavigation = nav } else { perform(nav) }
    }

    private func perform(_ nav: Navigation) {
        switch nav {
        case .open(let path): Task { await open(path: path) }
        case .harness(let id): harnessID = id; accountID = nil; selected = nil; editing = false; text = ""; saved = ""
        case .new(let path): openNew(path)
        }
    }

    // MARK: Left column

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                if !harnesses.isEmpty {
                    Picker("Harness", selection: Binding(get: { harness?.id ?? "" },
                                                         set: { navigate(.harness($0)) })) {
                        ForEach(harnesses) { Text($0.shortName).tag($0.id) }
                    }
                    .pickerStyle(.menu).labelsHidden()
                }
                if accounts.count > 1 {
                    Picker("Account", selection: $accountID) {
                        Text("Default account").tag(AccountID?.none)
                        ForEach(accounts) { Text($0.label).tag(Optional($0.id)) }
                    }
                    .pickerStyle(.menu).labelsHidden()
                }
                if let stack { budget(stack.launchTokens) }
            }
            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if stack != nil {
                        group("Every session", sources.filter { $0.load == .launch })
                        group("When needed", sources.filter { $0.load == .lazy || $0.load == .glob })
                        notLoadedGroup
                    } else if let error {
                        Text(error).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText).padding(8)
                    } else {
                        JCSpinner(size: 14).frame(maxWidth: .infinity).padding(.top, 40)
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 12)
            }
            .scrollIndicators(.never)

            if let name = missingProjectFile {
                Button { navigate(.new(project.rootPath + "/" + name)) } label: {
                    Label("Add \(name) to project", systemImage: "plus")
                        .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16).padding(.vertical, 14)
            }
        }
        .background(Color.white.opacity(0.025))
    }

    private func budget(_ tokens: Int) -> some View {
        let frac = min(1, Double(tokens) / Double(Self.assumedContext))
        return VStack(alignment: .leading, spacing: 7) {
            Text("\(Self.k(tokens)) tokens load every session · \(String(format: "%.1f", frac * 100))% of context")
                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondaryStrong)
                .fixedSize(horizontal: false, vertical: true)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.09))
                    Capsule().fill(frac > 0.1 ? JC.amber : JC.blue).frame(width: max(3, g.size.width * frac))
                }
            }
            .frame(height: 4)
            Text("Assumes a 200k token window.").font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
        }
        .help("Tokens are estimated from file size. The window size is assumed to be 200k.")
    }

    @ViewBuilder
    private func group(_ title: String, _ items: [InstructionSource]) -> some View {
        if !items.isEmpty {
            SectionLabel(title).padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 4)
            ForEach(items) { row($0) }
        }
    }

    @ViewBuilder
    private var notLoadedGroup: some View {
        let items = sources.filter { $0.load == .ignored }
        if !items.isEmpty {
            Button { withAnimation(.easeOut(duration: 0.15)) { showNotLoaded.toggle() } } label: {
                HStack(spacing: 5) {
                    SectionLabel("Not loaded")
                    Text("\(items.count)").font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
                    DisclosureChevron(open: showNotLoaded)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 4)
            if showNotLoaded { ForEach(items) { row($0) } }
        }
    }

    private func row(_ s: InstructionSource) -> some View {
        let on = s.path == selected
        return Button { if s.path != selected { navigate(.open(s.path)) } } label: {
            HStack(spacing: 9) {
                Image(systemName: icon(for: s.scope)).font(JC.ui(JC.Size.small))
                    .foregroundStyle(on ? JC.blueText : JC.secondary).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(fileName(s)).font(JC.ui(JC.Size.bodySmall, weight: on ? .semibold : .regular)).lineLimit(1).truncationMode(.middle)
                    Text(location(of: s)).font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if s.load != .ignored, s.tokens > 0 {
                    Text(Self.k(s.tokens)).font(JC.ui(JC.Size.caption)).monospacedDigit().foregroundStyle(JC.secondary)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(on ? JC.Fill.selected : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([abbreviatedPath(s.path), s.note].compactMap { $0 }.joined(separator: "\n"))
    }

    private func icon(for scope: InstructionScope) -> String {
        switch scope {
        case .user, .managed: "person"
        case .project, .local, .nested, .imported: "folder"
        case .memory: "brain"
        case .rules: "list.bullet"
        case .skills: "sparkles"
        }
    }

    private func fileName(_ s: InstructionSource) -> String {
        let name = (s.path as NSString).lastPathComponent
        return name.isEmpty ? s.path : name
    }

    private func location(of s: InstructionSource) -> String {
        if let g = s.glob { return "on \(g)" }
        let dir = (s.path as NSString).deletingLastPathComponent
        if dir == project.rootPath { return "project" }
        if dir.hasPrefix(project.rootPath + "/") { return String(dir.dropFirst(project.rootPath.count + 1)) + "/" }
        return abbreviatedPath(dir)
    }

    /// The root instruction file this harness would read, when the project has none yet.
    private var missingProjectFile: String? {
        guard stack != nil, let h = harness else { return nil }
        let name = h.id == "claude" ? "CLAUDE.md" : "AGENTS.md"
        let path = project.rootPath + "/" + name
        return sources.contains { $0.path == path } || selected == path ? nil : name
    }

    // MARK: Document

    private var document: some View {
        VStack(spacing: 0) {
            if selected == nil {
                placeholder(stack == nil ? "" : "Pick a file on the left to read it.")
            } else {
                header
                banners
                body(for: selected ?? "")
            }
        }
    }

    private func placeholder(_ message: String) -> some View {
        Text(message).font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text((selected.map { ($0 as NSString).lastPathComponent }) ?? "")
                        .pageTitle().lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    if fileMissing { StudioChip(text: "New file", tint: JC.blue) }
                    if dirty { Circle().fill(JC.amber).frame(width: 7, height: 7).help("Unsaved changes") }
                }
                Text(abbreviatedPath(selected ?? "")).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    .lineLimit(1).truncationMode(.middle)
                if !notEditable {
                    Text("\(Self.k(headerTokens)) tokens · \(lineCount) lines\(editing ? " (estimate)" : "")")
                        .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                }
            }
            Spacer(minLength: 12)
            if let error { Text(error).font(JC.ui(JC.Size.label)).foregroundStyle(JC.redText).lineLimit(2).frame(maxWidth: 220) }
            actions
        }
        .padding(.horizontal, 28).padding(.top, 20).padding(.bottom, 14)
    }

    private var headerTokens: Int {
        if !editing, !dirty, let t = selectedSource?.tokens, t > 0 { return t }
        return tokenEstimate
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if editing {
                StudioButton(title: dirty ? "Cancel" : "Done") { cancelEdit() }
                StudioButton(title: saving ? "Saving" : "Save", filled: dirty ? JC.blue : nil) { Task { await save() } }
                    .disabled(!dirty || saving)
                    .keyboardShortcut("s", modifiers: .command)
            } else {
                StudioButton(title: "History") { showHistory = true }
                    .disabled(notEditable || fileMissing || model.isDemo)
                    .help("Earlier versions JoinerCode replaced, with a diff and Restore")
                StudioButton(title: "Edit", filled: JC.blue) { editing = true }
                    .disabled(notEditable)
            }
            Button { reveal() } label: { Image(systemName: "folder") }
                .buttonStyle(RectButtonStyle(height: 28, radius: JC.Radius.row))
                .disabled(model.isDemo || fileMissing)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal in Finder")
        }
    }

    @ViewBuilder
    private func body(for path: String) -> some View {
        if notEditable {
            placeholder("This entry is a folder or a remote source, so there is no single file to show.")
        } else if editing {
            CodeEditor(text: $text).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if text.isEmpty {
            placeholder("This file is empty.")
        } else {
            ScrollView {
                MarkdownView(source: text)
                    .frame(maxWidth: JC.Width.reading, alignment: .leading)
                    .padding(.horizontal, 28).padding(.vertical, 12).padding(.bottom, 40)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: Banners

    @ViewBuilder
    private var banners: some View {
        if !findings.isEmpty || !proposals.isEmpty {
            VStack(spacing: 8) {
                ForEach(proposals) { proposalBanner($0) }
                ForEach(showAllFindings ? findings : Array(findings.prefix(3))) { findingBanner($0) }
                if findings.count > 3 {
                    Button(showAllFindings ? "Show fewer checks" : "Show \(findings.count - 3) more checks") { showAllFindings.toggle() }
                        .buttonStyle(.plain).font(JC.ui(JC.Size.label)).foregroundStyle(JC.blueText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 28).padding(.bottom, 8)
        }
    }

    private func findingBanner(_ f: LintFinding) -> some View {
        let color: Color = f.severity == .error ? JC.redText : f.severity == .warning ? JC.amberText : JC.blueText
        return HStack(alignment: .center, spacing: 10) {
            Circle().fill(color).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(f.message).font(JC.ui(JC.Size.bodySmall)).fixedSize(horizontal: false, vertical: true)
                Text(relative(f.path) + (f.line.map { ":\($0)" } ?? "")).font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button("Open") { if f.path != selected { navigate(.open(f.path)) } }
                .buttonStyle(.plain).font(JC.ui(JC.Size.small)).foregroundStyle(JC.blueText)
            if let fix = f.fixID {
                StudioButton(title: f.fixTitle ?? "Fix") { Task { await apply(fix) } }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glassSurface(.card, cornerRadius: JC.Radius.card)
    }

    private func proposalBanner(_ p: Proposal) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "sparkles").font(JC.ui(JC.Size.small)).foregroundStyle(JC.blueText)
                VStack(alignment: .leading, spacing: 1) {
                    Text(p.title).font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                    if let path = p.path {
                        Text(relative(path)).font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                StudioButton(title: "Reject") { resolve(p, approve: false) }
                StudioButton(title: "Edit") { editingProposal = p }
                StudioButton(title: "Accept", filled: JC.blue) { resolve(p, approve: true) }
            }
            if let d = p.diff {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(d.split(separator: "\n", omittingEmptySubsequences: false).prefix(8).enumerated()), id: \.offset) { _, line in
                        Text(String(line)).font(JC.mono(JC.Size.caption))
                            .foregroundStyle(line.hasPrefix("+") ? JC.greenText : line.hasPrefix("-") ? JC.redText : JC.secondaryStrong)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .glassSurface(.card, cornerRadius: JC.Radius.card)
    }

    private func relative(_ path: String) -> String {
        path.hasPrefix(project.rootPath + "/") ? String(path.dropFirst(project.rootPath.count + 1)) : abbreviatedPath(path)
    }

    // MARK: Actions

    private func openNew(_ path: String) {
        selected = path; text = ""; saved = ""; fileMissing = true; notEditable = false; error = nil; editing = true
    }

    private func cancelEdit() {
        let reload = error?.hasPrefix("The file changed on disk") == true
        text = saved; editing = false
        if reload, let s = selected { Task { await open(path: s) } }
        if fileMissing, selectedSource == nil { selected = nil }
    }

    private func reveal() {
        guard let path = selected else { return }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func open(path: String) async {
        error = nil; editing = false
        selected = path
        openGeneration += 1
        let generation = openGeneration
        let expanded = (path as NSString).expandingTildeInPath
        if model.isDemo {
            text = DemoInstructions.text(for: path); saved = text; fileMissing = false
            notEditable = path.hasSuffix("/skills"); return
        }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir)
        if path.hasPrefix("http") || isDir.boolValue { notEditable = true; text = ""; saved = ""; fileMissing = false; return }
        notEditable = false; fileMissing = !exists
        let content = await Task.detached { (try? String(contentsOfFile: expanded, encoding: .utf8)) ?? "" }.value
        // Another file was opened while this one was read.
        guard generation == openGeneration, selected == path else { return }
        text = content; saved = content
    }

    private func save() async {
        guard let path = selected else { return }
        saving = true; error = nil
        defer { saving = false }
        // What is written is what was on screen when Save was pressed; anything typed during the
        // write stays unsaved.
        let content = text
        do {
            _ = try await model.store.request(.writeInstructionFile(projectID: project.id, path: path, content: content))
            guard selected == path else { return }
            saved = content; fileMissing = false
            if text == content { editing = false }
            await reloadStack(keepSelection: true)
            await reloadLint()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply(_ fixID: String) async {
        do {
            _ = try await model.store.request(.applyLintFix(projectID: project.id, fixID: fixID))
            await reloadLint()
            await reloadStack(keepSelection: true)
            if let s = selected, !dirty { await open(path: s) }
        } catch { self.error = error.localizedDescription }
    }

    private func resolve(_ p: Proposal, approve: Bool) {
        if model.isDemo { model.send(.resolveProposal(id: p.id, approve: approve)); return }
        Task {
            do {
                _ = try await model.store.request(.resolveProposal(id: p.id, approve: approve))
            } catch {
                self.error = error.localizedDescription
                return
            }
            guard approve else { return }
            await reloadStack(keepSelection: true)
            await reloadLint()
            // The accepted edit changed the file on disk: show it, so the next Save doesn't overwrite it.
            if let s = selected, p.path.map({ ($0 as NSString).expandingTildeInPath == (s as NSString).expandingTildeInPath }) ?? true {
                if dirty { error = "The file changed on disk. Cancel to see the accepted edit, or Save to replace it." }
                else { await open(path: s) }
            }
        }
    }

    private func reloadStack(keepSelection: Bool = false) async {
        guard let h = harness else { return }
        do {
            let s = try await model.store.request(.instructionStack(projectID: project.id, harnessID: h.id, accountID: accountID),
                                                  as: InstructionStack.self)
            let visible = await existing(s.sources)
            stack = s; sources = visible; error = nil
            if !keepSelection || selected == nil {
                let first = visible.first { $0.path.hasPrefix(project.rootPath) && $0.load == .launch } ?? visible.first
                if selected == nil, let first { await open(path: first.path) }
            }
        } catch {
            stack = nil; sources = []; self.error = error.localizedDescription
        }
    }

    /// Drops sources whose file or folder is not on disk (a missing MEMORY.md is not a row).
    private func existing(_ all: [InstructionSource]) async -> [InstructionSource] {
        if model.isDemo { return all.filter { !($0.tokens == 0 && ($0.note ?? "").localizedCaseInsensitiveContains("not found")) } }
        return await Task.detached {
            all.filter { $0.path.hasPrefix("http") || FileManager.default.fileExists(atPath: ($0.path as NSString).expandingTildeInPath) }
        }.value
    }

    private func reloadLint() async {
        findings = (try? await model.store.request(.lintInstructions(projectID: project.id), as: [LintFinding].self)) ?? []
    }

    static func k(_ tokens: Int) -> String {
        tokens >= 1000 ? String(format: "%.1fk", Double(tokens) / 1000) : "\(tokens)"
    }
}

/// Demo-mode file bodies, from the Instructions artboard.
enum DemoInstructions {
    static func text(for path: String) -> String {
        if path.hasSuffix("/.claude/CLAUDE.md") {
            return """
            # Personal preferences

            Applies to every project on this machine.

            ## Style
            - Write plainly. No filler words, no em dashes.
            - Prefer **small, reviewable** changes over big rewrites.
            - Ask before deleting files you did not create.

            ## Tools
            1. Use `rg` instead of `grep`.
            2. Run builds through the project's build script.
            """
        }
        return """
        # Fitness app

        SwiftUI iOS app and a Kotlin Compose Android app that must match. Read [the plan](https://example.com/plan) before changing the timer.

        ## Rules
        - Format every duration with `RestFormatter` (iOS) or `RestFormat` (Android).
        - Give tappable views an `accessibilityIdentifier` or `testTag`.
        - Run the rest-timer flow on **both phones** before calling a timer task done.
        - Legacy timer code lives in `src/legacy/Timer.swift`.

        > Keep the two apps in step. A feature is not done until both platforms behave the same.

        ## Build
        1. Open a worktree for the task.
        2. Build the iOS app, then the Android app.
        3. Run the flows.

        ```
        xcodebuild -scheme Fitness -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
        ./gradlew :app:assembleDebug
        ```
        """
    }
}
