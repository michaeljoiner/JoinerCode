import Foundation
import Network
import CryptoKit
import JoinerProtocol
import JoinerCore
import JoinerDaemonKit
import JoinerRemoteKit

public enum GatewayError: Error, Sendable, CustomStringConvertible {
    case keyUnavailable(String)
    case notListening
    case pairingLocked(minutes: Int)
    case noSuchRequest
    case needsLogin
    case tailnetUnavailable(String)
    case noSuchDevice
    /// The change took effect but could not be written to disk; it is retried, and lost if the daemon
    /// restarts first.
    case saveFailed(String)

    public var description: String {
        switch self {
        case .keyUnavailable(let why): "The Mac's remote access key is unavailable: \(why)"
        case .notListening: "Could not open the remote access port."
        case .pairingLocked(let m): "Pairing is locked after repeated failures. Try again in \(m) minutes."
        case .noSuchRequest: "That pairing request is no longer open."
        case .needsLogin: "Sign in to Tailscale first on this page."
        case .tailnetUnavailable(let why): why
        case .noSuchDevice: "That device is no longer paired."
        case .saveFailed(let why): "The change applies now but could not be saved, so it may not survive a restart: \(why)"
        }
    }
}

/// Keys in the order they were added, for cheap expiry from the oldest end.
struct InsertionOrder {
    private var keys: [(key: String, at: Date)] = []
    private var head = 0

    var count: Int { keys.count - head }

    mutating func add(_ key: String, at: Date) { keys.append((key, at)) }

    /// Hands keys to `drop`, oldest first, while they are older than `cutoff` or more than `limit`
    /// remain. A key that `drop` no longer knows (already removed) costs nothing.
    mutating func expire(before cutoff: Date, limit: Int = .max, _ drop: (String) -> Void) {
        while head < keys.count, keys[head].at < cutoff || keys.count - head > limit {
            drop(keys[head].key)
            head += 1
        }
        if head >= 256, head * 2 >= keys.count { keys.removeFirst(head); head = 0 }
    }
}

/// The remote gateway. Implements the daemon's `RemoteControl` seam and owns the listeners, the
/// device table, pairing, and the per-phone proxy.
public actor Gateway: RemoteControl {
    nonisolated public var isAvailable: Bool { true }

    private struct Offer { var id = UUID(); var secret: Data; var expiresAt: Date }
    private struct Waiting { var slot: ResumeSlot<Bool>; var timeout: Task<Void, Never> }
    private struct Route { var linkID: UUID; var requestID: String; var seenKey: String; var at: Date }
    /// A phone request already handled, so a repeat (after a reconnect) isn't run twice. Only small
    /// answers are kept for replay; a read's reply is not kept, and a repeated read simply runs again.
    private struct Seen {
        enum Outcome { case done(ok: Bool, error: String?, payload: String?), runAgain }
        var at: Date
        var isRead: Bool
        var outcome: Outcome?
        var bytes: Int { if case .done(_, let e, let p)? = outcome { (e?.utf8.count ?? 0) + (p?.utf8.count ?? 0) } else { 0 } }
    }
    static let seenLifetime: TimeInterval = 300
    static let maxSeen = 2048
    static let maxSeenBytes = 1024 * 1024

    private let config: GatewayConfiguration
    private let hub: EventHub
    private var store: DeviceStore
    private var messageReceipts: MessageReceipts
    private var notifier: PushNotifier?
    private var key: Curve25519.KeyAgreement.PrivateKey?
    private var publish: (@Sendable (ServerEvent) -> Void)?
    private var listeners: [String: NWListener] = [:]
    private var port: UInt16
    private var tailnet: (any TailnetNode)?
    private var tailnetStatus = RemoteNetworkStatus(state: .failed, message: "Tailscale is not available.")
    private var settleWaiters: [UUID: ResumeSlot<Void>] = [:]
    private var started = false
    private var offer: Offer?
    /// Unproven pairing attempts per source address, and sources told to wait.
    private var pairingFailures: [String: [Date]] = [:]
    private var pairingBlocked: [String: Date] = [:]
    private var waiting: [String: Waiting] = [:]
    private var links: [UUID: Link] = [:]
    private var routes: [String: Route] = [:]
    private var routeOrder = InsertionOrder()
    private var seen: [String: Seen] = [:]
    private var seenOrder = InsertionOrder()
    private var seenBytes = 0
    private var routeCounter = 0
    private var unauthenticated = 0
    /// Connections counted in `unauthenticated` that haven't been released yet, with their source.
    private var unauthenticatedSlots: [UUID: (source: String, order: UInt64, net: any ByteStream)] = [:]
    private var slotOrder: UInt64 = 0
    private var unauthenticatedBySource: [String: Int] = [:]
    /// Keys revoked in this run. Refused even if the device table couldn't be saved.
    private var revokedKeys: Set<Data> = []
    private var saveRetry: Task<Void, Never>?
    private var saveFailures = 0
    /// Set once a phone pairs after a damaged device table was set aside: the notice has done its job.
    private var pairedSinceSetAside = false
    /// The device file problem in the last `.remoteNetwork` sent.
    private var publishedFileProblem: String?
    /// Stops the tailnet node once nothing needs it (no devices, no open offer).
    private var idleStop: Task<Void, Never>?
    private var pushTask: Task<Void, Never>?

    public init(configuration: GatewayConfiguration = GatewayConfiguration()) {
        // Built at daemon start, before any agent is spawned.
        EmbeddedTailnet.releaseGoTuning()
        config = configuration
        port = configuration.port
        store = DeviceStore(directory: configuration.directory)
        messageReceipts = MessageReceipts(directory: configuration.directory)
        hub = EventHub(socket: configuration.daemonSocket, capacity: configuration.ringCapacity,
                       linger: configuration.hubLinger, log: configuration.log)
    }

    /// Where device changes and pairing requests go (the daemon's `publishRemote`).
    public func bind(publish: @escaping @Sendable (ServerEvent) -> Void) {
        self.publish = publish
    }

    /// Starts listening when phones are already paired; otherwise waits for the first offer.
    public func start() async {
        guard !started else { return }
        started = true
        let notifier = PushNotifier(directory: config.directory, send: config.apnsSend, log: config.log,
                                    devices: { [weak self] in await self?.store.devices ?? [] },
                                    invalidToken: { [weak self] id in await self?.clearToken(id) },
                                    computerID: { [weak self] in await self?.computerID() })
        self.notifier = notifier
        let (stream, cont) = AsyncStream<ServerEvent>.makeStream()
        await hub.setPushSink(cont)
        await hub.setReplyHandler { [weak self] e in Task { await self?.routeReply(e) } }
        pushTask = Task { for await e in stream { await notifier.handle(e) } }
        reportStoreProblems()
        fileProblemMayHaveChanged()
        if store.loadError != nil { scheduleSaveRetry() }   // a passing read error: try reading again
        if !store.devices.isEmpty { await ensureListening(); ensureTailnet() }
        await refreshPush()
    }

    /// A problem with the paired devices file the owner has to act on, worded for the Mac app's
    /// Devices settings. Nil when there is none.
    public var deviceFileProblem: String? {
        if let why = store.loadError {
            return "The paired devices file could not be read (\(why)). Pairing changes are not saved until it can be read."
        }
        if let copy = store.setAside, !pairedSinceSetAside {
            let next = store.devices.isEmpty ? "Pair your phones again." : "Pair any phone missing from the list again."
            return "The paired devices file could not be read. A copy was kept at \(copy.path). " + next
        }
        return nil
    }

    private func reportStoreProblems() {
        if let why = store.loadError {
            config.log("remote: devices.json could not be read (\(why)); it is left alone and pairing changes are not saved until it can be read")
        }
        if let copy = store.setAside {
            config.log("remote: devices.json was damaged; kept a copy as \(copy.lastPathComponent) and loaded the devices that could be read")
        }
    }

    public func stop() async {
        started = false
        idleStop?.cancel(); idleStop = nil
        saveRetry?.cancel(); saveRetry = nil
        pushTask?.cancel(); pushTask = nil
        tailnet?.stop(); tailnet = nil
        for l in listeners.values { l.cancel() }
        listeners.removeAll()
        for l in links.values { l.close() }
        links.removeAll()
        await hub.shutdown()
    }

    /// Port the listeners bound (differs from the configured one when that was 0).
    public var listeningPort: UInt16 { port }
    public var listeningAddresses: [String] { listeners.keys.sorted() }

    // MARK: RemoteControl

    public func createPairingOffer() async throws -> PairingOffer {
        defer { fileProblemMayHaveChanged() }   // the read below may have cleared it
        if store.loadError != nil, !store.reloadIfUnreadable() {
            reportStoreProblems()
            throw GatewayError.saveFailed(DeviceStoreError.unreadable(store.loadError ?? "").description)
        }
        let key = try loadKey()
        await ensureListening()
        var hosts = ["127.0.0.1"]
        var remote = false
        if config.tailnetFactory != nil {
            ensureTailnet()
            let status = await settledStatus()
            // Started for this offer: if it never gets that far, give the owner time to sign in, then stop.
            if status.state != .running { scheduleIdleStop(after: 600) }
            switch status.state {
            case .needsLogin: throw GatewayError.needsLogin
            case .failed: throw GatewayError.tailnetUnavailable(status.message ?? "Tailscale is not available.")
            case .starting: throw GatewayError.tailnetUnavailable("Tailscale is still starting. Try again in a moment.")
            case .running:
                hosts = TailnetParsing.offerHosts(status)
                remote = !hosts.isEmpty
                if !remote { hosts = ["127.0.0.1"] }
            }
        }
        // The tailnet listener lives in the node; the loopback one only while there is no tailnet.
        guard remote || !listeners.isEmpty else { throw GatewayError.notListening }
        let secret = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
        let expires = Date().addingTimeInterval(config.offerLifetime)
        offer = Offer(secret: secret, expiresAt: expires)
        scheduleIdleStop(after: config.offerLifetime + 1)
        let pub = key.publicKey.rawRepresentation
        let name = config.macName ?? Host.current().localizedName ?? "Mac"
        let payload = PairingPayload(macName: name, macPublicKey: pub, hosts: hosts, port: port, secret: secret, expiresAt: expires,
                                     os: HostInfo.mac)
        return PairingOffer(qrPayload: payload.qrString, expiresAt: expires, hosts: hosts, port: port,
                            macFingerprint: PairingCode.fingerprint(pub), reachableRemotely: remote)
    }

    public func confirmPairing(requestID: String, accept: Bool) async throws {
        guard let w = waiting.removeValue(forKey: requestID) else { throw GatewayError.noSuchRequest }
        w.timeout.cancel()
        w.slot.resolve(accept)
    }

    public func devices() async -> [DeviceInfo] {
        store.devices.map { $0.info(online: isOnline($0.id)) }
    }

    public func revoke(deviceID: DeviceID?) async {
        do { try await revokeDevices(deviceID) } catch {
            config.log("remote: \(error)")
        }
    }

    /// `revoke`, reporting a failed save. The device is cut off and refused for the rest of this run
    /// either way, and the save is retried.
    public func revokeDevices(_ deviceID: DeviceID?) async throws {
        let keys = store.devices.filter { deviceID == nil || $0.id == deviceID }.map(\.publicKey)
        let gone = store.remove(id: deviceID)
        guard !gone.isEmpty else { return }
        revokedKeys.formUnion(keys)
        let failure = saveStore("revoke")
        for l in links.values where gone.contains(l.deviceID) { l.close() }
        seen = seen.filter { k, _ in !gone.contains { k.hasPrefix($0 + "|") } }
        seenBytes = seen.values.reduce(0) { $0 + $1.bytes }
        config.log("remote: revoked \(deviceID == nil ? "all devices" : "a device")")
        publishDevices()
        await refreshPush()
        stopTailnetIfUnused()
        if let failure { throw GatewayError.saveFailed("\(failure)") }
    }

    /// Reads the node's state without starting it. It runs while phones are paired or an offer is
    /// being made; with neither there is nothing to report.
    public func networkStatus() async -> RemoteNetworkStatus {
        currentNetworkStatus()
    }

    /// The node's state plus any device file problem, as the Mac app's Devices settings show it.
    private func currentNetworkStatus() -> RemoteNetworkStatus {
        var s = tailnet == nil && config.tailnetFactory != nil
            ? RemoteNetworkStatus(state: .failed, message: "Tailscale is off. It starts when you pair a phone.")
            : tailnetStatus
        s.deviceFileProblem = deviceFileProblem
        return s
    }

    private func publishNetwork() {
        let s = currentNetworkStatus()
        publishedFileProblem = s.deviceFileProblem
        publish?(.remoteNetwork(s))
    }

    /// Publishes again when the device file problem appeared or cleared, so the panel never shows a stale one.
    private func fileProblemMayHaveChanged() {
        if deviceFileProblem != publishedFileProblem { publishNetwork() }
    }

    public func setReadOnly(deviceID: DeviceID, readOnly: Bool) async throws {
        guard store.device(id: deviceID) != nil else { throw GatewayError.noSuchDevice }
        store.update(deviceID) { $0.readOnly = readOnly }
        // Takes effect on the phone's next command, connected or not. A connected phone is told at once
        // (a second welcome on the open link; builds that don't expect one ignore it), so it can hide
        // what it may no longer use before a command is refused.
        let features = await hub.daemonFeatures
        for l in links.values where l.deviceID == deviceID {
            l.setReadOnly(readOnly)
            l.enqueue(.welcome(RemoteWelcome(runID: hub.runID, resumed: true, readOnly: readOnly, features: features)))
        }
        config.log("remote: a device is now \(readOnly ? "watch-only" : "allowed to act")")
        publishDevices()
        if let failure = saveStore("read-only change") { throw GatewayError.saveFailed("\(failure)") }
    }

    // MARK: Saving the device table

    /// Saves, logging a failure and retrying later. Returns the error, if any.
    @discardableResult
    private func saveStore(_ what: String) -> Error? {
        do {
            try store.save()
            saveRetry?.cancel(); saveRetry = nil
            saveFailures = 0
            return nil
        } catch {
            config.log("remote: could not save the device table (\(what)): \(error)")
            scheduleSaveRetry()
            return error
        }
    }

    /// One timer while a save is owed: 5 s, 15 s, 45 s, ... up to 5 tries, then the next change saves.
    private func scheduleSaveRetry() {
        guard saveRetry == nil, saveFailures < 5 else { return }
        saveFailures += 1
        let delay = min(600, 5 * pow(3, Double(saveFailures - 1)))
        saveRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { await self?.retrySave() }
        }
    }

    private func retrySave() async {
        saveRetry = nil
        // An unreadable table is never saved over; reading it again is the retry.
        if store.loadError != nil {
            if store.reloadIfUnreadable() {
                config.log("remote: devices.json can be read again")
                saveFailures = 0
                // Keys revoked meanwhile stay out of the table that came back.
                for key in revokedKeys { if let d = store.device(publicKey: key) { _ = store.remove(id: d.id) } }
                saveStore("after reload")
                publishDevices()
                fileProblemMayHaveChanged()
                if started, !store.devices.isEmpty { await ensureListening(); ensureTailnet() }
                await refreshPush()
            } else {
                scheduleSaveRetry()
            }
            return
        }
        saveStore("retry")
    }

    // MARK: Tailnet

    private func ensureTailnet() {
        guard tailnet == nil, let make = config.tailnetFactory, let node = make(config.directory, config.log) else { return }
        tailnet = node
        tailnetStatus = RemoteNetworkStatus(state: .starting)
        node.start(port: config.port == 0 ? 7651 : config.port,
                   onStatus: { [weak self] s in Task { await self?.tailnetChanged(s) } },
                   onConnection: { [weak self] stream in Task { await self?.serve(stream) } })
    }

    /// Checks once, after `seconds`, whether anything still needs the node; replaces an earlier check.
    private func scheduleIdleStop(after seconds: TimeInterval) {
        idleStop?.cancel()
        idleStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { await self?.idleStopFired() }
        }
    }

    private func idleStopFired() {
        idleStop = nil
        if let o = offer, o.expiresAt <= Date() { offer = nil }
        stopTailnetIfUnused()
    }

    /// Stops the node (and the loopback listener) when no device is paired, no offer is open and no
    /// pairing is waiting for the owner. The next offer starts them again.
    private func stopTailnetIfUnused() {
        guard store.devices.isEmpty, store.loadError == nil, offer.map({ $0.expiresAt > Date() }) != true, waiting.isEmpty else { return }
        idleStop?.cancel(); idleStop = nil
        if let node = tailnet {
            node.stop()
            tailnet = nil
            tailnetStatus = RemoteNetworkStatus(state: .failed, message: "Tailscale is off. It starts when you pair a phone.")
            publishNetwork()
            config.log("remote: stopped the tailnet node, nothing is paired")
        }
        for (addr, l) in listeners {
            l.cancel()
            config.log("remote: stopped listening on \(addr)")
        }
        listeners.removeAll()
    }

    private func tailnetChanged(_ s: RemoteNetworkStatus) {
        guard tailnet != nil else { return }   // a late report from a node already stopped
        let wasRunning = tailnetStatus.state == .running
        tailnetStatus = s
        publishNetwork()
        if wasRunning != (s.state == .running) { Task { await self.refreshListeners() } }
        if s.state != .starting {
            let all = settleWaiters
            settleWaiters.removeAll()
            for c in all.values { c.resolve(()) }
        }
    }

    /// Waits (event driven) until the node is past `starting`, up to the settle timeout.
    private func settledStatus() async -> RemoteNetworkStatus {
        guard tailnetStatus.state == .starting else { return tailnetStatus }
        let id = UUID()
        let timeout = Task { [weak self, d = config.tailnetSettleTimeout] in
            try? await Task.sleep(for: d)
            if !Task.isCancelled { await self?.releaseWaiter(id) }
        }
        let slot = ResumeSlot<Void>()
        settleWaiters[id] = slot
        await slot.wait()
        timeout.cancel()
        return tailnetStatus
    }

    private func releaseWaiter(_ id: UUID) {
        settleWaiters.removeValue(forKey: id)?.resolve(())
    }

    // MARK: Keys

    /// The id phones keep this computer under (`PairedMac.id`), the same string pushes carry as `"c"`.
    func computerID() -> String? {
        (try? loadKey()).map { PairingCode.computerID(publicKey: $0.publicKey.rawRepresentation) }
    }

    private func loadKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        if let key { return key }
        do {
            let store = config.keyStore ?? FileDeviceKeyStore(url: config.directory.appending(path: "mac-static.key"))
            let k = try store.loadOrCreateDeviceKey()
            key = k
            return k
        } catch {
            config.log("remote: could not load the Mac key: \(error)")
            throw GatewayError.keyUnavailable("\(error)")
        }
    }

    // MARK: Listeners

    private func ensureListening() async {
        guard (try? loadKey()) != nil else { return }
        await refreshListeners()
    }

    private func refreshListeners() async {
        guard started, key != nil else { return }
        // Loopback is the fallback for when the tailnet isn't up (and for tests); once phones can reach
        // the Mac over Tailscale there is no reason to keep a second door open on this machine.
        let tailnetUp = tailnet != nil && tailnetStatus.state == .running
        let wanted = config.includeLoopback && !tailnetUp ? ["127.0.0.1"] : []
        for (addr, l) in listeners where !wanted.contains(addr) {
            l.cancel(); listeners[addr] = nil
            config.log("remote: stopped listening on \(addr)")
        }
        for addr in wanted where listeners[addr] == nil {
            do {
                listeners[addr] = try await makeListener(addr)
                config.log("remote: listening on \(addr):\(port)")
            } catch {
                config.log("remote: could not listen on \(addr): \(error)")
            }
        }
    }

    private func makeListener(_ address: String) async throws -> NWListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 120
        tcp.keepaliveInterval = 30
        tcp.keepaliveCount = 4
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        guard let p = NWEndpoint.Port(rawValue: port) else { throw GatewayError.notListening }
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: p)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] c in Task { await self?.accepted(c) } }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let box = Box<CheckedContinuation<Void, Error>?>(cont)
            @Sendable func finish(_ r: Result<Void, Error>) {
                let c = box.withLock { v -> CheckedContinuation<Void, Error>? in let c = v; v = nil; return c }
                c?.resume(with: r)
            }
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let e): finish(.failure(e))
                case .cancelled: finish(.failure(GatewayError.notListening))
                default: break
                }
            }
            l.start(queue: NetConnection.queue)
        }
        if port == 0, let actual = l.port?.rawValue { port = actual }
        l.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { await self?.listenerFailed(address) } }
        }
        return l
    }

    private func listenerFailed(_ address: String) {
        listeners[address]?.cancel()
        listeners[address] = nil
        config.log("remote: listener on \(address) failed")
    }

    // MARK: Accepting

    private func accepted(_ conn: NWConnection) {
        Task {
            let net = NetConnection(conn)
            do { try await net.start(timeout: .seconds(10)) } catch { net.cancel(); return }
            await self.serve(net)
        }
    }

    /// Handles one connected stream, from the loopback listener or the tailnet.
    private func serve(_ net: any ByteStream) async {
        let source = net.remoteHost ?? "unknown"
        // Before the handshake finishes a connection holds a place; one address can't take them all.
        // Past its share the address loses its oldest one, not the new one: a phone coming back from
        // sleep delivers the dials it already gave up on together with the one it is waiting for.
        if unauthenticatedBySource[source, default: 0] >= config.maxUnauthenticatedPerSource,
           let oldest = unauthenticatedSlots.filter({ $0.value.source == source }).min(by: { $0.value.order < $1.value.order }) {
            oldest.value.net.cancel()
            releaseSlot(oldest.key)
        }
        guard unauthenticated < 16 else {
            config.log("remote: dropped a connection from \(source): too many unfinished handshakes")
            net.cancel(); return
        }
        if key == nil { _ = try? loadKey() }
        guard let key else { config.log("remote: dropped a connection from \(source): the Mac's key is not readable"); net.cancel(); return }
        unauthenticated += 1
        unauthenticatedBySource[source, default: 0] += 1
        let slot = UUID()
        slotOrder += 1
        unauthenticatedSlots[slot] = (source, slotOrder, net)
        func release() { releaseSlot(slot) }
        let deadline = config.preAuthTimeout
        do {
            let pending = try await SecureChannel.accept(net, staticKey: key, psk: { _ in await self.openOffer(for: source)?.secret },
                                                         timeout: deadline)
            switch pending.mode {
            case .normal:
                let device = revokedKeys.contains(pending.remoteStatic) ? nil : store.device(publicKey: pending.remoteStatic)
                let channel = try await Self.finishHandshake(pending, net: net, deadline: deadline)
                release()
                guard let device else { await refuseUnpaired(channel); return }
                await runLink(channel, deviceID: device.id)
            case .pairing:
                await runPairing(pending, net: net, source: source, release: { self.releaseSlot(slot) })
            }
        } catch {
            config.log("remote: handshake from \(source) failed: \(handshakeFailureReason(error, source: source))")
            net.cancel()
        }
        release()
    }

    /// Why a handshake ended, in words for the log. Never includes keys or the pairing secret.
    private func handshakeFailureReason(_ error: any Error, source: String) -> String {
        switch error {
        case RemoteError.pairingRejected:
            if let until = pairingBlocked[source], until > Date() { return "pairing paused for this address after repeated failures" }
            if offer == nil { return "pairing attempt, but no pairing code is open (expired, used, or made before the daemon restarted)" }
            return "pairing attempt, but the open pairing code has expired"
        case RemoteError.badFrame: return "the first message was not a JoinerCode handshake"
        case RemoteError.handshakeFailed: return "message 1 did not decrypt (wrong Mac key, or not a JoinerCode client)"
        case RemoteError.frameTooLarge: return "the first message was too large"
        case RemoteError.connectionClosed: return "the connection closed or timed out before the handshake finished"
        default: return "\(error)"
        }
    }

    /// Writes handshake message 2, giving up (and closing) when the peer doesn't read it in time.
    private static func finishHandshake(_ pending: SecureChannel.Pending, net: any ByteStream, deadline: Duration) async throws -> SecureChannel {
        let guardTask = Task {
            try? await Task.sleep(for: deadline)
            if !Task.isCancelled { net.cancel() }
        }
        defer { guardTask.cancel() }
        return try await pending.accept()
    }

    /// A device key this Mac doesn't know (revoked, or never paired). It gets one authenticated
    /// "not paired" answer in place of a welcome, so the phone can stop retrying and offer to pair
    /// again, then the connection closes.
    private func refuseUnpaired(_ channel: SecureChannel) async {
        let closer = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { channel.close() }
        }
        try? await channel.send(.message(.error(RemoteMessage.notPairedReason)))
        // Read the phone's hello so the answer isn't lost to a reset, then close.
        _ = try? await channel.receive()
        closer.cancel()
        channel.close()
    }

    /// Releases a connection's place in `unauthenticated` once; later calls do nothing.
    private func releaseSlot(_ slot: UUID) {
        guard let source = unauthenticatedSlots.removeValue(forKey: slot)?.source else { return }
        unauthenticated -= 1
        let left = (unauthenticatedBySource[source] ?? 1) - 1
        unauthenticatedBySource[source] = left > 0 ? left : nil
    }

    private func openOffer() -> Offer? {
        guard let o = offer, o.expiresAt > Date() else { return nil }
        return o
    }

    /// The open offer, unless `source` failed to prove it knew a secret too often just now.
    private func openOffer(for source: String) -> Offer? {
        if let until = pairingBlocked[source] {
            if until > Date() { return nil }
            pairingBlocked[source] = nil
        }
        return openOffer()
    }

    // MARK: Paired phone connections

    private func isOnline(_ id: DeviceID) -> Bool { links.values.contains { $0.deviceID == id } }

    private func publishDevices() {
        publish?(.devices(store.devices.map { $0.info(online: isOnline($0.id)) }))
    }

    private func touch(_ id: DeviceID, address: String?) {
        store.update(id) { $0.lastSeenAt = Date(); if let address { $0.lastAddress = address } }
        saveStore("last seen")
    }

    private func runLink(_ channel: SecureChannel, deviceID: DeviceID) async {
        let hello: RemoteHello
        let guardTask = Task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { channel.close() }
        }
        do {
            guard case .message(.hello(let h)) = try await channel.receiveFrame() else { channel.close(); guardTask.cancel(); return }
            hello = h
        } catch { guardTask.cancel(); channel.close(); return }
        guardTask.cancel()
        guard hello.wireVersion == JoinerWire.version else {
            try? await channel.send(.message(.error("unsupported wire version \(hello.wireVersion)")))
            channel.close(); return
        }
        guard let device = store.device(id: deviceID) else { channel.close(); return }
        let link = Link(deviceID: deviceID, readOnly: device.readOnly, channel: channel,
                        compatibility: ClientCompatibility(appVersion: hello.appVersion),
                        packs: hello.accepts?.contains(RemoteHello.deflate) == true)
        // One phone per device key: an older link for the same device is a stale socket the phone
        // already abandoned (it reconnected, usually after a network change). Drop it so it can't hold
        // the device "online" or keep receiving events.
        for old in links.values where old.deviceID == deviceID {
            config.log("remote: \(device.name) reconnected, closing its older connection")
            old.close()
        }
        links[link.id] = link
        touch(deviceID, address: link.address)
        publishDevices()
        config.log("remote: \(device.name) connected")
        Task { await link.runWriter() }
        let idleTimeout = config.linkIdleTimeout
        let watchdog = Task { await link.watchIdle(timeout: idleTimeout) }
        await hub.subscribe(link, resume: hello.resume)
        do {
            // A channel error ends the link; a message that doesn't decode (a newer phone's command,
            // say) is skipped, and a command among them still gets an answer.
            while true {
                let data = try await channel.receive()
                link.noteInbound()
                guard let frame = try? RemoteFrame.decode(data) else { undecodable(data, from: link); continue }
                await handle(frame, from: link)
            }
        } catch {}
        watchdog.cancel()
        links[link.id] = nil
        link.close()
        await hub.unsubscribe(link)
        if store.device(id: deviceID) != nil { touch(deviceID, address: nil) }
        publishDevices()
        config.log("remote: \(device.name) disconnected")
    }

    private func undecodable(_ data: Data, from link: Link) {
        if link.noteUndecodable() == 1 {
            config.log("remote: \(link.deviceID.prefix(8)) sent a message this Mac can't read; skipping it")
        }
        guard let rid = RemoteFrame.peekCommandRequestID(data), !rid.isEmpty, rid.utf8.count <= 256 else { return }
        reply(to: link, seenKey: nil, requestID: rid, ok: false,
              error: "This Mac doesn't know that request. Update JoinerCode on the Mac.")
    }

    private func handle(_ frame: RemoteFrame, from link: Link) async {
        guard case .message(let m) = frame else { return }
        switch m {
        case .command(let env):
            await processCommand(env, from: link)
        case .attach(let sid):
            guard !sid.isEmpty, sid.utf8.count <= 128 else { return }
            link.attach(sid, socket: config.daemonSocket)
        case .detach(let sid):
            link.detach(sid)
        case .registerPush(let token, let environment):
            // Older phone builds also send Live Activity tokens here, tagged "liveactivity/...". Live
            // Activities are gone, so those are dropped without an answer, as before.
            guard token.count <= 128, environment == "development" || environment == "production" else { return }
            if token.isEmpty {
                // An empty token: the phone turned notifications off for this computer. Forget this
                // device's token, so nothing is sent to it. Older gateways drop this message.
                await clearToken(link.deviceID)
                link.enqueue(.pushRegistered)
                return
            }
            let hex = token.map { String(format: "%02x", $0) }.joined()
            store.update(link.deviceID) { $0.pushToken = hex; $0.pushEnvironment = environment }
            saveStore("push token")
            link.enqueue(.pushRegistered)
            publishDevices()
            await refreshPush()
        case .ping(let id):
            link.enqueue(.pong(id: id))
        default:
            break
        }
    }

    /// Forwarded without a log line: reads the phone repeats as it scrolls, and terminal keys, which
    /// arrive one command per key.
    static let quietCommands: Set<String> = ["readableTurns", "subagentTurns", "transcriptTurns", "listTranscripts", "readableImage",
                                             "sendInput"]

    private func processCommand(_ env: CommandEnvelope, from link: Link) async {
        let now = Date()
        pruneSeen(now: now)
        let seenKey = link.deviceID + "|" + env.requestID
        if let s = seen[seenKey] {
            switch s.outcome {
            case nil:
                // A reconnect can replace the socket before the daemon replies. Keep
                // the original request, but return its result on the retrying link.
                if let gid = routes.first(where: { $0.value.seenKey == seenKey })?.key {
                    routes[gid]?.linkID = link.id
                }
                return
            case .done(let ok, let error, let payload)?:
                reply(to: link, seenKey: nil, requestID: env.requestID, ok: ok, error: error, payload: payload)
                return
            case .runAgain?:
                seen[seenKey]?.outcome = nil   // a read: run it again
            }
        } else {
            seen[seenKey] = Seen(at: now, isRead: AllowList.isRead(env.command), outcome: nil)
            seenOrder.add(seenKey, at: now)
        }
        let verdict = AllowList.evaluate(env.command, readOnly: link.readOnly, deviceID: link.deviceID)
        let name = AllowList.name(env.command)
        // Reads the phone repeats as it scrolls and refreshes would bury everything else in the log.
        if verdict != .forward || !Self.quietCommands.contains(name) {
            config.log("remote: \(link.deviceID.prefix(8)) \(name)\(verdict == .forward ? "" : " (not forwarded)")")
        }
        switch verdict {
        case .local:
            reply(to: link, seenKey: seenKey, requestID: env.requestID, ok: true, error: nil)
        case .refuse(let why):
            reply(to: link, seenKey: seenKey, requestID: env.requestID, ok: false, error: why)
        case .revokeSelf:
            // Answer first, and give the writer a moment to send it before the link closes.
            reply(to: link, seenKey: seenKey, requestID: env.requestID, ok: true, error: nil)
            let id = link.deviceID
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                await self?.revoke(deviceID: id)
            }
        case .forward:
            switch env.command {
            case .message, .messageWithMode:
                switch messageReceipts.reserve(seenKey, now: now) {
                case .forward: break
                case .uncertain:
                    reply(to: link, seenKey: seenKey, requestID: env.requestID, ok: false,
                          error: "This message may already have arrived. Check the terminal before sending again.")
                    return
                case .unavailable:
                    reply(to: link, seenKey: seenKey, requestID: env.requestID, ok: false,
                          error: "The Mac couldn't record the request. Nothing was sent.")
                    return
                }
            default: break
            }
            routeCounter += 1
            let gid = "g\(routeCounter)"
            routes[gid] = Route(linkID: link.id, requestID: env.requestID, seenKey: seenKey, at: now)
            routeOrder.add(gid, at: now)
            do {
                try await hub.send(CommandEnvelope(requestID: gid, command: env.command))
            } catch {
                routes[gid] = nil
                switch env.command {
                case .message, .messageWithMode: messageReceipts.release(seenKey)
                default: break
                }
                reply(to: link, seenKey: seenKey, requestID: env.requestID, ok: false, error: "The Mac's daemon is not reachable.")
            }
        }
    }

    /// Answers a phone request, remembering the outcome under `seenKey` for a repeat.
    private func reply(to link: Link?, seenKey: String?, requestID: String, ok: Bool, error: String?, payload: String? = nil) {
        if let seenKey, let s = seen[seenKey] {
            seenBytes -= s.bytes
            seen[seenKey]?.outcome = s.isRead && payload != nil ? .runAgain : .done(ok: ok, error: error, payload: payload)
            seenBytes += seen[seenKey]?.bytes ?? 0
            if seenBytes > Self.maxSeenBytes { pruneSeen(now: Date()) }
        }
        guard let link else { return }
        let event = ServerEvent.reply(requestID: requestID, ok: ok, error: error, payloadJSON: payload)
        guard let frame = try? RemoteFrame.message(.event(seq: 0, event: event)).encode() else { return }
        link.enqueue(frame: frame)
    }

    /// Drops remembered requests and routes past their lifetime, oldest first, and the oldest
    /// requests while over the count or byte cap. Cost is proportional to what is dropped.
    private func pruneSeen(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.seenLifetime)
        seenOrder.expire(before: cutoff, limit: Self.maxSeen) { key in
            if let s = seen.removeValue(forKey: key) { seenBytes -= s.bytes }
        }
        while seenBytes > Self.maxSeenBytes, seenOrder.count > 0 {
            seenOrder.expire(before: .distantPast, limit: seenOrder.count - 1) { key in
                if let s = seen.removeValue(forKey: key) { seenBytes -= s.bytes }
            }
        }
        routeOrder.expire(before: cutoff) { routes[$0] = nil }
    }

    private func routeReply(_ event: ServerEvent) {
        guard case .reply(let gid, let ok, let error, let payload) = event, let route = routes.removeValue(forKey: gid) else { return }
        reply(to: links[route.linkID], seenKey: route.seenKey, requestID: route.requestID, ok: ok, error: error, payload: payload)
    }

    // MARK: Push

    private func refreshPush() async {
        guard let notifier else { return }
        let any = store.devices.contains { $0.pushToken != nil }
        let configured = any ? await notifier.reload() : false
        await hub.setPushWanted(any && configured)
    }

    private func clearToken(_ id: DeviceID) async {
        store.update(id) { $0.pushToken = nil; $0.pushEnvironment = nil }
        saveStore("push token removed")
        publishDevices()
        await refreshPush()
    }

    // MARK: Pairing

    /// A pairing attempt from `source` that never proved it knew the secret. Anyone who can reach the
    /// port can do that, so it only slows down that address: the open offer stays open for the owner.
    private func recordPairingFailure(_ source: String) {
        let now = Date()
        let recent = (pairingFailures[source] ?? []).filter { now.timeIntervalSince($0) < config.pairingFailureWindow } + [now]
        if recent.count >= config.maxPairingFailures {
            pairingFailures[source] = nil
            pairingBlocked[source] = now.addingTimeInterval(config.pairingSourceBackoff)
            config.log("remote: pairing attempts from \(source) paused after repeated failures")
        } else {
            pairingFailures[source] = recent
        }
        // Stale sources don't accumulate.
        if pairingFailures.count > 64 {
            pairingFailures = pairingFailures.filter { now.timeIntervalSince($0.value.last ?? .distantPast) < config.pairingFailureWindow }
        }
        if pairingBlocked.count > 64 { pairingBlocked = pairingBlocked.filter { $0.value > now } }
    }

    private func decide(_ id: String) async -> Bool {
        let slot = ResumeSlot<Bool>()
        let timeout = Task { [weak self, secs = config.pairingConfirmTimeout] in
            try? await Task.sleep(for: .seconds(secs))
            if !Task.isCancelled { await self?.expire(id) }
        }
        waiting[id] = Waiting(slot: slot, timeout: timeout)
        return await slot.wait()
    }

    private func expire(_ id: String) {
        guard let w = waiting.removeValue(forKey: id) else { return }
        w.timeout.cancel()
        w.slot.resolve(false)
    }

    private func runPairing(_ pending: SecureChannel.Pending, net: any ByteStream, source: String, release: () -> Void) async {
        guard let current = openOffer(for: source) else {
            config.log("remote: pairing from \(source) refused: the pairing code closed during the handshake")
            net.cancel(); return
        }
        let offerID = current.id
        let channel: SecureChannel
        do { channel = try await Self.finishHandshake(pending, net: net, deadline: config.preAuthTimeout) } catch {
            config.log("remote: pairing from \(source) failed: the phone did not take handshake message 2 in time")
            recordPairingFailure(source); net.cancel(); return
        }
        release()
        // The phone proves it knew the secret with its first record; nothing is trusted before that.
        let guardTask = Task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { channel.close() }
        }
        var proven = false
        if let frame = try? await channel.receiveFrame(), case .message(.pairingProof) = frame { proven = true }
        guardTask.cancel()
        guard proven else {
            // With IKpsk2 the PSK only enters message 2: a phone holding a different (older) code gets
            // this far, then can't open message 2 and hangs up without a proof.
            config.log("remote: pairing from \(source) failed: no proof of the pairing code (the phone has a different or older code)")
            recordPairingFailure(source); channel.close(); return
        }
        guard let still = openOffer(), still.id == offerID else {
            config.log("remote: pairing from \(source) refused: the pairing code expired or was used meanwhile")
            try? await channel.send(.message(.pairingRejected(reason: "This pairing code expired or was already used.")))
            channel.close(); return
        }
        offer = nil
        let info = (try? JSONDecoder().decode(PairingDeviceInfo.self, from: pending.payload)) ?? PairingDeviceInfo(name: "Phone", model: nil)
        let request = PairingRequest(id: UUID().uuidString, deviceName: Self.clean(info.name, 60) ?? "Phone",
                                     model: info.model.flatMap { Self.clean($0, 40) },
                                     code: PairingCode.code(handshakeHash: channel.handshakeHash))
        // Anything the phone sends meanwhile, or a dropped connection, withdraws the request.
        let watcher = Task { [weak self] in
            while (try? await channel.receiveFrame()) != nil {}
            await self?.expire(request.id)
        }
        publish?(.pairingRequest(request))
        let accepted = await decide(request.id)
        publish?(.pairingResolved(id: request.id))
        if accepted {
            let pushKey = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
            let device = StoredDevice(id: UUID().uuidString, name: request.deviceName, model: request.model,
                                      publicKey: pending.remoteStatic, pairedAt: Date(), pushKey: pushKey)
            if let old = store.device(publicKey: pending.remoteStatic) {
                _ = store.remove(id: old.id)
                for l in links.values where l.deviceID == old.id { l.close() }
            }
            store.upsert(device)
            pairingFailures[source] = nil
            if saveStore("pairing") == nil {
                revokedKeys.remove(pending.remoteStatic)   // paired again on purpose
                pairedSinceSetAside = true
                fileProblemMayHaveChanged()
                try? await channel.send(.message(.pairingAccepted(deviceID: device.id, pushKey: pushKey)))
                config.log("remote: paired \(device.name)")
            } else {
                // Not saved means not paired: it would vanish at the next restart.
                _ = store.remove(id: device.id)
                saveRetry?.cancel(); saveRetry = nil
                try? await channel.send(.message(.pairingRejected(reason: "The Mac could not save the device.")))
            }
            publishDevices()
        } else {
            try? await channel.send(.message(.pairingRejected(reason: "Declined on the Mac.")))
            scheduleIdleStop(after: 30)
        }
        // Give the phone a moment to read the answer and close.
        let closer = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { channel.close() }
        }
        await watcher.value
        closer.cancel()
    }

    private static func clean(_ s: String, _ limit: Int) -> String? {
        let t = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(limit))
            .trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }
}
