import Foundation
import JoinerProtocol

/// Age and size caps for the files the daemon leaves behind: Instruments traces and session
/// transcripts. Pure file logic so it can be tested on a temp directory.
public enum Retention {
    public static let traceMaxAge: TimeInterval = 14 * 24 * 3600
    public static let traceMaxBytes = 200 << 20
    public static let transcriptMaxAge: TimeInterval = 30 * 24 * 3600

    /// Removes entries (files or bundles such as `.trace`) older than `maxAge`, then the oldest of the
    /// rest until the directory fits in `maxBytes`. Returns how many entries and bytes went.
    @discardableResult
    public static func sweepTraces(_ directory: URL, now: Date = .now, maxAge: TimeInterval = traceMaxAge,
                                   maxBytes: Int = traceMaxBytes) -> (removed: Int, bytes: Int) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return (0, 0) }
        var entries: [(url: URL, modified: Date, size: Int)] = names.compactMap { n in
            guard !n.hasPrefix(".") else { return nil }
            let url = directory.appending(path: n)
            guard let m = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date else { return nil }
            return (url, m, size(of: url))
        }
        entries.sort { $0.modified < $1.modified }
        var total = entries.reduce(0) { $0 + $1.size }
        var removed = 0, bytes = 0
        for e in entries where now.timeIntervalSince(e.modified) > maxAge || total > maxBytes {
            if (try? fm.removeItem(at: e.url)) != nil { removed += 1; bytes += e.size; total -= e.size }
        }
        return (removed, bytes)
    }

    /// Sessions whose transcript may go: exited (never live) and untouched for `maxAge`.
    public static func expiredTranscripts(_ sessions: some Sequence<Session>, liveIDs: Set<SessionID>,
                                          now: Date = .now, maxAge: TimeInterval = transcriptMaxAge) -> [SessionID] {
        sessions.filter { $0.state == .exited && !liveIDs.contains($0.id) && now.timeIntervalSince($0.updatedAt) > maxAge }.map(\.id)
    }

    /// The sessions whose process is still running.
    static func runningIDs(_ live: [SessionID: LiveSession]) -> Set<SessionID> {
        Set(live.compactMap { $0.value.exited ? nil : $0.key })
    }

    static func size(of url: URL) -> Int {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        guard isDir.boolValue else { return (try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int ?? 0 }
        var total = 0
        if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in en { total += (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        }
        return total
    }
}

extension Daemon {
    /// Runs once at start and then daily. Transcripts go on the daemon queue (the store isn't thread safe);
    /// traces are plain files and go to a utility queue.
    func startRetention() {
        guard retentionTimer == nil else { return }
        runRetention()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .seconds(24 * 3600), repeating: .seconds(24 * 3600), leeway: .seconds(600))
        t.setEventHandler { [weak self] in self?.runRetention() }
        t.resume()
        retentionTimer = t
    }

    private func runRetention() {
        // Ended sessions keep a `live` entry (a short output tail for attach), so only running ones count.
        let ids = Retention.expiredTranscripts(sessions.values, liveIDs: Retention.runningIDs(live))
        for id in ids {
            transcripts.remove(id)
            live[id] = nil   // its output tail goes with the transcript
            sessions[id]?.hasSavedOutput = nil
        }
        if !ids.isEmpty { markDirty(); log("retention: removed \(ids.count) old transcript(s)") }
        let traces = config.stateURL.deletingLastPathComponent().appending(path: "traces")
        let projectRoots = Array(Set(projects.values.map(\.rootPath)))
        let ws = workspace
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let r = Retention.sweepTraces(traces)
            if r.removed > 0 { self?.log("retention: removed \(r.removed) old trace(s), \(r.bytes >> 20) MB") }
        }
        DispatchQueue.global(qos: .utility).async {
            Retention.sweepTelemetry(OTLPReceiver.defaultDirectory())
        }
        if !projectRoots.isEmpty {
            Task.detached(priority: .utility) {
                for root in projectRoots {
                    await ws.pruneTurnCheckpoints(cwd: root)
                }
            }
        }
    }
}
