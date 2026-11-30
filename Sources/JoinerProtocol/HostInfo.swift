import Foundation

/// What kind of computer a daemon runs on, sent as `FullState.host` so a phone paired with several
/// computers can label each one. Nil from older daemons, which are all Macs.
public struct HostInfo: Codable, Sendable, Hashable {
    /// `HostInfo.mac`, `.windows` or `.linux`. A plain string so a newer value still decodes.
    public var os: String
    /// "26.1", "10.0.26100".
    public var osVersion: String?
    /// The computer's name as its owner sees it ("Mac mini", "STUDIO-PC").
    public var name: String
    /// "arm64", "x86_64".
    public var arch: String?

    public static let mac = "mac"
    public static let windows = "windows"
    public static let linux = "linux"

    public init(os: String, osVersion: String? = nil, name: String, arch: String? = nil) {
        self.os = os; self.osVersion = osVersion; self.name = name; self.arch = arch
    }
}
