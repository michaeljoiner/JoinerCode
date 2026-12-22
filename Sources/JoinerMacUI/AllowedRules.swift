import SwiftUI
import JoinerProtocol

/// Settings > Agents > Always allowed: the rules "Always allow" saved for each project on this Mac, with a way
/// to take each one back. Claude Code keeps them in the project's `.claude/settings.local.json`.
struct AllowedRulesCard: View {
    @Environment(AppModel.self) private var model
    @State private var groups: [Group] = []
    @State private var problem: String?
    @State private var open: Set<ProjectID> = []

    struct Group: Identifiable { var project: Project; var rules: [String]; var id: ProjectID { project.id } }

    var body: some View {
        SettingsCard("Always allowed", footer: problem ?? "What agents may do in a project without asking, from \u{201C}Always allow\u{201D} on a request or in the terminal. Agents already running keep a removed rule until they restart.") {
            if groups.isEmpty {
                SettingsRow(title: "Nothing yet", subtitle: "Rules you allow for good are listed here.") { EmptyView() }
            }
            ForEach(groups) { g in
                SettingsRow(title: g.project.name, subtitle: g.rules.count == 1 ? "1 rule" : "\(g.rules.count) rules") {
                    Button(open.contains(g.id) ? "Hide" : "Show") {
                        if open.remove(g.id) == nil { open.insert(g.id) }
                    }.settingsButton()
                }
                if open.contains(g.id) {
                    ForEach(g.rules, id: \.self) { rule in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(rule).font(JC.mono(JC.Size.small)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("Remove") { remove(rule, from: g.project) }.settingsButton()
                                .accessibilityLabel("Remove \(rule)")
                        }
                    }
                }
            }
        }
        .task { reload() }
    }

    private func reload() {
        guard model.remote == nil else { groups = []; problem = "Shown for projects on this Mac only."; return }
        groups = model.visibleProjects.compactMap { p in
            let rules = AllowedRules.load(root: p.rootPath)
            return rules.isEmpty ? nil : Group(project: p, rules: rules)
        }
    }

    private func remove(_ rule: String, from p: Project) {
        do { try AllowedRules.remove(rule, root: p.rootPath); problem = nil } catch {
            problem = "Couldn't change \(p.name)'s settings: \(error.localizedDescription)"
        }
        reload()
    }
}

/// `permissions.allow` in a project's local Claude settings.
enum AllowedRules {
    static func url(root: String) -> URL { URL(fileURLWithPath: root).appending(path: ".claude/settings.local.json") }

    static func load(root: String) -> [String] {
        guard let data = try? Data(contentsOf: url(root: root)),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return (o["permissions"] as? [String: Any])?["allow"] as? [String] ?? []
    }

    /// Takes `rule` out and leaves everything else in the file as it is.
    static func remove(_ rule: String, root: String) throws {
        let file = url(root: root)
        guard var o = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
              var p = o["permissions"] as? [String: Any], let allow = p["allow"] as? [String] else { return }
        p["allow"] = allow.filter { $0 != rule }
        o["permissions"] = p
        let out = try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        // Through a link, so a settings file kept elsewhere stays a link.
        try out.write(to: file.resolvingSymlinksInPath(), options: .atomic)
    }
}
