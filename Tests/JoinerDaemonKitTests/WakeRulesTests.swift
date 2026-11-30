import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Which worker messages wake the Coordinator, and what counts as news (pure rules).
@Suite struct PeerNoteRuleTests {
    @Test func questionsBlockersFailuresAndFinishedTasksGoNow() {
        let now = [
            "Should I also bump the version?",
            "Tests pass. Want me to open the PR? I can wait.",
            "Let me know which branch to base it on",
            "Blocked: the API key in .env is missing",
            "I'm stuck on the signing step",
            "Can't reach the simulator, it says the device is busy",
            "The UI tests failed twice on the login screen",
            "Build broken after the merge",
            "Done with #3, PR #12 is up",
            "Finished the parser task, ready for review",
            "Merged into main",
        ]
        for text in now {
            if case .digest = PeerNoteRule.classify(text) { Issue.record("held, should go now: \(text)") }
        }
        #expect(PeerNoteRule.classify("Should I keep going?") == .now("question"))
        #expect(PeerNoteRule.classify("Blocked on the schema") == .now("blocker"))
        #expect(PeerNoteRule.classify("Lint failed") == .now("failure"))
        #expect(PeerNoteRule.classify("Task #4 is done.") == .now("task finished"))
    }

    @Test func plainStatusWaitsForTheDigest() {
        let status = [
            "Starting on the parser now.",
            "Waiting for the build slot (2 ahead of me).",
            "Progress: 3 of 5 screens converted",
            "#172 is building, phone is mine until 3pm",
            "Working on the settings view; will report when done.",
            "FYI I'm taking the Android half first",
        ]
        for text in status { #expect(PeerNoteRule.classify(text) == .digest, "\(text)") }
    }

    @Test func notesFromOneWorkerAddUpAndDoNotWake() {
        var d = DigestCoalescer()
        _ = d.add(DigestEvent(key: "note:a", title: "kernel", kind: .note("Starting on the parser.")))
        _ = d.add(DigestEvent(key: "note:a", title: "kernel", kind: .note("Half the tests converted.")))
        #expect(d.events.count == 1)
        #expect(!d.hasActionable)
        #expect(d.quietUntil(now: Date()) != nil)
        let text = d.drain() ?? ""
        #expect(text.contains("kernel wrote: Starting on the parser. / Half the tests converted."))
    }

    @Test func waitingForTheBuildSlotIsNotNews() {
        let waiting = DigestEvent(key: "state:a", title: "A", kind: .state(.done, "Waiting for the build slot. Keep going after?"))
        let stuck = DigestEvent(key: "stuck:a", title: "A", kind: .stuck(minutes: 12, activity: "mcp__joiner__heavy_job_begin"))
        let reallyStuck = DigestEvent(key: "stuck:b", title: "B", kind: .stuck(minutes: 12, activity: "Bash"))
        #expect(!DigestCoalescer.isActionable(waiting))
        #expect(!DigestCoalescer.isActionable(stuck))
        #expect(DigestCoalescer.isActionable(reallyStuck))
    }

    @Test func limitWordingNamesTheModelOnlyForModelLimits() {
        // Claude Code 2.1.325: "You've hit your " + "Fable limit" / "Opus limit" / "Sonnet limit" / "5-hour limit" ...
        #expect(LimitScope.modelFamily(fromLimitText: "You've hit your Fable limit · resets 9:40pm") == "fable")
        #expect(LimitScope.modelFamily(fromLimitText: "You've hit your Opus limit · resets Nov 14, 9am · progress saved") == "opus")
        #expect(LimitScope.modelFamily(fromLimitText: "You've hit your Sonnet limit") == "sonnet")
        #expect(LimitScope.modelFamily(fromLimitText: "You've hit your limit · resets 9:40pm") == nil)
        #expect(LimitScope.modelFamily(fromLimitText: "You've hit your 5-hour limit · resets 4pm") == nil)
        #expect(LimitScope.modelFamily(fromLimitText: "You've hit your weekly limit") == nil)
        // A shared budget is the account's, even when it mentions a model's reset.
        #expect(LimitScope.modelFamily(fromLimitText: "You've hit your team's shared budget · your Fable limit resets 9pm") == nil)
        #expect(LimitScope.modelFamily(ofModel: "claude-opus-5-5") == "opus")
        #expect(LimitScope.modelFamily(ofModel: "Fable 5.2") == "fable")
        #expect(LimitScope.modelFamily(ofModel: nil) == nil)
    }

    @Test func savedHoldsDropExpiredOnesAtLoad() throws {
        let now = Date()
        var t = UsageLimitTracker()
        t.restore(["a": .init(since: now, resetsAt: now.addingTimeInterval(600), retryAt: nil, fromStop: true),
                   "b": .init(since: now, resetsAt: nil, retryAt: now.addingTimeInterval(-5), fromStop: true)], now: now)
        #expect(t.limit("a") != nil && t.limit("b") == nil)
        // The persisted shape round-trips, and an older state.json without it still decodes.
        var p = CoordinationPersisted()
        p.usageLimits = t.limits
        let back = try JSONDecoder().decode(CoordinationPersisted.self, from: JSONEncoder().encode(p))
        #expect(back.usageLimits?["a"] == t.limit("a"))
        let old = try JSONDecoder().decode(CoordinationPersisted.self, from: Data(#"{"tasks":[],"proposals":[],"taskCounters":{},"autoApprove":[],"resolvedAt":{}}"#.utf8))
        #expect(old.usageLimits == nil)
    }

    @Test func coordinatorsDefaultToOpusAtLowEffort() {
        let c = LaunchDefaultsResolver.resolve(harness: "claude", role: .coordinator, project: nil, global: nil)
        let w = LaunchDefaultsResolver.resolve(harness: "claude", role: .worker, project: nil, global: nil)
        #expect(c.model == "opus" && c.effort == "low")
        #expect(w.model == "opus" && w.effort == "medium")
    }

    @Test func projectsWithoutTheWorkerLimitStillDecode() throws {
        let p = Project(name: "Old", kind: .other, rootPath: "/tmp", autoApproveAgents: true)
        var obj = try #require(JSONSerialization.jsonObject(with: JoinerWire.encoder.encode(p)) as? [String: Any])
        obj["autoApproveWorkerLimit"] = nil
        let back = try JoinerWire.decoder.decode(Project.self, from: JSONSerialization.data(withJSONObject: obj))
        #expect(back.autoApproveWorkerLimit == nil && back.autoApproveAgents == true)
    }
}

/// Wakes, holds and auto-start through a running daemon.
@Suite(.serialized) struct WakeDaemonTests {
    struct Setup {
        let d: Daemon
        let ctl: TestClient
        let project: Project
        let coordinator: Session
        let a: Session
        let b: Session
    }

    func setUp(project change: (inout Project) -> Void = { _ in }) throws -> Setup {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        let root = FileManager.default.temporaryDirectory.appending(path: "wake\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(name: "Wake", kind: .other, rootPath: root.path)
        change(&project)
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let t = CoordinationDaemonTests()
        let coordinator = try #require(t.newSession(ctl, project: project, title: "Coordinator", role: .coordinator, harness: "claude"))
        let a = try #require(t.newSession(ctl, project: project, title: "kernel"))
        let b = try #require(t.newSession(ctl, project: project, title: "media"))
        return Setup(d: d, ctl: ctl, project: project, coordinator: coordinator, a: a, b: b)
    }

    private func snapshot(_ jobs: [HeavyJob], at: Date = Date()) -> SystemSnapshot {
        SystemSnapshot(timestamp: at, memoryTotalBytes: 1, memoryUsedBytes: 0, memoryPressure: .normal, swapUsedBytes: 0,
                       cpuUsage: 0, loadAverage1m: 0, thermal: .nominal, diskFreeBytes: 1, devices: [], maxDevices: 2,
                       heavyJobs: jobs, verdict: AdmissionVerdict(level: .go))
    }

    private func setStates(_ d: Daemon, _ pairs: [(SessionID, SessionState)]) {
        d.queue.sync { for (id, st) in pairs { if var k = d.sessions[id] { k.state = st; d.commit(k) } } }
    }

    @Test func workersWaitingForTheBuildSlotKeepTheDigestHeld() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d, pid = s.project.id
        setStates(d, [(s.a.id, .done), (s.b.id, .done)])
        // kernel's turn ended, but its heavy_job_begin waits in line; media holds the slot.
        d.queue.sync {
            d.system = snapshot([HeavyJob(kind: .swiftBuild, command: "swift build", sessionID: s.a.id, phase: .queued),
                                 HeavyJob(kind: .xcodebuild, command: "xcodebuild", sessionID: s.b.id, phase: .running)])
        }
        #expect(!d.queue.sync { d.allWorkersIdle(pid) })
        d.queue.sync {
            d.enqueueDigest(pid, DigestEvent(key: "state:x", title: "kernel", kind: .state(.done, "Pushed the fix.")))
            d.coord.extras.lastDigestAt[pid] = nil
            d.flushDigest(pid)
        }
        #expect(d.queue.sync { d.coord.extras.digestQuiet.contains(pid) })
        #expect(d.queue.sync { d.coord.extras.lastDigestReason[pid] } == nil)
        // A queued named lease counts the same way.
        d.queue.sync {
            d.system = snapshot([])
            d.coord.extras.leases[Daemon.leaseKey(pid, "phone")] = LeaseState(
                holder: .init(session: s.b.id, since: Date()), queue: [.init(session: s.a.id, since: Date())])
        }
        #expect(!d.queue.sync { d.allWorkersIdle(pid) })
        // Slot and lease free: every worker idle, so the held digest goes, and says why.
        d.queue.sync {
            d.coord.extras.leases = [:]
            d.flushDigest(pid)
        }
        #expect(d.queue.sync { d.coord.extras.lastDigestReason[pid] } == "every worker idle")
    }

    @Test func aStaleSnapshotIsCheckedBeforeEveryWorkerIdleWakes() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d, pid = s.project.id
        setStates(d, [(s.a.id, .done), (s.b.id, .done)])
        d.queue.sync {
            d.system = snapshot([], at: Date().addingTimeInterval(-600))
            d.coord.extras.digestSnapshotTriedAt = nil
            d.enqueueDigest(pid, DigestEvent(key: "state:x", title: "kernel", kind: .state(.done, "Pushed the fix.")))
            d.coord.extras.lastDigestAt[pid] = nil
            d.flushDigest(pid)
        }
        // The default governor has no snapshot: it counts as checked, then the digest goes.
        for _ in 0..<50 {
            let released = d.queue.sync { d.coord.extras.lastDigestReason[pid] != nil }
            if released { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(d.queue.sync { d.coord.extras.digestSnapshotTriedAt } != nil)
        #expect(d.queue.sync { d.coord.extras.lastDigestReason[pid] } == "every worker idle")
    }

    @Test func plainStatusIsCoalescedAndUrgentMessagesPassThrough() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d, pid = s.project.id
        let t = CoordinationDaemonTests()
        let plain = t.toolText(s.ctl, session: s.a.id, "message_send", #"{"to":"Coordinator","body":"Starting on the parser now."}"#)
        #expect(plain.ok && plain.text.contains("next digest"), "\(plain.text)")
        let notes = d.queue.sync { d.coord.digests[pid]?.events.filter { $0.key == "note:" + s.a.id } ?? [] }
        #expect(notes.count == 1)
        for (i, body) in ["Should I also update the docs?", "Blocked: the schema file is missing",
                          "Task #2 is done, PR #9 is up", "The UI tests failed on login"].enumerated() {
            // Separate senders, so the pair pause never kicks in.
            let sender = i % 2 == 0 ? s.b.id : s.a.id
            let r = t.toolText(s.ctl, session: sender, "message_send", "{\"to\":\"Coordinator\",\"body\":\"\(body)\"}")
            #expect(r.ok && r.text.contains("Sent to Coordinator"), "\(body): \(r.text)")
        }
        // A coordinator's own message to a worker is never held.
        let down = t.toolText(s.ctl, session: s.coordinator.id, "message_send", #"{"to":"kernel","body":"Thanks, carry on."}"#)
        #expect(down.text.contains("Sent to kernel"), "\(down.text)")
    }

    @Test func aModelLimitHoldsOnlyThatModelAndSurvivesARestart() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "hold\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = Daemon.Configuration(socketURL: dir.appending(path: "s.sock"), stateURL: dir.appending(path: "state.json"),
                                          loginPATH: "/usr/bin:/bin", stopGrace: 1)
        let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/cat", []) }, configuration: config)
        try d.start()
        let ctl = try TestClient(path: config.socketURL.path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        let project = Project(name: "Hold", kind: .other, rootPath: dir.path)
        ctl.send(.upsertProject(project))
        let t = CoordinationDaemonTests()
        let fable = try #require(t.newSession(ctl, project: project, title: "deep"))
        let opus = try #require(t.newSession(ctl, project: project, title: "quick"))
        d.queue.sync {
            for (id, m) in [(fable.id, "fable"), (opus.id, "opus")] {
                d.sessions[id]?.accountID = "acct"
                d.sessions[id]?.model = m
            }
            if var k = d.sessions[fable.id] {
                k.lastMessage = "You've hit your Fable limit · resets 9:40pm"
                k.state = .rateLimited
                d.commit(k)
            }
        }
        #expect(d.queue.sync { d.sessions[fable.id].flatMap(d.usageLimitHold) } != nil)
        #expect(d.queue.sync { d.sessions[opus.id].flatMap(d.usageLimitHold) } == nil)
        let toOpus = d.queue.sync { d.deliverMessage("hello quick", to: opus.id, fromPeer: fable.id) }
        if case .heldForLimit = toOpus { Issue.record("the Opus session was held by a Fable limit") }
        let toFable = d.queue.sync { d.deliverMessage("hello deep", to: fable.id, fromPeer: opus.id) }
        if case .heldForLimit = toFable {} else { Issue.record("the Fable session was not held: \(toFable)") }
        // A finished Opus turn doesn't lift the Fable limit.
        d.queue.sync { if var k = d.sessions[opus.id] { k.state = .working; d.commit(k); k.state = .done; d.commit(k) } }
        #expect(d.queue.sync { d.sessions[fable.id].flatMap(d.usageLimitHold) } != nil)
        #expect(d.queue.sync { d.persistedCoordination().usageLimits?.keys.contains("account:acct|model:fable") } == true)
        d.stop()

        // Restart on the same state: the hold is back for Fable sessions only.
        let d2 = Daemon(launcher: ClosureLauncher { _ in ("/bin/cat", []) }, configuration: config)
        try d2.start()
        defer { d2.stop() }
        d2.queue.sync {}
        #expect(d2.queue.sync { d2.coord.extras.limits.limit("account:acct|model:fable") } != nil)
        #expect(d2.queue.sync { d2.sessions[fable.id].flatMap(d2.usageLimitHold) } != nil)
        #expect(d2.queue.sync { d2.sessions[opus.id].flatMap(d2.usageLimitHold) } == nil)
    }

    @Test func anAccountWideLimitStillHoldsEveryModel() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d
        d.queue.sync {
            for (id, m) in [(s.a.id, "fable"), (s.b.id, "opus")] {
                d.sessions[id]?.accountID = "acct"
                d.sessions[id]?.model = m
            }
            if var k = d.sessions[s.a.id] {
                k.lastMessage = "You've hit your limit · resets 9:40pm"
                k.state = .rateLimited
                d.commit(k)
            }
        }
        #expect(d.queue.sync { d.sessions[s.b.id].flatMap(d.usageLimitHold) } != nil)
    }

    @Test func startAgentsWithoutAskingStartsSpawnsUpToTheLimit() throws {
        let s = try setUp { p in
            p.autoApproveAgents = true
            p.autoApproveWorkerLimit = 3
        }
        defer { s.d.stop() }
        let t = CoordinationDaemonTests()
        // Two workers live (kernel, media): the third starts at once.
        let first = t.toolText(s.ctl, session: s.coordinator.id, "agent_spawn", #"{"harness":"generic","title":"ui","prompt":"p","worktree":false}"#)
        #expect(first.ok && first.text.contains("without asking"), "\(first.text)")
        _ = s.ctl.waitEvent { if case .sessionUpserted(let x) = $0 { return x.title == "ui" }; return false }
        // At the limit: the next one waits for the user.
        let second = t.toolText(s.ctl, session: s.coordinator.id, "agent_spawn", #"{"harness":"generic","title":"docs","prompt":"p","worktree":false}"#)
        #expect(second.ok && second.text.contains("Proposed starting") && second.text.contains("up to 3"), "\(second.text)")
        #expect(s.d.queue.sync { s.d.coord.store.proposals.values.contains { $0.title == "Start docs" } })
    }

    @Test func offByDefaultEverySpawnAsks() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let r = CoordinationDaemonTests().toolText(s.ctl, session: s.coordinator.id, "agent_spawn",
                                                   #"{"harness":"generic","title":"ui","prompt":"p","worktree":false}"#)
        #expect(r.ok && r.text.contains("Proposed starting"), "\(r.text)")
    }
}
