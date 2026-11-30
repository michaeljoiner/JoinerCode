import Foundation
import Network
import CoreVideo
import JoinerProcess

/// One live connection to an Android device's screen through the scrcpy server: it pushes the server the
/// installed scrcpy ships, forwards a local port to the device socket, starts the server over `adb shell`,
/// reads the H.264 stream and decodes it with VideoToolbox, all on one private queue. Frames come only
/// when the screen changes (Android encodes nothing for a still screen), so an idle device costs nothing.
/// Input goes back on the control socket.
///
/// All mutable state lives on `queue`.
final class AndroidScreenSession: @unchecked Sendable {
    struct Handlers: Sendable {
        /// A decoded frame, on the session queue.
        var frame: @Sendable (CVPixelBuffer) -> Void
        /// A capture session began with this video size (first start, rotation, fold, display resize).
        var session: @Sendable (CGSize) -> Void
        var info: @Sendable (_ deviceName: String, _ codec: String) -> Void = { _, _ in }
        /// The stream ended, with the reason. Called once.
        var ended: @Sendable (String) -> Void
    }

    enum Failure: Error, CustomStringConvertible {
        case noAdb
        case scrcpy(AndroidTooling.ScrcpyStatus)
        case step(String)

        var description: String {
            switch self {
            case .noAdb: "adb was not found"
            case .scrcpy(.missing): "scrcpy is not installed"
            case .scrcpy(.unsupported(let v)): "scrcpy \(v) is installed; this build speaks the 5.x protocol"
            case .scrcpy(.unknownVersion): "the installed scrcpy did not report its version"
            case .scrcpy: "scrcpy is not usable"
            case .step(let s): s
            }
        }
    }

    let serial: String
    let options: Scrcpy.ServerOptions
    private let handlers: Handlers
    let queue: DispatchQueue

    private var video: Loopback?
    private var control: Loopback?
    private var server: ChildProcessHandle?
    private var forwardPort: UInt16?
    private var adbPath: String?
    private var parser = ScrcpyVideoParser(expectDummyByte: false, expectDeviceMeta: true)
    private let decoder = H264Decoder()
    private var ended = false
    private var decoding = true
    private(set) var videoSize: CGSize?
    /// The server's last output lines, for the reason when it quits.
    private var serverLog: [String] = []
    private var serverLogTail = ""

    init(serial: String, options: Scrcpy.ServerOptions = Scrcpy.ServerOptions(scid: Scrcpy.randomSCID()), handlers: Handlers) {
        self.serial = serial
        self.options = options
        self.handlers = handlers
        queue = DispatchQueue(label: "joiner.android-screen.\(serial)", qos: .userInitiated)
    }

    deinit { server?.terminate() }

    // MARK: Start

    /// Connects and starts streaming. Throws when any step fails; the caller then falls back to screenshots.
    func start() async throws {
        guard let adb = AndroidTooling.adb() else { throw Failure.noAdb }
        queue.sync { adbPath = adb }
        let status = await AndroidTooling.scrcpy()
        guard case .ready(let serverFile, let version) = status else { throw Failure.scrcpy(status) }
        do {
            try await connect(adb: adb, serverFile: serverFile, version: version)
        } catch {
            stop()
            throw error
        }
    }

    private func connect(adb: String, serverFile: String, version: Scrcpy.Version) async throws {
        let jar = Scrcpy.devicePath(version: version)
        let push = await ChildProcess.run(ChildProcessSpec(executable: adb, arguments: ["-s", serial, "push", serverFile, jar], timeout: .seconds(30)))
        guard push.succeeded else { throw Failure.step("pushing the scrcpy server failed: \(Self.lastLine(push.stderrText + push.stdoutText))") }
        try Task.checkCancellation()

        let socket = Scrcpy.socketName(scid: options.scid)
        let fwd = await ChildProcess.run(ChildProcessSpec(executable: adb, arguments: ["-s", serial, "forward", "tcp:0", "localabstract:" + socket], timeout: .seconds(10)))
        guard fwd.succeeded, let port = UInt16(fwd.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Failure.step("adb forward failed: \(Self.lastLine(fwd.stderrText))")
        }
        queue.sync { forwardPort = port }
        try Task.checkCancellation()

        let args = ["-s", serial] + Scrcpy.serverShellArguments(jar: jar, version: version, options: options)
        let handle = try ChildProcess.start(ChildProcessSpec(executable: adb, arguments: args, collectOutput: false)) { [weak self] chunk, _ in
            guard let self else { return }
            self.queue.async { self.noteServerOutput(chunk) }
        }
        queue.sync { server = handle }
        Task { [weak self] in
            _ = await handle.wait()
            guard let self else { return }
            self.queue.async { self.end("the scrcpy server stopped" + self.logSuffixOnQueue) }
        }

        // adb accepts the local connection before the device socket exists and then drops it, so the
        // server's first byte is what says the tunnel is up. Retry until it comes (the server's JVM takes
        // a moment to start).
        var first: Loopback?
        for _ in 0..<100 {
            try Task.checkCancellation()
            if !handle.isRunning { throw Failure.step("the scrcpy server quit" + serverLogSuffix) }
            let conn = Loopback(port: port, queue: queue)
            if await conn.open(timeout: .seconds(2)), await conn.receive(exactly: 1) != nil { first = conn; break }
            conn.close()
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let video = first else { throw Failure.step("the scrcpy server did not answer" + serverLogSuffix) }
        let control = Loopback(port: port, queue: queue, noDelay: true)
        guard await control.open(timeout: .seconds(5)) else {
            video.close()
            throw Failure.step("the control socket did not open")
        }
        let stillOpen = queue.sync { () -> Bool in
            guard !ended else { return false }
            self.video = video
            self.control = control
            return true
        }
        guard stillOpen else {
            video.close(); control.close()
            throw Failure.step("the scrcpy server stopped" + serverLogSuffix)
        }
        if Task.isCancelled { stop(); throw CancellationError() }
        queue.async {
            self.pumpVideo()
            self.pumpControl()
        }
    }

    /// The server's last lines as a reason suffix. Not on the queue.
    private var serverLogSuffix: String { queue.sync { logSuffixOnQueue } }

    private var logSuffixOnQueue: String {
        let lines = serverLog.suffix(3)
        return lines.isEmpty ? "" : ": " + lines.joined(separator: " / ")
    }

    private func noteServerOutput(_ chunk: Data) {
        serverLogTail += String(decoding: chunk, as: UTF8.self)
        var lines = serverLogTail.components(separatedBy: "\n")
        serverLogTail = lines.removeLast()
        serverLog += lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if serverLog.count > 20 { serverLog.removeFirst(serverLog.count - 20) }
    }

    static func lastLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "no output"
    }

    // MARK: Streaming (on queue)

    private func pumpVideo() {
        guard !ended, let video else { return }
        video.connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, complete, error in
            guard let self, !self.ended else { return }
            if let data, !data.isEmpty { self.handleVideo(data) }
            if let error { self.end("the video stream failed: \(error)"); return }
            if complete { self.end("the device closed the video stream"); return }
            self.pumpVideo()
        }
    }

    /// Device messages (clipboard, HID output) are not used; reading them keeps the server from blocking.
    private func pumpControl() {
        guard !ended, let control else { return }
        control.connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] _, _, complete, error in
            guard let self, !self.ended else { return }
            if complete || error != nil { self.end("the device closed the control socket"); return }
            self.pumpControl()
        }
    }

    private func handleVideo(_ data: Data) {
        let events: [ScrcpyVideoParser.Event]
        do { events = try parser.feed(data) } catch {
            end("\(error)")
            return
        }
        for e in events {
            switch e {
            case .deviceName(let name):
                handlers.info(name, "")
            case .codec(let id):
                guard id == Scrcpy.codecH264 else { end("unexpected codec \(Scrcpy.codecName(id))"); return }
                handlers.info("", Scrcpy.codecName(id))
            case .session(let w, let h):
                let size = CGSize(width: w, height: h)
                videoSize = size
                handlers.session(size)
            case .packet(let p):
                if p.config {
                    if !decoder.configure(p.data) { end("the video configuration could not be read"); return }
                } else if decoding, let image = decoder.decode(p.data, keyFrame: p.keyFrame, pts: p.pts) {
                    handlers.frame(image)
                }
            }
        }
    }

    /// Stops decoding (packets are still read and dropped) while nobody can see the picture. Turning it
    /// back on asks the device for a fresh capture, so the next frame is a key frame.
    func setDecoding(_ on: Bool) {
        queue.async {
            guard self.decoding != on else { return }
            self.decoding = on
            if on { self.sendNow(ScrcpyControl.resetVideo()) }
        }
    }

    // MARK: Input

    func send(_ message: Data) { queue.async { self.sendNow(message) } }

    private func sendNow(_ message: Data) {
        guard !ended, let control else { return }
        control.connection.send(content: message, completion: .contentProcessed { _ in })
    }

    /// Current video size, read on the queue.
    func currentVideoSize() -> CGSize? { queue.sync { videoSize } }

    // MARK: Stop

    /// Closes everything. Safe to call more than once and from any thread.
    func stop() { queue.async { self.end(nil) } }

    private func end(_ reason: String?) {
        guard !ended else { return }
        ended = true
        video?.close(); control?.close()
        video = nil; control = nil
        decoder.invalidate()
        server?.terminate()
        server = nil
        if let port = forwardPort, let adb = adbPath {
            let serial = serial
            Task.detached {
                _ = await ChildProcess.run(ChildProcessSpec(executable: adb, arguments: ["-s", serial, "forward", "--remove", "tcp:\(port)"], timeout: .seconds(5)))
            }
        }
        forwardPort = nil
        handlers.ended(reason ?? "stopped")
    }
}

/// A TCP connection to the local end of an adb forward.
final class Loopback: @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue

    init(port: UInt16, queue: DispatchQueue, noDelay: Bool = false) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = noDelay
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredInterfaceType = .loopback
        connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(integerLiteral: port), using: params)
        self.queue = queue
    }

    /// True once connected; false on failure or after `timeout`.
    func open(timeout: Duration) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: if once.take() { c.resume(returning: true) }
                case .failed, .cancelled: if once.take() { c.resume(returning: false) }
                case .waiting: if once.take() { self?.connection.cancel(); c.resume(returning: false) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout.seconds) { [weak self] in
                if once.take() { self?.connection.cancel(); c.resume(returning: false) }
            }
        }
    }

    /// Exactly `n` bytes, or nil at end of stream or on error.
    func receive(exactly n: Int) async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            connection.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, error in
                c.resume(returning: error == nil && data?.count == n ? data : nil)
            }
        }
    }

    func close() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    /// True the first time only.
    func take() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
