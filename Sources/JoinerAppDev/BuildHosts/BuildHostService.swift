import Foundation
import JoinerProtocol
import Synchronization

/// One remote run: which project, which command, what to bring back.
public struct RemoteRunRequest: Sendable {
    public enum Command: Sendable, Equatable {
        /// A shell command line, run by `zsh -lc` on the build Mac (pipes, `&&`, globs work).
        case shell(String)
        /// Arguments run exactly as given, with no shell in between.
        case argv([String])
    }

    /// A build Mac name; nil picks a free one.
    public var host: String?
    public var projectRoot: URL
    /// Where in the project the command runs, relative to its root ("." for the root).
    public var subfolder: String
    public var command: Command
    /// Paths relative to the project root to copy back after the run.
    public var pull: [String]
    /// Shown to others waiting for the build Mac.
    public var label: String
    public var timeout: Duration
    /// Who asked, for the job list.
    public var projectID: ProjectID?
    public var sessionID: SessionID?
    public var sessionTitle: String?

    public init(host: String? = nil, projectRoot: URL, subfolder: String = ".", command: Command, pull: [String] = [],
                label: String? = nil, timeout: Duration = .seconds(7200)) {
        self.host = host; self.projectRoot = projectRoot; self.subfolder = subfolder; self.command = command
        self.pull = pull; self.timeout = timeout
        let text: String
        switch command {
        case .shell(let s): text = s
        case .argv(let a): text = ShellQuote.join(a)
        }
        self.label = String((label ?? text).split(whereSeparator: \.isNewline).first?.prefix(100) ?? "a job")
    }
}

public struct RemoteRunResult: Sendable {
    public var host: String
    /// The command's own exit code; 255 when the build Mac couldn't be reached or synced (as ssh does),
    /// 124 when the run timed out, 130 when it was cancelled.
    public var exitCode: Int32
    public var copiedFiles: Int
    public var deletedFiles: Int
    public var pulled: [String]
    public var seconds: Double
    /// Things that went wrong after the command ran (a pull that failed) or along the way.
    public var problems: [String]
    public var timedOut: Bool
}

/// Build Macs: the saved list, cached health, and the run pipeline (lock, sync, run, pull). One per daemon.
public actor BuildHostService {
    public nonisolated let supportRoot: URL
    public nonisolated let transport: any BuildHostTransport
    /// Jobs and their logs (`<supportRoot>/remote-jobs`).
    public nonisolated let jobs: RemoteJobCenter
    /// The last health result per host, readable without waiting for the actor (`BuildCompute.snapshot`).
    nonisolated let healthCache = Mutex<[String: BuildHostHealth]>([:])
    private let localXcodeProvider: @Sendable () async -> (String?, String?)
    private var health: [String: BuildHostHealth] = [:]
    private var probes: [String: Task<BuildHostHealth, Never>] = [:]
    private var localXcode: (version: String?, build: String?, at: Date)?
    /// Hosts just handed to an agent (an offer, a routed reply, a picked job) and when that hold ends. Until
    /// the job starts and the host reports busy, they read as busy, so the next agent gets another one.
    private var reserved: [String: Date] = [:]
    public static let reserveFor: TimeInterval = 120
    /// How often a job waiting for a busy computer looks for a free one.
    var moveCheckEvery: Duration = .seconds(15)
    func setMoveCheck(_ d: Duration) { moveCheckEvery = d }

    /// Holds `name` for the job an agent was just told to run there.
    public func reserve(_ name: String, seconds: TimeInterval = BuildHostService.reserveFor, now: Date = Date()) {
        reserved[name.lowercased()] = now.addingTimeInterval(seconds)
    }

    private func unreserve(_ name: String) { reserved[name.lowercased()] = nil }

    /// When each host's old build products were last cleaned up, so a disk that stays full isn't swept again
    /// for every job.
    private var pruned: [String: Date] = [:]
    static let pruneEvery: TimeInterval = 30 * 60

    /// Deletes old build products on `host` while its disk is short (`RemoteScripts.prune`). The caller holds
    /// the host's lock. Returns the bytes freed; 0 when there was nothing to do.
    private func pruneProducts(_ host: BuildHost, os: HostOS, keep slug: String, say: @escaping @Sendable (String) -> Void) async -> UInt64 {
        pruned[host.name] = Date()
        let inv = HostScripts.invocation(os, .prune, [host.resolvedRemoteRoot, String(BuildHostHealth.roomyDiskBytes), slug])
        guard let argv = try? transport.shellArgv(host, commandLine: inv.commandLine),
              let r = try? await RemoteCommand.run(argv, input: HostScripts.input(inv, body: .none), timeout: .seconds(300)),
              r.exitCode == 0 else { return 0 }
        let freed = UInt64(r.stdoutText.split(whereSeparator: \.isNewline).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? "") ?? 0
        if freed > 0 { say("freed \(Self.sizeText(freed)) of old build products on \(host.name).") }
        return freed
    }

    /// Cleans up the hosts whose only problem is a nearly full disk, then probes them again. True when one
    /// of them can take work now.
    private func relieveFullDisks(_ all: [(host: BuildHost, health: BuildHostHealth)]) async -> Bool {
        var helped = false
        for c in all {
            let h = c.health
            guard h.wantsDiskCleanup, h.busyWith == nil, h.blockers.count == 1, (h.freeDiskBytes ?? 0) < 5 * 1_073_741_824,
                  pruned[c.host.name].map({ Date().timeIntervalSince($0) > Self.pruneEvery }) ?? true else { continue }
            let os = HostOS(rawValue: h.os ?? "") ?? HostOS(c.host)
            guard let lock = try? await acquireLock(c.host, os: os, root: c.host.resolvedRemoteRoot, label: "cleaning up", say: { _ in }) else { continue }
            let freed = await pruneProducts(c.host, os: os, keep: "", say: { _ in })
            lock.closeInput()
            _ = await waitBriefly(lock, seconds: 10)
            lock.cancel(grace: .seconds(5))
            guard freed > 0 else { continue }
            if await health(of: c.host, maxAge: 0).healthy { helped = true }
        }
        return helped
    }

    /// `h` as routing should see it: busy while a hold on it lasts.
    private func withHold(_ h: BuildHostHealth, now: Date = Date()) -> BuildHostHealth {
        guard h.busyWith == nil, let until = reserved[h.name.lowercased()] else { return h }
        if until <= now { reserved[h.name.lowercased()] = nil; return h }
        var out = h
        out.busyWith = "a job just sent there"
        return out
    }

    /// How long a probe result is trusted by default. Failures are kept longer so a sleeping build Mac
    /// isn't knocked on for every queued job.
    public static let freshFor: TimeInterval = 60
    public static let failureFreshFor: TimeInterval = 180

    public init(supportRoot: URL, transport: any BuildHostTransport,
                localXcode: (@Sendable () async -> (String?, String?))? = nil) {
        self.supportRoot = supportRoot
        self.transport = transport
        self.jobs = RemoteJobCenter(directory: supportRoot.appending(path: "remote-jobs"))
        self.localXcodeProvider = localXcode ?? { await BuildHostService.readLocalXcode() }
    }

    public nonisolated var fileURL: URL { BuildHostsFile.url(supportRoot: supportRoot) }

    /// Read from disk each time: the Mac app and the CLI edit the file directly. It's a few hundred bytes.
    public nonisolated func hosts() -> [BuildHost] { BuildHostsFile.load(from: fileURL).hosts }

    public func cachedHealth(_ name: String) -> BuildHostHealth? { health[name] }

    /// Forgets cached results (after the list changed).
    public func forget(_ name: String? = nil) {
        if let name { health[name] = nil } else { health = [:] }
        healthCache.withLock { c in if let name { c[name] = nil } else { c = [:] } }
    }

    private func store(_ h: BuildHostHealth) {
        health[h.name] = h
        healthCache.withLock { $0[h.name] = h }
        onHealthChange.withLock { $0 }?()
    }

    /// Called after each probe result is stored (`BuildCompute` tells the daemon's clients).
    public nonisolated let onHealthChange = Mutex<(@Sendable () -> Void)?>(nil)

    // MARK: Health

    /// A cached result younger than `maxAge`, else a fresh probe (one at a time per host).
    public func health(of host: BuildHost, maxAge: TimeInterval = BuildHostService.freshFor, withMirror: Bool = false) async -> BuildHostHealth {
        if !withMirror, let h = health[host.name] {
            let limit = h.reachable ? maxAge : max(maxAge, maxAge > 0 ? Self.failureFreshFor : 0)
            if Date().timeIntervalSince(h.checkedAt) < limit { return withHold(h) }
        }
        if let running = probes[host.name] { return withHold(await running.value) }
        let local = await localXcodeVersion()
        let transport = self.transport
        let task = Task { await Self.probe(host, transport: transport, localXcode: local, withMirror: withMirror) }
        probes[host.name] = task
        var h = await task.value
        probes[host.name] = nil
        if h.mirrorBytes == nil, let old = health[host.name]?.mirrorBytes { h.mirrorBytes = old }
        store(h)
        rememberDetails(host, h)
        return withHold(h)
    }

    /// Saves the OS (and its usual shell) the first time a host answers, so later calls skip detection.
    private func rememberDetails(_ host: BuildHost, _ h: BuildHostHealth) {
        guard h.reachable, host.os == nil, let os = h.os else { return }
        var file = BuildHostsFile.load(from: fileURL)
        guard var saved = file.host(named: host.name), saved.os == nil else { return }
        saved.os = os
        if saved.shell == nil { saved.shell = HostOS(rawValue: os) == .windows ? (h.tools?["shell"] ?? "powershell") : os == "mac" ? "zsh" : "bash" }
        file.upsert(saved)
        try? file.write(to: fileURL)
    }

    /// Every host (or every enabled one), probed side by side.
    public func healthOfAll(maxAge: TimeInterval = BuildHostService.freshFor, enabledOnly: Bool = false) async -> [(host: BuildHost, health: BuildHostHealth)] {
        let list = hosts().filter { !enabledOnly || $0.enabled }
        var out: [(host: BuildHost, health: BuildHostHealth)] = []
        await withTaskGroup(of: (Int, BuildHostHealth).self) { group in
            for (i, h) in list.enumerated() { group.addTask { (i, await self.health(of: h, maxAge: maxAge)) } }
            var got: [Int: BuildHostHealth] = [:]
            for await (i, h) in group { got[i] = h }
            out = list.enumerated().compactMap { i, h in got[i].map { (h, $0) } }
        }
        return out
    }

    /// An enabled build computer that is reachable, healthy and idle, for the heavy-job gate's offer. Nil
    /// fast when none is enabled. With `command`, only one that can run it (a Mac for Xcode, a host with
    /// cargo for cargo); with `host`, only that one.
    public func freeHost(maxAge: TimeInterval = BuildHostService.freshFor, command: String? = nil,
                         host: String? = nil) async -> (host: BuildHost, health: BuildHostHealth)? {
        guard hosts().contains(where: \.enabled) else { return nil }
        let all = await healthOfAll(maxAge: maxAge, enabledOnly: true).filter { host == nil || $0.host.name.caseInsensitiveCompare(host!) == .orderedSame }
        return BuildHostRouting.pick(all, command: command)
    }

    private func localXcodeVersion() async -> (version: String?, build: String?) {
        if let l = localXcode, Date().timeIntervalSince(l.at) < 600 { return (l.version, l.build) }
        let (v, b) = await localXcodeProvider()
        localXcode = (v, b, Date())
        return (v, b)
    }

    static func readLocalXcode() async -> (String?, String?) {
        guard let r = try? await RemoteCommand.run(["/usr/bin/xcodebuild", "-version"], timeout: .seconds(20)),
              r.exitCode == 0, let x = BuildHostHealthParser.xcode(r.stdoutText) else { return (nil, nil) }
        return (x.version, x.build)
    }

    /// Detects the OS when the host doesn't say, then runs that OS's probe.
    static func probe(_ host: BuildHost, transport: any BuildHostTransport, localXcode: (version: String?, build: String?),
                      withMirror: Bool = false) async -> BuildHostHealth {
        do {
            var os: HostOS? = host.os.flatMap(HostOS.init(rawValue:))
            if os == nil {
                switch try await detectOS(host, transport: transport) {
                case .found(let o): os = o
                case .unreachable(let why): return BuildHostHealth(name: host.name, reachable: false, error: why)
                case .unknown: os = .windows   // nothing POSIX answered; the Windows probe says if it is one
                }
            }
            let inv = HostScripts.invocation(os ?? .mac, .probe, [host.resolvedRemoteRoot, withMirror ? "1" : "0"])
            let argv = try transport.shellArgv(host, commandLine: inv.commandLine)
            let r = try await RemoteCommand.run(argv, input: HostScripts.input(inv, body: .none), timeout: .seconds(40))
            if r.cancelled { return BuildHostHealth(name: host.name, reachable: false, error: "no answer within 40 s") }
            if !r.stdoutText.contains("@@end") {
                if os == .windows, host.os == nil, r.exitCode != 255 {
                    return BuildHostHealth(name: host.name, reachable: false, error: "it answered, but is not a Mac, Linux or Windows PC JoinerCode knows (\(sshProblem(r.stderrText, exit: r.exitCode)))")
                }
                return BuildHostHealth(name: host.name, reachable: false, error: sshProblem(r.stderrText, exit: r.exitCode, os: os ?? .mac))
            }
            var h = BuildHostHealthParser.parse(name: host.name, output: r.stdoutText, localXcode: localXcode)
            if os == .windows, let shell = BuildHostHealthParser.sections(r.stdoutText)["shell"]?.trimmingCharacters(in: .whitespacesAndNewlines), !shell.isEmpty {
                h.tools = (h.tools ?? [:]).merging(["shell": shell]) { a, _ in a }
            }
            return h
        } catch {
            return BuildHostHealth(name: host.name, reachable: false, error: "\(error)")
        }
    }

    enum Detection: Sendable { case found(HostOS), unreachable(String), unknown }

    /// `uname -s` answers on a Mac and on Linux (and under Git Bash on Windows); anything else that still
    /// let ssh in is taken to be Windows, whose probe then confirms it.
    static func detectOS(_ host: BuildHost, transport: any BuildHostTransport) async throws -> Detection {
        let argv = try transport.shellArgv(host, commandLine: "uname -s")
        let r = try await RemoteCommand.run(argv, timeout: .seconds(25))
        if r.cancelled { return .unreachable("no answer within 25 s") }
        let out = r.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if r.exitCode == 0 {
            if out.hasPrefix("darwin") { return .found(.mac) }
            if out.hasPrefix("linux") { return .found(.linux) }
            if out.hasPrefix("mingw") || out.hasPrefix("msys") || out.hasPrefix("cygwin") { return .found(.windows) }
        }
        if r.exitCode == 255 { return .unreachable(sshProblem(r.stderrText, exit: r.exitCode)) }
        return .unknown
    }

    /// ssh's error text in words the owner can act on.
    public static func sshProblem(_ stderr: String, exit: Int32, os: HostOS = .mac) -> String {
        let s = stderr.lowercased()
        if s.contains("permission denied") {
            return os == .windows
                ? "the PC refused the key; add the public key to %USERPROFILE%\\.ssh\\authorized_keys there (for an administrator account: C:\\ProgramData\\ssh\\administrators_authorized_keys). Settings > Build Macs shows the line"
                : "the build computer refused the key; add the public key to ~/.ssh/authorized_keys there (Settings > Build Macs shows the line)"
        }
        if s.contains("connection refused") {
            switch os {
            case .mac: return "Remote Login is off on the build Mac (System Settings > General > Sharing)"
            case .windows: return "the OpenSSH Server service isn't running on the PC (Settings > System > Optional features > OpenSSH Server, then start sshd)"
            case .linux: return "sshd isn't running on the build computer"
            }
        }
        if s.contains("could not resolve") || s.contains("nodename nor servname") { return "the host name doesn't resolve on this network" }
        if s.contains("timed out") || s.contains("host is down") || s.contains("no route") || s.contains("network is unreachable") {
            return "not reachable on the network (asleep, off or on another network?)"
        }
        if s.contains("identification has changed") || s.contains("host key verification failed") {
            return "its host key changed; if you reinstalled it, remove its line from JoinerCode's build-hosts/known_hosts and test again"
        }
        if s.contains("no such file") && s.contains("identity") || s.contains("load key") {
            return "the key file couldn't be read; check the key path in Settings > Build Macs"
        }
        let first = stderr.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        return first.flatMap { $0.isEmpty ? nil : $0 } ?? "ssh exited with \(exit)"
    }

    // MARK: Run

    /// Locks the build computer, mirrors the project, runs the command there, copies `pull` paths back and
    /// releases the lock. The command's output goes to `output` as it comes (`true` for stdout); JoinerCode's
    /// own progress lines go to stderr, prefixed `joiner remote:`. Cancelling the task ends the remote job.
    /// The run is a `RemoteJob` (`jobs`): its phases and log are readable by clients while it goes.
    public func run(_ req: RemoteRunRequest, output: @escaping @Sendable (Data, Bool) -> Void) async throws -> RemoteRunResult {
        let commandText: String
        switch req.command {
        case .shell(let s): commandText = s
        case .argv(let a): commandText = ShellQuote.join(a)
        }
        let cwd = req.subfolder == "." ? req.projectRoot.path : req.projectRoot.appending(path: req.subfolder).path
        let job = jobs.begin(host: req.host ?? "", projectID: req.projectID, sessionID: req.sessionID,
                             sessionTitle: req.sessionTitle, label: req.label, command: commandText, cwd: cwd)
        let id = job.id
        let jobs = self.jobs
        let tee: @Sendable (Data, Bool) -> Void = { chunk, isStdout in
            jobs.append(id, chunk)
            output(chunk, isStdout)
        }
        let work = Task { try await self.runJob(req, jobID: id, output: tee) }
        jobs.setCanceller(id) { work.cancel() }
        do {
            let r = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            jobs.update(id) { j in
                j.exitCode = Int(r.exitCode)
                j.pulled = r.pulled
                j.phase = r.timedOut ? .timedOut : r.exitCode == 130 ? .cancelled : r.exitCode == 0 ? .succeeded : .failed
                if !r.problems.isEmpty { j.error = r.problems.joined(separator: "; ") }
            }
            return r
        } catch is CancellationError {
            jobs.update(id) { $0.phase = .cancelled; $0.exitCode = 130 }
            throw CancellationError()
        } catch {
            let text = (error as? BuildHostError)?.message ?? "\(error)"
            jobs.append(id, Data(("joiner remote: " + text + "\n").utf8))
            jobs.update(id) { $0.phase = .failed; $0.error = text; $0.exitCode = 255 }
            throw error
        }
    }

    func runJob(_ req: RemoteRunRequest, jobID: String, output: @escaping @Sendable (Data, Bool) -> Void) async throws -> RemoteRunResult {
        let say: @Sendable (String) -> Void = { output(Data(("joiner remote: " + $0 + "\n").utf8), false) }
        let started = Date()
        let phase: @Sendable (RemoteJob.Phase) -> Void = { p in self.jobs.update(jobID) { $0.phase = p; if p == .running, $0.startedAt == nil { $0.startedAt = Date() } } }
        // Checks first: nothing reaches the build computer unless every input is sound.
        if let r = ProjectMirror.refusal(root: req.projectRoot) { throw BuildHostError(r) }
        guard req.subfolder == "." || ProjectMirror.isSafeRelative(req.subfolder) else {
            throw BuildHostError("The working folder must be inside the project.")
        }
        var pulls: [String] = []
        for p in req.pull {
            switch ProjectMirror.cleanPull(p) {
            case .success(let c): if !pulls.contains(c) { pulls.append(c) }
            case .failure(let e): throw e
            }
        }
        let mode: String, words: [String]
        switch req.command {
        case .shell(let s):
            guard !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BuildHostError("The command is empty.") }
            mode = "shell"; words = [s]
        case .argv(let a):
            guard !a.isEmpty, !(a.first ?? "").isEmpty else { throw BuildHostError("The command is empty.") }
            mode = "argv"; words = a
        }
        if ShellQuote.unsendable(words) != nil { throw BuildHostError("The command contains a NUL character.") }

        let commandText = words.count == 1 ? words[0] : ShellQuote.join(words)
        var (host, h) = try await pickHost(req.host, command: commandText)
        // Taken now, not once the lock and sync are done, so a second job picks another computer.
        reserve(host.name)
        defer { unreserve(host.name) }
        var os = HostOS(host)
        let lock: RemoteCommand
        while true {
            let name = host.name
            jobs.update(jobID) { $0.host = name }
            if let why = BuildHostRouting.staysLocalReason(commandText) { say("note: \(why); it may fail on \(name).") }
            if let why = BuildHostRouting.cannotRunReason(commandText, host: host, health: h) { say("note: \(why).") }
            for w in h.warnings { say("note: \(w).") }
            // A named computer is waited for; one JoinerCode picked is only the best guess so far.
            switch try await lockOrMove(host, os: os, label: req.label, command: commandText, mayMove: req.host == nil, say: say) {
            case .locked(let c): lock = c
            case .move(let to, let health):
                say("\(to.name) is free now; running there instead of waiting for \(name).")
                unreserve(name)
                (host, h) = (to, health)
                os = HostOS(host)
                continue
            }
            break
        }
        let root = host.resolvedRemoteRoot
        let slug = ProjectMirror.slug(for: req.projectRoot)
        health[host.name]?.busyWith = req.label
        defer {
            lock.cancel(grace: .seconds(15))   // closing stdin releases it; the rest is a backstop
            health[host.name]?.busyWith = nil
        }

        if h.wantsDiskCleanup, pruned[host.name].map({ Date().timeIntervalSince($0) > Self.pruneEvery }) ?? true {
            _ = await pruneProducts(host, os: os, keep: slug, say: say)
        }

        // Sync.
        phase(.syncing)
        let sync = try await syncProject(host, os: os, root: root, slug: slug, projectRoot: req.projectRoot, say: say)
        jobs.update(jobID) { $0.syncFiles = sync.copied; $0.syncBytes = sync.bytes }
        try Task.checkCancellation()

        // Run.
        phase(.running)
        say("running on \(host.name): \(commandText.prefix(200))")
        let inv = HostScripts.invocation(os, .run,
                                         [root, slug, req.subfolder, CompilationCache.remoteMode(mode, os: os, command: commandText, projectRoot: req.projectRoot)] + words)
        let runArgv = try transport.shellArgv(host, commandLine: inv.commandLine)
        let runStart = Date()
        let marker = ExitMarker()
        let r = try await RemoteCommand.run(runArgv, input: HostScripts.input(inv, body: .hold), timeout: req.timeout, tailLimit: 64 * 1024,
                                            onOutput: os == .windows ? marker.wrap(output) : output)
        let reported = os == .windows ? marker.finish(output) : nil
        let timedOut = r.cancelled && !Task.isCancelled && Date().timeIntervalSince(runStart) >= Self.seconds(req.timeout) - 1
        var exit = reported ?? r.exitCode
        if Task.isCancelled { exit = 130 } else if timedOut { exit = 124; say("timed out after \(Int(Self.seconds(req.timeout))) s; the job on \(host.name) was stopped.") }
        if exit == 255 && !r.stderrText.isEmpty && r.stderrText.lowercased().contains("ssh") {
            say("lost the connection: \(Self.sshProblem(r.stderrText, exit: exit, os: os))")
        }

        // Pull, even after a failure: an .xcresult or a log is most useful then.
        var problems: [String] = []
        var pulled: [String] = []
        if !pulls.isEmpty, !Task.isCancelled {
            phase(.pulling)
            do {
                pulled = try await pullBack(host, os: os, root: root, slug: slug, projectRoot: req.projectRoot, paths: pulls)
                say("copied back: " + pulled.joined(separator: ", "))
            } catch {
                problems.append("pull failed: \(error)")
                say("pull failed: \(error)")
                if exit == 0 { exit = 1 }
            }
        }
        lock.closeInput()
        _ = await waitBriefly(lock, seconds: 10)
        say("done on \(host.name) in \(Int(Date().timeIntervalSince(started))) s, exit \(exit).")
        return RemoteRunResult(host: host.name, exitCode: exit, copiedFiles: sync.copied, deletedFiles: sync.deleted, pulled: pulled,
                               seconds: Date().timeIntervalSince(started), problems: sync.notes + problems, timedOut: timedOut)
    }

    static func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }

    private func waitBriefly(_ c: RemoteCommand, seconds: Double) async -> Bool {
        await c.wait(timeout: .seconds(seconds)) != nil
    }

    func pickHost(_ name: String?, command: String? = nil) async throws -> (BuildHost, BuildHostHealth) {
        let list = hosts()
        if let name {
            guard var host = BuildHostsFile(hosts: list).host(named: name) else {
                throw BuildHostError("No build computer named \(name). " + (list.isEmpty ? "None is set up (Settings > Build Macs, or joiner remote add)." : "Known: " + list.map(\.name).joined(separator: ", ") + "."))
            }
            guard host.enabled else { throw BuildHostError("Build computer \(host.name) is turned off in Settings > Build Macs.") }
            let h = await health(of: host, maxAge: 30)
            guard h.reachable else { throw BuildHostError("Build computer \(host.name) can't be reached: \(h.error ?? "unknown error").") }
            host.os = host.os ?? h.os
            return (host, h)
        }
        guard list.contains(where: \.enabled) else {
            throw BuildHostError(list.isEmpty ? "No build computer is set up (Settings > Build Macs, or joiner remote add)." : "Every build computer is turned off in Settings > Build Macs.")
        }
        var all = await healthOfAll(maxAge: 30, enabledOnly: true)
        if BuildHostRouting.choose(all, command: command) == nil,
           await relieveFullDisks(all.filter({ BuildHostRouting.cannotRunReason(command ?? "", host: $0.host, health: $0.health) == nil })) {
            all = await healthOfAll(maxAge: 30, enabledOnly: true)
        }
        guard var c = BuildHostRouting.choose(all, command: command) else {
            let fits = all.filter { BuildHostRouting.cannotRunReason(command ?? "", host: $0.host, health: $0.health) == nil }
            if fits.isEmpty, !all.isEmpty, let command {
                throw BuildHostError("No build computer can run that: " + all.map { "\($0.host.name): \(BuildHostRouting.cannotRunReason(command, host: $0.host, health: $0.health) ?? "busy or unhealthy")" }.joined(separator: "; ") + ".")
            }
            // A healthy host has no blockers; then it was passed over because it can't run this command
            // (or is busy), which used to print as an empty reason ("mini: ;").
            throw BuildHostError("No build computer can take it now: " + all.map { c -> String in
                let why = c.health.blockers.isEmpty
                    ? (command.flatMap { BuildHostRouting.cannotRunReason($0, host: c.host, health: c.health) }
                       ?? c.health.busyWith.map { "running \"\($0)\"" } ?? "busy")
                    : c.health.blockers.joined(separator: ", ")
                return "\(c.host.name): \(why)"
            }.joined(separator: "; ") + ".")
        }
        c.host.os = c.host.os ?? c.health.os
        return (c.host, c.health)
    }

    enum LockOutcome: Sendable { case locked(RemoteCommand), move(BuildHost, BuildHostHealth) }

    /// The lock on `host`, or (with `mayMove`) another computer that came free while its lock was held by
    /// another job. The other one is reserved before this returns.
    func lockOrMove(_ host: BuildHost, os: HostOS, label: String, command: String, mayMove: Bool,
                    say: @escaping @Sendable (String) -> Void) async throws -> LockOutcome {
        let root = host.resolvedRemoteRoot
        guard mayMove, hosts().contains(where: { $0.enabled && $0.name != host.name }) else {
            return .locked(try await acquireLock(host, os: os, root: root, label: label, say: say))
        }
        let every = moveCheckEvery
        return try await withThrowingTaskGroup(of: LockOutcome.self) { group in
            group.addTask { .locked(try await self.acquireLock(host, os: os, root: root, label: label, say: say)) }
            group.addTask {
                // Other computers can't tell this one when they finish, so it asks, only while waiting.
                while true {
                    try await Task.sleep(for: every)
                    if let c = await self.takeFree(besides: host.name, command: command) { return .move(c.host, c.health) }
                }
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            guard case .move(let to, _) = first else { return first }
            group.cancelAll()
            // The lock may have come in the same moment: let it go, the job runs on the other one.
            do {
                if case .locked(let c)? = try await group.next() { c.cancel(grace: .seconds(15)) }
            } catch {}
            if Task.isCancelled { unreserve(to.name); throw CancellationError() }
            return first
        }
    }

    /// A free computer other than `name` that can run `command`, reserved for the caller.
    private func takeFree(besides name: String, command: String) async -> (host: BuildHost, health: BuildHostHealth)? {
        let all = await healthOfAll(maxAge: 5, enabledOnly: true).filter { $0.host.name != name }
        guard !Task.isCancelled, var c = BuildHostRouting.pick(all, command: command) else { return nil }
        // Another waiting job may have taken it while the probes ran.
        guard withHold(c.health).idle else { return nil }
        c.host.os = c.host.os ?? c.health.os
        reserve(c.host.name)
        return c
    }

    /// Starts the lock holder and waits until it holds the build computer's lock. Its "busy, waiting"
    /// lines go to `say`'s stream as they come.
    func acquireLock(_ host: BuildHost, os: HostOS, root: String, label: String, say: @escaping @Sendable (String) -> Void) async throws -> RemoteCommand {
        let inv = HostScripts.invocation(os, .lock, [root, label, host.name])
        let argv = try transport.shellArgv(host, commandLine: inv.commandLine)
        let gate = LockGate()
        let c = try RemoteCommand(argv, input: HostScripts.input(inv, body: .hold)) { chunk, isStdout in
            if isStdout { gate.feed(chunk) } else {
                for line in String(decoding: chunk, as: UTF8.self).split(whereSeparator: \.isNewline) where line.hasPrefix("joiner remote: ") {
                    say(String(line.dropFirst("joiner remote: ".count)))
                }
            }
        }
        let watcher = Task { let r = await c.wait(); gate.ended(r) }
        defer { watcher.cancel() }
        let outcome = await withTaskCancellationHandler { await gate.wait() } onCancel: { c.cancel(grace: .seconds(2)) }
        switch outcome {
        case .locked: return c
        case .ended(let r):
            if Task.isCancelled { throw CancellationError() }
            throw BuildHostError("Couldn't reach \(host.name): \(Self.sshProblem(r.stderrText, exit: r.exitCode, os: os)).")
        }
    }

    struct SyncSummary { var copied: Int; var deleted: Int; var notes: [String]; var bytes: UInt64? = nil }

    /// rsync for Mac and Linux hosts when this Mac has it; tar over ssh for Windows hosts and when rsync
    /// isn't there (or isn't on a Linux host).
    func syncProject(_ host: BuildHost, os: HostOS, root: String, slug: String, projectRoot: URL,
                     say: @escaping @Sendable (String) -> Void) async throws -> SyncSummary {
        let prepInv = HostScripts.invocation(os, .prepare, [root, slug])
        let prepArgv = try transport.shellArgv(host, commandLine: prepInv.commandLine)
        let prep = try await RemoteCommand.run(prepArgv, input: HostScripts.input(prepInv, body: .none), timeout: .seconds(60), tailLimit: 128 * 1024 * 1024)
        guard prep.exitCode == 0, let first = prep.stdoutText.split(whereSeparator: \.isNewline).first else {
            throw BuildHostError("Couldn't prepare the folder on \(host.name): \(Self.sshProblem(prep.stderrText, exit: prep.exitCode, os: os)).")
        }
        let mirror = String(first)
        let oldLines = prep.stdoutText.split(whereSeparator: \.isNewline).dropFirst().map(String.init)

        let list = try await ProjectMirror.fileList(root: projectRoot)
        if list.paths.count > ProjectMirror.maxFiles { throw BuildHostError("The project lists more than \(ProjectMirror.maxFiles) files; refusing to copy it.") }
        var notes: [String] = []
        if !list.skipped.isEmpty {
            notes.append("skipped \(list.skipped.count) path(s) that can't be copied: " + list.skipped.prefix(5).joined(separator: ", "))
        }
        notes += list.notes
        for n in list.notes { say(n) }
        let extra = list.included > 0 ? ", \(list.included) from \(ProjectMirror.includeFile)" : ""
        let how = list.fromGit ? " (git ls-files\(extra))" : extra.isEmpty ? "" : " (\(extra.dropFirst(2)))"

        let rsyncPath = "/usr/bin/rsync"
        var viaRsync = os != .windows && ProcessInfo.processInfo.environment["JOINER_REMOTE_FORCE_TAR"] == nil
            && FileManager.default.isExecutableFile(atPath: rsyncPath)
        if viaRsync {
            say("syncing \(list.paths.count) files to \(host.name)\(how)")
            let deletes = ProjectMirror.deletions(old: oldLines.map { String($0.split(separator: "\t", omittingEmptySubsequences: false).first ?? "") }, new: Set(list.paths))
            if let failure = try await rsyncUp(host, projectRoot: projectRoot, mirror: mirror, paths: list.paths) {
                // No rsync on a Linux host (exit 12 or 127): the tar path needs nothing there.
                let low = failure.lowercased()
                guard os == .linux, low.contains("not found") || low.contains("rsync 12:") || low.contains("rsync 127:") else {
                    throw BuildHostError("Copying the project to \(host.name) failed (rsync): " + failure)
                }
                say("rsync isn't available on \(host.name); copying with tar instead")
                viaRsync = false
            } else {
                let manifest = Data((list.paths.joined(separator: "\n") + "\n").utf8)
                try await finishSync(host, os: os, root: root, slug: slug, deletes: deletes, manifest: manifest)
                return SyncSummary(copied: list.paths.count, deleted: deletes.count, notes: notes)
            }
        }
        _ = viaRsync

        // tar over ssh: send what changed since the manifest the host kept.
        var carry: [String] = [], odd: [String] = []
        for p in list.paths { if TarSync.isCarryable(p) { carry.append(p) } else { odd.append(p) } }
        if !odd.isEmpty { notes.append("skipped \(odd.count) path(s) with tabs or line breaks in the name: " + odd.prefix(3).joined(separator: ", ")) }
        let plan = TarSync.plan(old: TarSync.parseManifest(oldLines), new: TarSync.stat(root: projectRoot, paths: carry),
                                safeDelete: ProjectMirror.isSafeRelative)
        say("syncing \(plan.changed.count) of \(list.paths.count) files (\(Self.sizeText(plan.bytes))) to \(host.name) over tar\(how)")
        if !plan.changed.isEmpty {
            try await tarUp(host, os: os, root: root, slug: slug, projectRoot: projectRoot, paths: plan.changed)
        }
        try Task.checkCancellation()
        try await finishSync(host, os: os, root: root, slug: slug, deletes: plan.deleted, manifest: Data(plan.manifest.utf8))
        return SyncSummary(copied: plan.changed.count, deleted: plan.deleted.count, notes: notes, bytes: plan.bytes)
    }

    static func sizeText(_ b: UInt64) -> String {
        b < 1_048_576 ? "\(max(1, b / 1024)) KB" : String(format: "%.1f MB", Double(b) / 1_048_576)
    }

    /// Runs rsync; nil on success, else its error text.
    private func rsyncUp(_ host: BuildHost, projectRoot: URL, mirror: String, paths: [String]) async throws -> String? {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "joiner-files-\(UUID().uuidString)")
        try Data((paths.joined(separator: "\n") + "\n").utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let target = try transport.rsyncTarget(host, absolutePath: mirror)
        let rsync = ["/usr/bin/rsync", "-a", "--files-from=" + tmp.path] + target.options
            + [projectRoot.standardizedFileURL.path + "/", target.spec + "/"]
        let r = try await RemoteCommand.run(rsync, timeout: .seconds(1800))
        if Task.isCancelled { throw CancellationError() }
        if r.exitCode == 0 || r.exitCode == 24 { return nil }
        return "rsync \(r.exitCode): " + String(r.stderrText.suffix(600))
    }

    /// Builds a tar of `paths` and streams it into the mirror through the host's `extract` role.
    private func tarUp(_ host: BuildHost, os: HostOS, root: String, slug: String, projectRoot: URL, paths: [String]) async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appending(path: "joiner-tar-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let list = work.appending(path: "files")
        try Data((paths.joined(separator: "\n") + "\n").utf8).write(to: list)
        let archive = work.appending(path: "send.tar")
        fm.createFile(atPath: archive.path, contents: nil)
        let out = try FileHandle(forWritingTo: archive)
        let made = try await RemoteCommand.run(["/usr/bin/tar", "-cf", "-", "-T", list.path], currentDirectory: projectRoot.standardizedFileURL.path,
                                               stdout: out, timeout: .seconds(1800))
        try? out.close()
        guard made.exitCode == 0 else { throw BuildHostError("Packing the project failed: " + String(made.stderrText.suffix(400))) }
        let inv = HostScripts.invocation(os, .extract, [root, slug])
        let argv = try transport.shellArgv(host, commandLine: inv.commandLine)
        let r = try await RemoteCommand.run(argv, input: HostScripts.input(inv, body: .file(archive)), timeout: .seconds(1800))
        if Task.isCancelled { throw CancellationError() }
        guard r.exitCode == 0 else {
            throw BuildHostError("Copying the project to \(host.name) failed (tar \(r.exitCode)): " + String(r.stderrText.suffix(600)))
        }
    }

    private func finishSync(_ host: BuildHost, os: HostOS, root: String, slug: String, deletes: [String], manifest: Data) async throws {
        for chunk in ProjectMirror.chunks(deletes).ifEmpty([[]]) {
            let inv = HostScripts.invocation(os, .finishSync, [root, slug] + chunk)
            let argv = try transport.shellArgv(host, commandLine: inv.commandLine)
            let f = try await RemoteCommand.run(argv, input: HostScripts.input(inv, body: .data(manifest)), timeout: .seconds(120))
            guard f.exitCode == 0 else { throw BuildHostError("Cleaning up the mirror on \(host.name) failed: " + String(f.stderrText.suffix(400))) }
        }
    }

    func pullBack(_ host: BuildHost, os: HostOS, root: String, slug: String, projectRoot: URL, paths: [String]) async throws -> [String] {
        let fm = FileManager.default
        let base = projectRoot.standardizedFileURL
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: base, create: true)
        defer { try? fm.removeItem(at: work) }
        let tar = work.appending(path: "pull.tar")
        fm.createFile(atPath: tar.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tar)
        let inv = HostScripts.invocation(os, .pull, [root, slug] + paths)
        let argv = try transport.shellArgv(host, commandLine: inv.commandLine)
        let r = try await RemoteCommand.run(argv, input: HostScripts.input(inv, body: .none), stdout: handle, timeout: .seconds(1800))
        try? handle.close()
        guard r.exitCode == 0 else { throw BuildHostError(r.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).ifEmpty("tar exited with \(r.exitCode)")) }
        let out = work.appending(path: "x")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let x = try await RemoteCommand.run(["/usr/bin/tar", "-xf", tar.path, "-C", out.path], timeout: .seconds(600))
        guard x.exitCode == 0 else { throw BuildHostError("Unpacking failed: " + x.stderrText.suffix(400)) }
        var done: [String] = []
        for p in paths {
            let src = out.appending(path: p)
            let dst = base.appending(path: p)
            guard Self.isInside(dst.deletingLastPathComponent(), root: base) else {
                throw BuildHostError("\(p) leads outside the project through a link; not copied.")
            }
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard Self.isInside(dst.deletingLastPathComponent(), root: base) else {
                throw BuildHostError("\(p) leads outside the project through a link; not copied.")
            }
            if (try? dst.checkResourceIsReachable()) == true || Self.isSymlink(dst) { try fm.removeItem(at: dst) }
            try fm.moveItem(at: src, to: dst)
            done.append(p)
        }
        return done
    }

    static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// True when `dir`, with links resolved as far as it exists, is `root` or inside it.
    static func isInside(_ dir: URL, root: URL) -> Bool {
        let r = root.resolvingSymlinksInPath().standardizedFileURL.path
        var probe = dir.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" {
            tail.insert(probe.lastPathComponent, at: 0)
            probe = probe.deletingLastPathComponent()
        }
        let resolved = tail.reduce(probe.resolvingSymlinksInPath()) { $0.appending(path: $1) }.standardizedFileURL.path
        return resolved == r || resolved.hasPrefix(r + "/")
    }
}

/// Waits for a holder's marker line (the lock, a remote simulator), or for it to exit first.
final class LockGate: Sendable {
    private let marker: String
    /// `marker` alone on a line, or followed by a tab and details (`line`).
    init(marker: String = RemoteScripts.lockedMarker) { self.marker = marker }
    /// The marker's whole line, once it came.
    var line: String? { state.withLock { $0.line } }
    enum Outcome: Sendable { case locked, ended(RemoteCommand.Result) }
    private struct State { var buffer = ""; var line: String?; var outcome: Outcome?; var waiter: CheckedContinuation<Outcome, Never>? }
    private let state = Mutex(State())

    func feed(_ chunk: Data) {
        resolve { s in
            s.buffer += String(decoding: chunk, as: UTF8.self)
            // Only whole lines: a marker with details may arrive in two pieces.
            for l in s.buffer.split(separator: "\n", omittingEmptySubsequences: false).dropLast() where l == marker || l.hasPrefix(marker + "\t") {
                s.line = String(l)
                return .locked
            }
            if s.buffer.count > 4096 { s.buffer = String(s.buffer.suffix(64)) }
            return nil
        }
    }

    func ended(_ r: RemoteCommand.Result) { resolve { _ in .ended(r) } }

    private func resolve(_ f: (inout State) -> Outcome?) {
        let w: (CheckedContinuation<Outcome, Never>, Outcome)? = state.withLock { s in
            guard s.outcome == nil, let o = f(&s) else { return nil }
            s.outcome = o
            let w = s.waiter
            s.waiter = nil
            return w.map { ($0, o) }
        }
        if let w { w.0.resume(returning: w.1) }
    }

    func wait() async -> Outcome {
        await withCheckedContinuation { (c: CheckedContinuation<Outcome, Never>) in
            let ready: Outcome? = state.withLock { s in
                if let o = s.outcome { return o }
                s.waiter = c
                return nil
            }
            if let ready { c.resume(returning: ready) }
        }
    }
}

fileprivate extension Array {
    func ifEmpty(_ fallback: [Element]) -> [Element] { isEmpty ? fallback : self }
}

fileprivate extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
