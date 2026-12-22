import Foundation
import JoinerAppDev
import JoinerProtocol

// Hardware-style controls: Home, lock, shake and Siri on the simulator; rotation and screen recording on the emulator.
extension JoinerToolRouter {
    func simHome(_ a: ToolArgs) async throws -> ToolOutput {
        let button = (try a.optString("button") ?? "home").lowercased()
        let udid = try await resolveUDID(a)
        switch button {
        case "home", "lock", "siri":
            try await simUI.button(udid, button)
            await record(button == "siri" ? .other("Siri") : .key(button), device: udid)
            let what = ["home": "Pressed Home; the home screen is in front.", "lock": "Pressed the side button (lock or wake).",
                        "siri": "Held for Siri."][button] ?? ""
            return .text(what + " Take a fresh ui_tree before tapping.")
        case "shake":
            // UIKit in the simulator turns this Darwin notification into a motionShake event, the same one Device > Shake sends.
            try await runner.runChecked(CommandSpec("xcrun", ["simctl", "spawn", udid, "notifyutil", "-p", "com.apple.UIKit.SimulatorShake"], timeout: 20))
            return .text("Sent a shake to the app in front.")
        default:
            throw ToolError("Argument 'button' must be home, lock, shake or siri.")
        }
    }

    /// Android `user_rotation` values: 0 natural portrait, 1 a quarter turn counterclockwise, 2 upside down, 3 clockwise.
    static func androidRotation(_ o: DeviceOrientation) -> Int {
        switch o {
        case .portrait: 0
        case .landscapeLeft: 1
        case .portraitUpsideDown: 2
        case .landscapeRight: 3
        }
    }

    static func orientation(androidRotation r: Int) -> DeviceOrientation {
        [.portrait, .landscapeLeft, .portraitUpsideDown, .landscapeRight][((r % 4) + 4) % 4]
    }

    func emuRotate(_ a: ToolArgs) async throws -> ToolOutput {
        let serial = try await resolveSerial(a)
        try requireAVD(serial, "emu_rotate")
        let target: DeviceOrientation
        if let raw = try a.optString("orientation") {
            guard let o = DeviceOrientation(rawValue: raw) else { throw ToolError("Unknown orientation '\(raw)'. See the tool schema for allowed values.") }
            target = o
        } else if let dir = try a.optString("direction") {
            guard dir == "left" || dir == "right" else { throw ToolError("direction is left or right.") }
            let cur = (try? await adbRun(serial, ["shell", "settings", "get", "system", "user_rotation"], timeout: 10))?.out
                .trimmingCharacters(in: .whitespacesAndNewlines)
            target = Self.orientation(androidRotation: cur.flatMap { Int($0) } ?? 0).rotated(clockwise: dir == "right")
        } else {
            throw ToolError("Pass orientation or direction.")
        }
        _ = try await adbRun(serial, ["shell", "settings", "put", "system", "accelerometer_rotation", "0"], timeout: 15)
        _ = try await adbRun(serial, ["shell", "settings", "put", "system", "user_rotation", String(Self.androidRotation(target))], timeout: 15)
        await record(.other("rotation"), device: serial)
        if let name = await emulatorLeaseID(serial) { await admission.setDeviceOrientation(id: name, target) }
        return .text("Turned \(serial) to \(target.rawValue) (auto-rotate off). Take a fresh ui_tree: coordinates changed.")
    }

    /// The lease id (`avd:<name>`) of a running emulator, when the router or anyone else holds one for it.
    func emulatorLeaseID(_ serial: String) async -> String? {
        for em in await state.allEmulators() {
            if let r = await em.allRunning().first(where: { $0.serial == serial }) { return "avd:" + r.avd }
        }
        let name = (try? await adbRun(serial, ["emu", "avd", "name"], timeout: 10))?.out
            .split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) }
        return name.flatMap { $0.isEmpty ? nil : "avd:" + $0 }
    }

    func emuRecord(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let action = try a.string("action")
        let serial = try await resolveSerial(a)
        try requireAVD(serial, "emu_record")
        switch action {
        case "start":
            if await state.hasEmuRecording(serial: serial) { throw ToolError("\(serial) is already recording. Call emu_record with action stop first.") }
            let limit = min(180, max(1, try a.int("time_limit_s", default: 180)))
            let local = try a.optString("path").map { ($0 as NSString).expandingTildeInPath }
                ?? NSTemporaryDirectory() + "joiner-\(GoldenDevice.sanitize(serial))-\(Int(Date().timeIntervalSince1970)).mp4"
            let rec = try await adb.startRecording(serial, devicePath: "/sdcard/joiner-record-\(Int(Date().timeIntervalSince1970)).mp4", timeLimit: limit)
            await state.put(emuRecording: rec, local: local, session: session)
            return .text("Recording \(serial) for up to \(limit) s. Call emu_record with action stop to save it to \(local).")
        case "stop":
            guard let r = await state.takeEmuRecording(serial: serial) else { return .text("No recording is running on \(serial).") }
            try await adb.stopRecording(r.recording, pullTo: r.local)
            let secs = Date().timeIntervalSince(r.startedAt)
            return .text("Saved \(r.local) (\(String(format: "%.1f", secs)) s, \(TraceStore.sizeOnDisk(r.local) / 1024) KB).")
        default:
            throw ToolError("Argument 'action' must be start or stop.")
        }
    }
}
