#if os(macOS)
import Foundation
import Darwin
import JoinerProtocol

public enum DaemonTransportError: Error, Sendable { case notConnected }

/// `DaemonTransport` over joinerd's unix socket, for the Mac app. Connects lazily on first use,
/// reconnects with exponential backoff, and re-sends `.hello` after every (re)connect so the daemon
/// replays a fresh snapshot. Event streams stay open across reconnects; use `connectionStates()`
/// to observe drops.
public final class UnixSocketTransport: DaemonTransport, @unchecked Sendable {
    private let queue = DispatchQueue(label: "joiner.transport")
    private let socketURL: URL
    private let clientKind: ClientKind
    private let clientVersion: String
    private let remoteViewer: Bool

    // All below confined to `queue`.
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var framer = LineFramer()
    private var readBuffer = [UInt8](repeating: 0, count: 64 * 1024)
    private var started = false
    private var stopped = false
    private var backoff: TimeInterval = 0.25
    private var retry: DispatchWorkItem?
    private var eventConts: [UUID: AsyncStream<ServerEvent>.Continuation] = [:]
    private var stateConts: [UUID: AsyncStream<Bool>.Continuation] = [:]
    private var isConnected = false
    /// Whether this client wants the daemon's live ticks (see `setLive`).
    private var live: Bool
    /// What the daemon was last told on this connection (the hello, then `.setVisibility`).
    private var sentLive: Bool?
    /// The daemon's welcome listed `DaemonFeature.visibility`. Nil until the welcome arrives.
    private var daemonHasVisibility: Bool?

    /// - Parameter live: false starts the connection hidden (no periodic system and memory ticks).
    /// - Parameter remoteViewer: the socket is another computer's daemon, forwarded over SSH.
    public init(socketURL: URL = JoinerWire.socketURL(), client: ClientKind = .mac, clientVersion: String = "0", live: Bool = true,
                remoteViewer: Bool = false) {
        self.remoteViewer = remoteViewer
        self.socketURL = socketURL
        self.clientKind = client
        self.clientVersion = clientVersion
        self.live = live
    }

    /// Tells the daemon whether this client is visible. Hidden clients still get every event, just not
    /// the periodic system and memory ticks, which stop once no visible client needs them. Carried in
    /// the hello of every reconnect; sent as `.setVisibility` only to daemons that list the feature.
    public func setLive(_ on: Bool) {
        queue.async { [self] in
            live = on
            syncLiveLocked()
        }
    }

    public var sendsHelloOnConnect: Bool { true }

    /// The Mac app proves itself with the token the daemon left next to its socket (see `SessionTokens`).
    private func macToken() -> String? {
        clientKind == .mac ? Self.macToken(socketURL: socketURL) : nil
    }

    /// The token in `mac.token` next to the daemon's socket, for the app's other short connections.
    public static func macToken(socketURL: URL) -> String? {
        guard let text = try? String(contentsOf: socketURL.deletingLastPathComponent().appending(path: "mac.token"), encoding: .utf8)
        else { return nil }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Begins connecting (idempotent). Called automatically by `events()` and `send`.
    public func start() {
        queue.async { [self] in
            guard !started, !stopped else { return }
            started = true
            connectLocked()
        }
    }

    public func stop() {
        queue.async { [self] in
            stopped = true
            retry?.cancel()
            teardownLocked(notify: true)
            for c in eventConts.values { c.finish() }
            for c in stateConts.values { c.finish() }
            eventConts.removeAll(); stateConts.removeAll()
        }
    }

    public func send(_ envelope: CommandEnvelope) async throws {
        start()
        let line = try JoinerWire.line(envelope)
        try queue.sync {
            guard fd >= 0, isConnected else { throw DaemonTransportError.notConnected }
            guard UnixSocket.writeAll(fd, line) else { throw DaemonTransportError.notConnected }
        }
    }

    public func events() -> AsyncStream<ServerEvent> {
        start()
        return AsyncStream { cont in
            let id = UUID()
            queue.async { [self] in eventConts[id] = cont }
            cont.onTermination = { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.eventConts[id] = nil }
            }
        }
    }

    /// true on connect, false on drop. Emits the current state first.
    public func connectionStates() -> AsyncStream<Bool> {
        start()
        return AsyncStream { cont in
            let id = UUID()
            queue.async { [self] in
                stateConts[id] = cont
                cont.yield(isConnected)
            }
            cont.onTermination = { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.stateConts[id] = nil }
            }
        }
    }

    // MARK: Connection management (queue only)

    private func connectLocked() {
        guard !stopped, fd < 0 else { return }
        guard let newFD = try? UnixSocket.connect(path: socketURL.path) else {
            scheduleRetryLocked()
            return
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(newFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        fd = newFD
        framer = LineFramer()
        let source = DispatchSource.makeReadSource(fileDescriptor: newFD, queue: queue)
        source.setEventHandler { [weak self] in self?.readLocked() }
        source.setCancelHandler { Darwin.close(newFD) }
        readSource = source
        source.resume()

        let hello = CommandEnvelope(requestID: "hello-\(UUID().uuidString)",
                                    command: .hello(ClientHello(client: clientKind, clientVersion: clientVersion, live: live,
                                                                macToken: macToken(), remoteViewer: remoteViewer ? true : nil)))
        daemonHasVisibility = nil
        if let line = try? JoinerWire.line(hello), UnixSocket.writeAll(newFD, line) {
            backoff = 0.25
            isConnected = true
            sentLive = live
            for c in stateConts.values { c.yield(true) }
        } else {
            teardownLocked(notify: false)
            scheduleRetryLocked()
        }
    }

    private func readLocked() {
        // One read buffer for the connection's life: a fresh zeroed 64 KB array per read showed up
        // on every event the app received.
        let n = readBuffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n <= 0 {
            if n < 0, errno == EINTR || errno == EAGAIN { return }
            teardownLocked(notify: true)
            scheduleRetryLocked()
            return
        }
        readBuffer.withUnsafeBytes { framer.append(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        while let line = framer.nextLine() {
            guard let event = try? JoinerWire.decoder.decode(ServerEvent.self, from: line) else { continue }
            if case .welcome(_, _, let features) = event {
                daemonHasVisibility = features?.contains(DaemonFeature.visibility) ?? false
                syncLiveLocked()
            }
            for c in eventConts.values { c.yield(event) }
        }
    }

    /// Sends `.setVisibility` when the daemon's view differs from `live` and it understands the command.
    private func syncLiveLocked() {
        guard fd >= 0, isConnected, daemonHasVisibility == true, sentLive != live else { return }
        let env = CommandEnvelope(requestID: "visibility-\(UUID().uuidString)", command: .setVisibility(visible: live))
        guard let line = try? JoinerWire.line(env), UnixSocket.writeAll(fd, line) else { return }
        sentLive = live
    }

    private func teardownLocked(notify: Bool) {
        let was = isConnected
        isConnected = false
        if let s = readSource { s.cancel(); readSource = nil }
        fd = -1
        if notify, was { for c in stateConts.values { c.yield(false) } }
    }

    private func scheduleRetryLocked() {
        guard !stopped else { return }
        let work = DispatchWorkItem { [weak self] in self?.connectLocked() }
        retry = work
        queue.asyncAfter(deadline: .now() + backoff, execute: work)
        backoff = min(backoff * 2, 5)
    }
}

/// Starts `executableURL --foreground` detached if nothing answers on the daemon socket.
/// Waits up to `timeout` seconds for the socket to come up. Returns true when a daemon is reachable.
@discardableResult
public func launchDaemonIfNeeded(executableURL: URL, socketURL: URL = JoinerWire.socketURL(),
                                 timeout: TimeInterval = 3) async -> Bool {
    func reachable() -> Bool {
        guard let fd = try? UnixSocket.connect(path: socketURL.path) else { return false }
        Darwin.close(fd)
        return true
    }
    if reachable() { return true }
    let process = Process()
    process.executableURL = executableURL
    process.arguments = ["--foreground"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return false }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if reachable() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return reachable()
}
#endif
