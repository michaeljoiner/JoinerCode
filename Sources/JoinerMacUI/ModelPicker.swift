import SwiftUI
import JoinerProtocol

// Model and effort choices. New agents start with the last choice made for their harness; changing a
// running agent restarts it the next time it's idle, and it picks its conversation back up.

extension AppModel {
    /// Coordinators keep their own last choice, so a worker's pick doesn't become the coordinator's.
    private static func suffix(_ role: SessionRole?) -> String { role == .coordinator ? ".coordinator" : "" }
    private static func modelKey(_ h: HarnessID, _ role: SessionRole?) -> String { "model.\(h)" + suffix(role) }
    private static func effortKey(_ h: HarnessID, _ role: SessionRole?) -> String { "effort.\(h)" + suffix(role) }

    /// Last model and effort chosen for a harness, nil when none was picked (the role defaults apply).
    func preferredModel(for h: HarnessID, role: SessionRole? = nil) -> (model: String?, effort: String?) {
        let d = UserDefaults.standard
        return (d.string(forKey: Self.modelKey(h, role)), d.string(forKey: Self.effortKey(h, role)))
    }

    func rememberModel(_ model: String?, effort: String?, for h: HarnessID, role: SessionRole? = nil) {
        let d = UserDefaults.standard
        d.set(model, forKey: Self.modelKey(h, role))
        d.set(effort, forKey: Self.effortKey(h, role))
    }

    /// Fills in the remembered model and effort when a request doesn't choose. A request with neither
    /// left nil after this gets the project's or global defaults for its role from the daemon.
    func withPreferredModel(_ r: NewSessionRequest) -> NewSessionRequest {
        var r = r
        let p = preferredModel(for: r.harnessID, role: r.role)
        if r.model == nil { r.model = p.model }
        if r.effort == nil { r.effort = p.effort }
        return r
    }

    func setModel(of s: Session, model: String?, effort: String?) {
        rememberModel(model, effort: effort, for: s.harnessID, role: s.role)
        send(.setSessionModel(id: s.id, model: model, effort: effort))
    }

    func harness(_ id: HarnessID) -> HarnessInfo? { store.harnesses.first { $0.id == id } }

    /// What the session's role gets today: the project's defaults, then the global ones, then built-in.
    func roleDefault(for s: Session) -> ResolvedLaunchChoice {
        let project = store.projects.first { $0.id == s.projectID }
        return LaunchDefaultsResolver.resolve(harness: s.harnessID, role: s.role ?? .worker,
                                              project: project?.launchDefaults?[s.harnessID],
                                              global: harness(s.harnessID)?.launchDefaults)
    }

    /// A coordinator still on the model or effort it started with, while its role default has moved on.
    /// Sessions keep their model, so only this offer changes it.
    func defaultModelOffer(for s: Session) -> String? {
        guard s.isCoordinator, s.state != .exited, !(harness(s.harnessID)?.models ?? []).isEmpty else { return nil }
        let d = roleDefault(for: s)
        guard d.model != s.model || d.effort != s.effort else { return nil }
        let name = d.model.map { id in harness(s.harnessID)?.models?.first { $0.id == id }?.label ?? id } ?? "Harness default"
        return [name, d.effort].compactMap { $0 }.joined(separator: " · ")
    }

    /// Switches the session to its role default (restarting it when idle, like any model change) and
    /// forgets the last coordinator pick, so new coordinators follow the defaults too.
    func useRoleDefault(_ s: Session) {
        let d = roleDefault(for: s)
        rememberModel(nil, effort: nil, for: s.harnessID, role: s.role)
        send(.setSessionModel(id: s.id, model: d.model, effort: d.effort))
    }

    /// "Opus · high", or nil when both are defaults.
    func modelSummary(_ s: Session) -> String? {
        let name = s.model.map { id in harness(s.harnessID)?.models?.first { $0.id == id }?.label ?? id }
        let parts = [name, s.effort].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// "Model" and "Effort" submenus for an agent's context menu. Empty for harnesses without them.
struct ModelMenus: View {
    @Environment(AppModel.self) private var model
    let session: Session

    var body: some View {
        let h = model.harness(session.harnessID)
        let restartNote = session.state == .exited ? "" : " (restarts when idle)"
        if let offer = model.defaultModelOffer(for: session) {
            Button("Use default model (\(offer))") { model.useRoleDefault(session) }
        }
        if let models = h?.models, !models.isEmpty {
            Menu("Model" + restartNote) {
                choice("Default", on: session.model == nil) { model.setModel(of: session, model: nil, effort: session.effort) }
                Divider()
                ForEach(models) { m in
                    choice(m.label, on: session.model == m.id) { model.setModel(of: session, model: m.id, effort: session.effort) }
                }
            }
        }
        if let levels = h?.effortLevels, !levels.isEmpty {
            Menu("Effort" + restartNote) {
                choice("Default", on: session.effort == nil) { model.setModel(of: session, model: session.model, effort: nil) }
                Divider()
                ForEach(levels, id: \.self) { e in
                    choice(e.capitalized, on: session.effort == e) { model.setModel(of: session, model: session.model, effort: e) }
                }
            }
        }
    }

    private func choice(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if on { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }
}

/// Two dropdowns (model, effort) for a harness. Hidden when the harness has neither.
struct ModelEffortPickers: View {
    let harness: HarnessInfo?
    @Binding var model: String?
    @Binding var effort: String?

    var body: some View {
        if let models = harness?.models, !models.isEmpty {
            Picker("Model", selection: $model) {
                Text("Default model").tag(String?.none)
                Divider()
                ForEach(models) { m in Text(m.label).tag(Optional(m.id)) }
            }
            .pickerStyle(.menu).fixedSize()
            .help("Which model it runs")
        }
        if let levels = harness?.effortLevels, !levels.isEmpty {
            Picker("Effort", selection: $effort) {
                Text("Default effort").tag(String?.none)
                Divider()
                ForEach(levels, id: \.self) { e in Text(e.capitalized).tag(Optional(e)) }
            }
            .pickerStyle(.menu).fixedSize()
            .help("How hard it thinks")
        }
    }
}

/// Menu items for one harness's launch defaults per role: model, effort and (Claude) compaction window,
/// plus Claude's search helper. Used for the global defaults (Settings > Agents) and a project's
/// (its sidebar menu). An unset value inherits; the first item says what that means.
struct LaunchDefaultsMenuItems: View {
    let harness: HarnessInfo
    let current: HarnessLaunchDefaults?
    /// The level above: the global defaults for a project, nil for the global ones (then built-in applies).
    let parent: HarnessLaunchDefaults?
    /// "Global" or "Built-in", for the inherit item.
    let parentName: String
    let save: (HarnessLaunchDefaults?) -> Void

    private var isClaude: Bool { harness.id == "claude" }

    var body: some View {
        roleMenu("Worker", .worker)
        if isClaude {
            roleMenu("Coordinator", .coordinator)
            let inherited = LaunchDefaultsResolver.resolve(harness: harness.id, role: .worker, project: nil, global: parent).scoutModel
            choices("Search helper", value: current?.scoutModel, inherited: inherited.map(modelLabel) ?? "Off", offLabel: "Off",
                    options: ["sonnet", "haiku"].map { ($0, modelLabel($0)) }) { v in
                var d = current ?? HarnessLaunchDefaults()
                d.scoutModel = v
                save(d.isEmpty ? nil : d)
            }
            startListMenu
        }
        // The small model that writes this harness's agent names. Off leaves the names alone.
        if let builtin = HarnessLaunchDefaults.builtinTitleModel(harness.id) {
            let inherited = LaunchDefaultsResolver.titleModel(harness: harness.id, project: nil, global: parent)
            let listed = isClaude ? ["haiku", "sonnet"] : (harness.models ?? []).map(\.id)
            choices("Naming model", value: current?.titleModel, inherited: inherited.map(modelLabel) ?? "Off", offLabel: "Off",
                    options: ([builtin] + listed.filter { $0 != builtin }).map { ($0, modelLabel($0)) }) { v in
                var d = current ?? HarnessLaunchDefaults()
                d.titleModel = v
                save(d.isEmpty ? nil : d)
            }
        }
    }

    /// Whether agents start with the short lists of skills and connectors (`HarnessLaunchDefaults.listings`).
    private var startListMenu: some View {
        func label(lean: Bool) -> String { lean ? "Short" : "Everything" }
        return Menu("Skills and connectors") {
            item("\(parentName) (\(label(lean: LaunchDefaultsResolver.leanListings(project: nil, global: parent))))",
                 on: current?.listings == nil) { saveListings(nil) }
            Divider()
            item("Short: fewer tokens, claude.ai connectors off", on: current?.listings == HarnessLaunchDefaults.listingsLean) {
                saveListings(HarnessLaunchDefaults.listingsLean)
            }
            item("Everything", on: current?.listings == HarnessLaunchDefaults.listingsFull) { saveListings(HarnessLaunchDefaults.listingsFull) }
        }
    }

    private func saveListings(_ v: String?) {
        var d = current ?? HarnessLaunchDefaults()
        d.listings = v
        save(d.isEmpty ? nil : d)
    }

    @ViewBuilder private func roleMenu(_ title: String, _ role: SessionRole) -> some View {
        let r = current?.role(role)
        let inherited = LaunchDefaultsResolver.resolve(harness: harness.id, role: role, project: nil, global: parent)
        Menu(title) {
            if let models = harness.models, !models.isEmpty {
                choices("Model", value: r?.model, inherited: inherited.model.map(modelLabel) ?? "Harness default",
                        options: models.map { ($0.id, $0.label) }) { v in update(role) { $0.model = v } }
            }
            if let levels = harness.effortLevels, !levels.isEmpty {
                choices("Effort", value: r?.effort, inherited: inherited.effort?.capitalized ?? "Harness default",
                        options: levels.map { ($0, $0.capitalized) }) { v in update(role) { $0.effort = v } }
            }
            if isClaude {
                choices("Compaction", value: r?.compactWindow.map(String.init),
                        inherited: inherited.compactWindow.map(Self.tokens) ?? "Harness default",
                        options: HarnessLaunchDefaults.compactWindowChoices.map { (String($0), Self.tokens($0)) }) { v in
                    update(role) { $0.compactWindow = v.map { Int($0) ?? 0 } }
                }
            }
        }
    }

    /// A submenu: inherit, harness default (stored as ""), then the options. `set(nil)` inherits.
    private func choices(_ title: String, value: String?, inherited: String, offLabel: String = "Harness default",
                         options: [(String, String)], set: @escaping (String?) -> Void) -> some View {
        Menu(title) {
            item("\(parentName) (\(inherited))", on: value == nil) { set(nil) }
            item(offLabel, on: value == "" || value == "0") { set("") }
            Divider()
            ForEach(options, id: \.0) { id, label in item(label, on: value == id) { set(id) } }
        }
    }

    private func item(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if on { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private func update(_ role: SessionRole, _ change: (inout RoleLaunchDefaults) -> Void) {
        var d = current ?? HarnessLaunchDefaults()
        var r = d.role(role) ?? RoleLaunchDefaults()
        change(&r)
        d.setRole(role, r)
        save(d.isEmpty ? nil : d)
    }

    private func modelLabel(_ id: String) -> String {
        harness.models?.first { $0.id == id }?.label ?? id
    }

    static func tokens(_ n: Int) -> String { "\(n / 1000)k tokens" }
}

/// "Agent defaults" for a project: one submenu per installed harness with model or effort choices, and
/// whether the Coordinator may start agents without asking (up to a number of live workers).
struct ProjectLaunchDefaultsMenu: View {
    @Environment(AppModel.self) private var model
    let project: Project

    /// The daemon's per-project cap on live workers.
    static let workerCap = 4

    var body: some View {
        let auto = project.autoApproveAgents == true
        let limit = min(max(project.autoApproveWorkerLimit ?? Self.workerCap, 1), Self.workerCap)
        Menu("Start agents without asking") {
            Button { save { $0.autoApproveAgents = auto ? nil : true } } label: {
                if auto { Label("On", systemImage: "checkmark") } else { Text("On") }
            }
            Button { save { $0.autoApproveAgents = nil } } label: {
                if !auto { Label("Off (ask me first)", systemImage: "checkmark") } else { Text("Off (ask me first)") }
            }
            Divider()
            Section("Up to this many live workers") {
                ForEach(1...Self.workerCap, id: \.self) { n in
                    Button { save { $0.autoApproveWorkerLimit = n == Self.workerCap ? nil : n } } label: {
                        let title = n == Self.workerCap ? "\(n) (all)" : "\(n)"
                        if limit == n { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            }
            .disabled(!auto)
        }
        .help("When on, the coordinator's requests for new agents start at once instead of waiting for you. Ideas, shipping and instruction changes still ask.")
        ProjectVerificationMenu(project: project)
        defaultsMenu
    }

    private func save(_ change: (inout Project) -> Void) {
        var p = project
        change(&p)
        model.send(.upsertProject(p))
    }

    @ViewBuilder private var defaultsMenu: some View {
        let list = model.store.harnesses.filter { $0.installed && (!($0.models ?? []).isEmpty || !($0.effortLevels ?? []).isEmpty) }
        if !list.isEmpty {
            Menu("Agent defaults") {
                ForEach(list) { h in
                    Menu(h.displayName) {
                        LaunchDefaultsMenuItems(harness: h, current: project.launchDefaults?[h.id], parent: h.launchDefaults,
                                                parentName: "Global") { d in
                            var p = project
                            var all = p.launchDefaults ?? [:]
                            all[h.id] = d
                            p.launchDefaults = all.isEmpty ? nil : all
                            model.send(.upsertProject(p))
                        }
                    }
                }
            }
        }
    }
}
