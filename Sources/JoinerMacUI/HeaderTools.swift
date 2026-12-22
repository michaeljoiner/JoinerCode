import SwiftUI
import JoinerProtocol

/// A project's panels and pages, in one list that the agent "..." menu (View > Panels), the View
/// menu, the command palette and the sidebar's project menu all read, so every tool has a menu item and
/// a shortcut wherever it sits. None of them sits in the header any more (5.3.3); the Board also has
/// its own sidebar row.
enum HeaderTool: String, CaseIterable, Identifiable, Sendable {
    case board, devices, browser, images, showcase, instructions, history, store, sideBySide

    var id: String { rawValue }

    var title: String {
        switch self {
        case .board: "Board"
        case .devices: "Devices"
        case .browser: "Browser"
        case .images: "Images"
        case .showcase: SavedPage.collection
        case .instructions: "Instructions"
        case .history: "Past conversations"
        case .store: "Store listing"
        case .sideBySide: "Side by side"
        }
    }

    var symbol: String {
        switch self {
        case .board: "rectangle.split.3x1"
        case .devices: "iphone"
        case .browser: "globe"
        case .images: "photo.on.rectangle"
        case .showcase: "sparkles.rectangle.stack"
        case .instructions: "doc.text"
        case .history: "clock.arrow.circlepath"
        case .store: "bag"
        case .sideBySide: "rectangle.split.2x1"
        }
    }

    /// The tool's tooltip.
    var help: String {
        switch self {
        case .board: "Board"
        case .devices: "Devices: simulators and emulators"
        case .browser: "Browser"
        case .images: "Images: pictures you attached and screenshots the agent took or opened"
        case .showcase: "\(SavedPage.collection): plans, previews, reports and screenshots your agents saved"
        case .instructions: "Instructions: the project's CLAUDE.md and AGENTS.md"
        case .history: "Past conversations"
        case .store: "Store listing"
        case .sideBySide: "Show agents side by side"
        }
    }

    /// Key and modifiers, shared by every menu that lists the tool.
    var shortcut: (key: Character, modifiers: EventModifiers) {
        switch self {
        case .board: ("b", [.command, .option])
        case .devices: ("d", [.command, .shift])
        case .browser: ("b", [.command, .shift])
        case .images: ("m", [.command, .shift])
        case .showcase: ("p", [.command, .shift])
        case .instructions: ("i", [.command, .shift])
        case .history: ("h", [.command, .shift])
        case .store: ("l", [.command, .shift])
        case .sideBySide: ("\\", [.command, .shift])
        }
    }

    /// "⇧⌘D", for tooltips and the command palette.
    var shortcutText: String {
        let m = shortcut.modifiers
        var t = ""
        if m.contains(.control) { t += "⌃" }
        if m.contains(.option) { t += "⌥" }
        if m.contains(.shift) { t += "⇧" }
        if m.contains(.command) { t += "⌘" }
        return t + String(shortcut.key).uppercased()
    }

    var keyboardShortcut: KeyboardShortcut { KeyboardShortcut(KeyEquivalent(shortcut.key), modifiers: shortcut.modifiers) }

    /// A side panel beside the agent, else a page in place of it, else a layout.
    var panel: SidePanel? {
        switch self {
        case .board: .board
        case .devices: .devices
        case .browser: .browser
        case .images: .images
        case .showcase: .showcase
        default: nil
        }
    }

    var page: ProjectPage? {
        switch self {
        case .instructions: .instructions
        case .history: .history
        case .store: .store
        default: nil
        }
    }

    /// What "..." > View > Panels lists, in order: every tool, Store listing only for app projects,
    /// Side by side only with two or more live agents.
    static func panels(showsStore: Bool, canSplit: Bool) -> [HeaderTool] {
        allCases.filter { t in
            if t == .store { return showsStore }
            if t == .sideBySide { return canSplit }
            return true
        }
    }

    /// Store listing is for projects that ship to a store.
    static func showsStore(_ kind: ProjectKind) -> Bool { [.ios, .android, .iosAndAndroid, .mixed].contains(kind) }
}

extension AppModel {
    /// The live agents of a project, coordinator first.
    func liveAgents(in project: ProjectID) -> [Session] {
        let agents = agents(in: project)
        return (agents.coordinator.map { [$0] } ?? []) + agents.workers
    }

    func isSideBySide(in project: ProjectID) -> Bool { (splits[project]?.count ?? 0) >= 2 }

    /// The tool is open (its panel, its page, or side by side).
    func isOn(_ tool: HeaderTool, in project: ProjectID) -> Bool {
        let page = pages[project] ?? .agents
        if let p = tool.panel { return page == .agents && panels[project] == p }
        if let p = tool.page { return page == p }
        return isSideBySide(in: project)
    }

    /// The tool can act in this project right now.
    func isAvailable(_ tool: HeaderTool, in project: ProjectID) -> Bool {
        switch tool {
        case .store: store.project(project).map { HeaderTool.showsStore($0.kind) } ?? false
        case .sideBySide: isSideBySide(in: project) || liveAgents(in: project).count >= 2
        default: true
        }
    }

    /// Opens or closes the tool in a project: a second use closes it.
    func toggle(_ tool: HeaderTool, in project: ProjectID) {
        if let p = tool.panel {
            pages[project] = nil
            togglePanel(p, in: project)
        } else if let p = tool.page {
            withAnimation(.smooth(duration: 0.2)) { pages[project] = pages[project] == p ? nil : p }
        } else {
            toggleSideBySide(in: project)
        }
    }

    /// On: the current agent plus the other live ones, up to four. Off: back to one.
    func toggleSideBySide(in project: ProjectID) {
        withAnimation(.smooth(duration: 0.25)) {
            if isSideBySide(in: project) { splits[project] = nil; return }
            guard let current = currentSession(in: project) else { return }
            var ids = [current.id]
            for s in liveAgents(in: project) where !ids.contains(s.id) && ids.count < Self.maxSplit { ids.append(s.id) }
            splits[project] = ids.count >= 2 ? ids : nil
        }
    }
}

/// One tool as a menu item, with a check while it's open. Used by the agent menu's Panels submenu,
/// the View menu and the sidebar's project menu.
struct HeaderToolMenuItem: View {
    @Environment(AppModel.self) private var model
    let tool: HeaderTool
    let project: ProjectID?

    var body: some View {
        let on = project.map { model.isOn(tool, in: $0) } ?? false
        Button {
            // With no project on screen, the Board opens the most recently active project's (as the
            // sidebar's Board row does).
            guard let project else { if tool == .board { model.openBoard() }; return }
            if model.selection != .project(project) { model.select(.project(project)) }
            model.toggle(tool, in: project)
        } label: {
            if on { Label(tool.title, systemImage: "checkmark") } else { Text(tool.title) }
        }
        .keyboardShortcut(tool.keyboardShortcut)
        .disabled(project.map { !model.isAvailable(tool, in: $0) } ?? (tool != .board || model.visibleProjects.isEmpty))
    }
}

/// View menu: every header tool for the project on screen, greyed out elsewhere.
struct HeaderToolMenuItems: View {
    let model: AppModel

    var body: some View {
        Group {
            ForEach(HeaderTool.allCases) { t in HeaderToolMenuItem(tool: t, project: model.currentProjectID) }
        }
        .environment(model)
    }
}
