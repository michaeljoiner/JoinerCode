import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

@Suite struct InstructionHistoryTests {
    func tmp() throws -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory() + "ih-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func writeKeepsReplacedTextNewestFirst() throws {
        let root = try tmp(), hist = try tmp()
        let path = root.appending(path: "AGENTS.md").path
        for text in ["one", "two", "three"] {
            try InstructionWrite.write(path: path, content: text, projectRoot: root.path, accounts: [], historyDir: hist)
        }
        let v = InstructionHistory.versions(target: InstructionWrite.resolved(path), base: hist)
        // The first write had nothing to keep; "one" and "two" were replaced.
        #expect(v.map(\.content) == ["two", "one"])
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "three")
    }

    @Test func identicalSaveKeepsNothing() throws {
        let root = try tmp(), hist = try tmp()
        let path = root.appending(path: "AGENTS.md").path
        try InstructionWrite.write(path: path, content: "same", projectRoot: root.path, accounts: [], historyDir: hist)
        try InstructionWrite.write(path: path, content: "same", projectRoot: root.path, accounts: [], historyDir: hist)
        #expect(InstructionHistory.versions(target: InstructionWrite.resolved(path), base: hist).isEmpty)
    }

    @Test func prunesToNewest() throws {
        let root = try tmp(), hist = try tmp()
        let path = root.appending(path: "AGENTS.md").path
        try "start".write(toFile: path, atomically: true, encoding: .utf8)
        for i in 0..<(InstructionHistory.keep + 5) {
            InstructionHistory.record(target: InstructionWrite.resolved(path), replacingWith: "next \(i)", base: hist,
                                      now: Date(timeIntervalSince1970: 1_000 + Double(i)))
        }
        #expect(InstructionHistory.versions(target: InstructionWrite.resolved(path), base: hist).count == InstructionHistory.keep)
    }
}

@Suite struct ProposalEditTests {
    func failure(_ r: Result<Proposal, ProposalEditError>) -> ProposalEditError? {
        if case .failure(let e) = r { return e }
        return nil
    }

    func idea() -> Proposal {
        Proposal(projectID: "p", kind: .idea, title: "Old", body: "b", tasks: ["a"],
                 spawn: [SpawnRequest(harnessID: "claude", title: "T", prompt: "do it")])
    }

    @Test func editsTitleTasksAndAgentsButKeepsIdentity() {
        var e = idea()
        e.title = "  New  "; e.tasks = ["x", "  ", "y"]; e.spawn = []
        let cur = idea()
        e.id = cur.id
        guard case .success(let p) = ProposalEdit.apply(e, to: cur) else { Issue.record("expected success"); return }
        #expect(p.title == "New" && p.tasks == ["x", "y"] && p.spawn.isEmpty)
        #expect(p.id == cur.id && p.kind == .idea && p.projectID == "p")
    }

    @Test func rejectsResolvedEmptyTitleAndHalfAgent() {
        var cur = idea(); cur.state = .approved
        #expect(failure(ProposalEdit.apply(cur, to: cur)) == .notOpen)
        var open = idea(); open.title = " "
        #expect(failure(ProposalEdit.apply(open, to: idea())) == .emptyTitle)
        var half = idea(); half.spawn = [SpawnRequest(harnessID: "claude", title: "T", prompt: "")]
        #expect(failure(ProposalEdit.apply(half, to: idea())) == .incompleteAgent)
    }

    @Test func instructionEditNeedsADiff() {
        var cur = idea(); cur.kind = .instructionEdit; cur.diff = "--- a\n+++ b\n"
        var e = cur; e.diff = ""
        #expect(failure(ProposalEdit.apply(e, to: cur)) == .emptyDiff)
        e.diff = "--- a\n+++ b\n@@\n+x\n"
        guard case .success(let p) = ProposalEdit.apply(e, to: cur) else { Issue.record("expected success"); return }
        #expect(p.diff == e.diff)
    }
}

@Suite struct StructuredCoordinationContentTests {
    @Test func textBlockCarriesStructuredMeta() throws {
        let json = Daemon.structuredTextContent("2 peers", ["peers": [["id": "a"], ["id": "b"]]])
        let arr = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        #expect(arr.count == 1 && arr[0]["text"] as? String == "2 peers")
        let meta = try #require(arr[0]["_meta"] as? [String: Any])
        let s = try #require(meta["joiner/structured"] as? [String: Any])
        #expect((s["peers"] as? [Any])?.count == 2)
    }
    @Test func statusSpellingMatchesTaskUpdate() {
        #expect(Daemon.wireStatus(.inProgress) == "in_progress")
    }
}
