import SwiftUI
import AppKit
import JoinerProtocol

// Input for an iOS simulator shown in the Devices panel, sent only while the owner has taken control.
// The direct route sends touches (down, move, up), keys and hardware buttons straight to the simulator
// through SimulatorKit (SimPrivateAPI.swift); when that's missing, the tool route turns a click into
// one `ui_tap`, as before.

/// Where a touch lands on a simulator screen.
struct SimTouchPoint: Sendable, Equatable {
    /// 0...1 across the framebuffer as the simulator stores it (not as shown).
    var surfaceUnit: CGPoint
    /// The screen's Indigo target.
    var target: UInt32
    /// The same spot in points of the upright screen, for tools that tap by position.
    var points: CGPoint?
}

/// One way of sending input to a simulator.
@MainActor
protocol SimInputRoute: AnyObject {
    /// True when touches, keys and buttons reach the simulator directly; false for the tap-only fallback.
    var isDirect: Bool { get }
    func touch(_ phase: SimTouchPhase, at point: SimTouchPoint)
    func key(usage: UInt32, down: Bool)
    /// False when this route can't press that button.
    @discardableResult func press(_ button: SimButton) -> Bool
}

/// Touches, keys and buttons through SimulatorKit's HID client.
@MainActor
final class DirectSimInput: SimInputRoute {
    let isDirect = true
    private let hid: IndigoHID
    private let device: UncheckedObject

    init(hid: IndigoHID, device: UncheckedObject) { self.hid = hid; self.device = device }

    func touch(_ phase: SimTouchPhase, at point: SimTouchPoint) { hid.touch(phase, unit: point.surfaceUnit, target: point.target) }
    func key(usage: UInt32, down: Bool) { hid.key(usage: usage, down: down) }
    func press(_ button: SimButton) -> Bool { hid.press(button, device: device) }
}

/// The fallback: a click that didn't move becomes one tap through the `ui_tap` tool (a process per
/// tap); Home goes through its tool. Drags, keys and other buttons aren't available.
@MainActor
final class ToolTapInput: SimInputRoute {
    let isDirect = false
    private let tap: (CGPoint) -> Void
    private let home: (() -> Void)?
    private var start: CGPoint?
    private var moved = false
    /// Movement in points past which a click is a drag, not a tap.
    static let slop: CGFloat = 8

    init(tap: @escaping (CGPoint) -> Void, home: (() -> Void)?) { self.tap = tap; self.home = home }

    func touch(_ phase: SimTouchPhase, at point: SimTouchPoint) {
        switch phase {
        case .began:
            start = point.points
            moved = false
        case .moved:
            if let s = start, let p = point.points, hypot(p.x - s.x, p.y - s.y) > Self.slop { moved = true }
        case .ended:
            defer { start = nil }
            guard !moved, let p = start else { return }
            tap(p)
        }
    }

    func key(usage: UInt32, down: Bool) {}

    func press(_ button: SimButton) -> Bool {
        guard button == .home, let home else { return false }
        home()
        return true
    }
}

/// Input for a simulator on another Mac, through the tools: taps, drags, typed text and the buttons `sim_home`
/// takes. Each call crosses the network, so they run one at a time, in order; text typed while one is under
/// way goes as one piece.
@MainActor
final class RemoteSimInput: SimInputRoute {
    typealias Call = @MainActor (_ tool: String, _ arguments: [String: any Sendable]) async -> Void
    enum Action: Equatable {
        case tap(CGPoint), swipe(CGPoint, CGPoint, seconds: Double), text(String), key(UInt32), button(String)
    }
    let isDirect = false
    private let id: String
    private let call: Call
    private var queue: [Action] = []
    private var worker: Task<Void, Never>?
    private var start: (point: CGPoint, at: ContinuousClock.Instant)?
    private var last: CGPoint?
    private var moved = false
    private var modifiers: Set<UInt32> = []
    private var capsLock = false
    /// Actions past this are dropped: on a dead connection they would all land at once later.
    static let maxWaiting = 24

    init(id: String, call: @escaping Call) { self.id = id; self.call = call }

    func touch(_ phase: SimTouchPhase, at point: SimTouchPoint) {
        guard let p = point.points else { return }
        switch phase {
        case .began: start = (p, .now); last = p; moved = false
        case .moved:
            last = p
            if let s = start?.point, hypot(p.x - s.x, p.y - s.y) > ToolTapInput.slop { moved = true }
        case .ended:
            defer { start = nil }
            guard let s = start else { return }
            guard moved, let end = last else { add(.tap(s.point)); return }
            let t = (ContinuousClock.now - s.at) / .seconds(1)
            add(.swipe(s.point, end, seconds: min(1.5, max(0.1, t))))
        }
    }

    func key(usage: UInt32, down: Bool) {
        if (0xE0...0xE7).contains(usage) {
            if down { modifiers.insert(usage) } else { modifiers.remove(usage) }
            return
        }
        guard down else { return }
        if usage == 0x39 { capsLock.toggle(); return }
        // Shortcuts need two keys held at once, which the tools can't do.
        guard modifiers.isDisjoint(with: [0xE0, 0xE3, 0xE4, 0xE7]) else { return }
        let shift = !modifiers.isDisjoint(with: [0xE1, 0xE5])
        if let c = SimKeys.character(usage: usage, shift: shift, capsLock: capsLock) { add(.text(String(c))) } else { add(.key(usage)) }
    }

    func press(_ button: SimButton) -> Bool {
        switch button {
        case .home, .lock, .shake: add(.button(button.rawValue)); return true
        case .volumeUp, .volumeDown: return false
        }
    }

    /// Drops what hasn't been sent (control was given back).
    func cancel() { queue = [] }

    private func add(_ a: Action) {
        switch (queue.last, a) {
        case (.text(let old)?, .text(let new)): queue[queue.count - 1] = .text(old + new)
        default:
            guard queue.count < Self.maxWaiting else { return }
            queue.append(a)
        }
        guard worker == nil else { return }
        worker = Task { [self] in
            while !queue.isEmpty {
                let (tool, arguments) = Self.request(queue.removeFirst(), id: id)
                await call(tool, arguments)
            }
            worker = nil
        }
    }

    static func request(_ a: Action, id: String) -> (tool: String, arguments: [String: any Sendable]) {
        switch a {
        case .tap(let p): ("ui_tap", ["device": id, "platform": "ios", "x": Double(p.x), "y": Double(p.y)])
        case .swipe(let a, let b, let s):
            ("sim_swipe", ["udid": id, "fromX": Double(a.x), "fromY": Double(a.y), "toX": Double(b.x), "toY": Double(b.y), "durationSeconds": s])
        case .text(let t): ("sim_type", ["udid": id, "text": t])
        case .key(let k): ("sim_type", ["udid": id, "keycode": Int(k)])
        case .button(let b): ("sim_home", ["udid": id, "button": b])
        }
    }
}

/// Direct input routes per simulator, made the first time the owner takes control.
@Observable @MainActor
final class SimInputHub {
    static let shared = SimInputHub()
    private(set) var direct: [String: DirectSimInput] = [:]
    @ObservationIgnored private var unavailable: Set<String> = []
    @ObservationIgnored private var resolving: [String: Task<DirectSimInput?, Never>] = [:]

    /// The direct route for a simulator, nil when SimulatorKit can't be used for it.
    func route(for udid: String, device: UncheckedObject) async -> DirectSimInput? {
        if let r = direct[udid] { return r }
        if unavailable.contains(udid) { return nil }
        let task = resolving[udid] ?? Task { @MainActor in
            await IndigoHID.connect(device: device).map { DirectSimInput(hid: $0, device: device) }
        }
        resolving[udid] = task
        let r = await task.value
        resolving[udid] = nil
        if let r { direct[udid] = r } else { unavailable.insert(udid) }
        return r
    }

    func forget(_ udid: String) {
        direct[udid] = nil
        unavailable.remove(udid)
        resolving.removeValue(forKey: udid)?.cancel()
    }
}

/// Catches mouse, scroll-wheel and keyboard input over a simulator screen while the owner drives it.
/// `map` turns a point in this view (top-left origin) into a touch point; `clamp` pulls a point just
/// off the screen back to its edge, for drags.
struct SimInputCapture: NSViewRepresentable {
    let route: SimInputRoute
    let map: (_ point: CGPoint, _ clamp: Bool) -> SimTouchPoint?

    func makeNSView(context: Context) -> CaptureView {
        let v = CaptureView()
        v.route = route
        v.map = map
        return v
    }

    func updateNSView(_ v: CaptureView, context: Context) {
        if v.route !== route { v.releaseAll(); v.route = route }
        v.map = map
    }

    static func dismantleNSView(_ v: CaptureView, coordinator: ()) { v.releaseAll() }

    final class CaptureView: NSView {
        var route: SimInputRoute?
        var map: ((CGPoint, Bool) -> SimTouchPoint?)?
        private var touching = false
        private var lastTouch: SimTouchPoint?
        private var heldKeys: Set<UInt32> = []
        private var swipe = ScrollSwipe()
        private var swipeEnd: DispatchWorkItem?

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { releaseAll(); return }
            // Typing goes to the device as soon as the owner takes control.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }

        private func point(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

        override func mouseDown(with e: NSEvent) {
            window?.makeFirstResponder(self)
            guard let route, let t = map?(point(e), false) else { return }
            touching = true
            lastTouch = t
            route.touch(.began, at: t)
        }

        override func mouseDragged(with e: NSEvent) {
            guard touching, let route, let t = map?(point(e), true) else { return }
            lastTouch = t
            route.touch(.moved, at: t)
        }

        override func mouseUp(with e: NSEvent) {
            guard touching else { return }
            touching = false
            guard let route, let t = map?(point(e), true) ?? lastTouch else { return }
            route.touch(.ended, at: t)
        }

        override func scrollWheel(with e: NSEvent) {
            // The simulator adds its own momentum when the swipe ends.
            guard e.momentumPhase.isEmpty, let route else { return }
            let gain: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
            for (phase, q) in swipe.step(at: point(e), dx: e.scrollingDeltaX * gain, dy: e.scrollingDeltaY * gain) {
                if let t = map?(q, true) { route.touch(phase, at: t) }
            }
            swipeEnd?.cancel()
            if e.phase == .ended || e.phase == .cancelled {
                endSwipe()
            } else if e.phase.isEmpty {
                // A wheel mouse sends no phases: lift the finger once the wheel rests.
                let work = DispatchWorkItem { [weak self] in self?.endSwipe() }
                swipeEnd = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
            }
        }

        private func endSwipe() {
            swipeEnd?.cancel()
            swipeEnd = nil
            if let q = swipe.end(), let t = map?(q, true) { route?.touch(.ended, at: t) }
        }

        override func keyDown(with e: NSEvent) {
            guard let route, let usage = SimKeys.usage(keyCode: e.keyCode) else { return }
            // The simulator repeats a held key itself.
            guard !e.isARepeat, heldKeys.insert(usage).inserted else { return }
            route.key(usage: usage, down: true)
        }

        override func keyUp(with e: NSEvent) {
            guard let usage = SimKeys.usage(keyCode: e.keyCode), heldKeys.remove(usage) != nil else { return }
            route?.key(usage: usage, down: false)
        }

        override func flagsChanged(with e: NSEvent) {
            guard let route, let usage = SimKeys.usage(keyCode: e.keyCode),
                  let down = SimKeys.modifierDown(keyCode: e.keyCode, flags: e.modifierFlags.rawValue) else { return }
            if e.keyCode == 0x39 {
                // Caps lock toggles: press and release on each change.
                route.key(usage: usage, down: true)
                route.key(usage: usage, down: false)
            } else if down {
                if heldKeys.insert(usage).inserted { route.key(usage: usage, down: true) }
            } else if heldKeys.remove(usage) != nil {
                route.key(usage: usage, down: false)
            }
        }

        /// Simulator.app's shortcuts: Shift-Command-H Home, Command-L Lock, Control-Command-Z Shake.
        override func performKeyEquivalent(with e: NSEvent) -> Bool {
            guard e.type == .keyDown, window?.firstResponder === self, let route else { return super.performKeyEquivalent(with: e) }
            let flags = e.modifierFlags.intersection([.command, .shift, .option, .control])
            let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
            let button: SimButton? = switch (flags, key) {
            case ([.command, .shift], "h"): .home
            case ([.command], "l"): .lock
            case ([.command, .control], "z"): .shake
            default: nil
            }
            guard let button else { return super.performKeyEquivalent(with: e) }
            route.press(button)
            return true
        }

        override func resignFirstResponder() -> Bool {
            releaseKeys()
            return super.resignFirstResponder()
        }

        private func releaseKeys() {
            let held = heldKeys
            heldKeys = []
            for u in held { route?.key(usage: u, down: false) }
        }

        /// Lifts anything still down, so the simulator isn't left with a stuck touch or key.
        func releaseAll() {
            if touching, let t = lastTouch { route?.touch(.ended, at: t) }
            touching = false
            endSwipe()
            releaseKeys()
        }
    }
}
