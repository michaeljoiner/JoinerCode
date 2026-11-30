import Testing
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import IOSurface
import UniformTypeIdentifiers
import JoinerProtocol
@testable import JoinerMacUI

// A live check of the direct input route against a simulator the orchestrator booted for it. Off
// unless JOINER_SIM_INPUT_UDID is set. It SENDS INPUT, so never point it at a simulator someone else
// is using. It goes through the same code the Devices panel uses: SimFramebufferHub (multi-screen
// framebuffer), SimFramebuffer.touchPoint, SimInputHub / DirectSimInput, ScrollSwipe and SimKeys.
// After each step it waits, writes one PNG per attached screen into JOINER_SIM_PROBE_OUT and prints
// one line: what was sent, the route, the screen in use and whether the picture changed.
//
//   JOINER_SIM_INPUT_UDID=<udid> JOINER_SIM_PROBE_OUT=/some/dir \
//     scripts/with-build-lock.sh xcrun swift test --filter SimInputProbe
//
// Fails when the direct route is unavailable unless JOINER_SIM_INPUT_ALLOW_FALLBACK=1.

private let env = ProcessInfo.processInfo.environment
private let inputUDID = env["JOINER_SIM_INPUT_UDID"]

@MainActor
private final class InputProbe {
    let udid: String
    let fb: SimFramebuffer
    let route: DirectSimInput?
    let out: URL
    var step = 0
    var last: [Int: [UInt8]] = [:]
    var down: SimTouchPoint?

    init(udid: String, fb: SimFramebuffer, route: DirectSimInput?, out: URL) {
        self.udid = udid; self.fb = fb; self.route = route; self.out = out
    }

    var routeName: String { route == nil ? "fallback (none: no direct route; nothing sent)" : "direct" }
    var turns: Int { fb.turns(fallback: nil) }
    var box: CGSize { fb.uprightPoints(turns: turns) ?? CGSize(width: 1, height: 1) }

    func screenName(_ i: Int) -> String {
        let n = fb.screens[i].name
        let safe = n.isEmpty ? "screen\(i)" : n
        return fb.screens.count == 2 ? "\(i == 0 ? "outer" : "inner")-\(safe)" : safe
    }

    func describeScreens() -> String {
        fb.screens.enumerated().map { i, s in
            "\(screenName(i)) id \(s.screenID.map(String.init) ?? "?") \(Int(s.pixelSize.width))x\(Int(s.pixelSize.height))"
                + " scale \(s.scale.map { "\($0)" } ?? "?") uiOrientation \(s.uiOrientation.map(String.init) ?? "?")"
                + (fb.surface(at: i).flatMap(SurfaceProbe.isDark).map { $0 ? " dark" : " lit" } ?? "")
        }.joined(separator: "; ")
    }

    /// Waits, refreshes the panel choice, writes every screen and prints the step line.
    func capture(_ label: String, sent: String, wait: Duration = .milliseconds(1200)) async {
        try? await Task.sleep(for: wait)
        fb.refreshInfo()
        try? await Task.sleep(for: .milliseconds(150))
        fb.recheckScreens()
        step += 1
        var changes: [String] = []
        for i in fb.screens.indices {
            guard let s = fb.surface(at: i) else { changes.append("\(screenName(i)): no surface"); continue }
            let o: CGImagePropertyOrientation = [.up, .right, .down, .left][SimGeometry.normalized(SimGeometry.quarterTurns(screen: fb.screens[i], fallback: nil))]
            let image = CIImage(ioSurface: s).oriented(o)
            guard let cg = CIContext().createCGImage(image, from: image.extent) else { changes.append("\(screenName(i)): unreadable"); continue }
            let sig = LiveDevicePreviewSource.signature(cg)
            let changed = last[i].map { LiveDevicePreviewSource.differs($0, sig) }
            last[i] = sig
            changes.append("\(screenName(i)) \(changed.map { $0 ? "changed" : "unchanged" } ?? "first")")
            let file = out.appending(path: String(format: "%02d-%@-%@.png", step, label, screenName(i)))
            if let dest = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cg, nil)
                _ = CGImageDestinationFinalize(dest)
            }
        }
        print("[sim-input] \(String(format: "%02d", step)) \(label): sent \(sent); route \(routeName);"
              + " in use \(screenName(fb.active)); \(changes.joined(separator: ", "))")
    }

    // Input, all through the production route

    func touch(_ phase: SimTouchPhase, _ p: CGPoint) {
        guard let route, let t = fb.touchPoint(p, inBox: box, turns: turns, clamp: true) else { return }
        route.touch(phase, at: t)
        down = phase == .ended ? nil : t
    }

    /// Unit coordinates (0...1) of the shown screen, upright.
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * box.width, y: y * box.height) }

    func drag(from a: CGPoint, to b: CGPoint, steps: Int = 8) async {
        touch(.began, a)
        for k in 1...steps {
            try? await Task.sleep(for: .milliseconds(30))
            let f = CGFloat(k) / CGFloat(steps)
            touch(.moved, CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f))
        }
        try? await Task.sleep(for: .milliseconds(30))
        touch(.ended, b)
    }

    func press(_ b: SimButton) { _ = route?.press(b) }

    func type(_ keyCodes: [UInt16]) async {
        for code in keyCodes {
            guard let u = SimKeys.usage(keyCode: code) else { continue }
            route?.key(usage: u, down: true)
            try? await Task.sleep(for: .milliseconds(40))
            route?.key(usage: u, down: false)
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    func liftAll() {
        if let d = down { route?.touch(.ended, at: d) }
        down = nil
    }
}

/// The Duo helper binary the app builds (JoinerAppDev DuoHelper), if it has been built on this Mac.
private func duoHelper() -> String? {
    guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
    let dir = caches.appending(path: "JoinerCode/sim-helpers")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter { $0.hasPrefix("joiner-duo-") && !$0.contains(".") }
        .map { dir.appending(path: $0).path }
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

private func runHelper(_ helper: String, udid: String, _ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    p.arguments = ["simctl", "spawn", udid, helper] + args
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

@Suite(.serialized) struct SimInputProbe {
    @MainActor
    @Test(.enabled(if: inputUDID != nil, "Set JOINER_SIM_INPUT_UDID to a simulator booted for this test"))
    func drivesTheSimulatorThroughTheDirectRoute() async throws {
        let udid = try #require(inputUDID)
        let out = URL(fileURLWithPath: env["JOINER_SIM_PROBE_OUT"] ?? NSTemporaryDirectory() + "joiner-sim-input")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let holder = UUID()
        guard let fb = await SimFramebufferHub.shared.attach(udid: udid, holder: holder) else {
            Issue.record("No framebuffer for \(udid)")
            return
        }
        defer { SimFramebufferHub.shared.detach(udid: udid, holder: holder) }
        let route = await SimInputHub.shared.route(for: udid, device: fb.device)
        if route == nil && env["JOINER_SIM_INPUT_ALLOW_FALLBACK"] != "1" {
            Issue.record("The direct input route is unavailable (SimulatorKit missing or changed); set JOINER_SIM_INPUT_ALLOW_FALLBACK=1 to run anyway")
        }
        let probe = InputProbe(udid: udid, fb: fb, route: route, out: out)
        defer { probe.liftAll() }

        // 1. Start
        print("[sim-input] screens: \(probe.describeScreens()); turns \(probe.turns); upright points \(Int(probe.box.width))x\(Int(probe.box.height))")
        await probe.capture("start", sent: "nothing", wait: .milliseconds(300))

        // 2. Home
        probe.press(.home)
        await probe.capture("after-home", sent: "Home button")

        // 3. Swipes across the middle of the panel in use
        await probe.drag(from: probe.at(0.8, 0.5), to: probe.at(0.2, 0.5))
        await probe.capture("after-swipe-left", sent: "touch down at 80%,50%, 8 moves, up at 20%,50%")
        await probe.drag(from: probe.at(0.2, 0.5), to: probe.at(0.8, 0.5))
        await probe.capture("after-swipe-right", sent: "touch down at 20%,50%, 8 moves, up at 80%,50%")

        // 4. Wheel scroll downward from the middle, as the panel turns it into a swipe
        var swipe = ScrollSwipe()
        let mid = probe.at(0.5, 0.45)
        for _ in 0..<10 {
            for (phase, p) in swipe.step(at: mid, dx: 0, dy: 20) { probe.touch(phase, p) }
            try? await Task.sleep(for: .milliseconds(30))
        }
        if let end = swipe.end() { probe.touch(.ended, end) }
        await probe.capture("after-scroll-down", sent: "scroll wheel 10 x 20 pt down from the middle (as a swipe)")

        // 5. Type "settings" (mac key codes s e t t i n g s)
        await probe.type([0x01, 0x0E, 0x11, 0x11, 0x22, 0x2D, 0x05, 0x01])
        await probe.capture("after-typing", sent: "keys s,e,t,t,i,n,g,s (HID usages)")

        // 6. Home, Lock, wake
        probe.press(.home)
        await probe.capture("after-home-2", sent: "Home button")
        probe.press(.lock)
        await probe.capture("after-lock", sent: "Lock button")
        probe.press(.home)
        await probe.capture("after-wake", sent: "Home button (wake)")
        probe.press(.home)
        await probe.capture("after-unlock-home", sent: "Home button")

        // 7. Long press in the middle of the Home screen
        probe.touch(.began, probe.at(0.5, 0.5))
        try? await Task.sleep(for: .seconds(1))
        probe.touch(.ended, probe.at(0.5, 0.5))
        await probe.capture("after-long-press", sent: "touch down at the middle, held 1 s, up")
        probe.press(.home)
        await probe.capture("after-home-3", sent: "Home button")

        // 8. Fold, when this is a folding phone and the app's Duo helper is built
        guard fb.folds else { print("[sim-input] fold: skipped, \(fb.screens.count) screen(s)"); return }
        guard let helper = duoHelper() else {
            print("[sim-input] fold: skipped, the Duo helper isn't built (run sim_fold once from the app to build it)")
            return
        }
        let ok = runHelper(helper, udid: udid, ["hinge", "180"])
        fb.pose = .open
        await probe.capture("after-open", sent: "hinge 180 via \(helper) (\(ok ? "ok" : "failed"))", wait: .seconds(2))
        let inner = fb.screens.indices.max { fb.screens[$0].area < fb.screens[$1].area } ?? 0
        if fb.active != inner {
            print("[sim-input] fold: the code chose \(probe.screenName(fb.active)) after opening; selecting the inner panel for the corner taps")
            fb.select(inner)
        }
        let b = probe.box
        let corners = [("top-left", CGPoint(x: 60, y: 60)), ("top-right", CGPoint(x: b.width - 60, y: 60)),
                       ("bottom-left", CGPoint(x: 60, y: b.height - 60)), ("bottom-right", CGPoint(x: b.width - 60, y: b.height - 60))]
        for (name, p) in corners {
            probe.touch(.began, p)
            try? await Task.sleep(for: .milliseconds(60))
            probe.touch(.ended, p)
            let t = fb.touchPoint(p, inBox: b, turns: probe.turns, clamp: true)
            await probe.capture("after-tap-\(name)", sent: "tap at \(Int(p.x)),\(Int(p.y)) pt upright"
                                + (t.map { String(format: " = surface %.3f,%.3f target 0x%x", $0.surfaceUnit.x, $0.surfaceUnit.y, $0.target) } ?? ""))
        }
        fb.select(nil)
        let closed = runHelper(helper, udid: udid, ["hinge", "0"])
        fb.pose = .closed
        await probe.capture("after-close", sent: "hinge 0 via \(helper) (\(closed ? "ok" : "failed"))", wait: .seconds(2))
    }
}
