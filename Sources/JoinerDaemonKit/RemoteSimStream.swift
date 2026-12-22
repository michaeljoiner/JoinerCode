import Foundation
import JoinerProtocol
import Synchronization

/// Simulators running on the owner's other Macs, for the Mac app's Devices panel. The tool layer runs them
/// (`RemoteSims`); it installs the frame source here and publishes the list, and the daemon passes both on.
/// Phones get neither: the list goes only to the Mac app's connections, and frames only to a connection of
/// their own on the local socket (`{"simFrames":"<host>/<udid>"}`).
public enum RemoteSimHub {
    /// Opens a live view of one simulator. Each record's `ack` asks for the next frame. Ending the stream
    /// ends the view.
    public typealias Frames = @Sendable (_ ref: String) async throws -> AsyncStream<ScreencastRecord>

    private struct State {
        var frames: Frames?
        var sims: [DeviceLease] = []
        var sink: (@Sendable ([DeviceLease]) -> Void)?
    }
    private static let state = Mutex(State())

    /// Replaces the frame source and empties the list. Nil when no build computers are set up.
    public static func install(_ frames: Frames?) {
        state.withLock { $0.frames = frames }
        publish([])
    }

    /// The simulators running now; their ids are `<host>/<udid>`.
    public static func publish(_ sims: [DeviceLease]) {
        let sink = state.withLock { s -> (@Sendable ([DeviceLease]) -> Void)? in
            guard s.sims != sims else { return nil }
            s.sims = sims
            return s.sink
        }
        sink?(sims)
    }

    static var sims: [DeviceLease] { state.withLock { $0.sims } }
    static var frames: Frames? { state.withLock { $0.frames } }
    static func setSink(_ sink: (@Sendable ([DeviceLease]) -> Void)?) { state.withLock { $0.sink = sink } }
}

extension Daemon {
    func installRemoteSimSink() {
        RemoteSimHub.setSink { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                // Read here, so two quick changes can't arrive in the wrong order.
                guard let line = try? JoinerWire.line(ServerEvent.remoteSims(RemoteSimHub.sims)) else { return }
                for c in self.connections.values where c.subscribed && c.kind == .mac { c.writer.write(line) }
            }
        }
    }

    /// `{"simFrames":"<host>/<udid>"}` as a connection's first line: JPEG records until either side closes.
    /// Same framing and backpressure as a browser screencast. False when the line is something else.
    func handleSimFramesFirstLine(_ c: Connection, _ obj: [String: Any]) -> Bool {
        guard let ref = obj["simFrames"] as? String else { return false }
        c.mode = .busy
        c.idleTimer?.cancel()
        guard let open = RemoteSimHub.frames else { closeConnection(c); return true }
        let sink = ScreencastSink(writer: c.writer), q = queue
        weak let daemon = self
        c.streamTask = Task {
            do {
                for await f in try await open(ref) {
                    guard daemon != nil else { return }
                    q.async { if c.closed { sink.cancel() } else { sink.offer(f) } }
                }
            } catch {
                daemon?.log("simulator view \(ref): \(error)")
            }
            q.async { if let d = daemon, !c.closed { d.closeAfterFlush(c) } }
        }
        return true
    }
}
