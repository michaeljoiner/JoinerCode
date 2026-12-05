import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Two terminals on one session: whoever types gets the PTY sized to their terminal.
@Suite(.serialized) struct AttachSizingTests {
    private func ptySize(_ d: Daemon, _ id: SessionID) -> (cols: Int, rows: Int)? {
        d.queue.sync { d.live[id].flatMap { PTY.windowSize($0.master) } }
    }

    private func waitFor(_ d: Daemon, _ id: SessionID, cols: Int, rows: Int) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if let s = ptySize(d, id), s.cols == cols, s.rows == rows { return true }
            usleep(20_000)
        }
        return false
    }

    @Test func theTypistsTerminalSizesThePTY() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))

        let mac = try TestClient(path: path)
        UnixSocket.writeAll(mac.fd, Data("{\"attach\":\"\(s.id)\",\"aid\":\"mac\",\"cols\":200,\"rows\":50}\n".utf8))
        #expect(waitFor(d, s.id, cols: 200, rows: 50))

        let laptop = try TestClient(path: path)
        UnixSocket.writeAll(laptop.fd, Data("{\"attach\":\"\(s.id)\",\"aid\":\"air\",\"cols\":120,\"rows\":30}\n".utf8))
        #expect(waitFor(d, s.id, cols: 120, rows: 30))

        // The Mac's person types: the PTY goes back to the Mac's size.
        UnixSocket.writeAll(mac.fd, Data("a".utf8))
        #expect(waitFor(d, s.id, cols: 200, rows: 50))

        // The laptop resizes its window (a side connection naming its attach id), then types.
        let side = try TestClient(path: path)
        side.send(.resize(sessionID: s.id, cols: 100, rows: 28), id: "attach:air")
        #expect(waitFor(d, s.id, cols: 100, rows: 28))
        UnixSocket.writeAll(mac.fd, Data("b".utf8))
        #expect(waitFor(d, s.id, cols: 200, rows: 50))
        UnixSocket.writeAll(laptop.fd, Data("c".utf8))
        #expect(waitFor(d, s.id, cols: 100, rows: 28))
    }
}
