import Foundation
import CoreVideo
import Observation
import os

/// A device's live screen as the views see it: the latest decoded frame, its size and the input methods.
/// One per device, shared by every view showing it (the panel tile, its own window, the studio).
@MainActor
@Observable
final class AndroidScreenStream {
    let deviceID: String
    let serial: String
    /// The video size of the current capture session, in pixels. Changes with rotation and folding.
    private(set) var videoSize: CGSize?
    private(set) var deviceName = ""
    private(set) var codec = ""
    private(set) var ended = false
    private(set) var endReason: String?

    /// A foldable whose guest keeps one display: the folded region (lcd pixels), the lcd size, and the
    /// postures that fold to it. Nil for everything else (other foldables change the display itself,
    /// which arrives as a new session size).
    struct Fold: Equatable, Sendable { var region: CGRect; var lcd: CGSize; var postures: Set<AndroidPosture> }
    private(set) var fold: Fold?
    /// The posture the device last reported (or was set to and confirmed).
    private(set) var posture: AndroidPosture?

    /// The part of the video the panel shows: the folded region while folded, else nil (all of it).
    var visibleRect: CGRect? {
        guard let fold, let posture, fold.postures.contains(posture), let v = videoSize else { return nil }
        return AndroidFoldCrop.visibleRect(video: v, lcd: fold.lcd, region: fold.region)
    }

    /// The size the panel shows, in video pixels.
    var shownSize: CGSize? { visibleRect?.size ?? videoSize }

    func setFold(_ f: Fold?) { if fold != f { fold = f } }
    func notePosture(_ p: AndroidPosture?) { if posture != p { posture = p } }

    @ObservationIgnored private(set) var latest: CVPixelBuffer?
    @ObservationIgnored private var consumers: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private var endWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored fileprivate var session: AndroidScreenSession?
    @ObservationIgnored private let inbox = FrameInbox()
    /// Frames shown, for the probe and diagnostics.
    @ObservationIgnored private(set) var framesShown = 0

    init(deviceID: String, serial: String) {
        self.deviceID = deviceID
        self.serial = serial
    }

    /// Calls `refresh` on the main actor after every new frame. Remove with `removeConsumer`.
    func addConsumer(_ id: UUID, _ refresh: @escaping @MainActor () -> Void) { consumers[id] = refresh }
    func removeConsumer(_ id: UUID) { consumers[id] = nil }

    /// Returns when the stream ends or the calling task is cancelled.
    func waitUntilEnded() async {
        if ended { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                if ended || Task.isCancelled { c.resume() } else { endWaiters[id] = c }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.endWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    private func releaseWaiters() {
        let w = endWaiters; endWaiters = [:]
        for c in w.values { c.resume() }
    }

    // MARK: From the session (any thread)

    /// Keeps only the newest frame and hops to the main actor once per batch, so a busy main thread
    /// never queues a backlog of frames.
    nonisolated fileprivate func receive(_ image: CVPixelBuffer) {
        guard inbox.put(image) else { return }
        Task { @MainActor [weak self] in self?.drainInbox() }
    }

    private func drainInbox() {
        guard let image = inbox.take() else { return }
        latest = image
        framesShown += 1
        for c in consumers.values { c() }
    }

    fileprivate func noteSession(_ size: CGSize) { if videoSize != size { videoSize = size } }

    fileprivate func noteInfo(name: String, codec: String) {
        if !name.isEmpty { deviceName = name }
        if !codec.isEmpty { self.codec = codec }
    }

    fileprivate func noteEnded(_ reason: String) {
        guard !ended else { return }
        ended = true
        endReason = reason
        session = nil
        releaseWaiters()
    }

    // MARK: Input

    /// Whether input can go out now (the stream is up and has a size).
    var canSendInput: Bool { !ended && session != nil && videoSize != nil }

    /// A touch at a video pixel. Moves and ups outside the picture should be clamped by the caller.
    func touch(_ action: ScrcpyControl.TouchAction, at p: CGPoint) {
        guard let s = session, let size = videoSize else { return }
        s.send(ScrcpyControl.touch(action, x: Int(p.x), y: Int(p.y), width: Int(size.width), height: Int(size.height)))
    }

    /// Scroll at a video pixel by wheel notches (positive `v` scrolls content up, as a wheel turned away).
    func scroll(at p: CGPoint, h: Float, v: Float) {
        guard let s = session, let size = videoSize, h != 0 || v != 0 else { return }
        s.send(ScrcpyControl.scroll(x: Int(p.x), y: Int(p.y), width: Int(size.width), height: Int(size.height), h: h, v: v))
    }

    @discardableResult
    func press(_ key: AndroidKey) -> Bool {
        guard let s = session, !ended else { return false }
        s.send(ScrcpyControl.press(keycode: key.rawValue))
        return true
    }

    func key(_ action: ScrcpyControl.KeyAction, _ key: AndroidKey, repeatCount: Int32 = 0) {
        session?.send(ScrcpyControl.key(action, keycode: key.rawValue, repeatCount: repeatCount))
    }

    func type(_ text: String) {
        guard let s = session else { return }
        for chunk in ScrcpyControl.textChunks(text) { s.send(chunk) }
    }

    /// Back, or wakes the screen when it is off (scrcpy's BACK_OR_SCREEN_ON).
    @discardableResult
    func backOrWake() -> Bool {
        guard let s = session, !ended else { return false }
        s.send(ScrcpyControl.backOrScreenOn(.down) + ScrcpyControl.backOrScreenOn(.up))
        return true
    }

    @discardableResult
    func rotate() -> Bool {
        guard let s = session, !ended else { return false }
        s.send(ScrcpyControl.rotateDevice())
        return true
    }

    fileprivate func setDecoding(_ on: Bool) { session?.setDecoding(on) }
}

/// Newest-frame slot between the session queue and the main actor.
private final class FrameInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: CVPixelBuffer?
    private var scheduled = false

    /// Stores the frame; true when the caller should schedule a drain (none is pending).
    func put(_ f: CVPixelBuffer) -> Bool {
        lock.withLock {
            frame = f
            if scheduled { return false }
            scheduled = true
            return true
        }
    }

    func take() -> CVPixelBuffer? {
        lock.withLock {
            scheduled = false
            defer { frame = nil }
            return frame
        }
    }
}

/// Live Android screens by device id. Views attach while they are on screen and detach when they go;
/// the connection closes a moment after the last one leaves (so a view rebuilt in place keeps it), and
/// a stream that ends (device gone, server quit) is dropped. A device where the stream can't start is not
/// tried again for a minute; its views use screenshots meanwhile.
@MainActor
final class AndroidScreenHub {
    static let shared = AndroidScreenHub()
    static let log = Logger(subsystem: "com.joinercode.mac", category: "android-screen")

    private var live: [String: AndroidScreenStream] = [:]
    private var holders: [String: Set<UUID>] = [:]
    private var connecting: [String: Task<AndroidScreenStream?, Never>] = [:]
    private var failures: [String: (reason: String, at: ContinuousClock.Instant)] = [:]
    private var closeTimers: [String: Task<Void, Never>] = [:]
    /// Whether anyone can see the app; streams stop decoding while not.
    private(set) var visible = true
    static let retryAfter: Duration = .seconds(60)
    static let closeGrace: Duration = .seconds(2)

    func stream(for deviceID: String) -> AndroidScreenStream? { live[deviceID].flatMap { $0.ended ? nil : $0 } }

    /// Why the last attempt for the device failed, while it is not being retried.
    func failure(for deviceID: String) -> String? {
        guard let f = failures[deviceID], ContinuousClock.now - f.at < Self.retryAfter else { return nil }
        return f.reason
    }

    /// The device's stream, connecting if needed. Nil when it can't be had (no scrcpy, unsupported
    /// version, device unreachable) or the caller was cancelled.
    func attach(deviceID: String, holder: UUID) async -> AndroidScreenStream? {
        closeTimers.removeValue(forKey: deviceID)?.cancel()
        if let s = stream(for: deviceID) {
            holders[deviceID, default: []].insert(holder)
            return s
        }
        if failure(for: deviceID) != nil { return nil }
        let task = connecting[deviceID] ?? startConnecting(deviceID)
        holders[deviceID, default: []].insert(holder)
        let s = await task.value
        guard let s, !s.ended, !Task.isCancelled else {
            detach(deviceID: deviceID, holder: holder)
            return nil
        }
        return s
    }

    func detach(deviceID: String, holder: UUID) {
        holders[deviceID]?.remove(holder)
        guard holders[deviceID]?.isEmpty ?? true else { return }
        holders[deviceID] = nil
        closeTimers[deviceID]?.cancel()
        closeTimers[deviceID] = Task { [weak self] in
            try? await Task.sleep(for: Self.closeGrace)
            guard !Task.isCancelled else { return }
            self?.closeIfUnused(deviceID)
        }
    }

    private func closeIfUnused(_ deviceID: String) {
        closeTimers[deviceID] = nil
        guard holders[deviceID] == nil else { return }
        connecting.removeValue(forKey: deviceID)?.cancel()
        if let s = live.removeValue(forKey: deviceID) { s.session?.stop() }
    }

    /// Drops a device that went away.
    func forget(_ deviceID: String) {
        holders[deviceID] = nil
        failures[deviceID] = nil
        closeIfUnused(deviceID)
    }

    /// The app became visible or hidden: decode only while someone can see it.
    func setVisible(_ on: Bool) {
        guard visible != on else { return }
        visible = on
        for s in live.values { s.setDecoding(on) }
    }

    private func startConnecting(_ deviceID: String) -> Task<AndroidScreenStream?, Never> {
        let task = Task { @MainActor [weak self] () -> AndroidScreenStream? in
            defer { self?.connecting[deviceID] = nil }
            guard let serial = await AndroidTooling.serial(for: deviceID) else {
                self?.noteFailure(deviceID, "the device is not reachable over adb")
                return nil
            }
            let stream = AndroidScreenStream(deviceID: deviceID, serial: serial)
            let session = AndroidScreenSession(serial: serial, handlers: .init(
                frame: { [weak stream] image in stream?.receive(image) },
                session: { [weak stream] size in
                    let s = stream
                    Task { @MainActor in s?.noteSession(size) }
                },
                info: { [weak stream] name, codec in
                    let s = stream
                    Task { @MainActor in s?.noteInfo(name: name, codec: codec) }
                },
                ended: { [weak stream] reason in
                    let s = stream
                    Task { @MainActor in
                        guard let s else { return }
                        s.noteEnded(reason)
                        AndroidScreenHub.shared.streamEnded(s, reason)
                    }
                }))
            stream.session = session
            do {
                try await session.start()
            } catch {
                stream.noteEnded("\(error)")
                if !(error is CancellationError) { self?.noteFailure(deviceID, "\(error)") }
                return nil
            }
            guard let self, !Task.isCancelled else { session.stop(); return nil }
            if !self.visible { session.setDecoding(false) }
            self.failures[deviceID] = nil
            self.live[deviceID] = stream
            // Folding: what the AVD declares, and where the device is now.
            Task { @MainActor [weak stream] in
                guard let avd = await AndroidTooling.avd(forDevice: deviceID), avd.foldable else { return }
                if let r = avd.foldedRegion, let lcd = avd.screen { stream?.setFold(.init(region: r, lcd: lcd, postures: avd.foldedPostures)) }
                stream?.notePosture(await AndroidTooling.devicePosture(device: deviceID))
            }
            Self.log.info("android screen \(serial, privacy: .public) streaming")
            return stream
        }
        connecting[deviceID] = task
        return task
    }

    private func noteFailure(_ deviceID: String, _ reason: String) {
        failures[deviceID] = (reason, .now)
        Self.log.info("android screen \(deviceID, privacy: .public) unavailable: \(reason, privacy: .public)")
    }

    private func streamEnded(_ stream: AndroidScreenStream, _ reason: String) {
        guard live[stream.deviceID] === stream else { return }
        live[stream.deviceID] = nil
        Self.log.info("android screen \(stream.serial, privacy: .public) ended: \(reason, privacy: .public)")
        // A stream that died on its own (not closed by us) waits before the next try, so a device that
        // keeps failing doesn't restart the server on every view rebuild.
        if reason != "stopped" { failures[stream.deviceID] = (reason, .now) }
    }
}
