import Foundation
import Darwin
import JoinerProtocol
import JoinerCore

/// The live screen of a simulator on another Mac, from the daemon (`{"simFrames":"<host>/<udid>"}` on a socket
/// connection of its own, the way browser frames arrive).
enum RemoteSimView {
    /// Long side of a decoded frame. Bigger than a local screenshot preview's, because these are all the
    /// picture there is, in a large device window too.
    static let maxPixel = 1400

    /// The newest frames until the daemon ends the view. Cancelling the consumer closes the connection, which
    /// stops the captures on the other Mac. Frames are decoded on the reading thread, so when that falls
    /// behind the socket fills and fewer are asked for.
    nonisolated static func frames(_ id: String, socketPath: String? = nil) -> AsyncStream<LiveDevicePreviewSource.Frame> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont in
            let box = SocketBox()
            cont.onTermination = { _ in box.interrupt() }
            let path = socketPath ?? BrowserDaemonLink.socketPath
            let thread = Thread {
                defer { box.close(); cont.finish() }
                guard let fd = try? UnixSocket.connect(path: path), box.adopt(fd),
                      var line = try? JSONSerialization.data(withJSONObject: ["simFrames": id]) else { return }
                line.append(0x0A)
                guard UnixSocket.writeAll(fd, line) else { return }
                var decoder = FrameRecordDecoder()
                var buf = [UInt8](repeating: 0, count: 256 * 1024)
                while true {
                    let n = read(fd, &buf, buf.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { return }
                    let records = decoder.push(Data(buf[0..<n]))
                    if decoder.overflowed { return }
                    if let newest = records.last, let f = LiveDevicePreviewSource.decode(newest, maxPixel: maxPixel) { cont.yield(f) }
                }
            }
            thread.name = "joiner.sim.frames"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }
}
