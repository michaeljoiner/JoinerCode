import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// New agents get their model and effort from the role defaults; agent_spawn's model and effort are checked.
@Suite(.serialized) struct LaunchDefaultsDaemonTests {
    private static let claude: HarnessInfo = {
        var h = HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "C", colorHex: "#fff", installed: true,
                            statusStrategy: .hooks, supportsAccounts: true)
        h.models = ["fable", "opus", "sonnet", "haiku"].map { ModelChoice(id: $0, label: $0) }
        h.effortLevels = ["low", "medium", "high", "xhigh", "max"]
        return h
    }()

    private func newSession(_ c: TestClient, _ req: NewSessionRequest) -> Session? {
        let id = UUID().uuidString
        c.send(.newSession(req), id: id)
        var session: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e, s.title == req.title { session = s }
            if case .reply(let rid, _, _, _) = e, rid == id { return true }
            return false
        }
        return session
    }

    @Test func newAgentsTakeTheRoleDefaultsUnlessTheyChoose() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        d.queue.sync { d.harnessInfos = [Self.claude] }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        var project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.upsertProject(project))

        let w = try #require(newSession(c, NewSessionRequest(projectID: project.id, harnessID: "claude", title: "w")))
        #expect(w.model == "opus" && w.effort == "medium")
        let k = try #require(newSession(c, NewSessionRequest(projectID: project.id, harnessID: "claude", title: "k", role: .coordinator)))
        #expect(k.model == "opus" && k.effort == "low")
        let picked = try #require(newSession(c, NewSessionRequest(projectID: project.id, harnessID: "claude", title: "x",
                                                                   model: "sonnet", effort: "low")))
        #expect(picked.model == "sonnet" && picked.effort == "low")
        let bare = try #require(newSession(c, NewSessionRequest(projectID: project.id, harnessID: "claude", title: "y",
                                                                 model: "", effort: "")))
        #expect(bare.model == nil && bare.effort == nil)

        project.launchDefaults = ["claude": HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "haiku", effort: ""))]
        c.send(.upsertProject(project))
        let p = try #require(newSession(c, NewSessionRequest(projectID: project.id, harnessID: "claude", title: "z")))
        #expect(p.model == "haiku" && p.effort == nil)
    }

    @Test func spawnArgumentsAreChecked() throws {
        let (d, _) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        d.queue.sync { d.harnessInfos = [Self.claude] }
        func check(_ m: Any?, _ e: Any?, harness: HarnessID = "claude") -> Result<(model: String?, effort: String?), Daemon.StartFailure> {
            d.queue.sync { d.spawnModelChoice(harness: harness, model: m, effort: e) }
        }
        if case .success(let r) = check("fable", "HIGH") { #expect(r.model == "fable" && r.effort == "high") }
        else { Issue.record("fable/high refused") }
        if case .success(let r) = check(nil, "") { #expect(r.model == nil && r.effort == nil) } else { Issue.record("empty refused") }
        for (m, e) in [("--dangerously-skip-permissions", "high"), ("a b", "low"), ("opus", "ultra"), ("opus", "none")] {
            if case .success = check(m, e) { Issue.record("accepted \(m) \(e)") }
        }
        // A loose name for a listed model becomes its id (the coordinator asked Codex for "astra-6.3").
        var codex = HarnessInfo(id: "codex", displayName: "Codex", glyph: "C", colorHex: "#fff", installed: true,
                                statusStrategy: .hooks, supportsAccounts: true)
        codex.models = [ModelChoice(id: "gpt-6.3-astra", label: "GPT-6.3-Astra"), ModelChoice(id: "gpt-6.2-astra", label: "GPT-6.2-Astra"),
                        ModelChoice(id: "gpt-6-luna", label: "GPT-6-Luna")]
        codex.effortLevels = ["minimal", "low", "medium", "high", "xhigh"]
        d.queue.sync { d.harnessInfos = [Self.claude, codex] }
        for name in ["astra-6.3", "Astra 6.3", "GPT-6.3-Astra", "gpt-6.3-astra"] {
            if case .success(let r) = check(name, "medium", harness: "codex") { #expect(r.model == "gpt-6.3-astra", "\(name)") }
            else { Issue.record("\(name) refused") }
        }
        // "astra" alone is two models: left as given.
        if case .success(let r) = check("astra", nil, harness: "codex") { #expect(r.model == "astra") }
        // A harness with no effort setting refuses one.
        if case .success = check(nil, "high", harness: "generic") { Issue.record("generic took an effort") }
    }
}
