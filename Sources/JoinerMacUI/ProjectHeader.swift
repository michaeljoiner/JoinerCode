import SwiftUI
import JoinerProtocol

/// One row over the content: on the left the title ("bible › share-sheet ● Working"), on the right the
/// side panels people open all day (Board, Devices, Browser), a More menu for the rest (Instructions,
/// Past Conversations, Store Listing, Side by Side), the agent's chips and "+ Agent". A narrow or
/// zoomed window moves the panels into More before the agent's name gives way. Every tool is also in
/// the View menu with a shortcut (`HeaderTool`). The path and branch are in the title's tooltip.
struct ProjectHeader: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let current: Session?

    /// The least the title keeps before the panels fold into More.
    @MainActor static var titleMin: CGFloat { JC.z(170) }

    var body: some View {
        let page = model.pages[project.id] ?? .agents
        let agents = model.agents(in: project.id)
        let worktrees = ((agents.coordinator.map { [$0] } ?? []) + agents.workers).count { $0.worktree != nil }
        let branch = model.branch(for: project)
        let shown = page == .agents ? current : nil
        HStack(spacing: JC.z(12)) {
            ProjectHeaderTitle(project: project, session: shown, page: page,
                               help: abbreviatedPath(project.rootPath) + (branch.isEmpty ? "" : " · \(branch)")
                                   + (worktrees > 0 ? " · \(worktrees) worktree\(worktrees == 1 ? "" : "s")" : ""))
                // After the tools have picked their layout, the title takes all that's left.
                .frame(minWidth: Self.titleMin, maxWidth: .infinity, alignment: .leading)
                .layoutPriority(0.5)
            ViewThatFits(in: .horizontal) {
                tools(compact: false)
                tools(compact: true)
            }
            .layoutPriority(1)
            if let s = shown { SessionStrip(project: project, session: s, inline: true).fixedSize() }
            NewAgentButton()
        }
        .padding(.leading, JC.z(26)).padding(.trailing, JC.z(20))
        .frame(height: JC.z(44))
    }

    private func tools(compact: Bool) -> some View {
        let canSplit = model.isAvailable(.sideBySide, in: project.id)
        let more = HeaderTool.overflow(compact: compact, showsStore: HeaderTool.showsStore(project.kind), canSplit: canSplit)
        return HStack(spacing: JC.z(2)) {
            ForEach(HeaderTool.shown(compact: compact)) { t in
                let on = model.isOn(t, in: project.id)
                HeaderIconButton(symbol: t.symbol, on: on) { model.toggle(t, in: project.id) }
                    .help("\(t.help) (\(t.shortcutText))")
                    .accessibilityLabel(t.title)
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .overlay(alignment: .topTrailing) {
                        // New pictures since the Images panel was last open.
                        if t == .images, !on, let s = current { ImagesBadge(sessionID: s.id) }
                    }
            }
            HeaderMoreMenu(project: project.id, tools: more)
        }
        .fixedSize()
    }
}

/// "bible › share-sheet ● Working": the project in the secondary color, a chevron, the agent (or the page)
/// in primary, and its state as a dot and a quiet word, all on one baseline. The agent's name is what
/// gives way (it truncates, never the project or the state); double-click it to rename.
struct ProjectHeaderTitle: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let session: Session?
    var page: ProjectPage = .agents
    var help: String = ""
    @State private var draft = ""
    @FocusState private var focused: Bool

    private static func pageTitle(_ p: ProjectPage) -> String? {
        switch p {
        case .agents: nil
        case .instructions: HeaderTool.instructions.title
        case .history: HeaderTool.history.title
        case .store: HeaderTool.store.title
        }
    }

    var body: some View {
        let font = JC.ui(JC.Size.large, weight: .medium)
        let second = session != nil || Self.pageTitle(page) != nil
        HStack(alignment: .firstTextBaseline, spacing: JC.z(7)) {
            Text(project.name).font(font)
                .foregroundStyle(second ? JC.secondary : Color.primary)
                .lineLimit(1).fixedSize()
                .help(help)
            if second {
                Image(systemName: "chevron.right").font(JC.ui(JC.Size.micro, weight: .semibold))
                    .foregroundStyle(JC.secondary.opacity(0.7))
                    .accessibilityHidden(true)
            }
            if let s = session {
                agent(s)
            } else if let title = Self.pageTitle(page) {
                Text(title).font(JC.ui(JC.Size.large, weight: .semibold)).lineLimit(1).truncationMode(.tail)
            }
        }
    }

    @ViewBuilder
    private func agent(_ s: Session) -> some View {
        Group {
            if model.renamingSession == s.id {
                TextField("Name", text: $draft)
                    .textFieldStyle(.plain).font(JC.ui(JC.Size.large, weight: .semibold)).frame(width: JC.z(200))
                    .focused($focused)
                    .onSubmit { commit(s) }
                    .onExitCommand { model.renamingSession = nil }
                    .onChange(of: focused) { _, f in if !f { commit(s) } }
                    .onAppear { draft = model.displayTitle(s); focused = true }
            } else {
                Text(s.isCoordinator ? "Coordinator" : model.displayTitle(s)).font(JC.ui(JC.Size.large, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1).truncationMode(.tail)
                    .onTapGesture(count: 2) { model.renamingSession = s.id }
            }
        }
        .contextMenu { AgentMenu(session: s, project: project) }
        // The full name first: a narrow or zoomed header truncates it.
        .help(model.displayTitle(s) + "\n" + model.accountText(for: s) + (s.titleSource == .auto && !s.isCoordinator ? ". Named automatically" : "")
              + ". Double-click the name to rename.")
        HeaderStateLabel(session: s).fixedSize().layoutPriority(1)
        let subs = model.store.live(s.id).subagents
        if !subs.isEmpty { SubagentBadge(session: s, list: subs).fixedSize().layoutPriority(1) }
    }

    private func commit(_ s: Session) {
        guard model.renamingSession == s.id else { return }
        model.renamingSession = nil
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t != model.displayTitle(s) else { return }
        model.send(.renameSession(id: s.id, title: t))
    }
}

/// The agent's state after its name: a small dot in the state's color and a quiet word ("Done"),
/// amber or red only when it needs you or failed. One Text, so the dot sits on the name's baseline.
struct HeaderStateLabel: View {
    let session: Session

    static func text(_ s: Session) -> String {
        let label = s.stateLabelWithLimit
        return label.prefix(1).uppercased() + label.dropFirst()
    }

    static func tint(_ state: SessionState) -> Color {
        switch state {
        case .needsInput: JC.amberText
        case .error: JC.redText
        case .rateLimited: JC.orange
        default: JC.secondary
        }
    }

    var body: some View {
        let s = session
        let dot = Text(Image(systemName: "circle.fill")).font(JC.ui(JC.Size.glyphSmall * 0.75)).foregroundStyle(s.state.color)
            .baselineOffset(JC.z(2))
        let word = Text(Self.text(s)).font(JC.ui(JC.Size.small)).foregroundStyle(Self.tint(s.state))
        Text("\(dot)  \(word)")
            .lineLimit(1)
            .accessibilityLabel(Self.text(s))
    }
}

/// The header's More menu: the occasional tools, with a check on the open one. Lit while one of them
/// is open, so a page opened from here shows where it came from.
private struct HeaderMoreMenu: View {
    @Environment(AppModel.self) private var model
    let project: ProjectID
    let tools: [HeaderTool]
    @State private var hover = false

    var body: some View {
        let on = tools.contains { model.isOn($0, in: project) }
        Menu {
            ForEach(tools) { t in HeaderToolMenuItem(tool: t, project: project) }
        } label: {
            HeaderIconLabel(symbol: "ellipsis.circle", on: on, hover: hover)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .onHover { hover = $0 }
        .help("More: " + tools.map(\.title).joined(separator: ", "))
        .accessibilityLabel("More")
    }
}

/// A bare header icon: dim at rest, brighter on hover, white while its panel or page is open.
private struct HeaderIconButton: View {
    let symbol: String
    let on: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) { HeaderIconLabel(symbol: symbol, on: on, hover: hover) }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
    }
}

private struct HeaderIconLabel: View {
    let symbol: String
    let on: Bool
    let hover: Bool

    var body: some View {
        Image(systemName: symbol).font(JC.ui(JC.Size.large, weight: .regular))
            .foregroundStyle(on ? Color.primary : Color.primary.opacity(hover ? 0.85 : 0.55))
            .frame(width: JC.z(30), height: JC.z(28))
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(on ? JC.Fill.selected : Color.clear))
            .contentShape(Rectangle())
    }
}

/// "+ Agent": the header's one primary button, white like every primary action.
struct NewAgentButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Button { model.openLauncher() } label: {
            HStack(spacing: JC.z(7)) {
                Image(systemName: "plus").font(JC.ui(JC.Size.caption, weight: .bold))
                Text("Agent").font(JC.ui(JC.Size.bodySmall, weight: .semibold))
            }
            .foregroundStyle(JC.primaryInk)
            .padding(.horizontal, JC.z(14)).frame(height: JC.z(28))
            .background(Capsule().fill(JC.primaryFill))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()   // zoomed in on a narrow window, the agent's name gives way, not this
        .help("New agent (⌘N)")
    }
}
