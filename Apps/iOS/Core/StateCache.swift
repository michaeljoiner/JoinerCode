import Foundation
import os
import JoinerProtocol

/// Last known state on disk so the app opens instantly with a stale banner. Never holds terminal
/// output, agent replies or permission text, and stays out of device backups.
struct StateCache: Sendable {
    struct Entry: Codable, Sendable {
        var state: FullState
        var savedAt: Date
    }

    private let url: URL

    /// One file per computer. The single file earlier versions kept moves to the migrated computer.
    init(computerID: String) {
        url = Self.directory.appending(path: "last-state-\(computerID).json")
    }

    private static var directory: URL {
        (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
    }

    /// The computer migrated from the single pairing record takes over the single cache file.
    static func adoptLegacyFile(for computerID: String) {
        let legacy = directory.appending(path: "last-state.json")
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        try? FileManager.default.moveItem(at: legacy, to: StateCache(computerID: computerID).url)
    }

    func load() -> Entry? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JoinerWire.decoder.decode(Entry.self, from: data)
    }

    /// What is worth keeping: the lists the stale screens show, without what agents said or the
    /// commands they asked to run (those can hold secrets).
    static func trimmed(_ state: FullState) -> FullState {
        var s = state
        s.tasks = nil; s.claims = nil; s.proposals = nil; s.subagents = nil
        s.sessions = s.sessions.map { var x = $0; x.lastMessage = nil; x.activity = nil; return x }
        s.attention = s.attention.map { var a = $0; a.detail = nil; return a }
        return s
    }

    func write(_ data: Data) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // An atomic write replaces the file, so the flag goes on again each time.
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }

    func clear() { try? FileManager.default.removeItem(at: url) }
}

/// Encodes and writes the cache off the main actor. Skips the write when the state is unchanged
/// (but still refreshes the save time every few minutes, which the app shows as "last seen").
actor StateCacheWriter {
    private let cache: StateCache
    private var lastState: Data?
    private var lastWrite = Date.distantPast
    /// Saves from before the last `clear` (an unpair) are dropped.
    private var floor = 0

    init(cache: StateCache) { self.cache = cache }

    func save(_ state: FullState, at date: Date, epoch: Int) {
        guard epoch >= floor else { return }
        let s = StateCache.trimmed(state)
        do {
            let stateData = try JoinerWire.encoder.encode(s)
            if stateData == lastState, date.timeIntervalSince(lastWrite) < 300 { return }
            try cache.write(try JoinerWire.encoder.encode(StateCache.Entry(state: s, savedAt: date)))
            lastState = stateData
            lastWrite = date
        } catch {
            AppLog.cache.error("Saving the state cache failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func clear(epoch: Int) {
        floor = epoch
        lastState = nil
        lastWrite = .distantPast
        cache.clear()
    }
}
