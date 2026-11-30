import Foundation
import Darwin
import Synchronization
import JoinerProtocol

// Loading and saving state.json without ever trading the file for an empty one.
//
// Load: a missing file is a fresh start. A file that can't be read is left alone and saving stays off
// for this run. A file that doesn't decode is moved to `state.json.bad-<time>` and the rolling
// backup is tried; if that fails too, saving stays off, so the bad file is never overwritten.
// Sessions, projects and accounts decode row by row, so one bad row costs only that row.
//
// Save: the daemon queue builds the `PersistedState` value (cheap, copy on write); encoding and the
// write happen on a private utility queue, in order, and a newer snapshot supersedes one still waiting.
// The write goes to a temp file, is flushed with F_FULLFSYNC and renamed over state.json. At most once a
// minute the old file is kept as `state.json.bak` first (a hard link, no copy).

/// Decodes an array element by element, keeping the rows that decode and noting the ones that don't.
struct LossyRows<Element: Decodable>: Decodable {
    var rows: [Element] = []
    var dropped: [String] = []

    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            let index = c.currentIndex
            do { rows.append(try c.decode(Element.self)) }
            catch {
                dropped.append("#\(index): \(Self.describe(error))")
                // A failed decode doesn't move the cursor; step over the element.
                if (try? c.decode(Skip.self)) == nil { break }
            }
        }
    }

    static func describe(_ error: Error) -> String {
        switch error as? DecodingError {
        case .dataCorrupted(let ctx), .keyNotFound(_, let ctx), .typeMismatch(_, let ctx), .valueNotFound(_, let ctx):
            let path = ctx.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
            return path.isEmpty ? ctx.debugDescription : "\(path): \(ctx.debugDescription)"
        default:
            return "\(error)"
        }
    }
}

extension PersistedState {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var dropped: [String] = []
        func rows<T: Decodable>(_ key: CodingKeys, _ type: T.Type) throws -> [T] {
            guard let lossy = try c.decodeIfPresent(LossyRows<T>.self, forKey: key) else { return [] }
            dropped += lossy.dropped.map { "\(key.stringValue) \($0)" }
            return lossy.rows
        }
        projects = try rows(.projects, Project.self)
        accounts = try rows(.accounts, Account.self)
        sessions = try rows(.sessions, Session.self)
        if let p = try? c.decodeIfPresent(AdmissionPolicy.self, forKey: .policy) { policy = p }
        else {
            policy = .default
            if c.contains(.policy) { dropped.append("policy: unreadable, using the default") }
        }
        claudeSessionIDs = try c.decodeIfPresent([SessionID: String].self, forKey: .claudeSessionIDs)
        coordination = try c.decodeIfPresent(CoordinationPersisted.self, forKey: .coordination)
        // Unreadable held requests are dropped, never a reason to refuse the whole file.
        heldRequests = try? c.decodeIfPresent([HeldRequestRecord].self, forKey: .heldRequests)
        self.dropped = dropped
    }
}

/// How the last load went.
enum StateLoadResult {
    /// Decoded (possibly from the backup). Saving is allowed.
    case loaded(PersistedState, fromBackup: Bool)
    /// No state file: a fresh start. Saving is allowed.
    case missing
    /// The file is there but couldn't be used and nothing replaced it. Saving must stay off.
    /// `keptAt` is where the unusable file now is (state.json itself, or its `.bad-<time>` copy).
    case unusable(keptAt: String)
}

enum StateFile {
    static func backupURL(_ url: URL) -> URL { url.appendingPathExtension("bak") }

    static func isMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOENT) { return true }
        return false
    }

    /// Reads state.json, telling a missing file from an unreadable or undecodable one. A file that
    /// doesn't decode is moved aside (`.bad-<time>`) and the backup is tried in its place.
    static func load(_ url: URL, decoder: JSONDecoder, log: (String) -> Void, now: Date = Date()) -> StateLoadResult {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch {
            if isMissing(error) { return .missing }
            log("state: can't read \(url.path): \(error). Saving is off for this run so the file is kept as it is.")
            return .unusable(keptAt: url.path)
        }
        let stamp = Int(now.timeIntervalSince1970)
        let bad = url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".bad-\(stamp)")
        do {
            let st = try decoder.decode(PersistedState.self, from: data)
            // The next save leaves the skipped rows out; keep the file they came from.
            if !st.dropped.isEmpty, (try? data.write(to: bad)) != nil {
                log("state: kept the file with the skipped rows as \(bad.lastPathComponent)")
            }
            return .loaded(st, fromBackup: false)
        } catch {
            let moved = rename(url.path, bad.path) == 0
            log("state: \(url.lastPathComponent) doesn't decode (\(LossyRows<Int>.describe(error)))"
                + (moved ? "; moved it to \(bad.lastPathComponent)" : "; couldn't move it aside (errno \(errno))"))
            guard moved else { return .unusable(keptAt: url.path) }
            let bak = backupURL(url)
            if let backup = try? Data(contentsOf: bak), let st = try? decoder.decode(PersistedState.self, from: backup) {
                log("state: loaded the backup \(bak.lastPathComponent) instead")
                return .loaded(st, fromBackup: true)
            }
            log("state: no usable backup. Saving is off for this run; restore \(bad.lastPathComponent) by hand or restart to start empty.")
            return .unusable(keptAt: bad.path)
        }
    }
}

/// Encodes and writes state snapshots off the daemon queue, in order, newest wins.
final class StateFileWriter: @unchecked Sendable {
    /// A value snapshot handed across queues (value types only, never mutated after the hand-off).
    private struct Snapshot: @unchecked Sendable { let state: PersistedState }

    let url: URL
    private let queue = DispatchQueue(label: "joinerd.state-writer", qos: .utility)
    private let latest = Mutex<UInt64>(0)
    private let log: @Sendable (String) -> Void
    private let backupInterval: TimeInterval
    /// Confined to `queue`.
    private var lastBackup: Date?
    private var failing = false

    init(url: URL, backupInterval: TimeInterval = 60, log: @escaping @Sendable (String) -> Void) {
        self.url = url; self.backupInterval = backupInterval; self.log = log
    }

    /// Queues a write. A snapshot that is still waiting when a newer one arrives is skipped.
    func save(_ state: PersistedState) {
        let snap = Snapshot(state: state)
        let gen = latest.withLock { $0 += 1; return $0 }
        queue.async { [self] in
            guard latest.withLock({ $0 }) == gen else { return }
            write(snap.state)
        }
    }

    /// Writes now and returns once it is on disk (shutdown). Earlier queued writes are superseded.
    func saveSync(_ state: PersistedState) {
        let snap = Snapshot(state: state)
        latest.withLock { $0 += 1 }
        queue.sync { write(snap.state) }
    }

    /// Waits for queued writes (tests).
    func drain() { queue.sync {} }

    private func write(_ st: PersistedState) {
        do {
            let data = try JoinerWire.encoder.encode(st)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.durableReplace(url, with: data, backup: shouldBackup() ? StateFile.backupURL(url) : nil)
            if failing { failing = false; log("state save works again") }
        } catch {
            // Logged once per failure streak: a full disk would otherwise log twice a second.
            if !failing { log("state save failed: \(error)") }
            failing = true
        }
    }

    private func shouldBackup() -> Bool {
        let now = Date()
        if let last = lastBackup, now.timeIntervalSince(last) < backupInterval { return false }
        lastBackup = now
        return true
    }

    /// Temp file, F_FULLFSYNC, then rename. With `backup`, the current file is hard-linked there first.
    static func durableReplace(_ url: URL, with data: Data, backup: URL?) throws {
        let tmp = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).tmp-\(getpid())")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var ok = data.withUnsafeBytes { raw -> Bool in
            guard var p = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let n = Darwin.write(fd, p, left)
                if n < 0 { if errno == EINTR { continue }; return false }
                p += n; left -= n
            }
            return true
        }
        var err = errno
        if ok, fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { ok = false; err = errno }
        close(fd)
        guard ok else { unlink(tmp.path); throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO) }
        if let backup {
            let linkTmp = backup.path + ".tmp"
            unlink(linkTmp)
            if link(url.path, linkTmp) == 0 { rename(linkTmp, backup.path) }
        }
        guard rename(tmp.path, url.path) == 0 else {
            let e = errno; unlink(tmp.path)
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
    }
}
