import SwiftUI
import JoinerProtocol
import JoinerTerminal

/// A project's main area: the header, then the agent on screen (`AgentColumn`, or side by side
/// terminals) with the optional side panel, or one of the project's pages.
struct ProjectView: View {
    @Environment(AppModel.self) private var model
    let project: Project

    /// This project's agents, rebuilt once per change to them (`AppModel+Rows`).
    private var agents: ProjectAgents { model.agents(in: project.id) }
    private var current: Session? { model.currentSession(in: project.id) }
    private var panel: SidePanel? { model.panels[project.id] }
    private var page: ProjectPage { model.pages[project.id] ?? .agents }
    @AppStorage("showChangesView") private var changesEnabled = true
    /// Side-by-side sessions that still exist and run.
    private var splitIDs: [SessionID] {
        let rows = agents
        return (model.splits[project.id] ?? []).filter { id in rows.all.contains { $0.id == id && $0.state != .exited } }
    }
    /// The picked view, or the terminal when the session no longer offers it.
    private func pane(_ s: Session) -> SessionPane {
        let p = model.pane(for: s)
        return SessionStrip.panes(s, changes: changesEnabled).contains(p) ? p : .terminal
    }
    /// Width of the terminal-plus-panel row, so a panel can't be dragged over the terminal.
    @State private var rowWidth: CGFloat = 0
    /// The window's width (the row ends at its right edge), for the panel's 60% cap.
    @State private var windowWidth: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            ProjectHeader(project: project, current: current)
            if page == .agents && panel == .board {
                BoardPanel(project: project).id(project.id)
            } else if page == .agents && panel == .devices && model.expandedDevices {
                DevicesPanel(project: project).id(project.id)
            } else if page == .agents {
                HStack(spacing: 0) {
                    mainColumn
                    if let panel {
                        SidePanelColumn(project: project, panel: panel, current: current, rowWidth: rowWidth, windowWidth: windowWidth)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                // Takes the width offered, never its content's: a too-wide child can't push the window.
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .onGeometryChange(for: RowGeometry.self) { g in
                    RowGeometry(width: g.size.width, windowWidth: g.frame(in: .global).maxX)
                } action: { r in
                    rowWidth = r.width
                    windowWidth = r.windowWidth
                }
            } else {
                pageView.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // A newly shown agent gets the keyboard: the composer for a chat session, the terminal otherwise.
        .onChange(of: current?.id, initial: true) { _, new in
            if new != nil && panel != .board && !(panel == .devices && model.expandedDevices) { model.focusAgentInput() }
        }
    }

    @ViewBuilder
    private var mainColumn: some View {
        let split = splitIDs
        if split.count >= 2 {
            SplitTerminals(project: project, ids: split, focused: current?.id)
        } else if let s = current {
            AgentColumn(project: project, session: s, panel: panel, pane: pane(s))
        } else {
            // A quiet action, not a second button: the header's "+ Agent" stays the main one.
            EmptyStateView(text: "No agents in \(project.name) yet", actionTitle: "New agent") { model.openLauncher() }
                .help("New agent (⌘N)")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var pageView: some View {
        switch page {
        case .instructions: InstructionsView(project: project)
        case .history: TranscriptBrowserView(project: project)
        default: StoreView(project: project)
        }
    }
}

/// The side panel beside the agent's terminal: a card on the column's color, with its resize
/// handle filling the gap between the two. It owns the dragged widths, so a drag lays out the row
/// without re-running the project's view (or anything in the terminal's column).
private struct SidePanelColumn: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let panel: SidePanel
    let current: Session?
    let rowWidth: CGFloat
    let windowWidth: CGFloat
    /// Side panel widths the user dragged to, per panel kind; the rest use their defaults.
    @State private var panelWidths = PanelWidths.load()

    var body: some View {
        let tab = model.deviceTabs[project.id] ?? .live
        let size = Self.panelWidth(panel, model.bootedDevices.count, tab, !model.wideDevices.isEmpty)
        let range = PaneLayout.sidePanelRange(min: size.min, row: rowWidth, window: windowWidth)
        let width = PaneLayout.sidePanelWidth(stored: panelWidths[panel], ideal: size.ideal, range: range)
        // The handle is the whole gap between the terminal and the card, so its grip sits in the
        // middle of it. Double-click for the default width; saved per panel kind when a drag ends.
        HStack(spacing: 0) {
            PanelResizeHandle(width: width, range: range, thickness: PaneLayout.sidePanelHandle,
                              onReset: { panelWidths[panel] = nil }) { w in
                if panelWidths[panel] != w { panelWidths[panel] = w }
            } onEnd: { panelWidths.save() }
            // Above the card, so nothing the panel draws can sit over the handle and take its drags.
            .zIndex(1)
            content
                // Sized before the card is drawn, so content wider than the panel is clipped by the card
                // instead of pushing it past the window's edge.
                .frame(width: width)
                .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
                .clipShape(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous))
                .padding(EdgeInsets(top: PaneLayout.sidePanelInset.top, leading: 0,
                                    bottom: PaneLayout.sidePanelInset.bottom, trailing: PaneLayout.sidePanelTrailing))
        }
    }

    @ViewBuilder
    private var content: some View {
        switch panel {
        case .devices: DevicesPanel(project: project)
        case .browser:
            if let url = model.linkedPages[project.id] { LinkedPagePane(url: url) { model.linkedPages[project.id] = nil } }
            else { BrowserPanel() }
        case .board: BoardPanel(project: project)
        case .context:
            if let s = current { ContextInspector(session: s) }
            else { Text("No session").frame(maxWidth: .infinity, maxHeight: .infinity) }
        case .images: ImagesPanel(session: current)
        case .showcase: ShowcasePanel(project: project)
        }
    }

    /// A panel's narrowest and default widths. How far it may be dragged past them is
    /// `PaneLayout.sidePanelRange` (60% of the window, keeping the terminal's minimum).
    private static func panelWidth(_ panel: SidePanel, _ devices: Int, _ tab: DevicesTab, _ wide: Bool) -> (min: CGFloat, ideal: CGFloat) {
        switch panel {
        // +24: room for the card inset now that the panel is a rounded card.
        case .devices: (DevicesPanel.minWidth(for: devices, tab: tab, wide: wide) + 24, DevicesPanel.idealWidth(for: devices, tab: tab, wide: wide) + 24)
        case .board: (300, 372)
        case .context: (320, 380)
        // Two thumbnail columns at the default width, one when narrowest.
        case .images: (260, 340)
        case .showcase: (320, 480)
        default: (380, 500)
        }
    }
}

/// The terminal-plus-panel row's width and where it ends (the window's right edge).
private struct RowGeometry: Equatable {
    var width: CGFloat
    var windowWidth: CGFloat
}
