import Foundation
import Synchronization
import JoinerProtocol

/// A simulator on another Mac, written `<host>/<udid>` wherever a tool takes a udid.
public struct RemoteSimRef: Sendable, Hashable, CustomStringConvertible {
    public var host: String
    public var udid: String
    public var description: String { host + "/" + udid }

    func on(_ host: String) -> RemoteSimRef { var r = self; r.host = host; return r }

    /// Nil for a plain udid. The udid part must look like one: it becomes a folder name on the host.
    public init?(_ s: String) {
        let parts = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, UUID(uuidString: String(parts[1])) != nil else { return nil }
        host = String(parts[0]); udid = String(parts[1]).uppercased()
    }
}

/// Simulators JoinerCode runs on the owner's other Macs, one held ssh session each (`simhold`). The host
/// decides whether it has room; this side remembers who booted what and shuts it down when that agent ends
/// or leaves it unused.
public actor RemoteSims {
    public struct Info: Sendable, Equatable {
        public var ref: RemoteSimRef
        public var name: String
        /// `slim` or `stock`.
        public var mode: String
        public var session: SessionID?
        public var since: Date
    }

    public struct HostList: Sendable {
        public var host: BuildHost
        public var memoryGB = 0
        public var hasSimslim = false, hasAXe = false
        public var sims: SimctlList?
        public var problem: String?
    }

    private struct Held {
        var info: Info, holder: RemoteCommand, lastUse: Date, idle: Task<Void, Never>?
        /// Open live views. While there is one the simulator isn't idle.
        var viewers: [UUID: RemoteSimFrames] = [:]
    }

    public nonisolated let service: BuildHostService
    private var held: [RemoteSimRef: Held] = [:]
    private var changed: (@Sendable ([Info]) -> Void)?
    private var booting: Set<RemoteSimRef> = []
    private let idleAfter: TimeInterval

    public init(service: BuildHostService, idleAfter: TimeInterval = 15 * 60) {
        self.service = service; self.idleAfter = idleAfter
    }

    nonisolated func mac(_ name: String) throws -> BuildHost {
        guard let h = service.hosts().first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw BuildHostError("No build Mac named \(name).")
        }
        guard h.enabled else { throw BuildHostError("\(h.name) is turned off in Settings.") }
        guard HostOS(h) == .mac else { throw BuildHostError("\(h.name) is a \(HostOS(h).displayName); simulators need a Mac.") }
        return h
    }

    nonisolated func argv(_ h: BuildHost, _ role: HostRole, _ args: [String]) throws -> [String] {
        if ShellQuote.unsendable(args) != nil { throw BuildHostError("An argument contains a NUL character.") }
        return try service.transport.shellArgv(h, commandLine: HostScripts.invocation(.mac, role, [h.resolvedRemoteRoot] + args).commandLine)
    }

    static func said(_ r: RemoteCommand.Result) -> String {
        let lines = r.stderrText.split(whereSeparator: \.isNewline).map { $0.hasPrefix("joiner remote: ") ? $0.dropFirst(15) : $0 }
        if let last = lines.last { return String(last) }
        return BuildHostService.sshProblem(r.stderrText, exit: r.exitCode, os: .mac)
    }

    // MARK: Listing

    public func list(host: String?) async throws -> [HostList] {
        let hosts = try host.map { [try mac($0)] } ?? service.hosts().filter { $0.enabled && HostOS($0) == .mac }
        return await withTaskGroup(of: (Int, HostList).self) { g in
            for (i, h) in hosts.enumerated() { g.addTask { (i, await self.listOne(h)) } }
            var out: [Int: HostList] = [:]
            for await (i, l) in g { out[i] = l }
            return hosts.indices.compactMap { out[$0] }
        }
    }

    private nonisolated func listOne(_ h: BuildHost) async -> HostList {
        var l = HostList(host: h)
        do {
            let r = try await RemoteCommand.run(try argv(h, .simlist, []), timeout: .seconds(45), tailLimit: 16 << 20)
            guard r.exitCode == 0, let nl = r.stdoutTail.firstIndex(of: 10) else { l.problem = Self.said(r); return l }
            for w in String(decoding: r.stdoutTail[..<nl], as: UTF8.self).split(separator: " ") {
                let kv = w.split(separator: "=")
                guard kv.count == 2 else { continue }
                switch kv[0] {
                case "mem": l.memoryGB = Int(kv[1]) ?? 0
                case "slim": l.hasSimslim = kv[1] == "1"
                case "axe": l.hasAXe = kv[1] == "1"
                default: break
                }
            }
            l.sims = try SimctlList.parse(Data(r.stdoutTail[r.stdoutTail.index(after: nl)...]))
        } catch { l.problem = "\(error)" }
        return l
    }

    /// Calls `change` with what is running, now and on every boot and shutdown.
    public func observe(_ change: @escaping @Sendable ([Info]) -> Void) { changed = change; change(running()) }

    public func running() -> [Info] { held.values.map(\.info).sorted { $0.since < $1.since } }

    // MARK: Boot and shutdown

    public func boot(_ wanted: RemoteSimRef, session: SessionID?, label: String, mode: String? = nil, keep: [String] = [],
                     timeout: Duration = .seconds(230)) async throws -> Info {
        let h = try mac(wanted.host)
        let ref = wanted.on(h.name)
        if let have = held[ref] {
            try checkOwner(have.info, session)
            return have.info
        }
        guard keep.allSatisfy({ $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") } }) else {
            throw BuildHostError("keep takes simslim category names.")
        }
        guard booting.insert(ref).inserted else { throw BuildHostError("\(ref) is already starting.") }
        defer { booting.remove(ref) }
        let gate = LockGate(marker: RemoteSimScripts.readyMarker)
        let c = try RemoteCommand(try argv(h, .simhold, [ref.udid, label, mode == "stock" ? "stock" : "slim", keep.joined(separator: ","), h.name]),
                                  input: .holdOpen) { chunk, isStdout in if isStdout { gate.feed(chunk) } }
        let watcher = Task { gate.ended(await c.wait()) }
        let timer = Task { try? await Task.sleep(for: timeout); if !Task.isCancelled { c.cancel(grace: .seconds(30)) } }
        // The holder shuts the simulator down once its stdin closes, so it gets time to.
        let outcome = await withTaskCancellationHandler { await gate.wait() } onCancel: { c.cancel(grace: .seconds(30)) }
        timer.cancel()
        if Task.isCancelled { c.cancel(grace: .seconds(30)); throw CancellationError() }
        guard case .locked = outcome else {
            guard case .ended(let r) = outcome else { throw BuildHostError("\(ref) did not start.") }
            watcher.cancel()
            throw BuildHostError(r.cancelled ? "\(ref) did not boot in time." : Self.said(r) + ".")
        }
        let parts = (gate.line ?? "").split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        let info = Info(ref: ref, name: parts.count > 2 ? parts[2] : ref.udid, mode: parts.count > 1 ? parts[1] : "stock", session: session, since: Date())
        held[ref] = Held(info: info, holder: c, lastUse: Date(), idle: nil)
        armIdle(ref)
        changed?(running())
        // The connection or that Mac went away: forget it.
        Task { _ = await c.wait(); self.lost(ref, c) }
        return info
    }

    private func lost(_ ref: RemoteSimRef, _ c: RemoteCommand) {
        guard let h = held[ref], h.holder === c else { return }
        held[ref] = nil
        gone(h)
    }

    private func gone(_ h: Held) {
        h.idle?.cancel()
        for v in h.viewers.values { v.close() }
        changed?(running())
    }

    private func checkOwner(_ i: Info, _ session: SessionID?) throws {
        // The Mac app (nil) may act on any.
        if let session, i.session != session { throw BuildHostError("\(i.name) (\(i.ref)) is held by another agent. Boot one of your own.") }
    }

    /// The simulator `session` may act on, marking it used.
    public func use(_ ref: RemoteSimRef, session: SessionID?) throws -> Info {
        var ref = ref
        ref.host = try mac(ref.host).name
        guard let h = held[ref] else { throw BuildHostError("\(ref) is not running. Boot it with sim_boot first.") }
        try checkOwner(h.info, session)
        held[ref]?.lastUse = Date()
        return h.info
    }

    public func shutdown(_ ref: RemoteSimRef, session: SessionID?) async throws {
        _ = try use(ref, session: session)
        var ref = ref
        ref.host = try mac(ref.host).name
        await end(ref)
    }

    private func end(_ ref: RemoteSimRef) async {
        guard let h = held.removeValue(forKey: ref) else { return }
        gone(h)
        h.holder.cancel(grace: .seconds(30))
        _ = await h.holder.wait(timeout: .seconds(35))
    }

    public func sessionEnded(_ session: SessionID) async {
        for r in held.filter({ $0.value.info.session == session }).map(\.key) { await end(r) }
    }

    /// One sleep to the deadline, then again only if it was used meanwhile.
    private func armIdle(_ ref: RemoteSimRef) {
        held[ref]?.idle = Task { [idleAfter] in
            var wait = idleAfter
            while wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return }
                wait = self.idleLeft(ref)
            }
            await self.endIdle(ref)
        }
    }
    private func idleLeft(_ ref: RemoteSimRef) -> TimeInterval {
        // The clock starts when the last viewer leaves, so while there is one a whole wait is left.
        held[ref].map { $0.viewers.isEmpty ? idleAfter - Date().timeIntervalSince($0.lastUse) : idleAfter } ?? 0
    }
    private func endIdle(_ ref: RemoteSimRef) async {
        held[ref]?.idle = nil   // it is the task running this
        await end(ref)
    }

    // MARK: Commands and frames

    /// Runs `simctl` and `axe` on the Mac that holds `ref`.
    public nonisolated func runner(for ref: RemoteSimRef) throws -> RemoteSimRunner {
        RemoteSimRunner(sims: self, host: try mac(ref.host), udid: ref.udid)
    }

    /// A live view of the screen. Input goes through `runner(for:)`, a separate ssh channel, so a tap never
    /// waits behind a frame. The simulator doesn't count as unused until the view is closed.
    public func frames(_ ref: RemoteSimRef, session: SessionID?) throws -> RemoteSimFrames {
        let i = try use(ref, session: session), id = UUID()
        let f = try RemoteSimFrames(argv: try argv(try mac(i.ref.host), .simframes, [i.ref.udid])) { [weak self] in
            Task { await self?.viewerLeft(i.ref, id) }
        }
        held[i.ref]?.viewers[id] = f
        return f
    }

    private func viewerLeft(_ ref: RemoteSimRef, _ id: UUID) {
        guard held[ref]?.viewers.removeValue(forKey: id) != nil else { return }
        held[ref]?.lastUse = Date()
    }
}

/// A `CommandRunner` that sends `xcrun simctl …` and `axe …` to another Mac, so `Simctl`, `SimulatorUI` and
/// `UIDriver` work there unchanged. Anything else is refused.
public struct RemoteSimRunner: CommandRunner {
    let sims: RemoteSims
    let host: BuildHost
    let udid: String

    public func run(_ spec: CommandSpec) async throws -> CommandResult {
        var args = spec.arguments
        let tool = (spec.executable as NSString).lastPathComponent
        guard tool == "axe" || (tool == "xcrun" && args.first == "simctl") else {
            throw AppDevError.invalid("\(tool) doesn't work on a simulator on another Mac")
        }
        let input: RemoteCommand.Input = spec.stdin.map { .data($0) } ?? .none
        if tool == "xcrun" {
            if args.count == 4, args[1] == "install", FileManager.default.fileExists(atPath: args[3]) {
                return try await install(app: args[3], timeout: spec.timeout ?? 180)
            }
            // The picture goes to a file there and comes back as output.
            if args.count > 3, args[1] == "io", args[3] == "screenshot", let last = args.last, last.hasPrefix("/") {
                args[args.count - 1] = RemoteSimScripts.outFile
            }
        }
        let env = spec.environment.filter { $0.key.hasPrefix("SIMCTL_CHILD_") }.map { $0.key + "=" + $0.value }.sorted()
        let argv = try sims.argv(host, .simtool, [udid] + env + [tool] + args)
        let r = try await RemoteCommand.run(argv, input: input, timeout: spec.timeout.map { .seconds($0 + 10) }, tailLimit: max(spec.outputLimit, 64 << 20))
        try Task.checkCancellation()
        if r.exitCode == 127, tool == "axe" {
            throw AppDevError.toolMissing(tool: "axe", installHint: "On \(host.name), " + SimulatorUI.installHint)
        }
        return CommandResult(exitCode: r.exitCode, stdout: r.stdoutTail, stderr: r.stderrTail, timedOut: r.cancelled)
    }

    /// Sends the app over as a tar, then installs it there.
    private func install(app: String, timeout: TimeInterval) async throws -> CommandResult {
        let url = URL(fileURLWithPath: app).standardizedFileURL
        let tar = FileManager.default.temporaryDirectory.appending(path: "joiner-app-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: tar) }
        FileManager.default.createFile(atPath: tar.path, contents: nil)
        let out = try FileHandle(forWritingTo: tar)
        let made = try await RemoteCommand.run(["/usr/bin/tar", "-cf", "-", "-C", url.deletingLastPathComponent().path, url.lastPathComponent],
                                               stdout: out, timeout: .seconds(300))
        try? out.close()
        guard made.exitCode == 0 else { return CommandResult(exitCode: made.exitCode, stderr: made.stderrTail) }
        let r = try await RemoteCommand.run(try sims.argv(host, .siminstall, [udid]), input: .scripted(prefix: Data(), body: .file(tar)),
                                            timeout: .seconds(timeout + 300))
        return CommandResult(exitCode: r.exitCode, stdout: r.stdoutTail, stderr: r.stderrTail, timedOut: r.cancelled)
    }

    public func start(_ spec: CommandSpec) async throws -> any RunningCommand {
        throw AppDevError.invalid("a simulator on another Mac can't run this in the background")
    }

    public func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: AppDevError.invalid("live output isn't available from a simulator on another Mac")) }
    }
}

/// JPEG frames from the `simframes` role. At most `window` are on their way; the newest that arrived is the
/// one `next()` returns, and only taking a frame asks for another. A viewer that stops looking stops the
/// captures.
public final class RemoteSimFrames: Sendable {
    public static let window = 2
    private struct State {
        var buffer = Data()
        var latest: Data?
        var asked = 0
        var ended = false
        var waiter: CheckedContinuation<Data?, Never>?
    }
    private let state = Mutex(State())
    private let command = Mutex<RemoteCommand?>(nil)
    /// Called once, when the stream is over for any reason.
    private let ended: @Sendable () -> Void

    init(argv: [String], ended: @escaping @Sendable () -> Void = {}) throws {
        self.ended = ended
        let c = try RemoteCommand(argv, input: .holdOpen, tailLimit: 4096) { [weak self] chunk, isStdout in
            if isStdout { self?.feed(chunk) }
        }
        command.withLock { $0 = c }
        Task { [weak self] in _ = await c.wait(); self?.finish() }
    }
    deinit { close() }

    /// The newest frame not seen yet, waiting for one if needed. Nil once the stream ended. One caller at a time.
    public func next() async -> Data? {
        let credits = state.withLock { s -> Int in
            // What is already here or coming counts against the window.
            let n = s.ended ? 0 : max(0, Self.window - s.asked - (s.latest == nil ? 0 : 1))
            s.asked += n
            return n
        }
        if credits > 0 { command.withLock { $0 }?.send(Data(String(repeating: "1\n", count: credits).utf8)) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
                let ready: Data?? = state.withLock { s in
                    if let l = s.latest { s.latest = nil; return .some(l) }
                    if s.ended || Task.isCancelled { return .some(nil) }
                    s.waiter = c
                    return nil
                }
                if let ready { c.resume(returning: ready) }
            }
        } onCancel: { close() }
    }

    public func close() {
        command.withLock { $0 }?.cancel(grace: .seconds(2))
        finish()
    }

    private func finish() {
        let (first, w) = state.withLock { s in
            let r = (!s.ended, s.waiter)
            s.ended = true; s.waiter = nil
            return r
        }
        w?.resume(returning: nil)
        if first { ended() }
    }

    func feed(_ chunk: Data) {
        let hit: (CheckedContinuation<Data?, Never>, Data)? = state.withLock { s in
            s.buffer.append(chunk)
            while let f = Self.takeFrame(&s.buffer) { s.latest = f; s.asked = max(0, s.asked - 1) }
            guard let w = s.waiter, let l = s.latest else { return nil }
            s.waiter = nil; s.latest = nil
            return (w, l)
        }
        if let hit { hit.0.resume(returning: hit.1) }
    }

    /// `F <bytes>\n` and that many bytes, once all of them are there.
    static func takeFrame(_ b: inout Data) -> Data? {
        guard let nl = b.firstIndex(of: 10), nl - b.startIndex <= 16 else { return nil }
        let head = String(decoding: b[b.startIndex..<nl], as: UTF8.self)
        guard head.hasPrefix("F "), let n = Int(head.dropFirst(2)), n > 0, n < 64 << 20 else { b.removeAll(); return nil }
        let from = b.index(after: nl)
        guard b.distance(from: from, to: b.endIndex) >= n else { return nil }
        let to = b.index(from, offsetBy: n)
        let f = Data(b[from..<to])
        b = Data(b[to...])
        return f
    }
}
