import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness
@testable import JoinerIntegration

/// What a Claude (and Codex) agent's command line gets from the role defaults: compaction window,
/// model and effort, and the `scout` subagent for workers. The same on a fresh launch and a resume.
struct LaunchDefaultsLaunchTests {
    private struct Rig {
        let root: URL
        let registry: HarnessRegistry
        let launcher: HarnessSessionLauncher
        let project: Project
    }

    private func rig(_ harnesses: [String] = ["claude"]) throws -> Rig {
        let root = try tempDir("jld")
        let bin = root.appending(path: "bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in harnesses {
            let fake = bin.appending(path: name)
            try "#!/bin/sh\nexit 0\n".write(to: fake, atomically: true, encoding: .utf8)
            chmod(fake.path, 0o755)
        }
        let registry = HarnessRegistry(paths: HarnessPaths(supportRoot: root.appending(path: "support")),
                                       searchDirs: [bin.path], loadUserManifests: false)
        let launcher = HarnessSessionLauncher(registry: registry, daemon: DaemonHandle(),
                                              joinerCLIPath: "/opt/joiner/joiner", userStatusLine: { nil })
        return Rig(root: root, registry: registry, launcher: launcher,
                   project: Project(id: "p1", name: "P", kind: .other, rootPath: root.path))
    }

    private func session(_ role: SessionRole?, harness: HarnessID = "claude", model: String? = nil, effort: String? = nil) -> Session {
        var s = Session(id: "sess-1", projectID: "p1", harnessID: harness, title: "t", cwd: "", role: role)
        s.model = model; s.effort = effort
        return s
    }

    private func args(_ r: Rig, _ s: Session, project: Project? = nil, resume: String? = nil) throws -> [String] {
        try r.launcher.launchSpec(session: s, project: project ?? r.project, account: nil, initialPrompt: "go",
                                  options: LaunchOptions(resumeSessionID: resume)).arguments
    }

    private func value(_ flag: String, _ args: [String]) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    private func instructions(_ args: [String]) -> String { value("--append-system-prompt", args) ?? "" }

    @Test func iOSWorkersAreOfferedXcodesSkills() throws {
        let r = try rig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let developer = r.root.appending(path: "Xcode.app/Contents/Developer")
        let res = r.root.appending(path: "Xcode.app/Contents/PlugIns/IDEIntelligenceChat.framework/Resources")
        try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        try "---\nname: app-resizability\ndescription: iPhone Duo.\n---\nBody\n"
            .write(to: res.appending(path: "app-resizability.idechatprompttemplate"), atomically: true, encoding: .utf8)
        var ios = session(.worker)
        ios.tools = [.iosSimulator]
        let a = r.launcher.xcodeSkillArgs(for: ios, developerDir: developer)
        let dir = r.registry.paths.sessionDir(ios.id).appending(path: "xcode-plugin")
        #expect(a == ["--plugin-dir", dir.path])
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "skills/app-resizability/SKILL.md").path))
        #expect(r.launcher.xcodeSkillArgs(for: session(.worker), developerDir: developer).isEmpty)   // no iOS tools
        var coordinator = session(.coordinator)
        coordinator.tools = [.iosSimulator]
        #expect(r.launcher.xcodeSkillArgs(for: coordinator, developerDir: developer).isEmpty)
        #expect(r.launcher.xcodeSkillArgs(for: ios, developerDir: r.root.appending(path: "Old.app/Contents/Developer")).isEmpty)
        // The full launch keeps the JoinerCode plugin and adds Xcode's.
        let launched = try args(r, ios)
        #expect(launched.filter { $0 == "--plugin-dir" }.count >= 1)
    }

    @Test func aWorkerGetsItsWindowModelEffortAndScout() throws {
        let r = try rig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let a = try args(r, session(.worker, model: "opus", effort: "medium"))
        #expect(value("--model", a) == "opus")
        #expect(value("--effort", a) == "medium")
        #expect(value("--autocompact", a) == "250000")
        let json = try #require(value("--agents", a))
        let agents = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: Any]])
        let scout = try #require(agents["scout"])
        #expect(agents.count == 1 && agents["Explore"] == nil)
        #expect(scout["model"] as? String == "sonnet")
        #expect(scout["effort"] as? String == "low")
        #expect(scout["tools"] as? [String] == ["Glob", "Grep", "Read"])
        #expect(instructions(a).contains("Use the scout agent"))
        // The prompt stays the first argument.
        #expect(a.first == "go")
    }

    @Test func aCoordinatorGetsItsWindowAndNoScout() throws {
        let r = try rig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let a = try args(r, session(.coordinator, model: "opus", effort: "high"))
        #expect(value("--model", a) == "opus")
        #expect(value("--effort", a) == "high")
        #expect(value("--autocompact", a) == "150000")
        #expect(!a.contains("--agents"))
        // No scout agent, so no paragraph on using it. Coordinator text may still mention `scout:` as an
        // agent_spawn argument.
        #expect(!instructions(a).contains("Use the scout agent when"))
        #expect(instructions(a).contains("agent_spawn also takes model and effort"))
    }

    @Test func aResumeGetsTheSameFlagsAndByteIdenticalAgents() throws {
        let r = try rig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let s = session(nil, model: "opus", effort: "medium")
        let first = try args(r, s)
        let again = try args(r, s)
        let resumed = try args(r, s, resume: "conv-1")
        #expect(value("--resume", resumed) == "conv-1")
        for a in [again, resumed] {
            #expect(value("--agents", a) == value("--agents", first))
            #expect(value("--autocompact", a) == "250000")
            #expect(value("--model", a) == "opus" && value("--effort", a) == "medium")
            #expect(instructions(a) == instructions(first))
        }
    }

    @Test func projectAndGlobalSettingsApplyAndHarnessDefaultPassesNothing() throws {
        let r = try rig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        r.registry.setLaunchDefaults("claude", HarnessLaunchDefaults(worker: RoleLaunchDefaults(compactWindow: 400_000), scoutModel: "haiku"))
        #expect(r.registry.infos().first { $0.id == "claude" }?.launchDefaults?.scoutModel == "haiku")
        var a = try args(r, session(.worker))
        #expect(value("--autocompact", a) == "400000")
        #expect(value("--agents", a)?.contains(#""model":"haiku""#) == true)
        // No model or effort on the session (harness default): no flags.
        #expect(!a.contains("--model") && !a.contains("--effort"))

        var p = r.project
        p.launchDefaults = ["claude": HarnessLaunchDefaults(worker: RoleLaunchDefaults(compactWindow: 0), scoutModel: "")]
        a = try args(r, session(.worker), project: p)
        #expect(!a.contains("--autocompact"))
        #expect(!a.contains("--agents"))
        // No scout agent, so no paragraph on using it. Coordinator text may still mention `scout:` as an
        // agent_spawn argument.
        #expect(!instructions(a).contains("Use the scout agent when"))

        // Saved to disk and read back by a fresh registry.
        let again = HarnessRegistry(paths: r.registry.paths, searchDirs: [], loadUserManifests: false)
        #expect(again.launchDefaults("claude")?.worker?.compactWindow == 400_000)
        r.registry.setLaunchDefaults("claude", nil)
        #expect(r.registry.launchDefaults("claude") == nil)
    }

    @Test func codexTakesEffortAsAConfigOverride() throws {
        let r = try rig(["codex"])
        defer { try? FileManager.default.removeItem(at: r.root) }
        let a = try args(r, session(.worker, harness: "codex", model: "gpt-6", effort: "high"))
        #expect(value("-m", a) == "gpt-6")
        #expect(a.contains(#"model_reasoning_effort="high""#))
        #expect(!a.contains("--autocompact") && !a.contains("--agents"))
        let resumed = try args(r, session(.worker, harness: "codex", effort: "high"), resume: "thread-1")
        #expect(Array(resumed.prefix(2)) == ["resume", "thread-1"])
        #expect(resumed.contains(#"model_reasoning_effort="high""#))
    }
}
