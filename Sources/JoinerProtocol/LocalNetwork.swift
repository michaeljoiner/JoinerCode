import Foundation

/// Whether macOS lets the daemon reach devices on the local network (System Settings, Privacy &
/// Security, Local Network). Without it ssh to a phone on the LAN fails with "No route to host" while the
/// router still answers. Sent to the Mac app only (`ServerEvent.localNetwork`), never to phones.
public struct LocalNetworkStatus: Codable, Sendable, Hashable {
    /// True when a connect to the LAN gateway failed the way a permission block fails.
    public var blocked: Bool
    public var checkedAt: Date

    public init(blocked: Bool, checkedAt: Date = .now) { self.blocked = blocked; self.checkedAt = checkedAt }

    /// Deep link to the Local Network pane.
    public static let settingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
}
