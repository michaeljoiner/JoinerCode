import AppKit
import GhosttyTerminal
import Observation
import JoinerProtocol
import UserNotifications

/// An OSC 9;4 progress report from a session's terminal.
public struct TerminalProgress: Equatable, Sendable {
    public enum State: Sendable { case running, indeterminate, paused, error }
    public var state: State
    /// 0...1 when the program gave a percent.
    public var fraction: Double?

    public init(state: State, fraction: Double?) {
        self.state = state; self.fraction = fraction
    }

    /// Nil for "remove".
    init?(_ state: TerminalProgressState, percent: Int?) {
        let fraction = percent.map { Double(min(100, max(0, $0))) / 100 }
        switch state {
        case .remove: return nil
        case .set: self.init(state: .running, fraction: fraction)
        case .indeterminate: self.init(state: .indeterminate, fraction: nil)
        case .pause: self.init(state: .paused, fraction: fraction)
        case .error: self.init(state: .error, fraction: fraction)
        }
    }
}

/// One session's live terminal activity. Each session has its own object, so a progress tick
/// redraws only the views that show that session.
@MainActor @Observable
public final class TerminalSessionActivity {
    public internal(set) var progress: TerminalProgress?
}

/// What the agents' terminals report outside the grid: progress (OSC 9;4) per session, and which
/// session the person is looking at, so agent notifications (OSC 9 and OSC 777, relayed by the
/// daemon) only become banners for sessions that aren't in front of them.
@MainActor
public final class TerminalActivity {
    public static let shared = TerminalActivity()

    private var sessions: [SessionID: TerminalSessionActivity] = [:]
    private final class WeakChrome { weak var chrome: SurfaceChrome?; init(_ c: SurfaceChrome) { chrome = c } }
    private var chromes: [ObjectIdentifier: WeakChrome] = [:]

    /// The session's activity, made on first use.
    public func session(_ id: SessionID) -> TerminalSessionActivity {
        if let s = sessions[id] { return s }
        let s = TerminalSessionActivity()
        sessions[id] = s
        return s
    }

    func setProgress(_ p: TerminalProgress?, for id: SessionID) {
        let s = session(id)
        if s.progress != p { s.progress = p }
    }

    func register(_ chrome: SurfaceChrome) {
        chromes = chromes.filter { $0.value.chrome != nil }
        chromes[ObjectIdentifier(chrome)] = WeakChrome(chrome)
    }

    /// True while the app is frontmost and this session's terminal is on screen in the key window.
    public func isFocused(_ id: SessionID) -> Bool {
        guard NSApp?.isActive == true else { return false }
        return chromes.values.contains { $0.chrome?.sessionID == id && $0.chrome?.isInFocus == true }
    }

    /// Takes over showing agent notifications (for example to skip one a hook already announced).
    /// Nil posts them as macOS notifications.
    public var onNotification: (@MainActor (TerminalNotification) -> Void)?

    /// An agent asked for a desktop notification. Shown only when its session isn't in focus.
    public func notify(_ n: TerminalNotification) {
        guard !isFocused(n.sessionID) else { return }
        if let onNotification { onNotification(n) } else { TerminalNotifier.post(n) }
    }
}

/// A desktop notification an agent asked for.
public struct TerminalNotification: Equatable, Sendable {
    public var sessionID: SessionID
    public var title: String
    public var body: String

    public init(sessionID: SessionID, title: String, body: String) {
        self.sessionID = sessionID; self.title = title; self.body = body
    }
}

enum TerminalNotifier {
    /// Posts `n` grouped and replaced per session; a click opens the session (the app's
    /// notification delegate reads `sessionID`).
    static func post(_ n: TerminalNotification) {
        guard Bundle.main.bundleURL.pathExtension == "app",
              UserDefaults.standard.object(forKey: "notifyAttention") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = n.title.isEmpty ? "Agent" : n.title
        content.body = n.body
        content.threadIdentifier = n.sessionID
        content.userInfo = ["sessionID": n.sessionID]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "terminal-\(n.sessionID)", content: content, trigger: nil))
    }
}
