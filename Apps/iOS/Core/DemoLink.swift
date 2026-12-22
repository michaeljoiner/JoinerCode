import Foundation
import Observation
import Synchronization
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// In-memory daemon for demo mode and previews. Applies the commands the app sends the way the real
/// daemon would (answers resolve attention, new sessions appear, messages echo into the terminal).
final class DemoTransport: DaemonTransport, Sendable {
    private struct Box {
        var state: FullState
        var event: [UUID: AsyncStream<ServerEvent>.Continuation] = [:]
        var terminal: [UUID: (SessionID, AsyncStream<Data>.Continuation)] = [:]
        var extraTurns: [SessionID: [ReadableTurn]] = [:]
        var jobLogs: [String: String] = DemoData.remoteJobLogs()
        var watchedJobs: Set<String> = []
        var jobFeeds: Set<String> = []
    }
    private final class Hub: Sendable {
        private let mutex: Mutex<Box>
        init(_ state: FullState) { mutex = Mutex(Box(state: state)) }
        func withLock<R>(_ body: (inout Box) -> R) -> R { mutex.withLock { body(&$0) } }
    }
    private let box: Hub
    private let system: @Sendable (Date, Double) -> SystemSnapshot

    init(state: FullState = DemoData.fullState(),
         system: @escaping @Sendable (Date, Double) -> SystemSnapshot = { DemoData.systemSnapshot(at: $0, phase: $1) }) {
        box = Hub(state)
        self.system = system
    }

    func events() -> AsyncStream<ServerEvent> {
        AsyncStream { cont in
            let id = UUID()
            let snapshot = box.withLock { b -> FullState in b.event[id] = cont; return b.state }
            cont.yield(.welcome(wireVersion: JoinerWire.version, daemonVersion: "demo"))
            cont.yield(.snapshot(snapshot))
            cont.onTermination = { [box] _ in box.withLock { _ = $0.event.removeValue(forKey: id) } }
        }
    }

    func connectionStates() -> AsyncStream<Bool> {
        AsyncStream { $0.yield(true) }
    }

    func terminal(_ sessionID: SessionID) -> AsyncStream<Data> {
        AsyncStream { cont in
            let id = UUID()
            let text = box.withLock { b -> String in
                b.terminal[id] = (sessionID, cont)
                let s = b.state.sessions.first { $0.id == sessionID }
                return s.map(DemoData.terminalText(for:)) ?? ""
            }
            cont.yield(Data(text.utf8))
            cont.onTermination = { [box] _ in box.withLock { _ = $0.terminal.removeValue(forKey: id) } }
        }
    }

    func publishSystem(phase: Double) {
        emit(.system(system(.now, phase)))
    }

    func send(_ envelope: CommandEnvelope) async throws {
        var payload: String?
        var ok = true
        var error: String?
        switch envelope.command {
        case .answer(let attentionID, let version, let optionID, let text):
            let a = box.withLock { $0.state.attention.first { $0.id == attentionID } }
            if let a, a.version == version {
                box.withLock { $0.state.attention.removeAll { $0.id == attentionID } }
                emit(.attentionResolved(id: attentionID, by: .ios))
                let label = a.options.first { $0.id == optionID }?.label ?? text ?? ""
                update(a.sessionID) { $0.state = .working; $0.activity = "Continuing after: \(label)" }
                echo(a.sessionID, "> \(label)")
            } else { ok = false; error = "That request was already handled." }
        case .readableTurns(let sid, let after):
            let page = box.withLock { ReadableDemo.page(for: $0.state.sessions.first { $0.id == sid }, extra: $0.extraTurns[sid] ?? [], after: after) }
            payload = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
        case .subagentTurns(_, let aid, let after):
            let all = ReadableDemo.subagentTurns(aid)
            var start = 0
            if let after, let i = all.firstIndex(where: { $0.id == after }) { start = i }
            let page = ReadableTurnsPage(available: true, turns: Array(all[start...]), cursor: all.last?.id)
            payload = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
        case .message(let sid, let text):
            echo(sid, "> \(text)")
            if let harness = box.withLock({ $0.state.sessions.first { $0.id == sid }?.harnessID }), ReadableDemo.supports(harness) {
                addTurn(sid, ReadableTurn(id: "\(sid)-m\(UUID().uuidString.prefix(6))", kind: .owner, text: text))
                Task { [self] in
                    try? await Task.sleep(for: .seconds(1.2))
                    addTurn(sid, ReadableTurn(id: "\(sid)-r\(UUID().uuidString.prefix(6))", kind: .agent,
                                              text: "Got it. I'll pick that up next."))
                }
            }
        case .newSession(let req):
            let id = "s-" + UUID().uuidString.prefix(6).lowercased()
            let cwd = box.withLock { $0.state.projects.first { $0.id == req.projectID }?.rootPath } ?? "~"
            var s = Session(id: id, projectID: req.projectID, harnessID: req.harnessID, accountID: req.accountID,
                            title: req.title ?? String((req.initialPrompt ?? "New agent").prefix(28)), cwd: cwd,
                            state: .working, activity: "Starting")
            s.canResumeConversation = true
            s.role = req.role
            box.withLock { $0.state.sessions.append(s) }
            emit(.sessionUpserted(s))
            payload = "{\"sessionID\":\"\(id)\"}"
        case .stopSession(let id):
            update(id) { $0.state = .exited; $0.endReason = .stopped; $0.activity = nil }
        case .resumeSession(let id), .restartSession(let id, _):
            update(id) { $0.state = .working; $0.endReason = nil; $0.activity = "Resumed"; $0.runs = ($0.runs ?? 1) + 1 }
        case .renameSession(let id, let title):
            update(id) { $0.title = title }
        case .listPages:
            payload = (try? JoinerWire.encoder.encode(DemoData.pages())).map { String(decoding: $0, as: UTF8.self) }
        case .readPage(_, let version):
            let page = FilePreview(path: "report.html", kind: .html, mediaType: "text/html",
                                   text: version == 1 ? DemoData.pageHTMLv1 : DemoData.pageHTML)
            payload = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
        case .resolveLink(_, let tap):
            let target = DemoLinks.resolve(tap)
            payload = target.flatMap { try? JoinerWire.encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? "null"
        case .listLinks:
            payload = (try? JoinerWire.encoder.encode(DemoLinks.list())).map { String(decoding: $0, as: UTF8.self) }
        case .listLinkedFolder(_, let path):
            payload = (try? JoinerWire.encoder.encode(DemoLinks.folder(path))).map { String(decoding: $0, as: UTF8.self) }
        case .readLinked(_, let request):
            payload = (try? JoinerWire.encoder.encode(DemoLinks.read(request))).map { String(decoding: $0, as: UTF8.self) }
        case .buildHosts:
            let hosts = box.withLock { $0.state.buildHosts ?? [] }
            payload = (try? JoinerWire.encoder.encode(hosts)).map { String(decoding: $0, as: UTF8.self) }
        case .remoteJobs(let limit):
            let jobs = box.withLock { Array(($0.state.remoteJobs ?? []).prefix(limit ?? 100)) }
            payload = (try? JoinerWire.encoder.encode(jobs)).map { String(decoding: $0, as: UTF8.self) }
        case .remoteJobLog(let jobID, let fromByte):
            let chunk = box.withLock { b -> RemoteJobLogChunk? in
                guard let job = b.state.remoteJobs?.first(where: { $0.id == jobID }) else { return nil }
                let bytes = Array((b.jobLogs[jobID] ?? "").utf8)
                let from = min(max(fromByte ?? 0, 0), bytes.count)
                return RemoteJobLogChunk(text: String(decoding: bytes[from...], as: UTF8.self), nextByte: bytes.count,
                                         done: job.phase.isFinished)
            }
            if let chunk {
                payload = (try? JoinerWire.encoder.encode(chunk)).map { String(decoding: $0, as: UTF8.self) }
            } else { ok = false; error = "No such job." }
        case .watchRemoteJob(let jobID, let on):
            let startFeed = box.withLock { b -> Bool in
                if on { b.watchedJobs.insert(jobID) } else { b.watchedJobs.remove(jobID) }
                guard on, !b.jobFeeds.contains(jobID),
                      b.state.remoteJobs?.first(where: { $0.id == jobID })?.phase.isFinished == false else { return false }
                b.jobFeeds.insert(jobID)
                return true
            }
            if startFeed { feedDemoJob(jobID) }
        case .cancelRemoteJob(let jobID):
            if let job = finishJob(jobID, phase: .cancelled, line: "Cancelled from the iPhone.") {
                emit(.remoteJobUpserted(job: job))
            } else { ok = false; error = "That job has already finished." }
        default:
            break
        }
        emit(.reply(requestID: envelope.requestID, ok: ok, error: error, payloadJSON: payload))
    }

    /// A watched running demo job prints a few more lines, then passes. Bounded: it ends on its own.
    private func feedDemoJob(_ jobID: String) {
        Task { [self] in
            for line in DemoData.moreTestLines {
                try? await Task.sleep(for: .seconds(1.5))
                let watched = box.withLock { b -> Bool in
                    guard b.state.remoteJobs?.first(where: { $0.id == jobID })?.phase.isFinished == false else { return false }
                    b.jobLogs[jobID, default: ""] += line + "\n"
                    return b.watchedJobs.contains(jobID)
                }
                guard box.withLock({ $0.state.remoteJobs?.first { $0.id == jobID }?.phase.isFinished == false }) else { return }
                if watched { emit(.remoteJobOutput(jobID: jobID, data: Data((line + "\n").utf8).base64EncodedString())) }
            }
            if let job = finishJob(jobID, phase: .succeeded, line: "** TEST SUCCEEDED **") {
                emit(.remoteJobUpserted(job: job))
            }
            box.withLock { _ = $0.jobFeeds.remove(jobID) }
        }
    }

    /// Ends a running demo job and frees its build computer. Nil when it had already finished.
    private func finishJob(_ jobID: String, phase: RemoteJob.Phase, line: String) -> RemoteJob? {
        let result = box.withLock { b -> (RemoteJob, [BuildHostState])? in
            guard var jobs = b.state.remoteJobs, let i = jobs.firstIndex(where: { $0.id == jobID }), !jobs[i].phase.isFinished else { return nil }
            jobs[i].phase = phase
            jobs[i].endedAt = .now
            jobs[i].exitCode = phase == .succeeded ? 0 : nil
            jobs[i].tail = line
            b.state.remoteJobs = jobs
            b.jobLogs[jobID, default: ""] += line + "\n"
            var hosts = b.state.buildHosts ?? []
            for h in hosts.indices where hosts[h].activeJobID == jobID {
                hosts[h].activeJobID = nil
                hosts[h].health?.busyWith = nil
                hosts[h].health?.busySince = nil
            }
            b.state.buildHosts = hosts
            return (jobs[i], hosts)
        }
        guard let (job, hosts) = result else { return nil }
        emit(.buildHosts(hosts: hosts))
        return job
    }

    private func addTurn(_ sid: SessionID, _ turn: ReadableTurn) {
        box.withLock { $0.extraTurns[sid, default: []].append(turn) }
        emit(.turnsChanged(sessionID: sid))
    }

    private func update(_ id: SessionID, _ change: (inout Session) -> Void) {
        let updated = box.withLock { b -> Session? in
            guard let i = b.state.sessions.firstIndex(where: { $0.id == id }) else { return nil }
            change(&b.state.sessions[i])
            b.state.sessions[i].updatedAt = .now
            return b.state.sessions[i]
        }
        if let updated { emit(.sessionUpserted(updated)) }
    }

    private func echo(_ sessionID: SessionID, _ line: String) {
        let conts = box.withLock { $0.terminal.values.filter { $0.0 == sessionID }.map(\.1) }
        let data = Data(("\r\n\u{1b}[1m\(line)\u{1b}[0m\r\n").utf8)
        for c in conts { c.yield(data) }
    }

    private func emit(_ event: ServerEvent) {
        let conts = box.withLock { Array($0.event.values) }
        for c in conts { c.yield(event) }
    }
}

@MainActor
@Observable
final class DemoLink: MacLink {
    let store: ClientStore
    private(set) var roundTripMS: Int?
    private(set) var isReachable = false
    let macName: String
    let address: String
    @ObservationIgnored private let transport: DemoTransport
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(name: String = "Mac mini", address: String = "mac-mini.demo.ts.net", roundTripMS: Int = 24,
         transport: DemoTransport = DemoTransport()) {
        macName = name
        self.address = address
        self.roundTripMS = roundTripMS
        self.transport = transport
        store = ClientStore(transport: transport, liveFieldsPerSession: true)
    }

    func connect() {
        guard !isReachable else { return }
        store.start(client: .ios, version: "demo")
        isReachable = true
        ticker?.cancel()
        ticker = Task { [transport] in
            var phase = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                phase += 5
                transport.publishSystem(phase: phase)
            }
        }
    }

    func disconnect() {
        ticker?.cancel(); ticker = nil
        isReachable = false
    }

    func terminal(_ sessionID: SessionID) -> AsyncStream<Data> { transport.terminal(sessionID) }
    func registerPush(token: Data) async throws {}
}

/// Two computers without pairing: the Mac mini from the mockups and a Windows PC, so every screen
/// that pages between computers can be checked in the simulator. `-demoOneComputer` keeps only the Mac.
@MainActor
final class DemoBackend: AppBackend {
    struct Pending: PendingPairing {
        let code = "482190"
        let id: String
        func result() async throws -> String { try await Task.sleep(for: .seconds(2.5)); return id }
    }
    struct Flow: PairingFlow {
        let id: String
        func start(qr: String, deviceName: String) async throws -> PendingPairing { Pending(id: id) }
    }

    static let macID = "demo-mac-mini"
    static let pcID = "demo-studio-pc"

    private var list: PairedComputerList
    let migratedFromSingleRecord = false
    /// Scanning any code in the demo "pairs" the Mac again, which shows an update rather than a duplicate.
    var pairing: PairingFlow { Flow(id: Self.macID) }

    init(oneComputer: Bool = ProcessInfo.processInfo.arguments.contains("-demoOneComputer")) {
        var list = PairedComputerList()
        list.upsert(Self.record(id: Self.macID, name: "Mac mini", seed: 1), keyAccount: "demo", platform: "mac")
        if !oneComputer {
            list.upsert(Self.record(id: Self.pcID, name: "Studio PC", seed: 2), keyAccount: "demo", platform: "windows")
        }
        self.list = list
    }

    private static func record(id: String, name: String, seed: UInt8) -> PairedMac {
        PairedMac(id: id, name: name, macPublicKey: Data(repeating: seed, count: 32), hosts: ["\(id).demo.ts.net"], port: 7651,
                  deviceID: "demo-device-\(seed)", pushKey: Data(repeating: seed, count: 32))
    }

    func loadComputers() -> PairedComputerList { list }
    func saveComputers(_ list: PairedComputerList) { self.list = list }

    func makeLink(for computer: PairedComputer) -> MacLink {
        if computer.id == Self.pcID {
            return DemoLink(name: computer.mac.name, address: "studio-pc.demo.ts.net", roundTripMS: 31,
                            transport: DemoTransport(state: DemoData.pcState(), system: { DemoData.pcSystemSnapshot(at: $0, phase: $1) }))
        }
        return DemoLink(name: computer.mac.name)
    }

    func forgetKey(of computer: PairedComputer) {}
}

/// Answers for the link commands in demo mode: one page with a picture, a folder, a web address.
enum DemoLinks {
    static let root = "/Users/demo/Code/app/out"

    static func resolve(_ tap: LinkTap) -> LinkTarget? {
        let text = tap.address ?? (tap.rows.indices.contains(tap.row) ? tap.rows[tap.row] : "")
        if text.contains("localhost") { return LinkTarget(kind: .local, url: "http://localhost:3000/") }
        if text.contains("http") { return LinkTarget(kind: .web, url: "https://example.com/docs") }
        if text.contains("html") || text.localizedCaseInsensitiveContains("screenshots") {
            return LinkTarget(kind: .file, path: root + "/index.html", title: "Review all screenshots", preview: .html)
        }
        if text.contains("out/") || text.contains("folder") { return LinkTarget(kind: .folder, path: root) }
        return nil
    }

    static func list() -> [AgentLink] {
        [AgentLink(target: LinkTarget(kind: .file, path: root + "/index.html", title: "Review all screenshots", preview: .html), at: .now.addingTimeInterval(-300)),
         AgentLink(target: LinkTarget(kind: .local, url: "http://localhost:3000/"), at: .now.addingTimeInterval(-3600)),
         AgentLink(target: LinkTarget(kind: .folder, path: root), at: .now.addingTimeInterval(-7200)),
         AgentLink(target: LinkTarget(kind: .web, url: "https://example.com/docs", title: "Docs"), at: .now.addingTimeInterval(-86400))]
    }

    static func folder(_ path: String) -> LinkedFolder {
        LinkedFolder(path: path, entries: [
            .init(name: "img", path: path + "/img", isFolder: true, size: 0, modified: .now),
            .init(name: "index.html", path: path + "/index.html", isFolder: false, size: 412, modified: .now, kind: .html),
            .init(name: "notes.md", path: path + "/notes.md", isFolder: false, size: 96, modified: .now, kind: .markdown)])
    }

    static func read(_ r: LinkedRequest) -> LinkedData {
        let page = "<!doctype html><meta name=viewport content=\"width=device-width\"><body style=\"font:17px -apple-system;padding:24px\"><h2>Demo page</h2><p>Loaded on demand from the computer.</p><p><a href=\"notes.md\">Notes</a></p>"
        let body: Data
        let type: String
        if r.address.hasSuffix(".html") || r.address.hasSuffix("/") { body = Data(page.utf8); type = "text/html; charset=utf-8" }
        else if r.address.hasSuffix(".md") { body = Data("# Notes\n\nA demo note.".utf8); type = "text/markdown; charset=utf-8" }
        else { return LinkedData(status: 404, mediaType: "text/plain", data: "", offset: 0, total: 0) }
        let start = min(r.offset, body.count)
        let part = body[start..<min(body.count, start + r.length)]
        return LinkedData(status: 200, mediaType: type, data: part.base64EncodedString(), offset: start, total: body.count)
    }
}
