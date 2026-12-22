import Foundation
import Synchronization
import Testing
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Serialized: `RemoteSimHub` is one per process.
@Suite(.serialized) struct RemoteSimStreamTests {
    private let ref = "mini/11111111-2222-3333-4444-555555555555"

    /// A source that always has another frame, each sent once the last was taken.
    private final class Source: Sendable {
        let sent = Mutex(0), ended = Mutex(false), asked = Mutex("")
        let size: Int
        init(size: Int) { self.size = size }
        func open(_ ref: String) -> AsyncStream<ScreencastRecord> {
            asked.withLock { $0 = ref }
            let (stream, out) = AsyncStream<ScreencastRecord>.makeStream()
            @Sendable func next() {
                let n = sent.withLock { $0 += 1; return $0 }
                out.yield(ScreencastRecord(data: Data([0xFF, UInt8(n & 0xFF)]) + Data(count: size), ack: { next() }))
            }
            out.onTermination = { [self] _ in ended.withLock { $0 = true } }
            next()
            return stream
        }
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func framesFollowTheReaderAndStopWithIt() async throws {
        let source = Source(size: 400_000)
        RemoteSimHub.install { source.open($0) }
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        defer { d.stop(); RemoteSimHub.install(nil) }
        var viewer: TestClient? = try TestClient(path: path)
        UnixSocket.writeAll(try #require(viewer).fd, Data(#"{"simFrames":"\#(ref)"}"#.utf8) + Data([10]))
        // Nobody reads: once the socket is full no more frames are asked for.
        try await until { source.sent.withLock { $0 } > 0 }
        try await Task.sleep(for: .milliseconds(400))
        let stalled = source.sent.withLock { $0 }
        try await Task.sleep(for: .milliseconds(400))
        #expect(source.sent.withLock { $0 } == stalled && stalled < 12, "\(stalled)")
        #expect(source.asked.withLock { $0 } == ref)
        var decoder = ScreencastFraming.Decoder()
        let bytes = try #require(viewer).readBytes { $0.count > 1_500_000 }
        let frames = decoder.push(bytes)
        #expect(frames.count >= 3 && frames.allSatisfy { $0.count == 400_002 })
        #expect(!source.ended.withLock { $0 })
        viewer = nil
        try await until { source.ended.withLock { $0 } }
        #expect(source.ended.withLock { $0 }, "closing the view stops the frames")
    }

    @Test func withoutBuildComputersTheViewCloses() throws {
        RemoteSimHub.install(nil)
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        UnixSocket.writeAll(c.fd, Data(#"{"simFrames":"\#(ref)"}"#.utf8) + Data([10]))
        #expect(c.readBytes(timeout: 2) { _ in false }.isEmpty)
    }

    @Test func onlyTheMacAppGetsTheList() throws {
        RemoteSimHub.install { _ in AsyncStream { $0.finish() } }
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        defer { d.stop(); RemoteSimHub.install(nil) }
        func client(_ kind: ClientKind) throws -> TestClient {
            let c = try TestClient(path: path)
            c.send(.hello(ClientHello(client: kind, clientVersion: "t")))
            _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
            return c
        }
        func list(_ c: TestClient, timeout: TimeInterval = 5) -> [DeviceLease]? {
            var out: [DeviceLease]?
            _ = c.waitEvent(timeout: timeout) { if case .remoteSims(let l) = $0 { out = l; return true }; return false }
            return out
        }
        let mac = try client(.mac), phone = try client(.ios)
        #expect(list(mac) == [])
        let sim = DeviceLease(id: ref, platform: .ios, name: "iPhone 17", since: Date(timeIntervalSince1970: 1_700_000_000), simMode: "slim")
        RemoteSimHub.publish([sim])
        let got = list(mac)
        #expect(got == [sim] && got?.first?.remoteHost == "mini")
        #expect(list(phone, timeout: 0.5) == nil)
        #expect(list(try client(.mac)) == [sim], "a Mac app that connects later gets it too")
    }

    @Test func onlyAHostAndAUdidIsRemote() {
        #expect(DeviceLease.remoteHost(id: ref) == "mini")
        for id in ["11111111-2222-3333-4444-555555555555", "avd:Pixel/9", "emulator-5554", "/11111111-2222-3333-4444-555555555555"] {
            #expect(DeviceLease.remoteHost(id: id) == nil)
        }
    }
}
