import Foundation
import JoinerProtocol

/// The Reader's turns for a chat session whose harness keeps no transcript the daemon can tail (an ACP
/// agent). The daemon is the only writer: settled turns are appended to a small JSONL file (one line per
/// settled item, never one per streamed token) and reloaded when the session is opened again; streaming
/// turns live in memory only.
///
/// Confined to `queue` like every `ReadableTurnSource`.
final class DriverTurnSource: ReadableTurnSource, @unchecked Sendable {
    let conversationID: String
    let queue: DispatchQueue
    var onExpire: (@Sendable () -> Void)?
    var liveSteps = ReadableLiveSteps()
    private(set) var log = ReadableTurnLog()
    private let fileURL: URL?
    private let imagesDir: URL?
    private var memoryImages: [String: ReadableImageData] = [:]
    private var memoryImageOrder: [String] = []
    private var handle: FileHandle?

    /// Never expires: these turns exist nowhere else.
    var leaseActive: Bool { true }
    var exists: Bool { true }

    init(sessionID: SessionID, directory: URL?, queue: DispatchQueue) {
        self.conversationID = "driver-" + sessionID
        self.queue = queue
        self.fileURL = directory?.appending(path: "driver-turns.jsonl")
        self.imagesDir = directory?.appending(path: "driver-images", directoryHint: .isDirectory)
    }

    /// Loads the settled turns saved by an earlier run. Call once, on `queue`, before use.
    func load() {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return }
        for line in data.split(separator: 0x0A) {
            guard let t = try? JoinerWire.decoder.decode(ReadableTurn.self, from: Data(line)) else { continue }
            // A turn saved twice (settled, then updated) keeps its place and its last version.
            if log.contains(t.id) { log.update(t.id) { $0 = t } } else { log.append(t) }
        }
    }

    /// Takes the turns the driver reported: settled ones are saved, streaming ones only held. A tool call's
    /// details (`call`: the diff, file and output from ACP `tool_call` content) stay when an update of the
    /// same turn carries none.
    func apply(_ turns: [ReadableTurn]) {
        for var t in turns {
            if log.contains(t.id) {
                if t.call == nil, let earlier = log.turn(t.id)?.call { t.call = earlier }
                log.update(t.id) { $0 = t }
            } else {
                settleWriting(before: t.id)
                log.append(t)
            }
            if t.streaming != true { persist(t) }
        }
    }

    /// Text appended to a turn being written (offsets are UTF-8 bytes of the text so far).
    func append(delta: String, to id: String, thinking: Bool, now: Date = Date()) {
        if log.contains(id) {
            log.update(id) { t in
                if thinking {
                    var call = t.call ?? ReadableToolCall()
                    call.output = (call.output ?? "") + delta
                    t.call = call
                } else { t.text += delta }
            }
        } else if thinking {
            settleWriting(before: id)
            if var t = ReadableThinking.turn(id: id, text: delta, at: now) { t.streaming = true; log.append(t) }
        } else {
            settleWriting(before: id)
            log.append(ReadableTurn(id: id, kind: .agent, text: delta, at: now, streaming: true))
        }
    }

    /// A new block began: the thought or reply written before it is finished (a model writes one block
    /// at a time), so it stops showing as live. Running tools are left alone: calls can overlap.
    private func settleWriting(before id: String) {
        for t in log.turns where t.streaming == true && t.id != id && (t.kind == .agent || t.tool == ReadableThinking.tool) {
            var done = t
            done.streaming = nil
            log.update(t.id) { $0 = done }
            persist(done)
        }
    }

    /// A turn that was streaming is settled now.
    func settleAll() {
        for t in log.turns where t.streaming == true {
            var done = t
            done.streaming = nil
            log.update(t.id) { $0 = done }
            persist(done)
        }
    }

    private func persist(_ t: ReadableTurn) {
        guard let url = fileURL, var line = try? JoinerWire.encoder.encode(t) else { return }
        line.append(0x0A)
        if handle == nil {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
        }
        try? handle?.write(contentsOf: line)
    }

    // MARK: ReadableTurnSource

    func renewLease() {}
    func liveStepsChanged() {}
    func refresh() {}
    func holds(_ id: String) -> Bool { log.contains(id) }
    func page(after: String?) -> ReadableTurnsPage { log.page(after: after, limit: 200) }

    func earlier(before id: String, limit: Int) -> ReadableTurnsPage {
        guard let slice = log.turns(before: id, limit: limit) else { return ReadableTurnsPage(available: true, turns: [], hasEarlier: false) }
        let more = (slice.first.map { first in log.turns.first?.id != first.id }) ?? false
        return ReadableTurnsPage(available: true, turns: Array(slice), cursor: log.turns.last?.id, hasEarlier: more)
    }

    /// Stores an image payload emitted by a driver. Written to `driver-images/` when backed by disk
    /// so daemon RAM stays low; bounded in-memory map when directory is nil (unit tests).
    func storeImage(id: String, data: ReadableImageData) {
        if let dir = imagesDir, let url = Self.imageURL(in: dir, id: id), let encoded = try? JoinerWire.encoder.encode(data) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? encoded.write(to: url, options: .atomic)
            return
        }
        if memoryImages[id] == nil {
            memoryImageOrder.append(id)
            if memoryImageOrder.count > 24 {
                let drop = memoryImageOrder.removeFirst()
                memoryImages.removeValue(forKey: drop)
            }
        }
        memoryImages[id] = data
    }

    func imageLoader(_ id: String) -> (@Sendable () -> ReadableImageData?)? {
        if let dir = imagesDir, let url = Self.imageURL(in: dir, id: id), FileManager.default.fileExists(atPath: url.path) {
            return {
                guard let raw = try? Data(contentsOf: url) else { return nil }
                return try? JoinerWire.decoder.decode(ReadableImageData.self, from: raw)
            }
        }
        guard let hit = memoryImages[id] else { return nil }
        return { hit }
    }

    private static func imageURL(in dir: URL, id: String) -> URL? {
        let safe = id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        let name = String(safe.prefix(120))
        guard !name.isEmpty else { return nil }
        return dir.appending(path: name + ".json")
    }

    func stop() {
        try? handle?.close()
        handle = nil
    }
}
