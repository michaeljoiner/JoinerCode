import Foundation
import JoinerProtocol

/// Where a harness's release notes come from. Derived from the manifest's latest-version source, with
/// a few built-in corrections for harnesses whose npm metadata doesn't name their repository.
public enum ReleaseNotesSource: Sendable, Equatable {
    /// GitHub releases of `repo` ("owner/name"), falling back to `changelogPath` in that repo.
    case github(repo: String, changelogPath: String)
    /// Resolve the GitHub repository from the npm package's metadata, then as `.github`.
    case npm(package: String)
    /// A command that prints the changelog. "{exe}" is the harness executable.
    case command([String])

    /// Harnesses whose npm metadata has no repository, or that ship their own changelog command.
    static let overrides: [HarnessID: ReleaseNotesSource] = [
        "agy": .command(["{exe}", "changelog"]),
        "opencode": .github(repo: "sst/opencode", changelogPath: "CHANGELOG.md"),
        "codex": .github(repo: "openai/codex", changelogPath: "CHANGELOG.md"),
    ]

    public static func source(for m: HarnessManifest) -> ReleaseNotesSource? {
        if let o = overrides[m.id] { return o }
        guard let latest = m.latest else { return nil }
        switch latest.kind {
        case .github: return .github(repo: latest.value, changelogPath: "CHANGELOG.md")
        case .npm: return .npm(package: latest.value)
        case .brew, .url, .command: return nil
        }
    }
}

enum ReleaseNotesParser {
    static let maxNotes = 15
    static let maxBodyChars = 6000

    /// "owner/repo" from npm `latest` metadata: `repository` (string or object), then `homepage`, then
    /// `bugs.url`. The changelog sits in `repository.directory` for monorepos (Pi lives in pi-mono).
    static func githubRepo(npmLatest data: Data) -> (repo: String, changelogPath: String)? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var candidates: [String] = []
        var directory: String?
        if let r = obj["repository"] as? String { candidates.append(r) }
        if let r = obj["repository"] as? [String: Any] {
            if let u = r["url"] as? String { candidates.append(u) }
            directory = r["directory"] as? String
        }
        if let h = obj["homepage"] as? String { candidates.append(h) }
        if let b = (obj["bugs"] as? [String: Any])?["url"] as? String { candidates.append(b) }
        for c in candidates {
            if let repo = repo(fromURL: c) {
                let dir = directory.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) } ?? ""
                return (repo, dir.isEmpty ? "CHANGELOG.md" : dir + "/CHANGELOG.md")
            }
        }
        return nil
    }

    /// "git+https://github.com/badlogic/pi-mono.git", "github:owner/repo" or a github.com page URL.
    static func repo(fromURL raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("github:") { s = "https://github.com/" + s.dropFirst(7) }
        guard let r = s.range(of: "github.com", options: .caseInsensitive) else { return nil }
        let rest = s[r.upperBound...].drop { $0 == "/" || $0 == ":" }
        let parts = rest.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        var name = String(parts[1])
        if let q = name.firstIndex(where: { $0 == "#" || $0 == "?" }) { name = String(name[..<q]) }
        if name.hasSuffix(".git") { name.removeLast(4) }
        let owner = String(parts[0])
        let ok: (String) -> Bool = { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } }
        return ok(owner) && ok(name) ? owner + "/" + name : nil
    }

    /// GitHub `/releases` JSON. Drafts are skipped; prereleases only when there is nothing else.
    static func githubReleases(_ data: Data) -> [HarnessReleaseNote] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        let iso = ISO8601DateFormatter()
        var stable: [HarnessReleaseNote] = [], pre: [HarnessReleaseNote] = []
        for r in list where (r["draft"] as? Bool) != true {
            guard let tag = r["tag_name"] as? String else { continue }
            let version = trimV(tag)
            let name = (r["name"] as? String)?.trimmingCharacters(in: .whitespaces)
            let note = HarnessReleaseNote(
                version: version,
                title: name.flatMap { $0.isEmpty || trimV($0) == version ? nil : $0 },
                publishedAt: (r["published_at"] as? String).flatMap { iso.date(from: $0) },
                body: clip((r["body"] as? String) ?? ""),
                url: r["html_url"] as? String)
            if (r["prerelease"] as? Bool) == true { pre.append(note) } else { stable.append(note) }
        }
        return Array((stable.isEmpty ? pre : stable).prefix(maxNotes))
    }

    /// CHANGELOG.md sections headed `## 1.2.3`, `## [1.2.3] - 2026-01-02` or `# v1.2.3`.
    static func changelog(_ text: String, url: String? = nil) -> [HarnessReleaseNote] {
        let heading = try? NSRegularExpression(pattern: #"^#{1,3}\s*\[?v?(\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?)\]?(.*)$"#)
        return sections(text, url: url) { line in
            guard let heading, let m = heading.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let r = Range(m.range(at: 1), in: line) else { return nil }
            return String(line[r])
        }
    }

    /// `agy changelog`: a "1.4.10:" line, then "· item" lines.
    static func versionColonList(_ text: String) -> [HarnessReleaseNote] {
        sections(text, url: nil) { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasSuffix(":") else { return nil }
            let v = String(t.dropLast())
            return SemanticVersion(v) != nil && v.first?.isNumber == true ? v : nil
        }
    }

    private static func sections(_ text: String, url: String?, version: (String) -> String?) -> [HarnessReleaseNote] {
        var out: [HarnessReleaseNote] = []
        var current: String?, body: [String] = []
        func flush() {
            if let v = current {
                let b = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                out.append(HarnessReleaseNote(version: v, body: clip(b.replacingOccurrences(of: "\n· ", with: "\n- ")
                    .replacingOccurrences(of: "^· ", with: "- ", options: .regularExpression)), url: url))
            }
            body.removeAll()
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if let v = version(line) {
                flush()
                if out.count >= maxNotes { return out }
                current = v
            } else if current != nil {
                body.append(line)
            }
        }
        flush()
        return Array(out.prefix(maxNotes))
    }

    /// Newest first: the versions after `installed` (up to `latest`), or the latest three when there
    /// are none, so an up-to-date harness still shows what its version brought.
    static func relevant(_ notes: [HarnessReleaseNote], installed: String?, latest: String?) -> [HarnessReleaseNote] {
        let ordered = notes.sorted { a, b in
            guard let x = SemanticVersion(a.version), let y = SemanticVersion(b.version) else { return false }
            return x > y
        }
        let upTo = latest.flatMap(SemanticVersion.init)
        let capped = ordered.filter { n in
            guard let upTo, let v = SemanticVersion(n.version) else { return true }
            return v <= upTo
        }
        if let i = installed.flatMap(SemanticVersion.init) {
            let newer = capped.filter { SemanticVersion($0.version).map { $0 > i } ?? false }
            if !newer.isEmpty { return Array(newer.prefix(10)) }
        }
        return Array(capped.prefix(3))
    }

    static func trimV(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if let at = t.lastIndex(of: "@"), at != t.startIndex { return trimV(String(t[t.index(after: at)...])) }  // "pkg@1.2.3"
        return t.hasPrefix("v") || t.hasPrefix("V") ? String(t.dropFirst()) : t
    }

    static func clip(_ s: String) -> String {
        s.count > maxBodyChars ? String(s.prefix(maxBodyChars)) + "\n\n(cut short)" : s
    }
}
