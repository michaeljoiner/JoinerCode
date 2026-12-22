import SwiftUI
import AppKit
import ImageIO
import JoinerProtocol
import JoinerProcess

public enum DeviceAction: String, Sendable, CaseIterable {
    case home, rotate, screenshot, record
    public var title: String {
        switch self { case .home: "Home"; case .rotate: "Rotate"; case .screenshot: "Screenshot"; case .record: "Record" }
    }
}

/// Where the Devices panel gets its pixels. `LiveDevicePreviewSource` polls simctl and adb at a low
/// rate; `PlaceholderDevicePreviewSource` renders a sample screen for demo mode.
@MainActor
public protocol DevicePreviewSource: AnyObject {
    /// Latest frame for the device, nil when it has no picture yet. Called when the panel is
    /// visible and whenever `frameStream` yields; implementations must not capture while hidden.
    func currentFrame(for device: DeviceLease) -> NSImage?
    /// Async frame feed for live updates. Finish the stream when the consumer cancels.
    func frames(for device: DeviceLease) -> AsyncStream<NSImage>
    func perform(_ action: DeviceAction, on device: DeviceLease) async
}

/// Draws the Fitness app's rest timer, matching the E2 mockup, via ImageRenderer.
@MainActor
public final class PlaceholderDevicePreviewSource: DevicePreviewSource {
    private var cache: [DevicePlatform: NSImage] = [:]
    public init() {}

    public func currentFrame(for device: DeviceLease) -> NSImage? {
        if let c = cache[device.platform] { return c }
        let renderer = ImageRenderer(content: PlaceholderScreen(platform: device.platform))
        renderer.scale = 3
        let image = renderer.nsImage
        cache[device.platform] = image
        return image
    }

    public func frames(for device: DeviceLease) -> AsyncStream<NSImage> {
        let image = currentFrame(for: device)
        return AsyncStream { c in
            if let image { c.yield(image) }
            c.finish()
        }
    }

    public func perform(_ action: DeviceAction, on device: DeviceLease) async {}
}

/// The inside of the phone, drawn at the panel's device size (174 x 380).
private struct PlaceholderScreen: View {
    let platform: DevicePlatform
    var body: some View {
        let ios = platform == .ios
        VStack(spacing: 14) {
            Text("Rest").font(JC.ui(15, weight: .bold)).frame(maxWidth: .infinity, alignment: .leading)
            ZStack {
                Circle().stroke(Color.white.opacity(0.12), lineWidth: 8)
                Circle().trim(from: 0, to: 0.75).stroke(Color(hex: "#FF9F0A"), style: StrokeStyle(lineWidth: 8, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
                Text(ios ? "1:30" : "90").font(JC.ui(24, weight: .bold))
                    .foregroundStyle(ios ? Color.white : Color(hex: "#FF8F8F"))
            }
            .frame(width: 120, height: 120)
            Text("Set 3 of 5 · Bench").font(JC.ui(11)).foregroundStyle(Color.white.opacity(0.65))
            Spacer(minLength: 0)
            Text("Skip rest").font(JC.ui(12, weight: .bold)).foregroundStyle(Color(hex: "#261400"))
                .frame(maxWidth: .infinity).frame(height: 34)
                .background(RoundedRectangle(cornerRadius: ios ? 17 : 10, style: .continuous).fill(Color(hex: "#FF9F0A")))
        }
        .padding(EdgeInsets(top: ios ? 28 : 24, leading: 8, bottom: 8, trailing: 8))
        .frame(width: 174, height: 380)
        .background(Color(hex: ios ? "#0b0b0d" : "#101012"))
        .environment(\.colorScheme, .dark)
    }
}

// MARK: Live capture

/// Tells capture loops whether the app is frontmost and on screen, without polling: loops park until
/// it is. Active but fully covered or minimized counts as not visible.
@MainActor
final class AppActivity {
    static let shared = AppActivity()
    private var active = NSApp?.isActive ?? true
    private var visible = NSApp.map { $0.occlusionState.contains(.visible) } ?? true
    /// A device window is open: it's meant to be watched beside other apps, so frames keep coming
    /// while JoinerCode is in the background (still not while every window is covered).
    private var popouts = false
    var isActive: Bool { (active || popouts) && visible }
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var observers: [NSObjectProtocol] = []

    /// `followsApp` false: always in front, for tests, where the process has no window to be seen in.
    init(followsApp: Bool = true) {
        guard followsApp else { active = true; visible = true; return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.set(true) }
        })
        observers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.set(false) }
        })
        observers.append(nc.addObserver(forName: NSApplication.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setVisible(NSApp?.occlusionState.contains(.visible) ?? true) }
        })
    }

    private func set(_ active: Bool) {
        self.active = active
        wakeIfActive()
    }

    func setPopouts(_ on: Bool) {
        popouts = on
        wakeIfActive()
    }

    private func setVisible(_ visible: Bool) {
        self.visible = visible
        wakeIfActive()
    }

    private var listeners: [UUID: @MainActor (Bool) -> Void] = [:]
    private var lastReported: Bool?

    /// Calls `change` with `isActive` whenever it flips (not now). Remove with `removeObserver`.
    @discardableResult
    func observe(_ change: @escaping @MainActor (Bool) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = change
        if lastReported == nil { lastReported = isActive }
        return id
    }

    func removeObserver(_ id: UUID) { listeners[id] = nil }

    private func wakeIfActive() {
        if isActive { let w = waiters; waiters = [:]; for c in w.values { c.resume() } }
        let now = isActive
        guard lastReported != nil, lastReported != now else { return }
        lastReported = now
        for o in listeners.values { o(now) }
    }

    /// Returns at once when active, otherwise when the app next becomes active (or the task is cancelled).
    func waitUntilActive() async {
        if isActive { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                waiters[id] = c
                if Task.isCancelled { waiters.removeValue(forKey: id)?.resume() }
            }
        } onCancel: {
            Task { @MainActor in AppActivity.shared.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }
}

/// Runs one external command and returns its stdout, nil on failure. Nothing blocks a thread while it
/// runs; it is killed (with its process group) after `timeout` or when the calling task is cancelled.
enum CaptureProcess {
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 6) async -> Data? {
        // A full-size PNG screenshot can be several MB; a truncated one is useless, so the cap is generous.
        let r = await ChildProcess.run(ChildProcessSpec(executable: executable, arguments: arguments,
                                                        timeout: .milliseconds(Int(timeout * 1000)),
                                                        outputLimit: 64 * 1024 * 1024))
        return r.succeeded && r.truncatedBytes == 0 ? r.stdout : nil
    }

    nonisolated(unsafe) private static var simctlCache: String?
    private static let simctlLock = NSLock()

    /// simctl itself, found once with `xcrun -f`, so each capture runs one process instead of two.
    /// Falls back to going through xcrun.
    static func simctl() async -> (path: String, prefix: [String]) {
        if let p = simctlLock.withLock({ simctlCache }) { return (p, []) }
        if let out = await run("/usr/bin/xcrun", ["-f", "simctl"]) {
            let p = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if FileManager.default.isExecutableFile(atPath: p) {
                simctlLock.withLock { simctlCache = p }
                return (p, [])
            }
        }
        return ("/usr/bin/xcrun", ["simctl"])
    }

    nonisolated(unsafe) private static var adbCache: (path: String?, at: ContinuousClock.Instant)?
    private static let adbLock = NSLock()

    /// adb, looked up once. A miss is remembered for a minute, so a Mac without adb isn't searched per frame.
    static func adbPath() -> String? {
        if let c = adbLock.withLock({ adbCache }), c.path != nil || ContinuousClock.now - c.at < .seconds(60) { return c.path }
        let found = findAdb()
        adbLock.withLock { adbCache = (found, .now) }
        return found
    }

    private static func findAdb() -> String? {
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let candidates = [env["ANDROID_HOME"].map { $0 + "/platform-tools/adb" },
                          env["ANDROID_SDK_ROOT"].map { $0 + "/platform-tools/adb" },
                          home + "/Library/Android/sdk/platform-tools/adb",
                          "/opt/homebrew/bin/adb", "/usr/local/bin/adb"].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// Real pictures: `simctl io screenshot` for iOS, `adb exec-out screencap` for Android. Neither
/// simulator nor emulator offers a change feed (`simctl io poll` reports nothing, `recordVideo` only
/// writes a finished movie, AXe's stream-video is itself a screenshot loop in a 450 MB process), so
/// this polls, but sparingly: at most 2 captures per second per device while the screen changes,
/// backing off to one every 3 s while it stays the same and parking after a run of unchanged frames
/// until a nudge, the holder's activity, a new viewer or the app coming back. Failures back off from
/// 1 s to 30 s. One loop per device serves every view of it (a tile and a pop-out window), starts with
/// the first and stops with the last, so one view going away never stops another's pictures. Nothing
/// is captured while the app is in the background or its windows are covered, and decoding happens
/// off the main thread. iOS simulators normally skip all this for their framebuffer (SimFramebuffer).
/// `nudge` takes a frame at once after a tap, rotation or other action from the panel.
@MainActor
public final class LiveDevicePreviewSource: DevicePreviewSource {
    nonisolated public static let minInterval: Duration = CapturePacing.minInterval
    nonisolated public static let maxInterval: Duration = CapturePacing.maxInterval
    private var feeds: FanOut<String, NSImage>?
    private var platforms: [String: DevicePlatform] = [:]
    /// Sleeping capture loops, woken early by `nudge`.
    private var sleepers: [String: (token: UUID, resume: CheckedContinuation<Void, Never>)] = [:]
    /// A 16 x 16 thumbnail per device, to tell an unchanged screen from a changed one.
    private var signatures: [String: [UInt8]] = [:]
    private var nudged: Set<String> = []
    /// Native pixel size of the last capture per device, for mapping clicks to taps.
    private var nativePixels: [String: CGSize] = [:]
    /// Points-to-pixels scale per simulator, from its device type.
    private var scales: [String: CGFloat] = [:]
    /// Built-in screens per simulator, looked up the first time its default screen is dark.
    /// Only a folding phone (iPhone Duo) has more than one.
    private var panels: [String: [String]] = [:]
    /// The screen being shown, when it isn't the default one.
    private var activePanel: [String: String] = [:]
    /// Loops parked on a still screen, waiting for a nudge, the holder's activity or the app coming back.
    private var parked: Set<String> = []
    nonisolated static let parkAfter = CapturePacing.parkAfter

    public init() {
        let feeds = FanOut<String, NSImage>(start: { [weak self] id, emit in
            self?.startLoop(id: id, emit: emit) ?? Task {}
        }, stopped: { [weak self] id in
            self?.dropState(id)
        })
        // A new viewer of a parked device takes one look.
        feeds.joined = { [weak self] id in self?.wakeIfParked(id) }
        self.feeds = feeds
        // A parked loop takes one look when the app comes back to the front.
        AppActivity.shared.observe { [weak self] active in
            guard active, let self else { return }
            for id in self.parked { self.sleepers.removeValue(forKey: id)?.resume.resume() }
        }
        // Devices that went away (the app model tells the hub) drop everything kept for them.
        SimFramebufferHub.shared.onForget = { [weak self] id in self?.forget(id) }
    }

    public func currentFrame(for device: DeviceLease) -> NSImage? { feeds?.latest(device.id) }

    /// The device's screen size in the units its tap tool expects: points for iOS, pixels for Android.
    func tapSpace(for device: DeviceLease) -> CGSize? {
        nativePixels[device.id].map { Self.tapSpace(pixels: $0, device: device, scale: scales[device.id]) }
    }

    /// Points for iOS (by the device type's scale, or a guess from the size when it's unknown),
    /// pixels for Android.
    static func tapSpace(pixels px: CGSize, device: DeviceLease, scale: CGFloat?) -> CGSize {
        guard device.platform == .ios else { return px }
        return SimGeometry.points(px, scale: scale ?? SimScale.guess(pixels: px))
    }

    /// Every caller gets frames from the one capture loop for the device.
    public func frames(for device: DeviceLease) -> AsyncStream<NSImage> {
        platforms[device.id] = device.platform
        guard let feeds else { return AsyncStream { $0.finish() } }
        return feeds.subscribe(device.id)
    }

    /// Whether anyone can see the app; tests put their own here.
    var activity = AppActivity.shared

    /// Opens the daemon's view of a simulator on another Mac; tests put their own here.
    var remoteFrames: @MainActor (String) -> AsyncStream<Frame> = { RemoteSimView.frames($0) }

    /// A simulator on another Mac: the daemon sends its frames as the screen changes. Connected only while
    /// someone can see it, and again after a pause when the connection drops.
    private func startRemoteLoop(id: String, emit: @escaping @MainActor (NSImage) -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                await self?.activity.waitUntilActive()
                if Task.isCancelled { break }
                let got = await self?.watchRemote(id: id, emit: emit) ?? false
                if Task.isCancelled { break }
                // Hidden rather than dropped: wait for the app to come back.
                if self?.activity.isActive == false { failures = 0; continue }
                failures = got ? 1 : failures + 1
                await self?.sleep(id: id, for: CapturePacing.failureInterval(failures: failures))
            }
        }
    }

    /// Shows frames until the connection ends or the app is hidden. True when at least one arrived.
    private func watchRemote(id: String, emit: @escaping @MainActor (NSImage) -> Void) async -> Bool {
        let frames = remoteFrames(id), activity = activity
        let work = Task { [weak self] in
            var got = false
            for await f in frames {
                guard let self, !Task.isCancelled else { break }
                got = true
                self.nativePixels[id] = f.native
                if self.noteSignature(id: id, f.signature) { emit(f.image) }
            }
            return got
        }
        let watch = activity.observe { active in if !active { work.cancel() } }
        defer { activity.removeObserver(watch) }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private func startLoop(id: String, emit: @escaping @MainActor (NSImage) -> Void) -> Task<Void, Never> {
        if DeviceLease.remoteHost(id: id) != nil { return startRemoteLoop(id: id, emit: emit) }
        let platform = platforms[id] ?? .ios
        return Task { [weak self] in
            var unchanged = 0, failures = 0
            while !Task.isCancelled {
                await AppActivity.shared.waitUntilActive()
                if Task.isCancelled { break }
                let started = ContinuousClock.now
                if let shot = await self?.captureLit(id: id, platform: platform) {
                    failures = 0
                    self?.nativePixels[id] = shot.native
                    if platform == .ios, self?.scales[id] == nil, let s = await CoreSim.mainScale(udid: id) { self?.scales[id] = s }
                    if self?.noteSignature(id: id, shot.signature) == true {
                        unchanged = 0
                        emit(shot.image)
                    } else {
                        unchanged += 1
                    }
                } else {
                    failures += 1
                }
                if Task.isCancelled { break }
                switch CapturePacing.next(unchanged: unchanged, failures: failures) {
                case .park:
                    await self?.sleep(id: id, for: nil)
                case .wait(let pause):
                    let wait = pause - (ContinuousClock.now - started)
                    if wait > .zero { await self?.sleep(id: id, for: wait) }
                }
                guard let self else { break }
                // After a nudge the screen is about to change: watch closely again.
                if self.nudged.remove(id) != nil { unchanged = 0; failures = 0 }
            }
        }
    }

    public func perform(_ action: DeviceAction, on device: DeviceLease) async {}

    /// Wakes the device's capture loop so the next frame comes now instead of after the back-off.
    public func nudge(_ id: String) {
        guard feeds?.isRunning(id) == true else { return }
        nudged.insert(id)
        sleepers.removeValue(forKey: id)?.resume.resume()
    }

    /// Something may have changed the screen (the agent holding the device did something, or a new
    /// view opened): a parked loop takes one look, without going back to fast polling unless the
    /// screen did change.
    func wakeIfParked(_ id: String) {
        guard parked.contains(id) else { return }
        sleepers.removeValue(forKey: id)?.resume.resume()
    }

    /// Drops everything kept for a device that went away, ending its viewers' streams.
    func forget(_ id: String) {
        feeds?.finish(id)
        dropState(id)
        scales[id] = nil
        platforms[id] = nil
    }

    /// The last viewer left: the loop is stopped; drop its per-device state (and the last picture,
    /// which the fan-out held).
    private func dropState(_ id: String) {
        sleepers.removeValue(forKey: id)?.resume.resume()
        signatures[id] = nil; nativePixels[id] = nil
        panels[id] = nil; activePanel[id] = nil
        nudged.remove(id); parked.remove(id)
    }

    nonisolated static func interval(unchangedFrames n: Int) -> Duration { CapturePacing.interval(unchangedFrames: n) }
    nonisolated static func failureInterval(failures n: Int) -> Duration { CapturePacing.failureInterval(failures: n) }

    /// True when the frame differs from the last one shown (or is the first).
    private func noteSignature(id: String, _ sig: [UInt8]) -> Bool {
        if let old = signatures[id], !Self.differs(old, sig) { return false }
        signatures[id] = sig
        return true
    }

    /// Two thumbnails differ when any channel of any of their 256 pixels moved by more than 6 of 255.
    /// JPEG noise stays under that; a caret blink, a toggle or a scroll does not.
    nonisolated static func differs(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 6 { return true }
        return false
    }

    /// Sleeps for `d`, or with nil until woken (parked): by a nudge, the holder's activity, a new
    /// viewer or the app becoming active.
    private func sleep(id: String, for d: Duration?) async {
        if d == nil { parked.insert(id) }
        defer { if d == nil { parked.remove(id) } }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let token = UUID()
                sleepers[id]?.resume.resume()
                sleepers[id] = (token, c)
                guard let d else { return }
                Task { [weak self] in
                    try? await Task.sleep(for: d)
                    self?.wake(id: id, token: token)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.sleepers.removeValue(forKey: id)?.resume.resume() }
        }
    }

    /// Ends the sleep `token` started, unless a nudge already did.
    private func wake(id: String, token: UUID) {
        guard sleepers[id]?.token == token else { return }
        sleepers.removeValue(forKey: id)?.resume.resume()
    }

    /// A frame of the screen that's on. When the shown screen is dark and the simulator has
    /// another (an iPhone Duo opened or closed), switch to the one that's lit.
    private func captureLit(id: String, platform: DevicePlatform) async -> Frame? {
        let current = activePanel[id]
        guard let data = await Self.capture(id: id, platform: platform, display: current),
              let shot = await Self.decodeOffMain(data) else { return nil }
        guard platform == .ios, shot.dark else { return shot }
        if panels[id] == nil {
            panels[id] = await CaptureProcess.run("/usr/bin/xcrun", ["simctl", "io", id, "enumerate"]).map(Self.panelIDs) ?? []
        }
        // A phone with one screen showing something dark has nothing else to try.
        guard let all = panels[id], all.count > 1 else { return shot }
        for p in all where p != current {
            if let other = await Self.capture(id: id, platform: platform, display: p),
               let lit = await Self.decodeOffMain(other), !lit.dark {
                activePanel[id] = p
                return lit
            }
        }
        return shot
    }

    nonisolated(unsafe) private static var foldsCache: [String: Bool] = [:]
    private static let foldsLock = NSLock()

    /// Whether a simulator folds, for showing the fold control. Decided by device type, never by
    /// name (owners rename their devices). Looked up once per simulator; a failed lookup isn't kept.
    static func folds(id: String) async -> Bool {
        if let known = foldsLock.withLock({ foldsCache[id] }) { return known }
        let simctl = await CaptureProcess.simctl()
        guard let out = await CaptureProcess.run(simctl.path, simctl.prefix + ["list", "devices", "-j"]),
              let type = SimFoldControl.deviceType(udid: id, listJSON: out) else { return false }
        let folds = SimFoldControl.isFoldable(deviceTypeIdentifier: type)
        noteFolds(id: id, folds)
        return folds
    }

    /// Records whether a simulator folds (tests and previews set it without simctl).
    static func noteFolds(id: String, _ folds: Bool) { foldsLock.withLock { foldsCache[id] = folds } }

    /// Built-in screens from `simctl io enumerate`: framebuffer displays with pixel size casting.
    nonisolated static func panelIDs(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).components(separatedBy: "Port:").dropFirst().compactMap { block in
            guard block.contains("Class: Display"), block.contains("Pixel size casting = Yes"),
                  let r = block.range(of: "UUID:") else { return nil }
            return block[r.upperBound...].prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces)
        }
    }

    nonisolated static func capture(id: String, platform: DevicePlatform, display: String? = nil) async -> Data? {
        switch platform {
        case .ios:
            // To a file, not "-": since Xcode 27 simctl prints a note on stdout ahead of the image.
            let file = FileManager.default.temporaryDirectory.appending(path: "joiner-preview-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: file) }
            let simctl = await CaptureProcess.simctl()
            guard await CaptureProcess.run(simctl.path, simctl.prefix + ["io", id, "screenshot", "--type=jpeg"]
                                           + (display.map { ["--display=\($0)"] } ?? []) + [file.path]) != nil else { return nil }
            return try? Data(contentsOf: file)
        case .android:
            // An emulator booted through a lease is listed as `avd:<name>`; adb knows it by serial.
            guard let adb = CaptureProcess.adbPath(), let serial = await AndroidTooling.serial(for: id) else { return nil }
            return await CaptureProcess.run(adb, ["-s", serial, "exec-out", "screencap", "-p"])
        }
    }

    /// Decodes and downscales with ImageIO so the full-size bitmap is never kept. `decode` runs where it
    /// is called; the capture loop uses `decodeOffMain`.
    struct Frame: Sendable {
        var image: NSImage
        var native: CGSize
        var dark: Bool
        /// 16 x 16 RGB reduction, for change detection.
        var signature: [UInt8]
    }

    /// `decode` plus the signature on a background thread, so the main actor only takes the result.
    nonisolated static func decodeOffMain(_ data: Data, maxPixel: Int = 800) async -> Frame? {
        await Task.detached(priority: .utility) { decode(data, maxPixel: maxPixel) }.value
    }

    nonisolated static func decode(_ data: Data, maxPixel: Int) -> Frame? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? CGFloat) ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? CGFloat) ?? 0
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let sig = signature(cg)
        return Frame(image: NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2)),
                     native: CGSize(width: w, height: h), dark: isDark(signature: sig), signature: sig)
    }

    /// The image reduced to 16 x 16, as RGB bytes (alpha dropped). Empty when it cannot be drawn.
    nonisolated static func signature(_ cg: CGImage) -> [UInt8] {
        let n = 16
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let drew = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drew else { return [] }
        var rgb: [UInt8] = []
        rgb.reserveCapacity(n * n * 3)
        for i in stride(from: 0, to: px.count, by: 4) { rgb += [px[i], px[i + 1], px[i + 2]] }
        return rgb
    }

    /// True for a screen that's off: average brightness under 2% on a 16 x 16 reduction.
    nonisolated static func isDark(_ cg: CGImage) -> Bool { isDark(signature: signature(cg)) }

    nonisolated static func isDark(signature px: [UInt8]) -> Bool {
        guard !px.isEmpty else { return false }
        let sum = px.reduce(0) { $0 + Int($1) }
        return Double(sum) / Double(px.count * 255) < 0.02
    }
}
