import Foundation
import Darwin

/// Tiny file logger with size-based rotation. Never logs terminal content or credentials.
public final class DaemonLogger: @unchecked Sendable {
    private let fileURL: URL?
    private let mirrorToStderr: Bool
    private let maxBytes: Int
    private let keep: Int
    private let lock = NSLock()
    private var handle: FileHandle?
    private var written = 0
    /// One formatter, used under `lock` (building one per line was most of the cost of a log call).
    private let stamp = ISO8601DateFormatter()

    public static func defaultLogURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/JoinerCode/joinerd.log")
    }

    public init(fileURL: URL?, mirrorToStderr: Bool = false, maxBytes: Int = 5 * 1024 * 1024, keep: Int = 2) {
        self.keep = max(1, keep)
        self.fileURL = fileURL
        self.mirrorToStderr = mirrorToStderr
        self.maxBytes = maxBytes
    }

    public func log(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        let line = "\(stamp.string(from: .now)) \(message)\n"
        let data = Data(line.utf8)
        // Throwing writes only: the old `FileHandle.write(_:)` raises an Objective-C exception on a
        // full disk or a closed fd, which Swift can't catch. A line that can't be written is dropped.
        if mirrorToStderr { Self.rawWrite(STDERR_FILENO, data) }
        guard let fileURL else { return }
        if handle == nil { open(fileURL) }
        if written > maxBytes { rotate(fileURL) }
        if let handle {
            do {
                try handle.write(contentsOf: data)
                written += data.count
            } catch {
                // Reopen next time (the file may have been removed or the disk freed up).
                try? handle.close(); self.handle = nil
            }
        }
    }

    /// `write(2)` until done or an error; never raises.
    private static func rawWrite(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; return }
                if n == 0 { return }
                off += n
            }
        }
    }

    private func open(_ url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func rotate(_ url: URL) {
        try? handle?.close(); handle = nil
        Self.shiftOldFiles(url, keep: keep)
        open(url)
    }

    /// `log` becomes `log.1`, `log.1` becomes `log.2`, and so on; the oldest of `keep` is dropped.
    static func shiftOldFiles(_ url: URL, keep: Int) {
        let fm = FileManager.default
        func old(_ n: Int) -> URL { url.appendingPathExtension(String(n)) }
        try? fm.removeItem(at: old(keep))
        if keep > 1 { for n in stride(from: keep - 1, through: 1, by: -1) { try? fm.moveItem(at: old(n), to: old(n + 1)) } }
        try? fm.moveItem(at: url, to: old(1))
    }

    /// The stderr file is held open by launchd, so it can't be renamed: past `maxBytes` it is cut in
    /// half (keeping the newest lines) at daemon start.
    public static func trimStderrFile(_ url: URL, maxBytes: Int = 1024 * 1024) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, size > maxBytes,
              let data = try? Data(contentsOf: url) else { return }
        let tail = data.suffix(maxBytes / 2)
        let start = tail.firstIndex(of: 0x0A).map { tail.index(after: $0) } ?? tail.startIndex
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        try? h.truncate(atOffset: 0)
        try? h.write(contentsOf: tail[start...])
        try? h.close()
    }
}
