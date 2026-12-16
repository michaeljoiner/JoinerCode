import Foundation
import JoinerProtocol

// A chat agent's background tasks (BackgroundTaskTracker.swift reads them from the stream), published on
// `Session.backgroundTasks`. Ended tasks stay listed with their result until the owner's next message or
// for `backgroundTaskLinger`, whichever comes first. `.backgroundTaskOutput` reads the end of a task's
// output file: only a file the agent reported for one of that session's tasks.

extension Daemon {
    /// How long an ended task stays listed when nothing else clears it.
    static let backgroundTaskLinger: TimeInterval = 600
    private static let backgroundOutputQueue = DispatchQueue(label: "joinerd.background-output", qos: .utility)

    /// The driver's whole list for the running process. Daemon queue.
    func chatBackgroundTasks(_ sid: SessionID, _ tasks: [TrackedBackgroundTask]) {
        guard sessions[sid] != nil else { return }
        chat.backgroundTasks[sid] = Self.mergeBackgroundTasks(chat.backgroundTasks[sid] ?? [], tasks, now: Date(),
                                                              clearedAt: chat.backgroundClearedAt[sid])
        publishBackgroundTasks(sid)
    }

    /// The agent's process ended: its background tasks went with it.
    func backgroundTasksProcessEnded(_ sid: SessionID) {
        guard chat.backgroundTasks[sid]?.contains(where: { $0.task.isRunning }) == true else { return }
        _ = backgroundTasksEndAll(sid)
        publishBackgroundTasks(sid)
    }

    /// Ends what still runs and returns the list to publish, for a caller that commits the session itself.
    func backgroundTasksEndAll(_ sid: SessionID) -> [SessionBackgroundTask]? {
        guard var list = chat.backgroundTasks[sid] else { return nil }
        let now = Date()
        for i in list.indices where list[i].task.isRunning {
            list[i].task.status = .ended
            list[i].task.endedAt = now
        }
        chat.backgroundTasks[sid] = list
        scheduleBackgroundPrune(sid)
        return list.isEmpty ? nil : list.map(\.task)
    }

    /// The owner (or a delivery) started a new turn: tasks that ended before it leave the list.
    func backgroundTasksOwnerSpoke(_ sid: SessionID) {
        guard let list = chat.backgroundTasks[sid], list.contains(where: { !$0.task.isRunning }) else { return }
        chat.backgroundClearedAt[sid] = Date()
        chat.backgroundTasks[sid] = list.filter { $0.task.isRunning }
        publishBackgroundTasks(sid)
    }

    /// The driver's list over what the daemon holds. A task that had ended when the list was last cleared
    /// (`clearedAt`) stays out: the driver still lists it.
    static func mergeBackgroundTasks(_ old: [TrackedBackgroundTask], _ new: [TrackedBackgroundTask], now: Date,
                                     clearedAt: Date? = nil, linger: TimeInterval = backgroundTaskLinger) -> [TrackedBackgroundTask] {
        var out = old
        for t in new {
            if let clearedAt, let ended = t.task.endedAt, !t.task.isRunning, ended <= clearedAt {
                out.removeAll { $0.task.id == t.task.id }
                continue
            }
            if let i = out.firstIndex(where: { $0.task.id == t.task.id }) { out[i] = t } else { out.append(t) }
        }
        return pruneBackgroundTasks(out, now: now, linger: linger)
    }

    static func pruneBackgroundTasks(_ list: [TrackedBackgroundTask], now: Date,
                                     linger: TimeInterval = backgroundTaskLinger) -> [TrackedBackgroundTask] {
        list.filter { $0.task.isRunning || now.timeIntervalSince($0.task.endedAt ?? now) < linger }
    }

    private func publishBackgroundTasks(_ sid: SessionID) {
        let list = Self.pruneBackgroundTasks(chat.backgroundTasks[sid] ?? [], now: Date())
        chat.backgroundTasks[sid] = list.isEmpty ? nil : list
        let wire = list.isEmpty ? nil : list.map(\.task)
        scheduleBackgroundPrune(sid)
        guard var s = sessions[sid], s.backgroundTasks != wire else { return }
        s.backgroundTasks = wire
        commit(s)
    }

    /// One wake-up, when the first ended task is due to leave the list. None while nothing has ended.
    private func scheduleBackgroundPrune(_ sid: SessionID) {
        guard chat.backgroundPruneScheduled.contains(sid) == false,
              let first = chat.backgroundTasks[sid]?.compactMap({ $0.task.isRunning ? nil : $0.task.endedAt }).min() else { return }
        chat.backgroundPruneScheduled.insert(sid)
        let wait = max(1, first.addingTimeInterval(Self.backgroundTaskLinger).timeIntervalSinceNow + 1)
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.chat.backgroundPruneScheduled.remove(sid)
            guard self.chat.backgroundTasks[sid] != nil else { return }
            self.publishBackgroundTasks(sid)
        }
    }

    // MARK: Output

    /// `.backgroundTaskOutput`.
    func handleBackgroundTaskOutput(_ c: Connection, _ rid: String, _ sid: SessionID, taskID: String, maxBytes: Int?) {
        guard sessions[sid] != nil else { reply(c, rid, false, "no such session"); return }
        guard let t = chat.backgroundTasks[sid]?.last(where: { $0.task.id == taskID || $0.task.taskID == taskID }) else {
            reply(c, rid, false, "no such background task"); return
        }
        let limit = min(max(maxBytes ?? BackgroundTaskOutput.maxBytes, 1), BackgroundTaskOutput.maxBytes)
        Self.backgroundOutputQueue.async { [self] in
            let out = Self.readBackgroundOutput(t, limit: limit)
            queue.async { self.reply(c, rid, true, payload: Self.json(out)) }
        }
    }

    /// The last `limit` bytes of the task's output file. The path is the one the agent reported for this
    /// task, and is read only when its file name carries the task's id and it is a regular file.
    static func readBackgroundOutput(_ t: TrackedBackgroundTask, limit: Int) -> BackgroundTaskOutput {
        let none = BackgroundTaskOutput(taskID: t.task.id, text: "", size: 0, truncated: false, available: false)
        guard let path = t.outputPath, backgroundOutputPathAllowed(path, taskID: t.task.taskID) else { return none }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
              let handle = try? FileHandle(forReadingFrom: url) else { return none }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()).map { Int($0) } ?? values.fileSize ?? 0
        let start = max(0, size - limit)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil else { return none }
        var data = (try? handle.read(upToCount: limit)) ?? Data()
        // Starting partway through: skip to the next line, or past a cut UTF-8 sequence.
        if start > 0 {
            if let nl = data.prefix(1024).firstIndex(of: 0x0A) { data = data[(nl + 1)...] }
            else { while let b = data.first, b & 0xC0 == 0x80 { data = data.dropFirst() } }
        }
        let text = ToolSummary.stripANSI(String(decoding: data, as: UTF8.self))
        return BackgroundTaskOutput(taskID: t.task.id, text: text, size: size, truncated: start > 0, available: true)
    }

    /// An absolute path whose file name carries the task's id (Claude writes `<id>.output`). Nothing else
    /// is read, whatever a tool result claimed.
    static func backgroundOutputPathAllowed(_ path: String, taskID: String?) -> Bool {
        guard path.hasPrefix("/"), !path.contains("/../"), let taskID, taskID.count >= 2 else { return false }
        let name = (path as NSString).lastPathComponent
        return name.hasPrefix(taskID)
    }
}
