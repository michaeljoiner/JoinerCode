import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

private func tempDir() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appending(path: "infra\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

@Suite struct RetentionTests {
    private func make(_ dir: URL, _ name: String, bytes: Int, daysOld: Double, now: Date) throws {
        let u = dir.appending(path: name)
        try Data(count: bytes).write(to: u)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-daysOld * 86400)], ofItemAtPath: u.path)
    }

    @Test func tracesPastTheAgeAndSizeCapsGo() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        try make(dir, "old.trace", bytes: 10, daysOld: 20, now: now)
        try make(dir, "a.trace", bytes: 600, daysOld: 5, now: now)
        try make(dir, "b.trace", bytes: 600, daysOld: 2, now: now)
        let r = Retention.sweepTraces(dir, now: now, maxAge: 14 * 86400, maxBytes: 1000)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        #expect(left == ["b.trace"])   // old by age, a.trace by size (oldest first)
        #expect(r.removed == 2)
    }

    @Test func onlyExitedUntouchedSessionsExpire() {
        let now = Date()
        func s(_ id: String, _ st: SessionState, daysAgo: Double) -> Session {
            var x = Session(projectID: "p", harnessID: "generic", title: id, cwd: "/")
            x.id = id; x.state = st; x.updatedAt = now.addingTimeInterval(-daysAgo * 86400)
            return x
        }
        let list = [s("old-exited", .exited, daysAgo: 40), s("new-exited", .exited, daysAgo: 3),
                    s("old-working", .working, daysAgo: 40), s("old-live", .exited, daysAgo: 40)]
        let ids = Retention.expiredTranscripts(list, liveIDs: ["old-live"], now: now)
        #expect(ids == ["old-exited"])
    }
}

@Suite struct LocalNetworkProbeTests {
    @Test func classifiesConnectResults() {
        #expect(LocalNetworkProbe.classify(connectError: 0) == .reachable)
        #expect(LocalNetworkProbe.classify(connectError: ECONNREFUSED) == .reachable)
        #expect(LocalNetworkProbe.classify(connectError: EHOSTUNREACH) == .blocked)
        #expect(LocalNetworkProbe.classify(connectError: nil) == .inconclusive)
        #expect(LocalNetworkProbe.combine([.blocked, .inconclusive, .blocked]) == .blocked)
        #expect(LocalNetworkProbe.combine([.blocked, .reachable]) == .reachable)
    }

    @Test func onlyAPrivateGatewayOnAnEthernetOrWifiInterfaceCounts() {
        func out(_ gw: String, _ ifc: String) -> String { "   route to: default\n    gateway: \(gw)\n  interface: \(ifc)\n" }
        #expect(LocalNetworkProbe.parseGateway(routeOutput: out("192.168.1.1", "en0")) == "192.168.1.1")
        #expect(LocalNetworkProbe.parseGateway(routeOutput: out("10.0.0.1", "utun4")) == nil)
        #expect(LocalNetworkProbe.parseGateway(routeOutput: out("8.8.8.8", "en0")) == nil)
        #expect(LocalNetworkProbe.isPrivate("172.20.1.1") && !LocalNetworkProbe.isPrivate("172.32.1.1"))
    }

    @Test func recognisesUnreachableHostText() {
        #expect(Daemon.mentionsUnreachableHost("ssh: connect to host 10.0.0.5 port 22: No route to host"))
        #expect(!Daemon.mentionsUnreachableHost("Build finished"))
    }

    @Test func notifyDedupeIgnoresCaseAndPunctuationInsideTheWindow() {
        var d = NotifyDedupe(window: 600)
        let t = Date()
        let first = d.admit("Phone unreachable!", now: t)
        let repeated = d.admit("phone  unreachable", now: t.addingTimeInterval(30))
        let other = d.admit("Something else", now: t.addingTimeInterval(31))
        let later = d.admit("Phone unreachable", now: t.addingTimeInterval(700))
        #expect(first && !repeated && other && later)
    }
}

@Suite struct DaemonLoggerTests {
    @Test func rotationKeepsTwoOldFiles() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "joinerd.log")
        let log = DaemonLogger(fileURL: url, maxBytes: 200, keep: 2)
        for i in 0..<60 { log.log("line \(i) padding padding padding") }
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        #expect(names == ["joinerd.log", "joinerd.log.1", "joinerd.log.2"])
    }

    @Test func stderrFileIsTrimmedToItsNewestLines() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "joinerd.stderr.log")
        let text = (0..<2000).map { "line \($0)\n" }.joined()
        try Data(text.utf8).write(to: url)
        DaemonLogger.trimStderrFile(url, maxBytes: 4000)
        let after = try String(contentsOf: url, encoding: .utf8)
        #expect(after.utf8.count <= 2000)
        #expect(after.hasSuffix("line 1999\n") && after.hasPrefix("line "))
    }
}
