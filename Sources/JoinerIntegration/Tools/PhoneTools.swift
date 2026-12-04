import Foundation
import JoinerAppDev
import JoinerProtocol

/// Which agent holds which real phone. A phone has no Mac memory cost, so it stays out of the admission
/// controller's device leases; this only keeps two agents from tapping one phone at once.
actor PhoneClaims {
    private var holders: [String: SessionID] = [:]
    private var cli: MobileCLI?
    /// The xcodebuild that keeps mobilecli's agent running on each iPhone, by udid.
    private var hosts: [String: any RunningCommand] = [:]

    func holder(_ id: String) -> SessionID? { holders[id] }

    /// Claims `id` for `session`. Returns the other holder when someone else has it and `force` is off.
    func claim(_ id: String, _ session: SessionID?, force: Bool) -> SessionID? {
        guard let session else { return nil }
        if let h = holders[id], h != session, !force { return h }
        holders[id] = session
        return nil
    }

    func release(_ id: String, _ session: SessionID?) -> Bool {
        guard let h = holders[id], h == session || session == nil else { return false }
        holders[id] = nil
        stopHost(id)
        return true
    }

    /// Frees the session's phones and stops their agent hosts.
    func sessionEnded(_ session: SessionID) {
        for (id, h) in holders where h == session { stopHost(id) }
        holders = holders.filter { $0.value != session }
    }

    func stopHost(_ udid: String) {
        hosts.removeValue(forKey: udid)?.terminate()
    }

    private func hostEnded(_ udid: String, pid: Int32) {
        if hosts[udid]?.pid == pid { hosts[udid] = nil }
    }

    /// Starts mobilecli's agent on an iPhone through Xcode, unless this daemon already keeps it running.
    func ensureIOSAgent(_ udid: String, runner: any CommandRunner, support: URL = MobileCLI.defaultSupport) async throws {
        if hosts[udid] != nil { return }
        let dir = support.appending(path: "tools/mobilecli")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "devicekit.xctestrun")
        try Data(MobileCLI.agentXCTestRun().utf8).write(to: file)
        let cmd = try await runner.start(MobileCLI.agentHostSpec(udid: udid, xctestrun: file.path))
        hosts[udid] = cmd
        let pid = cmd.pid
        Task { [weak self] in
            _ = await cmd.wait()
            await self?.hostEnded(udid, pid: pid)
        }
        guard await cmd.waitForOutput(containing: MobileCLI.agentStartedLine, timeout: 120) else {
            let tail = await Self.tail(of: cmd)
            stopHost(udid)
            throw AppDevError.invalid("Xcode could not start the phone helper. Unlock the phone and approve any passcode or Face ID prompt on it (iOS asks before UI automation starts), check Settings > Developer > Enable UI Automation, then try again.\n" + tail)
        }
        // DeviceKit opens its server a moment after the test begins.
        try? await Task.sleep(for: .seconds(2))
    }

    private static func tail(of cmd: any RunningCommand) async -> String {
        cmd.terminate()
        let r = await cmd.wait()
        let lines = (r.out + "\n" + r.err).split(separator: "\n").filter { $0.contains("rror") || $0.contains("ailed") }
        return lines.suffix(4).joined(separator: "\n")
    }

    /// Tests hand in a mobilecli backed by a fake runner.
    func use(_ cli: MobileCLI) { self.cli = cli }

    func mobileCLI(runner: any CommandRunner) async throws -> MobileCLI {
        if let cli { return cli }
        let path: String
        if let found = MobileCLI.locate() { path = found } else { path = try await MobileCLI.install(runner: runner) }
        let made = MobileCLI(executable: path, runner: runner)
        cli = made
        return made
    }
}

extension JoinerToolRouter {
    func dispatchPhone(name: String, args a: ToolArgs, session: SessionID?) async throws -> ToolOutput? {
        guard name.hasPrefix("phone_") else { return nil }
        let cli = try await phones.mobileCLI(runner: runner)
        if name == "phone_list" { return try await phoneList(cli) }
        let device = try await phoneDevice(a, cli, session: session)
        let id = device.id
        if device.platform == "ios", Self.needsIOSAgent.contains(name) {
            try await phones.ensureIOSAgent(id, runner: runner)
        }
        switch name {
        case "phone_setup": return try await phoneSetup(device, cli)
        case "phone_release":
            return .text(await phones.release(id, session) ? "Released \(device.name)." : "You did not hold \(device.name).")
        case "phone_apps":
            let data = try await cli.run(["apps", "list"], device: id, timeout: 60)
            let apps = (data as? [[String: Any]] ?? []).map { app -> String in
                let pkg = app["packageName"] as? String ?? "?"
                let n = app["appName"] as? String
                let v = app["version"] as? String
                return pkg + (n.map { " \($0)" } ?? "") + (v.map { " \($0)" } ?? "")
            }.sorted()
            return .text(apps.isEmpty ? "No apps listed." : "\(apps.count) apps on \(device.name):\n" + apps.joined(separator: "\n"))
        case "phone_launch":
            let app = try a.string("app")
            _ = try await cli.run(["apps", "launch", app], device: id, timeout: 60)
            return .text("Launched \(app) on \(device.name). Take phone_tree or phone_screenshot to see it.")
        case "phone_terminate":
            let app = try a.string("app")
            _ = try await cli.run(["apps", "terminate", app], device: id, timeout: 30)
            return .text("Closed \(app).")
        case "phone_open_url":
            let url = try a.string("url")
            _ = try await cli.run(["url", url], device: id, timeout: 30)
            return .text("Opened \(url) on \(device.name).")
        case "phone_screenshot":
            let file = FileManager.default.temporaryDirectory.appending(path: "joiner-phone-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: file) }
            _ = try await cli.run(["screenshot", "--format", "png", "--output", file.path], device: id, timeout: 60)
            let png = try Data(contentsOf: file)
            var out = try screenshotOutput(png, fullSize: try a.bool("fullSize", default: false), savePath: try a.optString("savePath"))
            out.blocks.append(.text("Taps use screen points, not these pixels: prefer a ref from phone_tree."))
            return out
        case "phone_tree":
            var args = ["snapshot"]
            if try a.bool("full", default: false) { args.append("--full") }
            let text = try await cli.run(args, device: id, timeout: 60) as? String ?? ""
            return .text(text.isEmpty ? "The screen has no elements (still loading, or a locked phone)." :
                            text + "\n\nTap an element with phone_tap ref (for example @e5). Refs last until the next phone_tree.")
        case "phone_tap":
            let target = try phoneTarget(a)
            let ms = try a.optInt("longPressMs")
            if let ms {
                _ = try await cli.run(["io", "longpress", target, "--duration", String(max(100, ms))], device: id, timeout: 30)
            } else {
                _ = try await cli.run(["io", try a.bool("double", default: false) ? "doubletap" : "tap", target], device: id, timeout: 30)
            }
            return .text("Tapped \(target). Take a fresh phone_tree before the next tap if the screen changed.")
        case "phone_swipe":
            let points = try await phoneSwipePoints(a, cli, id)
            var args = ["io", "swipe", points]
            if let ms = try a.optInt("durationMs") { args += ["--duration", String(max(50, ms))] }
            _ = try await cli.run(args, device: id, timeout: 30)
            return .text("Swiped \(points).")
        case "phone_type":
            let text = try a.string("text")
            _ = try await cli.run(["io", try a.bool("replace", default: false) ? "fill" : "text", text], device: id, timeout: 60)
            if try a.bool("pressEnter", default: false) { _ = try await cli.run(["io", "button", "ENTER"], device: id, timeout: 15) }
            return .text("Typed \(text.count) characters.")
        case "phone_button":
            let b = try a.string("button").uppercased()
            _ = try await cli.run(["io", "button", b], device: id, timeout: 15)
            return .text("Pressed \(b).")
        default:
            return .fail("Unknown tool: \(name)")
        }
    }

    /// Calls that need mobilecli's agent running on an iPhone (list, apps, setup and release don't).
    static let needsIOSAgent: Set<String> = ["phone_launch", "phone_terminate", "phone_open_url", "phone_screenshot", "phone_tree",
                                             "phone_tap", "phone_swipe", "phone_type", "phone_button"]

    // MARK: Helpers

    /// The phone a call means: `device` (id or name), else the one this session holds, else the only
    /// connected phone. Real phones only. Claims it for the session; refuses one another agent holds.
    func phoneDevice(_ a: ToolArgs, _ cli: MobileCLI, session: SessionID?) async throws -> MobileCLI.Device {
        let phones = try await cli.devices().filter(\.isPhysical)
        let want = try a.optString("device")?.trimmingCharacters(in: .whitespaces)
        let device: MobileCLI.Device
        if let want, !want.isEmpty {
            guard let d = phones.first(where: { $0.id.caseInsensitiveCompare(want) == .orderedSame })
                    ?? phones.first(where: { $0.name.localizedCaseInsensitiveCompare(want) == .orderedSame })
                    ?? phones.first(where: { $0.name.localizedCaseInsensitiveContains(want) }) else {
                throw ToolError("No connected phone matches '\(want)'. phone_list shows what is connected (simulators and emulators have their own sim_ and emu_ tools).")
            }
            device = d
        } else {
            var mine: MobileCLI.Device?
            for p in phones where await self.phones.holder(p.id) == session && session != nil { mine = p; break }
            if let mine { device = mine }
            else if phones.count == 1, let only = phones.first { device = only }
            else if phones.isEmpty { throw ToolError("No real phone is connected. Plug it in by USB, unlock it and trust this Mac, then call phone_list.") }
            else { throw ToolError("Several phones are connected; pass device (id or name from phone_list).") }
        }
        if let other = await self.phones.claim(device.id, session, force: try a.bool("force", default: false)) {
            throw ToolError("\(device.name) is in use by \(sessionLabel(other)). Pass force true only if the user or your coordinator asked you to take it.")
        }
        return device
    }

    func sessionLabel(_ s: SessionID) -> String { "another agent (\(s.prefix(8)))" }

    func phoneList(_ cli: MobileCLI) async throws -> ToolOutput {
        let phones = try await cli.devices().filter(\.isPhysical)
        if phones.isEmpty {
            return .text("No real phones connected. iPhone: plug in by USB, unlock, tap Trust, and turn on Developer Mode (Settings > Privacy & Security). Android: turn on USB debugging and accept this Mac's key.")
        }
        var lines: [String] = []
        for p in phones {
            let holder = await phones_holderNote(p.id)
            lines.append("\(p.id)  \(p.name)  \(p.platform) \(p.version)  \(p.state)\(p.model.isEmpty ? "" : "  \(p.model)")\(holder)")
        }
        return .text(lines.joined(separator: "\n") + "\n\nOn an iPhone, call phone_setup once first: it installs mobilecli's helper app, which taps and reads the screen.")
    }

    private func phones_holderNote(_ id: String) async -> String {
        guard let h = await phones.holder(id) else { return "" }
        return "  held by \(sessionLabel(h))"
    }

    /// iPhones need mobilecli's XCTest agent, signed with a development profile that covers the phone.
    func phoneSetup(_ d: MobileCLI.Device, _ cli: MobileCLI) async throws -> ToolOutput {
        guard d.platform == "ios" else { return .text("\(d.name) is Android: nothing to install. USB debugging must stay allowed for this Mac.") }
        if let status = try? await cli.run(["agent", "status"], device: d.id, timeout: 60) as? [String: Any],
           let agent = status["agent"] as? [String: Any], let v = agent["version"] as? String {
            try await phones.ensureIOSAgent(d.id, runner: runner)
            return .text("\(d.name) has the mobilecli agent \(v), and it is running. Ready: phone_tree, phone_tap, phone_screenshot.")
        }
        guard let profile = await cli.provisioningProfile(for: d.id) else {
            throw ToolError("No development provisioning profile covers \(d.name) (\(d.id)). Ask the owner to open Xcode once with this phone connected and a team signed in (Xcode makes a wildcard team profile), or to add the phone to their team's profile, then call phone_setup again.")
        }
        _ = try await cli.run(["agent", "install", "--provisioning-profile", profile.path], device: d.id, timeout: 300)
        try await phones.ensureIOSAgent(d.id, runner: runner)
        return .text("Installed and started the mobilecli agent on \(d.name), signed with \"\(profile.name)\". Ready: phone_tree, phone_tap, phone_screenshot.")
    }

    func phoneTarget(_ a: ToolArgs) throws -> String {
        if let ref = try a.optString("ref"), !ref.isEmpty { return ref.hasPrefix("@") ? ref : "@" + ref }
        guard let x = try a.optDouble("x"), let y = try a.optDouble("y") else { throw ToolError("Pass ref (from phone_tree) or x and y in screen points.") }
        return "\(Int(x.rounded())),\(Int(y.rounded()))"
    }

    func phoneSwipePoints(_ a: ToolArgs, _ cli: MobileCLI, _ id: String) async throws -> String {
        if let fx = try a.optDouble("fromX"), let fy = try a.optDouble("fromY"), let tx = try a.optDouble("toX"), let ty = try a.optDouble("toY") {
            return [fx, fy, tx, ty].map { String(Int($0.rounded())) }.joined(separator: ",")
        }
        guard let dir = try a.optString("direction") else { throw ToolError("phone_swipe needs direction (up, down, left, right) or fromX, fromY, toX, toY.") }
        let size = try await phoneScreenSize(cli, id)
        return try Self.swipePoints(direction: dir, width: size.w, height: size.h)
    }

    /// A swipe across the middle 60% of the screen. "up" moves the finger up, which scrolls content down the list.
    static func swipePoints(direction: String, width w: Double, height h: Double) throws -> String {
        let cx = w / 2, cy = h / 2
        let p: [Double]
        switch direction.lowercased() {
        case "up": p = [cx, h * 0.8, cx, h * 0.2]
        case "down": p = [cx, h * 0.2, cx, h * 0.8]
        case "left": p = [w * 0.8, cy, w * 0.2, cy]
        case "right": p = [w * 0.2, cy, w * 0.8, cy]
        default: throw ToolError("direction is up, down, left or right.")
        }
        return p.map { String(Int($0.rounded())) }.joined(separator: ",")
    }

    func phoneScreenSize(_ cli: MobileCLI, _ id: String) async throws -> (w: Double, h: Double) {
        let info = try await cli.run(["device", "info"], device: id, timeout: 30) as? [String: Any]
        let dev = info?["device"] as? [String: Any] ?? info
        if let s = dev?["screenSize"] as? [String: Any], let w = s["width"] as? Double, let h = s["height"] as? Double, w > 0, h > 0 {
            return (w, h)   // already in points, the unit taps and swipes use
        }
        throw ToolError("Could not read the screen size; pass fromX, fromY, toX and toY.")
    }
}
