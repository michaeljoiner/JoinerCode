import Foundation
import GhosttyKit

/// Which Ghostty engine this build embeds, for Settings and About and for bug reports.
///
/// The engine version comes from the linked library itself (`ghostty_info`), so it always tells
/// the truth about the binary; the package version is the libghostty-spm release it came from.
public struct GhosttyBuildInfo: Sendable, Hashable {
    /// libghostty's own version, `1.4.0` for a tagged release, `1.3.2-HEAD+1e9e14af5` for a build from upstream main.
    public let engineVersion: String
    /// The upstream Ghostty commit in `engineVersion` (the part after `+`), if there is one.
    public let engineCommit: String?
    /// `ReleaseFast`, `ReleaseSafe`, `ReleaseSmall` or `Debug`.
    public let buildMode: String
    /// The libghostty-spm release (`GhosttyPin`), e.g. `2.2.2026102101`.
    public let packageVersion: String

    public static let current: GhosttyBuildInfo = {
        let info = ghostty_info()
        var version = ""
        if let ptr = info.version, info.version_len > 0 {
            let bytes = UnsafeRawBufferPointer(start: ptr, count: Int(info.version_len))
            version = String(decoding: bytes, as: UTF8.self)
        }
        return GhosttyBuildInfo(engineVersion: version, buildMode: modeName(info.build_mode),
                                packageVersion: GhosttyPin.packageVersion)
    }()

    init(engineVersion: String, buildMode: String, packageVersion: String) {
        self.engineVersion = engineVersion
        self.buildMode = buildMode
        self.packageVersion = packageVersion
        let commit = engineVersion.split(separator: "+", maxSplits: 1).dropFirst().first.map(String.init)
        self.engineCommit = commit.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// One line for About and bug reports: `Ghostty 1.4.0 (local build, libghostty-spm 2.2.2026102101 wrapper)`
    /// or, with the package's prebuilt engine, `Ghostty 1.3.2-HEAD+1e9e14af5 (libghostty-spm 2.2.2026102101)`.
    public var summary: String {
        let v = engineVersion.isEmpty ? "unknown" : engineVersion
        return GhosttyPin.engineRef.isEmpty ? "Ghostty \(v) (libghostty-spm \(packageVersion))"
                                            : "Ghostty \(v) (local build, libghostty-spm \(packageVersion) wrapper)"
    }

    /// The upstream commit page, for a link next to the version.
    public var engineCommitURL: URL? {
        engineCommit.flatMap { URL(string: "https://github.com/ghostty-org/ghostty/commit/\($0)") }
    }

    /// False when a libghostty-spm update moved the private state that ⌘-click on a plain word
    /// reads. Links Ghostty itself detects keep working either way.
    @MainActor public static var privateSurfaceAccessIntact: Bool { LinkClickView.privateLayoutIntact }

    private static func modeName(_ mode: ghostty_build_mode_e) -> String {
        switch mode {
        case GHOSTTY_BUILD_MODE_DEBUG: "Debug"
        case GHOSTTY_BUILD_MODE_RELEASE_SAFE: "ReleaseSafe"
        case GHOSTTY_BUILD_MODE_RELEASE_FAST: "ReleaseFast"
        case GHOSTTY_BUILD_MODE_RELEASE_SMALL: "ReleaseSmall"
        default: "unknown"
        }
    }
}
