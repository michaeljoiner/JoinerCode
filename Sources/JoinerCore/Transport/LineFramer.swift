import Foundation

/// Splits a byte stream into newline-delimited frames. Safe against partial reads:
/// feed it whatever `read()` returns and pull complete lines out one at a time.
///
/// Consumed lines advance a start offset; the buffer is compacted only when the consumed part is at
/// least half of it, so a read holding many events costs one pass instead of a memmove per line.
public struct LineFramer: Sendable {
    private var buffer: [UInt8] = []
    /// First byte not yet returned.
    private var start = 0
    /// Bytes before this index (and at or after `start`) are known to hold no newline.
    private var scanFrom = 0
    public let maxLineBytes: Int
    public private(set) var overflowed = false

    /// Capacity kept after the buffer empties; a bigger one (after a large snapshot) is released.
    private static let keepCapacity = 256 * 1024

    public init(maxLineBytes: Int = 16 * 1024 * 1024) { self.maxLineBytes = maxLineBytes }

    public mutating func append(_ data: Data) {
        data.withUnsafeBytes { append($0) }
    }

    /// Appends raw bytes (a read buffer) without an intermediate `Data`.
    public mutating func append(_ bytes: UnsafeRawBufferPointer) {
        guard !bytes.isEmpty else { return }
        compactIfWorthIt()
        buffer.append(contentsOf: bytes)
    }

    /// Next complete non-empty line (without the newline), or nil if none is buffered yet.
    public mutating func nextLine() -> Data? {
        while true {
            let from = max(scanFrom, start)
            let nl: Int? = buffer.withUnsafeBufferPointer { b in
                guard let base = b.baseAddress, from < b.count,
                      let hit = memchr(base + from, 0x0A, b.count - from) else { return nil }
                return base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
            }
            guard let nl else {
                scanFrom = buffer.count
                if buffer.count - start > maxLineBytes { overflowed = true; reset() }
                return nil
            }
            let lineStart = start
            start = nl + 1
            scanFrom = start
            let length = nl - lineStart
            let skip = length == 0 || (length == 1 && buffer[lineStart] == 0x0D)
            let line = skip ? nil : Data(buffer[lineStart..<nl])
            if start == buffer.count { reset() }
            if let line { return line }
        }
    }

    /// Appends and returns every complete line now available.
    public mutating func push(_ data: Data) -> [Data] {
        append(data)
        var out: [Data] = []
        while let l = nextLine() { out.append(l) }
        return out
    }

    /// Takes whatever bytes are buffered but not yet framed (used when a connection switches to raw mode).
    public mutating func drainRemainder() -> Data {
        let d = start < buffer.count ? Data(buffer[start...]) : Data()
        reset()
        return d
    }

    private mutating func reset() {
        buffer.removeAll(keepingCapacity: buffer.capacity <= Self.keepCapacity)
        start = 0; scanFrom = 0
    }

    private mutating func compactIfWorthIt() {
        guard start > 0, start * 2 >= buffer.count else { return }
        buffer.removeSubrange(0..<start)
        scanFrom = max(0, scanFrom - start)
        start = 0
    }
}
