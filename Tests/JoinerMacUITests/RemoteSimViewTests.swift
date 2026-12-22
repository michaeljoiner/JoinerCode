import AppKit
import Darwin
import Foundation
import JoinerProtocol
import Synchronization
import Testing
@testable import JoinerMacUI

private final class Flag: Sendable {
    private let on = Mutex(false)
    func set() { on.withLock { $0 = true } }
    var isSet: Bool { on.withLock { $0 } }
}

@Suite @MainActor struct RemoteSimViewTests {
    private let id = "mini/11111111-2222-3333-4444-555555555555"

    private func at(_ x: CGFloat, _ y: CGFloat) -> SimTouchPoint {
        SimTouchPoint(surfaceUnit: .zero, target: 0x32, points: CGPoint(x: x, y: y))
    }

    @Test func inputGoesOutInOrderAndTypingIsJoined() async throws {
        var calls: [String] = []
        let route = RemoteSimInput(id: id) { tool, a in
            #expect((a["udid"] ?? a["device"]) as? String == self.id)
            calls.append(tool + " " + ["x", "fromX", "toY", "text", "keycode", "button"].compactMap { k in a[k].map { "\($0)" } }.joined(separator: ","))
            try? await Task.sleep(for: .milliseconds(20))
        }
        route.touch(.began, at: at(10, 20))
        route.touch(.ended, at: at(10, 20))
        for u: UInt32 in [0x0B, 0x0C] { route.key(usage: u, down: true); route.key(usage: u, down: false) }
        route.key(usage: 0xE1, down: true)
        route.key(usage: 0x1E, down: true)
        route.key(usage: 0xE1, down: false)
        route.key(usage: 0x2A, down: true)
        route.touch(.began, at: at(10, 200))
        route.touch(.moved, at: at(10, 60))
        route.touch(.ended, at: at(10, 50))
        #expect(route.press(.home) && !route.press(.volumeUp))
        // Command shortcuts can't be sent, so they aren't typed as letters either.
        route.key(usage: 0xE3, down: true)
        route.key(usage: 0x04, down: true)
        for _ in 0..<100 where calls.count < 5 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(calls == ["ui_tap 10.0", "sim_type hi!", "sim_type 42", "sim_swipe 10.0,60.0", "sim_home home"], "\(calls)")
    }

    @Test func keysTypeTheUSLayout() {
        #expect(SimKeys.character(usage: 0x04, shift: false) == "a")
        #expect(SimKeys.character(usage: 0x04, shift: true) == "A")
        #expect(SimKeys.character(usage: 0x04, shift: true, capsLock: true) == "a")
        #expect(SimKeys.character(usage: 0x27, shift: true) == ")")
        #expect(SimKeys.character(usage: 0x31, shift: false) == "\\")
        #expect(SimKeys.character(usage: 0x28, shift: false) == nil)
    }

    private func jpeg(_ width: Int, _ height: Int, gray: CGFloat) throws -> Data {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<width { for y in 0..<height { rep.setColor(NSColor(deviceRed: gray, green: gray, blue: gray, alpha: 1), atX: x, y: y) } }
        return try #require(rep.representation(using: .jpeg, properties: [:]))
    }

    /// The daemon's side of the connection, by hand.
    @Test func readsFramesFromTheSocketAndClosesIt() async throws {
        let path = "/private/tmp/jc-sv-\(UUID().uuidString.prefix(8)).sock"
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(server); unlink(path) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        try #require(bound == 0 && listen(server, 1) == 0)
        let image = try jpeg(60, 130, gray: 0.5)
        let seen = Task.detached { () -> (line: String, closed: Bool) in
            let c = accept(server, nil, nil)
            defer { close(c) }
            var b = [UInt8](repeating: 0, count: 1024)
            let n = read(c, &b, b.count)
            let len = UInt32(image.count).bigEndian
            let record = withUnsafeBytes(of: len) { Data($0) } + image
            _ = record.withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
            return (String(decoding: b[0..<max(0, n)], as: UTF8.self), read(c, &b, b.count) == 0)
        }
        var size: CGSize?
        for await f in RemoteSimView.frames(id, socketPath: path) { size = f.native; break }
        #expect(size == CGSize(width: 60, height: 130))
        let s = await seen.value
        let asked = (try? JSONSerialization.jsonObject(with: Data(s.line.utf8))) as? [String: String]
        #expect(asked == ["simFrames": id])
        #expect(s.closed, "leaving closes the connection")
    }

    @Test func thePreviewShowsRemoteFramesOnlyWhileWatched() async throws {
        let source = LiveDevicePreviewSource()
        // Other tests in this process make an app object, which counts as hidden and stops the frames.
        source.activity = AppActivity(followsApp: false)
        let a = try #require(LiveDevicePreviewSource.decode(jpeg(1206, 2622, gray: 0.4), maxPixel: 400))
        let b = try #require(LiveDevicePreviewSource.decode(jpeg(1206, 2622, gray: 0.8), maxPixel: 400))
        var opened = 0
        let ended = Flag()
        source.remoteFrames = { _ in
            opened += 1
            let (s, c) = AsyncStream<LiveDevicePreviewSource.Frame>.makeStream()
            for f in [a, a, b] { c.yield(f) }
            c.onTermination = { _ in ended.set() }
            return s
        }
        let lease = DeviceLease(id: id, platform: .ios, name: "iPhone 17")
        let watching = Task { @MainActor in
            var n = 0
            for await _ in source.frames(for: lease) { n += 1; if n == 2 { break } }
            return n
        }
        for _ in 0..<100 where source.tapSpace(for: lease) == nil { try await Task.sleep(for: .milliseconds(10)) }
        let space = source.tapSpace(for: lease)
        #expect(space == nil || space == CGSize(width: 402, height: 874), "\(String(describing: space))")
        try await Task.sleep(for: .milliseconds(200))
        watching.cancel()
        for _ in 0..<100 where !ended.isSet { try await Task.sleep(for: .milliseconds(10)) }
        #expect(opened == 1 && ended.isSet)
    }

    @Test func theTileNamesTheMac() {
        #expect(SimModeText.place(DeviceLease(id: id, platform: .ios, name: "iPhone 17", simMode: "slim")) == "mini · Slim")
        #expect(SimModeText.place(DeviceLease(id: "11111111-2222-3333-4444-555555555555", platform: .ios, name: "iPhone 17")) == nil)
    }
}
