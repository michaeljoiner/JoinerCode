import Foundation
import JoinerProtocol
@testable import JoinerWorkspace

/// Runs the real git for repo tests (local only), but never gh.
let realRunner = ProcessShellRunner(pathProvider: { "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" })

struct FakeRunner: ShellRunner {
    var handler: @Sendable (String, [String]) -> ShellResult
    func run(_ executable: String, _ arguments: [String], cwd: String?, stdin: Data?, timeout: TimeInterval) async throws -> ShellResult {
        handler(executable, arguments)
    }
}

func tempDir(_ name: String = "jw") -> String {
    let p = NSTemporaryDirectory() + "\(name)-\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
    return p.withCString { String(cString: realpath($0, nil) ?? strdup($0)) }
}

func write(_ path: String, _ text: String) {
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try? text.write(toFile: path, atomically: true, encoding: .utf8)
}

@discardableResult
func sh(_ cwd: String, _ args: String...) async -> String {
    let r = try? await realRunner.run("git", args, cwd: cwd)
    return r?.out ?? ""
}

func makeRepo() async -> String {
    let dir = tempDir("repo")
    await sh(dir, "init", "-q", "-b", "main")
    await sh(dir, "config", "user.email", "t@t.t")
    await sh(dir, "config", "user.name", "T")
    await sh(dir, "config", "commit.gpgsign", "false")
    write(dir + "/a.txt", "one\ntwo\n")
    write(dir + "/.gitignore", ".env\nnode_modules/\nCLAUDE.local.md.bak\n")
    await sh(dir, "add", ".")
    await sh(dir, "commit", "-q", "-m", "init")
    return dir
}

func project(_ root: String) -> Project { Project(name: "p", kind: .other, rootPath: root) }
