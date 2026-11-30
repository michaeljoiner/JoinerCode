import Foundation
import CoreGraphics
import CoreImage
import IOSurface
import ObjectiveC
import os

// Every call into Apple's private simulator frameworks lives in this file: CoreSimulator for the
// device, its screens and their IOSurfaces, and SimulatorKit for touches, keys and buttons (the HID
// route Simulator.app and idb use). These are not public API and can change with any Xcode release, so
// each class, selector and symbol is checked before use, every failure returns nil instead of
// crashing, and each missing piece is logged once. Callers always have a fallback: screenshots for
// pictures, the `ui_tap` tool for input.

/// Sendable wrappers for CoreSimulator objects crossing from a lookup task to the main actor.
struct UncheckedObject: @unchecked Sendable { let object: NSObject }
struct UncheckedSurface: @unchecked Sendable { let ref: IOSurfaceRef }

/// Logs a missing private route once per app run, not per frame or per touch.
enum SimPrivateLog {
    static let logger = Logger(subsystem: "com.joinercode.mac", category: "simulator")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var said: Set<String> = []

    static func once(_ key: String, _ text: String) {
        guard lock.withLock({ said.insert(key).inserted }) else { return }
        logger.notice("\(text, privacy: .public)")
    }
}

// MARK: CoreSimulator

enum CoreSim {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var deviceSet: NSObject?
    nonisolated(unsafe) private static var loadFailed = false

    /// One built-in screen: its descriptor (for callbacks), its pixels when it has any, and what it is.
    struct Screen: Sendable {
        var descriptor: UncheckedObject
        var surface: UncheckedSurface?
        var info: SimScreenInfo
    }

    enum Lookup: Sendable {
        /// The device and its built-in screens, outer (smaller) first. At least one has a surface.
        case found(device: UncheckedObject, screens: [Screen])
        /// The device or its screens aren't there yet (still booting); worth asking again.
        case notYet
        /// This won't work for the device: no CoreSimulator or a changed API.
        case unsupported
    }

    /// The simulator's built-in screens: every display port the device type lists as integrated (a
    /// folding phone has two), or when the device type can't be read, every port with a framebuffer.
    /// Blocks on CoreSimulator, so it runs off the main actor.
    static func screens(udid: String) async -> Lookup {
        await Task.detached(priority: .userInitiated) { () -> Lookup in
            guard let set = loadDeviceSet() else { return .unsupported }
            guard let renderable = objc_getProtocol("SimDisplayIOSurfaceRenderable") else {
                SimPrivateLog.once("renderable", "CoreSimulator has no SimDisplayIOSurfaceRenderable; using screenshots.")
                return .unsupported
            }
            guard let device = self.device(udid, in: set), let io = obj(device, "io"),
                  let ports = obj(io, "ioPorts") as? NSArray else { return .notYet }
            let specs = panels(of: device)
            let builtIn = Set(specs.filter(\.integrated).map(\.screenID))
            let mainScale = SimScale.scale(capabilities: capabilities(of: device) ?? [:], screenID: nil) ?? mainScreenScale(device)
            var found: [Screen] = []
            for case let port as NSObject in ports {
                guard let d = obj(port, "descriptor"), d.conforms(to: renderable) else { continue }
                let surface = self.surface(of: d)
                var info = screenInfo(d) ?? SimScreenInfo(screenID: nil, name: "", pixelSize: .zero)
                if !builtIn.isEmpty {
                    guard let id = info.screenID, builtIn.contains(id) else { continue }
                } else if surface == nil {
                    continue
                }
                if let s = surface, info.pixelSize == .zero {
                    info.pixelSize = CGSize(width: IOSurfaceGetWidth(s), height: IOSurfaceGetHeight(s))
                }
                info.scale = specs.first { $0.screenID == info.screenID }.map(\.scale).flatMap { $0 > 0 ? $0 : nil } ?? mainScale
                found.append(Screen(descriptor: UncheckedObject(object: d), surface: surface.map(UncheckedSurface.init), info: info))
            }
            guard found.contains(where: { $0.surface != nil }) else { return .notYet }
            found.sort { $0.info.area < $1.info.area }
            return .found(device: UncheckedObject(object: device), screens: found)
        }.value
    }

    /// The main screen's points-to-pixels scale from the device type, for the screenshot path.
    static func mainScale(udid: String) async -> CGFloat? {
        await Task.detached(priority: .utility) { () -> CGFloat? in
            guard let set = loadDeviceSet(), let device = self.device(udid, in: set) else { return nil }
            return SimScale.scale(capabilities: capabilities(of: device) ?? [:], screenID: nil) ?? mainScreenScale(device)
        }.value
    }

    /// Fresh properties of one screen (orientation changes, for one). Blocks on CoreSimulator.
    static func screenInfo(_ descriptor: NSObject) -> SimScreenInfo? {
        guard let p = obj(descriptor, "screenProperties") else { return nil }
        let size = cgSize(p, "pixelSize") ?? .zero
        return SimScreenInfo(screenID: u32(p, "screenID"), name: (obj(p, "name") as? String) ?? "",
                             pixelSize: size, scale: nil, uiOrientation: u32(p, "uiOrientation").map(Int.init),
                             screenType: u64(p, "screenType"))
    }

    nonisolated static func surface(of descriptor: NSObject) -> IOSurfaceRef? {
        guard let s = obj(descriptor, "framebufferSurface"), CFGetTypeID(s) == IOSurfaceGetTypeID() else { return nil }
        return unsafeBitCast(s, to: IOSurfaceRef.self)
    }

    static func register(_ d: NSObject, _ selector: String, _ id: NSUUID, _ block: AnyObject) {
        let sel = NSSelectorFromString(selector)
        guard d.responds(to: sel) else { SimPrivateLog.once(selector, "CoreSimulator lacks \(selector)."); return }
        typealias F = @convention(c) (NSObject, Selector, NSUUID, AnyObject) -> Void
        unsafeBitCast(d.method(for: sel), to: F.self)(d, sel, id, block)
    }

    static func unregister(_ d: NSObject, _ selector: String, _ id: NSUUID) {
        let sel = NSSelectorFromString(selector)
        guard d.responds(to: sel) else { return }
        typealias F = @convention(c) (NSObject, Selector, NSUUID) -> Void
        unsafeBitCast(d.method(for: sel), to: F.self)(d, sel, id)
    }

    /// Posts a Darwin notification inside the simulator (how Simulator.app shakes the device).
    static func postDarwinNotification(_ device: NSObject, _ name: String) -> Bool {
        let sel = NSSelectorFromString("postDarwinNotification:error:")
        guard device.responds(to: sel) else { SimPrivateLog.once("darwin", "CoreSimulator can't post notifications."); return false }
        typealias F = @convention(c) (NSObject, Selector, NSString, UnsafeMutablePointer<Unmanaged<NSError>?>?) -> Bool
        return autoreleasepool { unsafeBitCast(device.method(for: sel), to: F.self)(device, sel, name as NSString, nil) }
    }

    // Device type

    private static func capabilities(of device: NSObject) -> [String: Any]? {
        guard let type = obj(device, "deviceType"), let caps = obj(type, "capabilities") as? NSDictionary else { return nil }
        return caps as? [String: Any]
    }

    private static func panels(of device: NSObject) -> [SimPanelSpec] {
        capabilities(of: device).map { SimScale.panels(capabilities: $0) } ?? []
    }

    private static func mainScreenScale(_ device: NSObject) -> CGFloat? {
        guard let type = obj(device, "deviceType") else { return nil }
        let sel = NSSelectorFromString("mainScreenScale")
        guard type.responds(to: sel) else { return nil }
        typealias F = @convention(c) (NSObject, Selector) -> Float
        let v = unsafeBitCast(type.method(for: sel), to: F.self)(type, sel)
        return v > 0 ? CGFloat(v) : nil
    }

    // Loading

    private static func device(_ udid: String, in set: NSObject) -> NSObject? {
        guard let uuid = NSUUID(uuidString: udid), let byUDID = obj(set, "devicesByUDID") as? NSDictionary else { return nil }
        return byUDID[uuid] as? NSObject
    }

    /// The active Xcode's Developer folder without running a process: DEVELOPER_DIR, else the link
    /// `xcode-select -s` maintains, else the default Xcode.
    static func developerDirectory() -> String? {
        if let env = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !env.isEmpty { return env }
        if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") { return link }
        let fallback = "/Applications/Xcode.app/Contents/Developer"
        return FileManager.default.fileExists(atPath: fallback) ? fallback : nil
    }

    static func loadDeviceSet() -> NSObject? {
        lock.lock(); defer { lock.unlock() }
        if let deviceSet { return deviceSet }
        if loadFailed { return nil }
        loadFailed = true
        guard let developerDir = developerDirectory() else {
            SimPrivateLog.once("xcode", "No Xcode found; simulator screens use screenshots.")
            return nil
        }
        guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil,
              let cls = objc_getClass("SimServiceContext") as? AnyClass else {
            SimPrivateLog.once("coresim", "CoreSimulator didn't load; simulator screens use screenshots.")
            return nil
        }
        let ctxSel = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
        guard let m = class_getClassMethod(cls, ctxSel) else {
            SimPrivateLog.once("coresim-ctx", "CoreSimulator changed (no service context); simulator screens use screenshots.")
            return nil
        }
        typealias CtxF = @convention(c) (AnyClass, Selector, NSString, AutoreleasingUnsafeMutablePointer<NSError?>?) -> Unmanaged<NSObject>?
        guard let ctx = unsafeBitCast(method_getImplementation(m), to: CtxF.self)(cls, ctxSel, developerDir as NSString, nil)?
            .takeUnretainedValue() else { return nil }
        let setSel = NSSelectorFromString("defaultDeviceSetWithError:")
        guard ctx.responds(to: setSel) else { return nil }
        typealias SetF = @convention(c) (NSObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>?) -> Unmanaged<NSObject>?
        guard let set = unsafeBitCast(ctx.method(for: setSel), to: SetF.self)(ctx, setSel, nil)?.takeUnretainedValue() else { return nil }
        deviceSet = set
        loadFailed = false
        return set
    }

    // Typed calls, each checked with responds(to:) first

    static func obj(_ o: NSObject, _ selector: String) -> NSObject? {
        let sel = NSSelectorFromString(selector)
        guard o.responds(to: sel) else { return nil }
        return o.perform(sel)?.takeUnretainedValue() as? NSObject
    }

    private static func u32(_ o: NSObject, _ selector: String) -> UInt32? {
        let sel = NSSelectorFromString(selector)
        guard o.responds(to: sel) else { return nil }
        typealias F = @convention(c) (NSObject, Selector) -> UInt32
        return unsafeBitCast(o.method(for: sel), to: F.self)(o, sel)
    }

    private static func u64(_ o: NSObject, _ selector: String) -> UInt64? {
        let sel = NSSelectorFromString(selector)
        guard o.responds(to: sel) else { return nil }
        typealias F = @convention(c) (NSObject, Selector) -> UInt64
        return unsafeBitCast(o.method(for: sel), to: F.self)(o, sel)
    }

    private static func cgSize(_ o: NSObject, _ selector: String) -> CGSize? {
        let sel = NSSelectorFromString(selector)
        guard o.responds(to: sel) else { return nil }
        typealias F = @convention(c) (NSObject, Selector) -> CGSize
        return unsafeBitCast(o.method(for: sel), to: F.self)(o, sel)
    }
}

// MARK: Surface pixels

enum SurfaceProbe {
    private static let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])

    /// True for a screen that's off: average brightness under 2% over a 16 x 16 sample of the
    /// surface. Read on the CPU when the surface can be locked; while the simulator holds it (busy
    /// drawing), through Core Image on the GPU. Nil when it can't be read either way.
    static func isDark(_ s: IOSurfaceRef) -> Bool? {
        cpuIsDark(s) ?? gpuIsDark(s)
    }

    private static func gpuIsDark(_ s: IOSurfaceRef) -> Bool? {
        let image = CIImage(ioSurface: s)
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let n = 16
        let small = image.transformed(by: CGAffineTransform(scaleX: CGFloat(n) / extent.width, y: CGFloat(n) / extent.height))
        var px = [UInt8](repeating: 0, count: n * n * 4)
        context.render(small, toBitmap: &px, rowBytes: n * 4, bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(n), height: CGFloat(n)),
                       format: .RGBA8, colorSpace: nil)
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        return Double(sum) / Double(n * n * 3 * 255) < 0.02
    }

    private static func cpuIsDark(_ s: IOSurfaceRef) -> Bool? {
        let format = IOSurfaceGetPixelFormat(s)
        guard format == 0x4247_5241 || format == 0x5247_4241, IOSurfaceGetBytesPerElement(s) == 4 else { return nil }
        let w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s), row = IOSurfaceGetBytesPerRow(s)
        guard w > 0, h > 0 else { return nil }
        var seed: UInt32 = 0
        guard IOSurfaceLock(s, [.readOnly, .avoidSync], &seed) == KERN_SUCCESS else { return nil }
        defer { IOSurfaceUnlock(s, [.readOnly, .avoidSync], &seed) }
        let base = IOSurfaceGetBaseAddress(s).assumingMemoryBound(to: UInt8.self)
        let n = 16
        var sum = 0
        for j in 0..<n {
            let y = min(h - 1, (j * h + h / 2) / n)
            for i in 0..<n {
                let x = min(w - 1, (i * w + w / 2) / n)
                let p = base + y * row + x * 4
                sum += Int(p[0]) + Int(p[1]) + Int(p[2])
            }
        }
        return Double(sum) / Double(n * n * 3 * 255) < 0.02
    }
}

// MARK: SimulatorKit HID

/// Touches, keys and hardware buttons sent straight to one simulator through SimulatorKit's HID client
/// (`SimDeviceLegacyHIDClient`) as Indigo messages, the way Simulator.app sends them. Messages are
/// built and sent in order on one serial queue.
final class IndigoHID: @unchecked Sendable {
    private let client: NSObject
    private let symbols: IndigoSymbols
    private let queue = DispatchQueue(label: "com.joinercode.sim-hid", qos: .userInteractive)

    private init(client: NSObject, symbols: IndigoSymbols) {
        self.client = client
        self.symbols = symbols
    }

    /// A HID client for the device, nil when SimulatorKit or any piece of it is missing.
    static func connect(device: UncheckedObject) async -> IndigoHID? {
        await Task.detached(priority: .userInitiated) { () -> IndigoHID? in
            guard let symbols = IndigoSymbols.shared else { return nil }
            guard let client = makeClient(symbols.clientClass, device: device.object) else { return nil }
            return IndigoHID(client: client, symbols: symbols)
        }.value
    }

    private static func makeClient(_ cls: AnyClass, device: NSObject) -> NSObject? {
        let allocSel = NSSelectorFromString("alloc"), initSel = NSSelectorFromString("initWithDevice:error:")
        guard let alloc = class_getClassMethod(cls, allocSel), class_getInstanceMethod(cls, initSel) != nil,
              let sendM = class_getInstanceMethod(cls, IndigoSymbols.sendSel), method_getNumberOfArguments(sendM) == 6 else {
            SimPrivateLog.once("hid-client", "SimulatorKit's HID client changed; device input uses the ui_tap tool.")
            return nil
        }
        // alloc returns +1, init consumes it and returns +1, so both go through raw pointers.
        typealias AllocF = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        typealias InitF = @convention(c) (UnsafeMutableRawPointer, Selector, NSObject, UnsafeMutablePointer<Unmanaged<NSError>?>?) -> UnsafeMutableRawPointer?
        return autoreleasepool { () -> NSObject? in
            guard let raw = unsafeBitCast(method_getImplementation(alloc), to: AllocF.self)(cls, allocSel) else { return nil }
            var error: Unmanaged<NSError>?
            let imp = class_getMethodImplementation(cls, initSel)
            guard let made = unsafeBitCast(imp, to: InitF.self)(raw, initSel, device, &error) else {
                let text = error?.takeUnretainedValue().localizedDescription ?? "no error"
                SimPrivateLog.once("hid-init", "SimulatorKit's HID client didn't start (\(text)); device input uses the ui_tap tool.")
                return nil
            }
            return Unmanaged<NSObject>.fromOpaque(made).takeRetainedValue()
        }
    }

    /// The Indigo target for touches on a screen, as Simulator.app derives it from the screen's
    /// properties; 0x32 (the classic touch screen) when the screen id is unknown.
    static func touchTarget(_ info: SimScreenInfo) -> UInt32 {
        if let type = info.screenType, type == 1 || type == 2 { return 1 }
        guard let id = info.screenID else { return 0x32 }
        return id | 0x4000_0000
    }

    /// One touch on a screen at `unit` (0...1 across the framebuffer as it is stored, not as shown).
    func touch(_ phase: SimTouchPhase, unit: CGPoint, target: UInt32) {
        let type: UInt
        switch phase {
        case .began: type = 1    // NSEventType.leftMouseDown
        case .moved: type = 6    // .leftMouseDragged
        case .ended: type = 2    // .leftMouseUp
        }
        let p = CGPoint(x: min(max(unit.x, 0), 1), y: min(max(unit.y, 0), 1))
        queue.async { [self] in
            var point = p
            // Nil for a move within 16 ms of the last event: SimulatorKit drops those itself.
            guard let m = symbols.mouse(&point, nil, target, type, CGSize(width: 1, height: 1), 0) else { return }
            send(m)
        }
    }

    /// A keyboard key by USB HID usage (page 7).
    func key(usage: UInt32, down: Bool) {
        queue.async { [self] in
            guard let m = symbols.keyboard(usage, down ? 1 : 2) else { return }
            send(m)
        }
    }

    /// Presses and releases a hardware button. False when this route can't do it.
    func press(_ button: SimButton, device: UncheckedObject) -> Bool {
        let hardware: UInt32 = 0x33
        switch button {
        case .home: buttonPress(code: 0x0, target: hardware)
        case .lock: buttonPress(code: 0x1, target: hardware)
        case .volumeUp, .volumeDown:
            guard let arbitrary = symbols.arbitrary else { return false }
            let usage: UInt32 = button == .volumeUp ? 0xE9 : 0xEA   // consumer page volume increment, decrement
            queue.async { [self] in
                for op: UInt32 in [1, 2] { if let m = arbitrary(hardware, 0x0C, usage, op) { send(m) } }
            }
        case .shake:
            queue.async { _ = CoreSim.postDarwinNotification(device.object, "com.apple.UIKit.SimulatorShake") }
        }
        return true
    }

    private func buttonPress(code: UInt32, target: UInt32) {
        queue.async { [self] in
            for op: UInt32 in [1, 2] { if let m = symbols.button(code, op, target) { send(m) } }
        }
    }

    /// Hands a message to the client, which frees it when sent. Runs on `queue`.
    private func send(_ message: UnsafeMutableRawPointer) {
        typealias SendF = @convention(c) (NSObject, Selector, UnsafeMutableRawPointer, Bool, DispatchQueue?,
                                          (@convention(block) (NSError?) -> Void)?) -> Void
        let done: @convention(block) (NSError?) -> Void = { error in
            if let error { SimPrivateLog.once("hid-send", "A simulator input message failed: \(error.localizedDescription)") }
        }
        unsafeBitCast(client.method(for: IndigoSymbols.sendSel), to: SendF.self)(client, IndigoSymbols.sendSel, message, true, queue, done)
    }
}

/// SimulatorKit's message builders and HID client class, looked up once.
private struct IndigoSymbols: @unchecked Sendable {
    typealias Mouse = @convention(c) (UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, UInt, CGSize, UInt32) -> UnsafeMutableRawPointer?
    typealias Button = @convention(c) (UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    typealias Keyboard = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    typealias Arbitrary = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?

    static let sendSel = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")

    let mouse: Mouse
    let button: Button
    let keyboard: Keyboard
    let arbitrary: Arbitrary?
    let clientClass: AnyClass

    static let shared: IndigoSymbols? = load()

    private static func load() -> IndigoSymbols? {
        guard CoreSim.loadDeviceSet() != nil, let dev = CoreSim.developerDirectory() else { return nil }
        let candidates = [
            URL(fileURLWithPath: dev).deletingLastPathComponent().appending(path: "SharedFrameworks/SimulatorKit.framework/SimulatorKit").path,
            dev + "/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit",
        ]
        guard let handle = candidates.lazy.compactMap({ FileManager.default.fileExists(atPath: $0) ? dlopen($0, RTLD_NOW) : nil }).first else {
            SimPrivateLog.once("simkit", "SimulatorKit didn't load; device input uses the ui_tap tool.")
            return nil
        }
        func sym<T>(_ name: String, _: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let mouse = sym("IndigoHIDMessageForMouseNSEvent", Mouse.self),
              let button = sym("IndigoHIDMessageForButton", Button.self),
              let keyboard = sym("IndigoHIDMessageForKeyboardArbitrary", Keyboard.self),
              let cls = (objc_getClass("SimDeviceLegacyHIDClient") ?? objc_getClass("SimulatorKit.SimDeviceLegacyHIDClient")) as? AnyClass else {
            SimPrivateLog.once("simkit-symbols", "SimulatorKit changed (Indigo functions missing); device input uses the ui_tap tool.")
            return nil
        }
        return IndigoSymbols(mouse: mouse, button: button, keyboard: keyboard,
                             arbitrary: sym("IndigoHIDMessageForHIDArbitrary", Arbitrary.self), clientClass: cls)
    }
}
