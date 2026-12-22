import Foundation
import Darwin
import Synchronization
import CryptoKit
import JoinerProtocol
import JoinerCore

// Claude Code can send a hook as an HTTP POST (`"type": "http"`) instead of running a command. For the
// hook that fires after every tool call that saves a process spawn (about 6 ms of fork and exec each).
// This is a small listener on 127.0.0.1 inside joinerd for those posts.
//
//   POST /hook/<session id>/<event>      header X-Joiner-Token: <secret>      body: the hook's JSON
//
// The secret is random, kept with the port for the next daemon (mode 600), and only written into the settings file of a session the daemon
// launches (mode 600 in the session's folder), so another local user's process can't feed it hooks.
// Only loopback connects (the socket is bound to it). A request is read within a few seconds, with a body
// of at most 2 MB, or the connection is dropped. Nothing here ticks: an accept source and one deadline
// per open connection.

/// Where Claude posts its hooks and how it proves it is Claude.
public struct HTTPHookEndpoint: Sendable, Equatable {
    public var baseURL: String
    public var token: String
    /// The URL for one session's event.
    public func url(sessionID: String, event: String) -> String { "\(baseURL)/hook/\(sessionID)/\(event)" }
    public static let tokenHeader = "X-Joiner-Token"
}

/// Parses the one kind of request the listener takes. Pure, so tests need no socket.
enum HTTPHookRequest {
    struct Parsed: Equatable {
        var sessionID: String
        var event: String
        var token: String?
        var body: Data
    }
    enum Outcome: Equatable {
        case parsed(Parsed)
        case needMore
        case reject(Int)
    }

    static let maxBody = 2 << 20
    static let maxHead = 16 << 10
    /// Hook events this endpoint accepts.
    static let allowedEvents: Set<String> = ["PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "Stop", "StopFailure",
                                             "SessionStart", "SessionEnd", "SubagentStart", "SubagentStop", "Notification",
                                             "PreCompact", "PostCompact"]

    static func parse(_ data: Data) -> Outcome {
        let marker = Data("\r\n\r\n".utf8)
        guard let end = data.range(of: marker) else { return data.count > maxHead ? .reject(431) : .needMore }
        guard end.lowerBound <= maxHead else { return .reject(431) }
        guard let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return .reject(400) }
        var lines = head.components(separatedBy: "\r\n")
        let request = lines.removeFirst().split(separator: " ")
        guard request.count >= 2, request[0] == "POST" else { return .reject(405) }
        let path = request[1].split(separator: "/").map(String.init)
        guard path.count == 3, path[0] == "hook", allowedEvents.contains(path[2]),
              !path[1].isEmpty, path[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return .reject(404) }
        var length = 0
        var token: String?
        for l in lines {
            guard let colon = l.firstIndex(of: ":") else { continue }
            let name = l[..<colon].lowercased()
            let value = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length" { guard let n = Int(value), n >= 0 else { return .reject(400) }; length = n }
            if name == HTTPHookEndpoint.tokenHeader.lowercased() { token = value }
        }
        guard length <= maxBody else { return .reject(413) }
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= length else { return .needMore }
        return .parsed(Parsed(sessionID: path[1], event: path[2], token: token, body: Data(data[bodyStart..<(bodyStart + length)])))
    }

    static func response(status: Int, json: String = "{}") -> Data {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 405: "Method Not Allowed",
                      413: "Payload Too Large", 431: "Request Header Fields Too Large"][status] ?? "Error"
        let body = status == 200 ? json : "{}"
        return Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
    }

    /// Constant-time comparison.
    static func tokensMatch(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        let x = Array(SHA256.hash(data: Data(a.utf8))), y = Array(SHA256.hash(data: Data(b.utf8)))
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}

/// The loopback listener. Create with `start`, answer on `queue`.
final class HTTPHookListener: @unchecked Sendable {
    let endpoint: HTTPHookEndpoint
    private let fd: Int32
    private let source: DispatchSourceRead
    private let queue: DispatchQueue
    private let handle: @Sendable (HTTPHookRequest.Parsed, @escaping @Sendable (String?) -> Void) -> Void
    private var connections: [Int32: HTTPHookConnection] = [:]

    /// `handle` runs on `queue` with a parsed request and answers by calling its completion with the
    /// response JSON (nil for `{}`).
    /// `saved`: a file (mode 600) with the last endpoint, so agents that outlive a daemon still reach the next one.
    init?(queue: DispatchQueue, saved: URL? = nil, handle: @escaping @Sendable (HTTPHookRequest.Parsed, @escaping @Sendable (String?) -> Void) -> Void) {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        let last = saved.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        addr.sin_port = (last?.port ?? 0).bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        func tryBind() -> Int32 {
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        var bound = tryBind()
        if bound != 0, last != nil { addr.sin_port = 0; bound = tryBind() }   // someone took the port meanwhile
        guard bound == 0, listen(s, 16) == 0 else { close(s); return nil }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
        }
        guard named == 0 else { close(s); return nil }
        _ = fcntl(s, F_SETFL, O_NONBLOCK)
        let port = UInt16(bigEndian: out.sin_port)
        var secret = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, secret.count, &secret) == errSecSuccess else { close(s); return nil }
        let token = last?.token ?? secret.map { String(format: "%02x", $0) }.joined()
        self.endpoint = HTTPHookEndpoint(baseURL: "http://127.0.0.1:\(port)", token: token)
        if let saved, let d = try? JSONEncoder().encode(Saved(port: port, token: token)) {
            let fd = open(saved.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd >= 0 { UnixSocket.writeAll(fd, d); close(fd) }
        }
        self.fd = s
        self.queue = queue
        self.handle = handle
        self.source = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll() }
        source.setCancelHandler { close(s) }
        source.resume()
    }

    private struct Saved: Codable { var port: UInt16; var token: String }

    func stop() {
        source.cancel()
        for c in connections.values { c.close() }
        connections.removeAll()
    }

    private func acceptAll() {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { return }
            _ = fcntl(c, F_SETFL, O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let conn = HTTPHookConnection(fd: c, queue: queue)
            connections[c] = conn
            conn.onData = { [weak self, weak conn] in
                guard let self, let conn else { return }
                switch HTTPHookRequest.parse(conn.buffer) {
                case .needMore: return
                case .reject(let code): conn.finish(HTTPHookRequest.response(status: code)); self.connections[c] = nil
                case .parsed(let req):
                    conn.suspendReading()
                    guard HTTPHookRequest.tokensMatch(req.token, self.endpoint.token) else {
                        conn.finish(HTTPHookRequest.response(status: 401)); self.connections[c] = nil; return
                    }
                    self.handle(req) { [weak self, weak conn] json in
                        guard let self, let conn else { return }
                        self.queue.async {
                            conn.finish(HTTPHookRequest.response(status: 200, json: json ?? "{}"))
                            self.connections[c] = nil
                        }
                    }
                }
            }
            conn.onClose = { [weak self] in self?.connections[c] = nil }
            conn.start()
        }
    }
}

/// One accepted connection: reads until the request is whole, gets one answer, closes.
final class HTTPHookConnection: @unchecked Sendable {
    let fd: Int32
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var deadline: DispatchWorkItem?
    private var closed = false
    var buffer = Data()
    var onData: (() -> Void)?
    var onClose: (() -> Void)?

    init(fd: Int32, queue: DispatchQueue) { self.fd = fd; self.queue = queue }

    func start() {
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in self?.readable() }
        // The descriptor closes only once the source is cancelled (closing it earlier traps in libdispatch).
        let fd = self.fd
        s.setCancelHandler { Darwin.close(fd) }
        source = s
        s.resume()
        // The whole request arrives within a few seconds, or the connection goes.
        let w = DispatchWorkItem { [weak self] in self?.close() }
        deadline = w
        queue.asyncAfter(deadline: .now() + 5, execute: w)
    }

    /// The request is whole: stop reading while the daemon answers.
    func suspendReading() {
        guard let s = source, !suspended else { return }
        s.suspend(); suspended = true
    }
    private var suspended = false

    private func readable() {
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                buffer.append(contentsOf: buf[0..<n])
                if buffer.count > HTTPHookRequest.maxBody + HTTPHookRequest.maxHead { close(); return }
                continue
            }
            if n == 0 { close(); return }
            if errno == EAGAIN || errno == EINTR { break }
            close(); return
        }
        onData?()
    }

    func finish(_ response: Data) {
        guard !closed else { return }
        response.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n > 0 { sent += n } else if n < 0, errno == EINTR { continue } else { break }
            }
        }
        close()
    }

    func close() {
        guard !closed else { return }
        closed = true
        deadline?.cancel(); deadline = nil
        if let s = source {
            if suspended { s.resume(); suspended = false }
            s.cancel(); source = nil   // its cancel handler closes the descriptor
        } else {
            Darwin.close(fd)
        }
        onClose?()
    }
}

extension Daemon {
    /// The endpoint Claude posts hooks to, started on first use. Nil unless `JOINER_HTTP_HOOKS=1` (off by
    /// default until it has run against a real Claude), and when it can't bind. Safe from any thread.
    public var httpHookEndpoint: HTTPHookEndpoint? {
        guard ProcessInfo.processInfo.environment["JOINER_HTTP_HOOKS"] == "1" else { return nil }
        return chat.httpHooks.withLock { slot -> HTTPHookEndpoint? in
            if let l = slot { return l.endpoint }
            let listener = HTTPHookListener(queue: queue, saved: config.stateURL.deletingLastPathComponent().appending(path: "http-hooks.json")) { [weak self] req, done in
                guard let self else { done(nil); return }
                self.handleHTTPHook(req, done)
            }
            slot = listener
            return listener?.endpoint
        }
    }

    /// A hook arrived over HTTP (daemon queue): applied like one that came through the socket. PostToolUse
    /// answers with what is queued for the agent as `additionalContext`.
    func handleHTTPHook(_ req: HTTPHookRequest.Parsed, _ done: @escaping @Sendable (String?) -> Void) {
        guard let s = sessions[req.sessionID], s.state != .exited else { done(nil); return }
        applyHook(sessionID: req.sessionID, event: req.event, payload: req.body)
        guard req.event == "PostToolUse" || req.event == "UserPromptSubmit" else { done(nil); return }
        var text: String?
        if let t = status.sessions[req.sessionID]?.delivery.drain(keepUser: contextKeepsUser(req.sessionID)) { text = t }
        hookQueueChanged(req.sessionID)
        guard let text else { done(nil); return }
        let out: [String: Any] = ["hookSpecificOutput": ["hookEventName": req.event, "additionalContext": text]]
        let json = (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
        done(json)
    }
}
