import Foundation
import JoinerAppDev
import JoinerDaemonKit
import JoinerProtocol
import JoinerSystem
import Synchronization

/// The daemon's build Macs (`BuildHostService`) and the heavy-job gate's offer to use one. Installed by
/// `ToolRouterFactory.make` for the real daemon; tests and routers without one see no build Macs.
public enum BuildHosts {
    private static let current = Mutex<BuildHostService?>(nil)
    /// Session and command of each offer made, so running the same command again waits here instead.
    private static let offered = Mutex<[String: Date]>([:])
    static let offerMemory: TimeInterval = 20 * 60

    /// False while a test uses these build Macs for its own tools only, so builds in other tests aren't sent there.
    private static let offers = Mutex(true)
    /// The build Macs the heavy-job gate may offer and agents are told about.
    static var offerable: BuildHostService? { offers.withLock { $0 } ? service : nil }

    public static func install(_ s: BuildHostService?, offersBuilds: Bool = true) {
        offers.withLock { $0 = offersBuilds }
        current.withLock { $0 = s }
        let sims = s.map { RemoteSims(service: $0) }
        remote.withLock { $0 = s.flatMap { s in sims.map { (s, $0, AgentMoves(service: s)) } } }
        installSimView(sims)
        ComputeHub.install(s.map { BuildCompute(service: $0) })
    }
    /// The Mac app's live view of simulators on other Macs.
    private static func installSimView(_ sims: RemoteSims?) {
        guard let sims else { RemoteSimHub.install(nil); return }
        RemoteSimHub.install { text in
            guard let ref = RemoteSimRef(text) else { throw BuildHostError("\(text) is not a simulator on another Mac.") }
            return records(try await sims.frames(ref, session: nil))
        }
        Task {
            await sims.observe { running in
                RemoteSimHub.publish(running.map {
                    DeviceLease(id: $0.ref.description, platform: .ios, name: $0.name, holderSessionID: $0.session, since: $0.since, simMode: $0.mode)
                })
            }
        }
    }

    /// Frames one at a time: the next is asked for once the viewer has all of the last one, so the credits on
    /// the other Mac run out when nobody is reading here.
    static func records(_ frames: RemoteSimFrames) -> AsyncStream<ScreencastRecord> {
        let (stream, out) = AsyncStream<ScreencastRecord>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pump = Task {
            let (acks, acked) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            var taken = acks.makeAsyncIterator()
            while !Task.isCancelled, let f = await frames.next() {
                out.yield(ScreencastRecord(data: f, ack: { acked.yield() }))
                guard await taken.next() != nil else { break }
            }
            frames.close()
            out.finish()
        }
        out.onTermination = { _ in pump.cancel(); frames.close() }
        return stream
    }

    static var service: BuildHostService? { current.withLock { $0 } }
    /// Simulators on other Macs and agent moves, for the installed service.
    private static let remote = Mutex<(BuildHostService, RemoteSims, AgentMoves)?>(nil)
    static var sims: RemoteSims? { remote.withLock { $0?.1 } }
    static var moves: AgentMoves? { remote.withLock { $0?.2 } }

    /// Heavy-job kinds a build Mac can take: Swift and Xcode builds and tests, and generic build tools.
    /// Archives, Gradle, encodes and local models stay here.
    static func remoteKind(_ kind: HeavyJobKind) -> Bool { [.swiftBuild, .xcodebuild, .gradle, .other].contains(kind) }

    /// Cheap check before anything waits on a probe: a service, an enabled host, a kind that can go.
    static func mayOffer(_ kind: HeavyJobKind, service: BuildHostService? = BuildHosts.offerable) -> Bool {
        guard remoteKind(kind), let s = service else { return false }
        return s.hosts().contains(where: \.enabled)
    }

    /// The gate's reply when `command` would wait here and a build Mac is free. Nil when none is free, the
    /// command has to stay here, or this session was already offered it (the rerun means "wait here").
    static func offer(command: String, kind: HeavyJobKind, session: SessionID, why: String, now: Date = Date(),
                      service: BuildHostService? = BuildHosts.offerable) async -> String? {
        guard mayOffer(kind, service: service), let s = service else { return nil }
        // A project set to build here only never gets an offer.
        if ComputeHub.routing(forSession: session).mode == .local { return nil }
        let key = "\(session)\u{1}\(command)"
        let seen = offered.withLock { o -> Bool in
            o = o.filter { now.timeIntervalSince($0.value) < offerMemory }
            return o[key] != nil
        }
        guard !seen, BuildHostRouting.staysLocalReason(command) == nil,
              let free = await s.freeHost(command: command),
              let text = BuildHostRouting.offer(command: command, host: free.host, health: free.health, why: why) else { return nil }
        offered.withLock { $0[key] = now }
        await s.reserve(free.host.name)
        return text
    }

    /// The project's own choice (`prefer`, `always`): the gate's reply sending the command to a build
    /// computer now, whether or not the slot here is busy. Nil for `local` and `offer` projects, when no
    /// computer fits, and when this session already got it (the rerun means "run here").
    static func routed(command: String, kind: HeavyJobKind, session: SessionID, now: Date = Date(),
                       service: BuildHostService? = BuildHosts.offerable) async -> String? {
        guard mayOffer(kind, service: service), let s = service else { return nil }
        let routing = ComputeHub.routing(forSession: session)
        guard routing.mode == .prefer || routing.mode == .always else { return nil }
        var candidates: [(host: BuildHost, health: BuildHostHealth)] = []
        for h in s.hosts() where h.enabled {
            let health = await s.health(of: h, maxAge: BuildHostService.freshFor)
            candidates.append((h, health))
        }
        guard case .sendTo(let name, let waits) = BuildHostRouting.verdict(routing: routing, command: command, candidates: candidates),
              let pick = candidates.first(where: { $0.host.name == name }) else { return nil }
        let key = "\(session)\u{1}\(command)"
        let seen = offered.withLock { o -> Bool in
            o = o.filter { now.timeIntervalSince($0.value) < offerMemory }
            if o[key] != nil { return true }
            o[key] = now
            return false
        }
        guard !seen else { return nil }
        if !waits { await s.reserve(pick.host.name) }
        return BuildHostRouting.routedOffer(command: command, host: pick.host, health: pick.health,
                                            always: routing.mode == .always, waits: waits)
    }

    /// A line for heavy_job_begin's queued reply, when a build Mac is free. Only a label is known here, not
    /// the command, so only a Mac is named: it can take any build a project in JoinerCode runs, where a
    /// Windows or Linux computer can't take an Xcode one.
    static func queuedNote(service: BuildHostService? = BuildHosts.service) async -> String? {
        guard let s = service, s.hosts().contains(where: \.enabled),
              let free = await s.freeHost(command: "xcodebuild build") else { return nil }
        return BuildHostRouting.queuedNote(host: free.host, health: free.health)
    }

    static func forgetOffers() { offered.withLock { $0 = [:] } }
}

extension JoinerToolRouter {
    func dispatchBuildHosts(name: String, args a: ToolArgs, session: SessionID?) async throws -> ToolOutput? {
        switch name {
        case "build_hosts": return try await buildHostsTool(a)
        case "remote_run": return try await remoteRun(a, session)
        case "remote_sims": return try await remoteSimsTool(a)
        case "agent_move": return try await agentMoveTool(a, session)
        default: return nil
        }
    }

    static let noBuildHosts = "No build Macs are set up. The owner adds one in Settings > Resources > Build Macs, or with `joiner remote add NAME HOST`."

    func buildHostsTool(_ a: ToolArgs) async throws -> ToolOutput {
        guard let s = BuildHosts.service else { return .text(Self.noBuildHosts) }
        let refresh = try a.bool("refresh", default: false)
        var hosts = s.hosts()
        if let only = try a.optString("host"), !only.isEmpty {
            hosts = hosts.filter { $0.name.caseInsensitiveCompare(only) == .orderedSame }
            if hosts.isEmpty { return .fail("No build Mac named \(only).") }
        }
        var rows: [(BuildHost, BuildHostHealth?)] = []
        await withTaskGroup(of: (Int, BuildHostHealth?).self) { g in
            for (i, h) in hosts.enumerated() {
                g.addTask {
                    // A turned-off host is only probed when asked for by name or with refresh.
                    guard h.enabled || refresh else { return (i, await s.cachedHealth(h.name)) }
                    return (i, await s.health(of: h, maxAge: refresh ? 0 : BuildHostService.freshFor))
                }
            }
            var got: [Int: BuildHostHealth?] = [:]
            for await (i, h) in g { got[i] = h }
            rows = hosts.enumerated().map { ($1, got[$0] ?? nil) }
        }
        if try a.bool("json", default: false) {
            struct Row: Encodable { var host: BuildHost; var health: BuildHostHealth? }
            let data = try JoinerWire.encoder.encode(rows.map { Row(host: $0.0, health: $0.1) })
            return .text(String(decoding: data, as: UTF8.self))
        }
        guard !rows.isEmpty else { return .text(Self.noBuildHosts) }
        let lines = rows.map { host, health -> String in
            var s = "\(host.name) (\(host.address))" + (host.enabled ? "" : " [turned off]") + ": "
            s += health.map { $0.summary + ($0.blockers.isEmpty || !$0.reachable ? "" : "; not used now: " + $0.blockers.joined(separator: ", ")) } ?? "not checked"
            if let w = health?.warnings, !w.isEmpty { s += ". Note: " + w.joined(separator: "; ") }
            return s
        }
        return .text(lines.joined(separator: "\n")
                     + "\nRun a build or test on one with \"$JOINER_CLI\" remote run [--host NAME] [--pull PATH] -- '<command>' or the remote_run tool.")
    }

    func remoteRun(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        guard let s = BuildHosts.service else { return .fail(Self.noBuildHosts) }
        let command: RemoteRunRequest.Command
        if a.has("argv") {
            let argv = try a.stringArray("argv")
            guard !argv.isEmpty else { throw ToolError("argv is empty.") }
            command = .argv(argv)
        } else {
            let line = try a.string("command")
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolError("command is empty.") }
            command = .shell(line)
        }
        let pull = a.has("pull") ? try a.stringArray("pull") : []
        let secs = min(4 * 3600, max(10, try a.int("timeoutSeconds", default: 7200)))

        // The project: the folder the caller is in (its git root), else the session's working folder.
        let sessionRoot = projectRoot(session)
        var cwd: URL?
        if let c = try a.optString("cwd"), !c.isEmpty {
            if c.hasPrefix("/") { cwd = URL(fileURLWithPath: c) } else if let r = sessionRoot { cwd = URL(fileURLWithPath: r).appending(path: c) }
            else { throw ToolError("cwd must be an absolute path.") }
        }
        guard let start = cwd ?? sessionRoot.map({ URL(fileURLWithPath: $0) }) else {
            throw ToolError("remote_run needs a project folder: pass cwd.")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: start.path, isDirectory: &isDir), isDir.boolValue else {
            throw ToolError("\(start.path) is not a folder.")
        }
        let root = await Self.gitRoot(of: start) ?? start
        let sub = ProjectMirror.subfolder(of: start, in: root) ?? "."

        let out = try a.optString("stdoutFile").map(Self.openStreamFile)
        let err = try a.optString("stderrFile").map(Self.openStreamFile)
        defer { try? out?.close(); try? err?.close() }
        let tail = TailBuffer()
        let who = session.flatMap { SessionNames.name($0) }
        var req = RemoteRunRequest(host: try a.optString("host").flatMap { $0.isEmpty ? nil : $0 }, projectRoot: root, subfolder: sub,
                                   command: command, pull: pull, timeout: .seconds(secs))
        if let session, let ctx = ComputeHub.context(forSession: session) {
            req.projectID = ctx.projectID; req.sessionID = session; req.sessionTitle = ctx.title
        }
        if let who { req.label = String((req.label.prefix(70) + " (" + who + ")").prefix(120)) }
        let result: RemoteRunResult
        do {
            result = try await s.run(req) { chunk, isStdout in
                tail.append(chunk)
                let h = isStdout ? out : err
                try? h?.write(contentsOf: chunk)
            }
        } catch let e as BuildHostError {
            try? err?.write(contentsOf: Data(("joiner remote: " + e.message + "\n").utf8))
            return ToolOutput(ok: false, blocks: [.text("exit 255: \(e.message)")],
                              structuredJSON: #"{"exitCode":255}"#)
        }
        var head = "exit \(result.exitCode) on \(result.host) after \(Int(result.seconds)) s (synced \(result.copiedFiles) files"
        if result.deletedFiles > 0 { head += ", removed \(result.deletedFiles)" }
        head += ")"
        if !result.pulled.isEmpty { head += ". Copied back: " + result.pulled.joined(separator: ", ") }
        if !result.problems.isEmpty { head += ". " + result.problems.joined(separator: "; ") }
        let shown = out == nil ? "\n--- output (last lines) ---\n" + tail.lastLines(120) : ""
        let structured: [String: Any] = ["exitCode": Int(result.exitCode), "host": result.host, "seconds": Int(result.seconds),
                                         "pulled": result.pulled, "timedOut": result.timedOut]
        var o = ToolOutput.structured(head + shown, structured)
        o.ok = result.exitCode == 0
        return o
    }

    /// The repository root `dir` is in, or nil outside git.
    static func gitRoot(of dir: URL) async -> URL? {
        guard let r = try? await RemoteCommand.run(["/usr/bin/git", "-C", dir.path, "rev-parse", "--show-toplevel"], timeout: .seconds(15)),
              r.exitCode == 0 else { return nil }
        let p = r.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : URL(fileURLWithPath: p)
    }

    /// A file `joiner remote run` made for live output: an absolute path to an empty `joiner-remote-*` file
    /// of this user, opened for appending without following links. Nothing else can be written to.
    static func openStreamFile(_ path: String) throws -> FileHandle {
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).lastPathComponent.hasPrefix("joiner-remote-") else {
            throw ToolError("Output files must be the joiner CLI's own temporary files.")
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ToolError("Can't open \(path) for output.") }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), st.st_size == 0 else {
            close(fd)
            throw ToolError("\(path) is not a regular file of yours.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// The last 64 KB of a run's merged output, for the tool result.
final class TailBuffer: Sendable {
    private let data = Mutex(Data())
    func append(_ d: Data) {
        data.withLock { b in
            b.append(d)
            if b.count > 64 * 1024 { b.removeFirst(b.count - 64 * 1024) }
        }
    }
    func lastLines(_ n: Int) -> String {
        let text = String(decoding: data.withLock { $0 }, as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(n).joined(separator: "\n")
    }
}
