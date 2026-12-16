import Foundation

/// What gets copied to a build Mac and where: the project's file list, the mirror's folder name, which
/// files to delete there, and checks on every path an agent hands in.
public enum ProjectMirror {
    /// Folders never copied from a project that isn't a git repository (build output and dependency caches).
    public static let fallbackExcludes: Set<String> = [".build", "DerivedData", "build", "node_modules", ".gradle", ".git",
                                                       ".swiftpm", "Pods", ".DS_Store", ".joiner-sync", "local.properties"]
    /// Files never copied, wherever they are: they describe this Mac (local.properties names its Android
    /// SDK folder, which a build computer finds through ANDROID_HOME instead).
    public static let machineFiles: Set<String> = ["local.properties"]
    /// More files than this is not a project folder (a home folder, a disk); refuse it.
    public static let maxFiles = 200_000

    /// `<folder name>-<8 hex of the full path>`: readable, and two checkouts of one repo (worktrees) get
    /// separate mirrors, so their builds never share or clobber files.
    public static func slug(for root: URL) -> String {
        let path = root.standardizedFileURL.path
        var name = root.lastPathComponent.lowercased().map { c -> Character in
            c.isASCII && (c.isLetter || c.isNumber) ? c : "-"
        }.reduce(into: "") { $0.append($1) }
        while name.contains("--") { name = name.replacingOccurrences(of: "--", with: "-") }
        name = String(name.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(40))
        if name.isEmpty { name = "project" }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325   // FNV-1a
        for b in path.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return name + "-" + String(format: "%08x", UInt32(truncatingIfNeeded: h ^ (h >> 32)))
    }

    /// Folders that are never a project to copy: the disk root, home folders, system folders.
    public static func refusal(root: URL, home: String = NSHomeDirectory()) -> String? {
        let p = root.standardizedFileURL.path
        let blocked: Set<String> = ["/", "/Users", "/System", "/Library", "/Applications", "/private", "/tmp", "/private/tmp",
                                    "/Volumes", "/usr", "/opt", "/var", home, home + "/Desktop", home + "/Documents",
                                    home + "/Downloads", home + "/Library"]
        if blocked.contains(p) || p.count < 2 { return "\(p) is not a project folder. Run it from inside a project." }
        // Keys and app data never leave this Mac.
        for secret in [home + "/.ssh", home + "/.gnupg", home + "/Library", home + "/.aws", home + "/.config/gh"]
            where p == secret || p.hasPrefix(secret + "/") {
            return "\(p) holds private data; it is never copied to a build Mac."
        }
        return nil
    }

    /// A path relative to the project, safe to hand to rsync, tar and `rm` inside the mirror: not absolute,
    /// no `..` or `.` parts, no empty parts, no line breaks or NUL.
    public static func isSafeRelative(_ p: String) -> Bool {
        guard !p.isEmpty, !p.hasPrefix("/"), !p.contains("\0"), !p.contains("\n"), !p.contains("\r") else { return false }
        return p.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// An absolute path made only of characters that need no quoting anywhere (rsync's remote path goes
    /// through the build Mac's shell).
    public static func isPlainRemotePath(_ p: String) -> Bool {
        p.hasPrefix("/") && !p.contains("..") && p.count < 400
            && p.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-".contains($0)) }
    }

    /// A `--pull` path: relative to the project (a leading `./` or trailing `/` is fine), inside it, and not
    /// starting with `-`. Returns the cleaned path or why it's refused.
    public static func cleanPull(_ raw: String) -> Result<String, BuildHostError> {
        var p = raw.trimmingCharacters(in: .whitespaces)
        while p.hasPrefix("./") { p.removeFirst(2) }
        while p.hasSuffix("/") && p.count > 1 { p.removeLast() }
        guard isSafeRelative(p) else {
            return .failure(BuildHostError("--pull \(raw): use a path inside the project, relative to its root, without .. (for example build/MyApp.app)."))
        }
        guard !p.hasPrefix("-") else { return .failure(BuildHostError("--pull \(raw): a path can't start with -.")) }
        guard p != ".git", !p.hasPrefix(".git/") else { return .failure(BuildHostError("--pull \(raw): .git is never copied back.")) }
        return .success(p)
    }

    /// A subfolder of the project the command runs in (the caller's working folder), or "." for the root.
    public static func subfolder(of cwd: URL, in root: URL) -> String? {
        let r = root.standardizedFileURL.resolvingSymlinksInPath().path
        let c = cwd.standardizedFileURL.resolvingSymlinksInPath().path
        if c == r { return "." }
        guard c.hasPrefix(r + "/") else { return nil }
        let rel = String(c.dropFirst(r.count + 1))
        return isSafeRelative(rel) ? rel : nil
    }

    /// Paths in the old manifest that aren't in the new list: files deleted or no longer tracked, which
    /// the mirror must lose too. Entries that aren't safe relative paths are dropped (the old manifest
    /// came from the build Mac).
    public static func deletions(old: [String], new: Set<String>) -> [String] {
        var seen = Set<String>()
        return old.filter { isSafeRelative($0) && !new.contains($0) && seen.insert($0).inserted }
    }

    /// Splits the paths into chunks whose quoted command line stays well under ARG_MAX.
    public static func chunks(_ paths: [String], maxBytes: Int = 200_000) -> [[String]] {
        var out: [[String]] = [], cur: [String] = [], size = 0
        for p in paths {
            let n = p.utf8.count + 4
            if size + n > maxBytes, !cur.isEmpty { out.append(cur); cur = []; size = 0 }
            cur.append(p); size += n
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    public struct FileList: Sendable, Equatable {
        public var paths: [String]
        /// Names rsync's newline-separated list can't carry, and missing files git still lists.
        public var skipped: [String]
        public var fromGit: Bool
        /// Files added by `.joiner/remote-sync`, and notes about its entries (missing, refused).
        public var included: Int = 0
        public var notes: [String] = []
    }

    /// The files to copy. In a git repository: `git ls-files -co --exclude-standard` (tracked plus untracked
    /// files that aren't ignored), keeping only those that exist and aren't folders (submodules). Elsewhere,
    /// every file except `fallbackExcludes`.
    public static func fileList(root: URL) async throws -> FileList {
        var list = try await baseList(root: root)
        try addIncludes(&list, root: root)
        return list
    }

    static func baseList(root: URL) async throws -> FileList {
        let git = try? await RemoteCommand.run(["/usr/bin/git", "-C", root.path, "ls-files", "-z", "-co", "--exclude-standard"],
                                               timeout: .seconds(60))
        if let git, git.exitCode == 0 {
            let names = git.stdoutTail.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            if git.stdoutTail.count >= 256 * 1024 { return try await fullGitList(root: root) }
            return filter(names, root: root, fromGit: true)
        }
        return try walk(root: root)
    }

    // MARK: .joiner/remote-sync

    /// A checked-in list of extra paths to copy to build Macs: build inputs git ignores, such as prebuilt
    /// xcframeworks. One path relative to the project root per line (a folder is copied whole), `#` starts
    /// a comment.
    public static let includeFile = ".joiner/remote-sync"

    /// The file's entries, cleaned, and why any line was refused.
    public static func parseIncludes(_ text: String) -> (entries: [String], problems: [String]) {
        var entries: [String] = [], problems: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = String(raw)
            if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]) }
            line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            var p = line
            while p.hasPrefix("./") { p.removeFirst(2) }
            while p.hasSuffix("/") && p.count > 1 { p.removeLast() }
            guard isSafeRelative(p), p != ".git", !p.hasPrefix(".git/") else {
                problems.append("\(includeFile): \(line) is not a path inside the project; ignored"); continue
            }
            if !entries.contains(p) { entries.append(p) }
        }
        return (entries, problems)
    }

    /// Adds the include file's paths (folders recursively, links copied as links) to `list`. An entry that
    /// is missing, or reaches outside the project through a link, is left out with a note.
    static func addIncludes(_ list: inout FileList, root: URL) throws {
        let file = root.appending(path: includeFile)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        let (entries, problems) = parseIncludes(text)
        list.notes += problems
        let fm = FileManager.default
        let realRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        var have = Set(list.paths)
        var names: [String] = []
        for entry in entries {
            let url = root.appending(path: entry)
            var st = stat()
            guard lstat(url.path, &st) == 0 else { list.notes.append("\(includeFile): \(entry) doesn't exist here; skipped"); continue }
            // The entry's parent, links resolved, must be the project or inside it.
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            guard parent == realRoot || parent.hasPrefix(realRoot + "/") else {
                list.notes.append("\(includeFile): \(entry) leads outside the project; skipped"); continue
            }
            if (st.st_mode & S_IFMT) != S_IFDIR { names.append(entry); continue }
            guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else { continue }
            let base = url.standardizedFileURL.path
            for case let item as URL in e {
                let v = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if item.lastPathComponent == ".git" || item.lastPathComponent == ".DS_Store" {
                    if v?.isDirectory == true { e.skipDescendants() }
                    continue
                }
                if v?.isDirectory == true && v?.isSymbolicLink != true { continue }
                let p = item.standardizedFileURL.path
                guard p.hasPrefix(base + "/") else { continue }
                names.append(entry + "/" + p.dropFirst(base.count + 1))
                if names.count > maxFiles { throw BuildHostError("\(includeFile) lists more than \(maxFiles) files.") }
            }
        }
        let extra = filter(names.filter { !have.contains($0) }, root: root, fromGit: false)
        for p in extra.paths where have.insert(p).inserted { list.paths.append(p) }
        list.included = extra.paths.count
        list.skipped += extra.skipped
    }

    /// `RemoteCommand` keeps a bounded tail; a big repository's list goes through a file instead.
    static func fullGitList(root: URL) async throws -> FileList {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "joiner-ls-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let h = try FileHandle(forWritingTo: tmp)
        let r = try await RemoteCommand.run(["/usr/bin/git", "-C", root.path, "ls-files", "-z", "-co", "--exclude-standard"],
                                            stdout: h, timeout: .seconds(120))
        try? h.close()
        guard r.exitCode == 0 else { throw BuildHostError("git ls-files failed: \(r.stderrText)") }
        let data = try Data(contentsOf: tmp)
        return filter(data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }, root: root, fromGit: true)
    }

    static func filter(_ names: [String], root: URL, fromGit: Bool) -> FileList {
        var keep: [String] = [], skipped: [String] = []
        var seen = Set<String>()
        for n in names where !n.isEmpty && seen.insert(n).inserted {
            guard isSafeRelative(n) else { skipped.append(n); continue }
            if machineFiles.contains(String(n.split(separator: "/").last ?? "")) { continue }
            var st = stat()
            guard lstat(root.appending(path: n).path, &st) == 0 else { skipped.append(n); continue }
            if (st.st_mode & S_IFMT) == S_IFDIR { continue }   // a submodule's folder
            keep.append(n)
        }
        return FileList(paths: keep, skipped: skipped, fromGit: fromGit)
    }

    static func walk(root: URL) throws -> FileList {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else {
            throw BuildHostError("Could not list \(root.path).")
        }
        let base = root.standardizedFileURL.path
        var names: [String] = []
        for case let url as URL in e {
            let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if fallbackExcludes.contains(url.lastPathComponent) {
                if v?.isDirectory == true { e.skipDescendants() }
                continue
            }
            if v?.isDirectory == true && v?.isSymbolicLink != true { continue }
            let p = url.standardizedFileURL.path
            guard p.hasPrefix(base + "/") else { continue }
            names.append(String(p.dropFirst(base.count + 1)))
            if names.count > maxFiles { throw BuildHostError("\(root.path) has more than \(maxFiles) files; that isn't a project folder.") }
        }
        return filter(names, root: root, fromGit: false)
    }
}
