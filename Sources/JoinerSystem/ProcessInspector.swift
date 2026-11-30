import Darwin
import Foundation
import Synchronization
import JoinerProcess
import JoinerProtocol

/// A heavy process found by scanning the process table.
public struct HeavyProcess: Sendable, Hashable {
    public var pid: Int32
    public var name: String
    public var kind: HeavyJobKind
    public var path: String?
    public var residentBytes: UInt64
    public init(pid: Int32, name: String, kind: HeavyJobKind, path: String? = nil, residentBytes: UInt64 = 0) {
        self.pid = pid; self.name = name; self.kind = kind; self.path = path; self.residentBytes = residentBytes
    }
}

/// What the admission controller needs to know about the outside world. Injected in tests.
public protocol ProcessInspecting: Sendable {
    func runningHeavyProcesses() -> [HeavyProcess]
    /// Simulators and emulators currently booted, whoever booted them.
    func bootedDevices() async -> [DeviceLease]
    func isAlive(pid: Int32) -> Bool
    /// Heavy work started outside JoinerCode: heavy processes that are not inside the process trees of
    /// `roots` (the agents the daemon owns), collapsed to the top-level process of each job (an
    /// `xcodebuild` and its `swift-frontend` children count once). Devices are not included.
    func externalHeavyProcesses(excludingTreesOf roots: Set<Int32>) -> [HeavyProcess]
    /// One shared scan: outside jobs that are busy, heavy jobs per managed tree, and each root's session.
    func scan(managedRoots roots: Set<Int32>) async -> ProcessScan
    /// Any process (heavy or not) in the trees of `roots` that started after `date`, leaving out the
    /// agent's own helpers (`sessionHelperNames` and everything under them): the top process of each
    /// such job. Nil when the trees can't be read.
    func sessionJobs(roots: Set<Int32>, startedAfter date: Date) -> [HeavyProcess]?
    /// Physical footprint of `pid` and everything under it, nil when it is gone or can't be read.
    func footprint(ofTree pid: Int32) -> UInt64?
    /// User plus system CPU time of `pid` and everything under it, in nanoseconds; nil when it is gone
    /// or can't be read. How the build queue tells a job that works from one that hangs.
    func cpuNanos(ofTree pid: Int32) -> UInt64?
    /// Long-lived build daemons that do a job's work outside its process tree (Gradle and Kotlin
    /// daemons), with whether an IDE started them (those are never stopped by the queue).
    func buildDaemons() -> [BuildDaemon]
}

/// A Gradle or Kotlin daemon process.
public struct BuildDaemon: Sendable, Hashable {
    public var pid: Int32
    public var name: String
    /// Started by Android Studio or IntelliJ: its work isn't the queue's to stop.
    public var ideOwned: Bool
    public init(pid: Int32, name: String, ideOwned: Bool) { self.pid = pid; self.name = name; self.ideOwned = ideOwned }
}

/// Long-lived or per-call helpers inside an agent's tree that are never its own job: the `joiner` CLI
/// (MCP shim, hook and status line commands) and Xcode's MCP bridge.
public let sessionHelperNames: Set<String> = ["joiner", "mcpbridge", "mcp-server"]

/// One look at the process table, shared by everything one admission evaluation needs.
public struct ProcessScan: Sendable {
    /// Heavy work outside the agents' trees that used CPU between two looks, one entry per job.
    public var external: [HeavyProcess]
    /// Heavy processes inside each managed agent tree (keyed by the agent's root pid), one entry per job.
    public var managed: [Int32: [HeavyProcess]]
    /// The session each live root belongs to (its `JOINER_SESSION_ID`), when it could be read.
    public var rootSessions: [Int32: SessionID]
    /// Managed roots that are still alive.
    public var liveRoots: Set<Int32>

    public init(external: [HeavyProcess] = [], managed: [Int32: [HeavyProcess]] = [:],
                rootSessions: [Int32: SessionID] = [:], liveRoots: Set<Int32> = []) {
        self.external = external; self.managed = managed; self.rootSessions = rootSessions; self.liveRoots = liveRoots
    }

    /// Top-level heavy processes per session (only roots whose session is known).
    public var bySession: [SessionID: [HeavyProcess]] {
        var out: [SessionID: [HeavyProcess]] = [:]
        for (root, procs) in managed { if let s = rootSessions[root] { out[s, default: []] += procs } }
        return out
    }

    /// Heavy processes in managed trees whose session is unknown.
    public var unattributed: [HeavyProcess] {
        managed.filter { rootSessions[$0.key] == nil }.flatMap(\.value)
    }
}

public extension ProcessInspecting {
    func externalHeavyProcesses(excludingTreesOf roots: Set<Int32>) -> [HeavyProcess] { [] }

    /// Unknown by default: callers keep what they would otherwise free.
    func sessionJobs(roots: Set<Int32>, startedAfter date: Date) -> [HeavyProcess]? { nil }

    /// Unknown by default: a job that can't be measured keeps its whole reservation.
    func footprint(ofTree pid: Int32) -> UInt64? { nil }

    /// Unknown by default: the queue then never calls a job stuck.
    func cpuNanos(ofTree pid: Int32) -> UInt64? { nil }

    func buildDaemons() -> [BuildDaemon] { [] }

    /// Default for inspectors that know nothing about trees: outside jobs only.
    func scan(managedRoots roots: Set<Int32>) async -> ProcessScan {
        ProcessScan(external: externalHeavyProcesses(excludingTreesOf: roots), liveRoots: Set(roots.filter { isAlive(pid: $0) }))
    }
}

public struct ProcessInspector: ProcessInspecting {
    public init() {}

    // MARK: Memory

    /// Physical footprint (what Activity Monitor calls "Memory") for one process, nil if it is gone.
    public func residentBytes(pid: Int32) -> UInt64? {
        var info = rusage_info_current()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
            }
        }
        return rc == 0 ? info.ri_phys_footprint : nil
    }

    /// Footprint of a process plus all its descendants.
    public func residentBytes(ofTree pid: Int32) -> UInt64 {
        var total: UInt64 = 0
        var stack = [pid]
        var seen: Set<Int32> = []
        while let p = stack.popLast() {
            guard seen.insert(p).inserted else { continue }
            total += residentBytes(pid: p) ?? 0
            stack.append(contentsOf: children(of: p))
        }
        return total
    }

    public func footprint(ofTree pid: Int32) -> UInt64? {
        guard residentBytes(pid: pid) != nil else { return nil }
        return residentBytes(ofTree: pid)
    }

    public func cpuNanos(ofTree pid: Int32) -> UInt64? {
        guard let own = Self.cpuNanos(pid) else { return nil }
        var total = own
        var stack = children(of: pid)
        var seen: Set<Int32> = [pid]
        while let p = stack.popLast() {
            guard seen.insert(p).inserted else { continue }
            total &+= Self.cpuNanos(p) ?? 0
            stack.append(contentsOf: children(of: p))
        }
        return total
    }

    public func buildDaemons() -> [BuildDaemon] {
        allPIDs().compactMap { pid in
            guard name(of: pid) == "java" else { return nil }
            let args = Self.processArguments(pid: pid)
            let joined = args.joined(separator: " ")
            let kind: String
            if joined.contains("org.gradle.launcher.daemon") || joined.contains("GradleDaemon") { kind = "Gradle daemon" }
            else if joined.contains("KotlinCompileDaemon") { kind = "Kotlin daemon" }
            else { return nil }
            let ide = ["Android Studio", "IntelliJ", "idea.", "-Didea"].contains { joined.contains($0) }
            return BuildDaemon(pid: pid, name: kind, ideOwned: ide)
        }
    }

    public func children(of pid: Int32) -> [Int32] {
        // A pid count on current releases (bytes on some older ones): size for the larger reading.
        let n = proc_listchildpids(pid, nil, 0)
        guard n > 0 else { return [] }
        var buffer = [Int32](repeating: 0, count: Int(n) + 16)
        let got = proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<Int32>.size))
        guard got > 0 else { return [] }
        // The return value is bytes on some releases and a pid count on others; unfilled slots are 0.
        return buffer.filter { $0 > 0 }
    }

    public func isAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    // MARK: Scanning

    public func allPIDs() -> [Int32] {
        // With no buffer this returns the number of processes (not bytes); room for that many plus
        // some that start in between. Sizing it as bytes saw only about a third of the processes, so
        // booted simulators and outside builds were often missed.
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var buffer = [Int32](repeating: 0, count: Int(count) + 128)
        let got = proc_listallpids(&buffer, Int32(buffer.count * MemoryLayout<Int32>.size))
        guard got > 0 else { return [] }
        return buffer.filter { $0 > 0 }
    }

    private static func string(_ buf: [CChar]) -> String {
        String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public func name(of pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return Self.string(buf)
    }

    public func path(of pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return Self.string(buf)
    }

    public func runningHeavyProcesses() -> [HeavyProcess] {
        var found: [HeavyProcess] = []
        let me = getpid()
        for pid in allPIDs() where pid != me {
            guard let name = name(of: pid) else { continue }
            var kind = Self.kind(forProcessName: name)
            if kind == nil, Self.ambiguousNames.contains(name) {
                kind = Self.cachedAmbiguousKind(name: name, pid: pid, start: bsdInfo(pid)?.start ?? 0)
            }
            guard let kind else { continue }
            found.append(HeavyProcess(pid: pid, name: name, kind: kind, path: path(of: pid), residentBytes: residentBytes(pid: pid) ?? 0))
        }
        return found
    }

    public func parent(of pid: Int32) -> Int32? { bsdInfo(pid)?.ppid }

    /// Parent pid and start time (microseconds since the epoch), which together name a process for caching.
    func bsdInfo(_ pid: Int32) -> (ppid: Int32, start: UInt64)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (Int32(bitPattern: info.pbi_ppid), info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec)
    }

    // MARK: Shared scan

    public func scan(managedRoots roots: Set<Int32>) async -> ProcessScan {
        let me = getpid()
        let pids = allPIDs()
        var parent: [Int32: Int32] = [:], start: [Int32: UInt64] = [:]
        parent.reserveCapacity(pids.count); start.reserveCapacity(pids.count)
        for pid in pids { if let i = bsdInfo(pid) { parent[pid] = i.ppid; start[pid] = i.start } }

        // The managed root above each pid (nil: outside every agent tree), memoised along each walk.
        var memo: [Int32: Int32?] = [:]
        func managedRoot(_ pid: Int32) -> Int32? {
            var chain: [Int32] = [], cur = pid, hops = 0
            var result: Int32?
            while cur > 1, hops < 64 {
                if roots.contains(cur) { result = cur; break }
                if let m = memo[cur] { result = m; break }
                chain.append(cur)
                cur = parent[cur] ?? 0; hops += 1
            }
            for c in chain { memo[c] = .some(result) }
            return result
        }

        var heavy: [(proc: HeavyProcess, root: Int32?)] = []
        for pid in pids where pid != me && !roots.contains(pid) {
            guard let name = name(of: pid) else { continue }
            let root = managedRoot(pid)
            var kind = Self.kind(forProcessName: name)
            if kind == nil, Self.ambiguousNames.contains(name) {
                // Agents run dozens of node and python processes (MCP servers, tools): their argv is
                // never read. Outside ones are read once per process (cached by pid and start time).
                if root != nil, name != "java" { continue }
                kind = Self.cachedAmbiguousKind(name: name, pid: pid, start: start[pid] ?? 0)
            }
            guard let kind, kind != .other else { continue }
            heavy.append((HeavyProcess(pid: pid, name: name, kind: kind, path: path(of: pid), residentBytes: residentBytes(pid: pid) ?? 0), root))
        }
        let heavyPIDs = Set(heavy.map(\.proc.pid))
        // One entry per job: an xcodebuild and its swift-frontend children count once.
        func underHeavy(_ pid: Int32) -> Bool {
            var cur = parent[pid], hops = 0
            while let c = cur, c > 1, hops < 64 {
                if roots.contains(c) { return false }
                if heavyPIDs.contains(c) { return true }
                cur = parent[c]; hops += 1
            }
            return false
        }
        let top = heavy.filter { !underHeavy($0.proc.pid) }

        var scan = ProcessScan()
        scan.external = await Self.busy(top.filter { $0.root == nil }.map(\.proc), start: start)
        for h in top { if let r = h.root { scan.managed[r, default: []].append(h.proc) } }
        for r in roots where parent[r] != nil {
            scan.liveRoots.insert(r)
            if let s = Self.cachedSessionID(pid: r, start: start[r] ?? 0) { scan.rootSessions[r] = s }
        }
        Self.prune(alive: Set(pids))
        return scan
    }

    public func sessionJobs(roots: Set<Int32>, startedAfter date: Date) -> [HeavyProcess]? {
        guard !roots.isEmpty else { return nil }
        let pids = allPIDs()
        guard !pids.isEmpty else { return nil }
        var parent: [Int32: Int32] = [:], start: [Int32: UInt64] = [:]
        for pid in pids { if let i = bsdInfo(pid) { parent[pid] = i.ppid; start[pid] = i.start } }
        let after = UInt64(max(0, date.timeIntervalSince1970) * 1_000_000)
        var names: [Int32: String] = [:]
        func nameOf(_ pid: Int32) -> String { if let n = names[pid] { return n }; let n = name(of: pid) ?? ""; names[pid] = n; return n }
        var jobs: [HeavyProcess] = []
        for pid in pids where !roots.contains(pid) && (start[pid] ?? 0) > after {
            // Walk up to a root: no helper on the way, and no newer process above (that one is the top).
            var cur = parent[pid] ?? 0, hops = 0, top = true, inTree = false
            if sessionHelperNames.contains(nameOf(pid)) { continue }
            while cur > 1, hops < 64 {
                if roots.contains(cur) { inTree = true; break }
                if sessionHelperNames.contains(nameOf(cur)) { break }
                if (start[cur] ?? 0) > after { top = false }
                cur = parent[cur] ?? 0; hops += 1
            }
            guard inTree, top else { continue }
            jobs.append(HeavyProcess(pid: pid, name: nameOf(pid), kind: .other, path: nil, residentBytes: 0))
        }
        return jobs
    }

    // MARK: Caches keyed by (pid, start time)

    private struct Cached<V: Sendable>: Sendable { var start: UInt64; var value: V }
    private static let argvVerdicts = Mutex<[Int32: Cached<HeavyJobKind?>]>([:])
    private static let rootSessionIDs = Mutex<[Int32: Cached<SessionID?>]>([:])
    private static let cpuSamples = Mutex<[Int32: Cached<(cpu: UInt64, at: UInt64)>]>([:])

    static func cachedAmbiguousKind(name: String, pid: Int32, start: UInt64) -> HeavyJobKind? {
        if let c = argvVerdicts.withLock({ $0[pid] }), c.start == start { return c.value }
        let kind = ambiguousKind(name: name, args: processArguments(pid: pid))
        argvVerdicts.withLock { $0[pid] = Cached(start: start, value: kind) }
        return kind
    }

    static func cachedSessionID(pid: Int32, start: UInt64) -> SessionID? {
        if let c = rootSessionIDs.withLock({ $0[pid] }), c.start == start { return c.value }
        let env = processArgumentsAndEnvironment(pid: pid).env
        let sid = env.first { $0.hasPrefix("JOINER_SESSION_ID=") }.map { String($0.dropFirst("JOINER_SESSION_ID=".count)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        // A root that couldn't be read yet (just spawned) is asked again next time.
        if sid != nil { rootSessionIDs.withLock { $0[pid] = Cached(start: start, value: sid) } }
        return sid
    }

    private static func prune(alive: Set<Int32>) {
        argvVerdicts.withLock { d in if d.count > 512 { d = d.filter { alive.contains($0.key) } } }
        rootSessionIDs.withLock { d in d = d.filter { alive.contains($0.key) } }
        cpuSamples.withLock { d in d = d.filter { alive.contains($0.key) } }
    }

    // MARK: CPU activity

    /// An outside process holds a slot only while it works: at least this share of one core between two looks.
    /// An idle Gradle daemon or ollama server sits near zero.
    static let busyCPUShare = 0.05

    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return (UInt64(max(tb.numer, 1)), UInt64(max(tb.denom, 1)))
    }()

    /// User plus system CPU time of a process in nanoseconds (rusage reports mach time units).
    static func cpuNanos(_ pid: Int32) -> UInt64? {
        var info = rusage_info_current()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0) }
        }
        guard rc == 0 else { return nil }
        return (info.ri_user_time &+ info.ri_system_time).multipliedReportingOverflow(by: timebase.numer).partialValue / timebase.denom
    }

    /// Whether `cpu` nanoseconds over `wall` nanoseconds is busy.
    static func isBusy(cpu: UInt64, wall: UInt64) -> Bool {
        wall > 0 && Double(cpu) / Double(wall) >= busyCPUShare
    }

    /// The processes that used CPU since the previous look. Without a usable previous look (none, too
    /// old to say anything about now, or too recent) it takes two samples 300 ms apart.
    static func busy(_ procs: [HeavyProcess], start: [Int32: UInt64]) async -> [HeavyProcess] {
        guard !procs.isEmpty else { return [] }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var verdict: [Int32: Bool] = [:]
        var fresh: [Int32: UInt64] = [:]
        for p in procs {
            guard let cpu = cpuNanos(p.pid) else { continue }
            let st = start[p.pid] ?? 0
            if let prior = cpuSamples.withLock({ $0[p.pid] }), prior.start == st, now > prior.value.at,
               (200_000_000...30_000_000_000).contains(now - prior.value.at) {
                verdict[p.pid] = isBusy(cpu: cpu &- min(cpu, prior.value.cpu), wall: now - prior.value.at)
            } else {
                fresh[p.pid] = cpu
            }
            cpuSamples.withLock { $0[p.pid] = Cached(start: st, value: (cpu, now)) }
        }
        if !fresh.isEmpty {
            try? await Task.sleep(for: .milliseconds(300))
            let later = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            for (pid, before) in fresh {
                guard let cpu = cpuNanos(pid) else { continue }
                verdict[pid] = isBusy(cpu: cpu &- min(cpu, before), wall: later - now)
                cpuSamples.withLock { $0[pid] = Cached(start: start[pid] ?? 0, value: (cpu, later)) }
            }
        }
        return procs.filter { verdict[$0.pid] == true }
    }

    public func externalHeavyProcesses(excludingTreesOf roots: Set<Int32>) -> [HeavyProcess] {
        let heavy = runningHeavyProcesses().filter { $0.kind != .other }
        guard !heavy.isEmpty else { return [] }
        let heavyPIDs = Set(heavy.map(\.pid))
        var out: [HeavyProcess] = []
        for p in heavy {
            // Walk up: skip anything inside a managed tree or under another heavy process.
            var cur = parent(of: p.pid), hops = 0, skip = roots.contains(p.pid)
            while !skip, let c = cur, c > 1, hops < 64 {
                if roots.contains(c) || heavyPIDs.contains(c) { skip = true; break }
                cur = parent(of: c); hops += 1
            }
            if !skip { out.append(p) }
        }
        return out
    }

    /// Maps an unambiguous process name to a kind.
    static func kind(forProcessName name: String) -> HeavyJobKind? {
        let n = name.lowercased()
        switch n {
        case "xcodebuild": return .xcodebuild
        case "swift-build", "swift-frontend", "swiftc", "swift-test", "swift-package": return n == "swift-package" ? nil : .swiftBuild
        case "ffmpeg": return .ffmpeg
        case "whisper-cli", "whisper-cpp", "llama-server", "llama-cli", "ollama", "mlx_lm": return .mlInference
        case "simulator": return .other
        case "emulator", "qemu-system-aarch64", "qemu-system-x86_64", "qemu-system-arm": return .other
        default:
            if n.hasPrefix("qemu-system") { return .other }
            if n.hasPrefix("gradle") { return .gradle }
            return nil
        }
    }

    static let ambiguousNames: Set<String> = ["java", "node", "python", "python3", "Python"]

    /// The words of argv split into path and classpath components, lowercased ("/a/whisper-app/x.js"
    /// gives "a", "whisper-app", "x.js"), so names match whole components, never substrings.
    static func argvComponents(_ args: [String]) -> [String] {
        args.flatMap { $0.lowercased().split(whereSeparator: { $0 == "/" || $0 == ":" || $0 == "=" }).map(String.init) }
    }

    /// A component names `name` when it is the name, the name with an extension or submodule
    /// ("mlx_lm.generate", "whisper.py"), or a scoped package ("@remotion").
    static func component(_ c: String, names: Set<String>) -> Bool {
        let stem = c.split(separator: ".", maxSplits: 1).first.map(String.init) ?? c
        return names.contains(stem) || (c.hasPrefix("@") && names.contains(String(c.dropFirst())))
    }

    /// java / node / python need their arguments looked at. Matches whole argv tokens and path components.
    static func ambiguousKind(name: String, args: [String]) -> HeavyJobKind? {
        let comps = argvComponents(Array(args.dropFirst()))
        switch name {
        case "java":
            let gradle = comps.contains { $0.hasSuffix(".gradledaemon") || $0.hasSuffix(".gradlewrappermain") || $0 == "gradledaemon"
                || $0 == "gradlewrappermain" || $0.hasPrefix("gradle-launcher") }
            return gradle ? .gradle : nil
        case "node":
            let words = Set(args.dropFirst().map { $0.lowercased() })
            if comps.contains(where: { component($0, names: ["remotion"]) }), !words.isDisjoint(with: ["render", "still"]) { return .ffmpeg }
            if comps.contains(where: { component($0, names: ["whisper", "onnxruntime", "transformers", "llama", "mlx"]) }) { return .mlInference }
            return nil
        case "python", "python3", "Python":
            return comps.contains(where: { component($0, names: ["mlx_lm", "mlx_whisper", "mlx_vlm", "whisper", "torch"]) }) ? .mlInference : nil
        default:
            return nil
        }
    }

    /// argv of a process via KERN_PROCARGS2 (readable for the user's own processes).
    static func processArguments(pid: Int32) -> [String] { processArgumentsAndEnvironment(pid: pid).args }

    /// argv and the environment block (`KEY=value` strings) that follows it in KERN_PROCARGS2.
    static func processArgumentsAndEnvironment(pid: Int32) -> (args: [String], env: [String]) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return ([], []) }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return ([], []) }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var parts: [String] = []
        var env: [String] = []
        var i = MemoryLayout<Int32>.size
        // skip exec path, then padding NULs
        while i < size, buffer[i] != 0 { i += 1 }
        while i < size, buffer[i] == 0 { i += 1 }
        while i < size, parts.count < Int(argc) {
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            parts.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        while i < size, buffer[i] != 0 {
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            env.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        return (parts, env)
    }

    // MARK: Devices

    public func bootedSimulatorCount() async -> Int {
        await bootedSimulators().count
    }

    /// Booted simulators. Each booted device runs a `launchd_sim`, so with none running nothing is
    /// spawned; otherwise `simctl` is asked once per change in those processes (or every 15 s while
    /// one is booting). The system sampler calls this every few seconds, and spawning xcrun each
    /// time was most of the daemon's idle CPU.
    public func bootedSimulators() async -> [DeviceLease] {
        let pids = Set(allPIDs().filter { name(of: $0) == "launchd_sim" })
        guard !pids.isEmpty else { Self.simCache.withLock { $0 = nil }; return [] }
        if let hit = Self.cached(Self.simCache, pids) { return hit }
        guard let data = await Subprocess.run("/usr/bin/xcrun", ["simctl", "list", "devices", "booted", "-j"], timeout: .seconds(5)) else { return [] }
        struct List: Decodable { struct Dev: Decodable { var udid: String; var name: String; var state: String? }; var devices: [String: [Dev]] }
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { return [] }
        let leases = list.devices.values.flatMap { $0 }.filter { $0.state == nil || $0.state == "Booted" }
            .map { DeviceLease(id: $0.udid, platform: .ios, name: $0.name) }
        Self.simCache.withLock { $0 = DeviceCache(pids: pids, at: Date(), leases: leases) }
        return leases
    }

    /// Running emulators. Only asks adb while a `qemu-system` process runs (an idle adb server or a
    /// USB phone doesn't count), and once per change in those processes.
    public func bootedEmulators() async -> [DeviceLease] {
        let pids = Set(allPIDs().filter { name(of: $0)?.hasPrefix("qemu-system") == true })
        guard !pids.isEmpty else { Self.emuCache.withLock { $0 = nil }; return [] }
        if let hit = Self.cached(Self.emuCache, pids) { return hit }
        guard let adb = Self.findADB(),
              let data = await Subprocess.run(adb, ["devices"], timeout: .seconds(5)),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let serials: [String] = text.split(separator: "\n").compactMap { line in
            let cols = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard cols.count >= 2, cols[0].hasPrefix("emulator-"), cols[1] == "device" else { return nil }
            return String(cols[0])
        }
        // Named after the AVD from the qemu command line (`-avd X -port N`), so a running emulator matches
        // its `avd:X` lease and counts as one device.
        let avds = pids.map { Self.emulatorIdentity(Self.processArguments(pid: $0)) }
        let leases = serials.map { serial -> DeviceLease in
            let port = Int(serial.dropFirst("emulator-".count))
            var name = avds.first { $0.port != nil && $0.port == port }?.avd
            if name == nil, serials.count == 1, avds.count == 1 { name = avds[0].avd }
            return DeviceLease(id: serial, platform: .android, name: name ?? serial)
        }
        Self.emuCache.withLock { $0 = DeviceCache(pids: pids, at: Date(), leases: leases) }
        return leases
    }

    /// `-avd X` (or `@X`) and `-port N` from an emulator's argv.
    static func emulatorIdentity(_ args: [String]) -> (avd: String?, port: Int?) {
        var avd: String?, port: Int?
        for (i, a) in args.enumerated() {
            if a == "-avd", i + 1 < args.count { avd = args[i + 1] }
            else if a.hasPrefix("@"), a.count > 1, avd == nil { avd = String(a.dropFirst()) }
            else if a == "-port", i + 1 < args.count { port = Int(args[i + 1]) }
        }
        return (avd, port)
    }

    struct DeviceCache: Sendable {
        var pids: Set<Int32>
        var at: Date
        var leases: [DeviceLease]
    }
    static let simCache = Mutex<DeviceCache?>(nil)
    static let emuCache = Mutex<DeviceCache?>(nil)

    /// The cached answer while the same device processes run. A device that is still booting
    /// (process up, not listed yet) is re-asked every 15 s, and a listed one every 60 s.
    static func cached(_ cache: borrowing Mutex<DeviceCache?>, _ pids: Set<Int32>, now: Date = Date()) -> [DeviceLease]? {
        cache.withLock { c in
            guard let c, c.pids == pids else { return nil }
            let ttl: TimeInterval = c.leases.count >= pids.count ? 60 : 15
            return now.timeIntervalSince(c.at) < ttl ? c.leases : nil
        }
    }

    public func bootedDevices() async -> [DeviceLease] {
        async let sims = bootedSimulators()
        async let emus = bootedEmulators()
        return await sims + emus
    }

    static func findADB() -> String? {
        let env = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] { if let r = env[key] { candidates.append(r + "/platform-tools/adb") } }
        candidates += [NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        for dir in (env["PATH"] ?? "").split(separator: ":") { candidates.append(dir + "/adb") }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// Minimal read-only subprocess runner with a hard timeout. `ChildProcess` runs it in its own process
/// group and kills the whole group on timeout, so a wedged `simctl` can't hold the caller.
enum Subprocess {
    static func run(_ exe: String, _ args: [String], timeout: Duration) async -> Data? {
        guard FileManager.default.isExecutableFile(atPath: exe) else { return nil }
        let r = await ChildProcess.run(ChildProcessSpec(executable: exe, arguments: args, timeout: timeout))
        return r.succeeded ? r.stdout : nil
    }
}
