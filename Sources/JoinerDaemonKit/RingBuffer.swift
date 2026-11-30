import Foundation

/// Fixed-capacity byte ring that grows lazily, so idle sessions don't each hold 4 MB.
public struct RingBuffer: Sendable {
    public let capacity: Int
    private var storage: [UInt8] = []
    private var head = 0   // index of the oldest byte once storage is full

    /// A live attach replays at most the last 512 KB (`ReplayPlanner.liveCap`) and the whole run is in
    /// the transcript on disk, so 1 MB covers every reader with room to spare. It was 4 MB: up to 56 MB
    /// for 14 busy agents in a daemon budgeted at 40 MB.
    public static let defaultCapacity = 1024 * 1024

    public init(capacity: Int = RingBuffer.defaultCapacity) { self.capacity = max(1, capacity) }

    public var count: Int { storage.count }

    /// Called for every PTY read, so it copies with memcpy rather than through Data slices.
    public mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        if data.count >= capacity {
            storage = Array(data.suffix(capacity)); head = 0
            return
        }
        data.withUnsafeBytes { (whole: UnsafeRawBufferPointer) in
            var src = whole
            if storage.count < capacity {
                let take = min(capacity - storage.count, src.count)
                storage.append(contentsOf: UnsafeRawBufferPointer(rebasing: src[..<take]))
                src = UnsafeRawBufferPointer(rebasing: src[take...])
                if src.isEmpty { return }
                head = 0
            }
            // Full: overwrite the oldest bytes.
            guard let from = src.baseAddress else { return }
            let n = src.count
            let first = min(n, capacity - head)
            let start = head
            storage.withUnsafeMutableBytes { dst in
                guard let to = dst.baseAddress else { return }
                (to + start).copyMemory(from: from, byteCount: first)
                if first < n { to.copyMemory(from: from + first, byteCount: n - first) }
            }
            head = (head + n) % capacity
        }
    }

    /// The newest `n` bytes (all of them when fewer are buffered), oldest first.
    public func suffix(_ n: Int) -> Data {
        let take = min(max(0, n), storage.count)
        guard take > 0 else { return Data() }
        if storage.count < capacity || head == 0 { return Data(storage[(storage.count - take)...]) }
        // Full: the newest byte is just before `head`.
        if take <= head { return Data(storage[(head - take)..<head]) }
        var d = Data(capacity: take)
        d.append(contentsOf: storage[(capacity - (take - head))...])
        d.append(contentsOf: storage[..<head])
        return d
    }

    /// All buffered bytes, oldest first.
    public func contents() -> Data {
        if storage.count < capacity || head == 0 { return Data(storage) }
        var d = Data(capacity: storage.count)
        d.append(contentsOf: storage[head...])
        d.append(contentsOf: storage[..<head])
        return d
    }
}
