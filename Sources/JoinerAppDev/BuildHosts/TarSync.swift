import Foundation

/// The tar-over-ssh sync path: needs only `ssh` and `tar` on both ends (Windows hosts, and any host
/// without rsync). The client compares its file list (path, size, mtime) with the manifest the host kept
/// from the last sync, sends the files that changed as one tar stream, deletes what left the list and
/// writes the new manifest (`<mirror>/.joiner-sync/manifest.tsv`, one `path<TAB>size<TAB>mtime` per line).
public enum TarSync {
    public struct Entry: Equatable, Sendable {
        public var size: UInt64
        public var mtime: Int64
        public init(size: UInt64, mtime: Int64) { self.size = size; self.mtime = mtime }
    }

    /// Reads a manifest from the host: tab-separated lines, or bare paths from an rsync-era manifest
    /// (those have no stats, so the file counts as changed).
    public static func parseManifest(_ lines: [String]) -> [String: Entry?] {
        var out: [String: Entry?] = [:]
        for raw in lines {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.isEmpty { continue }
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 3, let s = UInt64(parts[1]), let m = Int64(parts[2]) {
                out[String(parts[0])] = Entry(size: s, mtime: m)
            } else {
                out[String(parts[0])] = .some(nil)
            }
        }
        return out
    }

    public struct Plan: Equatable, Sendable {
        /// Paths to send, in list order.
        public var changed: [String]
        /// Paths in the old manifest that are no longer in the list.
        public var deleted: [String]
        public var bytes: UInt64
        /// Every path with its stats, for the new manifest.
        public var manifest: String
        public var unchangedCount: Int
    }

    /// Paths a tab-separated manifest or a tar stream can't carry faithfully.
    public static func isCarryable(_ path: String) -> Bool {
        !path.contains("\t") && !path.contains("\n") && !path.contains("\r") && !path.contains("\0")
    }

    /// Stats of each path under `root` (lstat; the size of a link is the link's own). Paths that vanished
    /// since the list was made are left out.
    public static func stat(root: URL, paths: [String]) -> [(path: String, entry: Entry)] {
        let base = root.standardizedFileURL.path
        var out: [(String, Entry)] = []
        out.reserveCapacity(paths.count)
        for p in paths {
            var st = Foundation.stat()
            guard lstat(base + "/" + p, &st) == 0 else { continue }
            out.append((p, Entry(size: UInt64(max(0, st.st_size)), mtime: Int64(st.st_mtimespec.tv_sec))))
        }
        return out
    }

    public static func plan(old: [String: Entry?], new: [(path: String, entry: Entry)], safeDelete: (String) -> Bool = { _ in true }) -> Plan {
        var changed: [String] = [], bytes: UInt64 = 0, unchanged = 0
        var lines: [String] = []
        lines.reserveCapacity(new.count)
        let newSet = Set(new.map(\.path))
        for (p, e) in new {
            lines.append("\(p)\t\(e.size)\t\(e.mtime)")
            if let prior = old[p], let known = prior, known == e { unchanged += 1 } else { changed.append(p); bytes += e.size }
        }
        var seen = Set<String>()
        let deleted = old.keys.sorted().filter { !newSet.contains($0) && safeDelete($0) && seen.insert($0).inserted }
        return Plan(changed: changed, deleted: deleted, bytes: bytes, manifest: lines.joined(separator: "\n") + "\n", unchangedCount: unchanged)
    }
}
