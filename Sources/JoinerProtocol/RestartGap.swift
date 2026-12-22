#if os(macOS)
import Foundation
import Darwin

/// The short time between one joinerd leaving and the next one listening. Agents keep running through it
/// (TerminalKeeper.swift in JoinerCore), so what they send the daemon meanwhile (hooks, tool calls) waits for
/// the next one instead of getting lost. A marker file next to the socket says a restart is under way: the
/// daemon makes it when it stops, the keeper when the daemon went away without a word. No marker, or an
/// old one, means the daemon is simply not running, and nobody waits.
public enum RestartGap {
    /// How long after the daemon left it is worth waiting. launchd starts it again within 5 s.
    public static let limit: TimeInterval = 20

    public static func markerPath(socket: String) -> String { socket + ".gap" }

    public static func open(socket: String) {
        let path = markerPath(socket: socket)
        unlink(path)
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd >= 0 { close(fd) }
    }

    public static func end(socket: String) { unlink(markerPath(socket: socket)) }

    /// Seconds left to wait for the next daemon; nil when none is on its way.
    public static func remaining(socket: String, now: Date = Date()) -> TimeInterval? {
        var st = stat()
        guard stat(markerPath(socket: socket), &st) == 0 else { return nil }
        let left = limit - (now.timeIntervalSince1970 - Double(st.st_mtimespec.tv_sec) - Double(st.st_mtimespec.tv_nsec) / 1e9)
        return left > 0 && left <= limit + 1 ? left : nil
    }

    /// `connect` until it gives a descriptor, for as long as a restart is under way. The first try is
    /// immediate, so nothing changes while the daemon runs.
    public static func connect(socket: String, _ connect: () -> Int32?) -> Int32? {
        if let fd = connect() { return fd }
        // The keeper marks a crash a moment after it happens.
        if remaining(socket: socket) == nil { usleep(50_000) }
        while remaining(socket: socket) != nil {
            usleep(100_000)
            if let fd = connect() { return fd }
        }
        return connect()
    }
}
#endif
