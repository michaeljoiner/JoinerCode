import Foundation
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// The gateway's single subscription to the daemon. It numbers the events phones get (one sequence per
/// gateway run), keeps the last few thousand for replay after a reconnect, routes command replies, and
/// feeds the push notifier. It connects only while a phone is attached, push is set up, or for a short
/// linger after the last phone leaves; otherwise the daemon sees no extra subscriber. With no phone
/// attached it tells the daemon it is hidden, so the daemon's system and memory ticks don't run all
/// day just for push.
actor EventHub {
    private let socket: URL
    private let capacity: Int
    private let linger: Duration
    private let log: @Sendable (String) -> Void
    let runID = UUID().uuidString

    private var transport: UnixSocketTransport?
    private var consumer: Task<Void, Never>?
    private var lingerTask: Task<Void, Never>?
    private var links: [UUID: Link] = [:]
    private var pushWanted = false
    private var ring: ReplayRing
    private var nextSeq: UInt64 = 1
    /// Oldest sequence number still in the ring. Always at least 1.
    private var ringFloor: UInt64 = 1
    /// When the last phone left. Within `linger` of it events are still kept for a quick resume;
    /// after that (or before any phone came) a push-only subscription only feeds the notifier.
    private var lastLinkLeft: ContinuousClock.Instant?
    private var replyHandler: (@Sendable (ServerEvent) -> Void)?
    private var pushSink: AsyncStream<ServerEvent>.Continuation?
    /// Features from the newest welcome the daemon sent this gateway. Nil until one arrives; kept across reconnects.
    private(set) var daemonFeatures: [String]?

    init(socket: URL, capacity: Int, linger: Duration, log: @escaping @Sendable (String) -> Void) {
        self.socket = socket; self.capacity = capacity; self.linger = linger; self.log = log
        ring = ReplayRing(capacity: capacity)
    }

    func setReplyHandler(_ h: @escaping @Sendable (ServerEvent) -> Void) { replyHandler = h }
    func setPushSink(_ s: AsyncStream<ServerEvent>.Continuation?) { pushSink = s }

    var isActive: Bool { transport != nil }

    func setPushWanted(_ on: Bool) {
        pushWanted = on
        reconcile()
    }

    // MARK: Links

    /// Registers a phone: welcome first, then either the missed events or a fresh snapshot.
    func subscribe(_ link: Link, resume: RemoteResume?) {
        lingerTask?.cancel(); lingerTask = nil
        activate(forPhone: true)
        // `seq` comes from the phone: compare only, never add to it (UInt64.max + 1 traps).
        let resumed = transport != nil && (resume.map { Self.canResume($0, runID: runID, floor: ringFloor, next: nextSeq) } ?? false)
        link.enqueue(.welcome(RemoteWelcome(runID: runID, resumed: resumed, readOnly: link.readOnly, features: daemonFeatures)))
        if resumed {
            for frame in ring.frames(after: resume?.seq ?? 0, legacy: link.compatibility.needsRewrite) { link.enqueue(frame: frame) }
        } else {
            link.setAwaitingSnapshot(true)
            requestSnapshot()
        }
        links[link.id] = link
        transport?.setLive(true)
    }

    /// True when every event after `resume.seq` is still in the ring. The floor is at least 1.
    static func canResume(_ resume: RemoteResume, runID: String, floor: UInt64, next: UInt64) -> Bool {
        resume.runID == runID && resume.seq < next && resume.seq >= floor - 1
    }

    func unsubscribe(_ link: Link) {
        links[link.id] = nil
        if links.isEmpty {
            transport?.setLive(false)
            lastLinkLeft = .now
        }
        reconcile()
    }

    func send(_ envelope: CommandEnvelope) async throws {
        activate()
        guard let transport else { throw RemoteError.notConnected }
        try await transport.send(envelope)
    }

    // MARK: Daemon connection

    private func requestSnapshot() {
        guard let transport else { return }
        Task { try? await transport.send(CommandEnvelope(requestID: "gw-hello-\(UUID().uuidString)",
                                                         command: .hello(ClientHello(client: .ios, clientVersion: "gateway")))) }
    }

    /// - Parameter forPhone: a phone is about to attach, so connect as visible.
    private func activate(forPhone: Bool = false) {
        guard transport == nil else { return }
        let t = UnixSocketTransport(socketURL: socket, client: .ios, clientVersion: "gateway", live: forPhone || !links.isEmpty)
        transport = t
        let stream = t.events()
        consumer = Task { [weak self] in
            for await e in stream { await self?.ingest(e) }
        }
    }

    private func reconcile() {
        if links.isEmpty, !pushWanted {
            guard transport != nil, lingerTask == nil else { return }
            lingerTask = Task { [linger] in
                try? await Task.sleep(for: linger)
                if !Task.isCancelled { self.deactivate() }
            }
        } else {
            lingerTask?.cancel(); lingerTask = nil
            if pushWanted { activate() }
        }
    }

    private func deactivate() {
        guard links.isEmpty, !pushWanted else { return }
        lingerTask = nil
        consumer?.cancel(); consumer = nil
        transport?.stop(); transport = nil
        ring.removeAll()
        nextSeq += 1
        ringFloor = nextSeq
    }

    func shutdown() {
        lingerTask?.cancel(); lingerTask = nil
        consumer?.cancel(); consumer = nil
        transport?.stop(); transport = nil
        for l in links.values { l.close() }
        links.removeAll()
    }

    private var withinLinger: Bool {
        guard let left = lastLinkLeft else { return false }
        return ContinuousClock.now - left < linger
    }

    private func ingest(_ event: ServerEvent) {
        if case .reply = event { replyHandler?(event); return }
        if case .welcome(_, _, let features) = event {
            // Phones never see the daemon's welcome, but they get its features: a second welcome on each
            // open link (builds that don't expect one ignore it), and every later welcome carries them.
            daemonFeatures = features
            for link in links.values {
                link.enqueue(.welcome(RemoteWelcome(runID: runID, resumed: true, readOnly: link.readOnly, features: features)))
            }
        }
        if case .snapshot = event {} else if AllowList.hidden(event) { return }
        let clean = AllowList.sanitize(event)
        pushSink?.yield(clean)
        let seq = nextSeq
        nextSeq += 1
        if links.isEmpty, !withinLinger {
            // Push only: nobody will read the frame, so don't encode or keep it. The sequence still
            // moves and the floor goes past it, so a phone that comes back can't resume over the gap.
            if ring.count > 0 { ring.removeAll() }
            ringFloor = nextSeq + 1
            return
        }
        guard let data = try? RemoteFrame.message(.event(seq: seq, event: clean)).encode() else { return }
        // Older phone builds get states they can decode (same sequence number, so replay stays exact).
        let legacy = ClientCompatibility.legacy(clean).flatMap { try? RemoteFrame.message(.event(seq: seq, event: $0)).encode() }
        var isSystem = false
        if case .system = clean { isSystem = true }
        var isSnapshot = false
        if case .snapshot = clean { isSnapshot = true }
        ring.record(seq: seq, data: data, legacy: legacy, isSystem: isSystem, isSnapshot: isSnapshot)
        ringFloor = max(ringFloor, ring.floor(next: nextSeq))
        for link in links.values {
            if link.isAwaitingSnapshot {
                guard isSnapshot else { continue }
                link.setAwaitingSnapshot(false)
            }
            link.enqueue(frame: link.compatibility.needsRewrite ? legacy ?? data : data)
        }
    }
}
