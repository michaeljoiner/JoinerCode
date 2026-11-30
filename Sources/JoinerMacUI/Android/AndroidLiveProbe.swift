import Foundation
import CoreImage
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

/// Debug check of the live Android path against a real device or emulator, off unless
/// JOINER_ANDROID_PROBE_SERIAL names an adb serial. It connects exactly as the panel does, saves the first
/// few decoded frames as PNG into JOINER_ANDROID_PROBE_DIR (default: the system temp folder) and reports
/// frame size, codec and timing. It sends nothing to the device: no input, and the server is started with
/// power_on=false, so the screen is not woken either.
enum AndroidLiveProbe {
    static let serialVariable = "JOINER_ANDROID_PROBE_SERIAL"
    static let directoryVariable = "JOINER_ANDROID_PROBE_DIR"

    struct Report: Sendable, CustomStringConvertible {
        var serial: String
        var scrcpy: String
        var deviceName = ""
        var codec = ""
        var sessions: [CGSize] = []
        var connectSeconds: Double?
        var firstFrameSeconds: Double?
        var frames = 0
        var frameSize: CGSize?
        var saved: [String] = []
        var meanFrameGapMs: Double?
        var error: String?

        var description: String {
            var lines = ["android live probe: \(serial)", "  scrcpy: \(scrcpy)"]
            if !deviceName.isEmpty { lines.append("  device: \(deviceName)") }
            if !codec.isEmpty { lines.append("  codec: \(codec)") }
            if !sessions.isEmpty { lines.append("  sessions: " + sessions.map { "\(Int($0.width))x\(Int($0.height))" }.joined(separator: ", ")) }
            if let c = connectSeconds { lines.append(String(format: "  connected in %.2f s", c)) }
            if let f = firstFrameSeconds { lines.append(String(format: "  first frame %.2f s after start", f)) }
            lines.append("  frames decoded: \(frames)" + (frameSize.map { " at \(Int($0.width))x\(Int($0.height))" } ?? ""))
            if let g = meanFrameGapMs { lines.append(String(format: "  mean gap between frames: %.1f ms", g)) }
            lines += saved.map { "  saved \($0)" }
            if let error { lines.append("  error: \(error)") }
            return lines.joined(separator: "\n")
        }
    }

    /// Nil when the variable is unset.
    static var requestedSerial: String? {
        ProcessInfo.processInfo.environment[serialVariable].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Runs the probe: waits up to `seconds` for `saveFrames` frames, saves them, stops the server.
    static func run(serial: String, saveFrames: Int = 3, seconds: Double = 8,
                    directory: String = ProcessInfo.processInfo.environment[directoryVariable] ?? NSTemporaryDirectory()) async -> Report {
        let status = await AndroidTooling.scrcpy()
        var report = Report(serial: serial, scrcpy: "\(status)")
        let collector = Collector(limit: saveFrames)
        let t0 = ContinuousClock.now
        let session = AndroidScreenSession(serial: serial, handlers: .init(
            frame: { collector.frame($0) },
            session: { collector.session($0) },
            info: { collector.info($0, $1) },
            ended: { collector.end($0) }))
        do {
            try await session.start()
        } catch {
            report.error = "\(error)"
            return report
        }
        report.connectSeconds = (ContinuousClock.now - t0).secondsDouble
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline, !collector.done {
            try? await Task.sleep(for: .milliseconds(50))
        }
        session.stop()
        let snap = collector.snapshot()
        report.deviceName = snap.name; report.codec = snap.codec; report.sessions = snap.sessions
        report.frames = snap.count
        report.firstFrameSeconds = snap.firstAt.map { ($0 - t0).secondsDouble }
        if snap.times.count > 1 {
            let gaps = zip(snap.times.dropFirst(), snap.times).map { ($0 - $1).secondsDouble * 1000 }
            report.meanFrameGapMs = gaps.reduce(0, +) / Double(gaps.count)
        }
        if let e = snap.endReason, e != "stopped" { report.error = e }
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for (i, pb) in snap.images.enumerated() {
            report.frameSize = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
            let path = (directory as NSString).appendingPathComponent("\(serial)-frame\(i + 1).png")
            if writePNG(pb, to: path) { report.saved.append(path) }
        }
        return report
    }

    /// Saves the frame, or only `crop` of it (video pixels, origin top left) as the panel shows it.
    static func writePNG(_ pb: CVPixelBuffer, crop: CGRect? = nil, to path: String) -> Bool {
        var ci = CIImage(cvPixelBuffer: pb)
        if let crop {
            // Core Image's origin is the bottom left.
            let h = ci.extent.height
            ci = ci.cropped(to: CGRect(x: crop.minX, y: h - crop.maxY, width: crop.width, height: crop.height))
        }
        guard let cg = CIContext().createCGImage(ci, from: ci.extent),
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest)
    }

    private final class Collector: @unchecked Sendable {
        struct Snapshot {
            var images: [CVPixelBuffer]; var times: [ContinuousClock.Instant]; var firstAt: ContinuousClock.Instant?
            var count: Int; var sessions: [CGSize]; var name: String; var codec: String; var endReason: String?
        }
        private let lock = NSLock()
        private let limit: Int
        private var s = Snapshot(images: [], times: [], firstAt: nil, count: 0, sessions: [], name: "", codec: "", endReason: nil)
        init(limit: Int) { self.limit = limit }

        func frame(_ pb: CVPixelBuffer) {
            lock.withLock {
                s.count += 1
                s.times.append(.now)
                if s.firstAt == nil { s.firstAt = .now }
                if s.images.count < limit { s.images.append(pb) }
            }
        }
        func session(_ size: CGSize) { lock.withLock { s.sessions.append(size) } }
        func info(_ name: String, _ codec: String) {
            lock.withLock {
                if !name.isEmpty { s.name = name }
                if !codec.isEmpty { s.codec = codec }
            }
        }
        func end(_ reason: String) { lock.withLock { s.endReason = reason } }
        var done: Bool { lock.withLock { s.images.count >= limit || s.endReason != nil } }
        func snapshot() -> Snapshot { lock.withLock { s } }
    }
}

private extension Duration {
    var secondsDouble: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
