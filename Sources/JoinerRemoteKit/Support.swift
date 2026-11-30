import Foundation

/// Small lock-protected box for state shared between callbacks and tasks.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL string: String) {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let d = Data(base64Encoded: s) else { return nil }
        self = d
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// Multicast helper for AsyncStreams.
final class Fanout<Element: Sendable>: Sendable {
    private let conts = Locked<[UUID: AsyncStream<Element>.Continuation]>([:])

    func stream(initial: Element? = nil) -> AsyncStream<Element> {
        AsyncStream { cont in
            let id = UUID()
            conts.withLock { $0[id] = cont }
            if let initial { cont.yield(initial) }
            cont.onTermination = { [conts] _ in conts.withLock { $0[id] = nil } }
        }
    }

    func yield(_ e: Element) {
        let all = conts.withLock { Array($0.values) }
        for c in all { c.yield(e) }
    }

    func finish() {
        let all = conts.withLock { c -> [AsyncStream<Element>.Continuation] in
            let v = Array(c.values); c.removeAll(); return v
        }
        for c in all { c.finish() }
    }
}
