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

extension AppModel {
    /// "3 agents · 1 needs you", "2 working", "3 ready"; nil when the project has no live sessions.
    func sidebarSubtitle(for project: Project) -> String? {
        let rows = agents(in: project.id)
        let live = rows.all.filter { $0.state != .exited }
        guard !live.isEmpty else { return nil }
        let needs = max(rows.needYou, live.filter { $0.state == .needsInput }.count)
        func count(_ states: Set<SessionState>) -> Int { live.filter { states.contains($0.state) }.count }
        // The amber badge already shows how many need you; keep the subtitle short.
        if needs > 0 { return "\(live.count) \(live.count == 1 ? "agent" : "agents")" }
        let (n, word): (Int, String) =
            needs > 0 ? (needs, "needs you")
            : count([.error]) > 0 ? (count([.error]), "need a look")
            : count([.working, .starting, .waitingForResources]) > 0 ? (count([.working, .starting, .waitingForResources]), "working")
            : count([.ready]) > 0 ? (count([.ready]), "ready")
            : (live.count, "done")
        return n == live.count && needs == 0 ? "\(n) \(word)"
            : "\(live.count) \(live.count == 1 ? "agent" : "agents") \u{00B7} \(n) \(word)"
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
        // A slightly lighter tone than the main pane, so its edge reads without a divider line.
        .background(JC.Fill.card)
        .overlay(alignment: .trailing) { resizeHandle }
        .zIndex(1)   // the handle straddles the edge; keep it above the main pane (and its terminal view)
    }

    private var full: some View {
        VStack(alignment: .leading, spacing: JC.z(4)) {
            // Traffic lights on the left; the sidebar toggle at the trailing edge, level with them.
            HStack(spacing: JC.z(6)) {
                Spacer()
                ComputerMenu().padding(.top, -6)
                SidebarToggleButton().padding(.top, -6)
            }
                .frame(height: 38, alignment: .top)   // level with the traffic lights, which don't zoom
            overviewRow
            HStack {
                SectionLabel("Projects")
                Spacer()
                Button { if let p = model.addProjectFromFolder() { model.select(.project(p.id)) } } label: {
                    Image(systemName: "folder.badge.plus").font(JC.ui(JC.Size.caption, weight: .semibold)).foregroundStyle(JC.secondary)
                        .frame(width: JC.z(22), height: JC.z(22)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Add project")
            }
            .padding(.leading, JC.z(8)).padding(.trailing, JC.z(4)).padding(.bottom, JC.z(4))
            ScrollView {
                VStack(spacing: JC.z(2)) {
                    ForEach(model.visibleProjects) { p in
                        let lifted = dragging == p.id
                        ProjectSection(project: p, onDrag: { reorderChanged(p, $0) }, onDragEnd: reorderEnded)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeights[p.id] = $0 }
                            .background {
                                if lifted {
                                    RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(Color(white: 0.16))
                                        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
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
                Capsule().fill(Color.white.opacity(lit ? 0.16 : 0)).frame(width: 3).padding(.vertical, JC.z(10))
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

    private var overviewRow: some View {
        let on = model.selection == .overview
        return Button { model.select(.overview) } label: {
            HStack(spacing: JC.z(9)) {
                Image(systemName: "square.grid.2x2").font(JC.ui(JC.Size.body)).frame(width: JC.z(20))
                Text("Overview").font(JC.ui(JC.Size.bodyLarge, weight: .medium)).lineLimit(1).truncationMode(.tail)
                Spacer()
                if model.attentionCount > 0 {
                    Text("\(model.attentionCount)").font(JC.ui(JC.Size.footnote, weight: .bold)).foregroundStyle(JC.amberInk)
                        .frame(minWidth: JC.z(17), minHeight: JC.z(17)).background(Capsule().fill(JC.amber))
                }
            }
            .foregroundStyle(on ? Color.primary : Color.primary.opacity(0.8))
            .padding(.leading, JC.z(6)).padding(.trailing, JC.z(6)).frame(height: JC.z(32))
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(on ? JC.Fill.selected : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.bottom, JC.z(12))
    }

    private var footer: some View {
        HStack(spacing: JC.z(2)) {
            SettingsLink {
                Image(systemName: "gearshape").font(JC.ui(JC.Size.large))
                    .foregroundStyle(JC.secondaryStrong)
                    .frame(width: JC.z(30), height: JC.z(30)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Settings (⌘,)").accessibilityLabel("Settings")
            Button { model.select(.usage) } label: {
                Image(systemName: "chart.bar").font(JC.ui(JC.Size.large))
                    .foregroundStyle(model.selection == .usage ? Color.primary : JC.secondaryStrong)
                    .frame(width: JC.z(30), height: JC.z(30)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Usage").accessibilityLabel("Usage")
            Button { model.select(.builds) } label: {
                Image(systemName: "hammer").font(JC.ui(JC.Size.large))
                    .foregroundStyle(model.selection == .builds ? Color.primary : JC.secondaryStrong)
                    .frame(width: JC.z(30), height: JC.z(30)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Build queue").accessibilityLabel("Build queue")
        }
        .padding(EdgeInsets(top: 8, leading: 2, bottom: 2, trailing: 10))
    }
}
