import Foundation

// Small helpers AppModel uses off the main actor. Pure where possible, so they can be unit tested.

/// Reads a project's checked-out branch from `.git/HEAD`, including a worktree's or submodule's
/// `.git` file (`gitdir: <path>`).
enum GitHead {
    /// The branch name, the first 7 characters of a detached HEAD's commit, or "" when not a repository.
    static func branch(at root: String) -> String {
        guard let head = headPath(root: root),
              let text = try? String(contentsOfFile: head, encoding: .utf8) else { return "" }
        return parse(head: text)
    }

    static func headPath(root: String) -> String? {
        let dotGit = (root as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir) else { return nil }
        if isDir.boolValue { return (dotGit as NSString).appendingPathComponent("HEAD") }
        guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
              let dir = gitdir(fromFile: text) else { return nil }
        let resolved = dir.hasPrefix("/") ? dir : (root as NSString).appendingPathComponent(dir)
        return ((resolved as NSString).standardizingPath as NSString).appendingPathComponent("HEAD")
    }

    /// The path in a `.git` file's `gitdir:` line.
    static func gitdir(fromFile text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("gitdir:") {
                let path = t.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                return path.isEmpty ? nil : path
            }
        }
        return nil
    }

    /// `ref: refs/heads/main` is "main"; a detached commit id is its first 7 characters.
    static func parse(head: String) -> String {
        let t = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("ref: refs/heads/") { return String(t.dropFirst("ref: refs/heads/".count)) }
        if t.hasPrefix("ref: ") { return String(t.dropFirst("ref: ".count)) }
        return String(t.prefix(7))
    }
}

/// Pulls one top-level object out of Claude's `.claude.json` without parsing the whole file, which can
/// be several megabytes of project history.
enum ClaudeConfigScan {
    static func oauthAccount(in data: Data) -> [String: Any]? {
        guard let range = objectRange(forKey: "oauthAccount", in: data) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data[range])) as? [String: Any]
    }

    /// The byte range of the object value of the first `"key":` found outside a string. The key is
    /// matched at any depth, which is fine for `oauthAccount` (it only appears at the top level).
    static func objectRange(forKey key: String, in data: Data) -> Range<Data.Index>? {
        let needle = Array("\"\(key)\"".utf8)
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Range<Data.Index>? in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            var i = 0
            var inString = false
            while i < n {
                let c = b[i]
                if inString {
                    if c == UInt8(ascii: "\\") { i += 2; continue }
                    if c == UInt8(ascii: "\"") { inString = false }
                    i += 1
                    continue
                }
                if c == UInt8(ascii: "\"") {
                    if i + needle.count <= n, (0..<needle.count).allSatisfy({ b[i + $0] == needle[$0] }) {
                        var j = i + needle.count
                        while j < n, b[j] == 0x20 || b[j] == 0x09 || b[j] == 0x0A || b[j] == 0x0D { j += 1 }
                        if j < n, b[j] == UInt8(ascii: ":") {
                            j += 1
                            while j < n, b[j] == 0x20 || b[j] == 0x09 || b[j] == 0x0A || b[j] == 0x0D { j += 1 }
                            guard j < n, b[j] == UInt8(ascii: "{"), let end = matchingBrace(b, from: j) else { return nil }
                            return (data.startIndex + j)..<(data.startIndex + end + 1)
                        }
                    }
                    inString = true
                }
                i += 1
            }
            return nil
        }
    }

    /// Index of the `}` closing the object that starts at `start`, skipping strings.
    private static func matchingBrace(_ b: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var depth = 0, i = start, inString = false
        while i < b.count {
            let c = b[i]
            if inString {
                if c == UInt8(ascii: "\\") { i += 2; continue }
                if c == UInt8(ascii: "\"") { inString = false }
            } else if c == UInt8(ascii: "\"") {
                inString = true
            } else if c == UInt8(ascii: "{") {
                depth += 1
            } else if c == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }
}

/// Calls `onChange` on the main actor when one of `keys` changes in the standard UserDefaults
/// (key-value observing on just those keys, instead of every `didChangeNotification`).
final class DefaultsKeysObserver: NSObject, @unchecked Sendable {
    private let keys: [String]
    private let onChange: @MainActor () -> Void

    init(keys: [String], onChange: @escaping @MainActor () -> Void) {
        self.keys = keys
        self.onChange = onChange
        super.init()
        for k in keys { UserDefaults.standard.addObserver(self, forKeyPath: k, options: [], context: nil) }
    }

    deinit {
        for k in keys { UserDefaults.standard.removeObserver(self, forKeyPath: k) }
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let onChange = onChange
        if Thread.isMainThread {
            MainActor.assumeIsolated { onChange() }
        } else {
            Task { @MainActor in onChange() }
        }
    }
}
