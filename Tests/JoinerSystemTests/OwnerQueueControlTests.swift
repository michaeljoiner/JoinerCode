import Testing
import Foundation
import Synchronization
import JoinerProtocol
@testable import JoinerSystem

/// The owner's controls on the build queue page: reorder, remove, stop.
@Suite struct OwnerQueueControlTests {
    func make() -> (AdmissionController, ScanInspector) {
        let i = ScanInspector()
        let c = AdmissionController(policy: .default, monitor: FakeMonitor(), inspector: i,
                                    recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
        return (c, i)
    }

    func line(_ c: AdmissionController) async -> [String] {
        await c.currentSnapshot().heavyJobs.filter { $0.phase == .queued }.map(\.command)
    }

    func id(_ c: AdmissionController, _ command: String) async throws -> String {
        try #require(await c.currentSnapshot().heavyJobs.first { $0.command == command }?.id)
    }

    /// One job holds the only slot; `names` queue behind it in order.
    func queue(_ c: AdmissionController, _ names: [String]) async throws -> [Task<HeavyJobTicket?, Never>] {
        _ = try #require(await c.acquireHeavyJob(kind: .other, command: "holder", sessionID: "h", announced: true, timeout: .zero))
        var waits: [Task<HeavyJobTicket?, Never>] = []
        for (n, name) in names.enumerated() {
            waits.append(Task { await c.acquireHeavyJob(kind: .xcodebuild, command: name, sessionID: "s\(n)", timeout: .seconds(5)) })
            while await c.queuedJobCount < n + 1 { try await Task.sleep(for: .milliseconds(5)) }
        }
        return waits
    }

    @Test func reorderTheLine() async throws {
        let (c, _) = make()
        let waits = try await queue(c, ["a", "b", "c"])
        #expect(await line(c) == ["a", "b", "c"])
        #expect(await c.moveQueued(id: try await id(c, "c"), .top))
        #expect(await line(c) == ["c", "a", "b"])
        #expect(await c.moveQueued(id: try await id(c, "a"), .down))
        #expect(await line(c) == ["c", "b", "a"])
        #expect(await c.moveQueued(id: try await id(c, "c"), .bottom))
        #expect(await line(c) == ["b", "a", "c"])
        #expect(await c.moveQueued(id: try await id(c, "a"), .up))
        #expect(await line(c) == ["a", "b", "c"])
        #expect(await c.moveQueued(id: "no-such-job", .up) == false)
        for w in waits { w.cancel() }
    }

    @Test func runNextGetsTheFreedSlot() async throws {
        let (c, _) = make()
        let waits = try await queue(c, ["a", "b"])
        #expect(await c.moveQueued(id: try await id(c, "b"), .top))
        let holder = try #require(await c.runningTickets.first { $0.command == "holder" })
        await c.release(holder)
        #expect(await waits[1].value?.command == "b")
        waits[0].cancel()
    }

    @Test func removeTellsTheAgentAndTheCallerGetsNothing() async throws {
        let (c, _) = make()
        let told = Mutex<[String]>([])
        await c.setSlotNoticeHandler { n in
            if case .removedByOwner(let command, let sid) = n { told.withLock { $0.append("\(sid):\(command)") } }
        }
        let waits = try await queue(c, ["a", "b"])
        #expect(await c.removeQueued(id: try await id(c, "a")) == "a")
        #expect(await waits[0].value == nil)
        #expect(await line(c) == ["b"])
        try await Task.sleep(for: .milliseconds(50))
        #expect(told.withLock { $0 } == ["s0:a"])
        waits[1].cancel()
    }

    /// Stop ends the job's real process tree and frees the slot for the next in line.
    @Test func stopEndsTheProcessTreeAndFreesTheSlot() async throws {
        let (c, _) = make()
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "sleep 60 & sleep 60; wait"]
        try shell.run()
        defer { if shell.isRunning { shell.terminate() } }
        let t = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "long build", sessionID: "s1",
                                                    pid: shell.processIdentifier, timeout: .zero))
        let next = Task { await c.acquireHeavyJob(kind: .xcodebuild, command: "next", sessionID: "s2", timeout: .seconds(8)) }
        while await c.queuedJobCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        // The shell needs a moment to start its children, longer on a busy Mac.
        var children = ProcessTree.tree(of: shell.processIdentifier, parents: ProcessTree.parents())
        for _ in 0..<250 where children.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
            children = ProcessTree.tree(of: shell.processIdentifier, parents: ProcessTree.parents())
        }
        #expect(children.count >= 2)
        #expect(await c.stopRunning(id: t.id.uuidString) == "long build")
        #expect(await next.value?.command == "next")
        try await Task.sleep(for: .milliseconds(100))
        for pid in children { #expect(kill(pid, 0) != 0) }
    }

    @Test func stopNeverSignalsAnAgent() async throws {
        // The test process stands in for an agent root: a job pid pointing at it (or its parent) stops nothing.
        let me = getpid()
        #expect(await ProcessTree.terminate([me, getppid()], protect: [me], grace: .milliseconds(10)) == 0)
    }
}
