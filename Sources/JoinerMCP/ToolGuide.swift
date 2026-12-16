import Foundation
import JoinerProtocol

/// How much of the catalog `tools/list` shows up front.
public enum ToolProfile: String, Sendable, CaseIterable {
    /// Every visible tool. For harnesses that defer MCP tools behind their own tool search (Claude Code, Codex).
    case full
    /// A small always-loaded set plus `joiner_help` (index, search, load a group), `joiner_call`
    /// (run any visible tool by name) and `joiner_batch` (chain multiple tools in one turn).
    /// For harnesses that put every tool schema in the prompt.
    case core
    /// Minimal 3-tool frozen surface (`joiner_help`, `joiner_call`, `joiner_batch`) under ~700 tokens.
    /// Eliminates tool-schema tax and never mutates `tools/list` mid-session, keeping KV prompt caches warm.
    case nano
}

/// What the Mac has installed, found with file checks only (no processes), so the MCP bridge starts
/// instantly. Used to hide tool groups that cannot work here and to tell the agent what exists.
public struct HostCapabilities: Sendable, Hashable {
    public var xcode: Bool
    public var androidSDK: Bool
    public var chrome: Bool
    public var maestro: Bool
    public var ffmpeg: Bool

    public init(xcode: Bool = true, androidSDK: Bool = true, chrome: Bool = true, maestro: Bool = true, ffmpeg: Bool = true) {
        self.xcode = xcode; self.androidSDK = androidSDK; self.chrome = chrome; self.maestro = maestro; self.ffmpeg = ffmpeg
    }

    /// Everything present: no group is hidden. Used when detection is turned off.
    public static let assumeAll = HostCapabilities()

    public static func detect(environment env: [String: String] = ProcessInfo.processInfo.environment,
                              home: String = NSHomeDirectory(),
                              exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                              listApplications: () -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? [] }) -> HostCapabilities {
        if env["JOINER_HOST_DETECT"] == "0" { return .assumeAll }
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        let bins = path + ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin"]
        func onPath(_ name: String, extra: [String] = []) -> Bool { (extra + bins).contains { exists($0 + "/" + name) } }

        var developerDirs: [String] = []
        if let d = env["DEVELOPER_DIR"] { developerDirs.append(d) }
        if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") { developerDirs.append(link) }
        let apps = listApplications()
        developerDirs += apps.filter { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }.map { "/Applications/\($0)/Contents/Developer" }
        let xcode = developerDirs.contains { exists($0 + "/usr/bin/simctl") }

        let sdks = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"], home + "/Library/Android/sdk"].compactMap { $0 }
        let android = sdks.contains { exists($0 + "/platform-tools/adb") || exists($0 + "/emulator/emulator") } || onPath("adb")

        let chromeNames = ["Google Chrome.app", "Google Chrome for Testing.app", "Chromium.app", "Google Chrome Beta.app", "Google Chrome Canary.app"]
        let chrome = chromeNames.contains { apps.contains($0) || exists(home + "/Applications/" + $0) }

        return HostCapabilities(xcode: xcode, androidSDK: android, chrome: chrome,
                                maestro: onPath("maestro", extra: [home + "/.maestro/bin"]), ffmpeg: onPath("ffmpeg"))
    }

    /// Groups that can do nothing on this Mac. The browser stays: without Chrome the app's WebKit pane serves it.
    public var unavailableGroups: Set<ToolGroup> {
        var out: Set<ToolGroup> = []
        if !xcode { out.formUnion([.iosSimulator, .xcode]) }
        if !androidSDK { out.insert(.android) }
        if !xcode && !androidSDK { out.insert(.mobile) }
        return out
    }

    /// One line for the agent, naming only what is missing.
    public var summary: String {
        var missing: [String] = []
        if !xcode { missing.append("Xcode (no iOS tools)") }
        if !androidSDK { missing.append("Android SDK (no emulator tools)") }
        if !chrome { missing.append("Chrome (browser runs in the app's WebKit pane)") }
        if !maestro { missing.append("Maestro (flow_run unavailable)") }
        if !ffmpeg { missing.append("ffmpeg (app_preview_make unavailable)") }
        return missing.isEmpty ? "" : "Not installed on this Mac: " + missing.joined(separator: ", ") + "."
    }
}

extension ToolGroup {
    /// Short name used by `joiner_help` (raw values also work).
    public var helpName: String {
        switch self {
        case .iosSimulator: "ios"
        case .appStore: "appstore"
        case .joiner: "user"
        default: rawValue
        }
    }

    public static func named(_ s: String) -> ToolGroup? {
        let k = s.lowercased()
        return allCases.first { $0.helpName == k || $0.rawValue.lowercased() == k }
            ?? (["simulator", "sim", "iphone"].contains(k) ? .iosSimulator : nil)
            ?? (["emulator", "emu"].contains(k) ? .android : nil)
            ?? (["asc", "testflight", "store"].contains(k) ? .appStore : nil)
    }

    /// What the group is for, in one line.
    public var blurb: String {
        switch self {
        case .system: "Mac resources: RAM, disk, heavy-job lock, device leases, build Macs."
        case .iosSimulator: "iOS Simulator: boot, install, launch, deep links, screenshots, Dynamic Type, permissions, push, location, recording."
        case .xcode: "xcodebuild: schemes, build and test with structured errors."
        case .mobile: "iOS and Android alike: accessibility-tree UI driving and taps, waits, light and dark appearance, app and device logs, crashes, perf traces, Maestro flows, store screenshots."
        case .android: "Android emulator: boot, install, launch, keys, swipes, deep links, snapshots."
        case .browser: "Headless Chrome per agent: open, snapshot with refs, click, fill, console, network, screenshots, emulation, dev-server previews."
        case .appStore: "App Store Connect: apps, builds, TestFlight, listing text, reviews, listing lint and preview."
        case .joiner: "Reach the user: notifications, blocking questions and pages they can open on their phone."
        case .coordination: "Other agents: peers, board tasks, file claims, messages, proposals."
        case .workspace: "Your own changes and pull request status."
        case .computer: "Mac apps in the background: accessibility tree with refs, window screenshots, click, type, keys, scroll, menus, waits. Never moves the owner's cursor."
        }
    }
}

/// `joiner_help`, `joiner_call` and `joiner_batch`: answered by the MCP bridge itself, no daemon round trip.
public enum ToolGuide {
    public static let helpName = "joiner_help"
    public static let callName = "joiner_call"
    public static let batchName = "joiner_batch"
    /// Hard cap on steps per `joiner_batch` call so one call stays bounded.
    public static let maxBatchSteps = 20

    /// Always listed in the core profile. Picked for the common path; the rest load on demand.
    public static let coreToolNames: Set<String> = [
        "system_status", "wait_for_resources", "notify_user", "ask_user", "page_save",
        "peers_list", "task_claim", "task_complete", "message_send", "lease_acquire", "lease_release",
        "sim_list", "sim_boot", "sim_shutdown", "sim_install", "sim_launch", "sim_screenshot", "xcode_build",
        "ui_tree", "ui_tap", "ui_type", "ui_wait_for", "app_logs",
        "emu_list", "emu_boot", "emu_run_apk", "emu_shutdown", "emu_install", "emu_launch", "emu_screenshot",
        "browser_open", "browser_snapshot", "browser_click", "browser_fill", "browser_screenshot", "browser_console", "preview_verify",
        "cu_apps",
    ]

    public static let help = makeTool(
        helpName, "JoinerCode tool guide", .joiner,
        "Index of every JoinerCode tool and workflow skill. No arguments: groups, tool names and skills. query: search tools by words (\"deep link\", \"console errors\"). tool: full description and parameters of one tool. group: that group's tools with one line each; add load true to add them to your tool list. skill: a workflow guide (joiner-ios-simulator, joiner-browser, ...). Instant, no side effects.",
        [str("query", "Words describing what you want to do."), str("tool", "Exact tool name."),
         str("group", "Group name: system, ios, xcode, mobile, android, browser, appstore, user, coordination, workspace, computer."),
         bool("load", "With group: also add the group's tools to your tool list."), str("skill", "Skill name.")],
        .readOnlyTool, timeout: 10)

    public static let call = makeTool(
        callName, "Run a JoinerCode tool", .joiner,
        "Runs any JoinerCode tool by name, including ones not in your tool list. Look the tool up with joiner_help first to get its parameters. Arguments are validated the same way as a direct call.",
        [str("tool", "Tool name, such as sim_open_url.", req: true),
         prop("object", "arguments", "The tool's arguments as an object.", req: false)],
        .mutating, timeout: 3700)

    public static let batch = makeTool(
        batchName, "Run a pipeline or parallel fan-out of JoinerCode tools in one turn", .joiner,
        "Runs up to 20 JoinerCode tools in a single call, eliminating model round-trips for multi-step device, browser or build workflows. Set parallel: true for concurrent read-only probes. In sequential mode, string arguments may reference prior outputs with $prev, $prev.json.<path>, $step.<aliasOrIndex> or $step.<aliasOrIndex>.json.<path> (e.g. $step.sims.json.simulators[0].udid). Default output mode 'summary' keeps intermediate noise out of context.",
        [prop("array", "steps", "Ordered list of tool calls: each object has 'tool' (string), optional 'arguments' (object) and optional 'as' (short name for $step.<name>).", req: true,
              extra: ["items": obj([
                  str("tool", "Tool name to invoke.", req: true),
                  prop("object", "arguments", "Tool arguments object.", req: false),
                  str("as", "Optional step alias for later $step.<as> references."),
              ])]),
         bool("parallel", "Run all steps concurrently instead of sequentially. Ideal for read-only probes (system_status, sim_list, peers_list, changes_list). Default false."),
         bool("stopOnError", "In sequential mode, stop on the first failing step. Default true."),
         str("output", "What to return: 'summary' (default: brief earlier steps + full final step), 'last' (final step only) or 'all' (every step in full).", oneOf: ["summary", "last", "all"])],
        .mutating, timeout: 3700)

    // MARK: Rendering

    static func firstSentence(_ s: String, max: Int = 140) -> String {
        var out = s
        if let r = s.range(of: ". ") { out = String(s[..<r.lowerBound]) + "." }
        if out.count > max { out = String(out.prefix(max - 1)) + "\u{2026}" }
        return out
    }

    /// `name(a: string, b?: integer, c?: on|off)`; optional parameters get a question mark.
    public static func signature(_ t: ToolDefinition) -> String {
        let props = t.inputSchema["properties"]?.objectValue ?? [:]
        let required = Set(t.inputSchema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        let ordered = props.keys.sorted { (required.contains($0) ? 0 : 1, $0) < (required.contains($1) ? 0 : 1, $1) }
        let parts = ordered.map { k -> String in
            let p = props[k]
            let type = p?["enum"]?.arrayValue.map { $0.compactMap(\.stringValue).joined(separator: "|") } ?? p?["type"]?.stringValue ?? "any"
            return "\(k)\(required.contains(k) ? "" : "?"): \(type)"
        }
        return "\(t.name)(\(parts.joined(separator: ", ")))"
    }

    static func detail(_ t: ToolDefinition) -> String {
        var lines = [signature(t), t.description]
        let props = t.inputSchema["properties"]?.objectValue ?? [:]
        for k in props.keys.sorted() {
            if let d = props[k]?["description"]?.stringValue { lines.append("- \(k): \(d)") }
        }
        return lines.joined(separator: "\n")
    }

    static func index(tools: [ToolDefinition], listed: Set<String>, skills: [Skill], host: HostCapabilities) -> String {
        var out = ["JoinerCode tools by group. Names marked * are not in your tool list: run any tool with joiner_call or chain multiple steps in one turn with joiner_batch (prefer those over load: true to keep prompt caching intact)."]
        for g in ToolGroup.allCases {
            let ts = tools.filter { $0.group == g && $0.name != helpName && $0.name != callName && $0.name != batchName }
            guard !ts.isEmpty else { continue }
            let names = ts.map { listed.contains($0.name) ? $0.name : $0.name + "*" }.joined(separator: ", ")
            out.append("\n[\(g.helpName)] \(g.blurb)\n  \(names)")
        }
        if !skills.isEmpty {
            out.append("\nSkills (workflow guides, read with joiner_help {skill}):")
            for s in skills { out.append("  \(s.name): \(firstSentence(s.description, max: 110))") }
        }
        if !host.summary.isEmpty { out.append("\n" + host.summary) }
        return out.joined(separator: "\n")
    }

    /// Ranks tools by how many query words hit the name (weighted) and description.
    static func search(_ query: String, in tools: [ToolDefinition], limit: Int = 8) -> [ToolDefinition] {
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 1 }
        guard !words.isEmpty else { return [] }
        let scored = tools.compactMap { t -> (ToolDefinition, Int)? in
            let name = t.name.lowercased().replacingOccurrences(of: "_", with: " ")
            let desc = (t.title + " " + t.description).lowercased()
            var score = 0
            for w in words {
                if name.contains(w) { score += 3 }
                if desc.contains(w) { score += 1 }
            }
            return score > 0 ? (t, score) : nil
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    /// Closest tool names to a mistyped one: shared words first, then edit distance.
    public static func suggestions(for name: String, in tools: [ToolDefinition], limit: Int = 3) -> [String] {
        let target = name.lowercased()
        let parts = Set(target.split(separator: "_").map(String.init))
        let ranked = tools.map { t -> (String, Int) in
            let shared = parts.intersection(t.name.split(separator: "_").map(String.init)).count
            return (t.name, editDistance(target, t.name) - shared * 3)
        }
        return ranked.sorted { ($0.1, $0.0) < ($1.1, $1.0) }.prefix(limit).map(\.0)
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    /// The `instructions` string returned by `initialize`. Short: harnesses put it in the system prompt.
    static func instructions(profile: ToolProfile, tools: [ToolDefinition], skills: [Skill], host: HostCapabilities) -> String {
        let groups = ToolGroup.allCases.filter { g in tools.contains { $0.group == g } && g != .joiner }.map(\.helpName)
        var s = "JoinerCode tools for this Mac (groups: \(groups.joined(separator: ", "))). Several agents share the machine: call system_status before builds, simulator or emulator boots and encodes, and follow its verdict."
        switch profile {
        case .nano:
            s += " Frozen minimal tool surface: use joiner_help to search tools, joiner_call to run one, and joiner_batch to chain multi-step device/browser flows in one turn."
        case .core:
            s += " Only the common tools are listed. joiner_help indexes and searches all of them; joiner_call runs any tool by name; joiner_batch chains multi-step flows in one turn."
        case .full:
            s += " joiner_help indexes and searches every tool; joiner_batch chains multi-step flows in one turn."
        }
        if !skills.isEmpty {
            s += " Workflow skills: " + skills.map(\.name).joined(separator: ", ") + " (read with joiner_help {skill})."
        }
        s += " Prefer accessibility trees (ui_tree, browser_snapshot) over screenshots for reading screens."
        s += " When the user asks for an HTML page, report or artifact, write the file and call page_save so they can open it on their phone."
        if !host.summary.isEmpty { s += " " + host.summary }
        return s
    }
}
