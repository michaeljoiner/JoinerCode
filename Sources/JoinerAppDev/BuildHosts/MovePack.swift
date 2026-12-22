import Foundation

/// Packs an agent for another computer: a git bundle of its project with the uncommitted and untracked work,
/// and a copy of its Claude conversation with the project's path rewritten.
///
/// The project's repository is only read. The snapshot is built in a throwaway repository that borrows its
/// objects (`objects/info/alternates`) and starts from a copy of its index.
public enum MovePack {
    public static let maxBundleBytes: UInt64 = 200 << 20
    public static let maxConversationBytes: UInt64 = 200 << 20
    static let ref = "refs/joiner/move"

    public struct Work: Sendable {
        /// Nil when the history was too big and only the files travel.
        public var head: String?
        public var branch: String
        public var snapshot: String
        public var origin: String?
        public var bundle: URL
        public var bytes: UInt64
        /// Changed or untracked files left out because they look like secrets.
        public var leftOut: [String] = []
        /// Secret-looking files already in the commits, which travel with the history.
        public var committedSecrets: [String] = []
        public var notes: [String] = []
    }

    /// File names that usually hold keys or passwords.
    public static func looksSecret(_ path: String) -> Bool {
        let name = ((path as NSString).lastPathComponent).lowercased()
        let samples = [".example", ".sample", ".template", ".dist", ".pub"]
        if samples.contains(where: name.hasSuffix) { return false }
        if name == ".env" || name.hasPrefix(".env.") || name.hasSuffix(".env") { return true }
        let exact: Set<String> = [".netrc", ".npmrc", ".pypirc", "credentials", "credentials.json", "secrets.json", "secrets.yml", "secrets.yaml",
                                  "secrets.xcconfig", "secrets.plist", "keystore.properties", "key.properties", "settings.local.json"]
        if exact.contains(name) || name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519") || name.hasPrefix("id_ecdsa") { return true }
        if name.hasSuffix(".json"), name.contains("service-account") || name.contains("service_account") { return true }
        return [".p8", ".p12", ".pfx", ".pem", ".key", ".keystore", ".jks", ".mobileprovision", ".secret"].contains(where: name.hasSuffix)
    }

    private static func git(_ words: [String], env: [String] = [], in dir: String, input: RemoteCommand.Input = .none,
                            timeout: Duration = .seconds(600)) async throws -> String {
        let r = try await RemoteCommand.run(["/usr/bin/env", "GIT_OPTIONAL_LOCKS=0"] + env + ["/usr/bin/git"] + words, input: input,
                                            currentDirectory: dir, timeout: timeout, tailLimit: 64 << 20)
        try Task.checkCancellation()
        guard r.exitCode == 0 else {
            throw BuildHostError("git \(words.first { !$0.hasPrefix("-") && !$0.contains("=") } ?? "") failed: \(r.stderrText.suffix(400))")
        }
        return r.stdoutText
    }
    private static func line(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func paths(_ s: String) -> [String] { s.split(separator: "\0").map(String.init) }

    /// - Parameter work: an empty folder of the caller's, deleted by the caller.
    public static func bundle(project root: URL, into work: URL, cap: UInt64 = maxBundleBytes) async throws -> Work {
        let fm = FileManager.default
        let r = root.path
        guard let head = try? line(await git(["rev-parse", "--verify", "HEAD^{commit}"], in: r)) else {
            throw BuildHostError("\(r) has no git commit yet, so there is nothing to move it with. Commit once first.")
        }
        func gitPath(_ p: String) async throws -> URL {
            URL(fileURLWithPath: line(try await git(["rev-parse", "--git-path", p], in: r)), relativeTo: URL(fileURLWithPath: r + "/")).absoluteURL
        }
        let spare = work.appending(path: "spare.git"), index = work.appending(path: "index")
        _ = try await git(["init", "-q", "--bare", spare.path], in: r)
        let objects = try await gitPath("objects").path
        try Data((objects + "\n").utf8).write(to: spare.appending(path: "objects/info/alternates"))
        try fm.createDirectory(at: spare.appending(path: "info"), withIntermediateDirectories: true)
        let exclude = try await gitPath("info/exclude")
        if let ignore = try? Data(contentsOf: exclude) { try ignore.write(to: spare.appending(path: "info/exclude")) }
        let env = ["GIT_DIR=" + spare.path, "GIT_WORK_TREE=" + r, "GIT_INDEX_FILE=" + index.path,
                   "GIT_AUTHOR_NAME=JoinerCode", "GIT_AUTHOR_EMAIL=joinercode@localhost",
                   "GIT_COMMITTER_NAME=JoinerCode", "GIT_COMMITTER_EMAIL=joinercode@localhost"]
        let conf = ["-c", "core.bare=false", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false", "-c", "gc.auto=0"]
        func spareGit(_ w: [String], input: RemoteCommand.Input = .none) async throws -> String { try await git(conf + w, env: env, in: r, input: input) }
        _ = try await spareGit(["update-ref", "--no-deref", "HEAD", head])

        // The project's index knows which files are unchanged, so only changed ones are read. A split or damaged
        // one doesn't work on its own: start from the commit then.
        let realIndex = try await gitPath("index")
        try? fm.copyItem(at: realIndex, to: index)
        let usable = fm.fileExists(atPath: index.path) ? try? await spareGit(["ls-files", "-s"]) : nil
        if usable == nil {
            try? fm.removeItem(at: index)
            _ = try await spareGit(["read-tree", head])
        }
        _ = try await spareGit(["add", "-A", "--", ":/"])

        var out = Work(head: head, branch: "moved", snapshot: "", bundle: work.appending(path: "work.bundle"), bytes: 0)
        if let b = try? line(await git(["symbolic-ref", "--short", "-q", "HEAD"], in: r)), !b.isEmpty { out.branch = b }
        out.leftOut = paths(try await spareGit(["diff", "--cached", "--name-only", "--no-renames", "--diff-filter=d", "-z", head])).filter(looksSecret)
        if !out.leftOut.isEmpty {
            _ = try await spareGit(["reset", "-q", "--pathspec-from-file=-", "--pathspec-file-nul", head], input: .data(pathspecs(out.leftOut)))
        }
        let committed = paths(try await spareGit(["ls-tree", "-r", "--name-only", "-z", "--full-tree", head])).filter(looksSecret)
        if try await spareGit(["ls-files", "-s"]).split(separator: "\n").contains(where: { $0.hasPrefix("160000 ") }) {
            out.notes.append("Submodules are not copied; run git submodule update --init there.")
        }
        if let u = try? line(await git(["remote", "get-url", "origin"], in: r)), !u.isEmpty {
            // A web address with a login in it stays here.
            if u.lowercased().hasPrefix("http"), URLComponents(string: u).map({ $0.user != nil || $0.password != nil }) ?? true {
                out.notes.append("The origin address holds a login, so it was not copied.")
            } else { out.origin = u }
        }

        out.committedSecrets = committed
        (out.snapshot, out.bytes) = try await snapshot(parent: head, to: out.bundle, git: { try await spareGit($0) })
        if out.bytes > cap {
            out.head = nil
            out.committedSecrets = []
            if !committed.isEmpty {
                _ = try await spareGit(["rm", "-q", "-f", "--cached", "--ignore-unmatch", "--pathspec-from-file=-", "--pathspec-file-nul"],
                                       input: .data(pathspecs(committed)))
                out.leftOut = Array(Set(out.leftOut + committed)).sorted()
            }
            out.notes.append("The git history is over \(BuildHostService.sizeText(cap)), so only the current files were sent, as one commit.")
            (out.snapshot, out.bytes) = try await snapshot(parent: nil, to: out.bundle, git: { try await spareGit($0) })
            guard out.bytes <= cap else {
                throw BuildHostError("The project's files take \(BuildHostService.sizeText(out.bytes)) packed, over the \(BuildHostService.sizeText(cap)) limit for a move. "
                                     + "Push it and clone it there, or ignore the big files.")
            }
        }
        return out
    }

    private static func pathspecs(_ p: [String]) -> Data { Data(p.map { ":(top,literal)" + $0 }.joined(separator: "\0").utf8) }

    /// Commits the index and bundles it. Returns the commit and the bundle's size.
    private static func snapshot(parent: String?, to bundle: URL, git: ([String]) async throws -> String) async throws -> (String, UInt64) {
        let tree = line(try await git(["write-tree"]))
        let commit = line(try await git(["commit-tree", tree] + (parent.map { ["-p", $0] } ?? []) + ["-m", "Moved by JoinerCode"]))
        _ = try await git(["update-ref", ref, commit])
        _ = try await git(["bundle", "create", "-q", bundle.path, ref])
        let size = (try FileManager.default.attributesOfItem(atPath: bundle.path)[.size] as? NSNumber)?.uint64Value ?? 0
        return (commit, size)
    }

    // MARK: Conversation

    /// Claude Code's folder name for a working directory: every character but ASCII letters and digits is `-`.
    public static func claudeFolder(_ cwd: String) -> String {
        String(cwd.unicodeScalars.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" })
    }

    /// One transcript line with `old` replaced by `new` wherever it is a whole path prefix. A line with a
    /// signed thinking block only gets its own `cwd` changed: the API refuses thinking that was edited.
    static func rewrite(line: String, old: String, new: String) -> String {
        let forms = [old, old.replacingOccurrences(of: "/", with: "\\/")]
        guard forms.contains(where: line.contains) else { return line }
        if line.contains(#""type":"thinking""#) || line.contains(#""type":"redacted_thinking""#) {
            for form in forms {
                for end in ["\"", "/"] {
                    if let r = line.range(of: "\"cwd\":\"" + form + end, options: .backwards) {
                        return line.replacingCharacters(in: r, with: "\"cwd\":\"" + new + end)
                    }
                }
            }
            return line
        }
        return forms.reduce(line) { replacePath($0, $1, new) }
    }

    /// `/a/app` is replaced in `/a/app/x` and `"/a/app"`, not in `/a/app2`, `/a/app-old` or `/b/a/app`.
    static func replacePath(_ s: String, _ old: String, _ new: String) -> String {
        func inName(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "-" || c == "_" }
        var out = "", rest = s[...]
        while let r = rest.range(of: old) {
            let after = rest[r.upperBound...]
            var whole = after.first.map { !inName($0) } ?? true
            // A dot goes on with the name (`app.old`) unless it ends a sentence.
            if after.first == ".", let n = after.dropFirst().first, inName(n) { whole = false }
            // An escaped newline before the path (`\n/a/app`) is not part of a name.
            let before = r.lowerBound > rest.startIndex ? rest[rest.index(before: r.lowerBound)] : out.last
            if let b = before, inName(b) || b == "." {
                let head = out + rest[..<r.lowerBound]
                if !(head.hasSuffix("\\n") || head.hasSuffix("\\t") || head.hasSuffix("\\r")) { whole = false }
            }
            out += rest[..<r.lowerBound]
            out += whole ? new : old
            rest = after
        }
        return out + rest
    }

    /// Copies the transcript, and the folder of the same name beside it (subagents, saved tool results),
    /// into `<work>/session`.
    public static func conversation(transcript: URL, id: String, old: String, new: String, into work: URL,
                                    cap: UInt64 = maxConversationBytes) throws {
        let fm = FileManager.default
        let out = work.appending(path: "session")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        var files: [(from: URL, to: URL)] = [(transcript, out.appending(path: id + ".jsonl"))]
        let side = transcript.deletingLastPathComponent().appending(path: id)
        if let walk = fm.enumerator(atPath: side.path) {
            while let rel = walk.nextObject() as? String {
                guard walk.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
                files.append((side.appending(path: rel), out.appending(path: id).appending(path: rel)))
            }
        }
        let total = files.reduce(UInt64(0)) { $0 + (((try? fm.attributesOfItem(atPath: $1.from.path))?[.size] as? NSNumber)?.uint64Value ?? 0) }
        guard total <= cap else {
            throw BuildHostError("The conversation takes \(BuildHostService.sizeText(total)), over the \(BuildHostService.sizeText(cap)) limit for a move.")
        }
        for f in files {
            try fm.createDirectory(at: f.to.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard f.from.pathExtension == "jsonl" else { try fm.copyItem(at: f.from, to: f.to); continue }
            fm.createFile(atPath: f.to.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let h = try FileHandle(forWritingTo: f.to)
            defer { try? h.close() }
            let data = try Data(contentsOf: f.from, options: .mappedIfSafe)
            for part in data.split(separator: 10, omittingEmptySubsequences: true) {
                try autoreleasepool {
                    try h.write(contentsOf: Data((rewrite(line: String(decoding: part, as: UTF8.self), old: old, new: new) + "\n").utf8))
                }
            }
        }
    }
}
