import Foundation

/// Delivers frames to one screencast connection. Confined to the daemon queue. When the socket is
/// backed up it keeps only the newest frame and sends it once the socket drains.
///
/// Backpressure: a frame is acked to Chrome only once it is fully written (the writer drained), and a
/// frame replaced while waiting is acked then too. Chrome keeps only a couple of unacked frames in
/// flight, so a slow or stalled viewer stops Chrome encoding frames that would be dropped.
/// Change notices (records starting with `{`) are tiny and never dropped.
final class ScreencastSink: @unchecked Sendable {
    private let writer: FDWriter
    private var latest: ScreencastRecord?
    /// Acks owed once the writer drains: the frame being written and any frames replaced meanwhile.
    private var owed: [@Sendable () -> Void] = []

    init(writer: FDWriter) {
        self.writer = writer
        writer.onDrain = { [weak self] in self?.drained() }
    }

    func offer(_ record: ScreencastRecord) {
        if record.data.first == UInt8(ascii: "{") {
            writer.write(ScreencastFraming.encode(record.data))
            record.ack()
            return
        }
        guard writer.isIdle else {
            if let old = latest { owed.append(old.ack) }
            latest = record
            return
        }
        writer.write(ScreencastFraming.encode(record.data))
        if writer.isIdle { record.ack() } else { owed.append(record.ack) }
    }

    /// The connection closed: nothing more will be written, so release Chrome.
    func cancel() {
        if let l = latest { owed.append(l.ack) }
        latest = nil
        let acks = owed
        owed.removeAll()
        for a in acks { a() }
    }

    private func drained() {
        let acks = owed
        owed.removeAll()
        for a in acks { a() }
        guard let l = latest else { return }
        latest = nil
        offer(l)
    }
}

extension Daemon {
    /// Handles the first line of a browser connection. Returns false when the line is not one.
    func handleBrowserFirstLine(_ c: Connection, _ obj: [String: Any]) -> Bool {
        guard let req = ScreencastRequest.parse(obj) else { return false }
        c.mode = .busy
        switch req {
        case .stream(let session, let tab, let maxWidth):
            c.idleTimer?.cancel()
            guard browser.isAvailable else { closeConnection(c); return true }
            let sink = ScreencastSink(writer: c.writer)
            let browser = browser, q = queue
            weak let daemon = self
            c.streamTask = Task {
                do {
                    let frames = try await browser.screencast(sessionID: session, tabID: tab, maxWidth: maxWidth)
                    for await f in frames {
                        guard daemon != nil else { f.ack(); return }
                        q.async { if c.closed { f.ack(); sink.cancel() } else { sink.offer(f) } }
                    }
                } catch {
                    daemon?.log("screencast \(session): \(error)")
                }
                q.async { if let d = daemon, !c.closed { d.closeAfterFlush(c) } }
            }
        case .tabs(let session):
            let browser = browser, q = queue
            weak let daemon = self
            Task {
                var reply: [String: Any] = ["available": browser.isAvailable]
                if browser.isAvailable {
                    reply["contexts"] = await browser.contextIDs()
                    if !session.isEmpty, let tabs = try? await browser.tabs(sessionID: session) {
                        reply["tabs"] = tabs.map { ["id": $0.id, "url": $0.url, "title": $0.title, "active": $0.active] as [String: Any] }
                    }
                }
                let line = Self.jsonLine(reply)
                q.async { daemon?.finishOneShot(c, line) }
            }
        case .input(let session, let tab, let event):
            let browser = browser, q = queue
            weak let daemon = self
            Task {
                var reply: [String: Any] = ["ok": true]
                do { try await browser.input(sessionID: session, tabID: tab, event: event) } catch {
                    reply = ["ok": false, "error": "\(error)"]
                }
                let line = Self.jsonLine(reply)
                q.async { daemon?.finishOneShot(c, line) }
            }
        }
        return true
    }

    /// JSON plus newline; built before hopping queues so only Sendable `Data` crosses.
    nonisolated static func jsonLine(_ reply: [String: Any]) -> Data? {
        guard var d = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
        d.append(0x0A)
        return d
    }

    private func finishOneShot(_ c: Connection, _ line: Data?) {
        guard !c.closed else { return }
        if let line { c.writer.write(line) }
        closeAfterFlush(c)
    }
}
