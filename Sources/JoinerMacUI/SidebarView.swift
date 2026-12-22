import SwiftUI
import AppKit
import JoinerProtocol

/// Status shown at the trailing edge of a sidebar row.
enum ProjectBadge: Equatable {
    case needsYou(Int), working, allDone, idle
}

extension AppModel {
    /// From the project's row model, so the sidebar doesn't filter every session per body. Idle notes
    /// don't count as needing you, as in the menu bar and the dock.
    func badge(for project: Project) -> ProjectBadge {
        let rows = agents(in: project.id)
        let sessions = rows.all
        if rows.needYou > 0 { return .needsYou(rows.needYou) }
        if sessions.contains(where: { $0.state == .working || $0.state == .starting || $0.state == .waitingForResources }) { return .working }
        if !sessions.isEmpty, sessions.allSatisfy({ $0.state == .done }) { return .allDone }
        // Errors count through their attention item (which can be dismissed); a usage limit is not a
        // demand and shows on the agent's row only.
        return .idle
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    /// The window's width, so the sidebar never takes the main pane's minimum (`PaneLayout`).
    var windowWidth: CGFloat = 0
    /// The width at text zoom 1; the sidebar is this times `UIScale.factor`, so zoomed labels still fit.
    @AppStorage(SidebarPrefs.widthKey) private var width = Double(PaneLayout.sidebarDefault)
    /// Slim: the icon rail, entered by dragging the edge narrower than the full minimum.
    @AppStorage(SidebarPrefs.slimKey) private var slim = false
    @State private var dragStart: Double?
    /// Where the edge is while dragged; saved to `width` and `slim` (and UserDefaults) once, when it ends.
    @State private var dragDrop: PaneLayout.SidebarDrop?
    @State private var handleHover = false
    // Drag to reorder projects: the lifted row, its offset under the pointer, and how far it has
    // moved in the order so far (each swap shifts its layout slot by the neighbor's height).
    @State private var dragging: ProjectID?
    @State private var dragY: CGFloat = 0
    @State private var dragShift: CGFloat = 0
    @State private var rowHeights: [ProjectID: CGFloat] = [:]
    private var scale: CGFloat { UIScale.shared.factor }
    private var showsRail: Bool {
        if let dragDrop { return dragDrop == .rail }
        return slim
    }
    private var shownWidth: CGFloat {
        switch dragDrop {
        case .rail: PaneLayout.railWidth * scale
        case .full(let w): w
        case nil: slim ? PaneLayout.railWidth * scale
            : PaneLayout.sidebarWidth(stored: CGFloat(width), window: windowWidth, scale: scale)
        }
    }

    var body: some View {
        let width = shownWidth
        // The rail and the full sidebar cross-fade while the width springs between them. Each keeps
        // its own width through the change (the full one never narrower than its minimum), clipped by
        // the frame, so nothing inside reflows or pops.
        ZStack(alignment: .leading) {
            if showsRail {
                SidebarRailHost().transition(.opacity)
            } else {
                full.frame(width: max(width, PaneLayout.sidebarRange.lowerBound * scale)).transition(.opacity)
            }
        }
        .frame(width: width, alignment: .leading)
        .clipped()
        // No fill of its own: the window's black (`WindowGlassBackground`) is under the sidebar and
        // the main pane alike, so both are one shade at every Glass setting.
        .overlay(alignment: .trailing) { Rectangle().fill(QI.separator).frame(width: QI.Metric.hairline) }
        .overlay(alignment: .trailing) { resizeHandle }
        .zIndex(1)   // the handle straddles the edge; keep it above the main pane (and its terminal view)
    }

    /// Room for the traffic lights (they end 69 points in) after the sidebar's own left padding, and a
    /// small gap. Fixed, since the system draws them at one size whatever the zoom.
    private static let trafficLights: CGFloat = 62

    private var full: some View {
        VStack(alignment: .leading, spacing: JC.z(4)) {
            // Traffic lights on the left; the sidebar toggle at the trailing edge, level with them.
            HStack(spacing: 0) {
                Color.clear.frame(width: Self.trafficLights, height: 1)
                Spacer(minLength: 0)
                // The spacer takes only what it leaves.
                ComputerMenu().padding(.top, -6).padding(.trailing, JC.z(4)).layoutPriority(1)
                SidebarToggleButton().padding(.top, -6)
            }
                .frame(height: 38, alignment: .top)   // level with the traffic lights, which don't zoom
            VStack(spacing: Self.rowSpacing) {
                overviewRow
            }
            .padding(.bottom, JC.z(QI.Metric.space3))
            HStack {
                Text("Projects")
                    .font(QI.Typo.section).textCase(.uppercase).tracking(QI.Typo.sectionTracking)
                    .foregroundStyle(QI.textMuted)
                Spacer()
                Button { if let p = model.addProjectFromFolder() { model.select(.project(p.id)) } } label: {
                    Image(systemName: "plus").font(JC.ui(JC.Size.caption, weight: .semibold)).foregroundStyle(QI.textMuted)
                        .frame(width: JC.z(22), height: JC.z(22)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Add project")
                .accessibilityLabel("Add project")
            }
            .padding(.leading, JC.z(8)).padding(.trailing, JC.z(4)).padding(.bottom, JC.z(2))
            ScrollView {
                VStack(spacing: JC.z(2)) {
                    ForEach(model.visibleProjects) { p in
                        let lifted = dragging == p.id
                        ProjectSection(project: p, onDrag: { reorderChanged(p, $0) }, onDragEnd: reorderEnded)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeights[p.id] = $0 }
                            .background {
                                if lifted {
                                    RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel)
                                        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
                                            .strokeBorder(QI.separator, lineWidth: 1))
                                }
                            }
                            .offset(y: lifted ? dragY : 0)
                            .zIndex(lifted ? 1 : 0)
                            // The lifted section tracks the pointer exactly; only its neighbors animate.
                            .transaction { if dragging == p.id { $0.animation = nil } }
                    }
                }
                .padding(.bottom, JC.z(8))
            }
            .scrollIndicators(.never)
            SystemNoticeLine()
            footer
        }
        .padding(EdgeInsets(top: 14, leading: 12, bottom: 14, trailing: 12))
    }

    /// Strip on the trailing edge; drag to resize, double-click to reset. The width follows the
    /// pointer down to the full minimum; dragged past the snap point it springs to the icon rail, and
    /// back out past the same point. It glows softly only while hovered or dragged.
    private var resizeHandle: some View {
        let lit = handleHover || dragStart != nil
        return EdgeDragView(
            hover: { handleHover = $0 },
            began: { dragStart = Double(shownWidth) },
            moved: { dx in
                let start = CGFloat(dragStart ?? Double(shownWidth))
                let drop = PaneLayout.sidebarDrag(start + dx, window: windowWidth, scale: scale)
                guard drop != dragDrop else { return }
                let wasRail = dragDrop.map { $0 == .rail } ?? slim
                // Between the rail and the full sidebar a spring; otherwise a quick one that tracks the
                // pointer and blends into a snap still settling.
                withAnimation((drop == .rail) != wasRail ? Self.snap : Self.track) { dragDrop = drop }
            },
            ended: {
                dragStart = nil
                switch dragDrop {
                case .rail: slim = true
                case .full(let w): slim = false; width = Double(w / scale)
                case nil: break
                }
                dragDrop = nil
            },
            reset: { withAnimation(Self.snap) { slim = false; width = Double(PaneLayout.sidebarDefault) } })
            .frame(width: JC.z(10))
            .background {
                Capsule().fill(QI.text.opacity(lit ? 0.16 : 0)).frame(width: 3).padding(.vertical, JC.z(10))
                    .animation(.easeOut(duration: 0.15), value: lit)
                    .allowsHitTesting(false)
            }
            .offset(x: 5)
            .help("Drag to resize")
    }

    /// Between the rail and the full sidebar.
    static let snap = Animation.spring(duration: 0.34, bounce: 0.12)
    /// Following the pointer.
    static let track = Animation.interactiveSpring(duration: 0.12, extraBounce: 0)

    private func reorderChanged(_ p: Project, _ v: DragGesture.Value) {
                if dragging != p.id {
                    withAnimation(.snappy(duration: 0.15)) { dragging = p.id }
                    dragShift = 0
                }
                var order = model.visibleProjects.map(\.id)
                guard let i = order.firstIndex(of: p.id) else { return }
                let y = v.translation.height + dragShift
                let gap: CGFloat = 2
                if y > 0, i + 1 < order.count, let h = rowHeights[order[i + 1]], y > h / 2 {
                    order.swapAt(i, i + 1); dragShift -= h + gap
                    withAnimation(.snappy(duration: 0.2)) { model.projectOrder = order }
                } else if y < 0, i > 0, let h = rowHeights[order[i - 1]], -y > h / 2 {
                    order.swapAt(i, i - 1); dragShift += h + gap
                    withAnimation(.snappy(duration: 0.2)) { model.projectOrder = order }
                }
                dragY = v.translation.height + dragShift
    }

    private func reorderEnded() {
        withAnimation(.snappy(duration: 0.22)) { dragging = nil; dragY = 0 }
        dragShift = 0
        model.saveProjectOrder()
    }

    static let rowSpacing: CGFloat = 1

    private var overviewRow: some View { InboxRow() }

    /// Settings, Usage and Builds as icons, in one line under a hairline.
    private var footer: some View {
        let running = model.store.remoteJobs.filter { !$0.phase.isFinished }
        return VStack(spacing: 0) {
            Rectangle().fill(QI.separator).frame(height: QI.Metric.hairline)
            HStack(spacing: JC.z(QI.Metric.space3)) {
                SettingsLink {
                    Image(systemName: "gearshape").font(QI.Typo.row)
                        .frame(width: JC.z(22), height: JC.z(22)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Settings (⌘,)").accessibilityLabel("Settings")
                footerIcon("chart.bar", selected: model.selection == .usage) { model.select(.usage) }
                    .help("Usage").accessibilityLabel("Usage")
                footerIcon("hammer", count: running.count, selected: model.selection == .builds) { model.select(.builds) }
                    .help(Self.buildsText(hosts: running.map(\.host))).accessibilityLabel(Self.buildsText(hosts: running.map(\.host)))
                Spacer(minLength: 0)
            }
            .font(QI.Typo.secondary)
            .foregroundStyle(QI.textMuted)
            .padding(EdgeInsets(top: JC.z(8), leading: JC.z(6), bottom: 0, trailing: JC.z(6)))
        }
    }

    /// An icon button in the footer; `count` shows beside it when above zero (running builds).
    private func footerIcon(_ symbol: String, count: Int = 0, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: JC.z(3)) {
                Image(systemName: symbol).font(QI.Typo.row)
                if count > 0 { Text("\(count)").font(QI.Typo.secondary).monospacedDigit() }
            }
            .foregroundStyle(selected ? QI.text : QI.textMuted)
            .frame(minWidth: JC.z(22), minHeight: JC.z(22)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// "Builds", or "Builds · mini 1" while builds run: the host (or how many hosts) and the count.
    static func buildsText(hosts: [String]) -> String {
        guard !hosts.isEmpty else { return "Builds" }
        let distinct = Set(hosts)
        let place = distinct.count == 1 ? (distinct.first ?? "") : "\(distinct.count) Macs"
        return "Builds · \(place) \(hosts.count)"
    }
}

/// The Inbox row, in its own view: counting reads agents' latest messages, so only this row redraws
/// when one changes, not the sidebar.
private struct InboxRow: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        SidebarNavRow(title: "Inbox", symbol: "tray", selected: model.selection == .overview,
                      badge: model.inboxCount) { model.select(.overview) }
    }
}

/// A top row of the sidebar (Inbox): glyph, title and, when something needs you, the count.
struct SidebarNavRow: View {
    let title: String
    let symbol: String
    let selected: Bool
    var badge = 0
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: JC.z(8)) {
                Image(systemName: symbol).font(QI.Typo.row).foregroundStyle(QI.textMuted).frame(width: JC.z(QI.Metric.tile))
                Text(title).font(QI.Typo.row).foregroundStyle(QI.text).lineLimit(1).truncationMode(.tail)
                Spacer()
                if badge > 0 { NeedsYouBadge(count: badge) }
            }
            .padding(.horizontal, JC.z(6)).frame(height: JC.z(QI.Metric.rowHeight))
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
                .fill(selected ? QI.selection : (hover ? QI.hover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The needs-you count: `onAttention` on an `attention` pill.
struct NeedsYouBadge: View {
    let count: Int
    var body: some View {
        Text("\(count)").font(QI.Typo.badge).monospacedDigit().foregroundStyle(QI.onAttention)
            .padding(.horizontal, JC.z(4))
            .frame(minWidth: JC.z(17), minHeight: JC.z(17)).background(Capsule().fill(QI.attention))
            .accessibilityLabel("\(count) need\(count == 1 ? "s" : "") you")
    }
}

extension AppModel {
    /// Opens the Board of the project on screen, or of the most recently active project when none is
    /// (from ⌥⌘B, View > Board, or the "..." menu).
    func openBoard() {
        let id: ProjectID? = if case .project(let p) = selection { p } else { recentProjects.first?.id }
        guard let id else { return }
        if selection != .project(id) { select(.project(id)) }
        pages[id] = nil
        if panels[id] != .board { togglePanel(.board, in: id) }
    }
}
