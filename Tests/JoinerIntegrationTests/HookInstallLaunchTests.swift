import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness
@testable import JoinerIntegration

/// Sessions get the daemon's own copy of `joiner` in their hooks, status line, MCP command and
/// environment, and a resume rewrites the settings with it even after the bundle's copy is gone.
struct HookInstallLaunchTests {
    @Test func launchesAndResumesPointAtTheInstalledCopy() throws {
        let root = try tempDir("jhi")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appending(path: "bin")
        let helpers = root.appending(path: "build/App.app/Contents/Helpers")
        for d in [bin, helpers] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        for (url, body) in [(bin.appending(path: "claude"), "exit 0"), (helpers.appending(path: "joiner"), "exit 0")] {
            try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            chmod(url.path, 0o755)
        }
        let support = root.appending(path: "support")
        let registry = HarnessRegistry(paths: HarnessPaths(supportRoot: support), searchDirs: [bin.path], loadUserManifests: false)
        let installer = JoinerCLIInstaller(source: helpers.appending(path: "joiner").path,
                                           binDir: JoinerCLIInstaller.defaultBinDir(supportRoot: support))
        let launcher = HarnessSessionLauncher(registry: registry, daemon: DaemonHandle(), cliInstaller: installer,
                                              userStatusLine: { nil })
        let project = Project(name: "P", kind: .other, rootPath: root.path)
        let session = Session(id: "sess-i", projectID: project.id, harnessID: "claude", title: "t", cwd: root.path,
                              role: .coordinator)
        let installed = installer.destination.path

        func check(_ spec: JoinerDaemonKit.LaunchSpec) throws {
            #expect(spec.environment["JOINER_CLI"] == installed)
            let a = spec.arguments
            let settingsPath = try #require(a.firstIndex(of: "--settings").map { a[$0 + 1] })
            let text = try String(contentsOfFile: settingsPath, encoding: .utf8)
            #expect(!text.contains("build/App.app"))
            let settings = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let pre = try #require((settings["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
            let gated = try #require(pre.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }.first { $0["async"] == nil }?["command"] as? String)
            #expect(gated.hasPrefix("[ -x '\(installed)' ] || {"))
            #expect(gated.hasSuffix("exec '\(installed)' hook PreToolUse --session 'sess-i' --coordinator"))
            let mcpPath = try #require(a.firstIndex(of: "--mcp-config").map { a[$0 + 1] })
            let mcp = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: mcpPath))) as? [String: Any])
            #expect(((mcp["mcpServers"] as? [String: Any])?["joiner"] as? [String: Any])?["command"] as? String == installed)
        }

        try check(launcher.launchSpec(session: session, project: project, account: nil, initialPrompt: "go"))
        try FileManager.default.removeItem(at: root.appending(path: "build"))   // the cleanup that broke hooks
        try check(launcher.launchSpec(session: session, project: project, account: nil, initialPrompt: nil,
                                      options: LaunchOptions(resumeSessionID: "conv-1")))
        #expect(FileManager.default.isExecutableFile(atPath: installed))
    }
}
