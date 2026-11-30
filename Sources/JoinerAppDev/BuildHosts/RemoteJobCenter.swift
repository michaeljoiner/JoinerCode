import Foundation
import JoinerProtocol
import Synchronization

/// Remote jobs: what ran where, how far along it is, and its log. Jobs live in
/// `<supportRoot>/remote-jobs/jobs.json` (the last 100) and each log in `<id>.log`, so a client can read
/// a finished job's output and a restarted daemon still lists what happened.
///
/// Changes go to one observer (the daemon, which broadcasts `.remoteJobUpserted` and sends output only to
/// connections watching that job).
public final class RemoteJobCenter: Sendable {
    public static let keep = 100
    /// Last lines of output kept on the job for a list row or a notification.
    static let tailLines = 8

    private struct State {
        var jobs: [String: RemoteJob] = [:]
        var cancelers: [String: @Sendable () -> Void] = [:]
        var logs: [String: FileHandle] = [:]
        var tails: [String: String] = [:]
        var observer: BuildComputeObserver?
        var saveScheduled = false
    }

    private let state = Mutex(State())
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
        let loaded = Self.load(directory)
        state.withLock { s in
            for var j in loaded {
                if !j.phase.isFinished {
                    // The daemon went away mid-job; its host lock holder died with the ssh connection.
                    j.phase = .failed; j.error = j.error ?? "JoinerCode restarted while this was running"
                    j.endedAt = j.endedAt ?? Date()
                }
                s.jobs[j.id] = j
            }
        }
    }

    public func observe(_ o: BuildComputeObserver?) { state.withLock { $0.observer = o } }

    // MARK: Reading

    /// Newest first.
    public func jobs(limit: Int? = nil) -> [RemoteJob] {
        let all = state.withLock { Array($0.jobs.values) }
            .sorted { $0.queuedAt != $1.queuedAt ? $0.queuedAt > $1.queuedAt : $0.id > $1.id }
        return limit.map { Array(all.prefix(max(0, $0))) } ?? all
    }

    public func job(_ id: String) -> RemoteJob? { state.withLock { $0.jobs[id] } }

    /// The running or syncing job on a host, if any.
    public func activeJob(host: String) -> RemoteJob? {
        state.withLock { $0.jobs.values.first { $0.host == host && [.syncing, .running, .pulling].contains($0.phase) } }
    }

    /// Log text from `fromByte` (at most 256 KB at a time). Nil for an unknown job.
    public func log(_ id: String, fromByte: Int) -> RemoteJobLogChunk? {
        guard let j = job(id) else { return nil }
        let url = logURL(id)
        guard let h = try? FileHandle(forReadingFrom: url) else {
            return RemoteJobLogChunk(text: "", nextByte: 0, done: j.phase.isFinished)
        }
        defer { try? h.close() }
        let size = Int((try? h.seekToEnd()) ?? 0)
        let from = min(max(0, fromByte), size)
        try? h.seek(toOffset: UInt64(from))
        var data = (try? h.read(upToCount: 256 * 1024)) ?? Data()
        if from + data.count < size { Self.trimPartialUTF8(&data) }
        let next = from + data.count
        return RemoteJobLogChunk(text: String(decoding: data, as: UTF8.self), nextByte: next, done: j.phase.isFinished && next >= size)
    }

    /// Drops an incomplete UTF-8 sequence from the end, so a chunk boundary never splits a character.
    static func trimPartialUTF8(_ data: inout Data) {
        var i = data.count - 1, back = 0
        while i >= 0, back < 4 {
            let b = data[i]
            if b & 0xC0 == 0x80 { i -= 1; back += 1; continue }
            let need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
            if need > back + 1 { data.removeLast(back + 1) }
            return
        }
    }

    func logURL(_ id: String) -> URL { directory.appending(path: "\(id).log") }

    // MARK: Writing

    /// A new job, queued.
    public func begin(host: String, projectID: ProjectID?, sessionID: SessionID?, sessionTitle: String?, label: String,
                      command: String, cwd: String) -> RemoteJob {
        let id = "rj-" + UUID().uuidString.lowercased().prefix(8)
        let job = RemoteJob(id: id, host: host, projectID: projectID, sessionID: sessionID, sessionTitle: sessionTitle,
                            label: label, command: String(command.prefix(2000)), cwd: cwd, queuedAt: Date())
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logURL(id).path, contents: nil)
        let (obs, dropped) = state.withLock { s -> (BuildComputeObserver?, [String]) in
            s.jobs[id] = job
            var dropped: [String] = []
            let oldest = s.jobs.values.filter { $0.phase.isFinished }.sorted { $0.queuedAt < $1.queuedAt }
            for j in oldest where s.jobs.count > Self.keep { s.jobs[j.id] = nil; dropped.append(j.id) }
            return (s.observer, dropped)
        }
        for d in dropped { try? FileManager.default.removeItem(at: logURL(d)) }
        obs?.jobChanged(job)
        scheduleSave()
        return job
    }

    public func setCanceller(_ id: String, _ cancel: @escaping @Sendable () -> Void) {
        state.withLock { $0.cancelers[id] = cancel }
    }

    /// Stops a job that is waiting or running. False when it already ended.
    @discardableResult
    public func cancel(_ id: String) -> Bool {
        let c: (@Sendable () -> Void)? = state.withLock { s in
            guard let j = s.jobs[id], !j.phase.isFinished else { return nil }
            return s.cancelers[id]
        }
        guard let c else { return false }
        c()
        return true
    }

    /// Changes a job and tells the observer.
    @discardableResult
    public func update(_ id: String, _ change: (inout RemoteJob) -> Void) -> RemoteJob? {
        let (job, obs, ended): (RemoteJob?, BuildComputeObserver?, Bool) = state.withLock { s in
            guard var j = s.jobs[id] else { return (nil, nil, false) }
            let was = j.phase.isFinished
            change(&j)
            if j.phase.isFinished && !was {
                if j.endedAt == nil { j.endedAt = Date() }
                if let t = s.tails[id] { j.tail = t }
            }
            s.jobs[id] = j
            let ended = j.phase.isFinished
            if ended { s.cancelers[id] = nil; try? s.logs[id]?.close(); s.logs[id] = nil; s.tails[id] = nil }
            return (j, s.observer, ended)
        }
        guard let job else { return nil }
        obs?.jobChanged(job)
        if ended { scheduleSave() }
        return job
    }

    /// Output from the job (merged stdout and stderr, and JoinerCode's own progress lines).
    public func append(_ id: String, _ data: Data) {
        guard !data.isEmpty else { return }
        let obs: BuildComputeObserver? = state.withLock { s in
            guard s.jobs[id] != nil else { return nil }
            if s.logs[id] == nil { s.logs[id] = try? FileHandle(forWritingTo: logURL(id)) ; _ = try? s.logs[id]?.seekToEnd() }
            try? s.logs[id]?.write(contentsOf: data)
            let text = (s.tails[id] ?? "") + String(decoding: data, as: UTF8.self)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            s.tails[id] = lines.suffix(Self.tailLines + 1).joined(separator: "\n")
            return s.observer
        }
        obs?.jobOutput(id, data)
    }

    // MARK: Saving

    private func scheduleSave() {
        let go = state.withLock { s -> Bool in
            if s.saveScheduled { return false }
            s.saveScheduled = true
            return true
        }
        guard go else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [self] in
            let jobs = state.withLock { s -> [RemoteJob] in s.saveScheduled = false; return Array(s.jobs.values) }
            Self.save(jobs, to: directory)
        }
    }

    /// Writes now (tests, shutdown).
    public func flush() {
        Self.save(state.withLock { Array($0.jobs.values) }, to: directory)
    }

    static func save(_ jobs: [RemoteJob], to dir: URL) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        guard let data = try? e.encode(jobs.sorted { $0.queuedAt > $1.queuedAt }) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appending(path: "jobs.json"), options: .atomic)
    }

    static func load(_ dir: URL) -> [RemoteJob] {
        guard let data = try? Data(contentsOf: dir.appending(path: "jobs.json")) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode([RemoteJob].self, from: data)) ?? []
    }
}
