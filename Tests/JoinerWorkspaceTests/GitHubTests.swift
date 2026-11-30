import Testing
import Foundation
import JoinerProtocol
@testable import JoinerWorkspace

@Suite struct GitHubTests {
    @Test func mapsPR() throws {
        let json = """
        {"number":42,"url":"https://github.com/o/r/pull/42","state":"OPEN","isDraft":false,
         "autoMergeRequest":{"enabledAt":"2026-01-01T00:00:00Z"},
         "statusCheckRollup":[
           {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS"},
           {"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE"},
           {"__typename":"StatusContext","context":"ci/legacy","state":"SUCCESS"},
           {"__typename":"CheckRun","name":"slow","status":"IN_PROGRESS","conclusion":""}]}
        """
        let pr = try #require(GitHubCLI.mapPR(json: json))
        #expect(pr.number == 42 && pr.state == .open && pr.autoMerge)
        #expect(pr.checksTotal == 4 && pr.checksPassed == 2 && pr.failing == ["lint"])
    }

    @Test func draftAndMerged() throws {
        #expect(GitHubCLI.mapPR(json: #"{"number":1,"url":"u","state":"OPEN","isDraft":true,"autoMergeRequest":null,"statusCheckRollup":[]}"#)?.state == .draft)
        #expect(GitHubCLI.mapPR(json: #"{"number":1,"url":"u","state":"MERGED","isDraft":false}"#)?.state == .merged)
        #expect(GitHubCLI.mapPR(json: "not json") == nil)
    }

    @Test func statusNilWhenGhFails() async {
        let missing = GitHubCLI(git: Git(runner: FakeRunner { _, _ in ShellResult(exitCode: 1, out: "", err: "no pull requests found") }))
        #expect(await missing.status(cwd: "/", branch: "b") == nil)
        struct Gone: ShellRunner {
            func run(_ e: String, _ a: [String], cwd: String?, stdin: Data?, timeout: TimeInterval) async throws -> ShellResult { throw WorkspaceError.toolMissing(e) }
        }
        #expect(await GitHubCLI(git: Git(runner: Gone())).status(cwd: "/", branch: "b") == nil)
    }

    @Test func statusViaFake() async {
        let gh = GitHubCLI(git: Git(runner: FakeRunner { exe, args in
            exe == "gh" && args.first == "pr" && args.contains("list")
                ? ShellResult(out: #"[{"number":7,"url":"u","state":"OPEN","isDraft":false}]"#) : ShellResult(exitCode: 1)
        }))
        #expect(await gh.status(cwd: "/", branch: "b")?.number == 7)
    }

    @Test func failingLogTail() async {
        let long = (1...500).map { "line \($0)" }.joined(separator: "\n")
        let gh = GitHubCLI(git: Git(runner: FakeRunner { _, args in
            if args.contains("list") { return ShellResult(out: #"[{"databaseId":9,"conclusion":"success"},{"databaseId":8,"conclusion":"failure"}]"#) }
            if args.contains("--log-failed") && args.contains("8") { return ShellResult(out: long) }
            return ShellResult(exitCode: 1)
        }))
        let log = await gh.failingChecksLog(cwd: "/", branch: "b")
        #expect(log?.hasSuffix("line 500") == true)
        #expect(log?.split(separator: "\n").count == 200)
    }

    @Test func createPushesThenCreates() async throws {
        let calls = CallLog()
        let gh = GitHubCLI(git: Git(runner: FakeRunner { exe, args in
            calls.add(exe + " " + args.prefix(2).joined(separator: " "))
            if exe == "gh" && args.first == "pr" && args[1] == "list" { return ShellResult(out: #"[{"number":3,"url":"u","state":"OPEN"}]"#) }
            return ShellResult()
        }))
        let pr = try await gh.action(cwd: "/", branch: "b", action: .create, title: nil, body: nil)
        #expect(pr?.number == 3)
        #expect(calls.all.first == "git push -u")
        #expect(calls.all.contains("gh pr create"))
    }
}

final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
