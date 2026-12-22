import Foundation

// MARK: Models

public struct SimRuntime: Sendable, Codable, Hashable, Identifiable {
    public var identifier: String
    public var name: String
    public var version: String
    public var isAvailable: Bool
    public var platform: String?
    public var supportedDeviceTypes: [SimDeviceTypeRef]
    public var id: String { identifier }
}

public struct SimDeviceTypeRef: Sendable, Codable, Hashable {
    public var identifier: String
    public var name: String
    public var productFamily: String?
}

public struct SimDeviceType: Sendable, Codable, Hashable, Identifiable {
    public var identifier: String
    public var name: String
    public var productFamily: String?
    public var modelIdentifier: String?
    public var id: String { identifier }
}

public struct SimDevice: Sendable, Codable, Hashable, Identifiable {
    public var udid: String
    public var name: String
    public var state: String
    public var isAvailable: Bool
    public var deviceTypeIdentifier: String?
    public var runtimeIdentifier: String = ""
    public var dataPathSize: Int64?
    public var id: String { udid }

    enum CodingKeys: String, CodingKey { case udid, name, state, isAvailable, deviceTypeIdentifier, runtimeIdentifier, dataPathSize }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        udid = try c.decode(String.self, forKey: .udid)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(String.self, forKey: .state)
        isAvailable = try c.decodeIfPresent(Bool.self, forKey: .isAvailable) ?? true
        deviceTypeIdentifier = try c.decodeIfPresent(String.self, forKey: .deviceTypeIdentifier)
        runtimeIdentifier = try c.decodeIfPresent(String.self, forKey: .runtimeIdentifier) ?? ""
        dataPathSize = try c.decodeIfPresent(Int64.self, forKey: .dataPathSize)
    }
    public var isBooted: Bool { state == "Booted" }
}

public struct SimctlList: Sendable, Codable, Hashable {
    public var runtimes: [SimRuntime]
    public var deviceTypes: [SimDeviceType]
    public var devices: [SimDevice]

    public func devices(booted: Bool) -> [SimDevice] { devices.filter { $0.isBooted == booted } }
    public func runtime(for device: SimDevice) -> SimRuntime? { runtimes.first { $0.identifier == device.runtimeIdentifier } }
    public func deviceType(for device: SimDevice) -> SimDeviceType? { deviceTypes.first { $0.identifier == device.deviceTypeIdentifier } }

    public static func parse(_ data: Data) throws -> SimctlList {
        struct Raw: Decodable {
            var runtimes: [SimRuntime]?
            var devicetypes: [SimDeviceType]?
            var devices: [String: [SimDevice]]?
        }
        let raw: Raw
        do { raw = try JSONDecoder().decode(Raw.self, from: data) }
        catch { throw AppDevError.parse("simctl list -j: \(error)") }
        var devices: [SimDevice] = []
        for (runtime, list) in (raw.devices ?? [:]).sorted(by: { $0.key < $1.key }) {
            for var d in list { d.runtimeIdentifier = runtime; devices.append(d) }
        }
        return SimctlList(runtimes: raw.runtimes ?? [], deviceTypes: raw.devicetypes ?? [], devices: devices)
    }
}

public struct StatusBarOverride: Sendable, Equatable {
    public var time: String?
    public var dataNetwork: String?
    public var wifiMode: String?
    public var wifiBars: Int?
    public var cellularMode: String?
    public var cellularBars: Int?
    public var operatorName: String?
    public var batteryState: String?
    public var batteryLevel: Int?

    public init(time: String? = nil, dataNetwork: String? = nil, wifiMode: String? = nil, wifiBars: Int? = nil,
                cellularMode: String? = nil, cellularBars: Int? = nil, operatorName: String? = nil,
                batteryState: String? = nil, batteryLevel: Int? = nil) {
        self.time = time; self.dataNetwork = dataNetwork; self.wifiMode = wifiMode; self.wifiBars = wifiBars
        self.cellularMode = cellularMode; self.cellularBars = cellularBars; self.operatorName = operatorName
        self.batteryState = batteryState; self.batteryLevel = batteryLevel
    }

    /// App Store clean: 9:41, full Wi-Fi and cellular, no carrier, 100% battery.
    public static let appStore = StatusBarOverride(
        time: "9:41", dataNetwork: "wifi", wifiMode: "active", wifiBars: 3, cellularMode: "active",
        cellularBars: 4, operatorName: "", batteryState: "charged", batteryLevel: 100)

    var arguments: [String] {
        var a: [String] = []
        func add(_ flag: String, _ v: String?) { if let v { a += [flag, v] } }
        add("--time", time); add("--dataNetwork", dataNetwork); add("--wifiMode", wifiMode)
        add("--wifiBars", wifiBars.map(String.init)); add("--cellularMode", cellularMode)
        add("--cellularBars", cellularBars.map(String.init)); add("--operatorName", operatorName)
        add("--batteryState", batteryState); add("--batteryLevel", batteryLevel.map(String.init))
        return a
    }
}

public enum Appearance: String, Sendable, Codable, CaseIterable { case light, dark }

/// Dynamic Type categories accepted by `simctl ui content_size`.
public enum ContentSize: String, Sendable, Codable, CaseIterable {
    case extraSmall = "extra-small", small, medium, large
    case extraLarge = "extra-large", extraExtraLarge = "extra-extra-large"
    case extraExtraExtraLarge = "extra-extra-extra-large"
    case accessibilityMedium = "accessibility-medium", accessibilityLarge = "accessibility-large"
    case accessibilityExtraLarge = "accessibility-extra-large"
    case accessibilityExtraExtraLarge = "accessibility-extra-extra-large"
    case accessibilityExtraExtraExtraLarge = "accessibility-extra-extra-extra-large"
}

public enum PrivacyAction: String, Sendable { case grant, revoke, reset }

public enum PrivacyService: String, Sendable, CaseIterable {
    case all, calendar, contacts, contactsLimited = "contacts-limited", location
    case locationAlways = "location-always", photosAdd = "photos-add", photos
    case mediaLibrary = "media-library", microphone, motion, reminders, siri
}

public enum ScreenshotMask: String, Sendable { case ignored, alpha, black }
public enum VideoCodec: String, Sendable { case h264, hevc }
public enum AppContainerKind: Sendable, Equatable {
    case app, data, groups, group(String)
    var arg: String {
        switch self { case .app: "app"; case .data: "data"; case .groups: "groups"; case let .group(g): g }
    }
}

public struct LaunchResult: Sendable, Equatable {
    public var bundleID: String
    public var pid: Int32?
    public var raw: String
}

public struct InstalledApp: Sendable, Equatable, Hashable {
    public var bundleID: String
    public var name: String?
    public var path: String?
    public var type: String?          // User, System
    public var dataContainer: String?
}

public struct VideoRecording: Sendable {
    let handle: any RunningCommand
    public let path: String
}

// MARK: Simctl

public struct Simctl: Sendable {
    public let runner: any CommandRunner
    public let gate: any DeviceGate

    public init(runner: any CommandRunner = ProcessRunner(), gate: any DeviceGate) {
        self.runner = runner; self.gate = gate
    }

    func spec(_ args: [String], env: [String: String] = [:], stdin: Data? = nil, timeout: TimeInterval? = 60) -> CommandSpec {
        CommandSpec("xcrun", ["simctl"] + args, environment: env, stdin: stdin, timeout: timeout)
    }

    @discardableResult
    func run(_ args: [String], env: [String: String] = [:], stdin: Data? = nil, timeout: TimeInterval? = 60) async throws -> CommandResult {
        try await runner.runChecked(spec(args, env: env, stdin: stdin, timeout: timeout))
    }

    // Inventory

    public func list() async throws -> SimctlList {
        try SimctlList.parse(try await run(["list", "-j"]).stdout)
    }

    public func create(name: String, deviceTypeID: String, runtimeID: String? = nil) async throws -> String {
        let r = try await run(["create", name, deviceTypeID] + (runtimeID.map { [$0] } ?? []))
        return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func delete(_ udid: String) async throws { try await run(["delete", udid]) }

    // Power (always via the gate)

    public func boot(_ udid: String, name: String? = nil, bootTimeout: TimeInterval = 300) async throws {
        var displayName = name
        if displayName == nil { displayName = try? await list().devices.first { $0.udid == udid }?.name }
        guard await gate.acquire(platform: .ios, id: udid, name: displayName ?? udid) else {
            throw AppDevError.leaseDenied(id: udid)
        }
        // Only a simulator this call booted is shut down again on failure; one that was already
        // booted (by another session) is left running.
        var bootedHere = false
        do {
            let r = try await runner.run(spec(["boot", udid]))
            if r.exitCode != 0 && !r.err.contains("current state: Booted") {
                throw AppDevError.commandFailed(command: "simctl boot", exitCode: r.exitCode, stderr: r.err)
            }
            bootedHere = r.exitCode == 0
            try await run(["bootstatus", udid, "-b"], timeout: bootTimeout)
        } catch {
            if bootedHere { _ = try? await runner.run(spec(["shutdown", udid])) }
            await gate.release(id: udid)
            throw error
        }
    }

    public func shutdown(_ udid: String) async throws {
        let r = try await runner.run(spec(["shutdown", udid]))
        await gate.release(id: udid)
        if r.exitCode != 0 && !r.err.contains("current state: Shutdown") {
            throw AppDevError.commandFailed(command: "simctl shutdown", exitCode: r.exitCode, stderr: r.err)
        }
    }

    public func erase(_ udid: String) async throws { try await run(["erase", udid]) }

    // Apps

    public func install(_ udid: String, appPath: String) async throws { try await run(["install", udid, appPath], timeout: 180) }
    public func uninstall(_ udid: String, bundleID: String) async throws { try await run(["uninstall", udid, bundleID]) }

    /// Launches and returns the pid. Env vars get the SIMCTL_CHILD_ prefix.
    @discardableResult
    public func launch(_ udid: String, bundleID: String, args: [String] = [], env: [String: String] = [:],
                       terminateRunning: Bool = true) async throws -> LaunchResult {
        var a = ["launch"]
        if terminateRunning { a.append("--terminate-running-process") }
        a += [udid, bundleID] + args
        let childEnv = Dictionary(uniqueKeysWithValues: env.map { ("SIMCTL_CHILD_" + $0.key, $0.value) })
        let r = try await run(a, env: childEnv)
        let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = text.split(separator: ":").last.flatMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
        return LaunchResult(bundleID: bundleID, pid: pid, raw: text)
    }

    /// Launches with `--console` and streams the app's stdout/stderr. Cancel the consumer to stop.
    public func launchWithConsole(_ udid: String, bundleID: String, args: [String] = [],
                                  env: [String: String] = [:]) -> AsyncThrowingStream<String, Error> {
        let childEnv = Dictionary(uniqueKeysWithValues: env.map { ("SIMCTL_CHILD_" + $0.key, $0.value) })
        return runner.stream(spec(["launch", "--console", "--terminate-running-process", udid, bundleID] + args,
                                  env: childEnv, timeout: nil))
    }

    public func terminate(_ udid: String, bundleID: String) async throws { try await run(["terminate", udid, bundleID]) }
    public func openURL(_ udid: String, url: String) async throws { try await run(["openurl", udid, url]) }

    public func appContainer(_ udid: String, bundleID: String, kind: AppContainerKind = .app) async throws -> String {
        let r = try await run(["get_app_container", udid, bundleID, kind.arg])
        return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func listApps(_ udid: String) async throws -> [InstalledApp] {
        Self.parseListApps(try await run(["listapps", udid]).stdout)
    }

    /// `simctl listapps` prints an old-style (OpenStep) plist keyed by bundle id.
    public static func parseListApps(_ data: Data) -> [InstalledApp] {
        guard let obj = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = obj as? [String: Any] else { return [] }
        return dict.map { key, value in
            let d = value as? [String: Any] ?? [:]
            return InstalledApp(
                bundleID: (d["CFBundleIdentifier"] as? String) ?? key,
                name: (d["CFBundleDisplayName"] as? String) ?? (d["CFBundleName"] as? String),
                path: d["Path"] as? String, type: d["ApplicationType"] as? String,
                dataContainer: d["DataContainer"] as? String)
        }.sorted { $0.bundleID < $1.bundleID }
    }

    // Capture

    /// PNG bytes. Written to a temporary file: newer simctl treats "-" as a file name, not stdout.
    public func screenshot(_ udid: String, mask: ScreenshotMask? = nil) async throws -> Data {
        var a = ["io", udid, "screenshot", "--type=png"]
        if let mask { a.append("--mask=\(mask.rawValue)") }
        return try await capturePNG(a)
    }

    public func screenshot(_ udid: String, to path: String, mask: ScreenshotMask? = nil) async throws {
        try await screenshot(udid, mask: mask).write(to: URL(fileURLWithPath: path))
    }

    public func startRecording(_ udid: String, path: String, codec: VideoCodec = .h264) async throws -> VideoRecording {
        let h = try await runner.start(spec(["io", udid, "recordVideo", "--codec=\(codec.rawValue)", "--force", path], timeout: nil))
        if !(await h.waitForOutput(containing: "Recording started", timeout: 20)) {
            h.terminate()
            let r = await h.wait()
            throw AppDevError.commandFailed(command: "simctl io recordVideo", exitCode: r.exitCode, stderr: r.err)
        }
        return VideoRecording(handle: h, path: path)
    }

    /// Sends SIGINT so the movie is finalized, waits for exit, returns the file path.
    public func stopRecording(_ recording: VideoRecording) async throws -> String {
        recording.handle.interrupt()
        let r = await recording.handle.wait()
        guard FileManager.default.fileExists(atPath: recording.path) else {
            throw AppDevError.commandFailed(command: "simctl io recordVideo", exitCode: r.exitCode, stderr: r.err)
        }
        return recording.path
    }

    // Presentation

    public func overrideStatusBar(_ udid: String, _ o: StatusBarOverride = .appStore) async throws {
        try await run(["status_bar", udid, "override"] + o.arguments)
    }
    public func clearStatusBar(_ udid: String) async throws { try await run(["status_bar", udid, "clear"]) }

    public func setAppearance(_ udid: String, _ a: Appearance) async throws { try await run(["ui", udid, "appearance", a.rawValue]) }
    public func appearance(_ udid: String) async throws -> String {
        try await run(["ui", udid, "appearance"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public func setContentSize(_ udid: String, _ s: ContentSize) async throws { try await run(["ui", udid, "content_size", s.rawValue]) }
    public func contentSize(_ udid: String) async throws -> String {
        try await run(["ui", udid, "content_size"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public func setIncreaseContrast(_ udid: String, _ on: Bool) async throws {
        try await run(["ui", udid, "increase_contrast", on ? "enabled" : "disabled"])
    }

    // Simulated hardware and data

    /// APNs payload must be a JSON object with an `aps` key, at most 4096 bytes. Written to a temp file.
    public func push(_ udid: String, bundleID: String, payloadJSON: Data) async throws {
        guard payloadJSON.count <= 4096 else { throw AppDevError.invalid("push payload is \(payloadJSON.count) bytes; max 4096") }
        guard let obj = try? JSONSerialization.jsonObject(with: payloadJSON) as? [String: Any], obj["aps"] != nil else {
            throw AppDevError.invalid("push payload must be a JSON object with an 'aps' key")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("joiner-push-\(UUID().uuidString).json")
        try payloadJSON.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await run(["push", udid, bundleID, url.path])
    }

    public static func pushPayload(title: String, body: String, badge: Int? = nil, sound: String? = "default",
                                   userInfo: [String: String] = [:]) -> Data {
        var aps: [String: Any] = ["alert": ["title": title, "body": body]]
        if let badge { aps["badge"] = badge }
        if let sound { aps["sound"] = sound }
        var root: [String: Any] = ["aps": aps]
        for (k, v) in userInfo { root[k] = v }
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? Data()
    }

    public func setLocation(_ udid: String, latitude: Double, longitude: Double) async throws {
        try await run(["location", udid, "set", "\(latitude),\(longitude)"])
    }
    /// At least two waypoints.
    public func startRoute(_ udid: String, waypoints: [(lat: Double, lon: Double)], speed: Double = 20) async throws {
        guard waypoints.count >= 2 else { throw AppDevError.invalid("a route needs at least two waypoints") }
        try await run(["location", udid, "start", "--speed=\(speed)"] + waypoints.map { "\($0.lat),\($0.lon)" })
    }
    public func runLocationScenario(_ udid: String, _ scenario: String) async throws { try await run(["location", udid, "run", scenario]) }
    public func clearLocation(_ udid: String) async throws { try await run(["location", udid, "clear"]) }

    public func privacy(_ udid: String, _ action: PrivacyAction, _ service: PrivacyService, bundleID: String? = nil) async throws {
        if action != .reset && bundleID == nil { throw AppDevError.invalid("\(action.rawValue) requires a bundle identifier") }
        try await run(["privacy", udid, action.rawValue, service.rawValue] + (bundleID.map { [$0] } ?? []))
    }

    public func addRootCertificate(_ udid: String, path: String) async throws { try await run(["keychain", udid, "add-root-cert", path]) }
    public func addCertificate(_ udid: String, path: String) async throws { try await run(["keychain", udid, "add-cert", path]) }
    public func resetKeychain(_ udid: String) async throws { try await run(["keychain", udid, "reset"]) }

    public func pasteboardGet(_ udid: String) async throws -> String { try await run(["pbpaste", udid]).out }
    public func pasteboardSet(_ udid: String, _ text: String) async throws { try await run(["pbcopy", udid], stdin: Data(text.utf8)) }

    public func addMedia(_ udid: String, paths: [String]) async throws { try await run(["addmedia", udid] + paths) }

    // Logs

    /// Live log lines for one process (by name) or a custom predicate.
    public func logs(_ udid: String, process: String? = nil, predicate: String? = nil,
                     level: String = "debug") -> AsyncThrowingStream<String, Error> {
        var p = predicate
        if p == nil, let process { p = "process == \"\(process.replacingOccurrences(of: "\"", with: ""))\"" }
        var a = ["spawn", udid, "log", "stream", "--style", "compact", "--level", level]
        if let p { a += ["--predicate", p] }
        return runner.stream(spec(a, timeout: nil))
    }
}
