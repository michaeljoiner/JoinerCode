import SwiftUI
import AppKit
import JoinerProtocol

/// The owner's capability switches, saved to `<supportRoot>/agent-capabilities.json`, which
/// `JoinerHarness.CapabilitySettings` reads at each launch. Only overrides from each capability's
/// default are stored (`off` for default-on, `on` for default-off). JoinerMacUI doesn't link
/// JoinerHarness, so this mirrors the file format and the ids in `HarnessCapabilities`;
/// `AgentCapabilitiesFileTests` pins both.
struct AgentCapabilitiesFile: Codable, Hashable, Sendable {
    var off: [HarnessID: [String]] = [:]
    var on: [HarnessID: [String]]?
    /// `CapabilitySettings.foregroundFallback`: off unless set.
    var foregroundFallback: Bool?

    func isOn(_ c: AgentCapability) -> Bool {
        if c.defaultOn { return !(off[c.harnessID] ?? []).contains(c.id) }
        return (on?[c.harnessID] ?? []).contains(c.id)
    }

    mutating func set(_ c: AgentCapability, on enabled: Bool) {
        if c.defaultOn {
            var ids = Set(off[c.harnessID] ?? [])
            if enabled { ids.remove(c.id) } else { ids.insert(c.id) }
            off[c.harnessID] = ids.isEmpty ? nil : ids.sorted()
        } else {
            var map = on ?? [:]
            var ids = Set(map[c.harnessID] ?? [])
            if enabled { ids.insert(c.id) } else { ids.remove(c.id) }
            map[c.harnessID] = ids.isEmpty ? nil : ids.sorted()
            on = map.isEmpty ? nil : map
        }
    }

    /// `HarnessPaths.capabilitiesURL`.
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/JoinerCode/agent-capabilities.json")
    }

    static func load(from url: URL = url) -> AgentCapabilitiesFile {
        guard let data = try? Data(contentsOf: url),
              let f = try? JSONDecoder().decode(AgentCapabilitiesFile.self, from: data) else { return AgentCapabilitiesFile() }
        return f
    }

    func write(to url: URL = url) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(self) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// One switch in Settings > Agents. `id` and `harnessID` match `HarnessCapabilities`.
struct AgentCapability: Identifiable, Hashable, Sendable {
    var harnessID: HarnessID
    var id: String
    var title: String
    var subtitle: String
    var defaultOn: Bool = true

    var key: String { "\(harnessID)/\(id)" }

    static let all: [AgentCapability] = [
        AgentCapability(harnessID: "joiner", id: "joinerComputerUse", title: "Computer use (JoinerCode)",
                        subtitle: "Every agent can use Mac apps you approve, in the background: your cursor and the app in front stay yours. One agent per app. Coordinators don't get it."),
        AgentCapability(harnessID: "joiner", id: "nanoMCP", title: "Compact MCP tool list (nano)",
                        subtitle: "Lists only 3 tools (joiner_help, joiner_call, joiner_batch) to cut tool-schema tokens by up to 97% and keep prompt caches warm. All 155 tools stay callable.",
                        defaultOn: false),
        AgentCapability(harnessID: "claude", id: "computerUse", title: "Computer use",
                        subtitle: "Claude's own screen control, which hides your other apps while it works. Pro, Max or Ultra plans only, and only while Computer use (JoinerCode) is off."),
        AgentCapability(harnessID: "claude", id: "chrome", title: "Claude in Chrome",
                        subtitle: "Browser tools through the Claude extension. Without the extension, agents start as usual."),
        AgentCapability(harnessID: "claude", id: "backgroundTasks", title: "Background subagents",
                        subtitle: "A subagent that runs past two minutes moves to the background so the agent keeps working."),
        AgentCapability(harnessID: "codex", id: "webSearch", title: "Web search",
                        subtitle: "Live web search with no prompt for each search."),
        AgentCapability(harnessID: "codex", id: "memories", title: "Memories",
                        subtitle: "Codex keeps notes across sessions."),
        AgentCapability(harnessID: "codex", id: "subagents", title: "Subagents",
                        subtitle: "Codex can start helper agents for parts of a task. Off by default because subagents increase token use on solo tasks.",
                        defaultOn: false),
        AgentCapability(harnessID: "pi", id: "codeModeAndSearch", title: "Code mode and tool search",
                        subtitle: "Pi can call tools from scripts and look up tools it doesn't list up front."),
    ]
}

/// macOS privacy panes for computer use. Agents run under joinerd (a launch agent of its own), so macOS
/// asks about joinerd, not JoinerCode: the panes open with joinerd shown in Finder to drag into the list.
enum ComputerUseAccess {
    static let screenRecordingURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    static let accessibilityURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

    static func open(_ pane: String, daemonPath: String?) {
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
        if let path = daemonPath, FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }
}

/// Settings > Agents: a switch per capability, on unless turned off.
struct AgentCapabilitiesCard: View {
    @Environment(AppModel.self) private var model
    /// Where the switches are saved; tests pass a temporary file.
    private let url: URL
    @State private var file: AgentCapabilitiesFile
    @State private var grants: String?

    init(url: URL = AgentCapabilitiesFile.url) {
        self.url = url
        _file = State(initialValue: AgentCapabilitiesFile.load(from: url))
    }

    var body: some View {
        SettingsCard("Agent capabilities", footer: "Extra abilities JoinerCode turns on for the agents it starts. Coordinators don't get the browser, screen control or subagents. A change applies when an agent next starts or resumes.") {
            ForEach(AgentCapability.all) { c in
                SettingsToggle(title: title(c), subtitle: c.subtitle,
                               isOn: Binding(get: { file.isOn(c) }, set: { on in
                                   file.set(c, on: on)
                                   file.write(to: url)
                               }))
                if c.id == "joinerComputerUse", file.isOn(c) { fallbackRow; permissionsRow }
                if c.id == "computerUse", file.isOn(c), !joinerComputerUseOn { permissionsRow }
            }
        }
        .task { await refreshGrants() }
        // Grants are given in System Settings; look again when the owner comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshGrants() }
        }
    }

    private var joinerComputerUseOn: Bool {
        AgentCapability.all.first { $0.id == "joinerComputerUse" }.map(file.isOn) ?? false
    }

    private var fallbackRow: some View {
        SettingsToggle(title: "Foreground fallback", subtitle: "Lets an agent bring an app forward for one click it can't make in the background, then puts your pointer and front app back. Off keeps agents fully in the background.",
                       isOn: Binding(get: { file.foregroundFallback == true }, set: { on in
                           file.foregroundFallback = on ? true : nil
                           file.write(to: url)
                       }))
    }

    private var permissionsRow: some View {
        let path = model.store.daemonAccess?.executablePath
        return SettingsRow(title: "Screen access for computer use",
                           subtitle: (grants.map { "joinerd now: \($0). " } ?? "")
                               + "Agents run under joinerd, so turn on Accessibility (to act) and Screen Recording (for screenshots) for joinerd once. Claude's own computer use asks the first time too.") {
            HStack(spacing: 8) {
                Button("Screen Recording") { ComputerUseAccess.open(ComputerUseAccess.screenRecordingURL, daemonPath: path) }
                    .settingsButton().help("Open Screen Recording settings and show joinerd in Finder")
                Button("Accessibility") {
                    // joinerd asks macOS itself first, so the list shows the joinerd that is running now.
                    Task {
                        let r = await model.tools.call("cu_status", ["ask": true], timeout: .seconds(10))
                        grants = r.ok ? r.text : grants
                        ComputerUseAccess.open(ComputerUseAccess.accessibilityURL, daemonPath: path)
                    }
                }
                    .settingsButton().help("Open Accessibility settings and show joinerd in Finder")
            }
        }
    }

    /// joinerd's own answer (`cu_status`): only the daemon can tell whether it has the grants.
    private func refreshGrants() async {
        let r = await model.tools.call("cu_status", [:], timeout: .seconds(10))
        grants = r.ok ? r.text : nil
    }

    private func title(_ c: AgentCapability) -> String {
        c.harnessID == "joiner" ? c.title : "\(harnessName(c.harnessID)): \(c.title)"
    }

    private func harnessName(_ id: HarnessID) -> String {
        model.store.harnesses.first { $0.id == id }?.displayName ?? id.capitalized
    }
}
