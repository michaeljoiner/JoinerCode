import SwiftUI
import JoinerProtocol

/// Whether the sidebar is hidden and whether it's the slim icon rail, kept across launches. One
/// action toggles hiding for the sidebar's button, the window's button when hidden, and View › ⌃⌘S.
@MainActor
enum SidebarPrefs {
    static let hiddenKey = "sidebarHidden"
    static let slimKey = "sidebarSlim"
    static let widthKey = "sidebarWidth"

    static func toggleHidden() {
        let d = UserDefaults.standard
        d.set(!d.bool(forKey: hiddenKey), forKey: hiddenKey)
    }
}

/// The standard sidebar toggle, quiet like the other header icons.
struct SidebarToggleButton: View {
    @AppStorage(SidebarPrefs.hiddenKey) private var hidden = false

    var body: some View {
        Button { SidebarPrefs.toggleHidden() } label: {
            Image(systemName: "sidebar.left").font(JC.ui(JC.Size.large))
        }
        .buttonStyle(QuietButtonStyle())
        .help(hidden ? "Show sidebar (⌃⌘S)" : "Hide sidebar (⌃⌘S)")
        .accessibilityLabel(hidden ? "Show sidebar" : "Hide sidebar")
    }
}

/// View › Hide Sidebar / Show Sidebar, ⌃⌘S.
struct SidebarMenuItem: View {
    @AppStorage(SidebarPrefs.hiddenKey) private var hidden = false
    var body: some View {
        Button(hidden ? "Show sidebar" : "Hide sidebar") { SidebarPrefs.toggleHidden() }
            .keyboardShortcut("s", modifiers: [.control, .command])
    }
}

/// One project on the rail.
struct RailProject: Identifiable, Equatable {
    let id: ProjectID
    let name: String
    let colorHex: String
    var rootPath: String?
    /// Agents waiting on you there; 0 shows no badge.
    var needsYou = 0
    var selected = false
}

/// The slim sidebar: icons only. Inbox, each project's icon (an amber count when something there
/// needs you), and add project, settings and usage at the bottom. Plain values in, so it renders
/// without an `AppModel`; `menu` is what a project's popover shows (its agents).
struct SidebarRail<Menu: View>: View {
    var overviewSelected = false
    /// Called in the Inbox button's own body, so a changed count redraws that button only.
    var attentionCount: @MainActor () -> Int = { 0 }
    let projects: [RailProject]
    var usageSelected = false
    /// The project whose popover is open.
    @Binding var openMenu: ProjectID?
    var onOverview: () -> Void = {}
    var onProject: (ProjectID) -> Void = { _ in }
    var onAddProject: () -> Void = {}
    var onUsage: () -> Void = {}
    var buildsSelected = false
    var onBuilds: () -> Void = {}
    /// The system notice icon, when there is one (`SystemNoticeLine`).
    var notice: AnyView?
    /// Off only for snapshots: `ImageRenderer` draws a scroll view empty.
    var scrolls = true
    @ViewBuilder var menu: (RailProject) -> Menu

    private var scale: CGFloat { UIScale.shared.factor }

    private var projectIcons: some View {
        VStack(spacing: JC.z(4)) {
            ForEach(projects) { p in
                RailButton(help: p.name, selected: p.selected, badge: p.needsYou) { onProject(p.id) } label: {
                    ProjectTile(name: p.name, colorHex: p.colorHex, size: 22 * scale, radius: 6 * scale, rootPath: p.rootPath)
                }
                .popover(isPresented: Binding(get: { openMenu == p.id }, set: { if !$0, openMenu == p.id { openMenu = nil } }),
                         arrowEdge: .trailing) { menu(p) }
            }
        }
        .padding(.bottom, JC.z(8))
    }

    var body: some View {
        VStack(spacing: JC.z(4)) {
            Color.clear.frame(height: 30) // traffic lights (fixed: the system draws them)
            SidebarToggleButton().padding(.bottom, JC.z(4))
            RailInboxButton(selected: overviewSelected, count: attentionCount, action: onOverview)
            .padding(.bottom, JC.z(8))
            if scrolls {
                ScrollView { projectIcons }.scrollIndicators(.never)
            } else {
                projectIcons.frame(maxHeight: .infinity, alignment: .top)
            }
            notice
            VStack(spacing: JC.z(2)) {
                RailButton(help: "Add project", selected: false, action: onAddProject) {
                    Image(systemName: "folder.badge.plus").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondaryStrong)
                }
                SettingsLink {
                    Image(systemName: "gearshape").font(JC.ui(JC.Size.large)).foregroundStyle(JC.secondaryStrong)
                        .frame(width: 40 * scale, height: 34 * scale).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Settings (⌘,)").accessibilityLabel("Settings")
                RailButton(help: "Usage", selected: usageSelected, action: onUsage) {
                    Image(systemName: "chart.bar").font(JC.ui(JC.Size.large))
                        .foregroundStyle(usageSelected ? Color.primary : JC.secondaryStrong)
                }
                RailButton(help: "Builds", selected: buildsSelected, action: onBuilds) {
                    Image(systemName: "hammer").font(JC.ui(JC.Size.large))
                        .foregroundStyle(buildsSelected ? Color.primary : JC.secondaryStrong)
                }
            }
        }
        .padding(.vertical, JC.z(14))
        .frame(width: PaneLayout.railWidth * scale)
        .frame(maxHeight: .infinity)
    }
}

private struct RailInboxButton: View {
    let selected: Bool
    let count: @MainActor () -> Int
    let action: () -> Void

    var body: some View {
        RailButton(help: "Inbox", selected: selected, badge: count(), action: action) {
            Image(systemName: "tray").font(JC.ui(JC.Size.body))
        }
    }
}

/// A rail icon: hover tint, selected fill, name on hover, and an amber count at its corner.
private struct RailButton<Label: View>: View {
    let help: String
    let selected: Bool
    var badge = 0
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var hover = false

    private var scale: CGFloat { UIScale.shared.factor }

    var body: some View {
        Button(action: action) {
            label
                .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.8))
                .frame(width: 40 * scale, height: 34 * scale)
                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous)
                    .fill(selected ? JC.Fill.selected : (hover ? JC.Fill.hover : Color.clear)))
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text("\(badge)").font(JC.ui(JC.Size.micro, weight: .bold)).foregroundStyle(JC.amberInk)
                            .padding(.horizontal, JC.z(3))
                            .frame(minWidth: 14 * scale, minHeight: 14 * scale).background(Capsule().fill(JC.amber))
                            .offset(x: 3, y: -3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(badge > 0 ? "\(help): \(badge) need\(badge == 1 ? "s" : "") you" : help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The rail fed from the app's state. A project click selects it as the full sidebar does and, when
/// it has agents, opens a popover listing them.
struct SidebarRailHost: View {
    @Environment(AppModel.self) private var model
    @State private var openMenu: ProjectID?

    var body: some View {
        let projects = model.visibleProjects.map { p -> RailProject in
            var needs = 0
            if case .needsYou(let n) = model.badge(for: p) { needs = n }
            return RailProject(id: p.id, name: p.name, colorHex: p.colorHex, rootPath: p.rootPath,
                               needsYou: needs, selected: model.selection == .project(p.id))
        }
        SidebarRail(overviewSelected: model.selection == .overview, attentionCount: { [model] in model.inboxCount },
                    projects: projects, usageSelected: model.selection == .usage, openMenu: $openMenu,
                    onOverview: { model.select(.overview) },
                    onProject: open,
                    onAddProject: { if let p = model.addProjectFromFolder() { model.select(.project(p.id)) } },
                    onUsage: { model.select(.usage) },
                    buildsSelected: model.selection == .builds, onBuilds: { model.select(.builds) },
                    notice: AnyView(SystemNoticeLine(iconOnly: true))) { p in
            if let project = model.store.project(p.id) {
                RailAgentList(project: project) { openMenu = nil }
            }
        }
    }

    private func open(_ id: ProjectID) {
        if model.collapsedProjects.contains(id) { model.setCollapsed(id, false) }
        model.pages[id] = nil
        model.select(.project(id))
        let rows = model.agents(in: id)
        openMenu = rows.coordinator != nil || !rows.workers.isEmpty ? id : nil
    }
}

/// A project's agents in the rail's popover: the same rows as the full sidebar.
private struct RailAgentList: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let dismiss: () -> Void

    var body: some View {
        let rows = model.agents(in: project.id)
        let current = model.currentSession(in: project.id)
        VStack(alignment: .leading, spacing: ProjectSection.rowSpacing) {
            Text(project.name).font(JC.ui(JC.Size.bodyLarge, weight: .semibold)).lineLimit(1)
                .padding(.leading, JC.z(6)).frame(height: JC.z(28))
            ForEach((rows.coordinator.map { [$0] } ?? []) + rows.workers) { s in
                SidebarAgentRow(session: s, project: project, selected: current?.id == s.id)
                    .simultaneousGesture(TapGesture().onEnded { dismiss() })
            }
        }
        .padding(JC.z(10))
        .frame(width: 260 * UIScale.shared.factor)
    }
}
