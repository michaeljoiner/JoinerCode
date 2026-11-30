import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// Run times per command signature survive a daemon restart through a small JSON file.
@Suite struct RunTimeHistoryTests {
    func tempFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "runtimes\(UInt32.random(in: 0..<10_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "slot-times.json")
    }

    func make() -> AdmissionController {
        AdmissionController(policy: .default, monitor: FakeMonitor(), inspector: ScanInspector(),
                            recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
    }

    @Test func aFinishedRunIsSavedAndReadBackByTheNextDaemon() async throws {
        let url = try tempFile()
        let first = make()
        await first.restoreRunTimes(from: url)   // no file yet: empty history, no error
        let cmd = "xcrun swift build --target JoinerSystem"
        let t = try #require(await first.acquireHeavyJob(kind: .swiftBuild, command: cmd, sessionID: "s1", hook: true,
                                                         toolUseID: "a", timeout: .zero))
        try await Task.sleep(for: .milliseconds(1100))
        await first.hookCallEnded(session: "s1", toolUseID: "a")
        #expect(await first.runningTickets.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path))
        _ = t

        let second = make()
        #expect(await second.typicalSeconds(kind: .swiftBuild, command: cmd) == nil)
        await second.restoreRunTimes(from: url)
        let secs = try #require(await second.typicalSeconds(kind: .swiftBuild, command: cmd))
        #expect(secs >= 1 && secs < 5)
    }

    @Test func aCorruptFileIsAnEmptyHistory() async throws {
        let url = try tempFile()
        try Data("{not json".utf8).write(to: url)
        let c = make()
        await c.restoreRunTimes(from: url)
        #expect(await c.typicalSeconds(kind: .swiftBuild, command: "swift build") == nil)
    }

    @Test func badValuesAreIgnoredAndKeysAreCapped() async throws {
        let url = try tempFile()
        let key = AdmissionController.durationKey(kind: .swiftBuild, command: "swift build")
        var runs: [String: AdmissionController.PersistedRunTimes.Entry] = [
            key: .init(seconds: [-3, 0, 1e9, 120, 180, 240], lastRun: Date()),
        ]
        for i in 0..<(AdmissionController.historyKeysKept + 20) {
            runs["other:\(i):"] = .init(seconds: [60], lastRun: Date(timeIntervalSince1970: Double(i)))
        }
        try JSONEncoder().encode(AdmissionController.PersistedRunTimes(runs: runs)).write(to: url)
        let c = make()
        await c.restoreRunTimes(from: url)
        #expect(await c.typicalSeconds(kind: .swiftBuild, command: "swift build") == 180)
        // The oldest signatures go once the cap is reached; the most recent one stays.
        #expect(await c.historyKeyCount == AdmissionController.historyKeysKept)
    }
}
