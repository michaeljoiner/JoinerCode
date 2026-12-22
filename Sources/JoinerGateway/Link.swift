import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// Shared small lock box (the portable one in RemoteKit is internal).
final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}

/// What a queued frame is, which decides when it goes out.
enum Lane: Int, CaseIterable {
    /// Pongs and refusals: always sent first, so a busy link never misses its liveness deadline.
    case control
    /// Welcome, daemon events and command replies, in the order they were queued.
    case state
    /// Terminal bytes: only sent when nothing else is waiting.
    case terminal
}

/// Frames waiting for the writer, one FIFO per lane. Lock-protected in `Link`.
private struct Outbox {
    var queues: [[Data]] = Array(repeating: [], count: Lane.allCases.count)
    var heads: [Int] = Array(repeating: 0, count: Lane.allCases.count)
    var waiter: CheckedContinuation<(Data, Lane)?, Never>?
    var closed = false
    /// Bytes queued or being written, all lanes and terminal only.
    var bytes = 0
    var terminalBytes = 0

    mutating func pop() -> (Data, Lane)? {
        for lane in Lane.allCases {
            let i = lane.rawValue
            guard heads[i] < queues[i].count else { continue }
            let frame = queues[i][heads[i]]
            heads[i] += 1
            if heads[i] == queues[i].count { queues[i].removeAll(keepingCapacity: true); heads[i] = 0 }
            else if heads[i] >= 256, heads[i] * 2 >= queues[i].count { queues[i].removeFirst(heads[i]); heads[i] = 0 }
            return (frame, lane)
        }
        return nil
    }
}

/// One authenticated phone connection. Writes go out in order within a lane, control before state
/// before terminal, so a megabyte of terminal replay never holds back a pong or an approval reply.
final class Link: Sendable {
    let id = UUID()
    let deviceID: DeviceID
    let channel: SecureChannel
    let address: String?
    /// What this phone build can decode; events are rewritten for older builds.
    let compatibility: ClientCompatibility
    /// The phone reads deflated frames (its hello said so).
    private let packs: Bool

    private let outbox = Box(Outbox())
    private let readOnlyFlag: Box<Bool>
    private let awaitingSnapshot = Box<Bool>(false)
    private let drainWaiters = Box<[UUID: @Sendable () -> Void]>([:])
    private let attachments = Box<[String: AttachProxy]>([:])
    private let lastInbound = Box<ContinuousClock.Instant>(.now)
    private let undecodable = Box<Int>(0)

    static let maxPending = 16 * 1024 * 1024
    /// Terminal bytes allowed in flight before the attach proxies stop reading the daemon.
    static let terminalBudget = 256 * 1024
    /// Paused proxies resume once the terminal backlog is below this.
    static let drainBelow = 64 * 1024
    static let maxAttachments = 4

    init(deviceID: DeviceID, readOnly: Bool, channel: SecureChannel, compatibility: ClientCompatibility = .current, packs: Bool = false) {
        self.packs = packs
        self.deviceID = deviceID; self.channel = channel; self.compatibility = compatibility
        readOnlyFlag = Box(readOnly)
        address = channel.connectionHost
    }

    /// Watch-only: the gateway refuses this phone's acting commands. Changes apply to the next command.
    var readOnly: Bool { readOnlyFlag.withLock { $0 } }
    func setReadOnly(_ on: Bool) { readOnlyFlag.withLock { $0 = on } }

    var pendingBytes: Int { outbox.withLock { $0.bytes } }
    var terminalPendingBytes: Int { outbox.withLock { $0.terminalBytes } }

    /// Counts messages from this phone that didn't decode; returns the new count.
    func noteUndecodable() -> Int { undecodable.withLock { $0 += 1; return $0 } }

    /// Any frame from the phone counts as proof the link is alive.
    func noteInbound() { lastInbound.withLock { $0 = .now } }

    /// Closes the link when the phone has sent nothing for `timeout`. A phone in the foreground pings
    /// every 20 seconds, so a link this quiet is a half-open socket (the phone moved networks or was
    /// suspended). Sleeps until the earliest possible expiry, so an idle link costs one wake-up per period.
    func watchIdle(timeout: Duration) async {
        while !Task.isCancelled {
            let last = lastInbound.withLock { $0 }
            let expiry = last + timeout
            if ContinuousClock.now >= expiry { close(); return }
            try? await Task.sleep(until: expiry, clock: .continuous)
        }
    }

    func enqueue(frame: Data, lane: Lane = .state) {
        let (waiter, total) = outbox.withLock { o -> (CheckedContinuation<(Data, Lane)?, Never>?, Int) in
            if o.closed { return (nil, 0) }
            o.bytes += frame.count
            if lane == .terminal { o.terminalBytes += frame.count }
            if let w = o.waiter {
                o.waiter = nil
                return (w, o.bytes)
            }
            o.queues[lane.rawValue].append(frame)
            return (nil, o.bytes)
        }
        waiter?.resume(returning: (frame, lane))
        if total > Self.maxPending { close() }
    }

    /// Pongs and refusals jump the queue; everything else keeps its order with events and replies.
    func enqueue(_ message: RemoteMessage, lane: Lane? = nil) {
        let chosen: Lane
        if let lane { chosen = lane } else if case .pong = message { chosen = .control } else { chosen = .state }
        if let d = try? RemoteFrame.message(message).encode() { enqueue(frame: d, lane: chosen) }
    }

    func enqueueTerminal(_ sessionID: String, _ bytes: Data) {
        if let d = try? RemoteFrame.terminal(sessionID: sessionID, bytes: bytes).encode() { enqueue(frame: d, lane: .terminal) }
    }

    /// The next frame to write, by lane priority; nil once the link is closed.
    private func next() async -> (Data, Lane)? {
        await withCheckedContinuation { (cont: CheckedContinuation<(Data, Lane)?, Never>) in
            enum Step { case send((Data, Lane)), end, wait }
            let step = outbox.withLock { o -> Step in
                if o.closed { return .end }
                if let item = o.pop() { return .send(item) }
                o.waiter = cont
                return .wait
            }
            switch step {
            case .send(let item): cont.resume(returning: item)
            case .end: cont.resume(returning: nil)
            case .wait: break
            }
        }
    }

    /// While set, daemon events are held back until a snapshot arrives (see EventHub).
    func setAwaitingSnapshot(_ on: Bool) { awaitingSnapshot.withLock { $0 = on } }
    var isAwaitingSnapshot: Bool { awaitingSnapshot.withLock { $0 } }

    func whenDrained(_ id: UUID, _ body: @escaping @Sendable () -> Void) {
        drainWaiters.withLock { $0[id] = body }
        if terminalPendingBytes < Self.drainBelow { fireDrained() }
    }

    private func fireDrained() {
        let all = drainWaiters.withLock { w -> [@Sendable () -> Void] in let v = Array(w.values); w.removeAll(); return v }
        for f in all { f() }
    }

    /// Sends queued messages until the link closes.
    func runWriter() async {
        while let item = await next() {
            let (frame, lane) = item
            do { try await channel.send(packs ? RemoteFrame.packed(frame) : frame) } catch { close(); break }
            let left = outbox.withLock { o -> Int in
                o.bytes -= frame.count
                if lane == .terminal { o.terminalBytes -= frame.count }
                return o.terminalBytes
            }
            if lane == .terminal, left < Self.drainBelow { fireDrained() }
        }
    }

    // MARK: Terminal attachments

    /// Starts streaming a session. A session already streaming keeps its stream (the phone asks again
    /// after reconnect races, and its viewer is still fed). Past the limit the phone is told, so it
    /// doesn't show a terminal that never fills.
    func attach(_ sessionID: String, socket: URL) {
        enum Outcome { case started(AttachProxy), already, full }
        let outcome = attachments.withLock { map -> Outcome in
            if map[sessionID] != nil { return .already }
            guard map.count < Self.maxAttachments else { return .full }
            let p = AttachProxy(sessionID: sessionID, socket: socket, link: self)
            map[sessionID] = p
            return .started(p)
        }
        switch outcome {
        case .started(let p): p.start()
        case .already: break
        case .full: enqueue(.attachFailed(sessionID: sessionID, reason: "limit"), lane: .control)
        }
    }

    func detach(_ sessionID: String) {
        attachments.withLock { $0.removeValue(forKey: sessionID) }?.stop()
    }

    func attachEnded(_ sessionID: String) {
        attachments.withLock { _ = $0.removeValue(forKey: sessionID) }
        // Behind the session's last bytes, which are in the terminal lane.
        enqueue(.attachFailed(sessionID: sessionID, reason: "ended"), lane: .terminal)
    }

    func close() {
        let waiter = outbox.withLock { o -> CheckedContinuation<(Data, Lane)?, Never>? in
            o.closed = true
            o.queues = Array(repeating: [], count: Lane.allCases.count)
            o.heads = Array(repeating: 0, count: Lane.allCases.count)
            let w = o.waiter; o.waiter = nil
            return w
        }
        waiter?.resume(returning: nil)
        channel.close()
        let all = attachments.withLock { a -> [AttachProxy] in let v = Array(a.values); a.removeAll(); return v }
        for p in all { p.stop() }
        fireDrained()
    }
}

/// Opens the daemon's attach protocol for one session and forwards its raw bytes to a phone: the
/// first chunk after a quiet spell at once, then 20 ms batches. The phone never resizes the terminal.
final class AttachProxy: @unchecked Sendable {
    private let sessionID: String
    private let socket: URL
    private weak var link: Link?
    private let queue = DispatchQueue(label: "joiner.gateway.attach")

    // queue-confined
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var buffer = Data()
    /// Reused for every read (it was a fresh zeroed 64 KB array per read).
    private var scratch = [UInt8](repeating: 0, count: 64 * 1024)
    private var flushScheduled = false
    private var lastFlush = DispatchTime(uptimeNanoseconds: 0)
    private var suspended = false
    private var stopped = false

    static let window: DispatchTimeInterval = .milliseconds(20)

    init(sessionID: String, socket: URL, link: Link) {
        self.sessionID = sessionID; self.socket = socket; self.link = link
    }

    func start() {
        queue.async { [self] in
            guard let newFD = try? UnixSocket.connect(path: socket.path) else { ended(); return }
            // `reportSize`: the phone mirrors the agent's terminal off screen and needs its real size,
            // or a TUI's cursor moves land on the wrong lines (see `Daemon.reportWindowSize`).
            let line = (try? JSONSerialization.data(withJSONObject: ["attach": sessionID, "reportSize": true] as [String: Any])) ?? Data()
            guard UnixSocket.writeAll(newFD, line + Data([0x0A])) else { Darwin.close(newFD); ended(); return }
            UnixSocket.setNonBlocking(newFD)
            fd = newFD
            let src = DispatchSource.makeReadSource(fileDescriptor: newFD, queue: queue)
            src.setEventHandler { [weak self] in self?.readable() }
            src.setCancelHandler { Darwin.close(newFD) }
            source = src
            src.resume()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            teardown()
        }
    }

    private func teardown() {
        guard let s = source else { return }
        source = nil
        if suspended { s.resume(); suspended = false }
        s.cancel()
    }

    private func ended() {
        guard !stopped else { return }
        stopped = true
        teardown()
        link?.attachEnded(sessionID)
    }

    private func readable() {
        let n = scratch.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n < 0 {
            if errno == EAGAIN || errno == EINTR { return }
            flushNow(); ended(); return
        }
        if n == 0 { flushNow(); ended(); return }
        scratch.withUnsafeBytes { buffer.append(contentsOf: UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        guard !flushScheduled else { return }
        // Leading edge: the first bytes after a quiet spell (usually the echo of a keystroke) go at
        // once; output that keeps coming is batched into one frame per window.
        let due = lastFlush + Self.window
        if DispatchTime.now() >= due {
            flushNow()
        } else {
            flushScheduled = true
            queue.asyncAfter(deadline: due) { [weak self] in self?.flushNow() }
        }
    }

    private func flushNow() {
        flushScheduled = false
        lastFlush = .now()
        guard !buffer.isEmpty, let link, !stopped else { buffer.removeAll(); return }
        var offset = 0
        while offset < buffer.count {
            let end = min(offset + 32 * 1024, buffer.count)
            link.enqueueTerminal(sessionID, Data(buffer[offset..<end]))
            offset = end
        }
        buffer.removeAll(keepingCapacity: true)
        if link.terminalPendingBytes > Link.terminalBudget, !suspended, let s = source {
            suspended = true
            s.suspend()
            link.whenDrained(UUID()) { [weak self] in
                guard let self else { return }
                self.queue.async {
                    guard self.suspended else { return }
                    self.suspended = false
                    self.source?.resume()
                }
            }
        }
    }
}
