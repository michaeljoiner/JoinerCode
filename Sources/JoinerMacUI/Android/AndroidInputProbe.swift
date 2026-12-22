import Foundation
import CoreGraphics
import CoreImage
import CoreVideo

/// Debug check of live input on a device, off unless JOINER_ANDROID_INPUT_SERIAL names an adb serial.
/// It drives the device through the same code the Devices panel uses (AndroidScreenHub, the stream's
/// touch, scroll, key, text and rotate messages, AndroidTooling.setPosture) and saves a numbered PNG into
/// JOINER_ANDROID_PROBE_DIR after each step, with one line per step saying what was sent and whether the
/// picture changed. Unlike AndroidLiveProbe it does send input, so point it only at a device of your own.
@MainActor
enum AndroidInputProbe {
    nonisolated static let serialVariable = "JOINER_ANDROID_INPUT_SERIAL"
    nonisolated static let allowFallbackVariable = "JOINER_ANDROID_INPUT_ALLOW_FALLBACK"

    nonisolated static var requestedSerial: String? {
        ProcessInfo.processInfo.environment[serialVariable].flatMap { $0.isEmpty ? nil : $0 }
    }

    struct Result {
        var lines: [String] = []
        var failures: [String] = []
        var usedStream = false
        mutating func say(_ s: String) { lines.append(s); print(s) }
        mutating func fail(_ s: String) { failures.append(s); say("FAIL: " + s) }
    }

    static func run(serial: String, directory: String = ProcessInfo.processInfo.environment[AndroidLiveProbe.directoryVariable] ?? NSTemporaryDirectory(),
                    settle: Duration = .milliseconds(1500)) async -> Result {
        var r = Result()
        let env = ProcessInfo.processInfo.environment
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        guard AndroidTooling.adb() != nil else { r.fail("adb was not found (looked in ANDROID_HOME, ~/Library/Android/sdk, Homebrew)"); return r }
        let status = await AndroidTooling.scrcpy()
        r.say("scrcpy: \(status)")

        // 1. Connect through the hub, exactly as a panel tile does.
        let hub = AndroidScreenHub.shared
        let holder = UUID()
        let t0 = ContinuousClock.now
        guard let stream = await hub.attach(deviceID: serial, holder: holder) else {
            let why = hub.failure(for: serial) ?? "unknown"
            r.say("01 connect: stream unavailable (\(why)); the panel would use the screencap fallback")
            if let png = await LiveDevicePreviewSource.capture(id: serial, platform: .android) {
                let path = (directory as NSString).appendingPathComponent("01-start.png")
                try? png.write(to: URL(fileURLWithPath: path))
                r.say("01 connect: screencap fallback frame saved to \(path)")
            } else {
                r.say("01 connect: screencap fallback also failed")
            }
            if env[allowFallbackVariable] != "1" { r.fail("fell back to screencap: \(why)") }
            return r
        }
        r.usedStream = true
        var waited = 0
        while stream.latest == nil, !stream.ended, waited < 100 { try? await Task.sleep(for: .milliseconds(100)); waited += 1 }
        let firstFrame = ContinuousClock.now - t0
        let size = stream.videoSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "none"
        r.say("01 connect: stream in use, codec \(stream.codec.isEmpty ? "?" : stream.codec), device \(stream.deviceName), frame \(size), first frame after \(String(format: "%.2f", Double(firstFrame.components.seconds) + Double(firstFrame.components.attoseconds) / 1e18)) s")
        var previous: [UInt8]? = nil
        var step = 1
        func capture(_ name: String, _ sent: String, panelCrop: Bool = false) async {
            try? await Task.sleep(for: settle)
            let label = String(format: "%02d", step)
            guard let pb = stream.latest else { r.say("\(label) \(sent): no frame"); step += 1; return }
            let path = (directory as NSString).appendingPathComponent("\(label)-\(name).png")
            _ = AndroidLiveProbe.writePNG(pb, to: path)
            if panelCrop {
                let panelPath = (directory as NSString).appendingPathComponent("\(label)-\(name)-panel.png")
                _ = AndroidLiveProbe.writePNG(pb, crop: stream.visibleRect, to: panelPath)
            }
            let sig = signature(pb)
            let changed = previous.map { LiveDevicePreviewSource.differs($0, sig) }
            previous = sig
            let sz = stream.videoSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "?"
            r.say("\(label) \(sent): frame \(changed.map { $0 ? "changed" : "unchanged" } ?? "first"), \(sz), \(path)")
            step += 1
        }
        /// The size a panel tile would give this picture (DeviceFrame.screenSize at 100%).
        func panelView(for size: CGSize) -> CGSize { DeviceFrame.screenSize(forPixels: size) }
        /// Taps at a fraction of a panel-sized view, mapped exactly as AndroidScreenView maps a click.
        func tapThroughPanel(view: CGSize, at f: CGPoint, video: CGSize, crop: CGRect?, label: String) async {
            let p = CGPoint(x: view.width * f.x, y: view.height * f.y)
            guard let vp = AndroidPointMapper.videoPoint(p, view: view, video: video, crop: crop, fill: false) else {
                r.fail("\(label): view point \(p) mapped outside the picture"); return
            }
            stream.touch(.down, at: vp); stream.touch(.up, at: vp)
            var expect = "?"
            var lcd = stream.fold?.lcd
            if lcd == nil { lcd = await AndroidTooling.avd(forDevice: serial)?.screen }
            if let lcd {
                let natural = (video.width > video.height) == (lcd.width > lcd.height)
                let dev = natural ? lcd : CGSize(width: lcd.height, height: lcd.width)
                expect = "\(Int(vp.x * dev.width / video.width)),\(Int(vp.y * dev.height / video.height))"
            }
            r.say("    \(label): view \(Int(p.x)),\(Int(p.y)) of \(Int(view.width))x\(Int(view.height)) -> video \(Int(vp.x)),\(Int(vp.y)) -> expect device ~\(expect) (pointer location shows it)")
            await capture(label, "tap")
        }
        if stream.latest == nil { r.fail("no frame within 10 s of connecting") }
        await capture("start", "connect")

        guard let video = stream.videoSize else { r.fail("the stream reported no video size"); return await finish(r, hub, serial, holder) }
        func pt(_ fx: CGFloat, _ fy: CGFloat) -> CGPoint {
            let v = stream.videoSize ?? video
            return CGPoint(x: (v.width * fx).rounded(), y: (v.height * fy).rounded())
        }
        func swipeUp() async {
            stream.touch(.down, at: pt(0.5, 0.92))
            for i in 1...10 {
                try? await Task.sleep(for: .milliseconds(16))
                stream.touch(.move, at: pt(0.5, 0.92 - 0.06 * CGFloat(i)))
            }
            stream.touch(.up, at: pt(0.5, 0.32))
        }

        // 2. Wake (BACK_OR_SCREEN_ON: wakes a dark screen, else is Back), then Home.
        stream.backOrWake()
        try? await Task.sleep(for: .milliseconds(500))
        stream.press(.home)
        await capture("after-home", "wake-or-back, HOME")

        // 3. Swipe up for the app drawer, then Back.
        await swipeUp()
        await capture("drawer", "touch down, 10 moves, up (swipe up from bottom middle)")
        stream.press(.back)
        await capture("after-back", "BACK")

        // 4. Scroll in the middle.
        await swipeUp()
        try? await Task.sleep(for: .milliseconds(800))
        stream.scroll(at: pt(0.5, 0.5), h: 0, v: -5)
        await capture("scrolled", "swipe up to the drawer, then scroll down 5 notches at the middle")

        // 5. Search field: tap it when the screen has one, then type through the text route.
        if let field = await searchField(serial: serial, video: stream.videoSize ?? video) {
            stream.touch(.down, at: field); stream.touch(.up, at: field)
            try? await Task.sleep(for: .milliseconds(700))
            r.say("    tapped the search field at \(Int(field.x)),\(Int(field.y))")
        } else {
            r.say("    no search field found in the UI tree; typing into the drawer")
        }
        stream.type("settings")
        await capture("typed", "text \"settings\"")
        stream.press(.back); try? await Task.sleep(for: .milliseconds(400))
        stream.press(.back); try? await Task.sleep(for: .milliseconds(400))
        stream.press(.home)
        await capture("after-back-back-home", "BACK, BACK, HOME")

        // 6. Recents.
        stream.press(.appSwitch)
        await capture("recents", "APP_SWITCH")
        stream.press(.home)
        await capture("after-home-2", "HOME")

        // Pointer location draws a crosshair and the touch's device coordinates on screen, so the captures
        // show where each probe tap landed. Turned off again at the end.
        _ = await AndroidTooling.adb(["-s", serial, "shell", "settings", "put", "system", "pointer_location", "1"])

        // 7. Rotate in Settings (the launcher may hold portrait), check the frame turns wide and a tap lands
        // where the panel would put it, then rotate back.
        _ = await AndroidTooling.adb(["-s", serial, "shell", "am", "start", "-a", "android.settings.SETTINGS"])
        await capture("settings", "am start android.settings.SETTINGS, pointer_location on")
        // The panel's Rotate button runs the emu_rotate tool, which turns auto-rotate off and sets
        // user_rotation (scrcpy's ROTATE_DEVICE is undone at once while auto-rotate is on). Same commands here.
        let autoRotate = await AndroidTooling.adb(["-s", serial, "shell", "settings", "get", "system", "accelerometer_rotation"])
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "1"
        func setRotation(_ n: Int) async {
            _ = await AndroidTooling.adb(["-s", serial, "shell", "settings", "put", "system", "accelerometer_rotation", "0"])
            _ = await AndroidTooling.adb(["-s", serial, "shell", "settings", "put", "system", "user_rotation", String(n)])
        }
        let before = stream.videoSize
        await setRotation(1)
        try? await Task.sleep(for: .seconds(1))
        await capture("rotated", "rotate right (accelerometer_rotation 0, user_rotation 1)")
        if let v = stream.videoSize {
            let wide = v.width > v.height
            r.say("    rotated: \(Int(before?.width ?? 0))x\(Int(before?.height ?? 0)) -> \(Int(v.width))x\(Int(v.height)) (\(wide ? "wide" : "NOT wide"))")
            if !wide { r.fail("the frame did not turn wide after rotating in Settings") }
            await tapThroughPanel(view: panelView(for: v), at: CGPoint(x: 0.25, y: 0.5), video: v, crop: nil, label: "rotated-tap")
        }
        await setRotation(0)
        _ = await AndroidTooling.adb(["-s", serial, "shell", "settings", "put", "system", "accelerometer_rotation", autoRotate])
        try? await Task.sleep(for: .seconds(1))
        await capture("rotated-back", "rotate back (user_rotation 0, auto-rotate restored to \(autoRotate))")

        // 8. Postures, when the AVD declares a hinge. Each waits for the device state to follow, then the
        // capture shows what the panel shows (cropped to the folded region where the AVD has one).
        if let avd = await AndroidTooling.avd(forDevice: serial), avd.foldable {
            if let region = avd.foldedRegion, let lcd = avd.screen {
                stream.setFold(.init(region: region, lcd: lcd, postures: avd.foldedPostures))
                r.say("    fold region from config: \(Int(region.minX)),\(Int(region.minY)) \(Int(region.width))x\(Int(region.height)) of \(Int(lcd.width))x\(Int(lcd.height)), at \(avd.foldedPostures.map(\.title).sorted())")
            }
            for p in [AndroidPosture.closed, .halfOpen, .open] where avd.postures.contains(p) {
                let t = ContinuousClock.now
                let problem = await AndroidTooling.setPosture(p, device: serial)
                let real = await AndroidTooling.devicePosture(device: serial)
                stream.notePosture(real)
                if let problem { r.fail("posture \(p.title): \(problem)") }
                let secs = Double((ContinuousClock.now - t).components.seconds) + Double((ContinuousClock.now - t).components.attoseconds) / 1e18
                r.say("    posture \(p.title): device state \(real?.title ?? "unknown") after \(String(format: "%.1f", secs)) s, video \(stream.videoSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "?"), panel shows \(stream.visibleRect.map { "crop \(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "whole frame")")
                let name = "posture-\(p.title.lowercased().replacingOccurrences(of: " ", with: "-"))"
                await capture(name, "posture \(p.title) (adb emu posture \(p.rawValue)), panel view saved as \(name)-panel.png", panelCrop: true)
                if let v = stream.videoSize, let crop = stream.visibleRect {
                    // Two taps near opposite corners of the folded picture, through the panel's mapping.
                    let view = panelView(for: crop.size)
                    await tapThroughPanel(view: view, at: CGPoint(x: 0.12, y: 0.12), video: v, crop: crop, label: "\(name)-tap-top-left")
                    await tapThroughPanel(view: view, at: CGPoint(x: 0.88, y: 0.88), video: v, crop: crop, label: "\(name)-tap-bottom-right")
                }
            }
        } else {
            r.say("    no hinge declared (or not an emulator): postures skipped")
        }
        _ = await AndroidTooling.adb(["-s", serial, "shell", "settings", "put", "system", "pointer_location", "0"])
        stream.press(.home)
        return await finish(r, hub, serial, holder)
    }

    /// 9. Disconnect and check the server left the device.
    private static func finish(_ result: Result, _ hub: AndroidScreenHub, _ serial: String, _ holder: UUID) async -> Result {
        var r = result
        hub.detach(deviceID: serial, holder: holder)
        hub.forget(serial)
        try? await Task.sleep(for: .seconds(3))
        if let out = await AndroidTooling.adb(["-s", serial, "shell", "ps", "-A", "-o", "ARGS"], timeout: .seconds(10)) {
            let left = String(decoding: out, as: UTF8.self).contains("com.genymobile.scrcpy.Server")
            r.say("disconnect: scrcpy server \(left ? "STILL RUNNING on the device" : "gone from the device")")
            if left { r.fail("the scrcpy server is still running after disconnect") }
        } else {
            r.say("disconnect: could not list device processes")
        }
        return r
    }

    /// 16 x 16 reduction of a frame, compared with LiveDevicePreviewSource.differs like screenshots are.
    static func signature(_ pb: CVPixelBuffer) -> [UInt8] {
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = CIContext().createCGImage(ci, from: ci.extent) else { return [] }
        return LiveDevicePreviewSource.signature(cg)
    }

    /// The centre of a search field in the UI tree (`uiautomator dump`), in video pixels. Diagnostic only.
    nonisolated static func searchField(serial: String, video: CGSize) async -> CGPoint? {
        guard let out = await AndroidTooling.adb(["-s", serial, "exec-out", "uiautomator", "dump", "/dev/tty"], timeout: .seconds(20)) else { return nil }
        return searchField(inDump: String(decoding: out, as: UTF8.self), video: video)
    }

    nonisolated static func searchField(inDump xml: String, video: CGSize) -> CGPoint? {
        let nodes = xml.components(separatedBy: "<node ").dropFirst()
        func attr(_ n: String, _ k: String) -> String? {
            guard let r = n.range(of: " \(k)=\"") ?? (n.hasPrefix("\(k)=\"") ? n.range(of: "\(k)=\"") : nil) else { return nil }
            return n[r.upperBound...].prefix { $0 != "\"" }.description
        }
        func rect(_ b: String) -> CGRect? {
            let v = b.split(whereSeparator: { !"0123456789".contains($0) }).compactMap { Double($0) }
            return v.count == 4 ? CGRect(x: v[0], y: v[1], width: v[2] - v[0], height: v[3] - v[1]) : nil
        }
        guard let root = nodes.first.flatMap({ attr($0, "bounds") }).flatMap(rect), root.width > 0, root.height > 0 else { return nil }
        for n in nodes {
            let hay = [attr(n, "resource-id"), attr(n, "text"), attr(n, "content-desc")].compactMap { $0?.lowercased() }
            guard hay.contains(where: { $0.contains("search") }), let b = attr(n, "bounds").flatMap(rect), b.width > 0 else { continue }
            return CGPoint(x: (b.midX / root.width * video.width).rounded(), y: (b.midY / root.height * video.height).rounded())
        }
        return nil
    }
}
