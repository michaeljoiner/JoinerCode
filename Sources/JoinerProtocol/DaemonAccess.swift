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

    /// Deep link to the Full Disk Access pane.
    public static let fullDiskAccessURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
}
