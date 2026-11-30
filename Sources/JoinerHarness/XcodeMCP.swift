import Foundation
import Synchronization
import JoinerProtocol

/// Apple's Xcode MCP server (Xcode 27 and later). `mcpbridge` is the stdio bridge an agent runs;
/// `mcp-server` manages the headless server, which builds, tests, renders previews and drives the
/// Simulator without the Xcode window. Claude sessions in Apple projects get it as a second MCP
/// server named "xcode" once the owner has turned headless mode on (`sudo xcrun mcp-server enable`).
///
/// Xcode grants access per agent signature (Claude Code's, since Claude spawns the bridge itself, so
/// one approval covers every session) and per folder (`sudo xcrun mcp-server allow-folder <root>`).
///
/// Its build, test and run tools start xcodebuild work outside JoinerCode's heavy-job slot, so their
/// PreToolUse hook is synchronous and the daemon holds them until the slot is free, as it does for a
/// Bash `xcodebuild` (`heavyCommand(forTool:)`).
public enum XcodeMCP {
    public static let serverName = "xcode"
    public static let toolPrefix = "mcp__\(serverName)__"

    /// Tools that compile (and some then run) the app: they take the build slot. Names from Xcode 27.1's
    /// tool list. Reading, issues (XcodeRefreshCodeIssuesInFile), docs, logs and device input stay ungated.
    public static let buildTools: [String] = [
        "BuildProject", "RunProject", "RunAllTests", "RunSomeTests", "RenderPreview", "RunCodeSnippet",
        "DeviceInteractionInstallAndRun",
    ]

    /// Tools that may boot a simulator: they take a device lease, so the device cap holds.
    public static let deviceTools: [String] = [
        "DeviceInteractionStartSession", "DeviceInteractionStartWorkspaceSession", "RunProject",
    ]

    /// Tools whose end frees the device lease a device session or run took.
    public static let deviceEndTools: [String] = ["DeviceInteractionEndSession", "StopProject"]

    /// Every tool whose PreToolUse hook is synchronous so the daemon can hold it.
    public static let heavyTools: [String] = buildTools + deviceTools.filter { !buildTools.contains($0) }

    /// First line of a gated command that asks for a device lease; the rest of the line names the device
    /// (empty for Xcode's current run destination). A shell comment, so no real command looks like it.
    static let deviceMarker = "#xcode-device "

    /// What the daemon's gate sees for a gated tool: a device line (`deviceRequest(in:)`) for tools that
    /// may boot a simulator, then "xcodebuild build (Xcode MCP BuildProject)" for tools that build, which
    /// the heavy-job classifier counts. Nil for any other tool, and for a device session start that only
    /// lists targets (an empty deviceIdentifier).
    public static func heavyCommand(forTool name: String, input: [String: Any]? = nil) -> String? {
        guard name.hasPrefix(toolPrefix) else { return nil }
        let tool = String(name.dropFirst(toolPrefix.count))
        var lines: [String] = []
        if deviceTools.contains(tool) {
            let device = (input?["deviceIdentifier"] as? String)?
                .components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            // An empty string (not a missing one) asks Xcode for the list of targets; nothing boots.
            if !(tool != "RunProject" && device?.isEmpty == true) { lines.append(deviceMarker + (device ?? "")) }
        }
        if buildTools.contains(tool) {
            lines.append("xcodebuild \(tool.contains("Test") ? "test" : "build") (Xcode MCP \(tool))")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The device a gated command asks a lease for ("" for Xcode's current run destination), or nil.
    public static func deviceRequest(in command: String) -> String? {
        guard command.hasPrefix(deviceMarker) else { return nil }
        let line = command.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return String(line.dropFirst(deviceMarker.count)).trimmingCharacters(in: .whitespaces)
    }

    /// Whether `tool` (a full `mcp__xcode__` name) ends a device session or run.
    public static func endsDeviceUse(_ tool: String) -> Bool {
        tool.hasPrefix(toolPrefix) && deviceEndTools.contains(String(tool.dropFirst(toolPrefix.count)))
    }

    /// Whether `tool` (a full name) started a device session or run.
    public static func startsDeviceUse(_ tool: String) -> Bool {
        tool.hasPrefix(toolPrefix) && deviceTools.contains(String(tool.dropFirst(toolPrefix.count)))
    }

    /// Projects whose agents get the server: Apple platforms, or a project that uses the iOS Simulator.
    public static func wanted(project: Project, session: Session) -> Bool {
        [.ios, .mac, .iosAndAndroid].contains(project.kind) || session.tools.contains(.iosSimulator)
            || project.defaultTools.contains(.iosSimulator)
    }

    public struct Availability: Sendable, Equatable {
        public var bridgePath: String
        public var developerDir: String
    }

    /// Where the bridge is, when the selected Xcode has one and headless mode is on. Checked at most
    /// once every few minutes (`mcp-server status` is a process launch).
    public static func availability(now: Date = Date()) -> Availability? {
        if let c = cache.withLock({ $0 }), now < c.until { return c.value }
        let value = probe()
        cache.withLock { $0 = (value, now.addingTimeInterval(value == nil ? 60 : 300)) }
        return value
    }

    /// Forgets the last check (the owner just turned headless mode on).
    public static func invalidate() { cache.withLock { $0 = nil } }

    private static let cache = Mutex<(value: Availability?, until: Date)?>(nil)

    static func probe() -> Availability? {
        let dev = developerDir()
        let bin = dev + "/usr/bin"
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bin + "/mcpbridge"), fm.isExecutableFile(atPath: bin + "/mcp-server") else { return nil }
        let r = ProcessRunner.runSync(bin + "/mcp-server", ["status"], env: ["DEVELOPER_DIR": dev], timeout: 3)
        guard !r.timedOut, r.status == 0, headlessEnabled(statusOutput: r.output) else { return nil }
        return Availability(bridgePath: bin + "/mcpbridge", developerDir: dev)
    }

    /// `DEVELOPER_DIR`, else the folder `xcode-select` points at (read from its link, no process).
    static func developerDir(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let d = environment["DEVELOPER_DIR"], !d.isEmpty { return d }
        if let d = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") { return d }
        return "/Applications/Xcode.app/Contents/Developer"
    }

    /// `mcp-server status` prints "Permission: enabled" (or "disabled") first.
    static func headlessEnabled(statusOutput: String) -> Bool {
        statusOutput.split(separator: "\n").contains { line in
            let l = line.trimmingCharacters(in: .whitespaces).lowercased()
            return l.hasPrefix("permission:") && l.contains("enabled") && !l.contains("disabled")
        }
    }

    /// The `mcpServers` entry. Claude starts the bridge itself, so Xcode records Claude Code's signature.
    static func serverEntry(_ a: Availability) -> [String: Any] {
        ["type": "stdio", "command": a.bridgePath, "args": [String](), "env": ["DEVELOPER_DIR": a.developerDir]]
    }

    /// One line for the session's instructions while the server is attached.
    public static let instructions = """
        Xcode's MCP tools (server "xcode") are attached. Compile errors: XcodeRefreshCodeIssuesInFile \
        (seconds, no build, no slot). API questions: DocumentationSearch. How SwiftUI looks: RenderPreview. \
        Builds, tests and runs take the build slot as before. End a device session with \
        DeviceInteractionEndSession.
        """
}
