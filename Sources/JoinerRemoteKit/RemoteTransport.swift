import Foundation
import Network
import CryptoKit
import JoinerProtocol
import JoinerCore

/// State the public wrapper and the connection actor both touch.
private final class Shared: Sendable {
    let events = Fanout<ServerEvent>()
    let states = Fanout<Bool>()
    let connected = Locked<Bool>(false)
    let rtt = Locked<Duration?>(nil)
    let unauthorized = Locked<Bool>(false)
    let revocations = Fanout<Bool>()
    let attachFailures = Fanout<RemoteAttachFailure>()
    let attachments = Locked<[String: [UUID: AsyncStream<Data>.Continuation]]>([:])
    let readOnly = Locked<Bool>(false)
    let readOnlyChanges = Fanout<Bool>()
    /// The daemon's features from the last welcome that carried them (`RemoteWelcome.features`).
    let features = Locked<[String]?>(nil)
    let featureChanges = Fanout<[String]>()

    func setConnected(_ up: Bool) {
        let changed = connected.withLock { c -> Bool in let was = c; c = up; return was != up }
        if changed { states.yield(up) }
    }

    func setNotPaired(_ on: Bool) {
        let changed = unauthorized.withLock { c -> Bool in let was = c; c = on; return was != on }
        if changed { revocations.yield(on) }
    }

    func setReadOnly(_ on: Bool) {
        let changed = readOnly.withLock { c -> Bool in let was = c; c = on; return was != on }
        if changed { readOnlyChanges.yield(on) }
    }

    /// Older gateways send no features: nil leaves the last known set alone.
    func setFeatures(_ list: [String]?) {
        guard let list else { return }
        let changed = features.withLock { f -> Bool in let was = f; f = list; return was != list }
        if changed { featureChanges.yield(list) }
    }
}

/// `DaemonTransport` over the secure channel to a paired Mac. Reconnects by itself: each host in
/// order, exponential backoff with jitter capped at 8 seconds, reset when the network path changes or
/// the app returns to the foreground. A silent link is detected with a ping deadline instead of waiting
/// for TCP to notice, and a dial that never returns is abandoned.
public final class RemoteTransport: DaemonTransport, Sendable {
    private let shared = Shared()
    private let core: Core

    public init(mac: PairedMac, keys: DeviceKeyStore, appVersion: String = "0", dialer: any RemoteDialer = DirectDialer()) {
        core = Core(mac: mac, keys: keys, appVersion: appVersion, dialer: dialer, shared: shared)
    }

    public func start() { Task { await core.start() } }

    public func stop() {
        Task { await core.stop() }
    }

    /// Keepalive pings run only while the app is in the foreground and connected.
    public func setForeground(_ foreground: Bool) { Task { await core.setForeground(foreground) } }

    /// Something suggests the link may have gone stale or a retry is now worthwhile (app returned to
    /// the foreground, the embedded node came up). Probes a live link; retries a down one at once.
    public func nudge() { Task { await core.nudge() } }

    public func send(_ envelope: CommandEnvelope) async throws {
        await core.start()
        try await core.send(.command(envelope))
    }

    public func events() -> AsyncStream<ServerEvent> {
        start()
        return shared.events.stream()
    }

    public func connectionStates() -> AsyncStream<Bool> {
        start()
        return shared.states.stream(initial: shared.connected.withLock { $0 })
    }

    public var roundTripTime: Duration? { shared.rtt.withLock { $0 } }

    /// True once the Mac itself said it doesn't know this device (revoked, or paired with another
    /// install). Timeouts and dropped connections never set it. The transport then stops redialing
    /// until `nudge()` or the next foreground; the app should offer "Re-pair this Mac".
    public var likelyRevoked: Bool { shared.unauthorized.withLock { $0 } }

    /// `likelyRevoked` now and on every change.
    public func revocationStates() -> AsyncStream<Bool> {
        shared.revocations.stream(initial: shared.unauthorized.withLock { $0 })
    }

    /// The Mac made this device watch-only (`RemoteWelcome.readOnly`, from the last welcome): it
    /// refuses everything that acts on an agent, terminal keys included. False until a Mac says so.
    public var readOnly: Bool { shared.readOnly.withLock { $0 } }

    /// `readOnly` now and on every change, for the app to publish (hide the key bar, the composer).
    public func readOnlyStates() -> AsyncStream<Bool> {
        shared.readOnlyChanges.stream(initial: shared.readOnly.withLock { $0 })
    }

    /// The daemon's features (`DaemonFeature`) as the gateway reports them, now if known and on every
    /// change. Gateways that predate `RemoteWelcome.features` never yield.
    public func featureLists() -> AsyncStream<[String]> {
        shared.featureChanges.stream(initial: shared.features.withLock { $0 })
    }

    /// Attach refusals from the Mac (for example "limit" when too many terminals are open). The
    /// session's `attach` stream also ends.
    public func attachFailures() -> AsyncStream<RemoteAttachFailure> {
        shared.attachFailures.stream()
    }

    /// The session's screen: the Mac's saved output first, then live bytes. Ends when the consumer
    /// stops iterating. After a reconnect the stream gets a terminal reset (ESC c) and the replay again.
    public func attach(sessionID: SessionID) -> AsyncStream<Data> {
        start()
        let shared = shared, core = core
        return AsyncStream { cont in
            let id = UUID()
            let first = shared.attachments.withLock { d -> Bool in
                let was = d[sessionID]?.isEmpty ?? true
                d[sessionID, default: [:]][id] = cont
                return was
            }
            // A later viewer of a session already streaming has no screen yet: it needs the replay too.
            Task { await core.syncAttach(sessionID, replay: !first) }
            cont.onTermination = { _ in
                let last = shared.attachments.withLock { d -> Bool in
                    d[sessionID]?[id] = nil
                    if d[sessionID]?.isEmpty == true { d[sessionID] = nil; return true }
                    return false
                }
                if last { Task { await core.syncAttach(sessionID, replay: false) } }
            }
        }
    }

    public func registerPush(token: Data, environment: String) async throws {
        try await core.send(.registerPush(token: token, environment: environment))
    }
}

private actor Core {
    /// Seconds between keepalive pings while the app is in the foreground. Cellular radios and DERP
    /// relays add seconds of latency, so the pace is relaxed and the dead-link deadline is generous.
    static let pingInterval: Duration = .seconds(15)
    static let pingTimeout: Duration = .seconds(10)
    /// Deadline for the probe sent when the app returns to the foreground or the network path changes.
    static let probeTimeout: Duration = .seconds(8)
    static let dialTimeout: Duration = .seconds(10)
    /// A keepalive ping is skipped when a frame arrived this recently (the link is plainly alive)...
    static let quietWindow: Duration = .seconds(15)
    /// ...but one still goes out at least this often, since the Mac closes a link that sends nothing
    /// for two minutes.
    static let maxPingGap: Duration = .seconds(60)
    /// After the Mac said this device isn't paired, wait this long (or for a nudge) before trying again.
    static let notPairedPause: Double = 3600
    /// Back from the background after at least this long: redial instead of probing the old link. The
    /// last keepalive can be up to `maxPingGap` old when the app leaves, so the Mac's two minute cutoff
    /// may already have passed by about a minute.
    static let staleAfterBackground: Duration = .seconds(45)

    let mac: PairedMac
    let keys: DeviceKeyStore
    let appVersion: String
    let dialer: any RemoteDialer
    let shared: Shared

    private var runTask: Task<Void, Never>?
    private var attemptTask: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var pathSignature: String?
    private var sleeper: Task<Void, Never>?
    private var channel: SecureChannel?
    private var backoff = ReconnectBackoff()
    private var kicked = false
    private var refusedAsNotPaired = false
    private var runID: String?
    private var lastSeq: UInt64 = 0
    private var foreground = false
    private var pingTask: Task<Void, Never>?
    private var pingSent: [UInt64: ContinuousClock.Instant] = [:]
    private var pingCounter: UInt64 = 0
    private var welcomed = false
    private var welcomedAt: ContinuousClock.Instant?
    private var liveness = LinkLiveness()
    private var watchdog: Task<Void, Never>?
    private var lastInbound: ContinuousClock.Instant?
    private var lastPing: ContinuousClock.Instant?
    /// When the app last went to the background, while it stays there.
    private var backgroundedAt: ContinuousClock.Instant?

    init(mac: PairedMac, keys: DeviceKeyStore, appVersion: String, dialer: any RemoteDialer, shared: Shared) {
        self.mac = mac; self.keys = keys; self.appVersion = appVersion; self.dialer = dialer; self.shared = shared
    }

    func start() {
        guard runTask == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let signature = Self.signature(path)
            Task { await self?.pathChanged(signature, usable: path.status == .satisfied) }
        }
        m.start(queue: NetConnection.queue)
        monitor = m
        runTask = Task { await self.run() }
    }

    func stop() {
        runTask?.cancel(); runTask = nil
        attemptTask?.cancel(); attemptTask = nil
        sleeper?.cancel()
        monitor?.cancel(); monitor = nil
        pathSignature = nil
        pingTask?.cancel(); pingTask = nil
        watchdog?.cancel(); watchdog = nil
        channel?.close(); channel = nil
        shared.setConnected(false)
    }

    /// Status plus the set of interface types: a change means the radio or Wi-Fi network changed, not
    /// just a routine re-evaluation of the same path.
    private static func signature(_ path: NWPath) -> String {
        let kinds = path.availableInterfaces.map { "\($0.type)" }.sorted().joined(separator: ",")
        return "\(path.status)|\(kinds)|\(path.isExpensive)"
    }

    func pathChanged(_ signature: String, usable: Bool) {
        let changed = pathSignature != nil && pathSignature != signature
        pathSignature = signature
        guard changed, usable else { return }
        nudge()
    }

    /// A live link gets a short-deadline probe (the old socket is often dead after a network change
    /// or a suspension and would otherwise stay "connected" until TCP gives up). A down link retries now.
    func nudge() {
        if channel != nil {
            probe(timeout: Self.probeTimeout)
        } else {
            backoff.reset()
            kicked = true
            sleeper?.cancel()
            // A dial or handshake started on the old network will not finish; start over.
            if !welcomed { attemptTask?.cancel() }
        }
    }

    func setForeground(_ on: Bool) {
        let was = foreground
        foreground = on
        if on {
            let away = backgroundedAt.map { ContinuousClock.now - $0 }
            backgroundedAt = nil
            // A suspended app sends nothing and the Mac closes a link that is silent for two minutes, so
            // after a longer stay in the background the old link is almost always gone. Probing it first
            // held every screen for the probe's 8 seconds before the redial even started: redial now.
            if !was, let away, away >= Self.staleAfterBackground, let ch = channel {
                backoff.reset()
                kicked = true
                ch.close()
                return
            }
            startPinging()
            if !was { nudge() }
        } else {
            if was { backgroundedAt = .now }
            pingTask?.cancel(); pingTask = nil
        }
    }

    func send(_ message: RemoteMessage) async throws {
        guard let channel else { throw RemoteError.notConnected }
        try await channel.send(.message(message))
    }

    /// Sessions the Mac was last told to stream on the current connection.
    private var attachedOnMac: Set<String> = []

    /// Brings the Mac in line with who is watching `sessionID` now. The calls come from unordered tasks
    /// (leaving a terminal and opening it again fire a detach and an attach together), so this reads the
    /// current viewers instead of trusting the order: the Mac ignores an attach for a session it already
    /// streams, and a detach arriving after it used to leave the new viewer with a blank screen.
    /// `replay` restarts a live stream so a new viewer gets the screen again.
    func syncAttach(_ sessionID: String, replay: Bool) async {
        var replay = replay
        // The state is recorded before each send and read again after it, since another call may have
        // run while this one waited.
        while channel != nil {   // without one, the next connection attaches every watched session
            let watched = shared.attachments.withLock { !($0[sessionID]?.isEmpty ?? true) }
            let streaming = attachedOnMac.contains(sessionID)
            if watched, streaming, replay {
                replay = false
                attachedOnMac.remove(sessionID)
                yieldTerminal(sessionID, Data([0x1b, 0x63]))   // the replay repaints from a reset screen
                try? await send(.detach(sessionID: sessionID))
            } else if watched, !streaming {
                replay = false
                attachedOnMac.insert(sessionID)
                try? await send(.attach(sessionID: sessionID))
            } else if !watched, streaming {
                attachedOnMac.remove(sessionID)
                try? await send(.detach(sessionID: sessionID))
            } else {
                return
            }
        }
    }

    // MARK: Connection loop

    private func run() async {
        while !Task.isCancelled {
            welcomed = false
            kicked = false
            welcomedAt = nil
            refusedAsNotPaired = false
            let attempt = Task { await self.attemptHosts() }
            attemptTask = attempt
            await attempt.value
            attemptTask = nil
            if Task.isCancelled { break }
            if let at = welcomedAt {
                backoff.sessionEnded(lasted: seconds(ContinuousClock.now - at))
            } else if !kicked {
                backoff.failed()
            }
            if kicked { continue }
            // Redialing a Mac that said "not paired" changes nothing; a nudge (foreground, network
            // change) still retries at once.
            await pause(seconds: refusedAsNotPaired ? Self.notPairedPause : backoff.delay())
        }
    }

    private func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// Dials the hosts together (the last good one first, the others a beat apart), keeps the first
    /// that completes the handshake, then runs that session to its end.
    private func attemptHosts() async {
        let key: Curve25519.KeyAgreement.PrivateKey
        do { key = try keys.loadOrCreateDeviceKey() } catch { return }
        let hosts = HostRace.ordered(mac.hosts, lastGood: HostRace.lastGood(macID: mac.id))
        let dialer = dialer, port = mac.port, macKey = mac.macPublicKey
        let won = await raceStaggered(hosts, release: { (ch: SecureChannel) in ch.close() }) { host in
            let conn = try await withHardTimeout(Self.dialTimeout, late: { $0.cancel() }) {
                try await dialer.connect(host: host, port: port, timeout: Self.dialTimeout)
            }
            do {
                return try await SecureChannel.connect(conn, mode: .normal, staticKey: key, macPublicKey: macKey)
            } catch {
                // A failed handshake is a slow or unreachable Mac as often as a refusal; it says
                // nothing about revocation. Only the Mac's explicit "not paired" does.
                conn.cancel()
                throw error
            }
        }
        guard let won else { return }
        HostRace.remember(won.item, macID: mac.id)
        welcomed = false
        do {
            try await session(won.value)
        } catch RemoteError.notPaired {
            refusedAsNotPaired = true
            shared.setNotPaired(true)
        } catch {
            // the run loop backs off and dials again
        }
    }

    private func pause(seconds: Double) async {
        let t = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(seconds)) }
        sleeper = t
        await t.value
        sleeper = nil
    }

    /// Runs one connection until it ends (by throwing, or when cancelled).
    private func session(_ ch: SecureChannel) async throws {
        let resume = runID.map { RemoteResume(runID: $0, seq: lastSeq) }
        let guardTask = Task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { ch.close() }
        }
        try await ch.send(.message(.hello(RemoteHello(appVersion: appVersion, resume: resume, accepts: [RemoteHello.deflate]))))
        let first = try await ch.receiveFrame()
        guardTask.cancel()
        if case .message(.error(let reason)) = first, reason == RemoteMessage.notPairedReason {
            ch.close()
            throw RemoteError.notPaired
        }
        guard case .message(.welcome(let w)) = first else { ch.close(); throw RemoteError.badFrame }
        shared.setNotPaired(false)
        shared.setReadOnly(w.readOnly)
        shared.setFeatures(w.features)
        lastPing = nil
        lastInbound = .now
        if !w.resumed || runID != w.runID { lastSeq = 0 }
        runID = w.runID
        channel = ch
        welcomed = true
        welcomedAt = ContinuousClock.now
        liveness = LinkLiveness()
        shared.setConnected(true)
        let attached = shared.attachments.withLock { Array($0.keys) }
        attachedOnMac = Set(attached)
        for sid in attached {
            yieldTerminal(sid, Data([0x1b, 0x63]))
            try? await ch.send(.message(.attach(sessionID: sid)))
        }
        if foreground { startPinging() }
        defer {
            pingTask?.cancel(); pingTask = nil
            watchdog?.cancel(); watchdog = nil
            pingSent.removeAll()
            attachedOnMac.removeAll()
            channel = nil
            ch.close()
            shared.setConnected(false)
        }
        while !Task.isCancelled {
            // A channel error (decryption, framing, a closed socket) ends the connection. A message
            // this build can't decode (a newer Mac's event, say) is skipped, and its sequence number
            // still counts, so the resume after a reconnect doesn't send it again.
            let received = try await ch.receive()
            liveness.inbound()
            lastInbound = .now
            guard let data = try? RemoteFrame.unpacked(received) else { continue }
            let frame: RemoteFrame
            do {
                frame = try RemoteFrame.decode(data)
            } catch {
                if let seq = RemoteFrame.peekEventSeq(data), seq > lastSeq { lastSeq = seq }
                continue
            }
            switch frame {
            case .message(let m): handle(m)
            case .terminal(let sid, let bytes): yieldTerminal(sid, bytes)
            }
        }
    }

    private func handle(_ m: RemoteMessage) {
        switch m {
        case .event(let seq, let event):
            if seq != 0 {
                guard seq > lastSeq else { return }
                lastSeq = seq
            }
            shared.events.yield(event)
        case .pong(let id):
            if let t = pingSent.removeValue(forKey: id) { shared.rtt.withLock { $0 = ContinuousClock.now - t } }
        case .attachFailed(let sid, let reason):
            attachedOnMac.remove(sid)
            let conts = shared.attachments.withLock { d -> [AsyncStream<Data>.Continuation] in
                let c = Array(d[sid]?.values ?? [:].values); d[sid] = nil; return c
            }
            for c in conts { c.finish() }
            shared.attachFailures.yield(RemoteAttachFailure(sessionID: sid, reason: reason))
        case .welcome(let w):
            // A second welcome on an open link: the Mac changed what this device may do.
            shared.setReadOnly(w.readOnly)
            shared.setFeatures(w.features)
        default:
            break
        }
    }

    private func yieldTerminal(_ sid: String, _ bytes: Data) {
        let conts = shared.attachments.withLock { Array($0[sid]?.values ?? [:].values) }
        for c in conts { c.yield(bytes) }
    }

    // MARK: Keepalive

    private func startPinging() {
        guard pingTask == nil, channel != nil else { return }
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.keepalive()
                try? await Task.sleep(for: Self.pingInterval)
            }
        }
    }

    /// A periodic ping, skipped while frames are arriving anyway (each one is a radio wake on cellular).
    private func keepalive() {
        let now = ContinuousClock.now
        if let inbound = lastInbound, now - inbound < Self.quietWindow,
           let ping = lastPing, now - ping < Self.maxPingGap { return }
        probe(timeout: Self.pingTimeout)
    }

    /// Sends a ping and arms the dead-link watchdog: if nothing at all arrives before the deadline,
    /// the connection is closed and the run loop reconnects.
    private func probe(timeout: Duration) {
        guard let ch = channel else { return }
        pingCounter += 1
        let id = pingCounter
        pingSent[id] = ContinuousClock.now
        lastPing = .now
        liveness.probeSent(at: .now, timeout: timeout)
        armWatchdog()
        Task { try? await ch.send(.message(.ping(id: id))) }
    }

    private func armWatchdog() {
        guard watchdog == nil, let deadline = liveness.deadline else { return }
        watchdog = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if !Task.isCancelled { await self?.watchdogFired() }
        }
    }

    private func watchdogFired() {
        watchdog = nil
        // A big reply still arriving holds the pong behind it, and counts as inbound only once whole:
        // records that came in after the probe went out say the link is alive, so it isn't cut (and the
        // reply lost). The watch goes on from the newest record: if records stop, the link is closed a
        // ping timeout later. Records from before the probe prove nothing (a socket gone silent since).
        if liveness.isDead(at: .now), let at = channel?.lastRecordAt, let sent = lastPing, at > sent,
           ContinuousClock.now - at < Self.pingTimeout {
            liveness.inbound()
            liveness.probeSent(at: at, timeout: Self.pingTimeout)
            armWatchdog()
            return
        }
        if liveness.isDead(at: .now) {
            channel?.close()
        } else {
            armWatchdog()
        }
    }
}
