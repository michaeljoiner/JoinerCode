import Foundation
import Network

/// `NWConnection` with async read and write. One reader and one writer at a time.
public final class NetConnection: Sendable {
    private let conn: NWConnection
    private let startTimer = Locked<Task<Void, Never>?>(nil)

    public static let queue = DispatchQueue(label: "joiner.remote.net")

    public init(_ conn: NWConnection) { self.conn = conn }

    /// Opens a TCP connection and waits until it is ready. Fails on `.waiting` too (no route) so the
    /// caller can try the next host at once.
    public static func connect(host: String, port: UInt16, timeout: Duration = .seconds(6)) async throws -> NetConnection {
        guard let p = NWEndpoint.Port(rawValue: port) else { throw RemoteError.invalidPayload }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = Int(timeout.components.seconds)
        let c = NetConnection(NWConnection(host: NWEndpoint.Host(host), port: p, using: NWParameters(tls: nil, tcp: tcp)))
        try await c.start(timeout: timeout)
        return c
    }

    /// Starts the connection (accepted ones included) and waits for `.ready`.
    public func start(timeout: Duration) async throws {
        let guardTask = Task { [conn] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { conn.cancel() }
        }
        defer { guardTask.cancel() }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let box = Locked<CheckedContinuation<Void, Error>?>(cont)
            @Sendable func finish(_ result: Result<Void, Error>) {
                let c = box.withLock { v -> CheckedContinuation<Void, Error>? in let c = v; v = nil; return c }
                c?.resume(with: result)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let e), .waiting(let e): finish(.failure(e)); self.conn.cancel()
                case .cancelled: finish(.failure(RemoteError.connectionClosed))
                default: break
                }
            }
            conn.start(queue: Self.queue)
        }
        conn.stateUpdateHandler = nil
    }

    public func readExactly(_ n: Int) async throws -> Data {
        if n == 0 { return Data() }
        return try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                if let data, data.count == n { cont.resume(returning: data); return }
                _ = isComplete
                cont.resume(throwing: RemoteError.connectionClosed)
            }
        }
    }

    /// Queues the bytes on the connection in call order; returns when the system has taken them.
    public func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    public func cancel() { conn.cancel() }

    /// Peer address without the port, for the device table.
    public var remoteHost: String? {
        let endpoint = conn.currentPath?.remoteEndpoint ?? conn.endpoint
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a): return "\(a)"
        case .name(let n, _): return n
        @unknown default: return nil
        }
    }
}
