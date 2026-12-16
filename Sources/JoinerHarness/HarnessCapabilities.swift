import Foundation
import JoinerProtocol

/// A capability a harness ships switched off, which JoinerCode turns on for the agents it starts. Each
/// one is on unless the owner switches it off in Settings > Harnesses (`CapabilitySettings`), and only
/// for JoinerCode's sessions: everything goes through launch flags, the process environment or the
/// per-session settings file, never the person's own settings.
///
/// Every value here was checked against the installed CLI (claude 2.1.327, codex-cli 0.170.0, pi 1.5.2,
/// 2026-11-18). Permission modes, sandboxes and approval flows are never touched.
public struct HarnessCapability: Sendable, Hashable, Identifiable {
    /// Stable id, saved in `agent-capabilities.json` (`computerUse`, `chrome`, ...).
    public var id: String
    public var harnessID: HarnessID
    /// Arguments added when on.
    public var onArgs: [String]
    /// Arguments added when off, for a capability the account may already have on by default.
    public var offArgs: [String]
    /// Process environment added when on.
    public var onEnv: [String: String]
    /// Whether a coordinator gets it. Coordinators only plan and dispatch: they get no browser, no screen
    /// control and no subagents (`CoordinatorLaunch`), so those stay off for them whatever the switch says.
    public var forCoordinators: Bool
    /// Whether the capability starts enabled when the owner has not toggled it yet.
    public var defaultOn: Bool

    public init(id: String, harnessID: HarnessID, onArgs: [String] = [], offArgs: [String] = [],
                onEnv: [String: String] = [:], forCoordinators: Bool = false, defaultOn: Bool = true) {
        self.id = id; self.harnessID = harnessID; self.onArgs = onArgs; self.offArgs = offArgs
        self.onEnv = onEnv; self.forCoordinators = forCoordinators; self.defaultOn = defaultOn
    }
}

public enum HarnessCapabilities {
    /// Claude Code's built-in `computer-use` MCP server (macOS, Pro, Max or Ultra; not Team or Enterprise
    /// per code.claude.com/docs/en/computer-use, and the binary checks `pro` or `max`). It is turned on in
    /// `.claude.json` (`ClaudeGlobalConfig`), and off for one session with a deny rule. The bundle id makes
    /// Claude treat the JoinerCode window as its terminal: kept visible and left out of screenshots. Only
    /// for plans that have it, and only while JoinerCode's own cu_ tools are off (`claudeBuiltInComputerUse`).
    public static let claudeComputerUse = HarnessCapability(
        id: "computerUse", harnessID: "claude", onEnv: ["__CFBundleIdentifier": "com.joinercode.mac"])

    /// Claude in Chrome. `--chrome` loads the browser tools; without the extension the tools answer
    /// "Browser extension is not connected" and the session runs normally. `--no-chrome` when off, since
    /// the account's own "Enabled by default" would otherwise still turn it on.
    public static let claudeChrome = HarnessCapability(
        id: "chrome", harnessID: "claude", onArgs: ["--chrome"], offArgs: ["--no-chrome"])

    /// A subagent that runs longer than about two minutes moves to the background, so the agent keeps
    /// working while it finishes (`CLAUDE_AUTO_BACKGROUND_TASKS`, read by claude 2.1.327 in interactive runs).
    public static let claudeBackgroundTasks = HarnessCapability(
        id: "backgroundTasks", harnessID: "claude", onEnv: ["CLAUDE_AUTO_BACKGROUND_TASKS": "1"])

    /// Codex's native live web search (`codex --search`, also accepted by `resume` and `fork`).
    public static let codexWebSearch = HarnessCapability(id: "webSearch", harnessID: "codex", onArgs: ["--search"])

    /// Codex memories (feature `memories`, stable and off in 0.170.0).
    public static let codexMemories = HarnessCapability(
        id: "memories", harnessID: "codex", onArgs: ["--enable", "memories"], forCoordinators: true)

    /// Codex subagents (feature `multi_agent_v2`, stable and off in 0.170.0).
    /// Opt-in (default off): empirical harness studies (HarnessTax, arXiv:2612.05657) show enabling
    /// Codex subagents on solo tasks increases token cost ~3x without improving resolve rate.
    public static let codexSubagents = HarnessCapability(
        id: "subagents", harnessID: "codex", onArgs: ["--enable", "multi_agent_v2"], defaultOn: false)

    /// Pi's `codemode` and `tool_search` tools, which its built-in extensions register switched off.
    /// `+name` adds to the default tools instead of replacing them, and MCP tools stay (pi --help, 1.5.2).
    public static let piCodeModeAndSearch = HarnessCapability(
        id: "codeModeAndSearch", harnessID: "pi", onArgs: ["--tools", "+codemode,+tool_search"], forCoordinators: true)

    public static let all: [HarnessCapability] = [
        claudeComputerUse, claudeChrome, claudeBackgroundTasks,
        codexWebSearch, codexMemories, codexSubagents,
        piCodeModeAndSearch,
    ]

    /// JoinerCode's own background computer use: the `cu_` MCP tools (JoinerAppDev `CUEngine`), for every
    /// harness. Saved under the `joiner` key since it belongs to no one harness. Coordinators never get it.
    public static let joinerComputerUseID = "joinerComputerUse"
    /// Compact 3-tool frozen MCP surface (`joiner_help`, `joiner_call`, `joiner_batch`, ~729 tokens).
    /// Opt-in (default off); cuts MCP schema token tax by up to 97% and preserves KV prompt caches.
    public static let joinerNanoMCPID = "nanoMCP"
    public static let joinerKey: HarnessID = "joiner"

    public static func joinerComputerUse(coordinator: Bool, settings: CapabilitySettings) -> Bool {
        !coordinator && settings.isOn(joinerComputerUseID, harness: joinerKey)
    }

    public static func joinerNanoMCP(settings: CapabilitySettings) -> Bool {
        settings.isOn(joinerNanoMCPID, harness: joinerKey)
    }

    /// Resolves the MCP `--profile` passed to `joiner mcp`, honoring the opt-in `nanoMCP` switch.
    public static func effectiveToolProfile(manifestProfile: String, settings: CapabilitySettings) -> String {
        joinerNanoMCP(settings: settings) ? "nano" : manifestProfile
    }

    /// The tool kinds a session's MCP server lists. Every worker gets every kind, whatever its saved list
    /// says: agents started by a coordinator, the CLI or a resume carry an empty list, and the owner wants
    /// all tools on all agents. A coordinator keeps its saved list. `computerUse` goes when JoinerCode's
    /// computer use is switched off in Settings or the session is a coordinator.
    public static func toolKinds(_ kinds: [ToolKind], coordinator: Bool, settings: CapabilitySettings) -> [ToolKind] {
        let base = coordinator ? kinds : ToolKind.allCases
        return joinerComputerUse(coordinator: coordinator, settings: settings) ? base : base.filter { $0 != .computerUse }
    }

    /// Whether Claude's built-in `computer-use` server should be on for one launch. Never on a plan that
    /// lacks it (Team, Enterprise, API keys: `ClaudePlan`), and never next to JoinerCode's own tools: two
    /// overlapping screen toolsets confuse the model, and ours works in the background while Claude's hides
    /// the owner's other apps and holds a machine-wide lock. With ours switched off, a Max or Pro account
    /// gets Claude's back.
    public static func claudeBuiltInComputerUse(switchOn: Bool, joinerComputerUse: Bool, organizationType: String?) -> Bool {
        switchOn && !joinerComputerUse && ClaudePlan.supportsComputerUse(organizationType)
    }

    public static func of(_ harness: HarnessID) -> [HarnessCapability] {
        let id = HarnessRetirement.current(harness)
        return all.filter { $0.harnessID == id }
    }

    public static func defaultOn(for id: String, harness: HarnessID) -> Bool {
        let h = HarnessRetirement.current(harness)
        if h == joinerKey && id == joinerNanoMCPID { return false }
        return all.first { $0.harnessID == h && $0.id == id }?.defaultOn ?? true
    }

    /// The capabilities that apply to one launch: the harness's, minus those switched off and, for a
    /// coordinator, those coordinators never get.
    public static func enabled(for harness: HarnessID, coordinator: Bool, settings: CapabilitySettings) -> Set<String> {
        Set(of(harness).filter { settings.isOn($0.id, harness: $0.harnessID) && (!coordinator || $0.forCoordinators) }.map(\.id))
    }

    /// The flags and environment for one launch.
    public static func launchPieces(for harness: HarnessID, enabled: Set<String>) -> (args: [String], env: [String: String]) {
        var args: [String] = [], env: [String: String] = [:]
        for c in of(harness) {
            if enabled.contains(c.id) { args += c.onArgs; env.merge(c.onEnv) { _, new in new } }
            else { args += c.offArgs }
        }
        return (args, env)
    }
}

/// The owner's switches, kept in `HarnessPaths.capabilitiesURL`. Only overrides from each capability's
/// default are stored (`off` for default-on capabilities, `on` for default-off ones), so existing files
/// decode cleanly and new default-on capabilities start on. The Mac app writes it (`AgentCapabilitiesFile`
/// mirrors the shape); each launch reads it, so a change applies when an agent next starts or resumes.
public struct CapabilitySettings: Codable, Sendable, Hashable {
    /// Default-on capability ids switched off, per harness.
    public var off: [HarnessID: [String]]
    /// Default-off capability ids switched on, per harness. Nil in older files.
    public var on: [HarnessID: [String]]?
    /// Lets `cu_click` with `foreground` bring an app forward for one click when a background click can't
    /// land. Off unless the owner turns it on (nil reads as off).
    public var foregroundFallback: Bool?

    public init(off: [HarnessID: [String]] = [:], on: [HarnessID: [String]]? = nil, foregroundFallback: Bool? = nil) {
        self.off = off; self.on = on; self.foregroundFallback = foregroundFallback
    }

    public func isOn(_ id: String, harness: HarnessID) -> Bool {
        let h = HarnessRetirement.current(harness)
        if HarnessCapabilities.defaultOn(for: id, harness: h) {
            return !(off[h] ?? []).contains(id)
        }
        return (on?[h] ?? []).contains(id)
    }

    /// The saved switches, or everything on when there is no file or it can't be read.
    public static func load(from url: URL) -> CapabilitySettings {
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(CapabilitySettings.self, from: data) else { return CapabilitySettings() }
        return s
    }
}

/// The Claude plan behind an account, from `oauthAccount.organizationType` in its `.claude.json`. Only that
/// field is read; tokens live in the keychain, never in this file, and nothing else is kept.
public enum ClaudePlan {
    public static func organizationType(configFile: URL) -> String? {
        guard let data = try? Data(contentsOf: configFile),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = obj["oauthAccount"] as? [String: Any] else { return nil }
        return account["organizationType"] as? String
    }

    /// Claude Code's computer use needs Pro, Max or Ultra; it is "not available on Team or Enterprise plans"
    /// (code.claude.com/docs/en/computer-use). Unknown or missing (API key, Bedrock) counts as no.
    public static func supportsComputerUse(_ organizationType: String?) -> Bool {
        guard let t = organizationType?.lowercased() else { return false }
        if t.contains("team") || t.contains("enterprise") { return false }
        return ["claude_pro", "claude_max", "claude_ultra", "pro", "max", "ultra"].contains(t)
    }
}
