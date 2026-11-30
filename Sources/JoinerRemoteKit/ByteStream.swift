import Foundation

/// A connected, ordered byte stream the secure channel runs on. `NetConnection` (Network.framework
/// TCP) is one; `FileDescriptorStream` wraps a socket handed over by an embedded network stack
/// such as TailscaleKit.
public protocol ByteStream: Sendable {
    func readExactly(_ n: Int) async throws -> Data
    func write(_ data: Data) async throws
    func cancel()
    /// Peer address without the port, when known.
    var remoteHost: String? { get }
}

/// Opens byte streams to the Mac. The default dials TCP directly (Tailscale running on the device,
/// or loopback in tests); the iPhone app passes one that dials through its embedded tailnet node.
public protocol RemoteDialer: Sendable {
    func connect(host: String, port: UInt16, timeout: Duration) async throws -> any ByteStream
}

public struct DirectDialer: RemoteDialer {
    public init() {}
    public func connect(host: String, port: UInt16, timeout: Duration) async throws -> any ByteStream {
        try await NetConnection.connect(host: host, port: port, timeout: timeout)
    }
}

extension NetConnection: ByteStream {}

/// A connected socket file descriptor as a `ByteStream`, using DispatchIO (no polling). Takes
/// ownership: the descriptor is closed on `cancel()` or when the stream is released.
public final class FileDescriptorStream: ByteStream, @unchecked Sendable {
    private let io: DispatchIO
    public let remoteHost: String?

    public init(fileDescriptor fd: Int32, remoteHost: String? = nil) {
        self.remoteHost = remoteHost
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: NetConnection.queue) { _ in close(fd) }
        io.setLimit(lowWater: 1)
    }

    deinit { io.close(flags: .stop) }

    public func readExactly(_ n: Int) async throws -> Data {
        if n == 0 { return Data() }
        return try await withCheckedThrowingContinuation { cont in
            var buffer = Data()
            io.read(offset: 0, length: n, queue: NetConnection.queue) { done, chunk, error in
                if let chunk, !chunk.isEmpty { buffer.append(contentsOf: chunk) }
                guard done else { return }
                if error != 0 { cont.resume(throwing: POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)) }
                else if buffer.count == n { cont.resume(returning: buffer) }
                else { cont.resume(throwing: RemoteError.connectionClosed) }
            }
        }
    }

    public func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let payload = data.withUnsafeBytes { DispatchData(bytes: $0) }
            io.write(offset: 0, data: payload, queue: NetConnection.queue) { done, _, error in
                guard done else { return }
                if error != 0 { cont.resume(throwing: POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)) }
                else { cont.resume() }
            }
        }
    }

    public func cancel() { io.close(flags: .stop) }
}
