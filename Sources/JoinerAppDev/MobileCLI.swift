import CryptoKit
import Foundation

/// mobilecli (github.com/mobile-next/mobilecli, FSL-1.1-Apache-2.0): one Go program that drives real
/// iPhones (through its on-device XCTest agent) and real Android phones (adb). JoinerCode uses it for
/// physical phones only; simulators and emulators keep their own tools, and on Android mobilecli's device
/// server holds the only UiAutomation connection, which would block `ui_tree` on an emulator.
///
/// JoinerCode downloads one pinned release on first use and checks its SHA-256, so no npm or Node is needed.
public struct MobileCLI: Sendable {
    public static let version = "1.0.25"
    /// Release asset for Apple silicon and its SHA-256, checked after download.
    static let asset = "mobilecli-\(version)-macos-arm64.zip"
    static let assetSHA256 = "0b4b8242dd62b3b2942d749a1bb76b014f86896c70e6879fc9519b339b85f681"
    static var assetURL: URL { URL(string: "https://github.com/mobile-next/mobilecli/releases/download/\(version)/\(asset)")! }

    /// The iOS agent mobilecli installs on a phone. A provisioning profile must cover this bundle id.
    public static let agentBundleID = "com.mobilenext.devicekit-iosUITests.xctrunner"

    public let executable: String
    let runner: any CommandRunner

    public init(executable: String, runner: any CommandRunner) {
        self.executable = executable
        self.runner = runner
    }

    /// Where JoinerCode keeps its copy: `~/Library/Application Support/JoinerCode/tools/mobilecli/<version>/mobilecli`.
    public static func installedPath(support: URL = defaultSupport) -> URL {
        support.appending(path: "tools/mobilecli/\(version)/mobilecli")
    }

    public static var defaultSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "JoinerCode")
    }

    /// `JOINER_MOBILECLI`, then JoinerCode's copy, then nil (call `install`).
    public static func locate(support: URL = defaultSupport, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let p = environment["JOINER_MOBILECLI"], FileManager.default.isExecutableFile(atPath: p) { return p }
        let mine = installedPath(support: support).path
        return FileManager.default.isExecutableFile(atPath: mine) ? mine : nil
    }

    /// Downloads the pinned release, checks its hash and unpacks it. Returns the executable's path.
    public static func install(support: URL = defaultSupport, runner: any CommandRunner) async throws -> String {
        let dest = installedPath(support: support)
        if FileManager.default.isExecutableFile(atPath: dest.path) { return dest.path }
        let (tmp, response) = try await URLSession.shared.download(from: assetURL)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw AppDevError.invalid("Downloading mobilecli \(version) failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        let data = try Data(contentsOf: tmp)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == assetSHA256 else {
            throw AppDevError.invalid("mobilecli \(version) download did not match its expected SHA-256; not installed.")
        }
        let dir = dest.deletingLastPathComponent()
        let staging = dir.deletingLastPathComponent().appending(path: ".staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        _ = try await runner.runChecked(CommandSpec("/usr/bin/ditto", ["-x", "-k", tmp.path, staging.path], timeout: 60))
        let unpacked = staging.appending(path: "mobilecli")
        guard FileManager.default.fileExists(atPath: unpacked.path) else { throw AppDevError.invalid("mobilecli archive had no mobilecli inside.") }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unpacked.path)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: staging, to: dir)
        return dest.path
    }

    // MARK: Running

    /// Runs a command and returns the envelope's `data`. mobilecli answers `{"status":"ok","data":…}` or
    /// `{"status":"error","error":"…"}`; `snapshot` prints plain text, returned as a string.
    public func run(_ args: [String], device: String? = nil, timeout: TimeInterval = 60) async throws -> Any? {
        let r = try await raw(args, device: device, timeout: timeout)
        return try Self.parse(stdout: r.stdout, stderr: r.err, exitCode: r.exitCode, timedOut: r.timedOut, command: args.first ?? "")
    }

    public func raw(_ args: [String], device: String? = nil, timeout: TimeInterval = 60) async throws -> CommandResult {
        var full = args
        if let device { full += ["--device", device] }
        // The on-device Android server lets go of UiAutomation 5 minutes after the last call, not 30.
        return try await runner.run(CommandSpec(executable, full, environment: ["MOBILECLI_DEVICE_SERVER_IDLE_TIMEOUT": "5m"],
                                                timeout: timeout, outputLimit: 8 << 20))
    }

    static func parse(stdout: Data, stderr: String, exitCode: Int32, timedOut: Bool, command: String) throws -> Any? {
        if timedOut { throw AppDevError.invalid("mobilecli \(command) timed out.") }
        let text = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{"), let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            if (obj["status"] as? String) == "error" {
                throw AppDevError.invalid((obj["error"] as? String).map(clean) ?? "mobilecli \(command) failed.")
            }
            if exitCode != 0 { throw AppDevError.invalid("mobilecli \(command) failed: \(clean(stderr.isEmpty ? text : stderr))") }
            return obj["data"]
        }
        if exitCode != 0 {
            let why = [stderr, text].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? "exit \(exitCode)"
            throw AppDevError.invalid("mobilecli \(command) failed: \(clean(why))")
        }
        return text
    }

    /// Keeps errors short: the last few lines, without Go log timestamps.
    static func clean(_ s: String) -> String {
        let lines = s.split(separator: "\n").map { line -> String in
            let l = String(line)
            // "2026/12/03 14:00:00.123456 message"
            if l.count > 27, l.prefix(4).allSatisfy(\.isNumber), l.dropFirst(4).first == "/" { return String(l.dropFirst(27)) }
            return l
        }
        return lines.suffix(6).joined(separator: "\n")
    }

    // MARK: Devices

    public struct Device: Sendable, Equatable {
        public var id: String
        public var name: String
        public var platform: String   // ios, android
        public var type: String       // real, simulator, emulator
        public var version: String
        public var state: String
        public var model: String

        public var isPhysical: Bool { type == "real" || type == "device" || type == "physical" }
    }

    public func devices() async throws -> [Device] {
        Self.devices(from: try await run(["devices"], timeout: 45))
    }

    static func devices(from data: Any?) -> [Device] {
        let list = (data as? [[String: Any]]) ?? ((data as? [String: Any])?["devices"] as? [[String: Any]]) ?? []
        return list.compactMap { d in
            guard let id = d["id"] as? String else { return nil }
            return Device(id: id, name: d["name"] as? String ?? id, platform: (d["platform"] as? String ?? "").lowercased(),
                          type: (d["type"] as? String ?? "").lowercased(), version: d["version"] as? String ?? "",
                          state: d["state"] as? String ?? "", model: d["model"] as? String ?? "")
        }
    }

    // MARK: iOS agent and provisioning

    /// A development profile that can sign mobilecli's agent for `udid`: get-task-allow, not expired,
    /// lists the phone (or all devices), and its app id is the team wildcard or the agent's own id.
    public struct Profile: Sendable, Equatable {
        public var path: String
        public var name: String
        public var appID: String
        public var expires: Date
    }

    public static func profileFolders(home: String = NSHomeDirectory()) -> [String] {
        [home + "/Library/Developer/Xcode/UserData/Provisioning Profiles", home + "/Library/MobileDevice/Provisioning Profiles"]
    }

    public func provisioningProfile(for udid: String, folders: [String] = MobileCLI.profileFolders(), now: Date = .now) async -> Profile? {
        var best: Profile?
        for folder in folders {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for f in files where f.hasSuffix(".mobileprovision") || f.hasSuffix(".provisionprofile") {
                let path = folder + "/" + f
                guard let r = try? await runner.run(CommandSpec("/usr/bin/security", ["cms", "-D", "-i", path], timeout: 15)),
                      r.exitCode == 0, let p = Self.profile(plist: r.stdout, path: path, udid: udid, now: now) else { continue }
                // A profile made for the agent beats the wildcard; later expiry wins a tie.
                let rank = { (x: Profile) in (x.appID.hasSuffix(Self.agentBundleID) ? 1 : 0, x.expires) }
                if let b = best, rank(p) <= rank(b) { continue }
                best = p
            }
        }
        return best
    }

    static func profile(plist: Data, path: String, udid: String, now: Date) -> Profile? {
        guard let p = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let ent = p["Entitlements"] as? [String: Any],
              let appID = ent["application-identifier"] as? String,
              ent["get-task-allow"] as? Bool == true,
              let expires = p["ExpirationDate"] as? Date, expires > now else { return nil }
        let devices = p["ProvisionedDevices"] as? [String] ?? []
        guard p["ProvisionsAllDevices"] as? Bool == true || devices.contains(where: { $0.caseInsensitiveCompare(udid) == .orderedSame }) else { return nil }
        let suffix = appID.split(separator: ".", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        guard suffix == "*" || suffix == agentBundleID else { return nil }
        return Profile(path: path, name: p["Name"] as? String ?? (path as NSString).lastPathComponent, appID: appID, expires: expires)
    }
}

// MARK: Starting the iOS agent through Xcode

extension MobileCLI {
    /// mobilecli starts its agent with go-ios's own testmanagerd client, which never gets it running on
    /// iOS 27 (mobilecli issue #557). Xcode's `xcodebuild test-without-building` with an xctestrun that
    /// points at the agent already on the phone (`UseDestinationArtifacts`) starts it fine; mobilecli then
    /// finds it running and skips its own launch. The test runs until stopped, serving DeviceKit.
    public static func agentXCTestRun() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>DeviceKit</key>
          <dict>
            <key>UseDestinationArtifacts</key><true/>
            <key>TestHostBundleIdentifier</key><string>\(agentBundleID)</string>
            <key>TestBundleDestinationRelativePath</key><string>__TESTHOST__/PlugIns/devicekit-iosUITests.xctest</string>
            <key>UITargetAppBundleIdentifier</key><string>\(agentBundleID)</string>
            <key>IsUITestBundle</key><true/>
            <key>IsXCTRunnerHostedTestBundle</key><true/>
            <key>TestingEnvironmentVariables</key><dict/>
            <key>EnvironmentVariables</key><dict/>
            <key>CommandLineArguments</key><array/>
          </dict>
        </dict>
        </plist>
        """
    }

    /// The line xcodebuild prints once the agent's long-running test has begun.
    public static let agentStartedLine = "testRunAutomation]' started"

    public static func agentHostSpec(udid: String, xctestrun: String) -> CommandSpec {
        CommandSpec("xcodebuild", ["test-without-building", "-xctestrun", xctestrun, "-destination", "id=\(udid)"],
                    timeout: nil, outputLimit: 256 << 10)
    }
}
