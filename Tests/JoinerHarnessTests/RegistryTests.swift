import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct RegistryTests {
    func registry(bins: [String] = ["claude", "opencode", "opencode2", "agy", "pi", "zsh"], root: URL = tempDir("root")) -> HarnessRegistry {
        HarnessRegistry(paths: HarnessPaths(supportRoot: root), searchDirs: [fakeBin(bins)])
    }

    @Test func builtinsAndInfos() {
        let r = registry(bins: ["claude"])
        let infos = r.infos()
        #expect(infos.map(\.id) == ["claude", "codex", "opencode2", "agy", "pi", "gemini", "generic"])
        #expect(infos.first { $0.id == "claude" }?.installed == true)
        #expect(infos.first { $0.id == "pi" }?.installed == false)
        #expect(infos.first { $0.id == "opencode" } == nil)   // retired; OpenCode 2 takes its accounts
        #expect(infos.first { $0.id == "opencode2" }?.supportsAccounts == true)
        #expect(infos.first { $0.id == "agy" }?.supportsAccounts == true)
    }

    @Test func launchRefusesAnAccountTheTermsForbid() throws {
        let r = registry()
        let s = makeSession(harness: "opencode")
        let bad = Account(harnessID: "opencode", label: "Max", provider: .anthropic, auth: .subscription)
        #expect(throws: HarnessError.self) {
            try r.launchSpec(session: s, project: makeProject(), account: bad, initialPrompt: nil, joinerCLIPath: "/x/joiner")
        }
        let ok = Account(harnessID: "opencode", label: "Plus", provider: .openai, auth: .subscription)
        _ = try r.launchSpec(session: s, project: makeProject(), account: ok, initialPrompt: nil, joinerCLIPath: "/x/joiner")
    }

    @Test func opencode2ManifestLoads() throws {
        let r = registry()
        let m = try #require(r.manifest("opencode2"))
        #expect(m.executables == ["opencode2"])
        #expect(m.statusStrategy == .heuristic)
        #expect(m.latest == LatestSource(kind: .npm, value: "@opencode-ai/cli"))
        #expect(m.updateMethods.first?.command == ["{exe}", "upgrade"])
        let s = makeSession(harness: "opencode2")
        let withPrompt = try r.launchSpec(session: s, project: makeProject(), account: nil,
                                          initialPrompt: "hi", joinerCLIPath: "/x/joiner")
        #expect(withPrompt.arguments == ["--standalone", "--prompt", "hi"])
        #expect(withPrompt.cwd == "/tmp/proj")
        let without = try r.launchSpec(session: s, project: makeProject(), account: nil,
                                       initialPrompt: nil, joinerCLIPath: "/x/joiner")
        #expect(without.arguments == ["--standalone"])
        #expect(Versioning.extract("opencode2 v0.0.0-beta-19242", regex: m.version.regex) == "0.0.0-beta-19242")
        #expect(HarnessInfo.compareVersions("0.0.0-beta-17823", "0.0.0-beta-19242") == .orderedAscending)
    }

    @Test func opencode2ModelAndEffortGoInTheConfigDocument() throws {
        let r = registry()
        let info = try #require(r.infos().first { $0.id == "opencode2" })
        #expect(info.effortLevels == ["low", "medium", "high", "xhigh", "max"])
        func config(model: String?, effort: String?) throws -> [String: Any] {
            var s = makeSession(harness: "opencode2")
            s.model = model; s.effort = effort
            let spec = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil,
                                        joinerCLIPath: "/x/joiner", mcpServerCommand: ["/x/joiner", "mcp"])
            #expect(spec.arguments == ["--standalone"])
            let json = try #require(spec.environment["OPENCODE_CONFIG_CONTENT"])
            return try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
        #expect(try config(model: "zenmux/anthropic/claude-opus-5.5", effort: "high")["model"] as? String
                == "zenmux/anthropic/claude-opus-5.5#high")
        #expect(try config(model: "opencode-go/kimi-k3.1-pro", effort: nil)["model"] as? String == "opencode-go/kimi-k3.1-pro")
        // An effort alone has nothing to attach to, and an unknown level is dropped.
        #expect(try config(model: nil, effort: "high")["model"] == nil)
        #expect(try config(model: "a/b", effort: "turbo")["model"] as? String == "a/b")
    }

    @Test func userManifestOverridesAndAdds() throws {
        let root = tempDir("root")
        let dir = root.appending(path: "harnesses")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"id":"aider","displayName":"Aider","executables":["aider"],"args":["--message","{initialPrompt}"]}"#
            .write(to: dir.appending(path: "aider.json"), atomically: true, encoding: .utf8)
        try #"{"id":"agy","displayName":"Agy Custom","statusStrategy":"heuristic"}"#
            .write(to: dir.appending(path: "agy.json"), atomically: true, encoding: .utf8)
        try "garbage".write(to: dir.appending(path: "bad.json"), atomically: true, encoding: .utf8)
        let r = registry(root: root)
        #expect(r.manifest("aider")?.displayName == "Aider")
        #expect(r.manifest("aider")?.statusStrategy == .heuristic)
        #expect(r.manifest("agy")?.displayName == "Agy Custom")
        #expect(r.manifests.count == 8)
    }

    @Test func claudeLaunchWritesSettingsAndMCP() throws {
        let root = tempDir("root")
        let r = registry(root: root)
        let s = makeSession()
        let acct = Account(id: "a1", harnessID: "claude", label: "Max", configDir: "/acct/a1/claude")
        let spec = try r.launchSpec(session: s, project: makeProject(), account: acct, initialPrompt: "fix the bug",
                                    joinerCLIPath: "/Applications/J ohn/joiner")
        #expect(spec.arguments.first == "fix the bug")
        let si = try #require(spec.arguments.firstIndex(of: "--settings"))
        let mi = try #require(spec.arguments.firstIndex(of: "--mcp-config"))
        #expect(spec.arguments[si + 1].hasSuffix("sessions/\(s.id)/claude-settings.json"))
        // --mcp-config is variadic: only flags may follow its file (capability flags such as --chrome).
        #expect(mi > 0 && spec.arguments[(mi + 2)...].allSatisfy { $0.hasPrefix("--") })
        #expect(spec.environment["CLAUDE_CONFIG_DIR"] == "/acct/a1/claude")
        #expect(spec.environment["JOINER_SESSION_ID"] == s.id)
        #expect(spec.cwd == "/tmp/proj")
        #expect(spec.eventPort == nil)

        let settings = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: spec.arguments[si + 1]))) as? [String: Any])
        let hooks = try #require(settings["hooks"] as? [String: Any])
        for e in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop",
                  "SubagentStop", "PreCompact", "SessionEnd"] {
            #expect(hooks[e] != nil, "missing \(e)")
        }
        let pre = try #require(hooks["PreToolUse"] as? [[String: Any]])
        #expect((pre.first?["matcher"] as? String)?.split(separator: "|").first == "Bash")
        #expect((pre.first?["matcher"] as? String)?.contains("mcp__xcode__BuildProject") == true)
        #expect((pre.last?["matcher"] as? String)?.hasPrefix("^(?!(Bash|") == true)
        let h = try #require((pre.first?["hooks"] as? [[String: Any]])?.first)
        #expect(h["async"] == nil)
        #expect(h["command"] as? String == "[ -x '/Applications/J ohn/joiner' ] || { echo \"JoinerCode hook program is missing, so this tool is blocked. Ask the owner to restart JoinerCode.\" >&2; exit 2; }; exec '/Applications/J ohn/joiner' hook PreToolUse --session '\(s.id)'")
        let stop = try #require((hooks["Stop"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])
        #expect(stop.first?["async"] as? Bool == true)
        #expect(settings["statusLine"] != nil)
        // The hook fast path and the status line know the session folder the settings sit in.
        let folder = URL(fileURLWithPath: spec.arguments[si + 1]).deletingLastPathComponent().path
        let post = try #require((hooks["PostToolUse"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])
        #expect((post.first?["command"] as? String)?.hasSuffix(" --dir '\(folder)'") == true)
        #expect(((settings["statusLine"] as? [String: Any])?["command"] as? String)?.hasSuffix(" --dir '\(folder)'") == true)

        let mcp = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: spec.arguments[mi + 1]))) as? [String: Any])
        let joiner = try #require((mcp["mcpServers"] as? [String: Any])?["joiner"] as? [String: Any])
        #expect(joiner["command"] as? String == "/Applications/J ohn/joiner")
        #expect(joiner["args"] as? [String] == ["mcp", "--session", s.id])
    }

    /// Claude Code asks at startup whether to trust each `--add-dir` folder it has no trust record for
    /// ("Adding a new directory: ... No, exit"), so the attachments folder goes in the per-session
    /// settings instead, which are granted without a prompt.
    @Test func claudeGetsTheAttachmentsFolderThroughSettingsNotAddDir() throws {
        let root = tempDir("root")
        let r = registry(root: root)
        let spec = try r.launchSpec(session: makeSession(), project: makeProject(), account: nil, initialPrompt: "hi", joinerCLIPath: "/j")
        #expect(!spec.arguments.contains("--add-dir"))
        let attachments = root.appending(path: "attachments").path
        #expect(!spec.arguments.contains(attachments))
        let si = try #require(spec.arguments.firstIndex(of: "--settings"))
        let settings = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: spec.arguments[si + 1]))) as? [String: Any])
        let permissions = try #require(settings["permissions"] as? [String: Any])
        #expect(permissions["additionalDirectories"] as? [String] == [attachments])
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: attachments, isDirectory: &isDir) && isDir.boolValue)

        // A resumed conversation rebuilds the same settings, so sessions started before the fix are covered once they restart.
        let resumed = try r.launchSpec(session: makeSession(), project: makeProject(), account: nil, initialPrompt: nil,
                                       joinerCLIPath: "/j", resumeConversationID: "abc")
        #expect(!resumed.arguments.contains("--add-dir"))
        #expect(resumed.arguments.contains("--resume"))
    }

    @Test func claudeSettingsLeaveOutPermissionsWithoutAnAttachmentsFolder() {
        #expect(HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "S")["permissions"] == nil)
        let s = HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "S", attachmentsDir: "/a b/attachments")
        #expect((s["permissions"] as? [String: Any])?["additionalDirectories"] as? [String] == ["/a b/attachments"])
    }

    @Test func claudeWithoutPromptOrAccount() throws {
        let r = registry()
        let spec = try r.launchSpec(session: makeSession(), project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(spec.arguments.first == "--settings")
        #expect(spec.environment["CLAUDE_CONFIG_DIR"] == nil)
    }

    /// OpenCode 2 replaced 1.x: an "opencode" session or account launches OpenCode 2 on the same login.
    @Test func opencodeLaunchesOpenCode2OnTheAccountsLogin() throws {
        let r = registry()
        let spec = try r.launchSpec(session: makeSession(harness: "opencode"), project: makeProject(),
                                    account: Account(id: "a", harnessID: "opencode", label: "Go", configDir: "/acct/a/opencode"),
                                    initialPrompt: "hi", joinerCLIPath: "/j")
        #expect(spec.arguments == ["--standalone", "--prompt", "hi"])
        #expect(spec.eventPort == nil)
        #expect(spec.environment["XDG_DATA_HOME"] == "/acct/a/opencode/data")
        #expect(spec.environment["OPENCODE_CONFIG_CONTENT"]?.contains("\"joiner\"") == true)
    }

    @Test func missingExecutableThrows() {
        let r = registry(bins: [])
        #expect(throws: HarnessError.notInstalled("claude")) {
            try r.launchSpec(session: makeSession(), project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        }
        #expect(throws: HarnessError.unknownHarness("zzz")) {
            try r.launchSpec(session: makeSession(harness: "zzz"), project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        }
    }

    @Test func templateDropsFlagWithUnresolvedValue() {
        #expect(Template.expandArgs(["-i", "{initialPrompt}", "--x", "{port}", "lit"], ["port": "1"]) == ["--x", "1", "lit"])
    }

    @Test func detectVersionsRunsVersionCommand() async {
        let r = registry(bins: ["claude"])
        let infos = await r.detectVersions()
        #expect(infos.first { $0.id == "claude" }?.installedVersion == "1.2.3")
    }
}

@Suite struct OpenCodeRetirementTests {
    @Test func retiredOpenCodeResolvesToOpenCode2WithItsLogin() throws {
        let r = HarnessRegistry(paths: HarnessPaths(supportRoot: tempDir("root")), searchDirs: [], loadUserManifests: false)
        #expect(r.manifest("opencode")?.id == "opencode2")
        let m = try #require(r.manifest("opencode2"))
        #expect(m.supportsAccounts && m.env["XDG_DATA_HOME"] == "{accountDir}/data")
        // An account made for OpenCode 1.x is still its owner's login for OpenCode 2.
        let old = Account(harnessID: "opencode", label: "Go", provider: .openai, auth: .subscription)
        #expect(old.isAllowed(for: "opencode2"))
        #expect(AccountPicker.pick([old], harnessID: "opencode2").account?.id == old.id)
    }

    @Test func oldAccountFolderIsReusedInPlace() throws {
        let paths = HarnessPaths(supportRoot: tempDir("acct"))
        let legacy = paths.accountDir(account: "a1", harness: "opencode")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let dir = AccountProvisioner(paths: paths).accountDirectory(accountID: "a1", harness: BuiltinManifests.opencode2)
        #expect(dir == legacy)
        let fresh = AccountProvisioner(paths: paths).accountDirectory(accountID: "a2", harness: BuiltinManifests.opencode2)
        #expect(fresh.lastPathComponent == "opencode2")
    }
}
