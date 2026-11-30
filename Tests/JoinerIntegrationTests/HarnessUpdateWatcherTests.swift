import Foundation
import Testing
import JoinerProtocol
import JoinerHarness
@testable import JoinerIntegration

@Suite struct HarnessUpdateWatcherTests {
    /// A fake self-updating CLI: `bin/claude` links into `versions/<v>`, like Claude's native installer.
    @Test func swappedLinkPublishesTheNewVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "huw-\(UUID().uuidString)")
        let bin = root.appending(path: "bin"), versions = root.appending(path: "versions")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
        func install(_ v: String) throws -> URL {
            let exe = versions.appending(path: v)
            try "#!/bin/sh\necho \(v) (Claude Code)\n".write(to: exe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            return exe
        }
        let link = bin.appending(path: "claude")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try install("2.1.0"))

        let registry = HarnessRegistry(paths: HarnessPaths(supportRoot: root.appending(path: "support")), searchDirs: [bin.path])
        #expect(await registry.detectVersion("claude") == "2.1.0")

        let published = Published()
        let watcher = HarnessUpdateWatcher(registry: registry) { infos in
            published.set(infos.first { $0.id == "claude" }?.installedVersion)
        }
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        // The installer swaps the link to the new version.
        let next = try install("2.1.3")
        let tmp = bin.appending(path: ".claude.tmp")
        try FileManager.default.createSymbolicLink(at: tmp, withDestinationURL: next)
        _ = rename(tmp.path, link.path)

        for _ in 0..<80 where published.value == nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(published.value == "2.1.3")
    }
}

private final class Published: @unchecked Sendable {
    private let lock = NSLock()
    private var v: String?
    var value: String? { lock.lock(); defer { lock.unlock() }; return v }
    func set(_ x: String?) { lock.lock(); v = x; lock.unlock() }
}
