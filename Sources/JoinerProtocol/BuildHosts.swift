import Foundation

/// A Mac on the LAN that runs builds and tests over SSH when this Mac's heavy-job pool is busy (Settings >
/// Build Macs, `joiner remote`). Saved in `<supportRoot>/build-hosts.json`, which the daemon, the Mac app
/// and the CLI all read, so the format lives here.
///
/// Every field ends up in an SSH config file or a remote shell command, so `validationProblem` is strict:
/// names, host names and users are plain words, paths have no quotes or line breaks.
public struct BuildHost: Codable, Sendable, Hashable, Identifiable {
    /// Short name agents and the CLI use (`--host mini`).
    public var name: String
    /// DNS name or address (`Sams-Mac-mini.local`, `192.168.1.20`).
    public var hostname: String
    /// Login on the build Mac. Nil: the same user name as on this Mac.
    public var user: String?
    /// Private key for this host. Nil: `defaultKeyPath`.
    public var keyPath: String?
    public var port: Int?
    /// Off keeps the host listed but never offered or used.
    public var enabled: Bool
    /// Where project mirrors live on the build Mac. Nil: `defaultRemoteRoot`.
    public var remoteRoot: String?
    /// `HostInfo.mac`, `.windows` or `.linux`, found on first contact and then kept. Nil: not known yet
    /// (hosts saved before this field are Macs).
    public var os: String?
    /// The login shell commands run under ("zsh", "bash", "pwsh"). Nil: not known yet.
    public var shell: String?

    public var id: String { name }

    public static let defaultKeyPath = "~/.ssh/joinercode_buildhost"
    public static let defaultRemoteRoot = "~/JoinerBuilds"

    public init(name: String, hostname: String, user: String? = nil, keyPath: String? = nil, port: Int? = nil,
                enabled: Bool = true, remoteRoot: String? = nil, os: String? = nil, shell: String? = nil) {
        self.name = name; self.hostname = hostname; self.user = user; self.keyPath = keyPath
        self.port = port; self.enabled = enabled; self.remoteRoot = remoteRoot
        self.os = os; self.shell = shell
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        hostname = try c.decode(String.self, forKey: .hostname)
        user = try c.decodeIfPresent(String.self, forKey: .user)
        keyPath = try c.decodeIfPresent(String.self, forKey: .keyPath)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        remoteRoot = try c.decodeIfPresent(String.self, forKey: .remoteRoot)
        os = try c.decodeIfPresent(String.self, forKey: .os)
        shell = try c.decodeIfPresent(String.self, forKey: .shell)
    }

    public var resolvedKeyPath: String { keyPath.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultKeyPath }
    public var resolvedRemoteRoot: String { remoteRoot.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultRemoteRoot }

    /// `user@host` for display.
    public var address: String { (user.map { $0 + "@" } ?? "") + hostname + (port.map { ":\($0)" } ?? "") }

    /// Why this host can't be saved or used, or nil when it is fine.
    public var validationProblem: String? {
        if !Self.isValidName(name) { return "The name can use letters, digits, dot, dash and underscore (up to 32), starting with a letter or digit." }
        if !Self.isValidHostname(hostname) { return "The host name can use letters, digits, dots, dashes and colons only." }
        if let user, !user.isEmpty, !Self.isValidUser(user) { return "The user name can use letters, digits, dot, dash and underscore only." }
        if let port, !(1...65535).contains(port) { return "The port must be between 1 and 65535." }
        if !Self.isSafePath(resolvedKeyPath) { return "The key path can't contain quotes, backslashes or line breaks." }
        // Before first contact the system isn't known, so a drive path is let through for a Windows host.
        let maybeWindows = os != HostInfo.mac && os != HostInfo.linux
        if !Self.isValidRemoteRoot(resolvedRemoteRoot, windows: maybeWindows) {
            return maybeWindows
                ? "The remote folder must be ~/something or a drive path such as C:\\JoinerBuilds, using letters, digits, dot, dash, underscore and slashes."
                : "The remote folder must be ~/something or an absolute path using letters, digits, dot, dash, underscore and slash."
        }
        return nil
    }

    static func word(_ s: String, extra: Set<Character>, max: Int) -> Bool {
        guard let first = s.first, !s.isEmpty, s.count <= max, first.isASCII, first.isLetter || first.isNumber else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
    }
    public static func isValidName(_ s: String) -> Bool { word(s, extra: [".", "-", "_"], max: 32) }
    public static func isValidHostname(_ s: String) -> Bool { word(s, extra: [".", "-", ":"], max: 253) }
    public static func isValidUser(_ s: String) -> Bool { word(s, extra: [".", "-", "_"], max: 64) }
    static func isSafePath(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 1024 && !s.contains { "\"'\\\n\r\0`$".contains($0) }
    }
    /// `C:\x` or `C:/x`: a drive letter, a colon and a slash.
    public static func isDrivePath(_ s: String) -> Bool {
        let c = Array(s)
        return c.count > 3 && c[0].isASCII && c[0].isLetter && c[1] == ":" && (c[2] == "\\" || c[2] == "/")
    }

    /// `~/JoinerBuilds` or `/Volumes/Builds/x`: only characters that need no quoting in a remote shell or an
    /// rsync destination, and no `..`.
    ///
    /// With `windows` a drive path is accepted too (`C:\JoinerBuilds`, `D:/Builds/x`), with either slash.
    /// A Windows host also takes `~/x`, which means the user's profile folder there.
    public static func isValidRemoteRoot(_ s: String, windows: Bool = false) -> Bool {
        let body: Substring
        var separators: Set<Character> = ["/"]
        if s.hasPrefix("~/") { body = s.dropFirst(2) }
        else if s.hasPrefix("/") { body = s.dropFirst() }
        else if windows, isDrivePath(s) { body = s.dropFirst(3); separators = ["/", "\\"] }
        else { return false }
        guard !body.isEmpty, s.count <= 200 else { return false }
        let parts = body.split(omittingEmptySubsequences: false, whereSeparator: { separators.contains($0) })
        return parts.allSatisfy { p in
            !p.isEmpty && p != "." && p != ".." && p.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        }
    }
}

/// `build-hosts.json`.
public struct BuildHostsFile: Codable, Sendable, Hashable {
    public var hosts: [BuildHost]

    public static let fileName = "build-hosts.json"

    public init(hosts: [BuildHost] = []) { self.hosts = hosts }

    public static func url(supportRoot: URL) -> URL { supportRoot.appending(path: fileName) }

    /// A missing or unreadable file is an empty list.
    public static func load(from url: URL) -> BuildHostsFile {
        guard let data = try? Data(contentsOf: url),
              let f = try? JSONDecoder().decode(BuildHostsFile.self, from: data) else { return BuildHostsFile() }
        return f
    }

    public func write(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try e.encode(self)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public func host(named name: String) -> BuildHost? {
        hosts.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Adds or replaces (by name, ignoring case).
    public mutating func upsert(_ h: BuildHost) {
        if let i = hosts.firstIndex(where: { $0.name.caseInsensitiveCompare(h.name) == .orderedSame }) { hosts[i] = h } else { hosts.append(h) }
    }

    @discardableResult
    public mutating func remove(named name: String) -> Bool {
        let before = hosts.count
        hosts.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return hosts.count != before
    }
}

/// What a quick look at a build Mac found (`build_hosts`, Settings > Build Macs).
public struct BuildHostHealth: Codable, Sendable, Hashable {
    public var name: String
    public var reachable: Bool
    public var checkedAt: Date
    /// Why it couldn't be reached or read.
    public var error: String?
    /// "27.1" and "27A9275" from `xcodebuild -version`; nil when Xcode isn't set up there.
    public var xcodeVersion: String?
    public var xcodeBuild: String?
    public var freeDiskBytes: UInt64?
    /// `memory_pressure -Q`'s free percentage.
    public var memoryFreePercent: Int?
    public var memoryTotalBytes: UInt64?
    /// Nil when unknown; a desktop Mac is always on AC.
    public var onACPower: Bool?
    public var batteryPercent: Int?
    /// nominal, throttled (a CPU speed limit) or warning (a thermal warning level is set).
    public var thermal: String?
    /// Label of the job holding the build Mac's one-job lock, if one is running.
    public var busyWith: String?
    public var busySince: Date?
    /// The build Mac's home folder, used to turn `~/JoinerBuilds` into a path.
    public var home: String?
    /// Things that make it a worse choice but not unusable (Xcode differs from this Mac's, low disk).
    public var warnings: [String]
    /// `HostInfo.mac`, `.windows` or `.linux`, and its version ("26.1", "10.0.26100").
    public var os: String?
    public var osVersion: String?
    public var cpuCount: Int?
    /// Recent CPU load across all cores, 0 to 100.
    public var cpuLoadPercent: Int?
    /// Tool name to version for what was found there (xcode, swift, cargo, dotnet, msvc, gradle, node,
    /// docker, go). A missing key means not found.
    public var tools: [String: String]?
    /// Space the project mirrors take on the build computer.
    public var mirrorBytes: UInt64?

    public init(name: String, reachable: Bool, checkedAt: Date = Date(), error: String? = nil, xcodeVersion: String? = nil,
                xcodeBuild: String? = nil, freeDiskBytes: UInt64? = nil, memoryFreePercent: Int? = nil, memoryTotalBytes: UInt64? = nil,
                onACPower: Bool? = nil, batteryPercent: Int? = nil, thermal: String? = nil, busyWith: String? = nil,
                busySince: Date? = nil, home: String? = nil, warnings: [String] = [], os: String? = nil, osVersion: String? = nil,
                cpuCount: Int? = nil, cpuLoadPercent: Int? = nil, tools: [String: String]? = nil, mirrorBytes: UInt64? = nil) {
        self.os = os; self.osVersion = osVersion; self.cpuCount = cpuCount; self.cpuLoadPercent = cpuLoadPercent
        self.tools = tools; self.mirrorBytes = mirrorBytes
        self.name = name; self.reachable = reachable; self.checkedAt = checkedAt; self.error = error
        self.xcodeVersion = xcodeVersion; self.xcodeBuild = xcodeBuild; self.freeDiskBytes = freeDiskBytes
        self.memoryFreePercent = memoryFreePercent; self.memoryTotalBytes = memoryTotalBytes; self.onACPower = onACPower
        self.batteryPercent = batteryPercent; self.thermal = thermal; self.busyWith = busyWith; self.busySince = busySince
        self.home = home; self.warnings = warnings
    }

    /// Below this a build computer gets its old build products cleaned up.
    public static let roomyDiskBytes: UInt64 = 20 * 1_073_741_824
    public var wantsDiskCleanup: Bool { reachable && (freeDiskBytes.map { $0 < Self.roomyDiskBytes } ?? false) }

    /// Reached and nothing rules it out: on AC, not hot, memory and disk have room.
    public var healthy: Bool { reachable && blockers.isEmpty }
    /// Healthy and running no job.
    public var idle: Bool { healthy && busyWith == nil }

    /// Reasons not to send it a job now.
    public var blockers: [String] {
        guard reachable else { return [error ?? "not reachable"] }
        var out: [String] = []
        if onACPower == false { out.append("on battery") }
        if thermal == "warning" { out.append("too hot") }
        if let m = memoryFreePercent, m < 10 { out.append("memory is tight (\(m)% free)") }
        if let d = freeDiskBytes, d < 5 * 1_073_741_824 { out.append("disk nearly full (\(d / 1_073_741_824) GB free)") }
        return out
    }

    /// One line: "idle, Xcode 27.1, 41 GB free, 63% memory free, on AC".
    public var summary: String {
        guard reachable else { return "not reachable" + (error.map { ": \($0)" } ?? "") }
        var parts: [String] = [busyWith.map { "running \"\($0)\"" } ?? "idle"]
        if os == nil || os == "mac" {
            parts.append(xcodeVersion.map { "Xcode \($0)" + (xcodeBuild.map { " (\($0))" } ?? "") } ?? "no Xcode")
        } else {
            parts.append((os == "windows" ? "Windows" : "Linux") + (osVersion.map { " \($0)" } ?? ""))
            let names = (tools ?? [:]).keys.filter { $0 != "shell" }.sorted()
            parts.append(names.isEmpty ? "no build tools found" : names.joined(separator: ", "))
        }
        if let d = freeDiskBytes { parts.append("\(d / 1_073_741_824) GB free") }
        if let m = memoryFreePercent { parts.append("\(m)% memory free") }
        if let ac = onACPower { parts.append(ac ? "on AC" : "on battery" + (batteryPercent.map { " (\($0)%)" } ?? "")) }
        if let t = thermal, t != "nominal" { parts.append(t == "throttled" ? "CPU throttled" : "thermal warning") }
        return parts.joined(separator: ", ")
    }
}
