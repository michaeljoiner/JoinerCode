import Foundation
import JoinerProtocol

/// Checks installed versus latest versions and runs update commands.
public actor HarnessUpdater {
    public typealias Fetch = @Sendable (URL) async throws -> Data

    private let registry: HarnessRegistry
    private let fetch: Fetch
    private let checkTimeout: TimeInterval
    private var updating: Set<HarnessID> = []
    /// Release notes by harness, loaded from disk on first use.
    private var notesCache: [HarnessID: CachedNotes]?
    private var notesInFlight: [HarnessID: Task<CachedNotes?, Never>] = [:]
    private var notesFailedAt: [HarnessID: Date] = [:]
    static let notesRetryAfter: TimeInterval = 300
    /// Release notes are fetched again after this long, or as soon as a newer version is out.
    public static let releaseNotesMaxAge: TimeInterval = 6 * 3600

    public init(registry: HarnessRegistry, checkTimeout: TimeInterval = 12, fetch: Fetch? = nil) {
        self.registry = registry
        self.checkTimeout = checkTimeout
        self.fetch = fetch ?? { url in
            var req = URLRequest(url: url)
            req.timeoutInterval = 10
            req.setValue("JoinerCode", forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
                throw URLError(.badServerResponse)
            }
            return data
        }
    }

    /// Detects installed versions and fetches the latest ones, concurrently. Never throws:
    /// a failed lookup leaves that field nil.
    public func checkAll() async -> [HarnessInfo] {
        await registry.detectVersions()
        let targets = registry.manifests.filter { registry.resolveExecutable($0.id) != nil }
        let timeout = checkTimeout
        await withTaskGroup(of: (HarnessID, String?).self) { group in
            for m in targets {
                guard let src = m.latest else { continue }
                group.addTask { [self] in
                    let v = await withTimeout(timeout) { await self.latestVersion(src) }
                    return (m.id, v ?? nil)
                }
            }
            for await (id, v) in group { registry.setLatestVersion(id, v) }
        }
        return registry.infos()
    }

    public func latestVersion(_ src: LatestSource) async -> String? {
        switch src.kind {
        case .npm:
            guard let url = URL(string: "https://registry.npmjs.org/\(src.value)/latest"),
                  let data = try? await fetch(url) else { return nil }
            return Self.jsonString(data, path: ["version"])
        case .github:
            guard let url = URL(string: "https://api.github.com/repos/\(src.value)/releases/latest"),
                  let data = try? await fetch(url), let tag = Self.jsonString(data, path: ["tag_name"]) else { return nil }
            return tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        case .brew:
            return await brewLatest(src.value)
        case .url:
            guard let url = URL(string: src.value), let data = try? await fetch(url) else { return nil }
            return Versioning.extract(String(decoding: data, as: UTF8.self), regex: src.regex)
        case .command:
            let r = await ProcessRunner.run("/bin/sh", ["-c", src.value], timeout: 10)
            return r.status == 0 ? Versioning.extract(r.output, regex: src.regex) : nil
        }
    }

    private func brewLatest(_ value: String) async -> String? {
        guard let brew = registry.resolveTool("brew") else { return nil }
        let cask = value.hasPrefix("cask:")
        let name = cask ? String(value.dropFirst(5)) : value
        let r = await ProcessRunner.run(brew, ["info", "--json=v2"] + (cask ? ["--cask"] : []) + [name], timeout: 20)
        guard r.status == 0, let obj = (try? JSONSerialization.jsonObject(with: Data(r.output.utf8))) as? [String: Any]
        else { return nil }
        if cask { return ((obj["casks"] as? [[String: Any]])?.first)?["version"] as? String }
        return (((obj["formulae"] as? [[String: Any]])?.first)?["versions"] as? [String: Any])?["stable"] as? String
    }

    static func jsonString(_ data: Data, path: [String]) -> String? {
        var cur: Any? = try? JSONSerialization.jsonObject(with: data)
        for k in path { cur = (cur as? [String: Any])?[k] }
        return cur as? String
    }

    // MARK: Update

    /// Picks the update method for the installed copy by looking at where its executable lives.
    public nonisolated func detectMethod(_ id: HarnessID) -> UpdateMethod? { registry.updateMethod(id) }

    /// Runs the update command and returns the last lines of its output.
    public func update(id: HarnessID) async throws -> String {
        guard registry.manifest(id) != nil else { throw HarnessError.unknownHarness(id) }
        guard let exe = registry.resolveExecutable(id) else { throw HarnessError.notInstalled(id) }
        guard let method = detectMethod(id) else { throw HarnessError.noUpdateMethod(id) }
        if let refusal = method.refusal { throw HarnessError.updateFailed(refusal) }
        guard updating.insert(id).inserted else { throw HarnessError.updateFailed("An update is already running") }
        defer { updating.remove(id) }

        var argv = method.command.map { $0 == "{exe}" ? exe : $0 }
        guard !argv.isEmpty else { throw HarnessError.noUpdateMethod(id) }
        guard let tool = Paths.which(argv.removeFirst(), dirs: Paths.searchDirs()) else {
            throw HarnessError.updateFailed("\(method.command[0]) not found")
        }
        let r = await ProcessRunner.run(tool, argv, timeout: 900)
        let tail = Self.tail(r.output)
        if r.timedOut { throw HarnessError.updateFailed("Timed out.\n" + tail) }
        if r.status != 0 { throw HarnessError.updateFailed("Exit \(r.status).\n" + tail) }
        // Refresh the cached installed version.
        if let m = registry.manifest(id), let newExe = registry.resolveExecutable(id) {
            let v = await ProcessRunner.run(newExe, m.version.args, timeout: 8)
            registry.setInstalledVersion(id, Versioning.extract(v.output, regex: m.version.regex))
        }
        return tail
    }

    // MARK: Release notes

    struct CachedNotes: Codable, Sendable {
        var source: String
        var sourceURL: String?
        var fetchedAt: Date
        /// The latest version when they were fetched; a newer one makes them stale.
        var latest: String?
        var notes: [HarnessReleaseNote]
    }

    /// The release notes that matter for this install: versions after the installed one (or the latest
    /// few). Served from the cache while it is younger than `releaseNotesMaxAge` and the latest version
    /// hasn't moved; a failed refresh falls back to the stale copy.
    public func releaseNotes(id: HarnessID, now: Date = .now) async throws -> HarnessReleaseNotes {
        guard let m = registry.manifest(id) else { throw HarnessError.unknownHarness(id) }
        guard ReleaseNotesSource.source(for: m) != nil else {
            throw HarnessError.io("\(m.displayName) has no release notes source")
        }
        let info = registry.infos().first { $0.id == id }
        let cache = loadNotesCache()
        var entry = cache[id]
        // An unknown latest version (its lookup failed) doesn't make the cache stale, and a failed
        // fetch isn't retried for a few minutes: GitHub allows 60 unauthenticated requests an hour.
        let latest = info?.latestVersion
        let stale = entry.map { now.timeIntervalSince($0.fetchedAt) >= Self.releaseNotesMaxAge || (latest != nil && $0.latest != latest) } ?? true
        let backingOff = notesFailedAt[id].map { now.timeIntervalSince($0) < Self.notesRetryAfter } ?? false
        if stale, !backingOff {
            let task = notesInFlight[id] ?? Task { await self.fetchNotes(m, latest: info?.latestVersion, now: now) }
            notesInFlight[id] = task
            let fresh = await task.value
            notesInFlight[id] = nil
            if fresh?.notes.isEmpty ?? true { notesFailedAt[id] = now } else { notesFailedAt[id] = nil }
            if let fresh, !fresh.notes.isEmpty {
                entry = fresh
                notesCache?[id] = fresh
                saveNotesCache()
            }
        }
        guard let entry else { throw HarnessError.io("Could not load release notes for \(m.displayName)") }
        return HarnessReleaseNotes(harnessID: id, source: entry.source, sourceURL: entry.sourceURL, fetchedAt: entry.fetchedAt,
                                   notes: ReleaseNotesParser.relevant(entry.notes, installed: info?.installedVersion,
                                                                      latest: info?.latestVersion))
    }

    private func fetchNotes(_ m: HarnessManifest, latest: String?, now: Date) async -> CachedNotes? {
        switch ReleaseNotesSource.source(for: m) {
        case nil:
            return nil
        case .command(let argv)?:
            guard let exe = registry.resolveExecutable(m.id) else { return nil }
            var args = argv.map { $0 == "{exe}" ? exe : $0 }
            guard !args.isEmpty, let tool = Paths.which(args.removeFirst(), dirs: Paths.searchDirs()) else { return nil }
            let r = await ProcessRunner.run(tool, args, timeout: 20)
            guard r.status == 0, !r.timedOut else { return nil }
            let label = ([URL(fileURLWithPath: exe).lastPathComponent] + args).joined(separator: " ")
            return CachedNotes(source: label, sourceURL: nil, fetchedAt: now, latest: latest,
                               notes: ReleaseNotesParser.versionColonList(r.output))
        case .github(let repo, let path)?:
            return await githubNotes(repo: repo, changelogPath: path, latest: latest, now: now)
        case .npm(let package)?:
            guard let url = URL(string: "https://registry.npmjs.org/\(package)/latest"),
                  let data = try? await fetch(url),
                  let found = ReleaseNotesParser.githubRepo(npmLatest: data) else { return nil }
            return await githubNotes(repo: found.repo, changelogPath: found.changelogPath, latest: latest, now: now)
        }
    }

    /// GitHub releases, or the repo's CHANGELOG.md when it publishes none.
    private func githubNotes(repo: String, changelogPath: String, latest: String?, now: Date) async -> CachedNotes? {
        if let url = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=\(ReleaseNotesParser.maxNotes)"),
           let data = try? await fetch(url) {
            let notes = ReleaseNotesParser.githubReleases(data)
            if !notes.isEmpty {
                return CachedNotes(source: "GitHub releases", sourceURL: "https://github.com/\(repo)/releases",
                                   fetchedAt: now, latest: latest, notes: notes)
            }
        }
        let page = "https://github.com/\(repo)/blob/HEAD/\(changelogPath)"
        guard let url = URL(string: "https://raw.githubusercontent.com/\(repo)/HEAD/\(changelogPath)"),
              let data = try? await fetch(url) else { return nil }
        let notes = ReleaseNotesParser.changelog(String(decoding: data, as: UTF8.self), url: page)
        return notes.isEmpty ? nil : CachedNotes(source: "CHANGELOG.md", sourceURL: page, fetchedAt: now, latest: latest, notes: notes)
    }

    private func loadNotesCache() -> [HarnessID: CachedNotes] {
        if let c = notesCache { return c }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: registry.paths.releaseNotesCacheURL))
            .flatMap { try? d.decode([HarnessID: CachedNotes].self, from: $0) } ?? [:]
        notesCache = loaded
        return loaded
    }

    private func saveNotesCache() {
        guard let c = notesCache else { return }
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        let url = registry.paths.releaseNotesCacheURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? e.encode(c) { try? data.write(to: url, options: .atomic) }
    }

    static func tail(_ s: String, lines: Int = 20, maxChars: Int = 2000) -> String {
        let t = s.split(separator: "\n", omittingEmptySubsequences: true).suffix(lines).joined(separator: "\n")
        return t.count > maxChars ? String(t.suffix(maxChars)) : t
    }
}

/// Runs `body`, giving up after `seconds`. Returns nil on timeout.
func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ body: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await body() }
        group.addTask { try? await Task.sleep(for: .seconds(seconds)); return nil }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
