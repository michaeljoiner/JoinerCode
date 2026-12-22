import Foundation
import JoinerProtocol

/// Forwards tool calls to the daemon over its unix socket (newline-delimited JSON).
/// One short connection per call keeps the bridge stateless and crash-proof.
public struct SocketToolBackend: ToolBackend {
    public let socketURL: URL
    public let sessionID: String?
    public let clientVersion: String
    /// The session's MCP token (`JOINER_SESSION_TOKEN`); sent in the hello so the daemon accepts the call.
    public let sessionToken: String?
    private let catalog: [String: ToolDefinition]

    public init(socketURL: URL, sessionID: String?, clientVersion: String = "mcp-0.1", sessionToken: String? = nil,
                catalog: [ToolDefinition] = ToolCatalog.all) {
        self.socketURL = socketURL
        self.sessionID = sessionID
        self.clientVersion = clientVersion
        self.sessionToken = sessionToken
        self.catalog = Dictionary(catalog.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Seconds to wait for the daemon: the catalog timeout, extended by the call's own timeoutSeconds.
    static func timeout(for name: String, argumentsJSON: String, catalog: [String: ToolDefinition]) -> Double {
        let base = catalog[name]?.timeoutSeconds ?? 120
        if let t = JSONValue.parse(argumentsJSON)?["timeoutSeconds"]?.doubleValue, t > 0 { return max(base, t + 60) }
        return base
    }

    public func call(name: String, argumentsJSON: String) async -> ToolCallResult {
        let requestID = UUID().uuidString
        let timeout = Self.timeout(for: name, argumentsJSON: argumentsJSON, catalog: catalog)
        let lines: [Data]
        do {
            lines = [
                try JoinerWire.line(CommandEnvelope(command: .hello(ClientHello(client: .cli, clientVersion: clientVersion, sessionToken: sessionToken)))),
                try JoinerWire.line(CommandEnvelope(requestID: requestID, command: .callTool(sessionID: sessionID, name: name, argumentsJSON: argumentsJSON))),
            ]
        } catch {
            return .failure("Could not encode tool call: \(error)")
        }
        let path = socketURL.path(percentEncoded: false)
        // A read-only call that never reached the daemon, or lost it before any reply (a daemon
        // restart), is safe to send once more.
        let attempts = catalog[name]?.annotations.readOnly == true ? 2 : 1
        let cancel = CancelPipe()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<ToolCallResult, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    var outcome = Self.attempt(path: path, lines: lines, requestID: requestID, timeout: timeout, cancel: cancel)
                    if attempts > 1, outcome.retryable {
                        usleep(500_000)
                        outcome = Self.attempt(path: path, lines: lines, requestID: requestID, timeout: timeout, cancel: cancel)
                    }
                    cont.resume(returning: outcome.result)
                }
            }
        } onCancel: {
            cancel?.fire()
        }
    }

    // MARK: Blocking socket work

    static func roundTrip(path: String, lines: [Data], requestID: String, timeout: Double, cancel: CancelPipe?) -> ToolCallResult {
        attempt(path: path, lines: lines, requestID: requestID, timeout: timeout, cancel: cancel).result
    }

    /// One round trip. `retryable` is true when no answer came back because the daemon was not
    /// reachable or the connection ended (a restart); only read-only tools are sent again.
    static func attempt(path: String, lines: [Data], requestID: String, timeout: Double,
                        cancel: CancelPipe?) -> (result: ToolCallResult, retryable: Bool) {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < capacity else { return (.failure("Socket path too long: \(path)"), false) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
            raw[pathBytes.count] = 0
        }
        // Nothing has been sent yet, so any tool may wait out a daemon restart here.
        var problem: Int32 = 0
        let open: () -> Int32? = {
            let s = socket(AF_UNIX, SOCK_STREAM, 0)
            guard s >= 0 else { problem = errno; return nil }
            var one: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let rc = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            if rc == 0 { return s }
            problem = errno
            close(s)
            return nil
        }
        guard let fd = RestartGap.connect(socket: path, open) else {
            return (.failure("JoinerCode is not reachable at \(path) (\(String(cString: strerror(problem)))). Start the JoinerCode app or joinerd."), true)
        }
        defer { close(fd) }

        for line in lines where !writeAll(fd, line) {
            return (.failure("Lost connection to JoinerCode while sending the request."), true)
        }

        let deadline = Date().addingTimeInterval(timeout)
        var framer = LineFramer()
        var buf = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return (.failure("Timed out after \(Int(timeout)) seconds waiting for JoinerCode to finish the tool call."), false) }
            var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
            if let cancel { fds.append(pollfd(fd: cancel.readFD, events: Int16(POLLIN), revents: 0)) }
            let ms = Int32(min(remaining * 1000, Double(Int32.max / 2)))
            let n = poll(&fds, nfds_t(fds.count), ms)
            if n < 0 { if errno == EINTR { continue }; return (.failure("poll failed: \(String(cString: strerror(errno)))"), false) }
            if n == 0 { continue }
            if fds.count > 1, fds[1].revents != 0 { return (.failure("Tool call cancelled."), false) }
            let got = read(fd, &buf, buf.count)
            if got < 0 { if errno == EINTR { continue }; return (.failure("Read error from JoinerCode: \(String(cString: strerror(errno)))"), true) }
            if got == 0 { return (.failure("JoinerCode closed the connection before the tool finished."), true) }
            for line in framer.append(Data(buf[0..<got])) {
                if let r = parse(line: line, requestID: requestID) { return (r, false) }
            }
        }
    }

    /// Returns a result when `line` answers our request; nil for unrelated events.
    static func parse(line: Data, requestID: String) -> ToolCallResult? {
        let head = line.prefix(48)
        guard head.range(of: Data("toolResult".utf8)) != nil || head.range(of: Data("reply".utf8)) != nil,
              let event = try? JoinerWire.decoder.decode(ServerEvent.self, from: line) else { return nil }
        switch event {
        case .toolResult(let rid, let ok, let contentJSON) where rid == requestID:
            return .fromContentJSON(contentJSON, ok: ok)
        case .reply(let rid, let ok, let error, _) where rid == requestID && !ok:
            return .failure(error ?? "JoinerCode rejected the tool call.")
        default: return nil
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
    }
}

/// Self-pipe used to wake a blocked poll when the calling task is cancelled.
final class CancelPipe: Sendable {
    let readFD: Int32
    private let writeFD: Int32

    init?() {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        readFD = fds[0]; writeFD = fds[1]
    }

    func fire() { var b: UInt8 = 1; _ = write(writeFD, &b, 1) }
    deinit { close(readFD); close(writeFD) }
}
