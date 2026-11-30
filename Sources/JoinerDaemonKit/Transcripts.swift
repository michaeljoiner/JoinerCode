import Foundation
import Darwin
import JoinerProtocol

/// Each session's terminal output on disk, so an ended tab still shows what it printed after the
/// daemon restarts. Queue-confined (the daemon queue). Appends are buffered and written once a
/// second or at 256 KB, so a chatty TUI costs one write per second, and nothing runs while idle.
/// Files are capped: past `maxBytes` the file is cut to its newest `keepBytes`, starting on a line.
final class TranscriptStore: @unchecked Sendable {
    let directory: URL
    private let queue: DispatchQueue
    private let maxBytes: Int
    private let keepBytes: Int
    private var pending: [SessionID: Data] = [:]
    private var sizes: [SessionID: Int] = [:]
    private var flushWork: DispatchWorkItem?

    init(directory: URL, queue: DispatchQueue, maxBytes: Int = 8 << 20, keepBytes: Int = 4 << 20) {
        self.directory = directory; self.queue = queue
        self.maxBytes = maxBytes; self.keepBytes = min(keepBytes, maxBytes)
    }

    func url(_ id: SessionID) -> URL { directory.appending(path: Self.fileName(id)) }

    /// Session ids are UUIDs; anything else is reduced to safe characters so it can't leave the folder.
    static func fileName(_ id: SessionID) -> String {
        String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" }.map(Character.init)) + ".log"
    }

    func append(_ id: SessionID, _ data: Data) {
        guard !data.isEmpty else { return }
        pending[id, default: Data()].append(data)
        if pending[id]?.count ?? 0 >= 256 << 10 { flush(id); return }
        scheduleFlush()
    }

    /// Writes buffered output now (session ended, daemon stopping, or before a replay).
    func flush(_ id: SessionID? = nil) {
        let ids = id.map { [$0] } ?? Array(pending.keys)
        for id in ids {
            guard let data = pending.removeValue(forKey: id), !data.isEmpty else { continue }
            write(id, data)
        }
        if pending.isEmpty { flushWork?.cancel(); flushWork = nil }
    }

    func exists(_ id: SessionID) -> Bool {
        pending[id] != nil || FileManager.default.fileExists(atPath: url(id).path)
    }

    /// The newest `limit` bytes, starting on a line so a replay doesn't open mid escape sequence.
    func tail(_ id: SessionID, limit: Int = 4 << 20) -> Data? {
        flush(id)
        guard let h = try? FileHandle(forReadingFrom: url(id)) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        try? h.seek(toOffset: start)
        guard var data = try? h.readToEnd(), !data.isEmpty else { return nil }
        if start > 0, let nl = data.firstIndex(of: 0x0A) { data = Data(data[data.index(after: nl)...]) }
        return data
    }

    /// The newest `limit` bytes as written, and whether that is the whole file.
    func rawTail(_ id: SessionID, limit: Int) -> (data: Data, whole: Bool)? {
        flush(id)
        guard let h = try? FileHandle(forReadingFrom: url(id)) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        try? h.seek(toOffset: start)
        guard let data = try? h.readToEnd(), !data.isEmpty else { return nil }
        return (data, start == 0)
    }

    func remove(_ id: SessionID) {
        pending[id] = nil; sizes[id] = nil
        try? FileManager.default.removeItem(at: url(id))
    }

    /// Deletes transcripts whose session no longer exists (removed while the daemon was down).
    func prune(keeping ids: Set<SessionID>) {
        let keep = Set(ids.map(Self.fileName))
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for n in names where n.hasSuffix(".log") && !keep.contains(n) {
            try? FileManager.default.removeItem(at: directory.appending(path: n))
        }
    }

    // MARK: Private

    private func scheduleFlush() {
        guard flushWork == nil else { return }
        let w = DispatchWorkItem { [weak self] in self?.flushWork = nil; self?.flush() }
        flushWork = w
        queue.asyncAfter(deadline: .now() + 1, execute: w)
    }

    private func write(_ id: SessionID, _ data: Data) {
        let path = url(id).path
        if sizes[id] == nil {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            sizes[id] = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var off = 0
            while off < buf.count {
                let n = Darwin.write(fd, base + off, buf.count - off)
                if n <= 0 { if errno == EINTR { continue }; break }
                off += n
            }
        }
        close(fd)
        sizes[id, default: 0] += data.count
        if sizes[id, default: 0] > maxBytes { trim(id) }
    }

    private func trim(_ id: SessionID) {
        guard let data = tailFromDisk(id, keepBytes) else { return }
        do {
            try data.write(to: url(id), options: .atomic)
            chmod(url(id).path, 0o600)
            sizes[id] = data.count
        } catch {
            sizes[id] = nil
        }
    }

    private func tailFromDisk(_ id: SessionID, _ limit: Int) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url(id)) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > UInt64(limit) ? size - UInt64(limit) : 0)
        guard var data = try? h.readToEnd() else { return nil }
        if size > UInt64(limit), let nl = data.firstIndex(of: 0x0A) { data = Data(data[data.index(after: nl)...]) }
        return data
    }
}
