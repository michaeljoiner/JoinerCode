import Foundation
import Synchronization

/// A JSON object that can cross actor boundaries. Values come from JSONSerialization, so they are
/// plain strings, numbers, bools, arrays and dictionaries. Never mutated after it is shared.
public struct JSONObject: @unchecked Sendable, ExpressibleByDictionaryLiteral {
    public var dict: [String: Any]

    public init(_ dict: [String: Any] = [:]) { self.dict = dict }
    public init(dictionaryLiteral elements: (String, Any)...) {
        var d: [String: Any] = [:]
        for (k, v) in elements { d[k] = v }
        dict = d
    }

    public subscript(key: String) -> Any? { dict[key] }
    public var isEmpty: Bool { dict.isEmpty }

    public func string(_ k: String) -> String? { dict[k] as? String }
    public func int(_ k: String) -> Int? {
        guard let n = dict[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.intValue
    }
    public func double(_ k: String) -> Double? {
        guard let n = dict[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }
    public func bool(_ k: String) -> Bool? {
        guard let n = dict[k] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    public func object(_ k: String) -> JSONObject? { (dict[k] as? [String: Any]).map(JSONObject.init) }
    public func array(_ k: String) -> [JSONObject] { (dict[k] as? [[String: Any]])?.map(JSONObject.init) ?? [] }
    public func rawArray(_ k: String) -> [Any] { dict[k] as? [Any] ?? [] }
    public func stringArray(_ k: String) -> [String] { (dict[k] as? [Any])?.compactMap { $0 as? String } ?? [] }
}

public struct CDPEvent: Sendable {
    public let method: String
    public let params: JSONObject
    public let sessionId: String?
}

public enum CDPError: Error, CustomStringConvertible, Sendable {
    case closed
    case timeout(method: String)
    case remote(method: String, code: Int, message: String)
    case invalidMessage

    public var description: String {
        switch self {
        case .closed: return "The browser connection closed."
        case .timeout(let m): return "Browser did not answer \(m) in time."
        case .remote(let m, _, let msg): return "\(m) failed: \(msg)"
        case .invalidMessage: return "Browser sent an unreadable message."
        }
    }
}

/// NUL-terminated message framing used by `--remote-debugging-pipe`.
public struct CDPFrameDecoder: Sendable {
    private var buffer = Data()
    /// Bytes at the front of `buffer` already searched for a NUL. A 20 MB message arriving in 64 KB
    /// reads is then scanned once overall, not once per read.
    private var scanned = 0
    public init() {}

    /// Bytes held for an incomplete message (for tests).
    var pendingBytes: Int { buffer.count }
    var scannedBytes: Int { scanned }

    /// Feeds bytes and returns every complete message found so far (without the NUL).
    public mutating func feed(_ data: Data) -> [Data] {
        buffer.append(data)
        return drain()
    }

    mutating func feed(bytes: UnsafeRawBufferPointer) -> [Data] {
        buffer.append(contentsOf: bytes)
        return drain()
    }

    private mutating func drain() -> [Data] {
        var out: [Data] = []
        var start = buffer.startIndex
        var search = buffer.startIndex + scanned
        while search < buffer.endIndex, let idx = buffer[search...].firstIndex(of: 0) {
            if idx > start { out.append(Data(buffer[start..<idx])) }
            start = idx + 1
            search = start
        }
        if start > buffer.startIndex { buffer = Data(buffer[start...]) }
        // Whatever is left holds no NUL.
        scanned = buffer.count
        return out
    }

    public static func encode(_ message: [String: Any]) throws -> Data {
        var d = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        d.append(0)
        return d
    }
}

/// Talks CDP over a pair of pipe file descriptors. One connection per Chrome process.
///
/// Nothing on the hot path runs on this actor: messages are parsed on the read queue, replies are
/// resumed from there, events are routed by session to the context that owns the tab, and writes go
/// through one serial queue. A large snapshot reply or one agent's chatty page no longer stalls
/// every other agent's commands.
public actor CDPConnection {
    private let ids = Atomic<Int>(0)
    /// Replies being waited for, behind a lock: any thread may add, take or fail one.
    private let replies = PendingReplies()
    private let router = EventRouter()
    private let writer: PipeWriter
    private let reading = ReadSourceBox()
    private var onClose: (@Sendable () -> Void)?

    public nonisolated var isClosed: Bool { router.isClosed }

    private init(writeFD: Int32, onClose: (@Sendable () -> Void)?) {
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        self.writer = PipeWriter(fd: writeFD)
        self.onClose = onClose
    }

    /// `readFD` is the end Chrome writes to; `writeFD` is the end Chrome reads from.
    public static func make(readFD: Int32, writeFD: Int32, onClose: (@Sendable () -> Void)? = nil) -> CDPConnection {
        let conn = CDPConnection(writeFD: writeFD, onClose: onClose)
        let replies = conn.replies, router = conn.router
        let reader = FrameReader()
        let src = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: DispatchQueue(label: "joiner.cdp.read"))
        src.setEventHandler {
            switch reader.read(readFD) {
            case .messages(let ms): for m in ms { dispatch(m, replies: replies, router: router) }
            case .again: break
            case .end: src.cancel()
            }
        }
        src.setCancelHandler {
            Darwin.close(readFD)
            Task { await conn.markClosed() }
        }
        conn.reading.set(src)
        src.resume()
        return conn
    }

    /// Runs on the read queue: resumes the waiting command or routes the event.
    private static func dispatch(_ data: Data, replies: PendingReplies, router: EventRouter) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let id = (obj["id"] as? NSNumber)?.intValue {
            guard let p = replies.take(id) else { return }
            if let err = obj["error"] as? [String: Any] {
                let code = (err["code"] as? NSNumber)?.intValue ?? 0
                p.cont.resume(throwing: CDPError.remote(method: p.method, code: code, message: err["message"] as? String ?? "unknown error"))
            } else {
                p.cont.resume(returning: JSONObject(obj["result"] as? [String: Any] ?? [:]))
            }
        } else if let method = obj["method"] as? String {
            router.deliver(CDPEvent(method: method, params: JSONObject(obj["params"] as? [String: Any] ?? [:]),
                                    sessionId: obj["sessionId"] as? String))
        }
    }

    private nonisolated func encode(_ method: String, _ params: JSONObject, sessionId: String?) throws -> (Int, Data) {
        let id = ids.add(1, ordering: .relaxed).newValue
        var msg: [String: Any] = ["id": id, "method": method]
        if !params.isEmpty { msg["params"] = params.dict }
        if let sessionId { msg["sessionId"] = sessionId }
        return (id, try CDPFrameDecoder.encode(msg))
    }

    /// Sends one command and waits for its reply. The timeout is armed before the write, so a write
    /// stuck on a stalled Chrome still fails in time.
    public nonisolated func send(_ method: String, _ params: JSONObject = [:], sessionId: String? = nil,
                                 timeout: Duration = .seconds(30)) async throws -> JSONObject {
        if router.isClosed { throw CDPError.closed }
        let (id, data) = try encode(method, params, sessionId: sessionId)
        let replies = self.replies, writer = self.writer
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONObject, Error>) in
            replies.add(id, method: method, cont)
            let timer = Task {
                try? await Task.sleep(for: timeout)
                if Task.isCancelled { return }
                replies.fail(id, CDPError.timeout(method: method))
            }
            replies.setTimer(id, timer)
            writer.write(data) { replies.fail(id, CDPError.closed) }
        }
    }

    /// Sends a command without waiting for its reply (the reply is dropped). For the event pump:
    /// continuing a paused request or acking a frame must not hold up the next event.
    public nonisolated func post(_ method: String, _ params: JSONObject = [:], sessionId: String? = nil) {
        guard !router.isClosed, let encoded = try? encode(method, params, sessionId: sessionId) else { return }
        writer.write(encoded.1) {}
    }

    /// All events from every session. Subscribe before sending the commands that cause them.
    public func events() -> AsyncStream<CDPEvent> { router.add(everything: true).stream }

    /// Browser-level events plus the events of the sessions routed to this subscriber (`route`).
    public func routedEvents() -> (id: UUID, stream: AsyncStream<CDPEvent>) { router.add(everything: false) }

    /// Sends `session`'s events to `subscriber`. Route a tab's session before enabling its domains.
    public nonisolated func route(session: String, to subscriber: UUID) { router.route(session, to: subscriber) }
    public nonisolated func unroute(session: String) { router.unroute(session) }
    public nonisolated func unsubscribe(_ subscriber: UUID) { router.remove(subscriber) }

    public func terminate() {
        reading.cancel()
        markClosed()
    }

    private func markClosed() {
        guard router.close() else { return }
        writer.close()
        replies.failAll(CDPError.closed)
        onClose?()
        onClose = nil
    }
}

/// Reads the pipe into one buffer allocated once; only the read queue touches it.
private final class FrameReader: @unchecked Sendable {
    enum Outcome { case messages([Data]), again, end }
    private var decoder = CDPFrameDecoder()
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1024, alignment: 1)
    deinit { buffer.deallocate() }

    func read(_ fd: Int32) -> Outcome {
        let n = Darwin.read(fd, buffer.baseAddress, buffer.count)
        if n > 0 { return .messages(decoder.feed(bytes: UnsafeRawBufferPointer(start: buffer.baseAddress, count: n))) }
        if n < 0 && (errno == EINTR || errno == EAGAIN) { return .again }
        return .end
    }
}

private final class ReadSourceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    func set(_ s: DispatchSourceRead) { lock.withLock { source = s } }
    func cancel() { lock.withLock { source }?.cancel() }
}

/// Serializes writes on one queue, so two large commands never interleave and the fd is never
/// closed while a write is on it.
final class PipeWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "joiner.cdp.write")
    private let fd: Int32
    private var closed = false   // queue only

    init(fd: Int32) { self.fd = fd }

    func write(_ data: Data, failed: @escaping @Sendable () -> Void) {
        queue.async {
            if self.closed || !Self.writeAll(self.fd, data) { failed() }
        }
    }

    func close() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            Darwin.close(self.fd)
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var p = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let n = Darwin.write(fd, p, left)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN { usleep(1000); continue }
                    return false
                }
                p += n
                left -= n
            }
            return true
        }
    }
}

/// Event subscribers and which one owns each CDP session. Browser-level events (no session) go to
/// everyone; a session's events go to its owner, plus subscribers that take everything.
final class EventRouter: @unchecked Sendable {
    private struct Sub { var cont: AsyncStream<CDPEvent>.Continuation; var everything: Bool }
    private let lock = NSLock()
    private var subs: [UUID: Sub] = [:]
    private var owner: [String: UUID] = [:]
    private var closed = false

    var isClosed: Bool { lock.withLock { closed } }

    func add(everything: Bool) -> (id: UUID, stream: AsyncStream<CDPEvent>) {
        let (stream, cont) = AsyncStream<CDPEvent>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        let accepted = lock.withLock { () -> Bool in
            if closed { return false }
            subs[id] = Sub(cont: cont, everything: everything)
            return true
        }
        if !accepted { cont.finish(); return (id, stream) }
        cont.onTermination = { [weak self] _ in self?.remove(id) }
        return (id, stream)
    }

    func remove(_ id: UUID) {
        let sub = lock.withLock { () -> Sub? in
            owner = owner.filter { $0.value != id }
            return subs.removeValue(forKey: id)
        }
        sub?.cont.finish()
    }

    func route(_ session: String, to id: UUID) { lock.withLock { owner[session] = id } }
    func unroute(_ session: String) { lock.withLock { _ = owner.removeValue(forKey: session) } }

    /// Routed subscribers for tests.
    func owner(of session: String) -> UUID? { lock.withLock { owner[session] } }

    func deliver(_ e: CDPEvent) {
        var targets: [AsyncStream<CDPEvent>.Continuation] = []
        lock.withLock {
            if let sid = e.sessionId {
                if let o = owner[sid], let s = subs[o], !s.everything { targets.append(s.cont) }
                for s in subs.values where s.everything { targets.append(s.cont) }
            } else {
                targets = subs.values.map(\.cont)
            }
        }
        for c in targets { c.yield(e) }
    }

    /// Finishes every subscriber. True the first time.
    func close() -> Bool {
        let all = lock.withLock { () -> [Sub]? in
            if closed { return nil }
            closed = true
            defer { subs.removeAll(); owner.removeAll() }
            return Array(subs.values)
        }
        guard let all else { return false }
        for s in all { s.cont.finish() }
        return true
    }
}

/// CDP replies waited for, keyed by command id. Any executor may add, take or fail one.
final class PendingReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Int: (method: String, cont: CheckedContinuation<JSONObject, Error>, timer: Task<Void, Never>?)] = [:]

    func add(_ id: Int, method: String, _ cont: CheckedContinuation<JSONObject, Error>) {
        lock.lock(); waiting[id] = (method, cont, nil); lock.unlock()
    }

    func setTimer(_ id: Int, _ timer: Task<Void, Never>) {
        lock.lock()
        if waiting[id] != nil { waiting[id]?.timer = timer; lock.unlock() } else { lock.unlock(); timer.cancel() }
    }

    /// The waiter for `id`, removed, its timer cancelled; resume it.
    func take(_ id: Int) -> (method: String, cont: CheckedContinuation<JSONObject, Error>)? {
        lock.lock()
        let w = waiting.removeValue(forKey: id)
        lock.unlock()
        w?.timer?.cancel()
        return w.map { ($0.method, $0.cont) }
    }

    func fail(_ id: Int, _ error: Error) { take(id)?.cont.resume(throwing: error) }

    func failAll(_ error: Error) {
        lock.lock()
        let all = waiting
        waiting.removeAll()
        lock.unlock()
        for (_, w) in all { w.timer?.cancel(); w.cont.resume(throwing: error) }
    }
}
