import Foundation
import CoreGraphics
import JoinerProtocol

// Device-free logic behind the simulator screens in the Devices panel: geometry for each panel and
// rotation, the points-to-pixels scale, which panel of a folding phone to show, capture pacing, and
// the shared-connection and fan-out bookkeeping. Nothing here touches CoreSimulator, so it is unit
// tested without a device (Tests/JoinerMacUITests).

/// One built-in screen of a simulator, as CoreSimulator describes it.
struct SimScreenInfo: Sendable, Hashable {
    /// CoreSimulator's screen id (1 is the main screen; a Duo's inner panel is 3). Nil when unknown.
    var screenID: UInt32?
    var name: String
    /// Framebuffer size in pixels, as the simulator draws it.
    var pixelSize: CGSize
    /// Points-to-pixels scale from the device type. Nil when the device type didn't say.
    var scale: CGFloat?
    /// UIInterfaceOrientation of the UI drawn into the framebuffer (1 portrait, 2 upside down,
    /// 3 landscape right, 4 landscape left). Nil or 0 when unknown.
    var uiOrientation: Int?
    /// CoreSimulator's screen type (0 for an iPhone or iPad panel).
    var screenType: UInt64?

    var area: CGFloat { pixelSize.width * pixelSize.height }
}

// MARK: Geometry

/// Turns, crops and maps between the view, the upright picture and the framebuffer. All points are
/// top-left origin. "Unit" points are 0...1 across the width and height.
enum SimGeometry {
    /// Quarter turns clockwise that show a portrait framebuffer upright for an orientation JoinerCode
    /// set (the simulator draws an iPhone screen portrait and turns the content inside it).
    static func quarterTurns(_ o: DeviceOrientation) -> Int {
        switch o {
        case .portrait: 0
        case .landscapeRight: 1
        case .portraitUpsideDown: 2
        case .landscapeLeft: 3
        }
    }

    /// Quarter turns clockwise that show a framebuffer upright for the UI orientation the simulator
    /// reports for it. Nil for 0 or an unknown value.
    static func quarterTurns(uiOrientation: Int?) -> Int? {
        switch uiOrientation {
        case 1: 0
        case 3: 1
        case 2: 2
        case 4: 3
        default: nil
        }
    }

    /// The turns to use: the simulator's own report when it has one, else the orientation JoinerCode set.
    static func quarterTurns(screen: SimScreenInfo?, fallback: DeviceOrientation?) -> Int {
        quarterTurns(uiOrientation: screen?.uiOrientation) ?? quarterTurns(fallback ?? .portrait)
    }

    /// Layer rotation in radians for `turns` clockwise quarter turns (counterclockwise is positive).
    static func angle(turns: Int) -> CGFloat {
        switch normalized(turns) {
        case 1: -.pi / 2
        case 2: .pi
        case 3: .pi / 2
        default: 0
        }
    }

    static func normalized(_ turns: Int) -> Int { ((turns % 4) + 4) % 4 }

    /// The framebuffer's size once turned upright.
    static func uprightSize(_ surface: CGSize, turns: Int) -> CGSize {
        normalized(turns) % 2 == 1 ? CGSize(width: surface.height, height: surface.width) : surface
    }

    /// A unit point in the upright picture, as a unit point in the framebuffer.
    static func surfaceUnit(fromUpright u: CGPoint, turns: Int) -> CGPoint {
        switch normalized(turns) {
        case 1: CGPoint(x: u.y, y: 1 - u.x)
        case 2: CGPoint(x: 1 - u.x, y: 1 - u.y)
        case 3: CGPoint(x: 1 - u.y, y: u.x)
        default: u
        }
    }

    /// The inverse of `surfaceUnit(fromUpright:turns:)`.
    static func uprightUnit(fromSurface s: CGPoint, turns: Int) -> CGPoint {
        switch normalized(turns) {
        case 1: CGPoint(x: 1 - s.y, y: s.x)
        case 2: CGPoint(x: 1 - s.x, y: 1 - s.y)
        case 3: CGPoint(x: s.y, y: 1 - s.x)
        default: s
        }
    }

    /// A point in a box showing `content` whole (centered, with bars where the shapes differ), as a unit
    /// point of the content. Nil outside the box or on a bar. The last point beside the picture still counts
    /// as its edge: boxes are whole points, and swipes from the edge start there.
    static func unitPoint(_ p: CGPoint, inBox box: CGSize, content: CGSize) -> CGPoint? {
        guard box.width > 0, box.height > 0, content.width > 0, content.height > 0,
              p.x >= 0, p.y >= 0, p.x <= box.width, p.y <= box.height else { return nil }
        let s = min(box.width / content.width, box.height / content.height)
        let ox = (box.width - content.width * s) / 2, oy = (box.height - content.height * s) / 2
        guard p.x >= ox - 1, p.y >= oy - 1, p.x <= box.width - ox + 1, p.y <= box.height - oy + 1 else { return nil }
        return CGPoint(x: min(max((p.x - ox) / (content.width * s), 0), 1), y: min(max((p.y - oy) / (content.height * s), 0), 1))
    }

    /// Like `unitPoint`, but a point beside the picture is pulled to the nearest edge, so a drag
    /// that leaves the screen still ends inside it.
    static func clampedUnitPoint(_ p: CGPoint, inBox box: CGSize, content: CGSize) -> CGPoint? {
        guard box.width > 0, box.height > 0, content.width > 0, content.height > 0 else { return nil }
        let s = min(box.width / content.width, box.height / content.height)
        let ox = (box.width - content.width * s) / 2, oy = (box.height - content.height * s) / 2
        let x = (p.x - ox) / (content.width * s), y = (p.y - oy) / (content.height * s)
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    /// Size in points of a screen of `pixels` at `scale`.
    static func points(_ pixels: CGSize, scale: CGFloat) -> CGSize {
        guard scale > 0 else { return pixels }
        return CGSize(width: pixels.width / scale, height: pixels.height / scale)
    }
}

// MARK: Scale

/// A built-in display from a device type's capabilities (`capabilities.plist`, "displays").
struct SimPanelSpec: Sendable, Hashable {
    var screenID: UInt32
    var name: String
    var scale: CGFloat
    var integrated: Bool
    var pixelSize: CGSize
}

enum SimScale {
    /// The displays a device type lists. Accepts the capabilities dictionary with or without its
    /// top-level "capabilities" wrapper.
    static func panels(capabilities: [String: Any]) -> [SimPanelSpec] {
        let caps = (capabilities["capabilities"] as? [String: Any]) ?? capabilities
        guard let list = caps["displays"] as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            guard let id = (d["screenID"] as? NSNumber)?.uint32Value else { return nil }
            let scale = (d["scale"] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
            let w = (d["width"] as? NSNumber)?.doubleValue ?? 0, h = (d["height"] as? NSNumber)?.doubleValue ?? 0
            return SimPanelSpec(screenID: id, name: d["displayName"] as? String ?? "",
                                scale: scale, integrated: (d["displayType"] as? String) == "integrated",
                                pixelSize: CGSize(width: w, height: h))
        }
    }

    /// The scale of screen `screenID` (or the main screen when nil) from a device type's capabilities.
    static func scale(capabilities: [String: Any], screenID: UInt32?) -> CGFloat? {
        let panels = panels(capabilities: capabilities)
        if let screenID, let p = panels.first(where: { $0.screenID == screenID }), p.scale > 0 { return p.scale }
        let caps = (capabilities["capabilities"] as? [String: Any]) ?? capabilities
        if let main = (caps["main-screen-scale"] as? NSNumber)?.doubleValue, main > 0 { return CGFloat(main) }
        if let first = panels.first(where: { $0.integrated && $0.scale > 0 }) { return first.scale }
        return nil
    }

    /// Last resort when no device type could be read: iPhones under 1000 px on the short side are
    /// 2x, larger iPhones 3x, iPads (1400 px and up) 2x.
    static func guess(pixels px: CGSize) -> CGFloat {
        let short = min(px.width, px.height)
        return short < 1000 || short >= 1400 ? 2 : 3
    }
}

// MARK: Folding phones

/// Which panel of a multi-screen simulator to show.
enum SimPanelChoice {
    /// A user's pick wins. Otherwise the lit panel; with several lit (or none known), the one the pose
    /// JoinerCode set calls for (open: the biggest, closed: the smallest); else the current one.
    /// `lit[i]` is nil when it couldn't be read.
    static func choose(areas: [CGFloat], lit: [Bool?], pose: FoldPose?, manual: Int?, current: Int) -> Int {
        guard !areas.isEmpty else { return 0 }
        if let manual, areas.indices.contains(manual) { return manual }
        let byPose: Int? = pose.flatMap { p in
            let sorted = areas.indices.sorted { areas[$0] < areas[$1] }
            return p == .closed ? sorted.first : sorted.last
        }
        let on = areas.indices.filter { lit.indices.contains($0) && lit[$0] == true }
        if on.count == 1 { return on[0] }
        if let byPose, on.isEmpty || on.contains(byPose) { return byPose }
        if on.contains(current) { return current }
        if let first = on.first { return first }
        return areas.indices.contains(current) ? current : 0
    }

    /// Whether to switch from the shown panel to another that just drew: only when the shown one is
    /// dark and the other is not, so two lit panels never flap.
    static func shouldSwitch(activeDark: Bool?, otherDark: Bool?) -> Bool {
        activeDark == true && otherDark == false
    }
}

// MARK: Capture pacing (screenshot fallback)

enum CapturePacing {
    static let minInterval: Duration = .milliseconds(500)
    static let maxInterval: Duration = .seconds(3)
    /// After this many unchanged frames in a row (about 25 s) the loop parks instead of polling.
    static let parkAfter = 12

    /// The wait before the next capture: 0.5 s while the screen changes, growing 1.5x per unchanged
    /// frame up to 3 s.
    static func interval(unchangedFrames n: Int) -> Duration {
        guard n > 0 else { return minInterval }
        let ms = min(Double(maxInterval.components.seconds) * 1000, 500 * pow(1.5, Double(min(n, 10))))
        return .milliseconds(Int(ms))
    }

    /// The wait after failed captures in a row: 1 s doubling to 30 s, so a device that's shutting down,
    /// offline or unauthorized isn't hit with a process twice a second.
    static func failureInterval(failures n: Int) -> Duration {
        .seconds(min(30, 1 << min(max(n - 1, 0), 5)))
    }

    /// What the loop does after a capture.
    enum Next: Equatable { case wait(Duration), park }

    static func next(unchanged: Int, failures: Int) -> Next {
        if failures > 0 { return .wait(failureInterval(failures: failures)) }
        if unchanged >= parkAfter { return .park }
        return .wait(interval(unchangedFrames: unchanged))
    }
}

// MARK: One producer, many viewers

/// One producer task per key, its values sent to every subscriber. The producer starts with the first
/// subscriber and is cancelled and dropped with the last, so one viewer going away never stops another's
/// feed. A new subscriber gets the latest value at once.
@MainActor
final class FanOut<Key: Hashable & Sendable, Value: Sendable> {
    typealias Emit = @MainActor (Value) -> Void
    private struct Entry {
        var task: Task<Void, Never>?
        var subscribers: [UUID: AsyncStream<Value>.Continuation] = [:]
        var last: Value?
    }
    private var entries: [Key: Entry] = [:]
    private let start: @MainActor (Key, @escaping Emit) -> Task<Void, Never>
    private let stopped: @MainActor (Key) -> Void
    /// Called when a subscriber joins a producer that's already running.
    var joined: (@MainActor (Key) -> Void)?

    init(start: @escaping @MainActor (Key, @escaping Emit) -> Task<Void, Never>,
         stopped: @escaping @MainActor (Key) -> Void = { _ in }) {
        self.start = start
        self.stopped = stopped
    }

    func subscribe(_ key: Key) -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        var entry = entries[key] ?? Entry()
        if let last = entry.last { continuation.yield(last) }
        entry.subscribers[id] = continuation
        let running = entry.task != nil
        entries[key] = entry
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in self?.unsubscribe(key, id) }
        }
        if running {
            joined?(key)
        } else {
            let task = start(key) { [weak self] value in self?.emit(key, value) }
            if entries[key] != nil { entries[key]?.task = task } else { task.cancel() }
        }
        return stream
    }

    private func emit(_ key: Key, _ value: Value) {
        guard var entry = entries[key] else { return }
        entry.last = value
        entries[key] = entry
        for c in entry.subscribers.values { c.yield(value) }
    }

    private func unsubscribe(_ key: Key, _ id: UUID) {
        guard var entry = entries[key], entry.subscribers.removeValue(forKey: id) != nil else { return }
        if entry.subscribers.isEmpty {
            entries[key] = nil
            entry.task?.cancel()
            stopped(key)
        } else {
            entries[key] = entry
        }
    }

    /// Ends every subscriber's stream and stops the producer (the device went away).
    func finish(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        entry.task?.cancel()
        for c in entry.subscribers.values { c.finish() }
        stopped(key)
    }

    func isRunning(_ key: Key) -> Bool { entries[key]?.task != nil }
    func subscriberCount(_ key: Key) -> Int { entries[key]?.subscribers.count ?? 0 }
    func latest(_ key: Key) -> Value? { entries[key]?.last }
}

// MARK: One connection, many holders

/// One connection per key shared by every holder, opened by the first and closed with the last. A
/// holder counts from the moment it asks, so a holder that is cancelled while the connection opens
/// only removes itself and never closes a connection someone else is waiting for or holds.
@MainActor
final class SharedConnections<Connection: AnyObject> {
    private enum State {
        case connecting(Task<Void, Never>)
        case live(Connection)
    }
    private struct Entry {
        var generation: UUID
        var holders: Set<UUID>
        var state: State
    }
    private var entries: [String: Entry] = [:]
    /// Keys where connecting failed, so views don't keep retrying.
    private(set) var unsupported: Set<String> = []
    private let connect: @MainActor (String) async -> Connection?
    private let close: @MainActor (Connection) -> Void

    init(connect: @escaping @MainActor (String) async -> Connection?, close: @escaping @MainActor (Connection) -> Void) {
        self.connect = connect
        self.close = close
    }

    func connection(_ key: String) -> Connection? {
        if case .live(let c) = entries[key]?.state { return c }
        return nil
    }

    func holderCount(_ key: String) -> Int { entries[key]?.holders.count ?? 0 }

    /// The shared connection, nil when it can't be had or the caller was cancelled (then the caller
    /// is no longer a holder).
    func attach(_ key: String, holder: UUID) async -> Connection? {
        if unsupported.contains(key) || Task.isCancelled { return nil }
        let task: Task<Void, Never>
        if var entry = entries[key] {
            entry.holders.insert(holder)
            entries[key] = entry
            switch entry.state {
            case .live(let c): return c
            case .connecting(let t): task = t
            }
        } else {
            let generation = UUID()
            task = Task { @MainActor [weak self] in
                guard let self else { return }
                let c = await self.connect(key)
                self.finish(key, generation, c)
            }
            entries[key] = Entry(generation: generation, holders: [holder], state: .connecting(task))
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.detach(key, holder: holder) }
        }
        guard let entry = entries[key], entry.holders.contains(holder), case .live(let c) = entry.state else { return nil }
        if Task.isCancelled {
            detach(key, holder: holder)
            return nil
        }
        return c
    }

    private func finish(_ key: String, _ generation: UUID, _ c: Connection?) {
        guard var entry = entries[key], entry.generation == generation else {
            // Everyone left (or the device was forgotten) while it opened.
            if let c { close(c) }
            return
        }
        guard let c else {
            entries[key] = nil
            unsupported.insert(key)
            return
        }
        if entry.holders.isEmpty {
            entries[key] = nil
            close(c)
            return
        }
        entry.state = .live(c)
        entries[key] = entry
    }

    func detach(_ key: String, holder: UUID) {
        guard var entry = entries[key], entry.holders.remove(holder) != nil else { return }
        if entry.holders.isEmpty {
            entries[key] = nil
            switch entry.state {
            case .live(let c): close(c)
            case .connecting(let t): t.cancel()
            }
        } else {
            entries[key] = entry
        }
    }

    /// The device went away: close whatever is open and let a later boot try again.
    func forget(_ key: String) {
        unsupported.remove(key)
        guard let entry = entries.removeValue(forKey: key) else { return }
        switch entry.state {
        case .live(let c): close(c)
        case .connecting(let t): t.cancel()
        }
    }
}

// MARK: Keyboard

/// Mac key codes to USB HID keyboard usages (page 7), which is what the simulator's keyboard takes.
/// Both name physical keys, so this is layout independent; the simulator applies its own layout.
enum SimKeys {
    static let usages: [UInt16: UInt32] = [
        // Letters
        0x00: 0x04, 0x0B: 0x05, 0x08: 0x06, 0x02: 0x07, 0x0E: 0x08, 0x03: 0x09, 0x05: 0x0A, 0x04: 0x0B,
        0x22: 0x0C, 0x26: 0x0D, 0x28: 0x0E, 0x25: 0x0F, 0x2E: 0x10, 0x2D: 0x11, 0x1F: 0x12, 0x23: 0x13,
        0x0C: 0x14, 0x0F: 0x15, 0x01: 0x16, 0x11: 0x17, 0x20: 0x18, 0x09: 0x19, 0x0D: 0x1A, 0x07: 0x1B,
        0x10: 0x1C, 0x06: 0x1D,
        // Digits
        0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x17: 0x22, 0x16: 0x23, 0x1A: 0x24, 0x1C: 0x25,
        0x19: 0x26, 0x1D: 0x27,
        // Return, escape, delete, tab, space
        0x24: 0x28, 0x35: 0x29, 0x33: 0x2A, 0x30: 0x2B, 0x31: 0x2C,
        // Punctuation
        0x1B: 0x2D, 0x18: 0x2E, 0x21: 0x2F, 0x1E: 0x30, 0x2A: 0x31, 0x29: 0x33, 0x27: 0x34, 0x32: 0x35,
        0x2B: 0x36, 0x2F: 0x37, 0x2C: 0x38, 0x0A: 0x64,
        // Caps lock, function keys
        0x39: 0x39, 0x7A: 0x3A, 0x78: 0x3B, 0x63: 0x3C, 0x76: 0x3D, 0x60: 0x3E, 0x61: 0x3F, 0x62: 0x40,
        0x64: 0x41, 0x65: 0x42, 0x6D: 0x43, 0x67: 0x44, 0x6F: 0x45,
        // Navigation
        0x73: 0x4A, 0x74: 0x4B, 0x75: 0x4C, 0x77: 0x4D, 0x79: 0x4E,
        0x7C: 0x4F, 0x7B: 0x50, 0x7D: 0x51, 0x7E: 0x52,
        // Keypad
        0x47: 0x53, 0x4B: 0x54, 0x43: 0x55, 0x4E: 0x56, 0x45: 0x57, 0x4C: 0x58, 0x53: 0x59, 0x54: 0x5A,
        0x55: 0x5B, 0x56: 0x5C, 0x57: 0x5D, 0x58: 0x5E, 0x59: 0x5F, 0x5B: 0x60, 0x5C: 0x61, 0x52: 0x62,
        0x41: 0x63, 0x51: 0x67,
        // Modifiers: control, shift, option, command (left, then right)
        0x3B: 0xE0, 0x38: 0xE1, 0x3A: 0xE2, 0x37: 0xE3, 0x3E: 0xE4, 0x3C: 0xE5, 0x3D: 0xE6, 0x36: 0xE7,
    ]

    static func usage(keyCode: UInt16) -> UInt32? { usages[keyCode] }

    /// What a key types on the US layout the simulator's hardware keyboard uses. Nil for a key that types
    /// nothing (return, delete, the arrows).
    static func character(usage: UInt32, shift: Bool, capsLock: Bool = false) -> Character? {
        switch usage {
        case 0x04...0x1D:
            let c = Character(UnicodeScalar(UInt8(0x61 + usage - 0x04)))
            return shift != capsLock ? Character(c.uppercased()) : c
        case 0x1E...0x27: return Array(shift ? "!@#$%^&*()" : "1234567890")[Int(usage - 0x1E)]
        case 0x2C: return " "
        default: return symbols[usage].map { shift ? $0.1 : $0.0 }
        }
    }
    private static let symbols: [UInt32: (Character, Character)] = [
        0x2D: ("-", "_"), 0x2E: ("=", "+"), 0x2F: ("[", "{"), 0x30: ("]", "}"), 0x31: ("\\", "|"), 0x33: (";", ":"),
        0x34: ("'", "\""), 0x35: ("`", "~"), 0x36: (",", "<"), 0x37: (".", ">"), 0x38: ("/", "?"),
        0x54: ("/", "/"), 0x55: ("*", "*"), 0x56: ("-", "-"), 0x57: ("+", "+"), 0x59: ("1", "1"), 0x5A: ("2", "2"),
        0x5B: ("3", "3"), 0x5C: ("4", "4"), 0x5D: ("5", "5"), 0x5E: ("6", "6"), 0x5F: ("7", "7"), 0x60: ("8", "8"),
        0x61: ("9", "9"), 0x62: ("0", "0"), 0x63: (".", "."), 0x67: ("=", "="),
    ]

    /// Whether a modifier key's flag is now set, given the event's modifier flags raw value (for a
    /// flagsChanged event: down when its flag is on). Nil for a key that isn't a modifier.
    static func modifierDown(keyCode: UInt16, flags: UInt) -> Bool? {
        let mask: UInt
        switch keyCode {
        case 0x3B, 0x3E: mask = 1 << 18   // control
        case 0x38, 0x3C: mask = 1 << 17   // shift
        case 0x3A, 0x3D: mask = 1 << 19   // option
        case 0x37, 0x36: mask = 1 << 20   // command
        case 0x39: mask = 1 << 16         // caps lock
        default: return nil
        }
        return flags & mask != 0
    }
}

/// Touch phases sent to a simulator.
enum SimTouchPhase: Sendable { case began, moved, ended }

/// Hardware buttons a simulator takes.
enum SimButton: String, Sendable, CaseIterable {
    case home, lock, volumeUp, volumeDown, shake

    var title: String {
        switch self {
        case .home: "Home"
        case .lock: "Lock"
        case .volumeUp: "Volume up"
        case .volumeDown: "Volume down"
        case .shake: "Shake"
        }
    }
}

/// Turns a stream of scroll-wheel deltas into one swipe, since the simulator takes scrolling here as
/// touches: a touch goes down where the scroll started and follows the accumulated delta. The touch
/// only goes down once the scroll has moved `slop` points, so a tiny scroll never lands as a tap.
struct ScrollSwipe {
    static let slop: CGFloat = 6
    private(set) var origin: CGPoint?
    private(set) var offset: CGSize = .zero
    private(set) var touching = false

    /// The touches for one scroll step, in view points. `dx`/`dy` are how far the content moves
    /// (positive y moves it down, as a finger dragging down would).
    mutating func step(at p: CGPoint, dx: CGFloat, dy: CGFloat) -> [(SimTouchPhase, CGPoint)] {
        if origin == nil { origin = p; offset = .zero }
        guard let origin else { return [] }
        offset.width += dx
        offset.height += dy
        let here = CGPoint(x: origin.x + offset.width, y: origin.y + offset.height)
        if touching { return [(.moved, here)] }
        guard abs(offset.width) >= Self.slop || abs(offset.height) >= Self.slop else { return [] }
        touching = true
        return [(.began, origin), (.moved, here)]
    }

    /// Lifts the touch at the last position; nil when no touch went down.
    mutating func end() -> CGPoint? {
        defer { origin = nil; offset = .zero; touching = false }
        guard touching, let origin else { return nil }
        return CGPoint(x: origin.x + offset.width, y: origin.y + offset.height)
    }
}

// MARK: Fold control

/// The tile's fold button: which simulators get it and how it looks. The Mac UI can't link
/// JoinerAppDev, so the device types repeat `SimFoldSupport.foldableDeviceTypes`; keep the two in step.
enum SimFoldControl {
    static let foldableDeviceTypes: Set<String> = [
        "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo",
        "com.apple.CoreSimulator.SimDeviceType.V68",
    ]

    /// By device type only: a renamed Duo ("Relay Duo") still folds, an iPhone named "Duo" doesn't.
    static func isFoldable(deviceTypeIdentifier id: String?) -> Bool {
        guard let id else { return false }
        return foldableDeviceTypes.contains(id) || id.hasPrefix("com.apple.CoreSimulator.SimDeviceType.iPhone-Duo-")
    }

    /// One simulator's device type from `simctl list devices -j`.
    static func deviceType(udid: String, listJSON: Data) -> String? {
        struct Device: Decodable { var udid: String; var deviceTypeIdentifier: String? }
        struct List: Decodable { var devices: [String: [Device]] }
        guard let list = try? JSONDecoder().decode(List.self, from: listJSON) else { return nil }
        return list.devices.values.lazy.flatMap { $0 }.first { $0.udid == udid }?.deviceTypeIdentifier
    }

    /// Whether the phone is shut, from the hinge angle JoinerCode last set; nil when it hasn't set one.
    static func folded(hingeAngle: Double?) -> Bool? { hingeAngle.map { FoldPose(hingeDegrees: $0) == .closed } }

    /// Arrows closing on a hinge line to fold, opening away from it to unfold. Before JoinerCode has
    /// moved the hinge the state is unknown and the button toggles.
    static func symbol(folded: Bool?) -> String {
        switch folded {
        case true?: "arrow.left.and.line.vertical.and.arrow.right"
        case false?: "arrow.right.and.line.vertical.and.arrow.left"
        case nil: "rectangle.portrait.split.2x1"
        }
    }

    static func help(folded: Bool?) -> String {
        switch folded {
        case true?: "Unfold"
        case false?: "Fold"
        case nil: "Fold or unfold"
        }
    }

    /// What the button asks sim_fold for.
    static func request(folded: Bool?) -> String {
        switch folded {
        case true?: "unfolded"
        case false?: "folded"
        case nil: "toggle"
        }
    }
}
