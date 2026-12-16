import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct ConversationResumeTests {
    func registry(_ root: URL = tempDir("root")) -> HarnessRegistry {
        HarnessRegistry(paths: HarnessPaths(supportRoot: root), searchDirs: [fakeBin(["claude", "opencode", "agy", "pi"])])
    }

    @Test func antigravityLogsToTheSessionAndResumesByID() throws {
        let root = tempDir("root")
        let r = registry(root)
        let s = makeSession(harness: "agy")
        let dir = root.appending(path: "sessions/\(s.id)")
        let fresh = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(fresh.arguments == ["--add-dir", root.appending(path: "attachments").path, "--log-file", dir.appending(path: "agy.log").path])
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(r.conversationID(for: s) == nil)

        let log = """
        I1017 19:58:27.190760 1 server.go:1199] Created conversation 3ccc0704-f17f-4f2a-b1a9-36603a737330 (backend=X)
        I1017 19:58:27.191047 1 server.go:3238] GetConversationDetail: found conversation 0000aaaa-0000-0000-0000-000000000000 (active=false)
        I1017 20:01:00.000000 1 conversation_manager.go:973] Streaming conversation 781d0c2e-2872-4139-9768-adb5792b98d2
        """
        try log.write(to: dir.appending(path: "agy.log"), atomically: true, encoding: .utf8)
        // The last conversation it created or opened, never one it only listed.
        #expect(r.conversationID(for: s) == "781d0c2e-2872-4139-9768-adb5792b98d2")

        let resumed = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j",
                                       resumeConversationID: "781d0c2e-2872-4139-9768-adb5792b98d2")
        #expect(Array(resumed.arguments.suffix(2)) == ["--conversation", "781d0c2e-2872-4139-9768-adb5792b98d2"])
    }

    @Test func piUsesOneSessionFilePerTab() throws {
        let root = tempDir("root")
        let r = registry(root)
        let s = makeSession(harness: "pi")
        let file = root.appending(path: "sessions/\(s.id)/pi-session.jsonl")
        let fresh = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: "hi", joinerCLIPath: "/j")
        #expect(fresh.arguments.first == "hi")
        #expect(fresh.arguments.contains(["--session", file.path]))
        #expect(r.conversationID(for: s) == nil)          // nothing saved yet
        try Data(#"{"type":"session"}"#.utf8).write(to: file)
        #expect(r.conversationID(for: s) == file.path)
        let resumed = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j",
                                       resumeConversationID: file.path)
        #expect(resumed.arguments.contains(["--session", file.path]))
        #expect(!resumed.arguments.contains("hi"))
        r.removeSessionFiles(s.id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func claudeResumeAndFork() throws {
        let r = registry()
        let c = try r.launchSpec(session: makeSession(), project: makeProject(), account: nil, initialPrompt: nil,
                                 joinerCLIPath: "/j", resumeConversationID: "abc", fork: true)
        #expect(Array(c.arguments.suffix(3)) == ["--resume", "abc", "--fork-session"])
        // Ids that arrive through hooks or events are not read from disk.
        #expect(r.conversationID(for: makeSession()) == nil)
    }
}

@Suite struct ModelOptionTests {
    func registry() -> HarnessRegistry {
        HarnessRegistry(paths: HarnessPaths(supportRoot: tempDir("root")), searchDirs: [fakeBin(["claude", "opencode2", "agy"])])
    }

    @Test func chosenModelAndEffortBecomeFlags() throws {
        var s = makeSession(harness: "agy")
        s.model = "gemini-3.8-flash-high"; s.effort = "high"
        let spec = try registry().launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(spec.arguments.contains(["--model", "gemini-3.8-flash-high"]))
        // The id already says "high"; agy refuses `--effort` next to it.
        #expect(!spec.arguments.contains("--effort"))
        s.model = "gemini-pro-orchestrator-neon"
        let other = try registry().launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(other.arguments.contains(["--effort", "high"]))
    }

    @Test func badOrUnknownChoicesAreLeftOut() throws {
        var s = makeSession(harness: "agy")
        s.model = "--dangerously-skip"; s.effort = "turbo"
        let spec = try registry().launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(!spec.arguments.contains("--model") && !spec.arguments.contains("--effort"))
        // OpenCode 2 takes no model or effort flags yet, so neither reaches it.
        var o = makeSession(harness: "opencode2")
        o.model = "opencode/claude-opus-5-5"; o.effort = "high"
        let os = try registry().launchSpec(session: o, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(!os.arguments.contains("--model") && !os.arguments.contains("high"))
    }

    @Test func parsesModelListings() {
        let agy = "Fetching available models...\ngemini-3.8-flash-high\tGemini 3.8 Flash (High)\nclaude-sonnet-4-6\tClaude Sonnet 4.6 (Thinking)\n"
        #expect(ModelOptions.parseModelList(agy) == [ModelChoice(id: "gemini-3.8-flash-high", label: "Gemini 3.8 Flash (High)"),
                                                    ModelChoice(id: "claude-sonnet-4-6", label: "Claude Sonnet 4.6 (Thinking)")])
        #expect(ModelOptions.parseModelList("opencode/big-pickle\nopencode/big-pickle\n").map(\.id) == ["opencode/big-pickle"])
        // Codex's `debug models` catalog: listed models only.
        let codex = #"{"models":[{"slug":"gpt-6.3-astra","display_name":"GPT-6.3-Astra","visibility":"list"},"# +
            #"{"slug":"gpt-reserve","display_name":"GPT-Reserve","visibility":"hide"},{"slug":"gpt-6-luna","display_name":"GPT-6-Luna"}]}"#
        #expect(ModelOptions.parseModelList(codex) == [ModelChoice(id: "gpt-6.3-astra", label: "GPT-6.3-Astra"),
                                                      ModelChoice(id: "gpt-6-luna", label: "GPT-6-Luna")])
        #expect(BuiltinManifests.codex.modelOptions?.modelsCommand == ["debug", "models"])
    }

    @Test func infosListModelsAndEffort() {
        let claude = registry().infos().first { $0.id == "claude" }
        #expect(claude?.models?.map(\.id) == ["fable", "opus", "sonnet", "haiku"])
        #expect(claude?.effortLevels == ["low", "medium", "high", "xhigh", "max"])
        #expect(registry().infos().first { $0.id == "opencode" }?.effortLevels == nil)
    }
}

private extension Array where Element == String {
    func contains(_ pair: [String]) -> Bool {
        guard pair.count == 2 else { return false }
        return zip(self, dropFirst()).contains { $0 == pair[0] && $1 == pair[1] }
    }
}
