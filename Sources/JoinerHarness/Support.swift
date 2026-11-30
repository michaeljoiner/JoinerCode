import Foundation
import JoinerProcess
import Darwin

/// Where JoinerCode keeps harness data. Injectable so tests use a temp dir.
public struct HarnessPaths: Sendable {
    public var supportRoot: URL
    public var harnessesDir: URL { supportRoot.appending(path: "harnesses") }
    public var sessionsDir: URL { supportRoot.appending(path: "sessions") }
    public var accountsDir: URL { supportRoot.appending(path: "accounts") }
    /// Pasted and attached pictures (`AttachmentFolder` in the app); harnesses get read access to it.
    public var attachmentsDir: URL { supportRoot.appending(path: "attachments") }
    /// Per-harness update choices (auto-update on or off).
    public var updateSettingsURL: URL { supportRoot.appending(path: "harness-updates.json") }
    /// Global model, effort and compaction defaults per harness (`HarnessLaunchDefaults`).
    public var launchDefaultsURL: URL { supportRoot.appending(path: "launch-defaults.json") }
    /// Claude Code themes and the image pane setting (`ClaudeLook`), written by the Mac app.
    public var claudeLookURL: URL { supportRoot.appending(path: "claude-look.json") }
    /// Release notes cache, so Settings opens without a network round trip.
    public var releaseNotesCacheURL: URL { supportRoot.appending(path: "harness-release-notes.json") }

    /// Which capabilities the owner turned off per harness (`CapabilitySettings`), written by the Mac app.
    public var capabilitiesURL: URL { supportRoot.appending(path: "agent-capabilities.json") }
    /// Where the default Claude account keeps `.claude.json` (the user's home). Claude Code keeps the
    /// computer-use switch and the Chrome onboarding record there, not in settings. Any support root other
    /// than the real one (tests, a daemon started with `--socket`) gets a private folder instead, so it
    /// never writes the person's own file.
    public var claudeHomeDir: URL

    public init(supportRoot: URL, claudeHomeDir: URL? = nil) {
        self.supportRoot = supportRoot
        let real = Self.defaultSupportRoot
        self.claudeHomeDir = claudeHomeDir
            ?? (supportRoot.standardizedFileURL.path == real.standardizedFileURL.path
                ? FileManager.default.homeDirectoryForCurrentUser : supportRoot.appending(path: "claude-home"))
    }

    static var defaultSupportRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/JoinerCode")
    }

    public static var `default`: HarnessPaths {
        HarnessPaths(supportRoot: defaultSupportRoot)
    }

    public func sessionDir(_ id: SessionIDValue) -> URL { sessionsDir.appending(path: id) }
    public func accountDir(account: String, harness: String) -> URL {
        accountsDir.appending(path: account).appending(path: harness)
    }
}

public typealias SessionIDValue = String

public enum HarnessError: Error, Sendable, Equatable, CustomStringConvertible {
    case unknownHarness(String)
    case notInstalled(String)
    case noUpdateMethod(String)
    case updateFailed(String)
    case io(String)
    case accountNotAllowed(String)

    public var description: String {
        switch self {
        case .unknownHarness(let id): "Unknown harness \(id)"
        case .notInstalled(let id): "\(id) is not installed"
        case .noUpdateMethod(let id): "No update command for \(id)"
        case .updateFailed(let log): "Update failed: \(log)"
        case .io(let m): m
        case .accountNotAllowed(let m): m
        }
    }
}

enum Paths {
    static func expandTilde(_ p: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        if p == "~" { return home.path }
        if p.hasPrefix("~/") { return home.appending(path: String(p.dropFirst(2))).path }
        return p
    }

    /// GUI apps start with a minimal PATH, so add the usual install locations.
    static func searchDirs(extra: [String] = []) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let envPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let common = ["\(home)/.local/bin", "\(home)/.opencode/bin", "\(home)/.bun/bin", "\(home)/.npm-global/bin",
                      "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>(), out: [String] = []
        for d in extra + envPath + common where !d.isEmpty && seen.insert(d).inserted { out.append(d) }
        return out
    }

    static func which(_ name: String, dirs: [String]) -> String? {
        if name.contains("/") {
            return FileManager.default.isExecutableFile(atPath: name) ? name : nil
        }
        for d in dirs {
            let p = d + "/" + name
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static func realpath(_ p: String) -> String { URL(fileURLWithPath: p).resolvingSymlinksInPath().path }
}

enum Template {
    /// Replaces `{name}` placeholders. Returns nil when a placeholder has no value.
    static func substitute(_ s: String, _ vars: [String: String]) -> String? {
        var out = "", i = s.startIndex
        while i < s.endIndex {
            if s[i] == "{", let close = s[i...].firstIndex(of: "}") {
                let name = String(s[s.index(after: i)..<close])
                if name.allSatisfy({ $0.isLetter || $0.isNumber }), !name.isEmpty {
                    guard let v = vars[name] else { return nil }
                    out += v; i = s.index(after: close); continue
                }
            }
            out.append(s[i]); i = s.index(after: i)
        }
        return out
    }

    static func expandArgs(_ args: [String], _ vars: [String: String]) -> [String] {
        var out: [String] = []
        for a in args {
            if let v = substitute(a, vars) {
                out.append(v)
            } else if let last = out.last, last.hasPrefix("-"), !a.hasPrefix("-") {
                out.removeLast()
            }
        }
        return out
    }
}

/// Runs a child process with a timeout and returns its stdout followed by its stderr. Built on
/// `ChildProcess`: the child gets its own process group, a timeout kills the whole group, and the
/// call returns even when a grandchild (brew, npm) still holds the output pipes.
enum ProcessRunner {
    struct Result: Sendable { var status: Int32; var output: String; var timedOut: Bool }

    private static func spec(_ exe: String, _ args: [String], env: [String: String], cwd: String?,
                             timeout: TimeInterval) -> ChildProcessSpec {
        var e = ProcessInfo.processInfo.environment
        e["PATH"] = Paths.searchDirs().joined(separator: ":")
        for (k, v) in env { e[k] = v }
        return ChildProcessSpec(executable: exe, arguments: args, environment: e, currentDirectory: cwd,
                                timeout: .milliseconds(Int64(max(timeout, 0) * 1000)))
    }

    private static func result(_ r: ChildProcessResult) -> Result {
        if let why = r.launchError, r.exitCode == -1 { return Result(status: -1, output: why, timedOut: false) }
        return Result(status: r.exitCode, output: r.stdoutText + r.stderrText, timedOut: r.timedOut)
    }

    /// Blocks the calling thread. Never call from the cooperative pool.
    static func runSync(_ exe: String, _ args: [String], env: [String: String] = [:], cwd: String? = nil,
                        timeout: TimeInterval) -> Result {
        result(ChildProcess.runBlocking(spec(exe, args, env: env, cwd: cwd, timeout: timeout)))
    }

    static func run(_ exe: String, _ args: [String], env: [String: String] = [:], cwd: String? = nil,
                    timeout: TimeInterval) async -> Result {
        result(await ChildProcess.run(spec(exe, args, env: env, cwd: cwd, timeout: timeout)))
    }
}

enum Versioning {
    /// Pulls a version string out of command output using the manifest regex.
    static func extract(_ output: String, regex: String?) -> String? {
        let patterns = [regex, #"(\d+(?:\.\d+)+(?:-[0-9A-Za-z.-]+)?)"#].compactMap { $0 }
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)) else { continue }
            let g = m.numberOfRanges > 1 ? 1 : 0
            if let r = Range(m.range(at: g), in: output) { return String(output[r]) }
        }
        return nil
    }
}

/// Semantic version with the comparison rules the updater needs ("v" prefix, prerelease tags).
public struct SemanticVersion: Comparable, Sendable, CustomStringConvertible {
    public let core: [Int]
    public let prerelease: [String]
    public let text: String

    public init?(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
        var pre: [String] = []
        if let dash = s.firstIndex(of: "-") {
            pre = s[s.index(after: dash)...].split(whereSeparator: { $0 == "." || $0 == "-" }).map(String.init)
            s = String(s[..<dash])
        }
        let nums = s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !nums.isEmpty, nums.allSatisfy({ $0 != nil }) else { return nil }
        self.core = nums.compactMap { $0 }; self.prerelease = pre; self.text = raw
    }

    public var description: String { text }

    public static func < (a: SemanticVersion, b: SemanticVersion) -> Bool {
        let n = max(a.core.count, b.core.count)
        for i in 0..<n {
            let x = i < a.core.count ? a.core[i] : 0, y = i < b.core.count ? b.core[i] : 0
            if x != y { return x < y }
        }
        if a.prerelease.isEmpty != b.prerelease.isEmpty { return !a.prerelease.isEmpty }
        for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
            if let xi = Int(x), let yi = Int(y) { return xi < yi }
            if Int(x) != nil { return true }
            if Int(y) != nil { return false }
            return x < y
        }
        return a.prerelease.count < b.prerelease.count
    }

    public static func == (a: SemanticVersion, b: SemanticVersion) -> Bool {
        !(a < b) && !(b < a)
    }

    /// True when `latest` is strictly newer than `installed`. Unparseable input yields false.
    public static func isUpdateAvailable(installed: String?, latest: String?) -> Bool {
        guard let i = installed.flatMap(SemanticVersion.init), let l = latest.flatMap(SemanticVersion.init) else { return false }
        return i < l
    }
}
