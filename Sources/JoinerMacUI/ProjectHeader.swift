import SwiftUI
import JoinerProtocol

/// One row over the content, 44 high with a hairline under it.
/// Shows the title ("project / agent"), the state chip when there is something to say, the status chip,
/// the view switch, quick panel buttons (Devices, Images, Usage, Board), the agent "..." menu and "+ Agent". The
/// rest of the project's panels and pages are in the "..." menu (View > Panels), the View menu and the
/// palette, with their shortcuts. The path and branch are in the title's tooltip.
struct ProjectHeader: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let current: Session?

    /// The least the title keeps before the chips give way.
    @MainActor static var titleMin: CGFloat { JC.z(170) }

    var body: some View {
        let page = model.pages[project.id] ?? .agents
        let agents = model.agents(in: project.id)
        let worktrees = ((agents.coordinator.map { [$0] } ?? []) + agents.workers).count { $0.worktree != nil }
        let branch = model.branch(for: project)
        let panel = model.panels[project.id]
        let full = panel == .board || (panel == .devices && model.expandedDevices)
        let shown = page == .agents && !full ? current : nil
        HStack(spacing: JC.z(12)) {
            ProjectHeaderTitle(project: project, session: shown, page: page,
                               help: abbreviatedPath(project.rootPath) + (branch.isEmpty ? "" : " · \(branch)")
                                   + (worktrees > 0 ? " · \(worktrees) worktree\(worktrees == 1 ? "" : "s")" : ""))
                .frame(minWidth: Self.titleMin, maxWidth: .infinity, alignment: .leading)
                .layoutPriority(0.5)
            if let s = shown {
                // The chips give way before the title does; the switch, panel icons, "..." and "+ Agent" never do.
                ViewThatFits(in: .horizontal) {
                    SessionStrip(project: project, session: s).fixedSize()
                    SessionStrip(project: project, session: s, chip: false).fixedSize()
                }
                .layoutPriority(1)
            }
            // Devices, Images, Showcase, Usage, Board, "...": one group, the same order whatever is open.
            HStack(spacing: JC.z(2)) {
                HeaderPanelButton(tool: .devices, on: model.isOn(.devices, in: project.id)) {
                    model.toggle(.devices, in: project.id)
                }
                if let s = shown {
                    HeaderPanelButton(tool: .images, on: model.isOn(.images, in: project.id)) {
                        model.toggle(.images, in: project.id)
                    }
                    .overlay(alignment: .topTrailing) {
                        if !model.isOn(.images, in: project.id) { ImagesBadge(sessionID: s.id) }
                    }
                }
                HeaderPanelButton(tool: .showcase, on: model.isOn(.showcase, in: project.id)) {
                    model.toggle(.showcase, in: project.id)
                }
                .overlay(alignment: .topTrailing) { if !model.isOn(.showcase, in: project.id) { ShowcaseDot(project: project.id) } }
                if shown != nil {
                    // Usage: context, cost and the account's 5 hour and weekly windows, what /status and
                    // /usage print, one click away.
                    HeaderPanelButton(symbol: "gauge.with.dots.needle.50percent", title: "Usage",
                                      help: "Usage: context, cost and account limits", on: panel == .context) {
                        model.pages[project.id] = nil
                        model.togglePanel(.context, in: project.id)
                    }
                }
                HeaderPanelButton(tool: .board, on: model.isOn(.board, in: project.id)) {
                    model.toggle(.board, in: project.id)
                }
                // On a page too, where the menu still reaches the project's panels and the agent.
                if let s = shown ?? (page != .agents ? current : nil) { AgentActionsButton(session: s) }
            }
            .fixedSize()
            NewAgentButton()
        }
        .padding(.leading, JC.z(26)).padding(.trailing, JC.z(20))
        .frame(height: JC.z(QI.Metric.headerHeight))
        .overlay(alignment: .bottom) { Rectangle().fill(QI.separator).frame(height: QI.Metric.hairline) }
    }
}

/// "tennis / Upload ASC localizations": the project in `textMuted`, the agent (or the page) in
/// `rowStrong`, then the "+N" subagent count while any run. The agent's name is what gives way (it
/// truncates in the middle, never the project); double-click it to rename. The state chip follows.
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
        let second = session != nil || Self.pageTitle(page) != nil
        HStack(alignment: .firstTextBaseline, spacing: JC.z(6)) {
            Text(project.name).font(second ? QI.Typo.row : QI.Typo.rowStrong)
                .foregroundStyle(second ? QI.textMuted : QI.text)
                .lineLimit(1).fixedSize()
                .help(help)
            if second {
                Text("/").font(QI.Typo.row).foregroundStyle(QI.textMuted).accessibilityHidden(true)
            }
            if let s = session {
                agent(s)
            } else if let title = Self.pageTitle(page) {
                Text(title).font(QI.Typo.rowStrong).foregroundStyle(QI.text).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    @ViewBuilder
    private func agent(_ s: Session) -> some View {
        Group {
            if model.renamingSession == s.id {
                TextField("Name", text: $draft)
                    .textFieldStyle(.plain).font(QI.Typo.rowStrong).frame(width: JC.z(200))
                    .focused($focused)
                    .onSubmit { commit(s) }
                    .onExitCommand { model.renamingSession = nil }
                    .onChange(of: focused) { _, f in if !f { commit(s) } }
                    .onAppear { draft = model.displayTitle(s); focused = true }
            } else {
                Text(s.isCoordinator ? "Coordinator" : model.displayTitle(s)).font(QI.Typo.rowStrong)
                    .foregroundStyle(QI.text)
                    .lineLimit(1).truncationMode(.middle)
                    .onTapGesture(count: 2) { if !s.isCoordinator { model.renamingSession = s.id } }
            }
        }
        .contextMenu { AgentActionsMenu(session: s, placement: .header) }
        // The full name first: a narrow or zoomed header truncates it.
        .help(model.displayTitle(s) + "\n" + model.accountText(for: s) + (s.titleSource == .auto && !s.isCoordinator ? ". Named automatically" : "")
              + (s.isCoordinator ? "" : ". Double-click the name to rename."))
        let subs = model.store.live(s.id).subagents
        if subs.contains(where: \.isRunning) { SubagentBadge(session: s, list: subs).fixedSize().layoutPriority(1) }
        let failed = model.statusMark(for: s) == .failed
        if HeaderStateLabel.text(s, failed: failed) != nil {
            HeaderStateLabel(session: s, failed: failed).fixedSize().layoutPriority(1)
        }
    }

    private func commit(_ s: Session) {
        guard model.renamingSession == s.id else { return }
        model.renamingSession = nil
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t != model.displayTitle(s) else { return }
        model.send(.renameSession(id: s.id, title: t))
    }
}

/// The state chip after the agent's name, only when there is something to say: "Needs you", "Failed",
/// "Rate limited" or "Waiting for memory". Working, done and ready show none; the sidebar mark says it.
struct HeaderStateLabel: View {
    let session: Session
    /// The session has an open failure card (an ended chat session that failed).
    var failed = false

    enum Tone: Equatable { case attention, error, muted }

    /// The chip's word, or nil for no chip.
    static func text(_ s: Session, failed: Bool = false) -> String? {
        if failed { return "Failed" }
        switch s.state {
        case .needsInput: return "Needs you"
        case .error: return "Failed"
        case .rateLimited: return "Rate limited"
        case .waitingForResources: return "Waiting for memory"
        default: return nil
        }
    }

    static func tone(_ s: Session, failed: Bool = false) -> Tone {
        if failed || s.state == .error { return .error }
        return s.state == .needsInput ? .attention : .muted
    }

    var body: some View {
        if let word = Self.text(session, failed: failed) {
            let tone = Self.tone(session, failed: failed)
            let (ink, border): (Color, Color) = switch tone {
            case .attention: (QI.attentionText, QI.attention.opacity(0.4))
            case .error: (QI.errorText, QI.error.opacity(0.4))
            case .muted: (QI.textMuted, QI.separator)
            }
            Text(word).font(QI.Typo.chip).foregroundStyle(ink)
                .lineLimit(1)
                .padding(.horizontal, JC.z(8)).frame(height: JC.z(20))
                .overlay(Capsule().strokeBorder(border, lineWidth: 1))
                // The reason ("rate limited until 3 PM") in full.
                .help(session.stateLabelWithLimit.prefix(1).uppercased() + session.stateLabelWithLimit.dropFirst())
                .accessibilityLabel(word)
        }
    }
}

/// A quiet icon button in the project header for a frequently used side panel (Devices, Images).
struct HeaderPanelButton: View {
    let symbol: String
    let title: String
    let help: String
    let on: Bool
    let action: () -> Void
    @State private var hover = false

    init(tool: HeaderTool, on: Bool, action: @escaping () -> Void) {
        self.init(symbol: tool.symbol, title: tool.title, help: "\(tool.help) (\(tool.shortcutText))", on: on, action: action)
    }

    init(symbol: String, title: String, help: String, on: Bool, action: @escaping () -> Void) {
        self.symbol = symbol; self.title = title; self.help = help; self.on = on; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(JC.ui(JC.Size.large))
                .foregroundStyle(on ? QI.accent : (hover ? QI.text : QI.textMuted))
                .frame(width: JC.z(28), height: JC.z(26))
                .background(RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous)
                    .fill(on ? QI.selection : (hover ? QI.hover : Color.clear)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// "+ Agent": the header's one primary button, in the accent.
struct NewAgentButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Button { model.openLauncher() } label: {
            HStack(spacing: JC.z(5)) {
                Image(systemName: "plus").font(JC.ui(QI.Typo.Size.button, weight: .bold))
                Text("Agent").font(QI.Typo.button)
            }
            .foregroundStyle(QI.onAccent)
            .padding(.horizontal, JC.z(12)).frame(height: JC.z(QI.Metric.buttonHeight))
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous).fill(QI.accent))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()   // zoomed in on a narrow window, the agent's name gives way, not this
        .help("New agent (⌘N)")
        .accessibilityLabel("New agent")
    }
}
