import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// End to end through the daemon socket: claim gate, board tools, coordinator rules.
@Suite struct CoordinationDaemonTests {
    func hookAnswer(_ path: String, session: String, payload: String) throws -> [String: Any] {
        let h = try TestClient(path: path)
        var msg = Data("{\"hook\":\"PreToolUse\",\"session\":\"\(session)\"}\n".utf8)
        msg.append(Data(payload.utf8))
        UnixSocket.writeAll(h.fd, msg)
        shutdown(h.fd, SHUT_WR)
        let data = h.readBytes { $0.contains(0x0A) }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    func toolText(_ c: TestClient, session: String, _ name: String, _ args: String = "{}") -> (ok: Bool, text: String) {
        let id = UUID().uuidString
        c.send(.callTool(sessionID: session, name: name, argumentsJSON: args), id: id)
        var out: (Bool, String) = (false, "")
        _ = c.waitEvent { e in
            guard case .toolResult(let rid, let ok, let json) = e, rid == id else { return false }
            let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
            out = (ok, arr?.first?["text"] as? String ?? json)
            return true
        }
        return out
    }

    func newSession(_ c: TestClient, project: Project, title: String, role: SessionRole? = nil, harness: String = "generic") -> Session? {
        let id = UUID().uuidString
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: harness, title: title, role: role)), id: id)
        var session: Session?
        var ok = false
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e, s.title == title { session = s }
            if case .reply(let rid, let o, _, _) = e, rid == id { ok = o; return true }
            return false
        }
        return ok ? session : nil
    }

    @Test func leasesQueueAndPassOnInOrder() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let root = FileManager.default.temporaryDirectory.appending(path: "lease\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project(name: "Lease", kind: .other, rootPath: root.path)
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let a = try #require(newSession(ctl, project: project, title: "kernel"))
        let b = try #require(newSession(ctl, project: project, title: "media"))
        let c = try #require(newSession(ctl, project: project, title: "steam"))

        #expect(toolText(ctl, session: a.id, "lease_acquire", #"{"name":"Phone","note":"power test","expected_minutes":20}"#).text.contains("You hold \"phone\""))
        let queued = toolText(ctl, session: b.id, "lease_acquire", #"{"name":"phone"}"#).text
        #expect(queued.contains("held by kernel") && queued.contains("position 1") && queued.contains("power test"))
        #expect(toolText(ctl, session: c.id, "lease_acquire", #"{"name":"phone"}"#).text.contains("position 2"))
        #expect(toolText(ctl, session: c.id, "peers_list").text.contains("phone: held by kernel"))

        // The holder releases: the first in line holds it and is told.
        #expect(toolText(ctl, session: a.id, "lease_release", #"{"name":"phone"}"#).text.contains("media holds it now"))
        // A plain terminal can't take a message, so it waits in the inbox; a Claude agent gets it at once.
        let told = d.queue.sync { d.coord.inbox[b.id]?.map(\.text) ?? [] }
        #expect(told.contains { $0.contains("You now hold the \"phone\" lease") })
        #expect(toolText(ctl, session: c.id, "lease_list").text.contains("phone: held by media"))

        // Its session ending passes it on too.
        ctl.send(.stopSession(id: b.id))
        _ = ctl.waitEvent { if case .sessionUpserted(let s) = $0 { return s.id == b.id && s.state == .exited }; return false }
        #expect(d.queue.sync { d.leasesHeld(by: c.id, project: project.id) } == ["phone"])
    }

    @Test func anEndedWorkerFreesItsTasksAndTheDigestSaysSo() throws {
        var dg = DigestCoalescer()
        _ = dg.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, nil)))
        _ = dg.add(DigestEvent(key: "ended:b", title: "kernel", kind: .ended("crashed", [5, 14])))
        let text = dg.drain() ?? ""
        #expect(text.contains("- kernel crashed; task #5, #14 back to pending"))

        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let root = FileManager.default.temporaryDirectory.appending(path: "end\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project(name: "End", kind: .other, rootPath: root.path)
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let w = try #require(newSession(ctl, project: project, title: "kernel"))
        #expect(toolText(ctl, session: w.id, "task_create", #"{"title":"Build #172"}"#).ok)
        #expect(toolText(ctl, session: w.id, "task_claim", #"{"id":"1"}"#).ok)
        ctl.send(.stopSession(id: w.id))
        _ = ctl.waitEvent { if case .sessionUpserted(let s) = $0 { return s.id == w.id && s.state == .exited }; return false }
        let t = try #require(d.queue.sync { d.coord.store.tasks.values.first })
        #expect(t.status == .pending && t.assignee == nil)
        #expect(t.note?.contains("Left unfinished when kernel ended") == true)
        #expect(toolText(ctl, session: w.id, "task_list").text.contains("#1 [pending]"))
    }

    /// task_list's data is what agents read; ids and long notes made a 72-task board 29.5K characters.
    @Test func taskListDataIsCompact() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let root = FileManager.default.temporaryDirectory.appending(path: "tl\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project(name: "TL", kind: .other, rootPath: root.path)
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let w = try #require(newSession(ctl, project: project, title: "kernel"))
        #expect(toolText(ctl, session: w.id, "task_create", #"{"title":"Build"}"#).ok)
        #expect(toolText(ctl, session: w.id, "task_claim", #"{"id":"1"}"#).ok)
        let long = String(repeating: "n", count: 400)
        #expect(toolText(ctl, session: w.id, "task_update", #"{"id":"1","note":"\#(long)"}"#).ok)
        let data = d.queue.sync { d.tasksStructured(Array(d.coord.store.tasks.values)) }
        let item = try #require((data["tasks"] as? [[String: Any]])?.first)
        #expect(item["id"] == nil && item["assigneeId"] == nil && item["blockedBy"] == nil)
        #expect(item["number"] as? Int == 1)
        #expect(item["assignee"] as? String == "kernel")
        let note = try #require(item["note"] as? String)
        #expect(note.count < Daemon.listNoteLimit + 40)
    }

    @Test func aReplacementGetsTheBriefAndTheTasks() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let root = FileManager.default.temporaryDirectory.appending(path: "rep\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(name: "Rep", kind: .other, rootPath: root.path)
        project.autoApproveAgents = true
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let coordinator = try #require(newSession(ctl, project: project, title: "Coordinator", role: .coordinator, harness: "claude"))
        let old = try #require(newSession(ctl, project: project, title: "kernel", harness: "claude"))
        #expect(toolText(ctl, session: old.id, "task_create", #"{"title":"Build #172"}"#).ok)
        #expect(toolText(ctl, session: old.id, "task_claim", #"{"id":"1"}"#).ok)
        #expect(toolText(ctl, session: old.id, "message_send", ##"{"to":"Coordinator","body":"#172 is building, phone is mine until 3pm"}"##).ok)
        ctl.send(.stopSession(id: old.id))
        _ = ctl.waitEvent { if case .sessionUpserted(let s) = $0 { return s.id == old.id && s.state == .exited }; return false }

        let r = toolText(ctl, session: coordinator.id, "agent_spawn",
                         #"{"replaces":"kernel","prompt":"Finish the build.","worktree":false}"#)
        #expect(r.ok, "\(r.text)")
        let started = ctl.waitEvent { e in
            if case .sessionUpserted(let s) = e { return s.title == "kernel" && s.id != old.id }
            return false
        }
        guard case .sessionUpserted(let fresh)? = started else { Issue.record("no replacement started"); return }
        // The task follows the work.
        _ = ctl.waitEvent { if case .taskUpserted(let t) = $0 { return t.assignee == fresh.id }; return false }
        let t = try #require(d.queue.sync { d.coord.store.tasks.values.first })
        #expect(t.assignee == fresh.id && t.status == .inProgress)
        let brief = d.queue.sync { d.handoverBrief(from: old) }.text
        #expect(brief.contains("You're taking over from kernel"))
        #expect(brief.contains("to Coordinator: #172 is building"))
    }

    @Test func replacingAWorkerAtTheLimitStopsItAndSpawnsInOneStep() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let root = FileManager.default.temporaryDirectory.appending(path: "lim\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(name: "Lim", kind: .other, rootPath: root.path)
        project.autoApproveAgents = true
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let coordinator = try #require(newSession(ctl, project: project, title: "Coordinator", role: .coordinator, harness: "claude"))
        let names = ["ui", "kernel", "steam", "media"]
        var workers: [Session] = []
        for n in names { workers.append(try #require(newSession(ctl, project: project, title: n, harness: "claude"))) }
        #expect(d.queue.sync { d.liveWorkers(in: project.id).count } == 4)

        // At the limit, a plain spawn is refused and the hint names what agent_stop accepts.
        let refused = toolText(ctl, session: coordinator.id, "agent_spawn", #"{"harness":"claude","title":"x","prompt":"p","worktree":false}"#)
        #expect(!refused.ok && refused.text.contains("4 live workers"))

        // Replacing one of the four works even though it is still running when the check happens.
        let r = toolText(ctl, session: coordinator.id, "agent_spawn", #"{"replaces":"ui","prompt":"Again.","worktree":false}"#)
        #expect(r.ok, "\(r.text)")
        _ = ctl.waitEvent { if case .sessionUpserted(let s) = $0 { return s.title == "ui" && s.id != workers[0].id }; return false }
        #expect(d.queue.sync { d.liveWorkers(in: project.id).count } == 4)
        // An exited record never counts and agent_stop doesn't find it.
        _ = ctl.waitEvent { if case .sessionUpserted(let s) = $0 { return s.id == workers[0].id && s.state == .exited }; return false }
        #expect(d.queue.sync { d.isLive(d.sessions[workers[0].id] ?? workers[0]) } == false)
        #expect(!toolText(ctl, session: coordinator.id, "agent_stop", #"{"id":"\#(workers[0].id)"}"#).ok)
        // Every name the idle hint can print resolves.
        let live: [Session] = d.queue.sync { d.liveWorkers(in: project.id) }
        for w in live {
            let name: String = d.queue.sync { d.peerName(w) }
            let found: String? = d.queue.sync { d.resolvePeer(name, in: project.id)?.id }
            #expect(found == w.id)
        }
    }

    @Test func aLongToolCallIsNotAStall() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let root = FileManager.default.temporaryDirectory.appending(path: "stall\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project(name: "Stall", kind: .other, rootPath: root.path)
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        _ = try #require(newSession(ctl, project: project, title: "Coordinator", role: .coordinator, harness: "claude"))
        let busy = try #require(newSession(ctl, project: project, title: "busy", harness: "claude"))
        let quiet = try #require(newSession(ctl, project: project, title: "quiet", harness: "claude"))
        d.queue.sync { d.coord.extras.stuckAfter = 0.3 }
        for s in [busy, quiet] {
            d.queue.sync { d.applyHook(sessionID: s.id, event: "UserPromptSubmit", payload: Data("{}".utf8)) }
        }
        // One is inside a tool call (a wait_for_resources, say), the other is silent.
        d.queue.sync { d.applyHook(sessionID: busy.id, event: "PreToolUse", payload: Data(#"{"tool_name":"mcp__joiner__wait_for_resources"}"#.utf8)) }
        Thread.sleep(forTimeInterval: 1.2)
        let keys = d.queue.sync { d.coord.digests[project.id]?.events.map(\.key) ?? [] }
        #expect(keys.contains("stuck:" + quiet.id))
        #expect(!keys.contains("stuck:" + busy.id))
    }

    @Test func claimGateAndBoardTools() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let root = FileManager.default.temporaryDirectory.appending(path: "root\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project(name: "Proj", kind: .other, rootPath: root.path)
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let a = try #require(newSession(ctl, project: project, title: "Alpha"))
        let b = try #require(newSession(ctl, project: project, title: "Beta"))

        // First edit auto-claims the folder and is allowed silently.
        let file = root.appending(path: "Timer/x.swift").path
        let first = try hookAnswer(path, session: a.id, payload: #"{"tool_name":"Edit","tool_input":{"file_path":"\#(file)"}}"#)
        #expect(first["decision"] as? String == "allow")
        // The other session is denied, and the reason names the owner.
        let other = root.appending(path: "Timer/y.swift").path
        let denied = try hookAnswer(path, session: b.id, payload: #"{"tool_name":"Write","tool_input":{"file_path":"\#(other)"}}"#)
        #expect(denied["decision"] as? String == "deny")
        #expect((denied["reason"] as? String)?.contains("Alpha") == true)
        #expect((denied["reason"] as? String)?.contains("message_send") == true)
        // A different folder is free. A file outside the project is not gated.
        let free = try hookAnswer(path, session: b.id, payload: #"{"tool_name":"Edit","tool_input":{"file_path":"\#(root.appending(path: "Other/z.swift").path)"}}"#)
        #expect(free["decision"] as? String == "allow")
        let outside = try hookAnswer(path, session: b.id, payload: #"{"tool_name":"Edit","tool_input":{"file_path":"/etc/hosts"}}"#)
        #expect(outside["decision"] as? String == "allow")

        let peers = toolText(ctl, session: b.id, "peers_list")
        #expect(peers.ok && peers.text.contains("Alpha") && peers.text.contains("claims: Timer/*"))

        // Board: create, blocked claim, claim, complete.
        #expect(toolText(ctl, session: a.id, "task_create", #"{"title":"First"}"#).ok)
        #expect(toolText(ctl, session: a.id, "task_create", #"{"title":"Second","blocked_by":["1"]}"#).ok)
        let blocked = toolText(ctl, session: b.id, "task_claim", #"{"id":"2"}"#)
        #expect(!blocked.ok && blocked.text.contains("#1"))
        #expect(toolText(ctl, session: a.id, "task_claim", #"{"id":"1"}"#).ok)
        let taken = toolText(ctl, session: b.id, "task_claim", #"{"id":"1"}"#)
        #expect(!taken.ok)
        #expect(toolText(ctl, session: a.id, "task_complete", #"{"id":"1","summary":"done"}"#).ok)
        #expect(toolText(ctl, session: a.id, "task_list").text.contains("#1 [review]"))
        // task_get with no id: the caller's one task in progress.
        #expect(!toolText(ctl, session: a.id, "task_get").ok)
        #expect(toolText(ctl, session: a.id, "task_create", #"{"title":"Third"}"#).ok)
        #expect(toolText(ctl, session: a.id, "task_claim", #"{"id":"3"}"#).ok)
        #expect(toolText(ctl, session: a.id, "task_get").text.contains("Third"))
        // task_list keeps the newest when capped.
        let capped = toolText(ctl, session: a.id, "task_list", #"{"status":"all","limit":1}"#).text
        #expect(capped.contains("Third") && !capped.contains("First") && capped.contains("2 older tasks not shown"))

        // Workers cannot use coordinator tools.
        let spawn = toolText(ctl, session: a.id, "agent_spawn", #"{"harness":"claude","title":"w","prompt":"p"}"#)
        #expect(!spawn.ok && spawn.text.contains("coordinator"))

        // Exit releases claims.
        ctl.send(.removeSession(id: a.id))
        _ = ctl.waitEvent { if case .claims(_, let c) = $0 { return !c.contains { $0.pattern == "Timer/*" } }; return false }
        let after = try hookAnswer(path, session: b.id, payload: #"{"tool_name":"Edit","tool_input":{"file_path":"\#(other)"}}"#)
        #expect(after["decision"] as? String == "allow")
    }

    @Test func coordinatorRules() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let project = Project(name: "Proj", kind: .other, rootPath: "/tmp")
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        // Only agents that can be kept read-only.
        for h in ["generic", "agy", "gemini"] {
            #expect(newSession(ctl, project: project, title: "Boss", role: .coordinator, harness: h) == nil)
        }
        for h in ["codex", "opencode2", "pi"] {
            let other = Project(name: "Proj \(h)", kind: .other, rootPath: "/tmp")
            ctl.send(.upsertProject(other))
            let lead = try #require(newSession(ctl, project: other, title: "Boss", role: .coordinator, harness: h))
            #expect(lead.role == .coordinator && lead.harnessID == h)
        }
        let boss = try #require(newSession(ctl, project: project, title: "Boss", role: .coordinator, harness: "claude"))
        #expect(boss.role == .coordinator)
        // One per project.
        #expect(newSession(ctl, project: project, title: "Boss2", role: .coordinator, harness: "claude") == nil)

        let deny = try hookAnswer(path, session: boss.id, payload: #"{"tool_name":"Bash","tool_input":{"command":"git commit -am x"}}"#)
        #expect(deny["decision"] as? String == "deny")
        let edit = try hookAnswer(path, session: boss.id, payload: #"{"tool_name":"Edit","tool_input":{"file_path":"/tmp/a"}}"#)
        #expect(edit["decision"] as? String == "deny")
        let read = try hookAnswer(path, session: boss.id, payload: #"{"tool_name":"Bash","tool_input":{"command":"git status"}}"#)
        #expect(read["decision"] as? String == "allow")

        // agent_spawn without auto-approve becomes a proposal.
        // No harness: the coordinator's own (it used to fail, the commonest spawn error in the logs).
        let r = toolText(ctl, session: boss.id, "agent_spawn", #"{"title":"w1","prompt":"p"}"#)
        #expect(r.ok && r.text.contains("approve"))
        // A fresh client sees it in the snapshot.
        let viewer = try TestClient(path: path)
        viewer.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        var proposal: Proposal?
        _ = viewer.waitEvent { if case .snapshot(let st) = $0 { proposal = st.proposals?.first; return true }; return false }
        #expect(proposal?.kind == .idea && proposal?.spawn.first?.title == "w1" && proposal?.spawn.first?.harnessID == "claude")
        ctl.send(.resolveProposal(id: proposal?.id ?? "", approve: false), id: "dismiss")
        _ = ctl.waitEvent { if case .reply("dismiss", _, _, _) = $0 { return true }; return false }
        // The coordinator hears what the user decided, so it doesn't ask again.
        let told = d.queue.sync { d.coord.digests[project.id]?.events.first { $0.key == "proposal:" + (proposal?.id ?? "") } }
        #expect(told?.kind == .proposalResolved(approved: false, problems: []))
    }

    /// The coordinator sees the accounts and their usage, and can put a worker on a named one or "auto".
    @Test func coordinatorPicksAnAccountForAWorker() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let project = Project(name: "Proj", kind: .other, rootPath: "/tmp")
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        var busy = Account(harnessID: "claude", label: "Seat 1", colorHex: "#fff")
        busy.usage = UsageSnapshot(windowLabel: "5h", fraction: 0.9, resetsAt: .now.addingTimeInterval(3600), updatedAt: .now)
        var roomy = Account(harnessID: "claude", label: "Seat 3", colorHex: "#fff")
        roomy.usage = UsageSnapshot(windowLabel: "5h", fraction: 0.1, resetsAt: .now.addingTimeInterval(3600), updatedAt: .now)
        ctl.send(.upsertAccount(busy)); ctl.send(.upsertAccount(roomy))
        let boss = try #require(newSession(ctl, project: project, title: "Boss", role: .coordinator, harness: "claude"))

        let list = toolText(ctl, session: boss.id, "accounts_list", #"{"harness":"claude"}"#)
        #expect(list.ok && list.text.contains("Seat 1 (") && list.text.contains("5h 90%") && list.text.contains("nearly used up"))
        #expect(list.text.contains("Seat 3 (") && list.text.contains("5h 10%"))

        let named = toolText(ctl, session: boss.id, "agent_spawn", #"{"harness":"claude","title":"w1","prompt":"p","account":"seat 1"}"#)
        #expect(named.ok)
        let auto = toolText(ctl, session: boss.id, "agent_spawn", #"{"harness":"claude","title":"w2","prompt":"p","account":"auto"}"#)
        #expect(auto.ok)
        let wrong = toolText(ctl, session: boss.id, "agent_spawn", #"{"harness":"claude","title":"w3","prompt":"p","account":"Seat 9"}"#)
        #expect(!wrong.ok && wrong.text.contains("Seat 1, Seat 3"))

        let viewer = try TestClient(path: path)
        viewer.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        var spawns: [SpawnRequest] = []
        _ = viewer.waitEvent { if case .snapshot(let st) = $0 { spawns = (st.proposals ?? []).flatMap(\.spawn); return true }; return false }
        #expect(spawns.first { $0.title == "w1" }?.accountID == busy.id)
        #expect(spawns.first { $0.title == "w2" }?.accountID == roomy.id)
    }
}
