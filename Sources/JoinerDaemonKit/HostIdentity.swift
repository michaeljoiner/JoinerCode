import Foundation
import SystemConfiguration
import JoinerProtocol

/// What this Mac reports as `FullState.host`. Worked out once: the computer name comes from System
/// Settings > General > Sharing, without a DNS lookup.
enum HostIdentity {
    static let current: HostInfo = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let version = v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?).flatMap { $0.isEmpty ? nil : $0 } ?? "Mac"
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return HostInfo(os: HostInfo.mac, osVersion: version, name: name, arch: arch)
    }()
}
