import Foundation
import ServiceManagement

/// Start at login. Two parts:
/// - `joinerd` as a per-user launchd agent (~/Library/LaunchAgents), so the daemon and its embedded
///   Tailscale node come up at login without the window, and launchd restarts it if it crashes.
/// - The app itself as a login item (`SMAppService.mainApp`).
/// On by default. A plain plist is used for the daemon instead of `SMAppService.agent` because the app
/// is ad hoc signed: every rebuild changes its signature, which would invalidate a signature-keyed item.
enum LoginItems {
    static let defaultsKey = "startAtLogin"
    static let label = "com.joinercode.joinerd"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents/\(label).plist")
    }

    private static var domain: String { "gui/\(getuid())" }

    /// Brings the system in line with the setting. Called at launch and when the switch changes.
    /// Never touches a running daemon: a new agent only takes over at the next login or restart.
    static func apply(enabled: Bool = isEnabled) {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }   // not from SwiftPM test runs
        UserDefaults.standard.set(enabled, forKey: defaultsKey)
        if enabled {
            installAgent()
            if SMAppService.mainApp.status != .enabled { try? SMAppService.mainApp.register() }
        } else {
            removeAgent()
            if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        }
    }

    /// True when launchd knows the daemon agent.
    static var agentLoaded: Bool { launchctl(["print", "\(domain)/\(label)"]) == 0 }

    /// Starts the daemon through launchd, so it is supervised. False when the agent isn't installed.
    /// Installs the agent first when needed (the first run, or after it was booted out), so even the
    /// first daemon of a session is supervised.
    static func kickstartDaemon() -> Bool {
        guard isEnabled, Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        installAgent()
        guard agentLoaded else { return false }
        return launchctl(["kickstart", "\(domain)/\(label)"]) == 0
    }

    static func agentPlist(daemonPath: String, logPath: String) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [daemonPath],
            "RunAtLoad": true,
            // Restart after a crash; a clean exit (quit, update, a second copy finding the first) stays down.
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 5,
            // Not Interactive: that turns off timer coalescing, and the embedded Tailscale node's Go
            // timers then cost about 25 times more idle CPU (measured 0.45 s vs 0.02 s a minute).
            "ProcessType": "Standard",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": logPath,
            // Its own file: the embedded Tailscale node and the runtime write there, not the app log.
            "StandardErrorPath": (logPath as NSString).deletingPathExtension + ".stderr.log",
            "EnvironmentVariables": DaemonLauncher.daemonEnvironment(base: [:]),
        ]
    }

    private static func installAgent() {
        guard let daemon = DaemonLauncher.daemonPath(), daemon.contains(".app/") else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createDirectory(at: DaemonLauncher.logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = agentPlist(daemonPath: daemon, logPath: DaemonLauncher.logURL.path)
        let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let changed = data != nil && (try? Data(contentsOf: plistURL)) != data
        // A changed plist (the app moved, new settings) takes effect at the next login or daemon start
        // through launchd. Never bootout here: that would stop the running daemon and its agents.
        if changed, let data { try? data.write(to: plistURL, options: .atomic) }
        if !agentLoaded { launchctl(["bootstrap", domain, plistURL.path]) }
    }

    private static func removeAgent() {
        // bootout would stop the running daemon and its agents. Deleting the plist is enough: launchd
        // forgets the job at logout and nothing starts at the next login.
        try? FileManager.default.removeItem(at: plistURL)
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
