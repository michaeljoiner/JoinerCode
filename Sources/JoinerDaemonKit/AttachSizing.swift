import Foundation
import Darwin

/// Two screens on one session (this Mac and a laptop driving it over SSH) share one PTY, which has one
/// size. tmux's `window-size latest` rule: whoever types last gets the PTY sized to their terminal.
/// Each `joiner attach` sends an id (`"aid"`) in its first line and the same id in the request id of its
/// resizes (`attach:<id>`), so the daemon knows every attacher's current size.
extension Daemon {
    static let attachResizePrefix = "attach:"

    /// A `.resize` from an attacher's side connection: remember the size on that attacher.
    func noteAttachSize(_ l: LiveSession, requestID: String?, size: (cols: Int, rows: Int)) {
        guard let rid = requestID, rid.hasPrefix(Self.attachResizePrefix) else { return }
        let aid = String(rid.dropFirst(Self.attachResizePrefix.count))
        for c in l.attachers.values where c.attachID == aid { c.attachSize = size }
    }

    /// Typing on `c`: if another sizing attacher left the PTY at its size, take it back for `c`.
    func sizeForTypist(_ c: Connection, _ l: LiveSession) {
        guard !l.exited, let want = c.attachSize,
              l.attachers.values.contains(where: { $0.id != c.id && $0.attachSize != nil }),
              let cur = PTY.windowSize(l.master), cur.cols != want.cols || cur.rows != want.rows else { return }
        PTY.setWindowSize(l.master, cols: want.cols, rows: want.rows)
        l.model?.resize(cols: want.cols, rows: want.rows)
        reportWindowSize(l)
    }
}
