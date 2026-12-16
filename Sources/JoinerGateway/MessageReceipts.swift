import Foundation
import CryptoKit

/// Reserve before forwarding. A crash between reservation and reply leaves the
/// outcome unknown, so an automatic retry must never type the prompt again.
/// Only digests of device-scoped request IDs and dates reach disk.
struct MessageReceipts {
    enum Decision { case forward, uncertain, unavailable }
    private let file: URL
    private var entries: [String: Date]?
    static let lifetime: TimeInterval = 86_400
    let capacity: Int

    init(directory: URL, capacity: Int = 4096) {
        file = directory.appending(path: "message-receipts.json")
        self.capacity = max(1, capacity)
    }

    mutating func reserve(_ key: String, now: Date) -> Decision {
        do {
            if entries == nil {
                do {
                    entries = try JSONDecoder().decode([String: Date].self, from: Data(contentsOf: file))
                } catch CocoaError.fileReadNoSuchFile {
                    entries = [:]
                }
            }
            let digest = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
            var next = (entries ?? [:]).filter { now.timeIntervalSince($0.value) < Self.lifetime }
            guard next[digest] == nil else { return .uncertain }
            // Full: forget the oldest. Its request is the least likely to be retried, and refusing
            // every new message until the day turns over would be worse.
            while next.count >= capacity, let oldest = next.min(by: { $0.value < $1.value })?.key {
                next[oldest] = nil
            }
            next[digest] = now
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            entries = next
            return .forward
        } catch {
            return .unavailable
        }
    }

    /// The request certainly never reached the daemon, so a retry with the same ID is safe to send.
    mutating func release(_ key: String) {
        let digest = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
        guard var next = entries, next.removeValue(forKey: digest) != nil else { return }
        if (try? JSONEncoder().encode(next).write(to: file, options: .atomic)) != nil { entries = next }
    }
}
