import Foundation
import Observation
import TailscaleKit
import JoinerRemoteKit

/// JoinerCode's own Tailscale node, embedded in the app (userspace, no VPN profile, nothing else
/// on the phone goes through it). It joins the owner's tailnet once through Tailscale's sign-in page
/// and keeps its node key in the app's container, so the Tailscale app isn't needed on the phone.
/// The node runs while the app runs; iOS suspends it with the app.
@MainActor
@Observable
final class Tailnet {
    enum Status: Equatable {
        case starting
        /// Show this page; the owner signs in once with their Tailscale account.
        case needsLogin(URL)
        case running(ip: String?)
        case failed(String)
    }

    static let shared = Tailnet()

    private(set) var status: Status = .starting
    @ObservationIgnored private var node: TailscaleNode?
    @ObservationIgnored private var api: LocalAPIClient?
    @ObservationIgnored private var processor: MessageProcessor?
    @ObservationIgnored private var upTask: Task<Void, Never>?
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    @ObservationIgnored private var lastStart = Date.distantPast

    var isRunning: Bool { if case .running = status { true } else { false } }

    struct SignIn: Identifiable { let url: URL; var id: String { url.absoluteString } }
    /// Non-nil while the node needs the owner to sign in.
    var signInURL: SignIn? { if case .needsLogin(let url) = status { SignIn(url: url) } else { nil } }

    /// Where the node keeps its state (keys, prefs). Excluded from backups: the key belongs to this device.
    private static var directory: URL {
        var url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "tailscale")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }

    /// Starts the node once; later calls do nothing.
    func start() {
        guard node == nil else { return }
        lastStart = Date()
        status = .starting
        do {
            let config = Configuration(hostName: "joinercode-iphone", path: Self.directory.path,
                                       authKey: nil, controlURL: kDefaultControlURL, ephemeral: false)
            let node = try TailscaleNode(config: config, logger: nil)
            self.node = node
            let api = LocalAPIClient(localNode: node, logger: nil)
            self.api = api
            Task { await self.watch(api) }
            upTask = Task.detached { [weak self] in
                do {
                    try await node.up()   // returns once logged in and running
                    let ip = try? await node.addrs().ip4
                    await self?.becameRunning(ip: ip)
                } catch {
                    await self?.failed("\(error)")
                }
            }
        } catch {
            status = .failed("\(error)")
        }
    }

    /// Brings a node that failed to start back up (it started offline, or the control server was
    /// unreachable). Called when the app returns to the foreground and before each dial. Rate limited,
    /// and does nothing while the node is starting, running or waiting for the owner to sign in.
    func recoverIfFailed() {
        guard case .failed = status, Date().timeIntervalSince(lastStart) > 8 else { return }
        let old = node
        node = nil; api = nil; processor = nil
        upTask?.cancel(); upTask = nil
        if let old { Task.detached { try? await old.close() } }
        start()
    }

    /// Asks Tailscale for a fresh sign-in page (the bus then delivers the URL).
    func login() {
        guard let api else { return }
        Task { try? await api.startLoginInteractive() }
    }

    /// Signs this node out of the tailnet (Settings > Forget).
    func logout() async {
        try? await api?.resetAuth()
        status = .starting
    }

    /// Suspends the caller until the node is running. Throws `CancellationError` when cancelled.
    func waitUntilRunning() async throws {
        if isRunning { return }
        start()
        recoverIfFailed()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { cont.resume(throwing: CancellationError()) } else { waiters[id] = cont }
            }
        } onCancel: {
            Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    /// Dials host:port on the tailnet and hands back the socket as a byte stream.
    func dial(host: String, port: UInt16) async throws -> any ByteStream {
        try await waitUntilRunning()
        guard let node, let handle = await node.tailscale else { throw AppError(message: "Tailscale isn't running.") }
        let conn = try await OutgoingConnection(tailscale: handle, to: "\(host):\(port)", proto: .tcp, logger: SilentLog())
        try await conn.connect()
        guard let fd = await conn.detachFileDescriptor() else { throw AppError(message: "Couldn't reach \(host).") }
        return FileDescriptorStream(fileDescriptor: fd, remoteHost: host)
    }

    // MARK: Private

    private func watch(_ api: LocalAPIClient) async {
        let consumer = BusConsumer { [weak self] notify in
            Task { @MainActor in self?.handle(notify) }
        }
        processor = try? await api.watchIPNBus(mask: [.initialState, .noPrivateKeys], consumer: consumer)
    }

    private func handle(_ notify: Ipn.Notify) {
        if let raw = notify.BrowseToURL, let url = URL(string: raw) {
            status = .needsLogin(url)
        }
        switch notify.State {
        case .NeedsLogin? where !isRunning:
            if case .needsLogin = status {} else { login() }
        case .Running?:
            if !isRunning, let node { Task { let ip = try? await node.addrs().ip4; becameRunning(ip: ip) } }
        default:
            break
        }
    }

    private func becameRunning(ip: String?) {
        status = .running(ip: ip)
        let w = waiters.values; waiters.removeAll()
        w.forEach { $0.resume() }
    }

    private func failed(_ message: String) {
        guard !isRunning else { return }
        status = .failed(message)
        // Dials waiting for the node give up now (and retry with backoff) instead of waiting for a timeout.
        let w = waiters.values; waiters.removeAll()
        w.forEach { $0.resume(throwing: AppError(message: "Tailscale isn't running.")) }
    }
}

/// Tailscale's own logs stay off: they can include node details we don't need on the phone.
private struct SilentLog: LogSink {
    var logFileHandle: Int32? { nil }
    func log(_ message: String) {}
}

/// Receives Tailscale's IPN bus notifications (sign-in URL, state changes).
private actor BusConsumer: MessageConsumer {
    let onNotify: @Sendable (Ipn.Notify) -> Void
    init(onNotify: @escaping @Sendable (Ipn.Notify) -> Void) { self.onNotify = onNotify }
    func notify(_ notify: Ipn.Notify) { onNotify(notify) }
    func error(_ error: any Error) {}
}

/// `RemoteDialer` through the embedded node, for pairing and the live connection. The deadline is
/// hard: the embedded dial ignores cancellation, so it is raced rather than awaited, and a socket
/// that arrives after the deadline is closed.
struct TailnetDialer: RemoteDialer {
    func connect(host: String, port: UInt16, timeout: Duration) async throws -> any ByteStream {
        // First start may include node bring-up, so allow extra time beyond the connect timeout.
        try await withHardTimeout(timeout + .seconds(20), late: { $0.cancel() }) {
            try await Tailnet.shared.dial(host: host, port: port)
        }
    }
}
