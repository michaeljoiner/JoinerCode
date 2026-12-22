import Foundation

/// What macOS lets the daemon do without asking. Agents run under joinerd, so macOS asks on joinerd's
/// behalf the first time one touches Desktop, Documents, Downloads, another app's data or a removable
/// volume. Full Disk Access granted to joinerd once covers all of those. Sent to the Mac app only
/// (`ServerEvent.daemonAccess`), never to phones.
public struct DaemonAccess: Codable, Sendable, Hashable {
    public var fullDiskAccess: Bool
    /// The daemon binary, to add under Full Disk Access.
    public var executablePath: String

    public init(fullDiskAccess: Bool, executablePath: String) {
        self.fullDiskAccess = fullDiskAccess; self.executablePath = executablePath
    }

    /// What to drag into a Privacy & Security list: the helper app around joinerd
    /// (`Contents/Helpers/JoinerCode Agents.app`) when it has one, else the binary itself.
    public var grantPath: String { Self.bundlePath(of: executablePath) ?? executablePath }

    /// `/x/JoinerCode Agents.app` for `/x/JoinerCode Agents.app/Contents/MacOS/joinerd`; nil outside an app bundle.
    public static func bundlePath(of executable: String) -> String? {
        guard let r = executable.range(of: ".app/Contents/MacOS/", options: .backwards) else { return nil }
        return String(executable[..<r.lowerBound]) + ".app"
    }

    /// The name macOS shows for joinerd in Privacy & Security. System Settings shows a helper app's
    /// folder name, not its Info.plist name, so the folder is named this too (`JoinerCode Agents.app`).
    public static let displayName = "JoinerCode Agents"

    /// What System Settings > Privacy & Security calls its lists on this Mac. macOS 27 renamed
    /// Accessibility to Device Control and Data Access; Screen Recording has read
    /// "Screen & System Audio Recording" since macOS 15. `Short` names fit on a button.
    public enum Panes {
        static var renamed: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 }
        public static var control: String { renamed ? "Device Control and Data Access" : "Accessibility" }
        public static var controlShort: String { renamed ? "Device Control" : "Accessibility" }
        public static let screen = "Screen & System Audio Recording"
        public static let screenShort = "Screen Recording"
    }

    /// Deep link to the Full Disk Access pane.
    public static let fullDiskAccessURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
}
