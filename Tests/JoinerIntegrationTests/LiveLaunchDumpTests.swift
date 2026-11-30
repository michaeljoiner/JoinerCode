import Testing
import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness
@testable import JoinerIntegration

/// Writes the exact argv and environment `HarnessSessionLauncher` builds for every installed harness,
/// so the per-session injection can be checked against the real CLIs by hand. Runs only when
/// `JOINER_LIVE_DUMP=<dir>` is set; `JOINER_LIVE_CLI` names the `joiner` binary to put in the specs.
/// Nothing is written outside that directory.
@Test func dumpLiveLaunchSpecs() throws {
    let env = ProcessInfo.processInfo.environment
    guard let out = env["JOINER_LIVE_DUMP"], !out.isEmpty else { return }
    let root = URL(fileURLWithPath: out)
    let cli = env["JOINER_LIVE_CLI"] ?? "/usr/local/bin/joiner"
    let registry = HarnessRegistry(paths: HarnessPaths(supportRoot: root.appending(path: "support")), loadUserManifests: false)
    let launcher = HarnessSessionLauncher(registry: registry, daemon: DaemonHandle(), joinerCLIPath: cli, userStatusLine: { nil })
    for m in registry.manifests where m.id != "generic" {
        guard registry.resolveExecutable(m.id) != nil else { continue }
        let cwd = root.appending(path: "proj-\(m.id)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let project = Project(id: "live-proj", name: "Live", kind: .other, rootPath: cwd.path)
        let session = Session(id: "live-\(m.id)", projectID: project.id, harnessID: m.id, title: "live",
                              cwd: cwd.path, tools: [.iosSimulator, .browser])
        let spec = try launcher.launchSpec(session: session, project: project, account: nil, initialPrompt: "PROMPT_HERE")
        var resume: [String] = []
        if let r = try? launcher.launchSpec(session: session, project: project, account: nil, initialPrompt: nil,
                                            options: LaunchOptions(resumeSessionID: "CONV_ID")) {
            resume = [r.executable] + r.arguments
        }
        let obj: [String: Any] = ["argv": [spec.executable] + spec.arguments, "env": spec.environment,
                                  "cwd": spec.cwd, "resumeArgv": resume]
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: root.appending(path: "\(m.id).json"))
    }
}
