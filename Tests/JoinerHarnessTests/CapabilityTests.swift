import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

/// Capabilities harnesses ship switched off: on by default for JoinerCode's agents, off when the owner
/// switches them off, never for a coordinator unless marked so, and never in the person's own settings.
@Suite struct CapabilityTests {
    struct Setup {
        let root: URL
        let registry: HarnessRegistry
        var claudeJSON: URL { registry.paths.claudeHomeDir.appending(path: ".claude.json") }

        /// `plan` is the account's `oauthAccount.organizationType`; nil leaves the field out.
        init(off: [HarnessID: [String]] = [:], on: [HarnessID: [String]]? = nil, plan: String? = "claude_max") throws {
            root = tempDir("caps")
            registry = HarnessRegistry(paths: HarnessPaths(supportRoot: root), searchDirs: [fakeBin(["claude", "codex", "pi"])],
                                       loadUserManifests: false)
            if !off.isEmpty || on != nil {
                try JSONEncoder().encode(CapabilitySettings(off: off, on: on)).write(to: registry.paths.capabilitiesURL)
            }
            try FileManager.default.createDirectory(at: registry.paths.claudeHomeDir, withIntermediateDirectories: true)
            var config: [String: Any] = ["numStartups": 3, "projects": ["/tmp/proj": ["hasTrustDialogAccepted": true]]]
            if let plan { config["oauthAccount"] = ["organizationType": plan, "emailAddress": "owner@example.com"] }
            try JSONSerialization.data(withJSONObject: config).write(to: claudeJSON)
        }

        func launch(_ harness: String, coordinator: Bool = false, tools: [ToolKind] = []) throws -> LaunchSpec {
            var s = makeSession(harness: harness)
            if coordinator {
                s.role = .coordinator
                s.cwd = root.path
                // Codex is asked for its MCP servers before a coordinator starts.
                if let codex = registry.resolveExecutable("codex") {
                    try "#!/bin/sh\necho '[]'\n".write(toFile: codex, atomically: true, encoding: .utf8)
                    chmod(codex, 0o755)
                }
            }
            s.tools = tools
            return try registry.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: "hi", joinerCLIPath: "/j")
        }

        func settings(_ spec: LaunchSpec) throws -> [String: Any] {
            let path = try #require(spec.generatedFiles.first { $0.hasSuffix("claude-settings.json") })
            return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        }

        func claudeConfig() throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: claudeJSON)) as? [String: Any])
        }
    }

    // MARK: Claude

    @Test func claudeGetsEveryCapabilityByDefault() throws {
        let s = try Setup()
        let spec = try s.launch("claude")
        #expect(spec.arguments.contains("--chrome"))
        #expect(!spec.arguments.contains("--no-chrome"))
        #expect(spec.environment["CLAUDE_AUTO_BACKGROUND_TASKS"] == "1")
        #expect(spec.environment["__CFBundleIdentifier"] == "com.joinercode.mac")
        let deny = (try s.settings(spec)["permissions"] as? [String: Any])?["deny"] as? [String]
        #expect(deny == nil)
        let config = try s.claudeConfig()
        let entry = (config["projects"] as? [String: Any])?["/tmp/proj"] as? [String: Any]
        #expect(entry?["enabledMcpServers"] as? [String] == ["computer-use"])
        #expect(entry?["hasTrustDialogAccepted"] as? Bool == true)
        #expect(config["hasCompletedClaudeInChromeOnboarding"] as? Bool == true)
        #expect(config["numStartups"] as? Int == 3)
    }

    @Test func claudeCapabilitiesSwitchOff() throws {
        let s = try Setup(off: ["claude": ["computerUse", "chrome", "backgroundTasks"]])
        let spec = try s.launch("claude")
        #expect(spec.arguments.contains("--no-chrome"))
        #expect(!spec.arguments.contains("--chrome"))
        #expect(spec.environment["CLAUDE_AUTO_BACKGROUND_TASKS"] == nil)
        #expect(spec.environment["__CFBundleIdentifier"] == nil)
        let permissions = try s.settings(spec)["permissions"] as? [String: Any]
        #expect(permissions?["deny"] as? [String] == ["mcp__computer-use"])
        #expect(permissions?["additionalDirectories"] != nil)
        let config = try s.claudeConfig()
        let entry = (config["projects"] as? [String: Any])?["/tmp/proj"] as? [String: Any]
        #expect(entry?["enabledMcpServers"] == nil)
        #expect(config["hasCompletedClaudeInChromeOnboarding"] == nil)
    }

    @Test func oneSwitchLeavesTheOthersOn() throws {
        let s = try Setup(off: ["claude": ["chrome"]])
        let spec = try s.launch("claude")
        #expect(spec.arguments.contains("--no-chrome"))
        #expect(spec.environment["CLAUDE_AUTO_BACKGROUND_TASKS"] == "1")
        #expect(spec.environment["__CFBundleIdentifier"] == "com.joinercode.mac")
    }

    @Test func coordinatorsGetNoBrowserScreenOrSubagents() throws {
        let s = try Setup()
        let spec = try s.launch("claude", coordinator: true)
        #expect(spec.arguments.contains("--no-chrome"))
        #expect(!spec.arguments.contains("--chrome"))
        #expect(spec.environment["CLAUDE_AUTO_BACKGROUND_TASKS"] == nil)
        #expect(spec.environment["__CFBundleIdentifier"] == nil)
        let permissions = try s.settings(spec)["permissions"] as? [String: Any]
        #expect(permissions?["deny"] as? [String] == ["mcp__computer-use"])
        let entry = (try s.claudeConfig()["projects"] as? [String: Any])?["/tmp/proj"] as? [String: Any]
        #expect(entry?["enabledMcpServers"] == nil)
        // Permission flags are never added.
        #expect(!spec.arguments.contains { $0.contains("dangerously") || $0 == "--permission-mode" })
    }

    // MARK: Built-in computer use: plan and overlap

    /// Team and Enterprise accounts don't have Claude's computer use: no enable, no `.claude.json` write.
    @Test(arguments: ["claude_team", "claude_enterprise", nil] as [String?])
    func builtInComputerUseNeedsAPlanThatHasIt(plan: String?) throws {
        let s = try Setup(plan: plan)
        let spec = try s.launch("claude")
        #expect(spec.environment["__CFBundleIdentifier"] == nil)
        #expect((try s.settings(spec)["permissions"] as? [String: Any])?["deny"] as? [String] == ["mcp__computer-use"])
        let config = try s.claudeConfig()
        #expect(((config["projects"] as? [String: Any])?["/tmp/proj"] as? [String: Any])?["enabledMcpServers"] == nil)
        // Other switches still apply.
        #expect(config["hasCompletedClaudeInChromeOnboarding"] as? Bool == true)
        #expect(spec.arguments.contains("--chrome"))
    }

    /// One computer-use toolset per agent: with JoinerCode's cu_ tools on, Claude's steps aside even on Max.
    @Test func builtInStepsAsideForJoinerComputerUse() throws {
        let s = try Setup()
        let spec = try s.launch("claude", tools: [.computerUse])
        #expect(spec.environment["__CFBundleIdentifier"] == nil)
        #expect((try s.settings(spec)["permissions"] as? [String: Any])?["deny"] as? [String] == ["mcp__computer-use"])
        let entry = (try s.claudeConfig()["projects"] as? [String: Any])?["/tmp/proj"] as? [String: Any]
        #expect(entry?["enabledMcpServers"] == nil)
    }

    @Test func builtInComesBackWhenJoinerComputerUseIsOff() throws {
        let s = try Setup(off: ["joiner": ["joinerComputerUse"]])
        let spec = try s.launch("claude", tools: [.computerUse])
        #expect(spec.environment["__CFBundleIdentifier"] == "com.joinercode.mac")
        let entry = (try s.claudeConfig()["projects"] as? [String: Any])?["/tmp/proj"] as? [String: Any]
        #expect(entry?["enabledMcpServers"] as? [String] == ["computer-use"])
    }

    @Test func planGating() {
        for yes in ["claude_max", "claude_pro", "claude_ultra", "CLAUDE_MAX"] { #expect(ClaudePlan.supportsComputerUse(yes)) }
        for no in ["claude_team", "claude_enterprise", "", "api", nil] as [String?] { #expect(!ClaudePlan.supportsComputerUse(no)) }
        #expect(!HarnessCapabilities.claudeBuiltInComputerUse(switchOn: false, joinerComputerUse: false, organizationType: "claude_max"))
        #expect(!HarnessCapabilities.claudeBuiltInComputerUse(switchOn: true, joinerComputerUse: true, organizationType: "claude_max"))
        #expect(HarnessCapabilities.claudeBuiltInComputerUse(switchOn: true, joinerComputerUse: false, organizationType: "claude_max"))
    }

    @Test func organizationTypeComesFromTheAccountFile() throws {
        let s = try Setup(plan: "claude_team")
        #expect(ClaudePlan.organizationType(configFile: s.claudeJSON) == "claude_team")
        #expect(ClaudePlan.organizationType(configFile: s.root.appending(path: "missing.json")) == nil)
    }

    /// Workers get every tool kind whatever their saved list; the cu_ tools go only when switched off, and
    /// never for coordinators, which keep their own list.
    @Test func joinerComputerUseFiltersToolKinds() {
        let kinds: [ToolKind] = [.browser, .computerUse]
        let on = CapabilitySettings()
        #expect(HarnessCapabilities.toolKinds(kinds, coordinator: false, settings: on) == ToolKind.allCases)
        #expect(HarnessCapabilities.toolKinds([], coordinator: false, settings: on) == ToolKind.allCases)
        #expect(HarnessCapabilities.toolKinds(kinds, coordinator: true, settings: on) == [.browser])
        let off = CapabilitySettings(off: ["joiner": ["joinerComputerUse"]])
        #expect(HarnessCapabilities.toolKinds([], coordinator: false, settings: off) == ToolKind.allCases.filter { $0 != .computerUse })
        #expect(HarnessCapabilities.effectiveToolProfile(manifestProfile: "full", settings: on) == "full")
        let nanoOn = CapabilitySettings(on: ["joiner": ["nanoMCP"]])
        #expect(HarnessCapabilities.effectiveToolProfile(manifestProfile: "full", settings: nanoOn) == "nano")
    }

    @Test func foregroundFallbackDefaultsOffAndRoundTrips() throws {
        #expect(CapabilitySettings().foregroundFallback == nil)
        let url = tempDir("caps").appending(path: "c.json")
        try JSONEncoder().encode(CapabilitySettings(foregroundFallback: true)).write(to: url)
        #expect(CapabilitySettings.load(from: url).foregroundFallback == true)
        try Data(#"{"off":{"claude":["chrome"]}}"#.utf8).write(to: url)
        let old = CapabilitySettings.load(from: url)
        #expect(old.foregroundFallback == nil && !old.isOn("chrome", harness: "claude"))
    }

    @Test func claudeFlagsComeAfterThePrompt() throws {
        let spec = try Setup().launch("claude")
        let prompt = try #require(spec.arguments.firstIndex(of: "hi"))
        let mcp = try #require(spec.arguments.firstIndex(of: "--mcp-config"))
        #expect(prompt < mcp)
        #expect(try #require(spec.arguments.firstIndex(of: "--chrome")) > mcp)
    }

    // MARK: Codex and Pi

    @Test func codexGetsSearchAndMemoriesAndSubagentsAreOptIn() throws {
        let args = try Setup().launch("codex").arguments
        #expect(args.contains("--search"))
        #expect(args.contains(["--enable", "memories"]))
        #expect(!args.contains(["--enable", "multi_agent_v2"]))
        #expect(!args.contains { $0.contains("sandbox") || $0.contains("approval") })

        let optIn = try Setup(on: ["codex": ["subagents"]]).launch("codex").arguments
        #expect(optIn.contains(["--enable", "multi_agent_v2"]))
    }

    @Test func codexSwitchesOffAndCoordinatorKeepsOnlyMemories() throws {
        let off = try Setup(off: ["codex": ["webSearch", "memories"]]).launch("codex").arguments
        #expect(!off.contains("--search") && !off.contains("--enable"))
        let coord = try Setup(on: ["codex": ["subagents"]]).launch("codex", coordinator: true).arguments
        #expect(!coord.contains("--search"))
        #expect(coord.contains(["--enable", "memories"]))
        #expect(!coord.contains(["--enable", "multi_agent_v2"]))
    }

    /// Pi only offers MCP tools through Code Mode, so a coordinator keeps it even when it's switched off.
    @Test func aPiCoordinatorAlwaysReachesJoinerCodesTools() throws {
        let args = try Setup(off: ["pi": [HarnessCapabilities.piCodeModeAndSearch.id]]).launch("pi", coordinator: true).arguments
        #expect(args.contains(["--tools", "read,grep,find,ls,codemode,tool_search,mcp__joiner__*"]))
    }

    @Test func piGetsCodeModeToolSearchAndTheJoinerServer() throws {
        let s = try Setup()
        let args = try s.launch("pi").arguments
        #expect(args.contains(["--tools", "+codemode,+tool_search"]))
        let i = try #require(args.firstIndex(of: "--extension"))
        let file = args[i + 1]
        #expect(file.hasPrefix(s.root.path) && file.hasSuffix("joiner-mcp.js"))
        let js = try String(contentsOfFile: file, encoding: .utf8)
        #expect(js.contains("pi.registerMcpServer(\"joiner\""))
        #expect(js.contains(#""command":"/j""#))
        #expect(js.contains(#""timeout":3700"#))
        let off = try Setup(off: ["pi": ["codeModeAndSearch"]]).launch("pi").arguments
        #expect(!off.contains("--tools"))
        #expect(off.contains("--extension"))
    }

    @Test func piOffersMaxThinking() {
        #expect(BuiltinManifests.pi.modelOptions?.effortLevels.last == "max")
    }

    // MARK: Pieces

    /// The Mac app's switches (`AgentCapabilitiesFileTests.pinnedKeys`) use these ids.
    @Test func idsArePinnedForTheMacApp() {
        #expect(HarnessCapabilities.all.map { "\($0.harnessID)/\($0.id)" } == [
            "claude/computerUse", "claude/chrome", "claude/backgroundTasks",
            "codex/webSearch", "codex/memories", "codex/subagents", "pi/codeModeAndSearch"])
    }

    @Test func everyCapabilityIsListedOnceUnderAKnownHarness() {
        let keys = HarnessCapabilities.all.map { "\($0.harnessID)/\($0.id)" }
        #expect(Set(keys).count == keys.count)
        #expect(Set(HarnessCapabilities.all.map(\.harnessID)).isSubset(of: ["claude", "codex", "pi"]))
    }

    @Test func settingsFileDefaultsToEverythingOn() {
        let missing = CapabilitySettings.load(from: tempDir().appending(path: "none.json"))
        #expect(missing.isOn("chrome", harness: "claude"))
        let s = CapabilitySettings(off: ["claude": ["chrome"]])
        #expect(!s.isOn("chrome", harness: "claude"))
        #expect(s.isOn("computerUse", harness: "claude"))
    }

    @Test func testRootsNeverPointAtTheRealClaudeConfig() {
        let p = HarnessPaths(supportRoot: tempDir())
        #expect(p.claudeHomeDir.path != FileManager.default.homeDirectoryForCurrentUser.path)
        #expect(HarnessPaths.default.claudeHomeDir.path == FileManager.default.homeDirectoryForCurrentUser.path)
    }
}

@Suite struct ClaudeGlobalConfigTests {
    @Test func projectKeyIsTheMainCheckoutForAWorktree() throws {
        let repo = tempDir("repo")
        try FileManager.default.createDirectory(at: repo.appending(path: ".git/worktrees/wt"), withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: repo.appending(path: ".git/worktrees/wt/commondir"))
        let wt = tempDir("wt")
        try Data("gitdir: \(repo.path)/.git/worktrees/wt\n".utf8).write(to: wt.appending(path: ".git"))
        let sub = wt.appending(path: "Sources/App")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        #expect(ClaudeGlobalConfig.projectKey(for: sub.path) == repo.standardizedFileURL.path)
        #expect(ClaudeGlobalConfig.projectKey(for: repo.appending(path: ".git").deletingLastPathComponent().path)
                == repo.standardizedFileURL.path)
        let plain = tempDir("plain")
        #expect(ClaudeGlobalConfig.projectKey(for: plain.path) == plain.standardizedFileURL.path)
    }

    @Test func applyKeepsEverythingElseAndIsIdempotent() throws {
        let file = tempDir().appending(path: ".claude.json")
        try Data(#"{"projects":{"/r":{"enabledMcpServers":["other"],"allowedTools":[]}},"oauthAccount":{"x":1}}"#.utf8).write(to: file)
        let change = ClaudeGlobalConfig.Change(enableComputerUseFor: "/r", chromeOnboarded: true)
        #expect(ClaudeGlobalConfig.apply(change, file: file))
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        #expect(ClaudeGlobalConfig.apply(change, file: file))
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == modified)
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let entry = (obj["projects"] as? [String: Any])?["/r"] as? [String: Any]
        #expect(entry?["enabledMcpServers"] as? [String] == ["other", "computer-use"])
        #expect(entry?["allowedTools"] as? [String] == [])
        #expect(obj["oauthAccount"] != nil)
        #expect(!FileManager.default.fileExists(atPath: file.path + ".lock"))
    }

    @Test func aHeldLockOrMissingFileChangesNothing() throws {
        let dir = tempDir()
        let file = dir.appending(path: ".claude.json")
        #expect(!ClaudeGlobalConfig.apply(.init(chromeOnboarded: true), file: file))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try Data("{}".utf8).write(to: file)
        try FileManager.default.createDirectory(atPath: file.path + ".lock", withIntermediateDirectories: false)
        #expect(!ClaudeGlobalConfig.apply(.init(chromeOnboarded: true), file: file, lockWait: 0.1))
        #expect(try Data(contentsOf: file) == Data("{}".utf8))
        #expect(FileManager.default.fileExists(atPath: file.path + ".lock"))
    }
}
