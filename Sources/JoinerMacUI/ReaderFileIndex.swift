import Foundation
import CoreServices
import Observation
import Synchronization

/// One indexed file: its path relative to the root, and the lowercased bytes the search matches on.
struct ReaderFileEntry: Sendable, Hashable {
    let path: String
    let lower: [UInt8]
    /// Where the file name starts in `lower` (after the last "/").
    let base: Int
    /// Folders deep.
    let depth: Int

    init(_ path: String) {
        self.path = path
        let l = Array(path.lowercased().utf8)
        lower = l
        base = (l.lastIndex(of: 0x2F).map { $0 + 1 }) ?? 0
        depth = l.reduce(0) { $0 + ($1 == 0x2F ? 1 : 0) }
    }
}

/// The project files a composer can mention with "@". One per root, shared by every composer open
/// on it (`ReaderFileIndexes`). Built on first use: `git ls-files` in a repository (so .gitignore is
/// respected), else a bounded walk. Kept current with an FSEvents stream; nothing polls, and a
/// keystroke only scans the in-memory list.
@MainActor @Observable
final class ReaderFileIndex {
    let root: String
    /// Bumps whenever the file list changes, so an open palette searches again.
    private(set) var version = 0
    @ObservationIgnored let core: ReaderFileIndexCore
    @ObservationIgnored private var started = false

    init(root: String) {
        self.root = root
        core = ReaderFileIndexCore(root: root)
    }

    /// Builds the index and starts watching, once.
    func ensureStarted() {
        guard !started else { return }
        started = true
        core.start { [weak self] in
            Task { @MainActor in self?.version += 1 }
        }
    }

    func stop() { core.stop() }
}

/// Shares one index per root among the composers that use it. When the last one leaves, the index
/// stays for `keepAlive` (switching tabs and back doesn't list the repository again), then stops.
@MainActor
enum ReaderFileIndexes {
    private static var live: [String: (index: ReaderFileIndex, users: Int)] = [:]
    /// One pending stop per idle root; a new user cancels it.
    private static var stops: [String: Task<Void, Never>] = [:]
    static let keepAlive: Duration = .seconds(120)

    static func acquire(_ root: String) -> ReaderFileIndex {
        stops.removeValue(forKey: root)?.cancel()
        if let e = live[root] {
            live[root] = (e.index, e.users + 1)
            return e.index
        }
        let index = ReaderFileIndex(root: root)
        live[root] = (index, 1)
        return index
    }

    static func release(_ root: String) {
        guard let e = live[root] else { return }
        if e.users > 1 { live[root] = (e.index, e.users - 1); return }
        live[root] = (e.index, 0)
        stops[root]?.cancel()
        stops[root] = Task {
            try? await Task.sleep(for: keepAlive)
            guard !Task.isCancelled, let e = live[root], e.users == 0 else { return }
            live[root] = nil
            stops[root] = nil
            e.index.stop()
        }
    }
}

/// The index's state and its watch. Mutation happens on `queue`; searches read the published
/// snapshot under a lock from any thread.
final class ReaderFileIndexCore: @unchecked Sendable {
    static let gitLimit = 200_000
    static let walkLimit = 50_000
    /// Directories a walk outside git never enters.
    static let skippedNames: Set<String> = ["node_modules", ".build", "build", "DerivedData", "Pods", "dist", "target",
                                            "vendor", ".git", ".svn", ".hg", "__pycache__", ".venv", "venv", ".next",
                                            ".gradle", "Carthage", ".swiftpm"]
    /// Full rescans run at most this often while files keep changing.
    static let rescanInterval: TimeInterval = 2

    let root: String
    /// `root` with symlinks resolved, as FSEvents reports paths.
    private let realRoot: String
    private let queue = DispatchQueue(label: "JoinerCode.ReaderFileIndex", qos: .utility)
    private let snapshot = Mutex<[ReaderFileEntry]>([])

    // Queue-confined. Kept sorted (`ordered`), so a change inserts or removes in place.
    private var entries: [ReaderFileEntry] = []
    private var git = false
    /// Directories git ignores, learned from `git check-ignore`, so build output is skipped cheaply.
    private var ignoredDirs: Set<String> = []
    private var stream: FSEventStreamRef?
    private var rescanPending = false
    private var lastScan = Date.distantPast
    private var onChange: (@Sendable () -> Void)?
    private var stopped = false

    init(root: String) {
        let r = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
        self.root = r
        realRoot = URL(fileURLWithPath: r).resolvingSymlinksInPath().path
    }

    func start(onChange: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard !stopped else { return }
            self.onChange = onChange
            scan()
            startStream()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            onChange = nil
            if let s = stream {
                FSEventStreamStop(s)
                FSEventStreamInvalidate(s)
                FSEventStreamRelease(s)
                stream = nil
            }
        }
    }

    /// The best `limit` matches for `query`, safe from any thread.
    func search(_ query: String, limit: Int = 40) -> [String] {
        let entries = snapshot.withLock { $0 }
        return Self.rank(entries, query: query, limit: limit)
    }

    // MARK: Ranking

    /// File name prefix first, then path contains, then the query's characters in order anywhere in
    /// the path. Entries come sorted shallow and short first, so each tier keeps that order and the
    /// scan stops once the first tier is full.
    static func rank(_ entries: [ReaderFileEntry], query: String, limit: Int) -> [String] {
        let q = Array(query.lowercased().utf8)
        guard !q.isEmpty else { return entries.prefix(limit).map(\.path) }
        let hasSlash = q.contains(0x2F)
        var first: [String] = [], second: [String] = [], third: [String] = []
        for e in entries {
            if startsWith(e.lower, at: hasSlash ? 0 : e.base, q) {
                first.append(e.path)
                if first.count >= limit { break }
            } else if second.count < limit, contains(e.lower, q) {
                second.append(e.path)
            } else if third.count < limit, isSubsequence(q, of: e.lower) {
                third.append(e.path)
            }
        }
        return Array((first + second + third).prefix(limit))
    }

    private static func startsWith(_ s: [UInt8], at start: Int, _ q: [UInt8]) -> Bool {
        guard s.count - start >= q.count else { return false }
        for i in 0..<q.count where s[start + i] != q[i] { return false }
        return true
    }

    private static func contains(_ s: [UInt8], _ q: [UInt8]) -> Bool {
        guard s.count >= q.count else { return false }
        let first = q[0]
        var i = 0
        while i <= s.count - q.count {
            if s[i] == first, startsWith(s, at: i, q) { return true }
            i += 1
        }
        return false
    }

    private static func isSubsequence(_ q: [UInt8], of s: [UInt8]) -> Bool {
        var j = 0
        for b in s where b == q[j] {
            j += 1
            if j == q.count { return true }
        }
        return false
    }

    /// Shallow and short paths first, so the first matches are the likely ones.
    static func entries<S: Sequence<String>>(_ paths: S) -> [ReaderFileEntry] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }.map(ReaderFileEntry.init).sorted(by: ordered)
    }

    static func ordered(_ a: ReaderFileEntry, _ b: ReaderFileEntry) -> Bool {
        if a.depth != b.depth { return a.depth < b.depth }
        if a.lower.count != b.lower.count { return a.lower.count < b.lower.count }
        return a.path < b.path
    }

    /// Where `e` is or would go in sorted `list`.
    static func slot(_ e: ReaderFileEntry, in list: [ReaderFileEntry]) -> (index: Int, found: Bool) {
        var lo = 0, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ordered(list[mid], e) { lo = mid + 1 } else { hi = mid }
        }
        return (lo, lo < list.count && list[lo].path == e.path)
    }

    // MARK: Scanning (queue)

    private func scan() {
        lastScan = Date()
        if let list = Self.gitFiles(root: root) {
            git = true
            entries = Self.entries(list)
        } else {
            git = false
            entries = Self.entries(Self.walk(root: root, limit: Self.walkLimit))
        }
        publish()
    }

    private func publish() {
        let e = entries
        snapshot.withLock { $0 = e }
        onChange?()
    }

    private func contains(_ rel: String) -> Bool { Self.slot(ReaderFileEntry(rel), in: entries).found }

    @discardableResult
    private func insert(_ rel: String) -> Bool {
        let e = ReaderFileEntry(rel)
        let s = Self.slot(e, in: entries)
        guard !s.found else { return false }
        entries.insert(e, at: s.index)
        return true
    }

    @discardableResult
    private func remove(_ rel: String) -> Bool {
        let s = Self.slot(ReaderFileEntry(rel), in: entries)
        guard s.found else { return false }
        entries.remove(at: s.index)
        return true
    }

    private func scheduleRescan() {
        guard !rescanPending, !stopped else { return }
        rescanPending = true
        let wait = max(0, lastScan.addingTimeInterval(Self.rescanInterval).timeIntervalSinceNow)
        queue.asyncAfter(deadline: .now() + wait) { [self] in
            rescanPending = false
            guard !stopped else { return }
            scan()
        }
    }

    /// Tracked and untracked files git doesn't ignore, relative to `root`. Nil outside a repository.
    static func gitFiles(root: String) -> [String]? {
        guard let out = run(["-C", root, "ls-files", "--cached", "--others", "--exclude-standard", "-z"], timeout: 15),
              out.status == 0 else { return nil }
        var list: [String] = []
        for chunk in out.data.split(separator: 0, omittingEmptySubsequences: true) {
            list.append(String(decoding: chunk, as: UTF8.self))
            if list.count >= gitLimit { break }
        }
        return list
    }

    /// Which of `paths` (relative) git ignores.
    static func gitIgnored(root: String, _ paths: [String]) -> Set<String> {
        guard !paths.isEmpty else { return [] }
        var input = Data()
        for p in paths { input.append(contentsOf: p.utf8); input.append(0) }
        guard let out = run(["-C", root, "check-ignore", "-z", "--stdin"], input: input, timeout: 10) else { return [] }
        return Set(out.data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) })
    }

    /// A bounded walk for folders outside git: no hidden files, no dependency or build folders.
    static func walk(root: String, prefix: String = "", limit: Int) -> [String] {
        let base = URL(fileURLWithPath: root + (prefix.isEmpty ? "" : "/" + prefix))
        guard let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey],
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        let rootPath = URL(fileURLWithPath: root).standardizedFileURL.path
        var out: [String] = []
        var visited = 0
        while let url = e.nextObject() as? URL {
            visited += 1
            if visited > limit * 4 || out.count >= limit { break }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir {
                if skippedNames.contains(url.lastPathComponent) { e.skipDescendants() }
                continue
            }
            let p = url.standardizedFileURL.path
            guard p.hasPrefix(rootPath + "/") else { continue }
            out.append(String(p.dropFirst(rootPath.count + 1)))
        }
        return out
    }

    /// Runs git with a deadline; nil when it can't start or runs past it.
    private static func run(_ args: [String], input: Data? = nil, timeout: TimeInterval) -> (status: Int32, data: Data)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let inPipe = input.map { _ in Pipe() }
        p.standardInput = inPipe ?? FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        if let input, let inPipe {
            DispatchQueue.global(qos: .utility).async {
                try? inPipe.fileHandleForWriting.write(contentsOf: input)
                try? inPipe.fileHandleForWriting.close()
            }
        }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationReason == .exit else { return nil }
        return (p.terminationStatus, data)
    }

    // MARK: Watching (queue)

    private func startStream() {
        guard stream == nil, !stopped else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let me = Unmanaged<ReaderFileIndexCore>.fromOpaque(info).takeUnretainedValue()
            let list = (Unmanaged<CFArray>.fromOpaque(rawPaths).takeUnretainedValue() as NSArray) as? [String] ?? []
            var events: [(String, FSEventStreamEventFlags)] = []
            for i in 0..<min(count, list.count) { events.append((list[i], flags[i])) }
            me.handle(events)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                                             | kFSEventStreamCreateFlagWatchRoot)
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [realRoot] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else { FSEventStreamInvalidate(s); FSEventStreamRelease(s); return }
        stream = s
    }

    private func relative(_ abs: String) -> String? {
        for r in [realRoot, root] where abs.hasPrefix(r + "/") { return String(abs.dropFirst(r.count + 1)) }
        return nil
    }

    private func underIgnoredDir(_ rel: String) -> Bool {
        var i = rel.startIndex
        while let slash = rel[i...].firstIndex(of: "/") {
            if ignoredDirs.contains(String(rel[..<slash])) { return true }
            i = rel.index(after: slash)
        }
        return false
    }

    private func skippedOutsideGit(_ rel: String) -> Bool {
        rel.split(separator: "/").contains { $0.hasPrefix(".") || Self.skippedNames.contains(String($0)) }
    }

    /// Applies one batch of file events: removals at once, additions after an ignore check.
    private func handle(_ events: [(String, FSEventStreamEventFlags)]) {
        guard !stopped else { return }
        let rescanFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                                                  | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        var changed = false
        var newFiles: [String] = []
        var newDirs: [String] = []
        for (abs, flags) in events {
            if flags & rescanFlags != 0 { scheduleRescan(); continue }
            guard let rel = relative(abs), !rel.isEmpty else { continue }
            if rel == ".git" || rel.hasPrefix(".git/") { continue }
            if rel == ".gitignore" || rel.hasSuffix("/.gitignore") { if git { scheduleRescan() }; continue }
            if git ? underIgnoredDir(rel) : skippedOutsideGit(rel) { continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: abs, isDirectory: &isDir) {
                if isDir.boolValue { newDirs.append(rel) } else if !contains(rel) { newFiles.append(rel) }
            } else if remove(rel) {
                changed = true
            } else if flags & dirFlag != 0 {
                let before = entries.count
                entries.removeAll { $0.path.hasPrefix(rel + "/") }
                changed = changed || entries.count != before
            }
        }
        if git {
            if !newFiles.isEmpty || !newDirs.isEmpty {
                // Ask about each new path and the folders above it, so a whole build folder is learned once.
                var ask = Set(newFiles + newDirs)
                for p in newFiles + newDirs {
                    let parts = p.split(separator: "/")
                    if parts.count > 1 {
                        ask.insert(String(parts[0]))
                        ask.insert(parts.dropLast().joined(separator: "/"))
                    }
                }
                let ignored = Self.gitIgnored(root: root, Array(ask))
                let files = Set(newFiles)
                for p in ignored where !files.contains(p) { ignoredDirs.insert(p) }
                if ignoredDirs.count > 5000 { ignoredDirs.removeAll() }
                for f in newFiles where !ignored.contains(f) && !underIgnoredDir(f) {
                    if entries.count < Self.gitLimit, insert(f) { changed = true }
                }
                // A folder moved in brings files without events of their own.
                if newDirs.contains(where: { !ignored.contains($0) && !underIgnoredDir($0) }) { scheduleRescan() }
            }
        } else {
            for f in newFiles where entries.count < Self.walkLimit {
                if insert(f) { changed = true }
            }
            for d in newDirs where entries.count < Self.walkLimit {
                for f in Self.walk(root: root, prefix: d, limit: 5000) where insert(f) { changed = true }
            }
        }
        if changed { publish() }
    }
}
