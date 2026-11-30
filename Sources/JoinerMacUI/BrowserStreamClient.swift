import Foundation
import CoreGraphics
import ImageIO
import Darwin
import JoinerProtocol
import JoinerCore

typealias JSONDict = [String: any Sendable]

/// The newest decoded frame and the change kinds pushed since the consumer last took them. Filled by a
/// screencast's reader thread. CGImage is immutable, so handing it across threads is safe.
final class ScreencastInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CGImage?
    private var kinds: Set<String>?
    private var steps: [String]?
    private var target: CGSize = .zero

    /// The pane's size in pixels; frames are decoded no larger than what fits in it. Zero: full size.
    var viewPixels: CGSize {
        get { lock.withLock { target } }
        set { lock.withLock { target = newValue } }
    }

    func put(image: CGImage?, kinds: Set<String>?, steps: [String]? = nil) {
        lock.withLock {
            if let image { self.image = image }
            if let kinds { self.kinds = (self.kinds ?? []).union(kinds) }
            // Each notice carries the whole recent list, so the newest replaces the rest.
            if let steps { self.steps = steps }
        }
    }

    func take() -> (image: CGImage?, kinds: Set<String>?, steps: [String]?) {
        lock.withLock {
            defer { image = nil; kinds = nil; steps = nil }
            return (image, kinds, steps)
        }
    }
}

/// Change notices on the screencast connection (same format as `ScreencastNotice` in JoinerBrowser):
/// `{"changed":["tabs","console","network","steps"],"steps":["browser_click e6"]}`. JPEG records never
/// start with `{`. `steps` (the context's recent agent tool calls) is optional.
enum ScreencastNoticeFormat {
    static func decode(_ data: Data) -> Set<String>? {
        parse(data)?.kinds
    }

    static func parse(_ data: Data) -> (kinds: Set<String>, steps: [String]?)? {
        guard data.first == UInt8(ascii: "{"), let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let kinds = obj["changed"] as? [String] else { return nil }
        return (Set(kinds), obj["steps"] as? [String])
    }
}

struct BrowserTabsReply: Sendable {
    struct Tab: Sendable, Hashable, Identifiable {
        var id: Int
        var url: String
        var title: String
        var active: Bool
    }
    var available: Bool
    var contexts: [String]
    var tabs: [Tab]
}

/// Pure geometry for the screencast view. The frame is letterboxed (aspect fit, centered) in the view.
enum BrowserFrameMapping {
    static func fittedRect(image: CGSize, in view: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0, view.width > 0, view.height > 0 else { return .zero }
        let scale = min(view.width / image.width, view.height / image.height)
        let w = image.width * scale, h = image.height * scale
        return CGRect(x: (view.width - w) / 2, y: (view.height - h) / 2, width: w, height: h)
    }

    /// Position inside the frame as fractions (0 to 1, top-left origin) for a point in the view
    /// (top-left origin). Nil when the point is in the letterbox bars.
    static func fraction(of point: CGPoint, imageSize: CGSize, viewSize: CGSize) -> CGPoint? {
        let r = fittedRect(image: imageSize, in: viewSize)
        guard r.width > 0, r.height > 0, r.contains(point) else { return nil }
        return CGPoint(x: (point.x - r.minX) / r.width, y: (point.y - r.minY) / r.height)
    }

    /// CSS pixel position for a fraction, given the page's CSS viewport size.
    static func cssPoint(fraction: CGPoint, viewport: CGSize) -> CGPoint {
        CGPoint(x: fraction.x * viewport.width, y: fraction.y * viewport.height)
    }
}

/// Talks to joinerd's browser channels over short or long unix socket connections. All blocking
/// socket work runs off the main thread.
enum BrowserDaemonLink {
    static var socketPath: String { JoinerWire.socketURL().path(percentEncoded: false) }

    /// The app's token, read the same way as the app's main connection.
    private static func macToken() -> String? {
        UnixSocketTransport.macToken(socketURL: JoinerWire.socketURL())
    }

    // MARK: Tab list

    static func tabs(session: String) async -> BrowserTabsReply? {
        guard let data = await oneShot(["browserTabs": session], timeout: 3),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], obj["available"] as? Bool == true else { return nil }
        let tabs = (obj["tabs"] as? [[String: Any]] ?? []).compactMap { t -> BrowserTabsReply.Tab? in
            guard let id = t["id"] as? Int else { return nil }
            return .init(id: id, url: t["url"] as? String ?? "", title: t["title"] as? String ?? "", active: t["active"] as? Bool ?? false)
        }
        return BrowserTabsReply(available: true, contexts: obj["contexts"] as? [String] ?? [], tabs: tabs)
    }

    private static func oneShot(_ first: JSONDict, timeout: Double) async -> Data? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: oneShotBlocking(first, timeout: timeout))
            }
        }
    }

    private static func oneShotBlocking(_ first: JSONDict, timeout: Double) -> Data? {
        guard let fd = try? UnixSocket.connect(path: socketPath) else { return nil }
        defer { Darwin.close(fd) }
        guard var line = try? JSONSerialization.data(withJSONObject: first as [String: Any]) else { return nil }
        line.append(0x0A)
        guard UnixSocket.writeAll(fd, line) else { return nil }
        return readLine(fd, timeout: timeout)
    }

    /// Reads one line. `buf` is the caller's read buffer, reused across reads on one connection.
    private static func readLine(_ fd: Int32, timeout: Double, framer: inout LineFramer, buf: inout [UInt8]) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let l = framer.nextLine() { return l }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let n = poll(&p, 1, Int32(min(remaining * 1000, 60_000)))
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { continue }
            let got = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if got <= 0 { if got < 0 && errno == EINTR { continue }; return nil }
            buf.withUnsafeBytes { framer.append(UnsafeRawBufferPointer(rebasing: $0[0..<got])) }
        }
    }

    private static func readLine(_ fd: Int32, timeout: Double) -> Data? {
        var f = LineFramer()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        return readLine(fd, timeout: timeout, framer: &f, buf: &buf)
    }

    // MARK: Input

    private static let inputQueue = DispatchQueue(label: "joiner.browser.input", qos: .userInteractive)
    private static let moves = MoveCoalescer()
    private static let inputBacklog = InputBacklog()

    /// Sends one input event. Events run in order on a serial queue and wait for the daemon's short reply.
    /// Mouse moves (hover and drag) are coalesced: while one waits in the queue, newer moves replace it,
    /// so a fast pointer never builds a backlog. Any other event closes the slot, which keeps order.
    /// When the daemon or Chrome stalls, the queue is capped and events that waited longer than
    /// `InputBacklog.maxAge` are dropped instead of replaying late. Releases ("up") always go through,
    /// so a page never sees a key or button stuck down.
    static func sendInput(session: String, tab: Int?, event: JSONDict) {
        let first: JSONDict = ["browserInput": session, "tab": tab.map(String.init) ?? "", "event": event]
        let isMove = event["kind"] as? String == "mouse" && event["type"] as? String == "move"
        guard isMove else {
            moves.close()
            let release = event["type"] as? String == "up"
            guard inputBacklog.enter(force: release) else { return }
            let queued = ContinuousClock.now
            inputQueue.async {
                defer { inputBacklog.leave() }
                guard release || ContinuousClock.now - queued <= InputBacklog.maxAge else { return }
                _ = oneShotBlocking(first, timeout: 2)
            }
            return
        }
        guard let slot = moves.offer(first) else { return }
        inputQueue.async {
            guard let latest = moves.take(slot) else { return }
            _ = oneShotBlocking(latest, timeout: 2)
        }
    }

    // MARK: Tool calls

    /// Runs a daemon tool as `sessionID` and returns its text. Daemon-side browser tools only.
    static func callTool(session: String?, name: String, arguments: JSONDict = [:], timeout: Double = 20) async -> (ok: Bool, text: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: callToolBlocking(session: session, name: name, arguments: arguments, timeout: timeout))
            }
        }
    }

    private static func callToolBlocking(session: String?, name: String, arguments: JSONDict, timeout: Double) -> (ok: Bool, text: String) {
        let rid = UUID().uuidString
        // `_viewer`: the pane's own calls, which the daemon leaves out of the agent's steps.
        var arguments = arguments
        arguments["_viewer"] = true
        // `.mac` with the app's token: the daemon keeps `_viewer` only for the app, and needs no session
        // token from it. `subscribe: false`: a short request connection, with no snapshot and no event feed.
        guard let args = try? JSONSerialization.data(withJSONObject: arguments as [String: Any]), let argsJSON = String(data: args, encoding: .utf8),
              let hello = try? JoinerWire.line(CommandEnvelope(command: .hello(ClientHello(client: .mac, clientVersion: "mac-browser",
                                                                                          macToken: macToken(), subscribe: false)))),
              let call = try? JoinerWire.line(CommandEnvelope(requestID: rid, command: .callTool(sessionID: session, name: name, argumentsJSON: argsJSON)))
        else { return (false, "Could not encode the tool call.") }
        guard let fd = try? UnixSocket.connect(path: socketPath) else { return (false, "joinerd is not reachable.") }
        defer { Darwin.close(fd) }
        guard UnixSocket.writeAll(fd, hello), UnixSocket.writeAll(fd, call) else { return (false, "Lost the daemon connection.") }
        var framer = LineFramer()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        let ridBytes = Data(rid.utf8)
        let deadline = Date().addingTimeInterval(timeout)
        while let line = readLine(fd, timeout: max(0.1, deadline.timeIntervalSinceNow), framer: &framer, buf: &buf) {
            // Only lines that mention this request can be its answer; others (an older daemon's
            // snapshot and events) are skipped without decoding.
            guard line.range(of: ridBytes) != nil, let ev = try? JoinerWire.decoder.decode(ServerEvent.self, from: line) else { continue }
            switch ev {
            case .toolResult(let id, let ok, let content) where id == rid: return (ok, contentText(content))
            case .reply(let id, let ok, let err, _) where id == rid && !ok: return (false, err ?? "The daemon rejected the call.")
            default: continue
            }
        }
        return (false, "The daemon did not answer in time.")
    }

    /// Text of an MCP content array.
    static func contentText(_ json: String) -> String {
        guard let items = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] else { return json }
        return items.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    // MARK: Frames

    /// One tab's screencast. The reader thread decodes the newest frame of each read into `inbox`, along
    /// with the change notices the daemon pushes (records starting with `{`), and signals `updates`;
    /// the consumer takes both from the inbox. A notice with no kinds arrives first from daemons that
    /// push changes. Ends when the daemon closes the connection; cancelling the consumer closes the
    /// socket, which makes the daemon stop the Chrome screencast.
    static func screencast(session: String, tab: Int?, maxWidth: Int) -> (updates: AsyncStream<Void>, inbox: ScreencastInbox) {
        let inbox = ScreencastInbox()
        let updates = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { cont in
            let box = SocketBox()
            cont.onTermination = { _ in box.interrupt() }
            let first: JSONDict = ["screencast": session, "tab": tab.map(String.init) ?? "", "maxWidth": maxWidth]
            let thread = Thread {
                defer { box.close(); cont.finish() }
                guard let fd = try? UnixSocket.connect(path: socketPath), box.adopt(fd) else { return }
                guard var line = try? JSONSerialization.data(withJSONObject: first as [String: Any]) else { return }
                line.append(0x0A)
                guard UnixSocket.writeAll(fd, line) else { return }
                var dec = FrameRecordDecoder()
                var buf = [UInt8](repeating: 0, count: 256 * 1024)
                while true {
                    let n = read(fd, &buf, buf.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { return }
                    let records = dec.push(Data(buf[0..<n]))
                    if dec.overflowed { return }
                    var kinds: Set<String>?
                    var steps: [String]?
                    var newest: Data?
                    for r in records {
                        if let n = ScreencastNoticeFormat.parse(r) {
                            kinds = (kinds ?? []).union(n.kinds)
                            if let st = n.steps { steps = st }
                        } else { newest = r }
                    }
                    // Several frames in one read: only the newest is worth decoding.
                    let image = newest.flatMap { decode($0, fitting: inbox.viewPixels) }
                    guard image != nil || kinds != nil else { continue }
                    inbox.put(image: image, kinds: kinds, steps: steps)
                    cont.yield()
                }
            }
            thread.name = "joiner.browser.frames"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        return (updates, inbox)
    }

    /// Decodes a frame, downscaled while decoding when it is bigger than the pane (`fitting`, in pixels).
    static func decode(_ jpeg: Data, fitting view: CGSize = .zero) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        if let side = fittedMaxPixel(src, in: view) {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceThumbnailMaxPixelSize: side,
                                         kCGImageSourceShouldCacheImmediately: true]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }
        let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(src, 0, opts)
    }

    /// The longest side to decode at so the frame fits `view`, or nil when it fits already.
    private static func fittedMaxPixel(_ src: CGImageSource, in view: CGSize) -> Int? {
        guard view.width >= 1, view.height >= 1,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat, let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
              w > 0, h > 0 else { return nil }
        let scale = min(view.width / w, view.height / h)
        guard scale < 0.95 else { return nil }
        return max(64, Int((max(w, h) * scale).rounded(.up)))
    }
}

/// One pending mouse move at a time for the input queue. `offer` returns a new slot when nothing is
/// waiting (the caller queues a send for it) or nil when the move replaced the waiting one.
final class MoveCoalescer: @unchecked Sendable {
    final class Slot: @unchecked Sendable { var event: JSONDict?; init(_ e: JSONDict) { event = e } }
    private let lock = NSLock()
    private var open: Slot?

    func offer(_ event: JSONDict) -> Slot? {
        lock.withLock {
            if let s = open { s.event = event; return nil }
            let s = Slot(event)
            open = s
            return s
        }
    }

    /// The newest move for `slot`, closing it so later moves get a new one.
    func take(_ slot: Slot) -> JSONDict? {
        lock.withLock {
            if open === slot { open = nil }
            defer { slot.event = nil }
            return slot.event
        }
    }

    /// A click or key is coming: moves after it must queue behind it.
    func close() { lock.withLock { open = nil } }
}

/// Counts input events waiting on the input queue, so a stalled daemon can't build an unbounded backlog.
final class InputBacklog: @unchecked Sendable {
    static let cap = 32
    /// An event that waited longer than this is dropped rather than sent late.
    static let maxAge: Duration = .milliseconds(500)
    private let lock = NSLock()
    private var queued = 0

    /// False when the queue is full; `force` (a release) always gets in.
    func enter(force: Bool = false) -> Bool {
        lock.withLock {
            guard force || queued < Self.cap else { return false }
            queued += 1
            return true
        }
    }

    func leave() { lock.withLock { queued = max(0, queued - 1) } }
}

/// Owns a socket fd so another thread can interrupt a blocking read without racing the close.
final class SocketBox: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false

    /// False when the box was interrupted before the connection finished.
    func adopt(_ fd: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if cancelled { Darwin.close(fd); return false }
        self.fd = fd
        return true
    }

    func interrupt() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if fd >= 0 { _ = Darwin.shutdown(fd, SHUT_RDWR) }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}

/// Reads the daemon's length-prefixed JPEG records (same format as ScreencastFraming in JoinerDaemonKit).
struct FrameRecordDecoder {
    private var buffer = Data()
    private(set) var overflowed = false
    static let maxRecord = 32 * 1024 * 1024

    mutating func push(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var out: [Data] = []
        while buffer.count >= 4 {
            let b = buffer.startIndex
            let len = Int(buffer[b]) << 24 | Int(buffer[b + 1]) << 16 | Int(buffer[b + 2]) << 8 | Int(buffer[b + 3])
            if len > Self.maxRecord { overflowed = true; buffer.removeAll(); return out }
            guard buffer.count >= 4 + len else { break }
            out.append(Data(buffer[(b + 4)..<(b + 4 + len)]))
            buffer = Data(buffer[(b + 4 + len)...])
        }
        return out
    }
}
