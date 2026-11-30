import Foundation
import Testing
@testable import JoinerHarness

/// A fake `Xcode.app/Contents/Developer` with Xcode's skill templates beside it.
private func fakeXcode() throws -> (root: URL, developer: URL) {
    let root = tempDir("xcode")
    let developer = root.appending(path: "Xcode.app/Contents/Developer")
    let res = XcodeAgentSkills.resourcesDir(developerDir: developer)
    try FileManager.default.createDirectory(at: developer, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
    func put(_ name: String, _ text: String) throws { try text.write(to: res.appending(path: name), atomically: true, encoding: .utf8) }
    try put("app-resizability.idechatprompttemplate", """
    ---
    name: app-resizability
    description: Use when preparing an app for the foldable iPhone Duo.
    ---
    # App Resizability Skill
    [idiom-task.md](references/idiom-task.md)
    """)
    try put("app-resizability-ref-idiom-task.md.packaged", "# Task: idiom\n")
    try put("swiftui-specialist.idechatprompttemplate", "---\nname: \"swiftui-specialist\"\ndescription: >-\n  SwiftUI.\n---\nBody\n")
    try put("BasicSystemPrompt.idechatprompttemplate", "You are Xcode's assistant.\n")   // no frontmatter: not a skill
    try put("swiftui-specialist-ref-animations.md.packaged", "# Animations\n")
    return (root, developer)
}

@Suite struct XcodeAgentSkillsTests {
    @Test func skillsAreTheTemplatesWithFrontmatterAndTheirReferences() throws {
        let x = try fakeXcode()
        defer { try? FileManager.default.removeItem(at: x.root) }
        let skills = XcodeAgentSkills.load(developerDir: x.developer)
        #expect(skills.map(\.name) == ["app-resizability", "swiftui-specialist"])
        #expect(skills[0].references == ["idiom-task.md": "# Task: idiom\n"])
        #expect(skills[1].references == ["animations.md": "# Animations\n"])
        #expect(skills[0].markdown.contains("iPhone Duo"))
        #expect(XcodeAgentSkills.load(developerDir: x.root.appending(path: "Nope.app/Contents/Developer")).isEmpty)
    }

    @Test func frontmatterNames() {
        #expect(XcodeAgentSkills.frontmatterName("---\nname: a-b\n---\n") == "a-b")
        #expect(XcodeAgentSkills.frontmatterName("---\ndescription: x\n---\nname: late\n") == nil)
        #expect(XcodeAgentSkills.frontmatterName("name: no-fence\n") == nil)
    }

    @Test func thePluginLaysOutSkillsAndReferences() throws {
        let x = try fakeXcode()
        defer { try? FileManager.default.removeItem(at: x.root) }
        let dir = x.root.appending(path: "session/xcode-plugin")
        try FileManager.default.createDirectory(at: dir.appending(path: "skills/stale"), withIntermediateDirectories: true)
        try XcodeAgentSkills.writePlugin(XcodeAgentSkills.load(developerDir: x.developer), at: dir)
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: ".claude-plugin/plugin.json"))) as? [String: Any]
        #expect(manifest?["name"] as? String == "xcode")
        let skill = try String(contentsOf: dir.appending(path: "skills/app-resizability/SKILL.md"), encoding: .utf8)
        #expect(skill.hasPrefix("---\nname: app-resizability"))
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "skills/app-resizability/references/idiom-task.md").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "skills/stale").path))   // a relaunch replaces the folder
    }

    @Test func theSelectedXcodeComesFromDeveloperDirOrTheSelectLink() throws {
        #expect(XcodeAgentSkills.developerDir(environment: ["DEVELOPER_DIR": "/X.app/Contents/Developer"])?.path == "/X.app/Contents/Developer")
        let root = tempDir("xsel")
        defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appending(path: "xcode_select_link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/Y.app/Contents/Developer")
        #expect(XcodeAgentSkills.developerDir(environment: [:], selectLink: link)?.path == "/Y.app/Contents/Developer")
        #expect(XcodeAgentSkills.developerDir(environment: [:], selectLink: root.appending(path: "none").path) == nil)
    }

    /// On a Mac with Xcode 27.1 or later selected, the iPhone Duo skill is there.
    @Test func theInstalledXcodeHasTheDuoSkill() throws {
        guard let dev = XcodeAgentSkills.developerDir(environment: [:]) else { return }
        let skills = XcodeAgentSkills.load(developerDir: dev)
        guard let resizing = skills.first(where: { $0.name == "app-resizability" }) else { return }   // older Xcode
        #expect(resizing.markdown.contains("iPhone Duo") && !resizing.references.isEmpty)
    }
}
