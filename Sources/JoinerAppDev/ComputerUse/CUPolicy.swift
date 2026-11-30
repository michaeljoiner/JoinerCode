import Foundation

/// Which apps agents may drive with the `cu_` tools, and which ones carry a warning on the approval card.
///
/// The warning tiers follow Anthropic's computer-use docs (code.claude.com/docs/en/computer-use: "Equivalent
/// to shell access", "Can read or write any file", "Can change system settings"); the table is our own.
public enum CUPolicy {
    /// What approving an app hands the agent beyond the app itself.
    public enum Sentinel: String, Sendable, Hashable {
        case shell, files, settings, secrets

        public var warning: String {
            switch self {
            case .shell: return "Equivalent to shell access: the agent could run any command."
            case .files: return "Can read, move or delete any file."
            case .settings: return "Can change system settings, privacy grants included."
            case .secrets: return "Holds passwords and keys: the agent could read or copy them."
            }
        }
    }

    /// Never driven: JoinerCode itself (an agent could approve its own cards or stop other agents) and joinerd.
    public static let refusedBundleIDs: Set<String> = ["com.joinercode.mac", "com.joinercode.joinerd"]

    static let sentinels: [String: Sentinel] = [
        // Terminals and IDEs.
        "com.apple.Terminal": .shell, "com.googlecode.iterm2": .shell, "com.mitchellh.ghostty": .shell,
        "dev.warp.Warp-Stable": .shell, "net.kovidgoyal.kitty": .shell, "io.alacritty": .shell,
        "com.github.wez.wezterm": .shell, "co.zeit.hyper": .shell, "com.microsoft.VSCode": .shell,
        "com.todesktop.230313mzl4w4u92": .shell, "com.apple.dt.Xcode": .shell, "dev.zed.Zed": .shell,
        "com.apple.ScriptEditor2": .shell, "com.apple.Automator": .shell, "com.apple.shortcuts": .shell,
        // Files.
        "com.apple.finder": .files,
        // System settings.
        "com.apple.systempreferences": .settings, "com.apple.Settings": .settings,
        // Secrets.
        "com.apple.keychainaccess": .secrets, "com.apple.Passwords": .secrets,
        "com.1password.1password": .secrets, "com.agilebits.onepassword7": .secrets,
        "com.bitwarden.desktop": .secrets, "com.lastpass.LastPass": .secrets, "in.sinew.Enpass-Desktop": .secrets,
        "com.dashlane.dashlanephonefinal": .secrets, "org.keepassxc.keepassxc": .secrets,
    ]

    /// The warning tier for an app, nil for an ordinary app.
    public static func sentinel(bundleID: String?) -> Sentinel? {
        guard let id = bundleID else { return nil }
        if let s = sentinels[id] { return s }
        let lower = id.lowercased()
        if lower.contains("1password") || lower.contains("bitwarden") || lower.contains("keepass") { return .secrets }
        if lower.contains("terminal") || lower.hasSuffix(".iterm2") { return .shell }
        return nil
    }

    /// Why an app can't be driven at all, nil when it can.
    public static func refusal(bundleID: String?, pid: Int32, ownPID: Int32 = getpid()) -> String? {
        if pid == ownPID { return "JoinerCode's own processes can't be controlled by agents." }
        if let id = bundleID, refusedBundleIDs.contains(id) || id.hasPrefix("com.joinercode.") {
            return "JoinerCode can't be controlled by agents: an agent could answer its own approval cards."
        }
        return nil
    }
}
