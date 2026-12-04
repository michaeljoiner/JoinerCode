import Foundation
import Observation
import JoinerProtocol

// The Builds page's logic: build computers, remote jobs and their logs,
// adding a computer, and the notices a finished job raises. It takes its data and a command sender as
// inputs, so tests and snapshots drive it without a daemon. Views read plain values from here.

// MARK: Formatting

enum BuildsFormat {
    /// "45s", "2m 14s", "1h 4m".
    static func duration(_ seconds: TimeInterval) -> String {
        let n = max(0, Int(seconds.rounded()))
        if n < 60 { return "\(n)s" }
        if n < 3600 { return n % 60 == 0 ? "\(n / 60)m" : "\(n / 60)m \(n % 60)s" }
        return "\(n / 3600)h \(n % 3600 / 60)m"
    }

    /// "0:45", "2:14", "1:02:14": a running clock, as the session strip shows it.
    static func clock(_ seconds: TimeInterval) -> String {
        let n = max(0, Int(seconds))
        let h = n / 3600, m = n % 3600 / 60, s = n % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "41 GB", "8.5 GB", "640 MB".
    static func bytes(_ b: UInt64) -> String {
        let g = Double(b) / 1_073_741_824
        if g >= 10 { return "\(Int(g.rounded())) GB" }
        if g >= 1 { return String(format: "%.1f GB", g) }
        return "\(max(1, Int((Double(b) / 1_048_576).rounded()))) MB"
    }

    /// What a job is doing, in a word or two.
    static func phase(_ p: RemoteJob.Phase) -> String {
        switch p {
        case .queued: "Waiting"
        case .syncing: "Copying files"
        case .running: "Running"
        case .pulling: "Bringing back files"
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .timedOut: "Timed out"
        }
    }

    /// "Failed, exit 65", "Succeeded", "Timed out".
    static func result(_ j: RemoteJob) -> String {
        if j.phase == .failed, let c = j.exitCode { return "Failed, exit \(c)" }
        return phase(j.phase)
    }

    /// Seconds a job has run (or ran): from its start, else from when it was queued.
    static func seconds(_ j: RemoteJob, now: Date) -> TimeInterval {
        (j.endedAt ?? now).timeIntervalSince(j.startedAt ?? j.queuedAt)
    }

    /// "Building on mini", "Copying to mini": the session strip's words for a job in flight.
    static func stripText(_ j: RemoteJob) -> String {
        switch j.phase {
        case .queued: "Waiting for \(j.host)"
        case .syncing: "Copying to \(j.host)"
        case .pulling: "Bringing back from \(j.host)"
        default: "Building on \(j.host)"
        }
    }
}

// MARK: Operating systems

/// A build computer's OS as the page draws it.
enum HostOS: String, CaseIterable, Identifiable, Sendable {
    case mac, windows, linux
    var id: String { rawValue }

    /// Missing or unknown means a Mac (hosts saved before the field existed are Macs).
    init(_ wire: String?) {
        switch wire?.lowercased() {
        case HostInfo.windows: self = .windows
        case HostInfo.linux: self = .linux
        default: self = .mac
        }
    }

    var wire: String {
        switch self { case .mac: HostInfo.mac; case .windows: HostInfo.windows; case .linux: HostInfo.linux }
    }

    var title: String {
        switch self { case .mac: "Mac"; case .windows: "Windows"; case .linux: "Linux" }
    }

    var symbol: String {
        switch self { case .mac: "macbook.and.iphone"; case .windows: "pc"; case .linux: "server.rack" }
    }

    /// The glyph on a card: a plain computer for a Mac, a PC tower for Windows, a rack for Linux.
    var cardSymbol: String {
        switch self { case .mac: "desktopcomputer"; case .windows: "pc"; case .linux: "server.rack" }
    }
}

// MARK: Paste line

/// The one line to paste on a build computer so this Mac can sign in with its key, worded for that
/// computer's OS. Windows OpenSSH reads `C:\ProgramData\ssh\administrators_authorized_keys` for
/// accounts in the Administrators group (and ignores the one in the profile), and needs that file
/// readable only by Administrators and SYSTEM; other accounts use `%USERPROFILE%\.ssh\authorized_keys`.
/// The ACL uses the well-known SIDs so it works on Windows in any language.
enum BuildHostKeyLine {
    static func line(os: HostOS, publicKey: String, windowsAdmin: Bool = true) -> String {
        let key = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        switch os {
        case .mac, .linux:
            let quoted = "'" + key.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo \(quoted) >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
        case .windows:
            let quoted = "'" + key.replacingOccurrences(of: "'", with: "''") + "'"
            if windowsAdmin {
                let file = "\"$env:ProgramData\\ssh\\administrators_authorized_keys\""
                return "Add-Content -Force -Path \(file) -Value \(quoted); icacls.exe \(file) /inheritance:r /grant \"*S-1-5-32-544:F\" /grant \"*S-1-5-18:F\""
            }
            return "New-Item -Force -ItemType Directory -Path \"$env:USERPROFILE\\.ssh\" | Out-Null; Add-Content -Force -Path \"$env:USERPROFILE\\.ssh\\authorized_keys\" -Value \(quoted)"
        }
    }

    /// Where to run it, one sentence.
    static func instructions(os: HostOS, windowsAdmin: Bool = true) -> String {
        switch os {
        case .mac:
            "On the Mac, turn on Remote Login (System Settings > General > Sharing), then run this in its Terminal. It adds this Mac's key to ~/.ssh/authorized_keys."
        case .linux:
            "On the Linux computer, make sure the SSH server is running, then run this in a terminal as the user builds will sign in as. It adds this Mac's key to ~/.ssh/authorized_keys."
        case .windows:
            windowsAdmin
                ? "On the PC, open PowerShell as administrator and run this. Accounts in the Administrators group sign in with C:\\ProgramData\\ssh\\administrators_authorized_keys, and the line limits that file to Administrators and SYSTEM, as Windows requires."
                : "On the PC, open PowerShell as the user builds will sign in as and run this. It adds this Mac's key to %USERPROFILE%\\.ssh\\authorized_keys."
        }
    }

    /// Windows needs its SSH server turned on first; nil for the others.
    static var windowsServerLine: String {
        "Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0; Start-Service sshd; Set-Service -Name sshd -StartupType Automatic"
    }
}

// MARK: Host cards

/// One bar on a host card: CPU, memory or disk.
struct BuildMeter: Equatable {
    var label: String
    /// 0 to 1; nil draws the value without a bar (disk reports only what is free).
    var fraction: Double?
    var value: String
    var warn: Bool
}

/// One build computer as its card shows it.
struct BuildHostCard: Equatable, Identifiable {
    enum Status: Equatable {
        case ready, busy, unchecked, off
        case blocked([String])
        case unreachable(String)
    }

    var id: String { host.name }
    var host: BuildHost
    var os: HostOS
    var status: Status
    var osVersion: String?
    var meters: [BuildMeter]
    var power: String?
    var tools: [String]
    var activeJob: RemoteJob?
    var mirrorBytes: UInt64?
    var warnings: [String]
    var checkedAt: Date?

    var statusText: String {
        switch status {
        case .ready: "Ready"
        case .busy: "Building"
        case .unchecked: "Not checked"
        case .off: "Off"
        case .blocked: "Not used now"
        case .unreachable: "Can't reach"
        }
    }

    var reachable: Bool {
        switch status { case .unreachable, .unchecked: false; default: true }
    }
}

enum BuildsData {
    /// Tool keys in the order chips show them; unknown keys follow, sorted.
    static let toolOrder = ["xcode", "swift", "cargo", "dotnet", "msvc", "gradle", "node", "docker", "go"]

    static func toolName(_ key: String) -> String {
        switch key.lowercased() {
        case "xcode": "Xcode"
        case "swift": "Swift"
        case "cargo": "Rust"
        case "dotnet": ".NET"
        case "msvc": "MSVC"
        case "gradle": "Gradle"
        case "node": "Node"
        case "docker": "Docker"
        case "go": "Go"
        default: key
        }
    }

    /// "Xcode 27.1", "Rust 1.92": the version's first word, kept short.
    static func toolChips(_ health: BuildHostHealth?) -> [String] {
        guard let health else { return [] }
        var tools = health.tools ?? [:]
        if tools["xcode"] == nil, let x = health.xcodeVersion { tools["xcode"] = x }
        let keys = tools.keys.sorted { a, b in
            let ia = toolOrder.firstIndex(of: a.lowercased()) ?? Int.max, ib = toolOrder.firstIndex(of: b.lowercased()) ?? Int.max
            return ia != ib ? ia < ib : a < b
        }
        return keys.map { k in
            let v = (tools[k] ?? "").split(separator: " ").first.map(shortVersion) ?? ""
            return v.isEmpty ? toolName(k) : "\(toolName(k)) \(v)"
        }
    }

    /// "17.14.37906.27" to "17.14.37906": at most three dotted parts and 12 characters, never ending in a dot.
    static func shortVersion(_ word: Substring) -> String {
        var v = word.split(separator: ".", omittingEmptySubsequences: false).prefix(3).joined(separator: ".")
        if v.count > 12 { v = String(v.prefix(12)) }
        while v.hasSuffix(".") { v.removeLast() }
        return v
    }

    static func meters(_ h: BuildHostHealth) -> [BuildMeter] {
        var out: [BuildMeter] = []
        if let c = h.cpuLoadPercent {
            out.append(BuildMeter(label: "CPU", fraction: Double(min(100, max(0, c))) / 100,
                                  value: "\(c)%" + (h.cpuCount.map { " of \($0)" } ?? ""), warn: c >= 90))
        }
        if let free = h.memoryFreePercent {
            let used = min(100, max(0, 100 - free))
            let value = h.memoryTotalBytes.map { t in
                "\(BuildsFormat.bytes(t * UInt64(used) / 100).replacingOccurrences(of: " GB", with: "")) of \(BuildsFormat.bytes(t))"
            } ?? "\(used)%"
            out.append(BuildMeter(label: "Memory", fraction: Double(used) / 100, value: value, warn: free < 10))
        }
        if let d = h.freeDiskBytes {
            out.append(BuildMeter(label: "Disk", fraction: nil, value: "\(BuildsFormat.bytes(d)) free", warn: d < 5 * 1_073_741_824))
        }
        return out
    }

    static func power(_ h: BuildHostHealth) -> String? {
        var parts: [String] = []
        if let ac = h.onACPower {
            parts.append(ac ? "On power" : "On battery" + (h.batteryPercent.map { " \($0)%" } ?? ""))
        }
        if let t = h.thermal, t != "nominal" { parts.append(t == "throttled" ? "CPU slowed by heat" : "Running hot") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Cards in a stable order: by name, with turned-off computers last. A card never jumps when a job
    /// starts or a check comes back.
    static func cards(hosts: [BuildHostState], jobs: [RemoteJob]) -> [BuildHostCard] {
        let byID = Dictionary(jobs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let sorted = hosts.sorted { a, b in
            a.host.enabled != b.host.enabled ? a.host.enabled
                : a.host.name.localizedCaseInsensitiveCompare(b.host.name) == .orderedAscending
        }
        return sorted.map { s in
            let h = s.health
            // The job holding the computer: the one it names, else a live job sent there.
            let job = s.activeJobID.flatMap { byID[$0] }
                ?? jobs.first { $0.host.caseInsensitiveCompare(s.host.name) == .orderedSame && !$0.phase.isFinished && $0.phase != .queued }
            let status: BuildHostCard.Status
            if !s.host.enabled { status = .off }
            else if let h, !h.reachable { status = .unreachable(h.error ?? "No answer") }
            else if job != nil || h?.busyWith != nil { status = .busy }
            else if let h { status = h.blockers.isEmpty ? .ready : .blocked(h.blockers) }
            else { status = .unchecked }
            return BuildHostCard(host: s.host, os: HostOS(h?.os ?? s.host.os), status: status,
                                 osVersion: h?.osVersion, meters: h.map(meters) ?? [], power: h.flatMap(power),
                                 tools: toolChips(h), activeJob: job, mirrorBytes: h?.mirrorBytes,
                                 warnings: h?.warnings ?? [], checkedAt: h?.checkedAt)
        }
    }
}

// MARK: Job rows

/// A remote job as a list row shows it.
struct RemoteJobRow: Equatable, Identifiable {
    var job: RemoteJob
    var project: String?
    var agent: String?
    var id: String { job.id }

    /// "bible · reader · mini".
    var place: String { [project, agent, job.host].compactMap { $0 }.joined(separator: " · ") }
}

struct RemoteJobLists: Equatable {
    /// Queued and in flight: working ones first, then waiting, newest first in each.
    var live: [RemoteJobRow] = []
    /// Finished, newest end first.
    var recent: [RemoteJobRow] = []

    var isEmpty: Bool { live.isEmpty && recent.isEmpty }

    /// `agent` names a session (its tab title now), nil when it is gone; the job's saved title is
    /// the fallback.
    static func build(jobs: [RemoteJob], project: (ProjectID) -> String?, agent: (SessionID) -> String?) -> RemoteJobLists {
        func row(_ j: RemoteJob) -> RemoteJobRow {
            RemoteJobRow(job: j, project: j.projectID.flatMap(project), agent: j.sessionID.flatMap(agent) ?? j.sessionTitle)
        }
        let live = jobs.filter { !$0.phase.isFinished }.sorted { a, b in
            (a.phase == .queued) != (b.phase == .queued) ? b.phase == .queued
                : a.queuedAt != b.queuedAt ? a.queuedAt > b.queuedAt : a.id > b.id
        }
        let recent = jobs.filter(\.phase.isFinished).sorted { a, b in
            let ea = a.endedAt ?? a.queuedAt, eb = b.endedAt ?? b.queuedAt
            return ea != eb ? ea > eb : a.id > b.id
        }
        return RemoteJobLists(live: live.map(row), recent: recent.map(row))
    }
}

// MARK: Routing

enum BuildRoutingChoices {
    static func title(_ m: BuildRouting.Mode) -> String {
        switch m {
        case .local: "This Mac only"
        case .offer: "Offer a build computer"
        case .prefer: "Prefer a build computer"
        case .always: "Always a build computer"
        }
    }

    static func detail(_ m: BuildRouting.Mode) -> String {
        switch m {
        case .local: "Builds always run here."
        case .offer: "Builds run here; when this Mac is busy, agents are offered a free build computer."
        case .prefer: "Agents use a free build computer when there is one, else build here. The default."
        case .always: "Agents always use a build computer and wait for one."
        }
    }

    /// "Offer a build computer", "Always mini".
    static func summary(_ r: BuildRouting?) -> String {
        let r = r ?? .default
        guard let host = r.host, r.mode != .local else { return title(r.mode) }
        switch r.mode {
        case .local: return title(.local)
        case .offer: return "Offer \(host)"
        case .prefer: return "Prefer \(host)"
        case .always: return "Always \(host)"
        }
    }

    /// What goes on the wire: the default as nil, and no host for "This Mac only".
    static func normalized(_ r: BuildRouting) -> BuildRouting? {
        let clean = r.mode == .local ? BuildRouting(mode: .local) : r
        return clean == .default ? nil : clean
    }

    /// The mode picked, keeping the host when the new mode can use one.
    static func with(mode: BuildRouting.Mode, from r: BuildRouting?) -> BuildRouting? {
        normalized(BuildRouting(mode: mode, host: mode == .local ? nil : r?.host))
    }

    static func with(host: String?, from r: BuildRouting?) -> BuildRouting? {
        let mode = (r ?? .default).mode
        return normalized(BuildRouting(mode: mode == .local ? .prefer : mode, host: host))
    }

    /// Hosts a project can be pinned to: the enabled ones, by name.
    static func hostChoices(_ hosts: [BuildHostState]) -> [String] {
        hosts.filter(\.host.enabled).map(\.host.name).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}

// MARK: Notices

/// A notification a remote job raises when it fails or a long one finishes.
struct RemoteJobNotice: Equatable {
    var jobID: String
    var sessionID: SessionID?
    var failed: Bool
    var title: String
    var subtitle: String
    var body: String
}

enum RemoteJobNotices {
    /// A job that runs at least this long says when it finishes.
    static let longSeconds: TimeInterval = 300

    /// Notices for jobs that finished between `previous` and `current`. Nil `previous` is the first
    /// look (jobs that ended before the app saw them say nothing). Cancelled jobs say nothing: someone
    /// chose that.
    static func notices(previous: [RemoteJob]?, current: [RemoteJob], project: (ProjectID) -> String?,
                        agent: (SessionID) -> String?) -> [RemoteJobNotice] {
        guard let previous else { return [] }
        let before = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [RemoteJobNotice] = []
        for j in current where j.phase.isFinished {
            if let old = before[j.id], old.phase.isFinished { continue }
            let place = [j.projectID.flatMap(project), j.sessionID.flatMap(agent) ?? j.sessionTitle].compactMap { $0 }
                .joined(separator: " · ")
            let took = j.endedAt.map { BuildsFormat.duration($0.timeIntervalSince(j.startedAt ?? j.queuedAt)) }
            switch j.phase {
            case .failed, .timedOut:
                let last = j.error ?? lastLine(j.tail)
                let head = j.phase == .timedOut ? "\(j.label) timed out" : "\(j.label) failed" + (j.exitCode.map { " (exit \($0))" } ?? "")
                out.append(RemoteJobNotice(jobID: j.id, sessionID: j.sessionID, failed: true,
                                           title: "Build failed on \(j.host)", subtitle: place,
                                           body: [head, last].compactMap { $0 }.joined(separator: ": ")))
            case .succeeded:
                guard let endedAt = j.endedAt, endedAt.timeIntervalSince(j.startedAt ?? j.queuedAt) >= longSeconds else { continue }
                out.append(RemoteJobNotice(jobID: j.id, sessionID: j.sessionID, failed: false,
                                           title: "Build finished on \(j.host)", subtitle: place,
                                           body: "\(j.label) succeeded" + (took.map { " after \($0)" } ?? "")))
            default: continue
            }
        }
        return out
    }

    static func lastLine(_ tail: String?) -> String? {
        tail?.split(whereSeparator: \.isNewline).last.map { String($0.trimmingCharacters(in: .whitespaces).prefix(160)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: Log text

/// Turns raw job output into display text: UTF-8 split across chunks waits for its other half, terminal
/// escapes (colors, cursor moves, titles) are dropped, and carriage returns become line breaks.
struct LogAssembler {
    private var pending = Data()
    private var held = ""

    mutating func reset() { pending = Data(); held = "" }

    /// Appends `data`, returns the text it completes.
    mutating func append(_ data: Data) -> String {
        pending.append(data)
        let cut = Self.validPrefixLength(pending)
        let text = String(decoding: pending.prefix(cut), as: UTF8.self)
        pending = Data(pending.dropFirst(cut))
        return clean(text)
    }

    /// Text that arrived whole (a `remoteJobLog` chunk).
    mutating func append(_ text: String) -> String { clean(text) }

    private mutating func clean(_ text: String) -> String {
        var s = held + text
        held = ""
        // An escape cut off at the end waits for the next chunk.
        if let esc = s.lastIndex(of: "\u{1B}"), s.distance(from: esc, to: s.endIndex) < 64, !Self.escapeComplete(s[esc...]) {
            held = String(s[esc...])
            s = String(s[..<esc])
        }
        return Self.strip(s)
    }

    /// Bytes from the start that form whole UTF-8 characters (an unfinished last character waits).
    static func validPrefixLength(_ d: Data) -> Int {
        let bytes = [UInt8](d.suffix(4))
        let n = d.count
        for back in 1...min(3, bytes.count) {
            let b = bytes[bytes.count - back]
            if b & 0xC0 == 0x80 { continue }               // continuation byte: keep looking back
            let need = b & 0xE0 == 0xC0 ? 2 : b & 0xF0 == 0xE0 ? 3 : b & 0xF8 == 0xF0 ? 4 : 1
            return need > back ? n - back : n
        }
        return n
    }

    static func escapeComplete(_ s: Substring) -> Bool {
        let chars = Array(s.unicodeScalars)
        guard chars.count >= 2 else { return false }
        switch chars[1] {
        case "[":
            return chars.dropFirst(2).contains { (0x40...0x7E).contains($0.value) }
        case "]":
            return chars.contains { $0 == "\u{07}" } || s.contains("\u{1B}\\")
        default:
            return true
        }
    }

    private static let escapes = try? NSRegularExpression(
        pattern: "\u{1B}\\[[0-?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|\u{1B}[@-Z\\\\-_]", options: [])

    static func strip(_ s: String) -> String {
        var out = s
        if out.contains("\u{1B}"), let re = escapes {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
        }
        if out.contains("\r") {
            out = out.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        return out
    }
}

enum LogSearch {
    static let maxMatches = 2000

    /// Case-insensitive matches of `query` in `text`, as UTF-16 ranges, at most `maxMatches`.
    static func matches(in text: String, query: String) -> [NSRange] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let ns = text as NSString
        var out: [NSRange] = []
        var from = 0
        while from < ns.length, out.count < maxMatches {
            let r = ns.range(of: q, options: [.caseInsensitive], range: NSRange(location: from, length: ns.length - from))
            guard r.location != NSNotFound else { break }
            out.append(r)
            from = r.location + max(1, r.length)
        }
        return out
    }

    /// How a line is tinted: errors red, warnings amber.
    enum Tone { case plain, error, warning, success }

    static func tone(_ line: Substring) -> Tone {
        let l = line.lowercased()
        if l.contains("error:") || l.contains("error ") && l.contains(" failed") || l.hasPrefix("fatal") || l.contains("** build failed **")
            || l.contains("** test failed **") || l.contains(": failed") { return .error }
        if l.contains("warning:") { return .warning }
        if l.contains("** build succeeded **") || l.contains("** test succeeded **") { return .success }
        return .plain
    }
}

/// An open job log: the text so far, where the next read starts, and whether new output streams in.
struct RemoteJobLog: Equatable {
    var jobID: String
    var text = ""
    /// Bumps on every change; the text view appends what is new.
    var revision = 0
    /// Bumps when the text is replaced rather than appended to (reload, trim).
    var generation = 0
    /// Where the next `remoteJobLog` read starts.
    var nextByte = 0
    var done = false
    var loading = true
    var watching = false
    var error: String?
    /// Old output was dropped to keep the log within `maxCharacters`.
    var trimmed = false

    static let maxCharacters = 1_500_000
    static let keepCharacters = 1_000_000

    mutating func append(_ s: String) {
        guard !s.isEmpty else { return }
        text += s
        if text.utf16.count > Self.maxCharacters {
            let drop = text.utf16.count - Self.keepCharacters
            let ns = text as NSString
            let nl = ns.range(of: "\n", range: NSRange(location: drop, length: ns.length - drop))
            text = ns.substring(from: nl.location == NSNotFound ? drop : nl.location + 1)
            trimmed = true
            generation &+= 1
        }
        revision &+= 1
    }
}

// MARK: The page model

@MainActor
@Observable
final class BuildsModel {
    enum Availability: Equatable {
        /// Nothing asked yet.
        case idle
        case loading
        case ready
        /// The daemon doesn't run build computers yet (it answers "not available yet", or is older).
        case notReady
        case failed(String)
    }

    /// Sends a command and returns its reply payload, or throws the daemon's error.
    typealias Request = @MainActor (Command, Duration) async throws -> String?

    @ObservationIgnored var request: Request
    /// Runs a finished job's command again on the same computer. Returns an error to show, or nil.
    @ObservationIgnored var runAgain: @MainActor (RemoteJob) async -> String?

    private(set) var availability: Availability = .idle
    private(set) var hosts: [BuildHostState] = []
    private(set) var jobs: [RemoteJob] = []
    /// Whether the daemon connection is up.
    private(set) var connected = true
    /// Hosts with a check, clean-up or removal in flight.
    private(set) var busyHosts: Set<String> = []
    /// The last thing that went wrong on the page, shown above the computers until dismissed.
    var problem: String?
    /// The open log, if any.
    private(set) var log: RemoteJobLog?
    var selectedJobID: String? { log?.jobID }
    /// Jobs the owner asked to cancel, until the daemon says they ended.
    private(set) var cancelling: Set<String> = []

    /// The jobs last seen by `noticesFor`, nil until the first look.
    @ObservationIgnored private var noticeBaseline: [RemoteJob]?
    @ObservationIgnored private var assembler = LogAssembler()
    /// Output that arrived while the first log read was in flight.
    @ObservationIgnored private var early = Data()
    /// The page is on screen: logs only stream while it is.
    @ObservationIgnored private var visible = false

    static let notReadyMarker = "not available yet"

    init(request: @escaping Request, runAgain: @escaping @MainActor (RemoteJob) async -> String? = { _ in nil }) {
        self.request = request
        self.runAgain = runAgain
    }

    // MARK: Data in

    /// The store's mirror changed (or the page appeared): the newest hosts and jobs.
    func update(hosts: [BuildHostState], jobs: [RemoteJob], connected: Bool) {
        if self.hosts != hosts { self.hosts = hosts }
        mergeJobs(jobs)
        if self.connected != connected { self.connected = connected }
        if !cancelling.isEmpty {
            let ended = Set(self.jobs.filter(\.phase.isFinished).map(\.id))
            if !cancelling.isDisjoint(with: ended) { cancelling.subtract(ended) }
        }
        followFinish()
    }

    private func mergeJobs(_ incoming: [RemoteJob]) {
        var byID = Dictionary(jobs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for j in incoming { byID[j.id] = j }
        let merged = Array(byID.values.sorted { $0.queuedAt != $1.queuedAt ? $0.queuedAt > $1.queuedAt : $0.id > $1.id }.prefix(200))
        if merged != jobs { jobs = merged }
    }

    func job(_ id: String) -> RemoteJob? { jobs.first { $0.id == id } }

    /// Turns a daemon error into the page's state.
    static func availability(for error: Error) -> Availability {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let l = text.lowercased()
        if l.contains(notReadyMarker) || l.contains("malformed command") || l.contains("unknown command") {
            return .notReady
        }
        return .failed(text)
    }

    // MARK: Loading

    /// The page appeared: ask for the hosts and jobs once (events keep them current after that).
    func appear() async {
        visible = true
        if let log, !log.done, !log.watching { await openLog(log.jobID) }
        guard availability == .idle || availability.isFailure else { return }
        await load(refresh: false)
    }

    func disappear() async {
        visible = false
        await stopWatching()
    }

    func load(refresh: Bool) async {
        if hosts.isEmpty || availability != .ready { availability = .loading }
        do {
            let json = try await request(.buildHosts(refresh: refresh ? true : nil), refresh ? .seconds(90) : .seconds(20))
            let list = try json.map { try JoinerWire.decoder.decode([BuildHostState].self, from: Data($0.utf8)) } ?? []
            hosts = list
            availability = .ready
        } catch {
            availability = Self.availability(for: error)
            return
        }
        if let json = try? await request(.remoteJobs(limit: 100), .seconds(20)),
           let list = try? JoinerWire.decoder.decode([RemoteJob].self, from: Data(json.utf8)) {
            mergeJobs(list)
        }
    }

    // MARK: Host actions

    func checkAll() async {
        busyHosts.formUnion(hosts.map(\.host.name))
        defer { busyHosts.subtract(hosts.map(\.host.name)) }
        await load(refresh: true)
    }

    private func perform(_ command: Command, host: String? = nil, timeout: Duration = .seconds(30)) async -> String?? {
        if let host { busyHosts.insert(host) }
        defer { if let host { busyHosts.remove(host) } }
        do {
            let r = try await request(command, timeout)
            return .some(r)
        } catch {
            let a = Self.availability(for: error)
            if a == .notReady { availability = .notReady }
            problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return nil
        }
    }

    func setEnabled(_ host: BuildHost, _ on: Bool) async {
        var h = host
        h.enabled = on
        if await perform(.upsertBuildHost(host: h), host: host.name) != nil {
            if let i = hosts.firstIndex(where: { $0.host.name == host.name }) { hosts[i].host = h }
        }
    }

    func remove(_ name: String) async {
        if await perform(.removeBuildHost(name: name), host: name) != nil {
            hosts.removeAll { $0.host.name == name }
        }
    }

    func cleanMirrors(_ name: String) async {
        if await perform(.cleanBuildHostMirrors(name: name), host: name, timeout: .seconds(300)) != nil,
           let i = hosts.firstIndex(where: { $0.host.name == name }) {
            hosts[i].health?.mirrorBytes = 0
        }
    }

    func cancel(_ jobID: String) async {
        cancelling.insert(jobID)
        if await perform(.cancelRemoteJob(jobID: jobID)) == nil { cancelling.remove(jobID) }
    }

    func rerun(_ job: RemoteJob) async {
        if let e = await runAgain(job) { problem = e }
    }

    /// A host was saved in the editor: show it at once.
    func saved(_ host: BuildHost) {
        if let i = hosts.firstIndex(where: { $0.host.name.caseInsensitiveCompare(host.name) == .orderedSame }) {
            hosts[i].host = host
        } else {
            hosts.append(BuildHostState(host: host))
        }
        if availability != .ready { availability = .ready }
    }

    // MARK: Log

    /// Opens a job's log: reads it from the start, and streams new output while the job runs.
    func openLog(_ jobID: String) async {
        if let log, log.jobID != jobID { await stopWatching() }
        assembler.reset()
        early = Data()
        var fresh = RemoteJobLog(jobID: jobID)
        fresh.generation = (log?.generation ?? 0) &+ 1
        log = fresh
        let live = job(jobID).map { !$0.phase.isFinished } ?? false
        // Watch first, so nothing produced during the read is lost; what arrives meanwhile waits in `early`.
        if live && visible {
            if (try? await request(.watchRemoteJob(jobID: jobID, on: true), .seconds(15))) != nil {
                guard log?.jobID == jobID else { return }
                log?.watching = true
            }
        }
        await read(jobID, from: nil)
        guard log?.jobID == jobID else { return }
        if !early.isEmpty, var l = log {
            let extra = assembler.append(early)
            early = Data()
            l.append(Self.dropOverlap(extra, after: l.text))
            l.nextByte += extra.utf8.count
            log = l
        }
        if log?.done == true { await stopWatching() }
    }

    /// Reads the log from `from` (nil: the start) and appends it.
    private func read(_ jobID: String, from: Int?) async {
        do {
            let json = try await request(.remoteJobLog(jobID: jobID, fromByte: from), .seconds(30))
            guard log?.jobID == jobID else { return }
            let chunk = try json.map { try JoinerWire.decoder.decode(RemoteJobLogChunk.self, from: Data($0.utf8)) }
                ?? RemoteJobLogChunk(text: "", nextByte: from ?? 0, done: true)
            guard var l = log else { return }
            l.append(assembler.append(chunk.text))
            l.nextByte = chunk.nextByte
            l.done = chunk.done
            l.loading = false
            l.error = nil
            log = l
        } catch {
            guard log?.jobID == jobID else { return }
            log?.loading = false
            log?.error = Self.availability(for: error) == .notReady
                ? "Logs are not available yet: this Mac's JoinerCode service doesn't keep remote job logs."
                : "Couldn't read the log: " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            // Show at least the last lines the job reported.
            if let tail = job(jobID)?.tail, log?.text.isEmpty == true {
                log?.append(assembler.append(tail))
            }
        }
    }

    /// Output for a job this connection watches.
    func receiveOutput(jobID: String, data: Data) {
        guard var l = log, l.jobID == jobID, l.watching else { return }
        if l.loading { early.append(data); return }
        l.append(assembler.append(data))
        l.nextByte += data.count
        log = l
    }

    func closeLog() async {
        await stopWatching()
        log = nil
        assembler.reset()
        early = Data()
    }

    private func stopWatching() async {
        guard let l = log, l.watching else { return }
        log?.watching = false
        _ = try? await request(.watchRemoteJob(jobID: l.jobID, on: false), .seconds(15))
    }

    /// The open job ended: read what streaming may have missed, mark the log done, stop watching.
    private func followFinish() {
        guard let l = log, !l.done, !l.loading, let j = job(l.jobID), j.phase.isFinished else { return }
        log?.loading = true
        Task {
            await read(l.jobID, from: l.nextByte)
            if log?.jobID == l.jobID { log?.done = true }
            await stopWatching()
        }
    }

    /// `extra` without the part that `text` already ends with (output streamed while the first read ran
    /// can repeat its last lines; the stream carries no byte offset to tell exactly).
    nonisolated static func dropOverlap(_ extra: String, after text: String) -> String {
        let a = Array(text.utf8.suffix(8192)), b = Array(extra.utf8)
        var best = 0
        let maxLen = min(a.count, b.count)
        if maxLen > 0 {
            for len in stride(from: maxLen, through: 1, by: -1) where a[(a.count - len)...].elementsEqual(b[..<len]) {
                best = len
                break
            }
        }
        return String(decoding: b[best...], as: UTF8.self)
    }

    // MARK: Notices

    /// Notices for jobs that finished since the last call. The first call only takes a baseline.
    func noticesFor(_ current: [RemoteJob], project: (ProjectID) -> String?, agent: (SessionID) -> String?) -> [RemoteJobNotice] {
        defer { noticeBaseline = current }
        // An empty list is a first look too: the snapshot fills it with jobs that ended long ago.
        let previous = noticeBaseline.flatMap { $0.isEmpty ? nil : $0 }
        return RemoteJobNotices.notices(previous: previous, current: current, project: project, agent: agent)
    }

    // MARK: Test and snapshot seams

    func setForPreview(availability: Availability, hosts: [BuildHostState], jobs: [RemoteJob], log: RemoteJobLog? = nil) {
        self.availability = availability
        self.hosts = hosts
        self.jobs = []
        mergeJobs(jobs)
        self.log = log
    }
}

extension BuildsModel.Availability {
    var isFailure: Bool { if case .failed = self { true } else { false } }
}

// MARK: Add or edit a computer

/// The add-a-computer sheet's state: the fields, the key and its paste line, saving and the test steps.
@MainActor
@Observable
final class BuildHostEditor {
    enum Mode: Equatable {
        case add
        case edit(BuildHost)
    }

    enum KeyState: Equatable {
        case idle, loading
        case ready(BuildHostKey)
        case failed(String)
    }

    /// The steps a test shows before the daemon reports them.
    static let expectedSteps: [BuildHostCheckStep] = [
        BuildHostCheckStep(id: "reach", title: "Reach the computer", ok: false),
        BuildHostCheckStep(id: "signIn", title: "Sign in", ok: false),
        BuildHostCheckStep(id: "shell", title: "Open a shell", ok: false),
        BuildHostCheckStep(id: "tools", title: "Find build tools", ok: false),
        BuildHostCheckStep(id: "disk", title: "Check disk space", ok: false),
    ]

    let mode: Mode
    let existingNames: Set<String>
    @ObservationIgnored let request: BuildsModel.Request

    var name = ""
    var hostname = ""
    var user = ""
    var port = ""
    var remoteRoot = ""
    var keyPath = ""
    var os: HostOS = .mac
    var windowsAdmin = true

    private(set) var key: KeyState = .idle
    private(set) var saving = false
    private(set) var saveError: String?
    /// The host as last saved from this sheet.
    private(set) var savedHost: BuildHost?
    private(set) var testing = false
    /// The steps of the last test, nil before one ran.
    private(set) var steps: [BuildHostCheckStep]?
    private(set) var testError: String?

    init(mode: Mode, existingNames: Set<String>, request: @escaping BuildsModel.Request) {
        self.mode = mode
        self.existingNames = existingNames
        self.request = request
        if case .edit(let h) = mode {
            name = h.name; hostname = h.hostname; user = h.user ?? ""; port = h.port.map(String.init) ?? ""
            remoteRoot = h.remoteRoot ?? ""; keyPath = h.keyPath ?? ""; os = HostOS(h.os)
            savedHost = h
        }
    }

    var isEditing: Bool { if case .edit = mode { true } else { false } }

    private func trimmed(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The host the fields describe. Editing keeps what the daemon found (OS, shell) and the on switch.
    var draft: BuildHost {
        var h = BuildHost(name: trimmed(name) ?? "", hostname: trimmed(hostname) ?? "", user: trimmed(user),
                          keyPath: trimmed(keyPath), port: trimmed(port).flatMap { Int($0) },
                          remoteRoot: trimmed(remoteRoot))
        if case .edit(let original) = mode {
            h.enabled = original.enabled; h.os = original.os; h.shell = original.shell
        }
        return h
    }

    /// Why the fields can't be saved, or nil. Empty required fields say nothing until typed.
    var problem: String? {
        guard trimmed(name) != nil, trimmed(hostname) != nil else { return nil }
        if let p = trimmed(port), Int(p) == nil { return "The port must be a number." }
        if !isEditing, existingNames.contains(draft.name.lowercased()) { return "A build computer named \(draft.name) is already in the list." }
        return draft.validationProblem
    }

    var canSave: Bool { trimmed(name) != nil && trimmed(hostname) != nil && problem == nil && !saving }

    /// Changed since the last save (or never saved).
    var dirty: Bool { savedHost != draft }

    var pasteLine: String? {
        guard case .ready(let k) = key else { return nil }
        return BuildHostKeyLine.line(os: os, publicKey: k.publicKey, windowsAdmin: windowsAdmin)
    }

    /// Fills the host name (and the name, when empty) from a computer found on the network.
    func use(found computerName: String) {
        hostname = SSHServiceBrowser.localHostName(for: computerName)
        if trimmed(name) == nil { name = SSHServiceBrowser.shortName(for: computerName) }
    }

    /// Makes the key, or reads the one already made.
    func loadKey() async {
        guard key == .idle || { if case .failed = key { true } else { false } }() else { return }
        key = .loading
        do {
            let json = try await request(.generateBuildHostKey, .seconds(30))
            guard let json else { key = .failed("The daemon sent no key."); return }
            let k = try JoinerWire.decoder.decode(BuildHostKey.self, from: Data(json.utf8))
            key = .ready(k)
            if trimmed(keyPath) == nil, k.keyPath != BuildHost.defaultKeyPath, !isEditing { keyPath = k.keyPath }
        } catch {
            key = .failed(BuildsModel.availability(for: error) == .notReady
                          ? "This Mac's JoinerCode service can't make build keys yet."
                          : (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Saves the host. Returns it when the daemon took it.
    @discardableResult
    func save() async -> BuildHost? {
        guard canSave else { return nil }
        saving = true
        saveError = nil
        defer { saving = false }
        let h = draft
        do {
            _ = try await request(.upsertBuildHost(host: h), .seconds(30))
            savedHost = h
            return h
        } catch {
            saveError = BuildsModel.availability(for: error) == .notReady
                ? "Build computers can't be saved yet: this Mac's JoinerCode service doesn't run them."
                : (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return nil
        }
    }

    /// Saves when needed, then runs the checks and shows each step as the daemon reports it.
    func test() async {
        if dirty { guard await save() != nil else { return } }
        guard let h = savedHost else { return }
        testing = true
        testError = nil
        steps = nil
        defer { testing = false }
        do {
            let json = try await request(.testBuildHost(name: h.name), .seconds(120))
            steps = try json.map { try JoinerWire.decoder.decode([BuildHostCheckStep].self, from: Data($0.utf8)) } ?? []
        } catch {
            testError = BuildsModel.availability(for: error) == .notReady
                ? "Tests can't run yet: this Mac's JoinerCode service doesn't run build computers."
                : (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// The steps to draw: the last result, else the expected ones (pending while a test runs).
    var shownSteps: [BuildHostCheckStep] { steps ?? Self.expectedSteps }
    var testPassed: Bool? { steps.map { !$0.isEmpty && $0.allSatisfy(\.ok) } }

    // MARK: Snapshot seam

    func setForPreview(key: KeyState, steps: [BuildHostCheckStep]? = nil) {
        self.key = key
        self.steps = steps
    }
}
