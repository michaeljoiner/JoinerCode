import Foundation

/// The events a reconnecting phone may have missed, by sequence number.
///
/// System snapshots arrive every few seconds and only the newest one matters, so they are kept
/// apart as a single latest frame instead of filling the ring. With them in it, 2000 entries held
/// about 1.5 hours of mostly system frames (a couple of MB) and pushed real events out sooner.
///
/// A snapshot is a full baseline, so recording one drops everything before it. The ring is capped by
/// count and by bytes, whichever bites first; the newest entry is always kept.
struct ReplayRing {
    let capacity: Int
    let maxBytes: Int
    /// `legacy`: the same event rewritten for older phone builds, only when it differs (`ClientCompatibility`).
    private var items: [(seq: UInt64, data: Data, legacy: Data?)] = []
    /// Index of the oldest live entry in `items` (dropped entries are compacted in batches).
    private var head = 0
    private var latestSystem: (seq: UInt64, data: Data)?
    /// Bytes held by live entries (both copies).
    private(set) var bytes = 0

    static let defaultMaxBytes = 4 * 1024 * 1024

    init(capacity: Int, maxBytes: Int = ReplayRing.defaultMaxBytes) {
        self.capacity = max(1, capacity); self.maxBytes = max(1, maxBytes)
    }

    var count: Int { items.count - head }

    /// Oldest sequence number a resume can start after, or `next` when nothing is kept.
    func floor(next: UInt64) -> UInt64 { head < items.count ? items[head].seq : next }

    mutating func record(seq: UInt64, data: Data, legacy: Data? = nil, isSystem: Bool, isSnapshot: Bool = false) {
        if isSystem { latestSystem = (seq, data); return }
        if isSnapshot {
            // Everything before it is superseded: a resume from earlier starts at the snapshot.
            items.removeAll(keepingCapacity: true); head = 0; bytes = 0
        }
        items.append((seq, data, legacy))
        bytes += data.count + (legacy?.count ?? 0)
        while count > 1, count > capacity || bytes > maxBytes {
            bytes -= items[head].data.count + (items[head].legacy?.count ?? 0)
            head += 1
        }
        if head >= 1024 && head * 2 >= items.count { items.removeFirst(head); head = 0 }
    }

    /// Frames after `seq`, in order: the kept events plus the newest system frame at its place.
    /// - Parameter legacy: prefer the rewritten frames for older phone builds.
    func frames(after seq: UInt64, legacy: Bool = false) -> [Data] {
        var out: [Data] = []
        var system = latestSystem.flatMap { $0.seq > seq ? $0 : nil }
        for item in items[head...] where item.seq > seq {
            if let s = system, s.seq < item.seq { out.append(s.data); system = nil }
            out.append(legacy ? item.legacy ?? item.data : item.data)
        }
        if let s = system { out.append(s.data) }
        return out
    }

    mutating func removeAll() { items.removeAll(); head = 0; latestSystem = nil; bytes = 0 }
}
