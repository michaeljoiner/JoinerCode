import SwiftUI
import AppKit
import JoinerProtocol

/// One row in the palette. Built once when the palette opens.
struct PaletteItem: Identifiable {
    enum Group: Int, CaseIterable {
        case agents, actions, projects, tasks
        var title: String {
            switch self { case .agents: "Agents"; case .actions: "Actions"; case .projects: "Projects"; case .tasks: "Board" }
        }
    }
    let id: String
    let group: Group
    let title: String
    let detail: String
    var dot: Color?
    var hint: String?
    /// Lowercased text the query is matched against.
    let haystack: String
    let run: @MainActor (AppModel) -> Void
}

enum PaletteSearch {
    /// Subsequence match with bonuses for word starts, runs and prefixes. Nil means no match.
    static func score(_ query: String, in text: String) -> Int? {
        if query.isEmpty { return 0 }
        let q = Array(query), t = Array(text)
        var qi = 0, score = 0, run = 0
        for (i, ch) in t.enumerated() where qi < q.count {
            if ch == q[qi] {
                run += 1
                score += 1 + run * 2
                if i == 0 { score += 8 } else if t[i - 1] == " " || t[i - 1] == "/" || t[i - 1] == "-" { score += 5 }
                qi += 1
            } else { run = 0 }
        }
        guard qi == q.count else { return nil }
        if text.hasPrefix(query) { score += 20 }
        return score - t.count / 8
    }

    static func filter(_ items: [PaletteItem], query: String, limit: Int = 30) -> [PaletteItem] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            // Quiet start: actions first, then a few agents.
            return Array((items.filter { $0.group == .actions } + items.filter { $0.group == .agents }.prefix(5)).prefix(limit))
        }
        var scored: [(PaletteItem, Int)] = []
        for item in items { if let s = score(q, in: item.haystack) { scored.append((item, s)) } }
        let sorted = scored.sorted { a, b in
            a.0.group.rawValue != b.0.group.rawValue ? a.0.group.rawValue < b.0.group.rawValue : a.1 > b.1
        }
        return sorted.prefix(limit).map(\.0)
    }
}

extension AppModel {
    /// The session the user is looking at, mirroring ProjectView's pick.
    var paletteCurrentSession: Session? {
        guard case .project(let pid) = selection else { return nil }
        let sessions = store.sessions(in: pid)
        if let id = selectedSession[pid], let s = sessions.first(where: { $0.id == id }) { return s }
        let live = sessions.filter { $0.state != .exited }
        return live.first { $0.state == .needsInput } ?? live.last ?? sessions.last
    }

    var currentProjectID: ProjectID? {
        if case .project(let id) = selection { return id }
        return nil
    }

    func openSettings() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }

    func buildPaletteIndex() -> [PaletteItem] {
        var items: [PaletteItem] = []
        let current = paletteCurrentSession
        let pid = currentProjectID
        let pname = pid.flatMap { store.project($0)?.name }

        for s in store.sessions where s.state != .exited {
            let p = store.project(s.projectID)
            items.append(PaletteItem(id: "agent-\(s.id)", group: .agents, title: s.title,
                                     detail: "\(p?.name ?? "") · \(s.state.label)", dot: s.state.color, hint: nil,
                                     haystack: "\(s.title) \(p?.name ?? "") \(s.state.label)".lowercased(),
                                     run: { m in m.openProject(s.projectID, session: s.id) }))
        }

        func action(_ id: String, _ title: String, hint: String? = nil, _ run: @escaping @MainActor (AppModel) -> Void) {
            items.append(PaletteItem(id: "act-\(id)", group: .actions, title: title, detail: "", dot: nil, hint: hint,
                                     haystack: title.lowercased(), run: run))
        }
        if let pid {
            action("new", "New agent in \(pname ?? "project")", hint: "\u{2318}N") { $0.openLauncher() }
            action("coord", "New coordinator in \(pname ?? "project")") { $0.openLauncher(coordinator: true) }
            for tool in HeaderTool.allCases where tool != .sideBySide {
                guard tool != .store || (store.project(pid).map { HeaderTool.showsStore($0.kind) } ?? false) else { continue }
                action("tool-\(tool.rawValue)", "Open \(tool.title)", hint: tool.shortcutText) { m in
                    m.selection = .project(pid)
                    if !m.isOn(tool, in: pid) { m.toggle(tool, in: pid) }
                }
            }
            action("open-Context", "Open context") { m in
                m.selection = .project(pid)
                withAnimation(.smooth(duration: 0.25)) { m.panels[pid] = .context }
            }
            if isAvailable(.sideBySide, in: pid) {
                action("tool-sideBySide", isSideBySide(in: pid) ? "Show one agent" : "Show agents side by side",
                       hint: HeaderTool.sideBySide.shortcutText) { $0.toggleSideBySide(in: pid) }
            }
        } else {
            action("new", "New agent", hint: "\u{2318}N") { $0.openLauncher() }
            action("coord", "New coordinator") { $0.openLauncher(coordinator: true) }
        }
        action("oneoff", "New one-off agent (no project)", hint: "\u{21E7}\u{2318}N") { $0.openLauncher(project: Project.generalID) }
        if let current {
            // The agent's view items, the same ones its "..." menu shows.
            let menu = AgentMenuItem.items(AgentMenuItem.Facts(session: current, model: self))
            if menu.contains(.find) { action("find", "Find in \(current.title)", hint: "\u{2318}F") { $0.showReaderFind() } }
            if menu.contains(.openInTerminal) { action("open-terminal", "Open in Terminal") { $0.openInTerminal(current) } }
            if menu.contains(.backToChat) { action("back-to-chat", "Back to chat") { $0.backToChat(current) } }
            action("compact", "Compact \(current.title)") { $0.send(.sessionAction(sessionID: current.id, action: .compact)) }
            action("side", "Side question to \(current.title)", hint: "\u{2318};") { $0.sideChatSession = current.id }
        }
        action("settings", "Settings", hint: "\u{2318},") { $0.openSettings() }

        for p in visibleProjects {
            items.append(PaletteItem(id: "proj-\(p.id)", group: .projects, title: p.name, detail: p.kind.label, dot: nil, hint: nil,
                                     haystack: p.name.lowercased(), run: { m in m.select(.project(p.id)) }))
        }
        for t in store.tasks where t.status != .done {
            let pn = store.project(t.projectID)?.name ?? ""
            items.append(PaletteItem(id: "task-\(t.id)", group: .tasks, title: "#\(t.number) \(t.title)", detail: pn, dot: nil, hint: nil,
                                     haystack: "#\(t.number) \(t.title) \(pn)".lowercased(),
                                     run: { m in
                                         m.selection = .project(t.projectID)
                                         m.pages[t.projectID] = nil
                                         m.boardSearchTask = t
                                         withAnimation(.smooth(duration: 0.25)) { m.panels[t.projectID] = .board }
                                     }))
        }
        return items
    }
}

/// Cmd+K: centered in the top third, over a dimmed window.
struct CommandPalette: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var index: [PaletteItem] = []
    @State private var selected = 0
    @FocusState private var focused: Bool

    var body: some View {
        let results = PaletteSearch.filter(index, query: query)
        ZStack(alignment: .top) {
            QI.bg.opacity(0.5).ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }
            VStack(spacing: 4) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(JC.ui(JC.Size.heading)).foregroundStyle(JC.secondaryStrong)
                    TextField("Search agents, projects, actions, tasks", text: $query)
                        .textFieldStyle(.plain).font(JC.ui(JC.Size.sheetTitle))
                        .focused($focused)
                        .onSubmit { run(results) }
                    Text("esc").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: JC.Radius.chip).fill(JC.Fill.control))
                }
                .padding(.horizontal, 12).frame(height: 46)
                if results.isEmpty {
                    Text("Nothing matches.").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { i, item in
                                    if i == 0 || results[i - 1].group != item.group {
                                        SectionLabel(item.group.title).padding(.horizontal, 12).padding(.top, i == 0 ? 4 : 10)
                                            .padding(.bottom, 2).frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    row(item, on: i == selected).id(item.id)
                                        .onHover { if $0 { selected = i } }
                                        .onTapGesture { selected = i; run(results) }
                                }
                            }
                        }
                        .scrollIndicators(.never)
                        .frame(maxHeight: 420)
                        .onChange(of: selected) { _, new in
                            if results.indices.contains(new) { proxy.scrollTo(results[new].id) }
                        }
                    }
                }
            }
            .padding(10)
            .frame(width: 640)
            .glassSurface(.overlay, cornerRadius: JC.Radius.composer)
            .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusSheet, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
            .padding(.top, 92)
            .onKeyPress(.downArrow) { move(1, count: results.count); return .handled }
            .onKeyPress(.upArrow) { move(-1, count: results.count); return .handled }
            .onKeyPress(.escape) { close(); return .handled }
        }
        .onAppear {
            index = model.buildPaletteIndex(); selected = 0; focused = true
            if !model.paletteInitialQuery.isEmpty { query = model.paletteInitialQuery; model.paletteInitialQuery = "" }
        }
        .onChange(of: query) { _, _ in selected = 0 }
        // Rebuild when sessions or projects arrive while the palette is open (first launch, new agents).
        .onChange(of: model.store.sessions.count) { _, _ in index = model.buildPaletteIndex() }
        .onChange(of: model.store.projects.count) { _, _ in index = model.buildPaletteIndex() }
        .onExitCommand { close() }
        .accessibilityAddTraits(.isModal)
    }

    private func row(_ item: PaletteItem, on: Bool) -> some View {
        HStack(spacing: 12) {
            if let dot = item.dot { Dot(color: dot, size: 8) }
            HStack(spacing: 0) {
                Text(item.title).fontWeight(on || item.group == .agents ? .semibold : .regular)
                if !item.detail.isEmpty { Text(" \u{00B7} \(item.detail)").foregroundStyle(JC.secondary) }
            }
            .font(JC.ui(JC.Size.bodyLarge)).lineLimit(1)
            Spacer(minLength: 8)
            if on { Text("\u{21A9}").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).paletteChip() }
            else if let hint = item.hint { Text(hint).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).paletteChip() }
        }
        .padding(.horizontal, 12).frame(height: 40)
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(on ? JC.blue.opacity(0.16) : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ d: Int, count: Int) {
        guard count > 0 else { return }
        selected = (selected + d + count) % count
    }

    private func run(_ results: [PaletteItem]) {
        guard results.indices.contains(selected) else { return }
        let item = results[selected]
        close()
        item.run(model)
    }

    private func close() { withAnimation(.smooth(duration: 0.15)) { model.showPalette = false } }
}

private extension View {
    func paletteChip() -> some View {
        padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: JC.Radius.chip).fill(JC.Fill.control))
    }
}
