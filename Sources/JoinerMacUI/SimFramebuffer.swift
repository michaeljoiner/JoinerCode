import SwiftUI
import AppKit
import IOSurface
import JoinerProtocol

// Live simulator screens straight from CoreSimulator, the way Simulator.app and idb get them: each
// booted simulator exposes each screen as an IOSurface plus a "damage" callback that fires when
// pixels change. The tile shows the surface as a layer's contents, so a frame costs no process, no
// encode and no copy, it updates as fast as the screen changes (capped at 30 a second), and a still
// screen costs nothing at all. A folding phone (iPhone Duo) has two built-in screens; both are
// attached and the tile shows the one in use. The private calls live in SimPrivateAPI.swift; when
// they fail the tile falls back to screenshots.

/// A connection to one simulator's built-in screens. Main-actor state; CoreSimulator calls back on
/// its own queues and hops here, at most once per burst and never while every view is hidden.
@Observable @MainActor
final class SimFramebuffer {
    @ObservationIgnored let udid: String
    /// The SimDevice, for input.
    @ObservationIgnored let device: UncheckedObject
    @ObservationIgnored private let feeds: [ScreenFeed]
    /// What each screen is (size, scale, UI orientation); outer (smaller) first.
    private(set) var screens: [SimScreenInfo]
    /// The screen being shown.
    private(set) var active: Int = 0
    /// The screen the user picked, nil to follow the one in use.
    private(set) var manual: Int?
    /// The pose JoinerCode last set on a folding phone; picks the panel when both are lit.
    @ObservationIgnored var pose: FoldPose? { didSet { if pose != oldValue { choose() } } }

    @ObservationIgnored private var consumers: [UUID: () -> Void] = [:]
    @ObservationIgnored private var visibleConsumers: Set<UUID> = []
    @ObservationIgnored private var activityObserver: UUID?
    @ObservationIgnored private var lastNotify = ContinuousClock.now - .seconds(1)
    @ObservationIgnored private var scheduled = false
    /// Matches PendingFlag's starting state; `register` sets it from the consumers.
    @ObservationIgnored private var hidden = false
    static let minFrameInterval: Duration = .milliseconds(33)
    /// How often a screen that isn't shown is looked at when it draws (to follow a fold).
    static let otherScreenLook: Duration = .milliseconds(500)

    fileprivate init(udid: String, device: UncheckedObject, screens: [CoreSim.Screen]) {
        self.udid = udid
        self.device = device
        feeds = screens.map { ScreenFeed(descriptor: $0.descriptor.object, surface: $0.surface?.ref) }
        self.screens = screens.map(\.info)
    }

    var folds: Bool { feeds.count > 1 }
    /// The shown screen's pixels.
    var surface: IOSurfaceRef? { feeds.indices.contains(active) ? feeds[active].surface : nil }
    var activeInfo: SimScreenInfo? { screens.indices.contains(active) ? screens[active] : nil }

    /// Native pixel size of the shown screen as the simulator draws it (an iPhone is always portrait).
    var pixelSize: CGSize? {
        guard let s = surface else { return activeInfo?.pixelSize }
        return CGSize(width: IOSurfaceGetWidth(s), height: IOSurfaceGetHeight(s))
    }

    /// Shows screen `index` until the user goes back to following the screen in use (nil).
    func select(_ index: Int?) {
        manual = index.flatMap { feeds.indices.contains($0) ? $0 : nil }
        choose()
    }

    /// Pixels of screen `i` (shown or not).
    func surface(at i: Int) -> IOSurfaceRef? { feeds.indices.contains(i) ? feeds[i].surface : nil }

    /// Picks the screen in use again now (views do this when they come back on screen).
    func recheckScreens() { choose() }

    /// Clockwise quarter turns that show the shown screen upright.
    func turns(fallback: DeviceOrientation?) -> Int { SimGeometry.quarterTurns(screen: activeInfo, fallback: fallback) }

    /// A point in a box showing the shown screen upright and aspect-filled (top-left origin), as a
    /// touch on that screen's framebuffer. `clamp` pulls a point off the screen back to its edge.
    func touchPoint(_ p: CGPoint, inBox box: CGSize, turns: Int, clamp: Bool) -> SimTouchPoint? {
        guard let px = pixelSize, let info = activeInfo else { return nil }
        let upright = SimGeometry.uprightSize(px, turns: turns)
        let unit = clamp ? SimGeometry.clampedUnitPoint(p, inBox: box, content: upright)
                         : SimGeometry.unitPoint(p, inBox: box, content: upright)
        guard let u = unit else { return nil }
        let pts = SimGeometry.points(upright, scale: info.scale ?? SimScale.guess(pixels: px))
        return SimTouchPoint(surfaceUnit: SimGeometry.surfaceUnit(fromUpright: u, turns: turns),
                             target: IndigoHID.touchTarget(info), points: CGPoint(x: u.x * pts.width, y: u.y * pts.height))
    }

    /// The shown screen's upright size in points.
    func uprightPoints(turns: Int) -> CGSize? {
        guard let px = pixelSize, let info = activeInfo else { return nil }
        return SimGeometry.points(SimGeometry.uprightSize(px, turns: turns), scale: info.scale ?? SimScale.guess(pixels: px))
    }

    /// Views drawing the surface, told when the shown screen's pixels change or another screen is shown.
    func addConsumer(_ id: UUID, _ onChange: @escaping () -> Void) { consumers[id] = onChange; updateHidden() }
    func removeConsumer(_ id: UUID) { consumers[id] = nil; visibleConsumers.remove(id); updateHidden() }

    /// A consumer's window was covered or uncovered.
    func setConsumer(_ id: UUID, visible: Bool) {
        guard consumers[id] != nil else { return }
        if visible { visibleConsumers.insert(id) } else { visibleConsumers.remove(id) }
        updateHidden()
    }

    private func updateHidden() {
        let hide = visibleConsumers.isEmpty || !AppActivity.shared.isActive
        guard hide != hidden else { return }
        hidden = hide
        for f in feeds { _ = f.pending.setHidden(hide) }
        // Back on screen: pick the screen in use again and refresh with whatever changed while hidden.
        if !hide { choose(); notify() }
    }

    fileprivate func register() {
        activityObserver = AppActivity.shared.observe { [weak self] _ in self?.updateHidden() }
        for (i, f) in feeds.enumerated() {
            let damage: @convention(block) () -> Void = { [weak self, pending = f.pending] in
                guard pending.set() else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.damaged(i) } }
            }
            let swapped: @convention(block) () -> Void = { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.surfaceChanged(i) } }
            }
            let props: @convention(block) () -> Void = { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshInfo(i) } }
            }
            CoreSim.register(f.descriptor, "registerCallbackWithUUID:damageRectanglesCallback:", f.damageID, damage as AnyObject)
            CoreSim.register(f.descriptor, "registerCallbackWithUUID:ioSurfacesChangeCallback:", f.surfaceID, swapped as AnyObject)
            CoreSim.register(f.descriptor, "registerCallbackWithUUID:displayPropertiesChanged:", f.propsID, props as AnyObject)
        }
        updateHidden()
        choose()
    }

    fileprivate func unregister() {
        if let activityObserver { AppActivity.shared.removeObserver(activityObserver) }
        activityObserver = nil
        for f in feeds {
            CoreSim.unregister(f.descriptor, "unregisterDamageRectanglesCallbackWithUUID:", f.damageID)
            CoreSim.unregister(f.descriptor, "unregisterIOSurfacesChangeCallbackWithUUID:", f.surfaceID)
            CoreSim.unregister(f.descriptor, "unregisterDisplayPropertiesChangedCallbackWithUUID:", f.propsID)
        }
    }

    /// Reads every screen's properties again (after a rotation, say). CoreSimulator answers over XPC,
    /// so this runs off the main actor.
    func refreshInfo() { for i in feeds.indices { refreshInfo(i) } }

    private func refreshInfo(_ i: Int) {
        let d = UncheckedObject(object: feeds[i].descriptor)
        Task { [weak self] in
            let info = await Task.detached(priority: .utility) { CoreSim.screenInfo(d.object) }.value
            guard let self, let info, self.screens.indices.contains(i) else { return }
            var merged = info
            merged.scale = self.screens[i].scale
            if merged.pixelSize == .zero { merged.pixelSize = self.screens[i].pixelSize }
            if merged != self.screens[i] {
                self.screens[i] = merged
                if i == self.active { self.notify() }
            }
        }
    }

    private func surfaceChanged(_ i: Int) {
        guard feeds.indices.contains(i) else { return }
        feeds[i].surface = CoreSim.surface(of: feeds[i].descriptor)
        refreshInfo(i)
        if i == active { choose(); notify() } else { lookAt(i) }
    }

    /// Pixels changed. The shown screen tells its views, at most once per `minFrameInterval`; another
    /// screen is checked for having lit up (the phone was opened or closed), at most twice a second.
    private func damaged(_ i: Int) {
        guard feeds.indices.contains(i) else { return }
        guard i == active else {
            lookAt(i)
            // Keep the flag up a while, so a busy screen that isn't shown doesn't wake the main thread.
            let pending = feeds[i].pending
            Task { try? await Task.sleep(for: Self.otherScreenLook); pending.clear() }
            return
        }
        feeds[i].pending.clear()
        let since = ContinuousClock.now - lastNotify
        if since >= Self.minFrameInterval { notify(); return }
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.minFrameInterval - since)
            self?.scheduled = false
            self?.notify()
        }
    }

    /// Screen `i`, which isn't shown, drew: show it instead when the shown one went dark and it didn't;
    /// with both lit, the pose JoinerCode set decides (the outer screen can stay on while open).
    private func lookAt(_ i: Int) {
        guard manual == nil, feeds.count > 1 else { return }
        let activeDark = surface.flatMap(SurfaceProbe.isDark)
        let otherDark = feeds[i].surface.flatMap(SurfaceProbe.isDark)
        guard SimPanelChoice.shouldSwitch(activeDark: activeDark, otherDark: otherDark) else {
            if pose != nil { choose() }
            return
        }
        active = i
        notify()
    }

    /// Picks the screen to show from the user's choice, which screens are lit and the pose.
    private func choose() {
        guard feeds.count > 1 else { active = 0; return }
        let lit = feeds.map { f in f.surface.flatMap(SurfaceProbe.isDark).map { !$0 } }
        let pick = SimPanelChoice.choose(areas: screens.map(\.area), lit: lit, pose: pose, manual: manual, current: active)
        if pick != active {
            active = pick
            notify()
        }
    }

    private func notify() {
        lastNotify = .now
        for c in consumers.values { c() }
    }
}

/// One screen's callbacks and pixels.
@MainActor
private final class ScreenFeed {
    let descriptor: NSObject
    var surface: IOSurfaceRef?
    let damageID = NSUUID(), surfaceID = NSUUID(), propsID = NSUUID()
    let pending = PendingFlag()
    init(descriptor: NSObject, surface: IOSurfaceRef?) { self.descriptor = descriptor; self.surface = surface }
}

/// Set by CoreSimulator's queue, cleared on main: one main-queue hop per burst of damage, and none
/// while every view of the screen is hidden.
final class PendingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    private var hidden = false
    /// True when this call raised the flag. False while hidden: the damage is dropped.
    func set() -> Bool { lock.withLock { if on || hidden { return false }; on = true; return true } }
    func clear() { lock.withLock { on = false } }
    /// True when the hidden state changed.
    func setHidden(_ h: Bool) -> Bool { lock.withLock { if hidden == h { return false }; hidden = h; return true } }
}

/// One framebuffer connection per simulator, shared by every view showing it and closed when the last
/// one goes. `nil` from `attach` means use the screenshot path.
@MainActor
final class SimFramebufferHub {
    static let shared = SimFramebufferHub()
    private let connections: SharedConnections<SimFramebuffer>
    /// Told when a device went away (`forget`), so other per-device state can be dropped too.
    var onForget: ((String) -> Void)?

    private init() {
        connections = SharedConnections(connect: { udid in await SimFramebufferHub.open(udid) },
                                        close: { $0.unregister() })
    }

    func framebuffer(_ udid: String) -> SimFramebuffer? { connections.connection(udid) }

    func attach(udid: String, holder: UUID) async -> SimFramebuffer? {
        await connections.attach(udid, holder: holder)
    }

    func detach(udid: String, holder: UUID) { connections.detach(udid, holder: holder) }

    /// A device that shut down may come back as a new boot; let it try the direct path again.
    func forget(_ udid: String) {
        connections.forget(udid)
        SimInputHub.shared.forget(udid)
        onForget?(udid)
    }

    private static func open(_ udid: String) async -> SimFramebuffer? {
        // A simulator the daemon has just reported may not have its screen yet (the display comes up
        // with SpringBoard), so "not yet" is retried for a while before giving up.
        var wait: Duration = .milliseconds(500)
        let deadline = ContinuousClock.now + .seconds(30)
        while !Task.isCancelled {
            switch await CoreSim.screens(udid: udid) {
            case .found(let device, let screens):
                if Task.isCancelled { return nil }
                let fb = SimFramebuffer(udid: udid, device: device, screens: screens)
                fb.register()
                return fb
            case .unsupported:
                return nil
            case .notYet:
                guard ContinuousClock.now + wait < deadline else { return nil }
                try? await Task.sleep(for: wait)
                wait = min(wait * 2, .seconds(4))
            }
        }
        return nil
    }
}

/// Shows the shown screen of a simulator framebuffer, turned upright.
struct SimSurfaceView: NSViewRepresentable {
    let framebuffer: SimFramebuffer
    /// Clockwise quarter turns that show the surface upright (SimGeometry.quarterTurns).
    let turns: Int
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> SurfaceHostView {
        let v = SurfaceHostView()
        v.framebuffer = framebuffer
        v.turns = turns
        v.cornerRadius = cornerRadius
        return v
    }

    func updateNSView(_ v: SurfaceHostView, context: Context) {
        v.framebuffer = framebuffer
        v.turns = turns
        v.cornerRadius = cornerRadius
        v.refresh()
    }

    static func dismantleNSView(_ v: SurfaceHostView, coordinator: ()) { v.stop() }

    final class SurfaceHostView: NSView {
        let content = CALayer()
        private let id = UUID()
        weak var framebuffer: SimFramebuffer? {
            didSet {
                guard framebuffer !== oldValue else { return }
                oldValue?.removeConsumer(id)
                framebuffer?.addConsumer(id) { [weak self] in self?.refresh() }
                reportVisibility()
            }
        }

        private func reportVisibility() {
            framebuffer?.setConsumer(id, visible: window?.occlusionState.contains(.visible) == true)
        }
        var turns = 0 { didSet { if turns != oldValue { needsLayout = true } } }
        var cornerRadius: CGFloat = 0 { didSet { layer?.cornerRadius = cornerRadius } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = NSColor.black.cgColor
            // Fit, never fill: the frame has the picture's shape to within half a point, and filling cut that off.
            content.contentsGravity = .resizeAspect
            content.minificationFilter = .trilinear
            content.magnificationFilter = .linear
            layer?.addSublayer(content)
        }

        required init?(coder: NSCoder) { nil }

        func stop() {
            framebuffer?.removeConsumer(id)
            if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
            occlusion = nil
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            content.contentsScale = window?.backingScaleFactor ?? 2
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let b = bounds
            let sideways = SimGeometry.normalized(turns) % 2 == 1
            content.bounds = CGRect(x: 0, y: 0, width: sideways ? b.height : b.width, height: sideways ? b.width : b.height)
            content.position = CGPoint(x: b.midX, y: b.midY)
            content.setAffineTransform(CGAffineTransform(rotationAngle: SimGeometry.angle(turns: turns)))
            CATransaction.commit()
            refresh()
        }

        /// New pixels: hand the surface to Core Animation again. Skipped while the window is hidden
        /// or covered, so a minimized window costs nothing.
        func refresh() {
            guard let surface = framebuffer?.surface, let window, window.occlusionState.contains(.visible) else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if content.contents.map({ CFEqual($0 as CFTypeRef, surface) }) == true,
               content.responds(to: NSSelectorFromString("setContentsChanged")) {
                content.perform(NSSelectorFromString("setContentsChanged"))
            } else {
                content.contents = nil
                content.contents = surface
            }
            CATransaction.commit()
        }

        private var occlusion: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
            occlusion = nil
            content.contentsScale = window?.backingScaleFactor ?? 2
            if let window {
                // Back on screen: show the latest pixels, which came in while it was hidden.
                occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                                   object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reportVisibility(); self?.refresh() }
                }
            }
            reportVisibility()
            refresh()
        }
    }
}
