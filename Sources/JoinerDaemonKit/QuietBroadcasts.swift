import Foundation
import JoinerProtocol

// What a `commit` changed, so it costs only what the change needs.
//
// Every PreToolUse and PostToolUse says "working", so a busy agent commits its session several times a
// second without changing anything but `updatedAt`. Each of those used to send the whole session to
// every client (and on to phones) and schedule a full rewrite of state.json within half a second.
// Now a commit that changed nothing else tells no client and saves within half a minute (the time still
// counts for "most recently active" and for resuming cut-off agents after a restart). A change to the
// fields that only describe what the agent is doing right now is sent at once and saved within a few
// seconds: a restarted daemon marks running sessions interrupted anyway. Anything else saves as before.

extension Daemon {
    enum CommitChange: Equatable { case timeOnly, statusOnly, other }

    static let timeOnlySaveDelay: TimeInterval = 30
    static let statusSaveDelay: TimeInterval = 5

    static func commitChange(_ old: Session?, _ new: Session) -> CommitChange {
        guard var a = old else { return .other }
        var b = new
        a.updatedAt = b.updatedAt
        if a == b { return .timeOnly }
        // Same session apart from its live status fields?
        b.state = a.state; b.lastMessage = a.lastMessage; b.activity = a.activity
        b.metrics = a.metrics; b.residentBytes = a.residentBytes; b.backgroundTasks = a.backgroundTasks
        return a == b ? .statusOnly : .other
    }
}

// System snapshots tick every 3 s while a visible client is connected, and each went to every client
// (and on to phones) even when nothing moved. Now a tick goes out when something a person would see
// changed, and at least every `systemKeepAlive` so gauges and the phone's history keep moving.

extension Daemon {
    static let systemKeepAlive: TimeInterval = 15

    func publishSystem(_ snap: SystemSnapshot, now: Date = Date()) {
        system = snap
        if let sent = systemSent, !Self.systemChangeIsNotable(old: sent.snapshot, new: snap, elapsed: now.timeIntervalSince(sent.at)) {
            return
        }
        systemSent = (snap, now)
        broadcast(.system(snap))
    }

    static func systemChangeIsNotable(old: SystemSnapshot, new: SystemSnapshot, elapsed: TimeInterval) -> Bool {
        if elapsed >= systemKeepAlive || elapsed < 0 { return true }
        func moved(_ a: UInt64, _ b: UInt64, by limit: UInt64) -> Bool { (a > b ? a - b : b - a) >= limit }
        let gb: UInt64 = 1 << 30
        if old.memoryPressure != new.memoryPressure || old.thermal != new.thermal || old.verdict != new.verdict
            || old.devices != new.devices || old.maxDevices != new.maxDevices || old.heavyJobs != new.heavyJobs
            || old.simslimInstalled != new.simslimInstalled || old.deviceMemoryBudgetBytes != new.deviceMemoryBudgetBytes
            || old.memoryTotalBytes != new.memoryTotalBytes || old.diskTotalBytes != new.diskTotalBytes
            || old.bootedAt != new.bootedAt { return true }
        if abs(old.cpuUsage - new.cpuUsage) >= 0.05 || abs(old.loadAverage1m - new.loadAverage1m) >= 1 { return true }
        if moved(old.memoryUsedBytes, new.memoryUsedBytes, by: max(new.memoryTotalBytes / 100, 128 << 20)) { return true }
        if moved(old.swapUsedBytes, new.swapUsedBytes, by: 128 << 20) || moved(old.diskFreeBytes, new.diskFreeBytes, by: gb) { return true }
        if moved(old.devicesMemoryBytes ?? 0, new.devicesMemoryBytes ?? 0, by: 128 << 20) { return true }
        return false
    }
}
