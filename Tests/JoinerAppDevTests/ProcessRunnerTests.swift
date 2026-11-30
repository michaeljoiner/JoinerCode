import Foundation
import Testing
@testable import JoinerAppDev

@Suite struct ProcessRunnerTests {
    @Test func runsAndCapturesOutput() async throws {
        let r = try await ProcessRunner().run(CommandSpec("/bin/echo", ["hi"]))
        #expect(r.exitCode == 0 && r.out == "hi\n")
    }

    @Test func timeoutKillsProcess() async throws {
        let r = try await ProcessRunner().run(CommandSpec("/bin/sleep", ["30"], timeout: 0.3))
        #expect(r.timedOut)
    }

    @Test func missingToolHasHint() async {
        do { _ = try await ProcessRunner().run(CommandSpec("axe-does-not-exist-xyz", [])); Issue.record("expected throw") }
        catch { #expect("\(error)".contains("not found")) }
    }

    @Test func streamsLines() async throws {
        var lines: [String] = []
        for try await l in ProcessRunner().stream(CommandSpec("/bin/sh", ["-c", "echo a; echo b"])) { lines.append(l) }
        #expect(lines == ["a", "b"])
    }

    @Test func interruptFinishesProcess() async throws {
        let h = try await ProcessRunner().start(CommandSpec("/bin/sleep", ["30"], timeout: nil))
        h.interrupt()
        let r = await h.wait()
        #expect(r.exitCode != 0)
    }

    /// Read-only: lists simulators on this machine. Skipped when Xcode is absent.
    @Test func realSimctlListParses() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun") else { return }
        let l = try await Simctl(gate: OpenGate()).list()
        #expect(!l.deviceTypes.isEmpty)
    }
}

@Suite struct DeveloperDirTests {
    @Test func picksNewestReleaseXcode() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "devdir-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func xcode(_ name: String, _ version: String, tool: Bool = true) throws {
            let contents = root.appending(path: "\(name).app/Contents")
            try FileManager.default.createDirectory(at: contents.appending(path: "Developer/usr/bin"), withIntermediateDirectories: true)
            try (["CFBundleShortVersionString": version] as NSDictionary).write(to: contents.appending(path: "Info.plist"))
            if tool { FileManager.default.createFile(atPath: contents.appending(path: "Developer/usr/bin/xcodebuild").path, contents: Data()) }
        }
        try xcode("Xcode", "26.6")
        try xcode("Xcode-27-beta", "27.1")
        try xcode("Xcode-27.1", "27.1")
        try xcode("Xcode-28", "28.0", tool: false)   // incomplete install is skipped
        #expect(DeveloperDir.pick(from: root.path) == root.path + "/Xcode-27.1.app/Contents/Developer")
        #expect(DeveloperDir.pick(from: root.appending(path: "missing").path) == nil)
    }
}
