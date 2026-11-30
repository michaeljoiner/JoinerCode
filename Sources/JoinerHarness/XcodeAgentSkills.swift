import Foundation

/// The agent skills Xcode ships for its coding assistant. Xcode 27.1 has eight: app-resizability
/// (getting an app ready for the iPhone Duo and resizable windows), swiftui-specialist,
/// swiftui-whats-new-27, app-intents-specialist, app-intents-whats-new-27,
/// building-document-based-swiftui-applications, adopt-c-bounds-safety and
/// audit-xcode-security-settings. Each is a prompt template with Agent Skills frontmatter in
/// IDEIntelligenceChat.framework, plus `<name>-ref-<topic>.md.packaged` files that its body links
/// as `references/<topic>.md`. Templates without frontmatter are Xcode's own prompts and are left
/// out. JoinerCode offers the skills to a Claude session as a second per-session plugin, so the
/// owner's own skills folder is never written.
public enum XcodeAgentSkills {
    /// The plugin's name: skills show up as `xcode:<name>`.
    public static let pluginName = "xcode"

    public struct Skill: Sendable, Equatable {
        public var name: String
        public var markdown: String
        /// File name in `references/` to its text.
        public var references: [String: String]
        public init(name: String, markdown: String, references: [String: String] = [:]) {
            self.name = name; self.markdown = markdown; self.references = references
        }
    }

    /// The selected Xcode's Developer folder: `DEVELOPER_DIR`, else the link `xcode-select -s` sets.
    public static func developerDir(environment: [String: String] = ProcessInfo.processInfo.environment,
                                    selectLink: String = "/var/db/xcode_select_link") -> URL? {
        if let d = environment["DEVELOPER_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: selectLink) else { return nil }
        return URL(fileURLWithPath: target)
    }

    /// Where the templates live, from a Developer folder (`Xcode.app/Contents/Developer`).
    static func resourcesDir(developerDir: URL) -> URL {
        developerDir.deletingLastPathComponent()
            .appending(path: "PlugIns/IDEIntelligenceChat.framework/Resources")
    }

    static let templateSuffix = ".idechatprompttemplate"
    static let referenceSuffix = ".md.packaged"

    /// The skills in an Xcode, sorted by name; none when the folder is missing (an older Xcode).
    public static func load(developerDir: URL) -> [Skill] {
        let dir = resourcesDir(developerDir: developerDir)
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var skills: [Skill] = []
        for file in files where file.hasSuffix(templateSuffix) {
            guard let text = try? String(contentsOf: dir.appending(path: file), encoding: .utf8),
                  let name = frontmatterName(text), SessionIntegration.isPlainName(name) else { continue }
            let prefix = name + "-ref-"
            var refs: [String: String] = [:]
            for ref in files where ref.hasPrefix(prefix) && ref.hasSuffix(referenceSuffix) {
                let topic = String(ref.dropFirst(prefix.count).dropLast(referenceSuffix.count)) + ".md"
                guard SessionIntegration.isPlainName(topic),
                      let body = try? String(contentsOf: dir.appending(path: ref), encoding: .utf8) else { continue }
                refs[topic] = body
            }
            skills.append(Skill(name: name, markdown: text, references: refs))
        }
        return skills.sorted { $0.name < $1.name }
    }

    /// `name:` from YAML frontmatter at the top of a template, or nil when it has none.
    static func frontmatterName(_ text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        for line in lines.dropFirst() {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l == "---" { return nil }
            if l.hasPrefix("name:") {
                let v = l.dropFirst("name:".count).trimmingCharacters(in: .whitespaces)
                return v.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).nilIfEmpty
            }
        }
        return nil
    }

    /// A Claude Code plugin folder for `--plugin-dir`: `.claude-plugin/plugin.json` and
    /// `skills/<name>/SKILL.md` with `references/`. A relaunch replaces the folder.
    public static func writePlugin(_ skills: [Skill], at dir: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        let manifest: [String: Any] = [
            "name": pluginName, "version": "1.0.0",
            "description": "Agent skills from the selected Xcode, offered by JoinerCode.",
        ]
        do {
            let meta = dir.appending(path: ".claude-plugin")
            try fm.createDirectory(at: meta, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: meta.appending(path: "plugin.json"), options: .atomic)
            for s in skills where SessionIntegration.isPlainName(s.name) {
                let skillDir = dir.appending(path: "skills").appending(path: s.name)
                try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)
                try Data(s.markdown.utf8).write(to: skillDir.appending(path: "SKILL.md"), options: .atomic)
                guard !s.references.isEmpty else { continue }
                let refDir = skillDir.appending(path: "references")
                try fm.createDirectory(at: refDir, withIntermediateDirectories: true)
                for (file, body) in s.references where SessionIntegration.isPlainName(file) {
                    try Data(body.utf8).write(to: refDir.appending(path: file), options: .atomic)
                }
            }
        } catch {
            throw HarnessError.io("Cannot write the Xcode skills plugin at \(dir.path): \(error.localizedDescription)")
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
