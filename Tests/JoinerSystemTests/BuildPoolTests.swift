import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// The shared build pool: mixed weights, exclusive jobs alone, pressure stops a second job, a short light
/// job rides along, and a job that can't fit is passed only a few times before the pool drains for it.
@Suite struct BuildPoolTests {
    static let gib = FakeMonitor.gib
    let shared = AdmissionPolicy.recommended

    func calm(usedGiB: Double = 8) -> HeavyJobPool.Resources {
        .init(totalBytes: 24 * Self.gib, usedBytes: UInt64(usedGiB * Double(Self.gib)), pressure: .normal, swapGrowing: false)
    }

    func member(_ w: HeavyJobWeight, rodeAlong: Bool = false) -> HeavyJobPool.Member { .init(weight: w, label: "job", rodeAlong: rodeAlong) }

    // MARK: Decisions

    @Test func firstJobAlwaysStarts() {
        var tight = calm(usedGiB: 23)
        tight.pressure = .warning
        #expect(HeavyJobPool.decide(weight: .exclusive, quick: false, running: [], others: 0, policy: shared, resources: tight).block == nil)
    }

    @Test func strictModeRunsOneAtATime() {
        var strict = shared
        strict.heavyJobMode = .strict
        let d = HeavyJobPool.decide(weight: .light, quick: true, running: [member(.light)], others: 0, policy: strict, resources: calm())
        #expect(d.block == .full(running: 1, limit: 1))
    }

    @Test func mixedWeightsShareWhileMemoryAllows() {
        // 24 GB, 8 used: the hold line (85%) leaves about 12 GB.
        #expect(HeavyJobPool.decide(weight: .standard, quick: false, running: [member(.standard)], others: 0, policy: shared,
                                    resources: calm()).block == nil)
        #expect(HeavyJobPool.decide(weight: .light, quick: false, running: [member(.standard)], others: 0, policy: shared,
                                    resources: calm()).block == nil)
        // 18 used: about 2.4 GB left, not enough for a standard job beside one.
        let tight = HeavyJobPool.decide(weight: .standard, quick: false, running: [member(.standard)], others: 0, policy: shared,
                                        resources: calm(usedGiB: 18))
        guard case .memory = tight.block else { Issue.record("expected a memory wait, got \(String(describing: tight.block))"); return }
    }

    @Test func exclusiveJobsRunAlone() {
        let beside = HeavyJobPool.decide(weight: .light, quick: true, running: [member(.exclusive)], others: 0, policy: shared, resources: calm())
        #expect(beside.block == .exclusiveRunning("job"))
        let alone = HeavyJobPool.decide(weight: .exclusive, quick: false, running: [member(.light)], others: 0, policy: shared, resources: calm())
        #expect(alone.block == .waitsForIdle(running: 1))
        // A heavy process outside JoinerCode counts as running too.
        #expect(HeavyJobPool.decide(weight: .exclusive, quick: false, running: [], others: 1, policy: shared, resources: calm()).block
                == .waitsForIdle(running: 1))
    }

    @Test func pressureOrSwapGrowthStopsASecondJob() {
        var warn = calm()
        warn.pressure = .warning
        guard case .pressure = HeavyJobPool.decide(weight: .light, quick: false, running: [member(.light)], others: 0, policy: shared,
                                                   resources: warn).block else { Issue.record("warning pressure should hold"); return }
        var swap = calm()
        swap.swapGrowing = true
        guard case .pressure = HeavyJobPool.decide(weight: .light, quick: false, running: [member(.light)], others: 0, policy: shared,
                                                   resources: swap).block else { Issue.record("swap growth should hold"); return }
    }

    @Test func shortLightJobRidesAlongAFullPoolOnce() {
        let full = [member(.standard), member(.standard)]
        let quick = HeavyJobPool.decide(weight: .light, quick: true, running: full, others: 0, policy: shared, resources: calm(usedGiB: 4))
        #expect(quick.block == nil && quick.rideAlong)
        // Not a long one, not a standard one, not a second ride-along.
        #expect(HeavyJobPool.decide(weight: .light, quick: false, running: full, others: 0, policy: shared, resources: calm(usedGiB: 4)).block
                == .full(running: 2, limit: 2))
        #expect(HeavyJobPool.decide(weight: .standard, quick: true, running: full, others: 0, policy: shared, resources: calm(usedGiB: 4)).block
                == .full(running: 2, limit: 2))
        let withRider = [member(.standard), member(.light, rodeAlong: true)]
        #expect(HeavyJobPool.decide(weight: .light, quick: true, running: withRider, others: 0, policy: shared, resources: calm(usedGiB: 4)).block
                == .full(running: 2, limit: 2))
    }

    @Test func weightsByKind() {
        #expect(HeavyJobPool.weight(kind: .swiftBuild, command: "swift build --target JoinerSystem", announced: false) == .light)
        #expect(HeavyJobPool.weight(kind: .swiftBuild, command: "swift test --filter BuildPoolTests", announced: false) == .light)
        #expect(HeavyJobPool.weight(kind: .swiftBuild, command: "swift test", announced: false) == .standard)
        #expect(HeavyJobPool.weight(kind: .xcodebuild, command: "xcodebuild build -scheme App", announced: false) == .standard)
        #expect(HeavyJobPool.weight(kind: .archive, command: "xcodebuild archive", announced: false) == .exclusive)
        #expect(HeavyJobPool.weight(kind: .gradle, command: "./gradlew assembleDebug", announced: false) == .exclusive)
        // UI tests on a simulator reserve their own cost only: the simulator is counted by the device budget.
        #expect(HeavyJobPool.weight(kind: .other, command: "ember slim build + paywall UI tests (iPad)", announced: true) == .standard)
        #expect(HeavyJobPool.weight(kind: .other, command: "tennis #109 Blender player export", announced: true) == .exclusive)
        #expect(HeavyJobPool.weight(kind: .other, command: "mirror #77 core+app tests", announced: true) == .standard)
        #expect(HeavyJobPool.isQuick(kind: .swiftBuild, command: "swiftc -typecheck a.swift", expected: nil))
        #expect(!HeavyJobPool.isQuick(kind: .swiftBuild, command: "swift build", expected: nil))
        #expect(HeavyJobPool.isQuick(kind: .xcodebuild, command: "xcodebuild build", expected: 30))
    }

    @Test func oldPoliciesMoveToTheSharedPool() {
        #expect(AdmissionPolicy.default.migratedToSharedPool().heavyJobLimit == 2)
        #expect(AdmissionPolicy.default.migratedToSharedPool().heavyJobMode == .shared)
        var raised = AdmissionPolicy.default
        raised.maxConcurrentHeavyJobs = 4
        #expect(raised.migratedToSharedPool().maxConcurrentHeavyJobs == 3)
        var strict = AdmissionPolicy.recommended
        strict.heavyJobMode = .strict
        #expect(strict.migratedToSharedPool() == strict)
        #expect(strict.heavyJobLimit == 1)
    }

    // MARK: The controller

    func make(_ policy: AdmissionPolicy = .recommended, monitor: FakeMonitor = FakeMonitor()) -> AdmissionController {
        AdmissionController(policy: policy, monitor: monitor, inspector: ScanInspector(),
                            recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
    }

    @Test func twoStandardJobsRunTogetherWhenMemoryAllows() async throws {
        let c = make()
        let a = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build -scheme A", sessionID: "a", timeout: .zero))
        let b = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build -scheme B", sessionID: "b", timeout: .zero))
        #expect(a.weight == .standard && b.weight == .standard)
        // The pool is full at two.
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build -scheme C", sessionID: "c", timeout: .zero) == nil)
    }

    @Test func strictPolicyKeepsOneAtATime() async throws {
        var strict = AdmissionPolicy.recommended
        strict.heavyJobMode = .strict
        let c = make(strict)
        _ = try #require(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target A", sessionID: "a", timeout: .zero))
        #expect(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target B", sessionID: "b", timeout: .zero) == nil)
    }

    @Test func pressureStopsASecondJobUntilItEases() async throws {
        let monitor = FakeMonitor()
        let c = make(monitor: monitor)
        _ = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build -scheme A", sessionID: "a", timeout: .zero))
        var warn = FakeMonitor.calm()
        warn.memoryPressure = .warning
        monitor.snap = warn
        #expect(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target B", sessionID: "b", timeout: .milliseconds(150)) == nil)
        monitor.snap = FakeMonitor.calm()
        #expect(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target B", sessionID: "b", timeout: .seconds(2)) != nil)
    }

    @Test func exclusiveJobWaitsForTheRunningOnesAndIsNotStarved() async throws {
        let c = make()
        let a = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build -scheme A", sessionID: "a", timeout: .zero))
        let archive = Task { await c.acquireHeavyJob(kind: .archive, command: "xcodebuild archive", sessionID: "e", timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await c.queuedJobCount == 1)
        // Light jobs that fit go ahead of the waiting archive, a few times.
        for i in 0..<AdmissionController.maxQuickPasses {
            let l = await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target L\(i)", sessionID: "l\(i)", timeout: .milliseconds(300))
            let t = try #require(l, "light job \(i) should pass the waiting archive")
            await c.release(t)
        }
        // Then the archive is next: the late light job waits, the pool drains, the archive runs alone.
        let late = Task { await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target late", sessionID: "late", timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await c.queuedJobCount == 2)
        await c.release(a)
        let e = try #require(await archive.value)
        #expect(e.weight == .exclusive)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await c.queuedJobCount == 1, "nothing runs beside the archive")
        await c.release(e)
        #expect(await late.value != nil)
    }

    @Test func snapshotShowsReasonsReservationsAndRecentJobs() async throws {
        let c = make()
        let a = try #require(await c.acquireHeavyJob(kind: .archive, command: "xcodebuild archive", sessionID: "a", timeout: .zero))
        let waiting = Task { await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target B", sessionID: "b", timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        let snap = await c.currentSnapshot()
        let running = try #require(snap.heavyJobs.first { $0.phase == .running })
        #expect(running.weight == .exclusive && running.reservedBytes == HeavyJobPool.reservedBytes(.exclusive))
        let queued = try #require(snap.heavyJobs.first { $0.phase == .queued })
        #expect(queued.weight == .light)
        #expect(queued.waitReason?.contains("exclusive") == true)
        #expect(queued.estimatedStartAt != nil)
        try await Task.sleep(for: .milliseconds(1100))
        await c.release(a)
        _ = await waiting.value
        let after = await c.currentSnapshot()
        #expect(after.recentHeavyJobs?.first?.command == "xcodebuild archive")
    }

    @Test func changesAreSignalled() async throws {
        let c = make()
        let count = Counter()
        await c.setChangeHandler { count.bump() }
        let t = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "a", timeout: .zero))
        #expect(count.value >= 1)
        let before = count.value
        _ = await c.currentSnapshot()
        #expect(count.value == before, "a snapshot alone signals nothing")
        await c.release(t)
        #expect(count.value > before)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// Jobs and devices are admitted against one memory view: slim simulators and light builds run together
/// while memory has room, and the build pool's reservations count against a device past the floor.
@Suite struct SharedMemoryViewTests {
    static let mib: UInt64 = 1_048_576

    func make(usedGiB: Double) -> (AdmissionController, FakeMonitor, FakeInspector) {
        let m = FakeMonitor(FakeMonitor.calm(usedGiB: usedGiB)), i = FakeInspector()
        return (AdmissionController(policy: .recommended, monitor: m, inspector: i, recheckInterval: .milliseconds(30),
                                    deviceCacheSeconds: 0), m, i)
    }

    func slim(_ c: AdmissionController) async {
        await c.setDeviceMemoryBudget(.standard, simslimInstalled: true)
        await c.setFootprintProvider { ids in
            Dictionary(uniqueKeysWithValues: ids.map { ($0, DeviceFootprint(bytes: 800 * Self.mib, mode: "slim")) })
        }
    }

    @Test func threeSlimSimulatorsAndTwoLightBuildsFit() async throws {
        let (c, _, i) = make(usedGiB: 8)
        await slim(c)
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1"), DeviceLease(id: "E2", platform: .ios, name: "e2")]
        _ = try #require(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target A", sessionID: "a", timeout: .zero))
        _ = try #require(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift test --filter B", sessionID: "b", timeout: .zero))
        await c.expectDeviceFootprint(id: "N3", bytes: 800 * Self.mib)
        #expect(await c.acquireDevice(platform: .ios, id: "N3", name: "n3", sessionID: "s", timeout: .zero) != nil)
    }

    @Test func jobReservationsKeepAThirdSimulatorOut() async throws {
        // 17.5 of 24 GB used: under the 85% line about 2.9 GB are left; two standard jobs set aside 4 GB of it.
        let (c, _, i) = make(usedGiB: 17.5)
        await slim(c)
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1"), DeviceLease(id: "E2", platform: .ios, name: "e2")]
        await c.expectDeviceFootprint(id: "N3", bytes: 800 * Self.mib)
        let a = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build -scheme A", sessionID: "a", timeout: .zero))
        #expect(await c.acquireDevice(platform: .ios, id: "N3", name: "n3", sessionID: "s", timeout: .zero) == nil)
        await c.release(a)
        #expect(await c.acquireDevice(platform: .ios, id: "N3", name: "n3", sessionID: "s", timeout: .zero) != nil)
    }

    // MARK: Run-alone work

    @Test func anAgentCantAskForLessThanRunningAloneForWorkTheOwnerRunsAlone() {
        func w(_ label: String, _ given: HeavyJobWeight?) -> HeavyJobWeight {
            HeavyJobPool.weight(kind: .other, command: label, announced: true, given: given)
        }
        #expect(w("gradle assembleRelease", .standard) == .exclusive)
        #expect(w("ffmpeg 4K encode", .light) == .exclusive)
        #expect(w("app build", .light) == .light)
        #expect(w("app build", .exclusive) == .exclusive)
        #expect(w("app build", nil) == .standard)
        // "render" is only a guess from the label: an explicit weight corrects it.
        #expect(w("fix render loop tests", nil) == .exclusive)
        #expect(w("fix render loop tests", .standard) == .standard)
        #expect(HeavyJobPool.weight(kind: .gradle, command: "./gradlew test", announced: false, given: .light) == .exclusive)
    }

    func slot(_ c: AdmissionController, _ s: SessionID, label: String = "app build") async throws -> HeavyJobTicket {
        try #require(await c.acquireHeavyJob(kind: .other, command: "\(label) \(s)", sessionID: s, announced: true, timeout: .zero))
    }

    func gradle(_ c: AdmissionController, _ s: SessionID) async -> HeavyJobTicket? {
        await c.acquireHeavyJob(kind: .gradle, command: "./gradlew test", sessionID: s, timeout: .seconds(20))
    }

    /// Room for two slots, so only the run-alone rule decides.
    func roomy() -> AdmissionController { make(usedGiB: 4).0 }

    @Test func gradleInsideAStandardSlotWaitsUntilItIsAloneAndNothingStartsBesideIt() async throws {
        let c: AdmissionController = roomy()
        let a = try await slot(c, "a"), b = try await slot(c, "b")
        let build = Task { await gradle(c, "a") }
        try await Task.sleep(for: .milliseconds(120))
        #expect(await c.runningTickets.count == 2, "it waits for b's slot")
        // A small job that would fit beside them holds back, or the pool would never empty.
        let late = Task { await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target C", sessionID: "c", timeout: .seconds(20)) }
        try await Task.sleep(for: .milliseconds(120))
        #expect(await c.runningTickets.count == 2)
        let snap: SystemSnapshot = await c.currentSnapshot()
        let reasons: [String] = snap.heavyJobs.filter { (j: HeavyJob) in j.phase == .queued }.compactMap { (j: HeavyJob) in j.waitReason }
        #expect(reasons.contains { $0.contains("Runs alone") } && reasons.contains { $0.contains("goes first") })
        await c.release(b)
        let g = try #require(await build.value)
        #expect(await c.runningTickets.first { $0.id == a.id }?.weight == .exclusive)
        try await Task.sleep(for: .milliseconds(120))
        #expect(await c.queuedJobCount == 1, "nothing starts beside Gradle")
        await c.release(g)
        let still = await c.runningTickets.first { $0.id == a.id }
        await c.release(try #require(still))
        #expect(await late.value != nil)
    }

    /// Each slot waits only to run Gradle alone. Counting the other's empty slot would stop both for good.
    @Test func twoSlotsThatBothWantToRunAloneTakeTurns() async throws {
        let c: AdmissionController = roomy()
        let a = try await slot(c, "a"), b = try await slot(c, "b")
        async let first = gradle(c, "a")
        try await Task.sleep(for: .milliseconds(120))
        let second = Task { await gradle(c, "b") }
        let g = try #require(await first)
        try await Task.sleep(for: .milliseconds(120))
        #expect(await c.queuedJobCount == 1)
        await c.release(g)
        await c.release(a)
        #expect(await second.value != nil)
        #expect(await c.runningTickets.first { $0.id == b.id }?.weight == .exclusive)
    }

    @Test func ordinaryWorkInsideASlotStillStartsAtOnce() async throws {
        let c: AdmissionController = roomy()
        _ = try await slot(c, "a")
        _ = try await slot(c, "b")
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "a", timeout: .zero) != nil)
    }
}
